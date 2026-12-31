//! Tests of the tmux layer against a server that only pretends to have tmux.
//!
//! What a real one does is up to the end-to-end tests in Swift. These are about time, turns and
//! connections, where a real one takes too long or doesn't do what a test needs.
#![expect(
    clippy::unwrap_used,
    reason = "clippy.toml allows it in tests, but clippy misses `all(test, not(miri))`"
)]

use std::collections::{HashMap, VecDeque};
use std::mem;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use russh::{ChannelId, server};
use tokio::sync::watch;
use tokio::task;
use tokio::time::{self, Instant};

use crate::error::{Error, TernErrorCode};
use crate::ssh::Connection;
use crate::tests::{self as ssh_tests, Link, Log, SOON, Server, ServerError, Setup};

use super::{Event, Occupant, Program, Search, Shell, Size, Tmux};

// MARK: Server

/// What the server pretends.
pub struct FakeTmux {
    /// What runs next never answers.
    hangs: AtomicBool,
    /// The server doesn't even say whether it runs something.
    pub is_deaf: AtomicBool,
    /// The sessions that are there.
    sessions: Mutex<Vec<String>>,
    search: Mutex<SearchAnswer>,
    /// What the user's startup files print before a look for the program in a terminal.
    greeting: Mutex<String>,
    /// What the next clients say instead of having a session.
    complaints: Mutex<VecDeque<String>>,
    /// The clients by channel, each with the start of a line that it hasn't finished sending.
    clients: Mutex<HashMap<ChannelId, Client>>,
}

/// What the search for tmux prints, and its exit status if it ends.
#[derive(Clone)]
struct SearchAnswer {
    output: String,
    exit_status: Option<u32>,
}

#[derive(Default)]
struct Client {
    input: String,
    reply_count: u32,
}

impl Default for FakeTmux {
    fn default() -> Self {
        let search = "TERN_TMUX_FOUND=/bin/tmux\nTERN_TMUX_FOUND_VERSION=tmux 3.5a\n\
            TERN_TMUX_DONE=1\n";
        Self {
            hangs: AtomicBool::default(),
            is_deaf: AtomicBool::default(),
            sessions: Mutex::default(),
            search: Mutex::new(SearchAnswer {
                output: search.to_owned(),
                exit_status: Some(0),
            }),
            greeting: Mutex::default(),
            complaints: Mutex::default(),
            clients: Mutex::default(),
        }
    }
}

impl FakeTmux {
    /// Runs one of the scripts, if that's what the command is.
    pub fn run(
        &self,
        channel: ChannelId,
        command: &str,
        log: &Arc<Log>,
        session: &mut server::Session,
    ) -> Result<bool, ServerError> {
        let Some((script, arguments)) = command.rsplit_once("' tern ") else {
            return Ok(false);
        };
        let arguments: Vec<_> = arguments
            .split(' ')
            .map(|word| word.trim_matches('\''))
            .collect();
        let answer = |session: &mut server::Session, output: &str, status: u32| {
            session.data(channel, output.as_bytes().to_vec())?;
            session.exit_status_request(channel, status)?;
            session.eof(channel)?;
            session.close(channel)
        };
        let hangs = self.hangs.load(Ordering::SeqCst);
        let mut sessions = self.sessions.lock().unwrap();
        if script.contains("report FOUND") {
            let SearchAnswer {
                output,
                exit_status,
            } = self.search.lock().unwrap().clone();
            log.push("tmux find".to_owned());
            match exit_status {
                Some(status) => answer(session, &output, status)?,
                None => session.data(channel, output.into_bytes())?,
            }
        } else if script.contains("new-session") {
            let name = arguments[2].to_owned();
            log.push(format!("tmux start {name}"));
            if hangs {
                return Ok(true);
            }
            if let Some(complaint) = self.complaints.lock().unwrap().pop_front() {
                let output = format!("__TERN_TMUX__ created\n{complaint}\n");
                if complaint.starts_with('%') {
                    // The client may have a session all the same, or wait for the terminal.
                    session.data(channel, output.into_bytes())?;
                } else {
                    answer(session, &output, 1)?;
                }
                return Ok(true);
            }
            let start = if sessions.contains(&name) {
                "attached"
            } else {
                sessions.push(name.clone());
                "created"
            };
            self.clients
                .lock()
                .unwrap()
                .insert(channel, Client::default());
            let output = format!(
                "Welcome!\n__TERN_TMUX__ {start}\n%begin 1 1 0\n%end 1 1 0\n\
                 %session-changed $1 {name}\n"
            );
            let (handle, log) = (session.handle(), log.clone());
            tokio::spawn(async move {
                time::sleep(Duration::from_millis(20)).await;
                log.push(format!("tmux ready {name}"));
                let _ = handle.data(channel, output.into_bytes()).await;
            });
        } else if script.contains("kill-session") {
            log.push(format!("tmux end {}", arguments[2..].join(" ")));
            if !hangs {
                let (ended, others): (Vec<_>, Vec<_>) = mem::take(&mut *sessions)
                    .into_iter()
                    .partition(|name| arguments[2..].contains(&name.as_str()));
                *sessions = others;
                answer(session, &format!("\n{}\n", ended.join("\n")), 0)?;
            }
        } else if script.contains("list-sessions") {
            log.push("tmux list".to_owned());
            if !hangs {
                let output = format!("\n{}\n", sessions.join("\n"));
                answer(session, &output, 0)?;
            }
        } else if script.contains("pane_pid") {
            log.push(format!("tmux occupant {}", arguments[2]));
            let greeting = self.greeting.lock().unwrap().clone();
            if hangs {
                session.data(channel, greeting.into_bytes())?;
            } else if sessions.iter().any(|name| name == arguments[2]) {
                answer(session, &(greeting + "\nbusy\nrsync\n"), 0)?;
            } else {
                answer(session, &(greeting + "\n"), 1)?;
            }
        } else {
            return Ok(false);
        }
        Ok(true)
    }

    /// Answers a client's commands, if it's one.
    pub fn receive(
        &self,
        channel: ChannelId,
        data: &[u8],
        log: &Log,
        session: &mut server::Session,
    ) -> Result<bool, ServerError> {
        let mut clients = self.clients.lock().unwrap();
        let Some(client) = clients.get_mut(&channel) else {
            return Ok(false);
        };
        client.input += str::from_utf8(data).unwrap();
        while let Some((line, rest)) = client.input.split_once('\n') {
            let mut output = String::new();
            for command in line.split(" ; ") {
                let name = command.split(' ').next().unwrap();
                if !["refresh-client", "display-message", "capture-pane"].contains(&name) {
                    log.push(command.to_owned());
                }
                client.reply_count += 1;
                let number = client.reply_count;
                output += &format!("%begin 1 {number} 1\n");
                if command.contains("#{pane_id}") {
                    output += "%0|80|24|0|0|0|0|0|0|1|0|0|0|0|1|0|0|0|0|0|0|23||zsh|||%0\n";
                } else if command.contains("-J") {
                    output += "a prompt $\n";
                }
                output += &format!("%end 1 {number} 1\n");
            }
            session.data(channel, output.into_bytes())?;
            client.input = rest.to_owned();
        }
        Ok(true)
    }
}

// MARK: Client

const SIZE: Size = Size {
    columns: 80,
    rows: 24,
};

struct Test {
    tmux: Tmux,
    connection: Arc<Connection>,
    fake: Arc<FakeTmux>,
    refusals: Arc<AtomicUsize>,
    log: Arc<Log>,
    link: Arc<watch::Sender<Link>>,
}

impl Test {
    async fn new() -> Self {
        let setup = Setup::default();
        let (fake, refusals) = (setup.server.tmux.clone(), setup.server.refusals.clone());
        let live = setup.connect().await.unwrap();
        let connection = Arc::new(live.connection);
        Self {
            tmux: Tmux::new(connection.clone()),
            connection,
            fake,
            refusals,
            log: live.log,
            link: live.link,
        }
    }

    fn open(&self, session: &str) -> impl Future<Output = Result<Arc<Shell>, Error>> + use<> {
        self.tmux.open(&server(), session, SIZE)
    }

    fn end(
        &self,
        sessions: &[&str],
        client: Option<Arc<Shell>>,
    ) -> impl Future<Output = Result<Vec<String>, Error>> + use<> {
        let sessions: Vec<_> = sessions.iter().map(|&name| name.to_owned()).collect();
        self.tmux.end(&server(), &sessions, client)
    }

    /// Makes the next client that hasn't got a reason yet fail with this one.
    fn complain(&self, reason: &str) {
        let mut complaints = self.fake.complaints.lock().unwrap();
        complaints.push_back(reason.to_owned());
    }

    /// What ran on the tmux server, in this order.
    fn runs(&self) -> Vec<String> {
        let lines = self.log.lines().into_iter();
        lines
            .filter_map(|line| Some(line.strip_prefix("tmux ")?.to_owned()))
            .collect()
    }
}

fn server() -> super::Server {
    super::Server {
        path: "/bin/tmux".to_owned(),
        socket: "tern".to_owned(),
        foreground: 0xff_ffff,
        background: 0,
        check_interval: Duration::from_secs(30),
        history_lines: 500,
    }
}

fn code<T>(result: Result<T, Error>) -> Option<TernErrorCode> {
    result.err().map(|error| error.code)
}

/// Polls a future until the server has run something for it and it only waits for the answer.
///
/// No time passes meanwhile, if the clock is paused.
async fn poll_until_run<F>(future: &mut F, run: &str, log: &Log)
where
    F: Future + Unpin,
{
    let mut rounds_after = 0;
    for _ in 0..100_000 {
        assert!(ssh_tests::poll_once(future).await.is_none());
        task::yield_now().await;
        if log.lines().iter().any(|line| line == run) {
            rounds_after += 1;
        }
        if rounds_after == 1000 {
            return;
        }
    }
    panic!("no {run:?} in {:?}", log.lines());
}

// MARK: Shells

#[tokio::test]
async fn a_new_shell_types_resizes_and_closes() {
    let test = Test::new().await;
    let shell = ssh_tests::within(SOON, test.open("tern-1")).await.unwrap();
    assert!(!shell.is_returning());
    assert!(shell.is_active());
    shell.write(b"ls\r");
    test.log.wait_for("send-keys -t %0 -H 6c 73 d").await;
    shell.resize(Size {
        columns: 80,
        rows: 20,
    });
    test.log.wait_for("resize-window -t %0 -x 80 -y 20").await;
    shell.redraw();
    let event = ssh_tests::within(SOON, shell.read()).await;
    assert!(
        matches!(
            event,
            Event::Screen {
                is_redraw: true,
                ..
            }
        ),
        "{event:?}"
    );

    shell.close();
    let closed = Event::Closed {
        exit_status: None,
        connection_lost: false,
    };
    assert_eq!(ssh_tests::within(SOON, shell.read()).await, closed);
    test.log.wait_for("close").await;
    assert!(!shell.is_active());
    assert!(test.connection.is_active());
}

#[tokio::test]
async fn a_shell_that_was_there_brings_its_screen() {
    let test = Test::new().await;
    test.fake.sessions.lock().unwrap().push("tern-1".to_owned());
    let shell = ssh_tests::within(SOON, test.open("tern-1")).await.unwrap();
    assert!(shell.is_returning());
    let Event::Screen {
        output, is_redraw, ..
    } = ssh_tests::within(SOON, shell.read()).await
    else {
        panic!("not a screen")
    };
    assert!(String::from_utf8(output).unwrap().contains("a prompt $"));
    assert!(!is_redraw);

    // Letting go of it is enough.
    drop(shell);
    test.log.wait_for("close").await;
}

/// The loop on the server ends a client that says nothing between two looks.
#[tokio::test(start_paused = true)]
async fn a_shell_shows_signs_of_life_until_it_closes() {
    let test = Test::new().await;
    let server = super::Server {
        check_interval: Duration::from_secs(6),
        ..server()
    };
    let shell = test.tmux.open(&server, "tern-1", SIZE).await.unwrap();
    let reader = tokio::spawn({
        let shell = shell.clone();
        async move { shell.read().await }
    });
    let signs = || {
        let lines = test.log.lines().into_iter();
        lines
            .filter(|line| line.starts_with("set-option -t %0 @tern_alive"))
            .count()
    };
    time::sleep(Duration::from_secs(62)).await;
    assert_eq!(signs(), 15, "one in four seconds");
    shell.close();
    assert!(matches!(reader.await, Ok(Event::Closed { .. })));
    time::sleep(Duration::from_secs(60)).await;
    assert_eq!(signs(), 15);
}

#[tokio::test]
async fn a_failure_says_why() {
    let test = Test::new().await;
    test.complain("no space left on device");
    let error = ssh_tests::within(SOON, test.open("tern-1"))
        .await
        .err()
        .unwrap();
    let reason = "no space left on device";
    assert_eq!(error, Error::new(TernErrorCode::TmuxFailed, reason));
    test.complain("%begin 1 1 0\nduplicate session\n%error 1 1 0");
    let error = ssh_tests::within(SOON, test.open("tern-1"))
        .await
        .err()
        .unwrap();
    let reason = "duplicate session";
    assert_eq!(error, Error::new(TernErrorCode::TmuxFailed, reason));
    assert_eq!(test.runs().len(), 2, "another start wouldn't help");
}

/// From 3.7 on, a busy tmux takes the names in its commands for empty ones.
#[tokio::test(start_paused = true)]
async fn a_start_that_was_cut_short_is_tried_again() {
    let test = Test::new().await;
    let start_count = |session: &str| {
        let run = format!("start {session}");
        test.runs().iter().filter(|&other| *other == run).count()
    };
    let cut_short = "%begin 1 1 0\nambiguous option: \n%error 1 1 0";
    let no_name = "%begin 1 1 0\ncan't find session: tern-2\n%error 1 1 0";
    for (session, reason) in [("tern-1", cut_short), ("tern-2", no_name)] {
        test.complain(reason);
        // tmux's server quits after that, maybe just when the next client arrives.
        test.complain("server exited unexpectedly");
        let shell = test.open(session).await.unwrap();
        assert!(shell.is_active() && !shell.is_returning());
        assert_eq!(start_count(session), 3);
    }

    // Not forever.
    for _ in 0..10 {
        test.complain(cut_short);
    }
    let error = test.open("tern-3").await.err().unwrap();
    assert_eq!(error.code, TernErrorCode::TmuxFailed);
    assert_eq!(error.detail.trim_end(), "ambiguous option:");
    assert_eq!(start_count("tern-3"), 5);
}

/// If nobody takes its output, a client hangs, and it has some until its session is ended.
#[tokio::test(start_paused = true)]
async fn a_client_that_failed_stays_until_the_next_start_is_done() {
    let test = Test::new().await;
    test.complain("%begin 1 1 0\ncan't find session: tern-1\n%error 1 1 0");
    let _shell = test.open("tern-1").await.unwrap();
    test.log.wait_for("close").await;
    let expected = [
        "tmux start tern-1",
        "tmux start tern-1",
        "tmux ready tern-1",
        "close",
    ];
    assert_eq!(starts_and_closes(&test), expected);

    // Unless the server has no room for both.
    let test = Test::new().await;
    test.complain("%begin 1 1 0\ncan't find session: tern-1\n%error 1 1 0");
    let refuse = async {
        test.log.wait_for("tmux start tern-1").await;
        test.refusals.store(1, Ordering::SeqCst);
    };
    let (shell, ()) = tokio::join!(test.open("tern-1"), refuse);
    assert!(shell.unwrap().is_active());
    let expected = [
        "tmux start tern-1",
        "close",
        "tmux start tern-1",
        "tmux ready tern-1",
    ];
    assert_eq!(starts_and_closes(&test), expected);
}

fn starts_and_closes(test: &Test) -> Vec<String> {
    let mut lines = test.log.lines();
    lines.retain(|line| line == "close" || line.starts_with("tmux "));
    lines
}

#[tokio::test]
async fn a_lost_connection_is_not_tmuxs_fault() {
    let test = Test::new().await;
    test.fake.hangs.store(true, Ordering::SeqCst);
    let (first, second) = (test.open("tern-1"), test.open("tern-2"));
    let cut = async {
        test.log.wait_for("tmux start tern-1").await;
        test.link.send_replace(Link::Cut);
    };
    let (first, second, ()) =
        ssh_tests::within(SOON, async { tokio::join!(first, second, cut) }).await;
    assert_eq!(code(first), Some(TernErrorCode::ConnectionClosed));
    assert_eq!(code(second), Some(TernErrorCode::ConnectionClosed));

    let test = Test::new().await;
    let shell = ssh_tests::within(SOON, test.open("tern-1")).await.unwrap();
    test.link.send_replace(Link::Cut);
    let closed = Event::Closed {
        exit_status: None,
        connection_lost: true,
    };
    assert_eq!(ssh_tests::within(SOON, shell.read()).await, closed);

    // Half a search says nothing about tmux.
    let test = Test::new().await;
    *test.fake.search.lock().unwrap() = SearchAnswer {
        output: "TERN_TMUX_FOUND=/bin/tmux\n".to_owned(),
        exit_status: None,
    };
    let cut = async {
        test.log.wait_for("tmux find").await;
        test.link.send_replace(Link::Cut);
    };
    let search = test.tmux.find("", SOON * 2);
    let (search, ()) = ssh_tests::within(SOON, async { tokio::join!(search, cut) }).await;
    assert_eq!(code(search), Some(TernErrorCode::ConnectionClosed));
}

// MARK: Turns

/// Up to tmux 3.6 the server crashes if two things start or end at the same time.
#[tokio::test]
async fn one_at_a_time_in_the_order_of_the_calls() {
    let test = Test::new().await;
    let (first, gone, second) = (test.open("a"), test.open("gone"), test.open("b"));
    let ending = test.end(&["a"], None);
    let third = test.open("c");
    // Nobody waits for one that was given up.
    drop(gone);
    // Whoever is polled first has no advantage.
    let third = tokio::spawn(third);
    let ending = tokio::spawn(ending);
    let second = tokio::spawn(second);
    task::yield_now().await;
    let first = ssh_tests::within(SOON, first).await.unwrap();
    let second = ssh_tests::within(SOON, second).await.unwrap().unwrap();
    assert_eq!(
        ssh_tests::within(SOON, ending).await.unwrap().unwrap(),
        ["a"]
    );
    let third = ssh_tests::within(SOON, third).await.unwrap().unwrap();
    assert_eq!(
        test.runs(),
        [
            "start a", "ready a", "start b", "ready b", "end a", "start c", "ready c"
        ]
    );
    assert!(first.is_active() && second.is_active() && third.is_active());
}

/// The server goes on with a start that nobody waits for any more.
#[tokio::test(start_paused = true)]
async fn a_start_that_was_given_up_keeps_its_turn() {
    let test = Test::new().await;
    let mut opening = Box::pin(test.open("a"));
    poll_until_run(&mut opening, "tmux start a", &test.log).await;
    drop(opening);
    let _shell = test.open("b").await.unwrap();
    assert_eq!(test.runs(), ["start a", "ready a", "start b", "ready b"]);
    test.log.wait_for("close").await;
}

/// Whoever closes the connection after this doesn't cut off anything.
#[tokio::test]
async fn finishing_waits_for_all_but_starts_nothing() {
    let test = Test::new().await;
    let mut opening = Box::pin(test.open("a"));
    assert!(ssh_tests::poll_once(&mut opening).await.is_none());
    let (ending, waiting) = (test.end(&["a"], None), test.open("b"));
    let finishing = test.tmux.finish();
    let late = test.open("c");
    let finishing = async {
        finishing.await;
        test.runs()
    };
    let all = async { tokio::join!(opening, ending, waiting, finishing, late) };
    let (opening, ending, waiting, runs, late) = ssh_tests::within(SOON, all).await;
    assert!(opening.is_ok());
    assert_eq!(ending.unwrap(), ["a"]);
    assert_eq!(code(waiting), Some(TernErrorCode::ConnectionClosed));
    assert_eq!(code(late), Some(TernErrorCode::ConnectionClosed));
    assert_eq!(runs, ["start a", "ready a", "end a"]);
    // Something that was closed only now ends as well.
    test.end(&["a"], None).await.unwrap();
    assert_eq!(test.runs().last().unwrap(), "end a");
    assert!(test.connection.is_active());
}

/// One finds out that tmux hangs, and the others don't wait as long again.
#[tokio::test(start_paused = true)]
async fn a_hung_tmux_only_costs_time_once() {
    let test = Test::new().await;
    test.fake.hangs.store(true, Ordering::SeqCst);
    let start = Instant::now();
    let (first, second, ending) = (test.open("a"), test.open("b"), test.end(&["c"], None));
    let (first, second, ending) = tokio::join!(first, second, ending);
    assert_eq!(code(first), Some(TernErrorCode::TmuxSilent));
    assert_eq!(code(second), Some(TernErrorCode::TmuxSilent));
    assert_eq!(code(ending), Some(TernErrorCode::TmuxSilent));
    assert_eq!(start.elapsed().as_secs(), 20);
    assert_eq!(test.runs(), ["start a"]);

    // Those who come later try again, but not for long.
    let start = Instant::now();
    assert_eq!(code(test.open("b").await), Some(TernErrorCode::TmuxSilent));
    assert_eq!(
        code(test.end(&["c"], None).await),
        Some(TernErrorCode::TmuxSilent)
    );
    assert_eq!(start.elapsed().as_secs(), 6);

    test.fake.hangs.store(false, Ordering::SeqCst);
    test.open("b").await.unwrap();
    // Now it gets its time back.
    test.fake.hangs.store(true, Ordering::SeqCst);
    let start = Instant::now();
    assert_eq!(code(test.open("c").await), Some(TernErrorCode::TmuxSilent));
    assert_eq!(start.elapsed().as_secs(), 20);
}

/// Ending something tells as much about tmux as starting something.
#[tokio::test(start_paused = true)]
async fn an_end_finds_out_about_a_hung_tmux_too() {
    let test = Test::new().await;
    test.fake.hangs.store(true, Ordering::SeqCst);
    let start = Instant::now();
    let (ending, opening) = (test.end(&["a"], None), test.open("b"));
    let (ending, opening) = tokio::join!(ending, opening);
    assert_eq!(code(ending), Some(TernErrorCode::TmuxSilent));
    assert_eq!(code(opening), Some(TernErrorCode::TmuxSilent));
    assert_eq!(start.elapsed().as_secs(), 10);
    assert_eq!(test.runs(), ["end a"]);
    let start = Instant::now();
    assert_eq!(code(test.open("b").await), Some(TernErrorCode::TmuxSilent));
    assert_eq!(start.elapsed().as_secs(), 3);

    test.fake.hangs.store(false, Ordering::SeqCst);
    test.end(&["a"], None).await.unwrap();
    test.fake.hangs.store(true, Ordering::SeqCst);
    let start = Instant::now();
    assert_eq!(code(test.open("b").await), Some(TernErrorCode::TmuxSilent));
    assert_eq!(start.elapsed().as_secs(), 20);
}

/// Whoever waits for such a server would hold up all the others.
#[tokio::test(start_paused = true)]
async fn a_server_that_ignores_commands_counts_as_a_hung_tmux() {
    let test = Test::new().await;
    test.fake.is_deaf.store(true, Ordering::SeqCst);
    let start = Instant::now();
    let (opening, ending) = (test.open("a"), test.end(&["b"], None));
    let (opening, ending) = tokio::join!(opening, ending);
    assert_eq!(code(opening), Some(TernErrorCode::TmuxSilent));
    assert_eq!(code(ending), Some(TernErrorCode::TmuxSilent));
    assert_eq!(start.elapsed().as_secs(), 20);
    test.log.wait_for("close").await;
}

/// tmux gets less time after it didn't answer, but a slow connection still gets enough.
#[tokio::test(start_paused = true)]
async fn a_slow_connection_does_not_count_as_a_hung_tmux() {
    let (client, stream) = ssh_tests::slow_link(Duration::from_secs(1), usize::MAX);
    let host = Server::default();
    let fake = host.tmux.clone();
    ssh_tests::serve(ssh_tests::server_config(), host, stream);
    let connection = Connection::open(
        client,
        || {},
        ssh_tests::login(ssh_tests::p384()),
        ssh_tests::trusting(),
    )
    .await
    .unwrap();
    let tmux = Tmux::new(Arc::new(connection));
    fake.hangs.store(true, Ordering::SeqCst);
    let opened = tmux.open(&server(), "tern-1", SIZE).await;
    assert_eq!(code(opened), Some(TernErrorCode::TmuxSilent));

    fake.hangs.store(false, Ordering::SeqCst);
    let start = Instant::now();
    tmux.open(&server(), "tern-1", SIZE).await.unwrap();
    assert!(start.elapsed() > Duration::from_secs(3));
}

/// tmux didn't take that long: the app was suspended.
#[tokio::test(start_paused = true)]
async fn tmux_gets_its_time_back_after_a_suspension() {
    let suspension = Duration::from_secs(300);
    let test = Test::new().await;
    let mut opening = Box::pin(test.open("tern-1"));
    poll_until_run(&mut opening, "tmux start tern-1", &test.log).await;
    time::advance(suspension).await;
    opening.await.unwrap();

    // That doesn't make it endless.
    test.fake.hangs.store(true, Ordering::SeqCst);
    let mut listing = Box::pin(test.tmux.sessions(&server()));
    poll_until_run(&mut listing, "tmux list", &test.log).await;
    time::advance(suspension).await;
    let resumed = Instant::now();
    assert_eq!(code(listing.await), Some(TernErrorCode::TmuxSilent));
    assert_eq!(resumed.elapsed().as_secs(), 10);
}

// MARK: Commands

#[tokio::test]
async fn ending_a_session_lets_go_of_its_client_first() {
    let test = Test::new().await;
    let shell = ssh_tests::within(SOON, test.open("tern-1")).await.unwrap();
    let ending = test.end(&["tern-1", "tern-2"], Some(shell.clone()));
    assert!(shell.is_active(), "it isn't this call's turn yet");
    // Until the client's channel is closed, the server may have no room for another.
    test.refusals.store(2, Ordering::SeqCst);
    assert_eq!(ssh_tests::within(SOON, ending).await.unwrap(), ["tern-1"]);
    assert!(!shell.is_active());

    // Without a client, nothing is about to make room.
    test.refusals.store(1, Ordering::SeqCst);
    assert_eq!(
        code(ssh_tests::within(SOON, test.end(&["tern-2"], None)).await),
        Some(TernErrorCode::ChannelRefused)
    );

    // Without a session to end, it only lets go.
    let shell = ssh_tests::within(SOON, test.open("tern-3")).await.unwrap();
    let nothing = ssh_tests::within(SOON, test.end(&[], Some(shell.clone()))).await;
    assert!(nothing.unwrap().is_empty());
    assert!(!shell.is_active());
    assert_eq!(
        test.runs()
            .iter()
            .filter(|run| run.starts_with("end"))
            .count(),
        1
    );
}

#[tokio::test(start_paused = true)]
async fn a_full_server_is_not_asked_forever() {
    let test = Test::new().await;
    let shell = test.open("tern-1").await.unwrap();
    test.refusals.store(usize::MAX, Ordering::SeqCst);
    let start = Instant::now();
    let ended = test.end(&["tern-1"], Some(shell)).await;
    assert_eq!(code(ended), Some(TernErrorCode::ChannelRefused));
    assert_eq!(start.elapsed().as_secs(), 2);
}

#[tokio::test(start_paused = true)]
async fn a_search_ends_one_way_or_another() {
    let test = Test::new().await;
    let limit = Duration::from_secs(10);
    let program = Program {
        path: "/bin/tmux".to_owned(),
        version: "3.5a".to_owned(),
    };
    let expected = Search {
        is_conclusive: true,
        found: Some(program),
        custom: None,
    };
    assert_eq!(test.tmux.find("", limit).await.unwrap(), expected);

    // Something that the shell's startup files began keeps the channel open.
    let found = test.fake.search.lock().unwrap().output.clone();
    *test.fake.search.lock().unwrap() = SearchAnswer {
        output: format!("{}\n{found}", "x".repeat(700_000)),
        exit_status: None,
    };
    let start = Instant::now();
    assert_eq!(test.tmux.find("", limit).await.unwrap(), expected);
    assert_eq!(start.elapsed().as_secs(), 10);

    // A menu, or a shell that can't read the search.
    for exit_status in [None, Some(1)] {
        *test.fake.search.lock().unwrap() = SearchAnswer {
            output: "Press any key".to_owned(),
            exit_status,
        };
        assert_eq!(test.tmux.find("", limit).await.unwrap(), Search::default());
    }

    test.connection.close();
    assert_eq!(
        code(test.tmux.find("", limit).await),
        Some(TernErrorCode::ConnectionClosed)
    );
}

#[tokio::test(start_paused = true)]
async fn asks_about_sessions() {
    let test = Test::new().await;
    assert!(test.tmux.sessions(&server()).await.unwrap().is_empty());
    let _shell = test.open("tern-1").await.unwrap();
    assert_eq!(test.tmux.sessions(&server()).await.unwrap(), ["tern-1"]);
    assert_eq!(
        test.tmux.occupant(&server(), "tern-1").await.unwrap(),
        Occupant::Program("rsync".to_owned())
    );
    assert_eq!(
        code(test.tmux.occupant(&server(), "tern-2").await),
        Some(TernErrorCode::TmuxFailed)
    );

    test.fake.hangs.store(true, Ordering::SeqCst);
    let start = Instant::now();
    assert_eq!(
        code(test.tmux.sessions(&server()).await),
        Some(TernErrorCode::TmuxSilent)
    );
    assert_eq!(
        code(test.tmux.occupant(&server(), "tern-1").await),
        Some(TernErrorCode::TmuxSilent)
    );
    assert_eq!(
        start.elapsed().as_secs(),
        10 + 3,
        "somebody waits for the second answer before they can close a tab"
    );
}

/// The user's startup files can print anything, also what Tern waits for.
#[tokio::test(start_paused = true)]
async fn only_believes_a_look_that_worked() {
    let test = Test::new().await;
    let _shell = test.open("tern-1").await.unwrap();
    for greeting in ["idle\n", "busy\nvim\n"] {
        greeting.clone_into(&mut test.fake.greeting.lock().unwrap());
        let failed = test.tmux.occupant(&server(), "tern-2").await;
        assert_eq!(
            code(failed),
            Some(TernErrorCode::TmuxFailed),
            "{greeting:?}"
        );
        test.fake.hangs.store(true, Ordering::SeqCst);
        let silent = test.tmux.occupant(&server(), "tern-1").await;
        assert_eq!(
            code(silent),
            Some(TernErrorCode::TmuxSilent),
            "{greeting:?}"
        );
        test.fake.hangs.store(false, Ordering::SeqCst);
    }
    "idle\n".clone_into(&mut test.fake.greeting.lock().unwrap());
    assert_eq!(
        test.tmux.occupant(&server(), "tern-1").await.unwrap(),
        Occupant::Program("rsync".to_owned())
    );
}
