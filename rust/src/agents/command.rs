//! The command lines that look after agents on a server, and what they print.
//!
//! The `remote` module says what keeps the scripts readable for every shell.
//!
//! Every agent has a directory that only the user can read:
//! - `in`: a named pipe that is the agent's stdin.
//! - `out` and `err`: all that it wrote to stdout and stderr.
//! - `sent`: what Tern sent it, a line each: how long `out` was at the time, a key and the message.
//! - `name`, `folder` and `command`: what was started, and where.
//! - `pid`: the process that holds the agent, and `exit`: what the agent exited with, once it has.
//! - `foreground`: is there if the agent ends with its connection, since there is no tmux.
//! - `reader`: the process that is attached to it. There is only one at a time.
//! - `lock`, `turn`, and a `beat.*` for every connection: for the scripts among themselves.

use serde::Serialize;

use crate::{error, remote};

/// Starts a line that is from a script, not from an agent or from the user's startup files.
pub const MARKER: &str = "__TERN_AGENT__";

/// The start of every script that works with the directories: where they are, and whether the
/// process that holds the agent in the directory `$1` is still there.
///
/// Its process ID may belong to something else by now, but nothing else has the directory among its
/// arguments. The empty line ends one that the shell's startup files may have left open.
const COMMON: &str = r##"
echo
unset TMUX TMUX_PANE CDPATH
root=${XDG_STATE_HOME:-$HOME/.local/state}/tern/agents
alive() {
  p=$(cat "$1/pid" 2>/dev/null)
  case $p in ""|*[!0-9]*) return 1 ;; esac
  if [ -r "/proc/$p/cmdline" ]; then
    a=$(tr "\0" " " <"/proc/$p/cmdline" 2>/dev/null)
  else
    a=$(ps -ww -o args= -p "$p" 2>/dev/null)
  fi
  case $a in *"$1"*) return 0 ;; esac
  return 1
}
nap() { sleep 0.1 2>/dev/null || sleep 1; }
"##;

/// Looks for programs by their names, without starting them.
///
/// The PATH of a command over SSH is often shorter than the one in a terminal, so it asks the login
/// shell for its own. Many people only set it for interactive shells, so usual places come after
/// it.
const FIND: &str = r##"
echo
s=${SHELL:-/bin/sh}
l=$("$s" -l -c env </dev/null 2>/dev/null | sed -n "s/^PATH=//p" | tail -n 1)
PATH=${l:+$l:}$PATH:/usr/local/bin:/opt/homebrew/bin:/opt/local/bin
PATH=$PATH:/home/linuxbrew/.linuxbrew/bin:/run/current-system/sw/bin
PATH=$PATH:$HOME/.nix-profile/bin:$HOME/.local/bin:$HOME/bin:$HOME/.opencode/bin
PATH=$PATH:$HOME/.bun/bin:$HOME/.cargo/bin:$HOME/.npm-global/bin:$HOME/.local/share/pnpm
PATH=$PATH:$HOME/Library/pnpm:$HOME/.volta/bin
for n; do
  p=$(command -v "$n" 2>/dev/null)
  case $p in /*) printf "__TERN_AGENT__ found %s\n" "$n $p" ;; esac
done
echo "__TERN_AGENT__ done"
"##;

/// Prints the full path of the folder `$1`, and the names of the folders in it.
const FOLDERS: &str = r##"
echo
unset CDPATH
f=$1
case $f in ""|"~") f=$HOME ;; "~/"*) f=$HOME/${f#"~/"} ;; esac
cd "$f" 2>/dev/null || { echo "__TERN_AGENT__ no-folder"; exit 1; }
printf "__TERN_AGENT__ folder %s\n" "$(pwd)"
for n in * .[!.]*; do
  case $n in *"
"*) continue ;; esac
  [ -d "$n" ] && printf "/%s\n" "$n"
done
echo "__TERN_AGENT__ done"
"##;

/// Runs in the background for as long as the agent does. `$1` is the agent's directory.
///
/// The pipe is open for reading and writing here, so the agent never sees the end of its input,
/// whoever comes and goes. When this is told to stop, it closes the pipe, which is how an agent
/// learns that it's over. Most then save what they have and exit. One that doesn't is ended, and
/// that may be a child of the shell.
///
/// It only writes down how the agent ended if that was the agent's own doing. One that was stopped,
/// by the end of its connection, say, counts as gone, so that Tern starts it again.
///
/// The agent gets the environment that it would have in a terminal. Many people only set their API
/// keys and their PATH for interactive shells, so this asks one for its variables. The agent itself
/// doesn't run in that shell: startup files may print something, read the input or never end. After
/// ten seconds, or if the answer makes no sense, the agent gets what a login shell has. The
/// variables are never written to a file, since there may be secrets among them. Some belong to the
/// shell that reads them, and can't be set.
///
/// The directory of the agent's own program comes last in its PATH: one from npm needs the `node`
/// that is next to it.
pub(super) const HOLDER: &str = r##"
unset TMUX TMUX_PANE TERM_PROGRAM TERM_PROGRAM_VERSION
d=$1
trap "" HUP
cd "$(cat "$d/folder")" || { echo 1 >"$d/exit"; exit 1; }
exec 3<>"$d/in"
echo $$ >"$d/pid"
s=${SHELL:-/bin/sh}
case ${s##*/} in
bash|dash|ash|zsh|fish|ksh|ksh93|mksh) l=-l ;;
*) l= ;;
esac
e=
[ -n "$l" ] && e=$(
  {
    "$s" $l -i -c "/bin/sh -c \"unset PWD OLDPWD; echo; echo : __TERN_ENV__; export -p\"" \
      </dev/null 2>/dev/null 3>&- &
    a=$!
    (sleep 10; kill -9 $(pgrep -P $a) $a) >/dev/null 2>&1 3>&- &
    k=$!
    wait $a
    kill $k
    echo
    echo : __TERN_END__
  } 2>/dev/null | LC_ALL=C sed -nE -e "/^: __TERN_END__/q" \
    -e "/^(export|declare)( -[a-zA-Z]+)? (UID|EUID|PPID|SHELLOPTS|BASHOPTS)=/d" \
    -e "/^: __TERN_ENV__/,\$p"
)
[ -n "$e" ] && (eval "$e") >/dev/null 2>&1 && eval "$e" && l=
stop=
trap "stop=1" TERM
"$s" $l -c "$(cat "$d/command")" <"$d/in" >>"$d/out" 2>>"$d/err" 3>&- &
a=$!
wait $a
r=$?
if [ -n "$stop" ]; then
  exec 3>&-
  (sleep 5; a="$(pgrep -P $a) $a"; kill $a; sleep 3; kill -9 $a) >/dev/null 2>&1 &
  k=$!
  wait $a
  kill $k 2>/dev/null
  exit
fi
echo $r >"$d/exit"
"##;

/// Makes the directory for the agent `$3`, and starts it in the tmux `$1` with the socket `$2`.
///
/// `$4` is the agent's name, `$5` the folder it works in, `$6` its command line and `$7` the script
/// that holds it. Without a tmux, the agent starts once somebody attaches.
///
/// The tmux server is one of its own, apart from the one with the user's shells. Nobody attaches to
/// it in control mode, so starting and ending something there can't crash it: see `START` in the
/// `tmux` module.
const START: &str = r##"
f=$5
case $f in ""|"~") f=$HOME ;; "~/"*) f=$HOME/${f#"~/"} ;; esac
f=$(cd "$f" 2>/dev/null && pwd) || { echo "__TERN_AGENT__ no-folder"; exit 1; }
d=$root/$3
fail() { rm -rf "$d"; printf "__TERN_AGENT__ failed %s\n" "$1"; exit 1; }
mkdir -p "$root" 2>/dev/null
mkdir -m 700 "$d" 2>/dev/null || { echo "__TERN_AGENT__ failed can not write to $root"; exit 1; }
mkfifo -m 600 "$d/in" 2>/dev/null || fail "can not make a pipe in $root"
: >"$d/out" && : >"$d/err" && : >"$d/sent" || fail "can not write to $root"
printf "%s\n" "$4" >"$d/name"
printf "%s\n" "$f" >"$d/folder"
printf "%s\n" "$6" >"$d/command"
if [ -z "$1" ]; then
  : >"$d/foreground"
else
  e=$("$1" -L "$2" -f /dev/null new-session -d -s "$3" /bin/sh -c "$7" tern "$d" 2>&1) ||
    fail "$e"
  n=0
  until [ -s "$d/pid" ] || [ -s "$d/exit" ]; do
    n=$((n+1))
    [ $n -lt 100 ] || fail "tmux did not start it"
    nap
  done
fi
printf "__TERN_AGENT__ started %s\n" "$f"
"##;

/// Prints what the agent `$1` writes, from byte `$2` on, and passes on to it what comes in.
///
/// First comes all that was sent to it, then how long the output is and how many seconds ago the
/// agent wrote to it. `$3` is the script that holds an agent without tmux, and
/// `$4` how many seconds may pass without a sign of life.
///
/// A line of input is a key and a message. One whose key was there before isn't sent again. An
/// empty line is a sign of life. A phone can vanish without a word, and sshd may take hours to
/// notice, so without such signs this ends by itself.
///
/// The turn keeps two connections from writing into each other's lines: a pipe only keeps short
/// ones in one piece. The lock keeps `sent` and the length of the output in step. It's another one
/// because an agent that doesn't read can hold up a turn for good, and attaching mustn't wait for
/// that.
///
/// A message that is among those that were sent also has to arrive, all of it. So from there on,
/// nothing ends the process that passes it on, even if the connection does.
///
/// An agent whose holder is gone without a word counts as gone, after a restart of the server, say.
///
/// Whoever attaches last is the only one who can talk to the agent. All that was sent is only told
/// at the start, so anybody else would miss it. The one from before ends, and says so.
///
/// The end of the agent, or of its directory, is the last thing this prints, and by then nothing
/// else writes to the same output.
///
/// Tern can't tell stderr from stdout, and takes all that comes for the agent's output. So nothing
/// may go to stderr here. On a Mac, for example, the shell would print there which of its processes
/// was ended.
const ATTACH: &str = r##"
exec 2>/dev/null
d=$root/$1
gone() { echo "__TERN_AGENT__ gone"; exit 1; }
[ -p "$d/in" ] || gone
h=
if [ -e "$d/foreground" ] && ! [ -s "$d/exit" ]; then
  [ -e "$d/pid" ] && gone
  /bin/sh -c "$3" tern "$d" </dev/null >/dev/null 2>&1 &
  h=$!
  p=$h
elif ! alive "$d" && ! [ -s "$d/exit" ]; then
  gone
fi
take() {
  n=0
  until mkdir "$d/$1" 2>/dev/null; do
    [ -d "$d" ] || return
    o=$(cat "$d/$1/pid" 2>/dev/null)
    n=$((n+1))
    if [ -n "$o" ]; then
      kill -0 "$o" 2>/dev/null || rm -rf "$d/$1"
    elif [ $n -gt 20 ]; then
      rm -rf "$d/$1"
    fi
    nap
  done
  /bin/sh -c "echo \$PPID" >"$d/$1/pid"
}
reader() { cat "$d/reader" 2>/dev/null; }
b=$d/beat.$$
exec 4<&0 </dev/null
take lock
echo $$ >"$d/reader"
echo "__TERN_AGENT__ sent"
cat "$d/sent"
o=$(($(wc -c <"$d/out")))
rm -rf "$d/lock"
a=
m=$(date -r "$d/out" +%s 2>/dev/null) && a=$(($(date +%s)-m))
echo "__TERN_AGENT__ out $o $a"
(
  k=0
  while IFS= read -r l; do
    if [ -z "$l" ]; then
      k=$((k+1))
      echo $k >"$b"
      continue
    fi
    take turn
    if ! grep -q "^[0-9]* ${l%% *} " "$d/sent"; then
      exec 5>"$d/in"
      trap "" TERM
      take lock
      if [ "$(reader)" = $$ ]; then
        o=$(($(wc -c <"$d/out")))
        printf "%s %s\n" "$o" "$l" >>"$d/sent"
        rm -rf "$d/lock"
        printf "%s\n" "${l#* }" >&5
      else
        rm -rf "$d/lock"
      fi
      exec 5>&-
      trap - TERM
    fi
    rm -rf "$d/turn"
    kill -0 $$ || exit
  done
  echo end >"$b"
) <&4 >/dev/null 2>&1 &
r=$!
exec 4<&-
tail -c "+$(($2+1))" -f "$d/out" 2>/dev/null &
t=$!
last= quiet=0 end=
while :; do
  sleep 1
  if [ -s "$d/exit" ]; then sleep 1; end=exit; break; fi
  [ -p "$d/in" ] || { end=gone; break; }
  if ! kill -0 "$p" 2>/dev/null; then
    [ -s "$d/exit" ] && continue
    end=gone
    break
  fi
  case $(reader) in ""|$$) ;; *) end=taken; break ;; esac
  now=$(cat "$b" 2>/dev/null)
  [ "$now" = end ] && break
  if [ "$now" = "$last" ]; then quiet=$((quiet+1)); else quiet=0; fi
  last=$now
  [ $quiet -lt "$4" ] || break
done
kill $t $r 2>/dev/null
wait $t 2>/dev/null
rm -f "$b"
if [ "$end" != exit ] && [ -n "$h" ]; then
  kill $h 2>/dev/null
  wait $h
fi
case $end in
gone|taken) echo; echo "__TERN_AGENT__ $end" ;;
exit)
  echo
  echo "__TERN_AGENT__ exit $(cat "$d/exit") $(($(wc -c <"$d/out")))"
  tail -c 2000 "$d/err" ;;
esac
"##;

/// Prints for every agent whether it runs, its name and its folder.
const LIST: &str = r##"
for d in "$root"/*; do
  [ -p "$d/in" ] || continue
  if [ -s "$d/exit" ]; then
    r=ended
  elif alive "$d"; then
    r=running
  else
    r=ended
  fi
  echo "__TERN_AGENT__ agent ${d##*/} $r"
  cat "$d/name" "$d/folder"
done
echo "__TERN_AGENT__ done"
"##;

/// Ends the agents `$1` and so on, and deletes their directories.
const STOP: &str = r##"
for i; do
  d=$root/$i
  alive "$d" && kill "$p" 2>/dev/null
done
status=0
for i; do
  d=$root/$i
  n=0
  while alive "$d"; do
    n=$((n+1))
    if [ $n -gt 110 ]; then kill -9 "$p" 2>/dev/null; nap; break; fi
    nap
  done
  rm -rf "$d" || status=1
done
[ $status = 0 ] && echo "__TERN_AGENT__ done"
exit $status
"##;

/// The time between two signs of life. The server gives up after a few that didn't come.
pub(super) const SECONDS_BETWEEN_SIGNS: u64 = 25;
/// How many seconds the server waits for one.
const PATIENCE: u64 = 90;

/// The command line that looks for programs with these names.
#[must_use]
pub fn find(names: &[&str]) -> String {
    remote::script(FIND, names) + " </dev/null"
}

/// The command line that lists what is in a folder.
#[must_use]
pub fn folders(path: &str) -> String {
    remote::script(FOLDERS, &[path]) + " </dev/null"
}

/// What it takes to start an agent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Start {
    /// Names the agent's directory and its tmux session. See [`is_valid_id`].
    pub id: String,
    /// The agent's name, for people.
    pub name: String,
    /// Where it works. `~` is the user's home.
    pub folder: String,
    /// The command line that speaks ACP, for the user's shell.
    pub command: String,
    /// The tmux that it runs in, or `None` to end it with its connection.
    pub tmux: Option<Tmux>,
}

/// The tmux server that keeps agents.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Tmux {
    /// Where tmux is.
    pub path: String,
    /// The name of the server's socket.
    pub socket: String,
}

/// Whether an ID can name a directory and nothing outside of Tern's own.
#[must_use]
pub fn is_valid_id(id: &str) -> bool {
    let is_plain = |c: char| c.is_ascii_alphanumeric() || c == '-';
    !id.is_empty() && id.len() <= 100 && id.chars().all(is_plain) && !id.starts_with('-')
}

/// The words of a command line, without their quotes. `None` if it takes a shell to run it, since
/// it has several commands.
fn words(command: &str) -> Option<Vec<String>> {
    let mut words = Vec::new();
    let mut word: Option<String> = None;
    let mut open_quote = None;
    let mut chars = command.chars();
    while let Some(c) = chars.next() {
        match open_quote {
            Some(quote) if c == quote => open_quote = None,
            None if c == '\'' || c == '"' => {
                open_quote = Some(c);
                word.get_or_insert_default();
            }
            None | Some('"') if c == '\\' => word.get_or_insert_default().extend(chars.next()),
            None if ";&|()\n".contains(c) => return None,
            None if c.is_whitespace() => words.extend(word.take()),
            _ => word.get_or_insert_default().push(c),
        }
    }
    words.extend(word);
    Some(words)
}

/// Whether a word in front of a program sets a variable for it.
fn is_assignment(word: &str) -> bool {
    word.split_once('=').is_some_and(|(name, _)| {
        !name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
    })
}

/// The command line for the login shell, so that a program finds what is installed next to it.
///
/// `env` is there for variables that the command sets: `exec` would take one for the program. It
/// only knows programs, so anything else is left to the shell as it is.
fn launch_command(command: &str) -> String {
    let program = words(command)
        .and_then(|words| words.into_iter().find(|word| !is_assignment(word)))
        .filter(|program| !["cd", "command", "eval", "exec"].contains(&program.as_str()));
    let Some(program) = program else {
        return command.to_owned();
    };
    let directory = program
        .rsplit_once('/')
        .map(|(directory, _)| directory)
        .filter(|directory| directory.starts_with('/'));
    match directory {
        Some(directory) => {
            let directory = remote::quote(directory);
            format!("exec env PATH=\"$PATH\":{directory} {command}")
        }
        None => format!("exec env {command}"),
    }
}

impl Start {
    /// The command line that starts the agent.
    #[must_use]
    pub fn command_line(&self) -> String {
        let (path, socket) = match &self.tmux {
            Some(tmux) => (tmux.path.as_str(), tmux.socket.as_str()),
            None => ("", ""),
        };
        let command = launch_command(&self.command);
        remote::script(
            &format!("{}{START}", COMMON.trim_end()),
            &[
                path,
                socket,
                &self.id,
                &self.name,
                &self.folder,
                &command,
                HOLDER.trim_ascii(),
            ],
        ) + " </dev/null"
    }
}

/// The command line that reads what an agent wrote from `offset` on, and sends it what comes in.
#[must_use]
pub fn attach(id: &str, offset: u64) -> String {
    attach_for(id, offset, PATIENCE)
}

fn attach_for(id: &str, offset: u64, patience: u64) -> String {
    remote::script(
        &format!("{}{ATTACH}", COMMON.trim_end()),
        &[
            id,
            &offset.to_string(),
            HOLDER.trim_ascii(),
            &patience.to_string(),
        ],
    )
}

/// The command line that lists the agents.
#[must_use]
pub fn list() -> String {
    remote::script(&format!("{}{LIST}", COMMON.trim_end()), &[]) + " </dev/null"
}

/// The command line that ends agents and deletes what they left.
#[must_use]
pub fn stop(ids: &[&str]) -> String {
    remote::script(&format!("{}{STOP}", COMMON.trim_end()), ids) + " </dev/null"
}

/// What follows the marker in a line from a script.
#[must_use]
pub fn marked(line: &str) -> Option<&str> {
    line.strip_prefix(MARKER)?.strip_prefix(' ')
}

fn is_done(output: &str) -> bool {
    output.lines().any(|line| marked(line) == Some("done"))
}

/// A program that was found, by the name that was asked for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Program {
    pub name: String,
    pub path: String,
}

/// Reads which programs were found. `None` if the search didn't get to its end.
#[must_use]
pub fn programs(output: &str) -> Option<Vec<Program>> {
    let program = |line| {
        let (name, path) = marked(line)?.strip_prefix("found ")?.split_once(' ')?;
        Some(Program {
            name: name.to_owned(),
            path: path.to_owned(),
        })
    };
    is_done(output).then(|| output.lines().filter_map(program).collect())
}

/// A folder and the names of those in it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Folder {
    pub path: String,
    pub folders: Vec<String>,
}

/// Reads what is in a folder. `None` if nobody can look into it.
#[must_use]
pub fn folder(output: &str) -> Option<Folder> {
    let mut lines = output.lines();
    let path = lines.find_map(|line| marked(line)?.strip_prefix("folder "))?;
    let names = lines.filter_map(|line| line.strip_prefix('/'));
    is_done(output).then(|| Folder {
        path: path.to_owned(),
        folders: names.map(str::to_owned).collect(),
    })
}

/// Why an agent didn't start.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum StartFailure {
    /// There is no such folder, or the user may not enter it.
    FolderMissing,
    /// The server says why.
    Explained { reason: String },
    /// The server doesn't say why, or the script didn't get to its end.
    Unexplained,
}

/// Reads how a start went, and returns the full path of the folder.
pub fn started(output: &str) -> Result<String, StartFailure> {
    let mut reason = String::new();
    let lines = output.lines().filter_map(marked);
    for line in lines {
        if let Some(folder) = line.strip_prefix("started ") {
            return Ok(folder.to_owned());
        } else if line == "no-folder" {
            return Err(StartFailure::FolderMissing);
        } else if let Some(failure) = line.strip_prefix("failed ") {
            reason = error::printable(failure);
        }
    }
    Err(if reason.is_empty() {
        StartFailure::Unexplained
    } else {
        StartFailure::Explained { reason }
    })
}

/// An agent that Tern started on the server.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Held {
    pub id: String,
    pub is_running: bool,
    pub name: String,
    pub folder: String,
}

/// Reads the list of agents. `None` if it isn't complete.
#[must_use]
pub fn held(output: &str) -> Option<Vec<Held>> {
    let mut agents = Vec::new();
    let mut lines = output.lines();
    while let Some(line) = lines.next() {
        let Some((id, state)) = marked(line)
            .and_then(|line| line.strip_prefix("agent "))
            .and_then(|line| line.split_once(' '))
        else {
            continue;
        };
        agents.push(Held {
            id: id.to_owned(),
            is_running: state == "running",
            name: lines.next()?.to_owned(),
            folder: lines.next()?.to_owned(),
        });
    }
    is_done(output).then_some(agents)
}

/// Whether all agents have ended.
#[must_use]
pub fn have_stopped(output: &str) -> bool {
    is_done(output)
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};
    use std::process::{Child, ChildStdin, Command, Stdio};
    use std::sync::mpsc::{self, Receiver};
    use std::time::{Duration, Instant};
    use std::{env, fs, io, process, thread};

    use super::*;

    /// Answers every line, and says so when its input ends.
    const ECHO: &str =
        "/bin/sh -c 'while IFS= read -r l; do printf \"got %s\\n\" \"$l\"; done; echo bye'";

    /// A home on a server, with nothing else in it.
    struct Home(PathBuf);

    impl Home {
        fn new(name: &str) -> Self {
            let home = env::temp_dir().join(format!("tern-agents-{}-{name}", process::id()));
            fs::create_dir(&home).unwrap();
            Self(home.canonicalize().unwrap())
        }

        fn shell(&self, command: &str) -> Command {
            let mut sh = Command::new("/bin/sh");
            sh.args(["-c", command])
                .env("HOME", &self.0)
                .env("SHELL", "/bin/sh")
                .env_remove("XDG_STATE_HOME");
            sh
        }

        fn run(&self, command: &str) -> String {
            String::from_utf8(self.shell(command).output().unwrap().stdout).unwrap()
        }

        fn start(&self, command: &str) -> String {
            let start = Start {
                id: "one".to_owned(),
                name: "it's an agent".to_owned(),
                folder: "~".to_owned(),
                command: command.to_owned(),
                tmux: None,
            };
            started(&self.run(&start.command_line())).unwrap()
        }

        /// Starts it as tmux would, but without needing one here.
        fn start_in_background(&self, command: &str) -> Child {
            self.start_in_background_with("/bin/sh", command)
        }

        /// Does the same for a user who has another shell.
        fn start_in_background_with(&self, shell: &str, command: &str) -> Child {
            self.start(command);
            let directory = self.directory();
            fs::remove_file(directory.join("foreground")).unwrap();
            let holder = Command::new("/bin/sh")
                .args(["-c", HOLDER, "tern", directory.to_str().unwrap()])
                .env("HOME", &self.0)
                .env("SHELL", shell)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            wait_until(|| fs::read(directory.join("pid")).is_ok_and(|pid| !pid.is_empty()));
            holder
        }

        fn directory(&self) -> PathBuf {
            self.0.join(".local/state/tern/agents/one")
        }

        fn attach(&self, offset: u64, patience: u64) -> Attached {
            use std::io::Read as _;

            // Tern gets both in one stream, so nothing may turn up in there by surprise.
            let (mut output, writer) = io::pipe().unwrap();
            let mut child = self
                .shell(&attach_for("one", offset, patience))
                .stdin(Stdio::piped())
                .stdout(writer.try_clone().unwrap())
                .stderr(writer)
                .spawn()
                .unwrap();
            let (sender, received) = mpsc::channel();
            thread::spawn(move || {
                let mut buffer = [0; 4096];
                while let Ok(count @ 1..) = output.read(&mut buffer) {
                    if sender.send(buffer[..count].to_vec()).is_err() {
                        break;
                    }
                }
            });
            Attached {
                input: child.stdin.take(),
                child,
                received,
                output: String::new(),
            }
        }
    }

    impl Drop for Home {
        fn drop(&mut self) {
            // A test that fails would leave its agent running.
            self.run(&stop(&["one"]));
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    struct Attached {
        child: Child,
        input: Option<ChildStdin>,
        received: Receiver<Vec<u8>>,
        output: String,
    }

    impl Attached {
        fn send(&mut self, text: &str) {
            use std::io::Write as _;

            let input = self.input.as_mut().unwrap();
            input.write_all(text.as_bytes()).unwrap();
        }

        /// Waits for `text`, and returns all that came so far.
        fn wait_for(&mut self, text: &str) -> &str {
            while !self.output.contains(text) {
                let bytes = self
                    .received
                    .recv_timeout(Duration::from_secs(20))
                    .unwrap_or_else(|_| panic!("no {text:?} in {:?}", self.output));
                self.output.push_str(&String::from_utf8(bytes).unwrap());
            }
            &self.output
        }

        /// Closes its input, as the end of a channel does, and waits for its end.
        fn let_go(mut self) -> String {
            self.input = None;
            self.end()
        }

        fn end(mut self) -> String {
            wait_until(|| self.child.try_wait().unwrap().is_some());
            while let Ok(bytes) = self.received.recv_timeout(Duration::from_secs(20)) {
                self.output.push_str(&String::from_utf8(bytes).unwrap());
            }
            self.output
        }
    }

    fn wait_until(mut condition: impl FnMut() -> bool) {
        let start = Instant::now();
        while !condition() {
            assert!(start.elapsed() < Duration::from_secs(20), "took too long");
            thread::sleep(Duration::from_millis(20));
        }
    }

    fn scripts() -> Vec<String> {
        let common = [START, ATTACH, LIST, STOP].map(|script| format!("{COMMON}{script}"));
        let others = [FIND, FOLDERS, HOLDER].map(str::to_owned);
        common.into_iter().chain(others).collect()
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a shell")]
    fn every_shell_can_read_the_scripts() {
        let scripts = scripts();
        let scripts: Vec<_> = scripts.iter().map(String::as_str).collect();
        remote::tests::assert_readable(&scripts);
    }

    #[test]
    fn an_id_stays_in_its_directory() {
        for (id, expected) in [
            ("tern-agent-1a2b", true),
            ("", false),
            ("..", false),
            ("a/b", false),
            ("-rf", false),
            ("a b", false),
        ] {
            assert_eq!(is_valid_id(id), expected, "{id:?}");
        }
    }

    #[test]
    fn a_program_finds_its_neighbors() {
        for (command, directory) in [
            ("/opt/a/bin/goose acp", Some("'/opt/a/bin'")),
            ("'/opt/a b/goose' acp", Some("'/opt/a b'")),
            (r"'/opt/it'\''s/goose' acp", Some(r"'/opt/it'\''s'")),
            (r"/opt/a\ b/goose acp", Some("'/opt/a b'")),
            (r#"'/opt/a'"\\"'b/goose' acp"#, Some(r#"'/opt/a'"\\"'b'"#)),
            ("A=/x/y B='1 2' /opt/a/goose acp", Some("'/opt/a'")),
            ("goose acp", None),
            ("MODE=plan goose /etc/acp", None),
        ] {
            let path = directory.map(|directory| format!("PATH=\"$PATH\":{directory} "));
            let expected = format!("exec env {}{command}", path.unwrap_or_default());
            assert_eq!(launch_command(command), expected);
        }
    }

    #[test]
    fn a_command_for_the_shell_stays_as_it_is() {
        for command in [
            "cd /tmp && goose acp",
            "set -a; . ./keys; goose acp",
            "(goose acp)",
            "exec goose acp",
            "goose acp 2>&1",
        ] {
            assert_eq!(launch_command(command), command);
        }
        let quoted = "goose --note 'a && b; c' x\\;y \"(z)\"";
        assert_eq!(launch_command(quoted), format!("exec env {quoted}"));
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn an_agent_can_take_more_than_one_command() {
        let home = Home::new("compound");
        home.start("cd / && NAME=x /bin/sh -c 'echo \"$NAME in $(pwd)\"'");
        let output = home.attach(0, 60).end();
        assert!(
            output.contains("x in /\n\n__TERN_AGENT__ exit 0 "),
            "{output}"
        );
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_command_can_set_variables() {
        let home = Home::new("variables");
        home.start("GREETING='hello there' /bin/sh -c 'echo \"$GREETING\"'");
        let output = home.attach(0, 60).end();
        assert!(
            output.contains("hello there\n\n__TERN_AGENT__ exit 0 "),
            "{output}"
        );
    }

    /// What an agent prints that starts with these startup files.
    fn output_with_startup_files(name: &str, files: &str, command: &str) -> String {
        let home = Home::new(name);
        fs::write(home.0.join(".bash_profile"), files).unwrap();
        let mut holder = home.start_in_background_with("/bin/bash", command);
        let output = home.attach(0, 60).end();
        holder.wait().unwrap();
        output
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn an_agent_has_the_variables_of_a_terminal() {
        let files = r#"
            echo "Welcome!"
            read -r line
            export UID
            case $- in *i*)
                export TERN_KEY="it's \"a\" \$key
            in two lines"
                export PATH="$PATH:/only/in/a/terminal" ;;
            esac
        "#;
        let command = r#"/bin/sh -c 'echo "$TERN_KEY"; echo "$PATH"; pwd; read -r l; echo "$l"'"#;
        let home = Home::new("interactive");
        fs::write(home.0.join(".bash_profile"), files).unwrap();
        let mut holder = home.start_in_background_with("/bin/bash", command);
        let mut attached = home.attach(0, 60);
        attached.send("1 for the agent\n");
        let output = attached.end();
        holder.wait().unwrap();

        assert!(
            output.contains("it's \"a\" $key\n            in two lines\n"),
            "{output}"
        );
        assert!(output.contains(":/only/in/a/terminal:/bin\n"), "{output}");
        let folder = home.0.to_str().unwrap();
        assert!(
            output.contains(&format!("\n{folder}\nfor the agent\n")),
            "{output}"
        );
        assert!(!output.contains("Welcome!"), "{output}");
    }

    /// The agent starts all the same if an interactive shell is of no use.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn startup_files_can_not_keep_an_agent_from_starting() {
        for (name, trouble) in [
            ("hangs", "sleep 60"),
            ("exits", "exit 1"),
            ("lingers", "sleep 60 & exec true"),
        ] {
            let files = format!("export TERN_KEY=login\ncase $- in *i*) {trouble} ;; esac\n");
            let start = Instant::now();
            let output =
                output_with_startup_files(name, &files, "/bin/sh -c 'echo \"<$TERN_KEY>\"'");
            assert!(output.contains("<login>\n"), "{name}: {output}");
            assert!(start.elapsed() < Duration::from_secs(30), "{name}");
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn finds_programs_and_folders() {
        use std::os::unix::fs::PermissionsExt as _;

        let home = Home::new("find");
        let path = home.0.join(".opencode/bin/tern-test-agent");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::create_dir(home.0.join("it's a folder")).unwrap();
        fs::write(&path, "").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();

        let output = home.run(&find(&["tern-test-agent", "tern-no-such-agent"]));
        let expected = Program {
            name: "tern-test-agent".to_owned(),
            path: path.to_str().unwrap().to_owned(),
        };
        assert_eq!(programs(&output), Some(vec![expected]));
        assert_eq!(programs("__TERN_AGENT__ found fx /bin/fx\n"), None, "cut");

        let home_path = home.0.to_str().unwrap().to_owned();
        let expected = Folder {
            path: home_path,
            folders: vec!["it's a folder".to_owned(), ".opencode".to_owned()],
        };
        assert_eq!(folder(&home.run(&folders("~"))), Some(expected));
        assert_eq!(folder(&home.run(&folders("~/nowhere"))), None);
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_start_says_why_it_failed() {
        let home = Home::new("fail");
        let start = |folder: &str, path: &str| {
            let start = Start {
                id: "one".to_owned(),
                name: "fx".to_owned(),
                folder: folder.to_owned(),
                command: "fx acp".to_owned(),
                tmux: Some(Tmux {
                    path: path.to_owned(),
                    socket: "tern-test".to_owned(),
                }),
            };
            started(&home.run(&start.command_line()))
        };
        let missing = start("~/nowhere", "tmux");
        assert_eq!(missing, Err(StartFailure::FolderMissing));
        let failure = start("~", "/nowhere/tmux");
        let Err(StartFailure::Explained { reason }) = failure else {
            panic!("{failure:?}");
        };
        assert!(reason.contains("/nowhere/tmux"), "{reason}");
        assert!(!home.directory().exists(), "a failure leaves nothing");
    }

    /// The agent goes on while nobody is there, and a message that is sent again counts once.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn an_agent_outlives_a_connection() {
        let home = Home::new("outlives");
        let mut holder = home.start_in_background(ECHO);
        let mut first = home.attach(0, 60);
        first.wait_for("__TERN_AGENT__ out 0 ");
        first.send("k1 {\"a\": \"\\\\n it's\"}\n\nk2 two\n");
        first.wait_for("got two\n");
        assert!(!first.let_go().contains("bye"));

        let mut second = home.attach(4, 60);
        let output = second.wait_for("got two\n");
        let lines: Vec<_> = output.lines().collect();
        let message = "{\"a\": \"\\\\n it's\"}";
        assert_eq!(lines[1], "__TERN_AGENT__ sent");
        assert_eq!(lines[2], format!("0 k1 {message}"));
        assert!(lines[3].ends_with(" k2 two"), "{output}");
        let size = format!("got {message}\ngot two\n").len();
        let start = format!("__TERN_AGENT__ out {size} ");
        let seconds = lines[4].strip_prefix(&start).unwrap();
        let quiet_for: u32 = seconds.parse().unwrap();
        assert!(quiet_for < 20, "{output}");
        assert_eq!(lines[5..], [message, "got two"], "from the offset on");
        second.send("k2 two\nk3 three\n");
        let output = second.wait_for("got three\n");
        assert_eq!(output.matches("got two\n").count(), 1, "{output}");
        second.let_go();

        let agents = held(&home.run(&list())).unwrap();
        let expected = Held {
            id: "one".to_owned(),
            is_running: true,
            name: "it's an agent".to_owned(),
            folder: home.0.to_str().unwrap().to_owned(),
        };
        assert_eq!(agents, [expected]);

        let output = home.run(&stop(&["one"]));
        assert!(have_stopped(&output), "{output}");
        assert!(holder.wait().unwrap().success());
        assert!(!home.directory().exists());
        assert_eq!(held(&home.run(&list())), Some(vec![]));
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn long_messages_stay_whole_when_another_connection_takes_over() {
        let home = Home::new("long");
        // Prints how long each line is.
        let mut holder = home.start_in_background(
            "/bin/sh -c 'while IFS= read -r l; do echo \"${#l} ${l%%x*}\"; done'",
        );
        let messages = |index: usize| -> String {
            let numbers = 0..5;
            numbers
                .map(|n| format!("k{index}-{n} {index}{n}{}\n", "x".repeat(30_000)))
                .collect()
        };
        let mut first = home.attach(0, 60);
        first.send(&messages(0));
        first.wait_for("30002 00\n");
        // This one doesn't know which of them arrived, so it sends them again.
        let mut second = home.attach(0, 60);
        second.send(&(messages(0) + &messages(1)));
        wait_until(|| {
            let output = fs::read_to_string(home.directory().join("out")).unwrap();
            output.lines().count() == 10
        });
        let output = fs::read_to_string(home.directory().join("out")).unwrap();
        let mut lines: Vec<_> = output.lines().collect();
        lines.sort_unstable();
        let expected: Vec<_> = (0..2)
            .flat_map(|index| (0..5).map(move |n| format!("30002 {index}{n}")))
            .collect();
        assert_eq!(lines, expected);
        let output = first.end();
        assert!(output.ends_with("\n__TERN_AGENT__ taken\n"), "{output}");
        second.let_go();
        home.run(&stop(&["one"]));
        holder.wait().unwrap();
    }

    /// Whoever attaches learns of everything that was sent, so nobody else may send after that.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn only_the_last_connection_can_talk() {
        let home = Home::new("taken");
        let mut holder = home.start_in_background(ECHO);
        let mut first = home.attach(0, 60);
        first.wait_for("__TERN_AGENT__ out 0 ");
        first.send("k1 one\n");
        first.wait_for("got one\n");
        let mut second = home.attach(0, 60);
        second.wait_for("got one\n");
        first.send("k2 two\n");
        let output = first.end();
        // Anything else would count as output of the agent.
        assert!(
            output.ends_with("\ngot one\n\n__TERN_AGENT__ taken\n"),
            "{output}"
        );
        second.send("k3 three\n");
        let output = second.wait_for("got three\n");
        assert!(!output.contains("two"), "{output}");
        assert!(output.contains(" k1 one\n"), "{output}");
        second.let_go();
        // The end of the last one isn't news to anybody.
        home.attach(0, 60).let_go();
        home.run(&stop(&["one"]));
        holder.wait().unwrap();
    }

    /// The connection ends while the agent is too busy to read a message that the pipe can't hold.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_message_arrives_whole_after_its_connection_ended() {
        let home = Home::new("whole");
        let go = home.0.join("go");
        let command = format!(
            "/bin/sh -c 'until [ -e \"{}\" ]; do sleep 0.1; done; \
             while IFS= read -r l; do echo \"${{#l}} ${{l%%x*}}\"; done'",
            go.display()
        );
        let mut holder = home.start_in_background(&command);
        let message = format!("k1 one{}\n", "x".repeat(300_000));
        let mut first = home.attach(0, 1);
        first.send(&message);
        let sent = home.directory().join("sent");
        wait_until(|| fs::read_to_string(&sent).unwrap().ends_with('\n'));
        first.end();

        // Nobody has to wait for the agent to attach to it.
        let mut second = home.attach(0, 60);
        second.wait_for("__TERN_AGENT__ out 0 ");
        fs::write(&go, "").unwrap();
        second.send(&format!("{message}k2 two\n"));
        let output = second.wait_for("3 two\n");
        assert!(output.ends_with("\n300003 one\n3 two\n"), "wrong lines");
        second.let_go();
        home.run(&stop(&["one"]));
        holder.wait().unwrap();
    }

    /// After a restart of the server, only the files are left.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn an_agent_without_its_holder_is_gone() {
        let home = Home::new("killed");
        let mut holder = home.start_in_background(ECHO);
        let mut connection = home.attach(0, 60);
        connection.wait_for("__TERN_AGENT__ out 0 ");
        holder.kill().unwrap();
        holder.wait().unwrap();
        for output in [connection.end(), home.attach(0, 60).end()] {
            assert!(output.ends_with("__TERN_AGENT__ gone\n"), "{output}");
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_connection_without_a_sign_of_life_ends() {
        let home = Home::new("quiet");
        let mut holder = home.start_in_background(ECHO);
        // Its input stays open, as that of a phone that has vanished does.
        let output = home.attach(0, 1).end();
        assert!(output.contains("__TERN_AGENT__ out 0 "), "{output}");
        assert!(
            !output.contains("gone") && !output.contains("exit"),
            "{output}"
        );
        assert!(holder.try_wait().unwrap().is_none(), "the agent goes on");
        home.run(&stop(&["one"]));
        holder.wait().unwrap();
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn without_tmux_an_agent_ends_with_its_connection() {
        let home = Home::new("foreground");
        home.start(ECHO);
        let mut connection = home.attach(0, 60);
        connection.wait_for("__TERN_AGENT__ out 0 ");
        connection.send("k1 one\n");
        connection.wait_for("got one\n");
        connection.let_go();
        let directory = home.directory();
        let output = fs::read_to_string(directory.join("out")).unwrap();
        assert_eq!(output, "got one\nbye\n", "it had the time to finish");
        // It didn't end by itself, so whoever comes next has to start another one.
        assert!(!directory.join("exit").exists());
        for _ in 0..2 {
            let output = home.attach(0, 60).end();
            assert!(output.ends_with("__TERN_AGENT__ gone\n"), "{output}");
            home.run(&stop(&["one"]));
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn an_agent_does_not_outlive_its_directory() {
        let home = Home::new("deleted");
        // Not where the script deletes it.
        let witness = home.0.join("witness");
        let command = format!("/bin/sh -c 'cat; echo bye >\"{}\"'", witness.display());
        home.start(&command);
        let mut connection = home.attach(0, 60);
        connection.wait_for("__TERN_AGENT__ out 0 ");
        wait_until(|| home.directory().join("pid").exists());
        fs::remove_dir_all(home.directory()).unwrap();
        let output = connection.end();
        assert!(output.ends_with("__TERN_AGENT__ gone\n"), "{output}");
        assert!(witness.exists());
    }

    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn an_agent_that_stops_by_itself_says_why() {
        let home = Home::new("crash");
        home.start("/bin/sh -c 'echo half; printf line; echo no luck >&2; exit 3'");
        let output = home.attach(0, 60).end();
        assert!(
            output.ends_with("half\nline\n__TERN_AGENT__ exit 3 9\nno luck\n"),
            "{output}"
        );
        let agents = held(&home.run(&list())).unwrap();
        assert!(!agents[0].is_running, "{agents:?}");
    }

    /// Some don't listen when their input ends.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_stubborn_agent_ends_as_well() {
        let home = Home::new("stubborn");
        let mut holder = home.start_in_background("sleep 60");
        let output = home.run(&stop(&["one"]));
        assert!(have_stopped(&output), "{output}");
        holder.wait().unwrap();
        assert!(!Path::new(&home.directory()).exists());
    }

    /// The shell that starts it isn't the only one that has to end.
    #[test]
    #[cfg_attr(miri, ignore = "runs a script")]
    fn a_stubborn_agent_of_several_commands_ends_as_well() {
        let home = Home::new("stubborn-child");
        let file = home.0.join("child");
        let command = format!(
            "true && /bin/sh -c 'echo $$ >\"{}\"; exec sleep 60'; true",
            file.display()
        );
        let mut holder = home.start_in_background(&command);
        wait_until(|| fs::read_to_string(&file).is_ok_and(|child| child.ends_with('\n')));
        let child = fs::read_to_string(&file).unwrap();
        let is_running = || home.run(&format!("kill -0 {} 2>/dev/null && echo yes", child.trim()));
        assert_eq!(is_running(), "yes\n");
        assert!(have_stopped(&home.run(&stop(&["one"]))));
        holder.wait().unwrap();
        assert_eq!(is_running(), "");
    }

    #[test]
    fn reads_how_a_start_went() {
        assert_eq!(
            started("motd\n__TERN_AGENT__ started /a b\n"),
            Ok("/a b".to_owned())
        );
        assert_eq!(started("motd\n"), Err(StartFailure::Unexplained));
        let expected = StartFailure::Explained {
            reason: "no  server".to_owned(),
        };
        assert_eq!(
            started("__TERN_AGENT__ failed no\u{1b} server\n"),
            Err(expected)
        );
    }
}
