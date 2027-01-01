//! Tests of the agents over an SSH connection, with the scripts and an agent that really run.
#![expect(
    clippy::unwrap_used,
    reason = "clippy.toml allows it in tests, but clippy misses `all(test, not(miri))`"
)]

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use std::{env, fs, io, process, thread};

use russh::ChannelId;
use russh::server::Handle;
use tokio::sync::watch;
use tokio::{runtime, time};

use crate::error::{Error, TernErrorCode};
use crate::tests::{self as ssh_tests, Link, Setup};

use super::changes::{Change, Closed, Content, Phase};
use super::{Action, Agent, Agents, Start, command};

/// Longer than anything here takes, also on a busy computer.
const LIMIT: Duration = Duration::from_secs(15);

// MARK: Server

/// Runs commands as sshd does, in a home of their own.
#[derive(Clone)]
pub(crate) struct Programs {
    home: Arc<Home>,
    /// Per connection: they lose their input when it ends.
    inputs: Arc<Mutex<HashMap<ChannelId, ChildStdin>>>,
}

struct Home {
    path: PathBuf,
    /// What holds the agents that go on without a connection.
    holders: Mutex<Vec<Child>>,
}

impl Drop for Home {
    fn drop(&mut self) {
        for holder in self.holders.get_mut().unwrap() {
            let _ = holder.kill();
            let _ = holder.wait();
        }
        // The other agents find out that their directory is gone, and end.
        let _ = fs::remove_dir_all(&self.path);
    }
}

impl Programs {
    fn new() -> Self {
        static COUNT: AtomicUsize = AtomicUsize::new(0);
        let count = COUNT.fetch_add(1, Ordering::Relaxed);
        let home = env::temp_dir().join(format!("tern-ssh-agents-{}-{count}", process::id()));
        fs::create_dir(&home).unwrap();
        Self {
            home: Arc::new(Home {
                path: home.canonicalize().unwrap(),
                holders: Mutex::default(),
            }),
            inputs: Arc::default(),
        }
    }

    /// The same home, for another connection.
    fn for_new_connection(&self) -> Self {
        Self {
            home: self.home.clone(),
            inputs: Arc::default(),
        }
    }

    pub(crate) fn run(&self, channel: ChannelId, command: &str, session: Handle) {
        use std::io::Read as _;

        // Tern gets both in one stream, so nothing may turn up in there by surprise.
        let (mut output, writer) = io::pipe().unwrap();
        let mut child = Command::new("/bin/sh")
            .args(["-c", command])
            .current_dir(&self.home.path)
            .env("HOME", &self.home.path)
            .env("SHELL", "/bin/sh")
            .env_remove("XDG_STATE_HOME")
            .stdin(Stdio::piped())
            .stdout(writer.try_clone().unwrap())
            .stderr(writer)
            .spawn()
            .unwrap();
        let input = child.stdin.take().unwrap();
        self.inputs.lock().unwrap().insert(channel, input);
        let runtime = runtime::Handle::current();
        thread::spawn(move || {
            let mut buffer = [0; 4096];
            while let Ok(count @ 1..) = output.read(&mut buffer) {
                let sent = session.data(channel, buffer[..count].to_vec());
                if runtime.block_on(sent).is_err() {
                    break;
                }
            }
            drop(output);
            let status = child.wait().unwrap().code().unwrap_or(1);
            runtime.block_on(async {
                let status = u32::try_from(status).unwrap();
                let _ = session.exit_status_request(channel, status).await;
                let _ = session.eof(channel).await;
                let _ = session.close(channel).await;
            });
        });
    }

    pub(crate) fn receive(&self, channel: ChannelId, data: &[u8]) {
        use std::io::Write as _;

        if let Some(input) = self.inputs.lock().unwrap().get_mut(&channel) {
            let _ = input.write_all(data);
        }
    }

    pub(crate) fn close(&self, channel: ChannelId) {
        self.inputs.lock().unwrap().remove(&channel);
    }
}

// MARK: Client

/// A phone that is connected to a server.
struct Phone {
    agents: Agents,
    programs: Programs,
    link: Arc<watch::Sender<Link>>,
    /// How many more channels the server refuses.
    refusals: Arc<AtomicUsize>,
}

impl Phone {
    async fn new() -> Self {
        Self::connect(Programs::new()).await
    }

    async fn connect(programs: Programs) -> Self {
        let mut setup = Setup::default();
        setup.server.programs = Some(programs.clone());
        let refusals = setup.server.refusals.clone();
        let live = setup.connect().await.unwrap();
        Self {
            agents: Agents::new(Arc::new(live.connection)),
            programs,
            link: live.link,
            refusals,
        }
    }

    /// The connection breaks, and there is a new one.
    async fn reconnect(self) -> Self {
        self.link.send_replace(Link::Cut);
        self.programs.inputs.lock().unwrap().clear();
        Self::connect(self.programs.for_new_connection()).await
    }

    /// Starts the test agent. It has to outlive its connections, but not to need tmux for that: the
    /// script that would run there runs on its own.
    async fn start(&self, id: &str, is_kept: bool) {
        let program = concat!(env!("CARGO_MANIFEST_DIR"), "/../TestSupport/sshd/acp-agent");
        let start = Start {
            id: id.to_owned(),
            name: "test".to_owned(),
            folder: "~".to_owned(),
            command: format!("'{program}'"),
            tmux: None,
        };
        let folder = ssh_tests::within(LIMIT, self.agents.start(&start)).await;
        assert_eq!(folder.unwrap(), self.programs.home.path.to_str().unwrap());
        if is_kept {
            let directory = self.programs.home.path.join(".local/state/tern/agents/one");
            fs::remove_file(directory.join("foreground")).unwrap();
            let holder = Command::new("/bin/sh")
                .args(["-c", command::HOLDER, "tern"])
                .arg(&directory)
                .env("HOME", &self.programs.home.path)
                .env("SHELL", "/bin/sh")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            self.programs.home.holders.lock().unwrap().push(holder);
            // As the script does that starts it in tmux.
            let is_running = async {
                while !fs::read(directory.join("pid")).is_ok_and(|pid| !pid.is_empty()) {
                    time::sleep(Duration::from_millis(20)).await;
                }
            };
            ssh_tests::within(LIMIT, is_running).await;
        }
    }

    async fn chat(&self, previous: Option<Arc<Agent>>) -> Chat {
        let opening = self.agents.open("one", previous);
        Chat {
            agent: ssh_tests::within(LIMIT, opening).await.unwrap(),
            changes: Vec::new(),
        }
    }
}

/// What the app sees of an agent.
struct Chat {
    agent: Arc<Agent>,
    changes: Vec<Change>,
}

impl Chat {
    /// Reads until something has changed that the condition is true for.
    async fn read_until(&mut self, what: &str, condition: impl Fn(&Change) -> bool) {
        let reading = async {
            loop {
                let changes = self.agent.read().await;
                let is_there = changes.iter().any(&condition);
                let is_closed = matches!(changes.last(), Some(Change::Closed(_)));
                self.changes.extend(changes);
                if is_there {
                    break;
                }
                assert!(!is_closed, "no {what} in {:?}", self.changes);
            }
        };
        ssh_tests::within(LIMIT, reading).await;
    }

    async fn read_until_phase(&mut self, phase: Phase) {
        self.read_until(
            &format!("{phase:?}"),
            |change| matches!(change, Change::State(state) if state.phase == phase),
        )
        .await;
    }

    async fn close_reason(&mut self) -> Closed {
        let is_closed = |change: &Change| matches!(change, Change::Closed(_));
        self.read_until("end", is_closed).await;
        match self.changes.last() {
            Some(Change::Closed(closed)) => closed.clone(),
            other => panic!("{other:?}"),
        }
    }

    async fn open_session(&mut self) {
        let folder = "/".to_owned();
        assert!(self.agent.act(Action::NewSession { folder }));
        self.read_until_phase(Phase::Ready).await;
    }

    fn say(&self, text: &str) {
        static COUNT: AtomicUsize = AtomicUsize::new(0);
        let id = format!("prompt-{}", COUNT.fetch_add(1, Ordering::Relaxed));
        let text = text.to_owned();
        assert!(self.agent.act(Action::Prompt { id, text }));
    }

    fn texts(&self) -> Vec<&str> {
        let mut texts = HashMap::new();
        for change in &self.changes {
            if let Change::Item(item) = change
                && let Content::User { text } | Content::Agent { text } = &item.content
            {
                texts.insert(item.id, text.as_str());
            }
        }
        let mut texts: Vec<_> = texts.into_iter().collect();
        texts.sort_unstable();
        texts.into_iter().map(|(_, text)| text).collect()
    }
}

#[tokio::test]
async fn talks_to_an_agent() {
    let phone = Phone::new().await;
    phone.start("one", /* is_kept */ false).await;
    let mut chat = phone.chat(None).await;
    chat.open_session().await;
    chat.say("Hello");
    chat.read_until_phase(Phase::Working).await;
    chat.read_until_phase(Phase::Ready).await;
    assert_eq!(chat.texts(), ["Hello", "You said: Hello"]);

    let agents = ssh_tests::within(LIMIT, phone.agents.list()).await.unwrap();
    assert_eq!((agents.len(), agents[0].is_running), (1, true));
    let stopping = phone.agents.stop(&["one"]);
    ssh_tests::within(LIMIT, stopping).await.unwrap();
    assert!(matches!(
        chat.close_reason().await,
        Closed::Gone | Closed::Exited { .. } | Closed::Detached
    ));
    let agents = ssh_tests::within(LIMIT, phone.agents.list()).await.unwrap();
    assert!(agents.is_empty(), "{agents:?}");
}

/// The connection breaks in the middle of a turn, and the agent finishes it.
#[tokio::test]
async fn an_agent_works_on_without_a_connection() {
    let phone = Phone::new().await;
    phone.start("one", /* is_kept */ true).await;
    let mut chat = phone.chat(None).await;
    chat.open_session().await;
    chat.say("slow");
    chat.read_until("text", |change| {
        matches!(change, Change::Item(item) if matches!(item.content, Content::Agent { .. }))
    })
    .await;

    let phone = phone.reconnect().await;
    assert_eq!(chat.close_reason().await, Closed::Detached);
    // The same conversation goes on, and a phone that knows nothing sees all of it.
    let mut known = phone.chat(Some(chat.agent.clone())).await;
    known.read_until_phase(Phase::Ready).await;
    let is_caught_up = |change: &Change| matches!(change, Change::CaughtUp { .. });
    assert!(known.changes.iter().any(is_caught_up));
    chat.changes.append(&mut known.changes);
    assert_eq!(chat.texts(), ["slow", "1 2 3 "]);
    let mut stranger = phone.chat(None).await;
    stranger.read_until_phase(Phase::Ready).await;
    assert_eq!(stranger.texts(), ["slow", "1 2 3 "]);
    ssh_tests::within(LIMIT, phone.agents.stop(&["one"]))
        .await
        .unwrap();
}

/// The phone from before still has its connection, and gets the agent back.
#[tokio::test]
async fn an_agent_talks_to_one_phone_at_a_time() {
    let phone = Phone::new().await;
    phone.start("one", /* is_kept */ true).await;
    let mut chat = phone.chat(None).await;
    chat.open_session().await;
    chat.say("Hello");
    chat.read_until_phase(Phase::Working).await;
    chat.read_until_phase(Phase::Ready).await;

    let other = Phone::connect(phone.programs.for_new_connection()).await;
    let mut other_chat = other.chat(None).await;
    other_chat.read_until_phase(Phase::Ready).await;
    assert_eq!(chat.close_reason().await, Closed::Taken);
    other_chat.say("Hi");
    other_chat.read_until_phase(Phase::Working).await;
    other_chat.read_until_phase(Phase::Ready).await;

    let mut again = phone.chat(Some(chat.agent.clone())).await;
    // The phase is the one that it knew, so it only hears that this was all.
    again
        .read_until("past", |change| matches!(change, Change::CaughtUp { .. }))
        .await;
    chat.changes.append(&mut again.changes);
    assert_eq!(
        chat.texts(),
        ["Hello", "You said: Hello", "Hi", "You said: Hi"]
    );
    assert_eq!(other_chat.close_reason().await, Closed::Taken);
    ssh_tests::within(LIMIT, phone.agents.stop(&["one"]))
        .await
        .unwrap();
}

#[tokio::test]
async fn a_permission_waits_for_the_next_connection() {
    let phone = Phone::new().await;
    phone.start("one", /* is_kept */ true).await;
    let mut chat = phone.chat(None).await;
    chat.open_session().await;
    chat.say("ask");
    chat.read_until_phase(Phase::NeedsYou).await;

    let phone = phone.reconnect().await;
    let mut chat = phone.chat(None).await;
    chat.read_until_phase(Phase::NeedsYou).await;
    let permission = chat.changes.iter().find_map(|change| match change {
        Change::Permissions { permissions } => permissions.first().map(|first| first.id.clone()),
        _ => None,
    });
    let answer = Action::Answer {
        permission: permission.unwrap(),
        option: "once".to_owned(),
    };
    assert!(chat.agent.act(answer));
    chat.read_until_phase(Phase::Ready).await;
    assert_eq!(chat.texts(), ["ask", "The answer was once."]);
    ssh_tests::within(LIMIT, phone.agents.stop(&["one"]))
        .await
        .unwrap();
}

#[tokio::test]
async fn says_why_an_agent_ended_and_loads_its_session() {
    let phone = Phone::new().await;
    phone.start("one", /* is_kept */ false).await;
    let mut chat = phone.chat(None).await;
    chat.open_session().await;
    chat.say("Hello");
    chat.read_until_phase(Phase::Working).await;
    chat.read_until_phase(Phase::Ready).await;
    let session = chat.changes.iter().rev().find_map(|change| match change {
        Change::State(state) => state.session_id.clone(),
        _ => None,
    });
    chat.say("crash");
    let expected = Closed::Exited {
        status: Some(3),
        complaint: "acp-agent: no luck".to_owned(),
    };
    assert_eq!(chat.close_reason().await, expected);

    ssh_tests::within(LIMIT, phone.agents.stop(&["one"]))
        .await
        .unwrap();
    phone.start("one", /* is_kept */ false).await;
    let mut chat = phone.chat(None).await;
    assert!(chat.agent.act(Action::LoadSession {
        id: session.unwrap(),
        folder: "/".to_owned(),
    }));
    chat.read_until_phase(Phase::Ready).await;
    assert_eq!(chat.texts(), ["Hello", "You said: Hello", "crash"]);
}

#[tokio::test]
async fn says_what_is_missing() {
    let phone = Phone::new().await;
    let code = |error: Error| error.code;
    let folder = ssh_tests::within(LIMIT, phone.agents.folder("~/nowhere")).await;
    assert_eq!(folder.map_err(code), Err(TernErrorCode::FolderMissing));
    let folder = ssh_tests::within(LIMIT, phone.agents.folder("~")).await;
    assert_eq!(
        folder.unwrap().path,
        phone.programs.home.path.to_str().unwrap()
    );
    let found = ssh_tests::within(LIMIT, phone.agents.find(&["sh", "tern-nothing"])).await;
    let names: Vec<_> = found.unwrap().into_iter().map(|found| found.name).collect();
    assert_eq!(names, ["sh"]);
    let mut chat = phone.chat(None).await;
    assert_eq!(chat.close_reason().await, Closed::Gone);
}

#[tokio::test]
async fn waits_for_room_on_the_server() {
    let phone = Phone::new().await;
    phone.refusals.store(2, Ordering::SeqCst);
    phone.start("one", true).await;
    phone.refusals.store(2, Ordering::SeqCst);
    let mut chat = phone.chat(None).await;
    chat.open_session().await;

    // But not forever.
    phone.refusals.store(usize::MAX, Ordering::SeqCst);
    let agents = ssh_tests::within(LIMIT, phone.agents.list()).await;
    assert_eq!(agents.unwrap_err().code, TernErrorCode::ChannelRefused);
}
