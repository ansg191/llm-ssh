//! The command lines that talk to tmux on a server, and what they print.
//!
//! Every command line parses the same in sh, bash, zsh and fish, whichever is the user's login
//! shell. That takes scripts without `\\` and `\'`, the two escapes that fish knows in between
//! single quotes.

use crate::error;

use super::server::{Program, Search, Server, Size};

/// Comes on a line of its own before anything from tmux, followed by `attached` or `created`.
///
/// Whatever comes before it is from the user's shell startup files.
pub const MARKER: &str = "__TERN_TMUX__";

/// The option of a session that changes with every sign of life from Tern.
pub const SIGN_OF_LIFE: &str = "@tern_alive";

/// Looks for tmux without starting it. `$1` is a path to look at as well.
///
/// The PATH of a command over SSH is often shorter than the one in a terminal, so usual places
/// come after it: Homebrew, MacPorts, pkgsrc, Nix, and what people build themselves.
///
/// The empty line, here and in the other scripts, ends one that the shell's startup files may have
/// left open.
const FIND: &str = r##"
echo
report() { echo "TERN_TMUX_$1=$2"; echo "TERN_TMUX_$1_VERSION=$("$2" -V 2>/dev/null)"; }
t=$(command -v tmux 2>/dev/null)
case $t in /*) ;; *) t= ;; esac
for d in /usr/bin /usr/local/bin /opt/homebrew/bin /opt/local/bin \
/home/linuxbrew/.linuxbrew/bin /usr/pkg/bin /run/current-system/sw/bin \
"$HOME/.nix-profile/bin" "$HOME/.local/bin" "$HOME/bin"; do
  [ -n "$t" ] && break
  [ -f "$d/tmux" ] && [ -x "$d/tmux" ] && t=$d/tmux
done
[ -n "$t" ] && report FOUND "$t"
c=$1
case $c in "~/"*) c=$HOME/${c#"~/"} ;; esac
[ -n "$c" ] && [ -f "$c" ] && [ -x "$c" ] && report CUSTOM "$c"
echo TERN_TMUX_DONE=1
"##;

/// Attaches to the session `$3` in control mode, or makes it if it isn't there.
///
/// `$4` and `$5` are its size, `$6` runs in it, `$7` is the check interval in seconds, and `$8` the
/// style of its windows.
///
/// A phone can vanish while output is on its way, and sshd may take hours to notice. Up to tmux 3.7
/// the program can then hang until somebody reads that output, and it still does when sshd is gone.
/// Killing tmux's client is the only thing that helps, and does the session no harm. So a loop next
/// to the client does that when the signs of life stop, and so does whoever attaches next. The loop
/// goes by its own parent, since tmux 3.7 doesn't list a client that is stuck on its way out, and
/// the client's process ID may belong to something else once it's gone.
///
/// Up to tmux 3.6 the server crashes, and takes all sessions with it, if a session starts or ends,
/// or a client goes away, just when a client in control mode connects. So an old client has to be
/// gone before the new one starts, and clients start and sessions end one after the other. If it
/// doesn't go, the start fails, and the session stays as it is.
///
/// Only the clients in the first list are old. One that comes later may belong to a start that has
/// overtaken this one. Without a list, for example because the user has too many processes, nobody
/// knows, and the start fails as well.
///
/// A busy server may cut an answer short, so an ID at the end of a line shows that it's complete.
/// Only tmux 3.7 and later do that, so it's safe to attach if no list was complete. They may also
/// cut short the name of the new session, and then make one without a name. That one is of no use
/// to anybody, so the next start of a new session ends it.
///
/// The style is what tmux answers programs that ask for the terminal's colors. It isn't drawn.
/// Without the limit on messages, tmux would keep a log of everything that was typed, passwords
/// included.
///
/// The session gets its size only once it's there: before that, a fixed size as a setting for all
/// windows crashes tmux 3.3 to 3.5. With a fixed size, attaching doesn't shrink it.
const START: &str = r##"
unset TMUX TMUX_PANE
start=created left=
if "$1" -L "$2" has-session -t "=$3" 2>/dev/null; then
  start=attached
  n=0 old=none
  while [ $n -lt 40 ]; do
    now=" $({ "$1" -L "$2" list-clients -t "=$3" \
      -F "#{client_control_mode}:#{client_pid}" 2>/dev/null && echo all; } |
      sed "s/^\$/cut:/" | tr "\n" " ")"
    case $now in
    *": "*) ;;
    *" all ")
      if [ "$old" = none ]; then
        old=
        for c in $now; do
          case $c in 1:*) old="$old $c"; kill -9 "${c#1:}" 2>/dev/null ;; esac
        done
      fi
      left=
      for c in $old; do
        case $now in *" $c "*) left=1 ;; esac
      done
      [ -n "$left" ] || break ;;
    *)
      left=1
      if ! "$1" -L "$2" has-session -t "=$3" 2>/dev/null; then left=; break; fi ;;
    esac
    n=$((n+1))
    sleep 0.05 2>/dev/null || sleep 1
  done
else
  for s in $("$1" -L "$2" list-sessions \
    -F "#{session_name}:#{session_id}" 2>/dev/null | grep "^:."); do
    "$1" -L "$2" kill-session -t "${s#:}" 2>/dev/null
  done
fi
echo; echo "__TERN_TMUX__ $start"
if [ -n "$left" ]; then echo "an old client may still be attached"; exit 1; fi
(
  me=$(exec sh -c "echo \$PPID")
  last=none
  while sleep "$7"; do
    if [ -r "/proc/$me/stat" ]; then
      p=$(cat "/proc/$me/stat")
      p=${p##*") "}
      p=${p#* }
      p=${p%% *}
    else
      p=$(ps -o ppid= -p "$me" | tr -d " ")
    fi
    [ "$p" = $$ ] || exit
    now=$("$1" -L "$2" list-clients -t "=$3" \
      -F "#{@tern_alive} #{client_pid}" 2>/dev/null |
      sed -n -e "/[0-9]\$/!s/.*/cut/p" -e "/ $$\$/p")
    case $now in *cut*) continue ;; esac
    [ "$now" = "$last" ] && kill -9 $$
    last=$now
  done
) </dev/null >/dev/null 2>&1 &
if [ $start = attached ]; then
  exec "$1" -L "$2" -N -u -C attach-session -t "=$3"
fi
exec "$1" -L "$2" -f /dev/null -u -C start-server \; \
set-option -s message-limit 0 \; \
set-option -g default-terminal xterm-256color \; \
set-option -g window-style "$8" \; \
new-session -s "$3" -x "$4" -y "$5" /bin/sh -c "$6" \; \
resize-window -t "=$3:" -x "$4" -y "$5"
"##;

/// Runs in a new session: the user's login shell, without a sign that it is inside tmux.
///
/// So `tmux` typed in a tab means the user's own server, and programs don't wrap their escape
/// sequences for a tmux that isn't drawing the screen. The sh of FreeBSD only knows `-l` since 13.5
/// and 14.3.
const SHELL: &str = r##"
unset TMUX TMUX_PANE TERM_PROGRAM TERM_PROGRAM_VERSION
export COLORTERM=truecolor
s=${SHELL:-/bin/sh}
case ${s##*/} in
sh) "$s" -l -n -c : </dev/null >/dev/null 2>&1 && exec "$s" -l; exec "$s" ;;
bash|dash|ash|zsh|fish|ksh|ksh93|mksh|nu|xonsh) exec "$s" -l ;;
*) exec "$s" ;;
esac
"##;

/// Prints the names of all sessions.
///
/// Fails if tmux doesn't say, but not if there's nothing to say because its server isn't running.
/// A server that is there but out of reach, for example for lack of permission, is a failure.
/// A session that is missing here counts as gone, so if a busy server cuts a line short, it's asked
/// again. The last line keeps the shell from dropping empty ones before it. What comes on the
/// standard error isn't part of the list: some systems print a warning for every program. So only a
/// second try says why the first one failed, and if that one works, the server has just started.
const LIST: &str = r##"
echo
unset TMUX
n=0
while [ $n -lt 5 ]; do
  if a=$("$1" -L "$2" list-sessions -F "#{session_name}:#{session_id}" 2>/dev/null &&
    echo ":\$0"); then
    if ! echo "$a" | grep -qv ":[$][0-9][0-9]*$"; then
      echo "$a" | sed "s/:[$][0-9]*$//"
      exit 0
    fi
  else
    a=$("$1" -L "$2" list-sessions 2>&1) || case $a in
    *"no server running"*|*"error connecting"*"No such file"*) exit 0 ;;
    *) exit 1 ;;
    esac
  fi
  n=$((n+1))
done
exit 1
"##;

/// Ends the sessions from `$3` on, and prints the names of those that were there.
///
/// Fails if one of them may still be there, after it has tried them all.
const END: &str = r##"
echo
unset TMUX
t=$1 l=$2 status=0
shift 2
for s; do
  if e=$("$t" -L "$l" kill-session -t "=$s" 2>&1); then
    echo "$s"
  else
    case $e in
    *"find session: $s"*|*"no server running"*|*"error connecting"*"No such file"*) ;;
    *) status=1 ;;
    esac
  fi
done
exit $status
"##;

/// Finds out which program has the terminal of the session `$3`.
///
/// Prints "idle" while that's the shell, else "busy" and the program's name on the next line. Fails
/// if it can't tell, but not if the program is gone before its name is known.
///
/// tmux itself only knows the name, and for a script that's the shell's. A busy server may leave
/// out its answer, so it gets a few tries. Complaints are left out, since they'd look like the
/// name.
const OCCUPANT: &str = r##"
echo
exec 2>/dev/null
unset TMUX
n=0 p=
while [ -z "$p" ] && [ $n -lt 5 ]; do
  p=$("$1" -L "$2" display-message -p -t "=$3:" "#{pane_pid}")
  n=$((n+1))
done
case $p in ""|*[!0-9]*) exit 1 ;; esac
if [ -r "/proc/$p/stat" ]; then
  g=$(cat "/proc/$p/stat")
  set -- ${g##*") "}
  g=$6
else
  g=$(ps -o tpgid= -p "$p" | tr -d " ")
fi
case $g in ""|0|*[!0-9]*) exit 1 ;; esac
if [ "$g" = "$p" ]; then echo idle; exit 0; fi
echo busy
if [ -r "/proc/$g/comm" ]; then
  cat "/proc/$g/comm"
else
  c=$(ps -o comm= -p "$g")
  echo "${c##*/}"
fi
exit 0
"##;

/// Single-quotes a string, for a shell or for tmux itself.
#[must_use]
pub fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

/// The command line that runs a script with `arguments` from `$1` on.
fn script(script: &str, arguments: &[&str]) -> String {
    let words = ["/bin/sh", "-c", &quote(script.trim_ascii()), "tern"].map(str::to_owned);
    let arguments = arguments.iter().map(|argument| quote(argument));
    let words: Vec<_> = words.into_iter().chain(arguments).collect();
    words.join(" ")
}

/// The command line that looks for tmux, also at a path that the user gave.
#[must_use]
pub fn find(custom_path: &str) -> String {
    script(FIND, &[custom_path]) + " </dev/null"
}

impl Server {
    /// The command line of a client in control mode for a session.
    #[must_use]
    pub fn start_command(&self, session: &str, size: Size) -> String {
        let style = format!("fg=#{:06x},bg=#{:06x}", self.foreground, self.background);
        self.script(
            START,
            &[
                session,
                &size.columns.to_string(),
                &size.rows.to_string(),
                SHELL.trim_ascii(),
                &self.check_interval.as_secs().max(1).to_string(),
                &style,
            ],
        )
    }

    /// The command line that lists the sessions, for [`names`] to read.
    #[must_use]
    pub fn list_command(&self) -> String {
        self.script(LIST, &[])
    }

    /// The command line that ends sessions and what runs in them, for [`names`] to read.
    #[must_use]
    pub fn end_command(&self, sessions: &[String]) -> String {
        let sessions: Vec<_> = sessions.iter().map(String::as_str).collect();
        self.script(END, &sessions)
    }

    /// The command line that asks about the program in a session, for [`occupant`] to read.
    #[must_use]
    pub fn occupant_command(&self, session: &str) -> String {
        self.script(OCCUPANT, &[session])
    }

    fn script(&self, text: &str, arguments: &[&str]) -> String {
        script(
            text,
            &[&[self.path.as_str(), &self.socket], arguments].concat(),
        )
    }
}

/// Reads what the search for tmux printed. `None` if it didn't get to its end.
///
/// Other lines are ignored.
#[must_use]
pub fn search_result(output: &str) -> Option<Search> {
    let value = |name: &str| {
        output.lines().rev().find_map(|line| {
            line.strip_prefix("TERN_TMUX_")?
                .strip_prefix(name)?
                .strip_prefix('=')
        })
    };
    let program = |path, version| {
        Some(Program {
            path: value(path)?.to_owned(),
            version: error::printable(value(version)?.strip_prefix("tmux ")?),
        })
    };
    value("DONE")?;
    Some(Search {
        is_conclusive: true,
        found: program("FOUND", "FOUND_VERSION"),
        custom: program("CUSTOM", "CUSTOM_VERSION"),
    })
}

/// Whether tmux couldn't start a session only because its server was too busy.
///
/// Then a name in [`START`] came out empty: that of an option, or that of the session, which is
/// missed afterwards.
#[must_use]
pub fn is_cut_short(failure: &str, session: &str) -> bool {
    failure.trim_end().ends_with(':') || failure == format!("can't find session: {session}")
}

/// The names of sessions in what a command printed.
#[must_use]
pub fn names(output: &str) -> Vec<String> {
    let lines = output.lines().filter(|line| !line.is_empty());
    lines.map(str::to_owned).collect()
}

/// The program that has a terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Occupant {
    /// The shell waits at its prompt.
    Shell,
    /// Something else, by its name. The name is empty if nobody knows it.
    Program(String),
}

/// Reads who has a terminal. `None` if the output doesn't say.
#[must_use]
pub fn occupant(output: &str) -> Option<Occupant> {
    let mut lines = output.lines().filter(|line| !line.is_empty());
    // The name after "busy" can be anything, even "idle".
    let is_busy = lines.clone().any(|line| line == "busy");
    if is_busy {
        let name = lines.skip_while(|&line| line != "busy").nth(1);
        return Some(Occupant::Program(error::printable(
            name.unwrap_or_default(),
        )));
    }
    lines.any(|line| line == "idle").then_some(Occupant::Shell)
}

#[cfg(test)]
mod tests {
    use std::fs::{self, Permissions};
    use std::os::unix;
    use std::path::Path;
    use std::process::{self, Child, Command, Output};
    use std::time::Duration;
    use std::{env, thread};

    use super::*;

    fn program(path: &str, version: &str) -> Option<Program> {
        Some(Program {
            path: path.to_owned(),
            version: version.to_owned(),
        })
    }

    fn server() -> Server {
        Server {
            path: "/opt/it's here/tmux".to_owned(),
            socket: "tern".to_owned(),
            foreground: 0xe6_e8eb,
            background: 0x0b_0d10,
            check_interval: Duration::from_secs(30),
        }
    }

    /// Runs a command line with a script in tmux's place.
    ///
    /// The script finds in `$n` how often it was asked for a list.
    fn run(name: &str, stand_in: &str, command: impl Fn(&Server) -> String) -> Output {
        use std::os::unix::fs::PermissionsExt as _;

        let directory = env::temp_dir().join(format!("tern-{}-{name}", process::id()));
        fs::create_dir(&directory).unwrap();
        let path = directory.join("tmux");
        let count = "case \"$3\" in list-*) echo >>\"$0.lists\" ;; esac\n\
            n=$(grep -c '' \"$0.lists\" 2>/dev/null)";
        fs::write(&path, format!("#!/bin/sh\n{count}\n{stand_in}\n")).unwrap();
        fs::set_permissions(&path, Permissions::from_mode(0o700)).unwrap();
        let server = Server {
            path: path.to_str().unwrap().to_owned(),
            ..server()
        };
        let mut sh = Command::new("/bin/sh");
        let output = sh.args(["-c", &command(&server)]).output().unwrap();
        fs::remove_dir_all(&directory).unwrap();
        output
    }

    fn start_command(server: &Server) -> String {
        let server = Server {
            check_interval: Duration::from_secs(1),
            ..server.clone()
        };
        let size = Size {
            columns: 80,
            rows: 24,
        };
        server.start_command("tern-1", size)
    }

    #[test]
    fn quotes_for_every_shell() {
        assert_eq!(quote("it's"), r"'it'\''s'");
        assert_eq!(quote(""), "''");
        let command = server().end_command(&["one".to_owned(), "two".to_owned()]);
        assert!(command.starts_with("/bin/sh -c '"));
        assert!(
            command.ends_with(r"' tern '/opt/it'\''s here/tmux' 'tern' 'one' 'two'"),
            "{command}"
        );
    }

    /// In single quotes, fish changes these two, and the other shells don't.
    #[test]
    fn scripts_have_nothing_that_fish_reads_differently() {
        for script in [FIND, START, SHELL, LIST, END, OCCUPANT] {
            assert!(
                !script.contains(r"\\") && !script.contains(r"\'"),
                "{script}"
            );
        }
    }

    /// The sh of a system can be any of these, and ksh is the pickiest.
    #[test]
    #[cfg_attr(miri, ignore = "runs a shell")]
    fn every_shell_can_read_the_scripts() {
        let shells = ["sh", "bash", "dash", "zsh", "ksh"].map(|name| format!("/bin/{name}"));
        let installed = shells.iter().filter(|shell| fs::exists(shell).unwrap());
        for shell in installed {
            for script in [FIND, START, SHELL, LIST, END, OCCUPANT] {
                let output = Command::new(shell)
                    .args(["-n", "-c", script])
                    .output()
                    .unwrap();
                let complaint = String::from_utf8_lossy(&output.stderr);
                assert!(output.status.success(), "{shell}: {complaint}\n{script}");
            }
        }
    }

    #[test]
    fn a_client_gets_all_it_needs() {
        let size = Size {
            columns: 80,
            rows: 24,
        };
        let command = server().start_command("tern-1", size);
        assert!(command.contains(&format!("echo \"{MARKER} $start\"")));
        assert!(command.contains(&format!("#{{{SIGN_OF_LIFE}}}")));
        assert!(command.contains("'tern' 'tern-1' '80' '24' 'unset TMUX"));
        assert!(
            command.ends_with("' '30' 'fg=#e6e8eb,bg=#0b0d10'"),
            "{command}"
        );
    }

    /// The one that comes later belongs to a start that has overtaken this one.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_start_only_ends_the_clients_that_were_there() {
        let start = || Command::new("sleep").arg("60").spawn().unwrap();
        let [old, terminal, new]: [Child; 3] = [start(), start(), start()];
        // The first list is cut short.
        let stand_in = format!(
            "case $3.$n in\n\
            list-clients.1) echo ;;\n\
            list-clients.2) echo 1:{old}; echo 0:{terminal} ;;\n\
            list-clients.3) echo 1:{old}; echo 0:{terminal}; echo 1:{new} ;;\n\
            list-clients.*) echo 0:{terminal}; echo 1:{new} ;;\n\
            -N.*) echo \"$n lists\" ;;\n\
            esac",
            old = old.id(),
            terminal = terminal.id(),
            new = new.id(),
        );
        let output = run("start", &stand_in, start_command);
        let mut children = [old, terminal, new];
        let have_ended = children
            .each_mut()
            .map(|child| child.try_wait().unwrap().is_some());
        for child in &mut children {
            child.kill().unwrap();
            child.wait().unwrap();
        }
        assert_eq!(have_ended, [true, false, false]);
        let text = String::from_utf8(output.stdout).unwrap();
        assert_eq!(text, format!("\n{MARKER} attached\n4 lists\n"));
    }

    /// Up to tmux 3.6, that could crash the server.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_start_never_joins_an_old_client() {
        let start = |name: &str, lists: &str| {
            let stand_in = format!(
                "case $3 in\n\
                has-session) [ '{name}' != gone ] || [ ${{n:-0}} = 0 ] ;;\n\
                list-clients) {lists} ;;\n\
                -N) echo joined ;;\n\
                esac"
            );
            let output = run(&format!("start-{name}"), &stand_in, start_command);
            let text = String::from_utf8(output.stdout).unwrap();
            let text = text.strip_prefix(&format!("\n{MARKER} attached\n"));
            (output.status.success(), text.unwrap().to_owned())
        };
        let mut old = Command::new("sleep").arg("60").spawn().unwrap();
        let client = format!("echo 1:{}", old.id());
        // What was complete last still counts.
        let once = |then: &str| format!("if [ $n = 1 ]; then {client}; else {then}; fi");
        let (cut, fails) = (once("echo"), once("exit 1"));
        // Each of them waits as long as it can.
        let results = thread::scope(|scope| {
            let start = &start;
            [
                ("stays", &*client),
                ("stays-cut", &cut),
                ("stays-fails", &fails),
                ("fails", "exit 1"),
                ("gone", "exit 1"),
                ("cut", "echo"),
            ]
            .map(|(name, lists)| scope.spawn(move || start(name, lists)))
            .map(|start| start.join().unwrap())
        });
        old.wait().unwrap();
        let failure = || (false, "an old client may still be attached\n".to_owned());
        let joined = || (true, "joined\n".to_owned());
        let [stays, stays_cut, stays_fails, fails, gone, cut] = results;
        assert_eq!(
            [stays, stays_cut, stays_fails, fails],
            [(); 4].map(|()| failure())
        );
        assert_eq!(
            [gone, cut],
            [joined(), joined()],
            "without a session, tmux says so, and one that cuts its lists short doesn't crash"
        );
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_list_is_complete_or_fails() {
        let list = |name: &str, stand_in: &str| {
            let output = run(name, stand_in, Server::list_command);
            let text = String::from_utf8(output.stdout).unwrap();
            output.status.success().then(|| names(&text))
        };
        let both = "echo 'tern-1:$0'; echo 'tern-2:$13'";
        let expected = Some(vec!["tern-1".to_owned(), "tern-2".to_owned()]);
        assert_eq!(list("whole", both), expected);
        // Some systems do that for every program.
        let warning = "echo 'tmux: no version information available' >&2";
        assert_eq!(list("warning", &format!("{warning}\n{both}")), expected);
        for cut in [
            "echo 'tern-1:$0'; echo",
            "echo; echo 'tern-2:$13'",
            "echo 'tern-1:'",
        ] {
            let sometimes = format!("if [ $n -lt 3 ]; then {cut}; else {both}; fi");
            assert_eq!(list("sometimes", &sometimes), expected, "{cut}");
            assert_eq!(list("always", cut), None, "{cut}");
        }

        for nothing in [
            "no server running on /tmp/tern",
            "error connecting to /tmp/tern (No such file or directory)",
        ] {
            let stand_in = format!("{warning}\necho '{nothing}' >&2; exit 1");
            assert_eq!(list("nothing", &stand_in), Some(vec![]), "{nothing}");
        }
        assert_eq!(list("broken", &format!("{warning}\nexit 1")), None);
        let refusal = "echo 'error connecting to /tmp/tern (Permission denied)' >&2; exit 1";
        assert_eq!(list("refused", refusal), None);
        // The server starts just after the first try.
        let late = format!("if [ $n = 1 ]; then echo 'no server running' >&2; exit 1; fi\n{both}");
        assert_eq!(list("late", &late), expected);
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn an_end_fails_if_a_session_may_still_be_there() {
        let sessions = ["tern-1", "tern-2", "tern-3"].map(str::to_owned);
        let end = |name: &str, failure: &str| {
            let stand_in = format!("[ \"$5\" = '=tern-2' ] || exit 0\n{failure}\nexit 1");
            let output = run(name, &stand_in, |server| server.end_command(&sessions));
            let ended = names(&String::from_utf8(output.stdout).unwrap());
            assert_eq!(ended, ["tern-1", "tern-3"], "goes on after {failure:?}");
            output.status.success()
        };
        for gone in [
            "can\\'t find session: tern-2",
            "no server running on /tmp/tern",
            "error connecting to /tmp/tern \\(No such file or directory\\)",
        ] {
            assert!(end("gone", &format!("echo {gone} >&2")), "{gone}");
        }
        for unclear in [
            "echo 'error connecting to /tmp/tern (Permission denied)' >&2",
            "echo 'server exited unexpectedly' >&2",
            "",
        ] {
            assert!(!end("unclear", unclear), "{unclear}");
        }
        // Nothing is there to run.
        let output = run("missing", "", |server| {
            let path = "/nowhere/tmux".to_owned();
            let server = Server {
                path,
                ..server.clone()
            };
            server.end_command(&sessions)
        });
        assert!(!output.status.success());
    }

    /// `ps` and `cat` complain if the program is gone by then, and on some systems everything
    /// that runs prints a warning.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_complaint_is_not_the_name_of_a_program() {
        let look = |name: &str, last: &str| {
            // Nothing in /proc has these numbers, so the script asks `ps`.
            let stand_in = format!(
                "case $* in\n\
                *pane_pid*) echo 99999998 ;;\n\
                *tpgid*) echo 99999999 ;;\n\
                *comm*) echo 'ps: no version information available' >&2; {last} ;;\n\
                esac"
            );
            let output = run(&format!("name-{name}"), &stand_in, |server| {
                let tmux = Path::new(&server.path);
                unix::fs::symlink(tmux, tmux.with_file_name("ps")).unwrap();
                let directory = quote(tmux.parent().unwrap().to_str().unwrap());
                let command = server.occupant_command("tern-1");
                format!("PATH={directory}:$PATH {command} 2>&1")
            });
            assert!(output.status.success());
            occupant(&String::from_utf8(output.stdout).unwrap())
        };
        let program = |name: &str| Some(Occupant::Program(name.to_owned()));
        assert_eq!(look("named", "echo /usr/bin/vim"), program("vim"));
        assert_eq!(look("gone", "exit 1"), program(""));
    }

    #[test]
    fn reads_what_the_search_prints() {
        let output = "Rocky Linux release 9\n\
            TERN_TMUX_FOUND=/usr/bin/tmux\n\
            TERN_TMUX_FOUND_VERSION=tmux 2.7\r\n\
            TERN_TMUX_CUSTOM=/opt/a=b/tmux\n\
            TERN_TMUX_CUSTOM_VERSION=tmux 3.5a\n\
            TERN_TMUX_DONE=1\n";
        let expected = Search {
            is_conclusive: true,
            found: program("/usr/bin/tmux", "2.7"),
            custom: program("/opt/a=b/tmux", "3.5a"),
        };
        assert_eq!(search_result(output), Some(expected));
        assert_eq!(
            search_result(&output[..output.len() - 18]),
            None,
            "cut off before the end, so there may be more"
        );
        assert_eq!(search_result(""), None);
        // Something else with that name.
        let other = "TERN_TMUX_FOUND=/bin/tmux\nTERN_TMUX_FOUND_VERSION=\nTERN_TMUX_DONE=1\n";
        let nothing = Search {
            is_conclusive: true,
            found: None,
            custom: None,
        };
        assert_eq!(search_result(other), Some(nothing));
    }

    #[test]
    fn knows_a_start_that_was_cut_short() {
        for (failure, expected) in [
            ("ambiguous option:", true),
            ("duplicate session: ", true),
            ("can't find session: tern-1", true),
            ("an old client may still be attached", false),
            ("can't find session: tern-2", false),
            ("invalid option: message-limit", false),
            ("no space for a new pane", false),
            ("", false),
        ] {
            assert_eq!(is_cut_short(failure, "tern-1"), expected, "{failure:?}");
        }
    }

    #[test]
    fn reads_names() {
        assert_eq!(names("\ntern-1\r\ntern-2\n"), ["tern-1", "tern-2"]);
        assert!(names("\n").is_empty());
    }

    #[test]
    fn reads_which_program_has_a_terminal() {
        let program = |name: &str| Some(Occupant::Program(name.to_owned()));
        for (output, expected) in [
            ("idle\n", Some(Occupant::Shell)),
            ("busy\nrsync\n", program("rsync")),
            ("motd\nbusy\nrsync\n", program("rsync")),
            ("busy\nidle\n", program("idle")),
            ("busy\n", program("")),
            ("", None),
        ] {
            assert_eq!(occupant(output), expected, "from {output:?}");
        }
    }
}
