import Foundation

/// A tmux that was found on a server.
nonisolated struct TmuxProgram: Codable, Equatable, Sendable {
  /// The oldest version that works: 3.2 added subscriptions and pausing to control mode.
  static let oldestVersion = "3.2"

  var path: String
  /// What `tmux -V` prints after the name, such as "3.2a".
  var version: String

  var label: String { "tmux \(version)" }

  /// Whether Tern can use this version.
  ///
  /// Some have no number, such as "master". Those pass, since they're usually recent.
  var isSupported: Bool {
    guard let match = version.firstMatch(of: /^(?:next-)?(\d+)\.(\d+)/),
      let major = Int(match.1), let minor = Int(match.2)
    else { return true }
    return (major, minor) >= (3, 2)
  }
}

/// What a look for tmux on a server found.
nonisolated struct TmuxDetection: Codable, Equatable, Sendable {
  /// The one on the PATH, or else in a usual place.
  var found: TmuxProgram?
  /// The path from the host's settings, as it was typed, or empty if there was none.
  var customPath = ""
  /// What is at `customPath`, or nil if that isn't tmux.
  var custom: TmuxProgram?
  /// Whether the server never got to the end of the search, so that nobody knows.
  ///
  /// Some only offer a menu, whatever they're asked to run, and csh can't read the search.
  var isInconclusive = false

  /// Reads the output of `command(customPath:)`.
  ///
  /// Nil if the search didn't get to its end. Other lines are ignored, so that more commands can
  /// run along with it.
  init?(output: String, customPath: String) {
    var values: [String: String] = [:]
    for line in output.split(whereSeparator: \.isNewline) {
      guard line.hasPrefix(Self.prefix), let equals = line.firstIndex(of: "=") else { continue }
      values[String(line[..<equals].dropFirst(Self.prefix.count))] =
        String(line[line.index(after: equals)...])
    }
    guard values["DONE"] != nil else { return nil }
    func program(_ name: String) -> TmuxProgram? {
      guard let path = values[name], let version = values[name + "_VERSION"],
        version.hasPrefix("tmux ")
      else { return nil }
      return TmuxProgram(
        path: path,
        version: version.dropFirst("tmux ".count).trimmingCharacters(in: .whitespaces)
      )
    }
    found = program("FOUND")
    self.customPath = customPath
    custom = program("CUSTOM")
  }

  init(
    found: TmuxProgram? = nil,
    customPath: String = "",
    custom: TmuxProgram? = nil,
    isInconclusive: Bool = false
  ) {
    self.found = found
    self.customPath = customPath
    self.custom = custom
    self.isInconclusive = isInconclusive
  }

  /// Reads the result of `command(customPath:)`.
  ///
  /// Nil if the connection ended in the middle of it.
  init?(_ result: SSHExecResult, customPath: String) {
    if let detection = Self(output: result.output, customPath: customPath) {
      self = detection
    } else if result.timedOut || result.exitStatus != nil {
      self.init(customPath: customPath, isInconclusive: true)
    } else {
      return nil
    }
  }

  private static let prefix = "TERN_TMUX_"

  /// Looks for tmux without starting it.
  ///
  /// Parses the same in sh, bash, zsh and fish.
  static func command(customPath: String) -> String {
    // The PATH of a command over SSH is often shorter than the one in a terminal, so usual places
    // come after it: Homebrew, MacPorts, pkgsrc, Nix, and what people build themselves.
    // The empty line ends one that the shell's startup files may have left open.
    let script = """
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
      """
    return """
      /bin/sh -c \(ShellSession.shellQuote(script)) tern \(ShellSession.shellQuote(customPath)) \
      </dev/null
      """
  }
}

/// Whether tabs on a host can run in tmux.
nonisolated enum TmuxAvailability: Equatable, Sendable {
  case notChecked
  /// The server didn't get to the end of the search.
  case unknown
  case available(TmuxProgram)
  case missing
  case tooOld(TmuxProgram)
  /// There's no tmux at the path from the host's settings.
  case wrongPath

  /// Judges the last look for tmux by the path that is set now.
  init(_ detection: TmuxDetection?, customPath: String) {
    guard let detection, customPath.isEmpty || customPath == detection.customPath else {
      self = .notChecked
      return
    }
    guard !detection.isInconclusive else {
      self = .unknown
      return
    }
    switch customPath.isEmpty ? detection.found : detection.custom {
    case let program? where program.isSupported: self = .available(program)
    case let program?: self = .tooOld(program)
    case nil: self = customPath.isEmpty ? .missing : .wrongPath
    }
  }

  /// False if it takes a change on the server, or another path, before there can be any.
  var allowsPersistentSessions: Bool {
    switch self {
    case .missing, .tooOld: false
    case .notChecked, .unknown, .available, .wrongPath: true
    }
  }

  var program: TmuxProgram? {
    if case .available(let program) = self { return program }
    return nil
  }
}

/// Tern's own tmux server on a host, and the command lines that talk to it.
///
/// It has a socket of its own (`tmux -L`), so the user's sessions are never listed, attached to or
/// ended. Every command line parses the same in sh, bash, zsh and fish.
nonisolated struct TmuxServer: Equatable, Sendable {
  static let defaultSocket = "tern"

  var path: String
  var socket = Self.defaultSocket
  /// How many seconds pass between two looks at whether Tern is still there.
  ///
  /// A connection without a sign of life between two of them is over.
  var checkInterval = 30

  /// The option of a session that changes with every sign of life from Tern.
  static let signOfLife = "@tern_alive"

  /// Comes on a line of its own before anything from tmux, followed by one of `Start`.
  ///
  /// Whatever comes before it is from the user's shell startup files.
  static let marker = "__TERN_TMUX__"

  enum Start: String, Sendable {
    /// The session was still there.
    case attached
    case created
  }

  /// A name that no other tab has, on this device or another.
  static func newSessionName() -> String {
    "tern-" + UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(12)
  }

  /// Attaches to a session in control mode, or makes it if it isn't there.
  ///
  /// A phone can vanish while output is on its way, and sshd may take hours to notice. Up to tmux
  /// 3.7 the program can then hang until somebody reads that output, and it still does when sshd is
  /// gone. Killing tmux's client is the only thing that helps, and does the session no harm. So a
  /// loop next to the client does that when the signs of life stop, and so does whoever attaches
  /// next. The loop goes by its own parent, since tmux 3.7 doesn't list a client that is stuck on
  /// its way out, and the client's process ID may belong to something else once it's gone.
  ///
  /// Up to tmux 3.6 the server crashes, and takes all sessions with it, if a session starts or
  /// ends, or a client goes away, just when a client in control mode connects. So an old client has
  /// to be gone before the new one starts, and the caller must start clients and end sessions one
  /// after the other.
  func startCommand(session: String, columns: Int, rows: Int) -> String {
    // The style is what tmux answers programs that ask for the terminal's colors. It isn't drawn.
    // Without the limit, tmux would keep a log of everything that was typed, passwords included.
    //
    // The session gets its size only once it's there: before that, a fixed size as a setting for
    // all windows crashes tmux 3.3 to 3.5. With a fixed size, attaching doesn't shrink it.
    let script = """
      unset TMUX TMUX_PANE
      start=\(Start.created.rawValue)
      if "$1" -L "$2" has-session -t "=$3" 2>/dev/null; then
        start=\(Start.attached.rawValue)
        for p in $("$1" -L "$2" list-clients -t "=$3" \
          -F "#{?client_control_mode,#{client_pid},}" 2>/dev/null); do
          kill -9 "$p" 2>/dev/null
        done
        n=0
        while [ $n -lt 40 ] && "$1" -L "$2" list-clients -t "=$3" \
          -F "#{?client_control_mode,old,}" 2>/dev/null | grep -q old; do
          n=$((n+1))
          sleep 0.05 2>/dev/null || sleep 1
        done
      fi
      (
        me=$(exec sh -c "echo \\$PPID")
        last=none
        while sleep "$7"; do
          if [ -r "/proc/$me/stat" ]; then
            p=$(cat "/proc/$me/stat")
            p=${p##*) }
            p=${p#* }
            p=${p%% *}
          else
            p=$(ps -o ppid= -p "$me" | tr -d " ")
          fi
          [ "$p" = $$ ] || exit
          now=$("$1" -L "$2" list-clients -t "=$3" \
            -F "#{client_pid} #{\(Self.signOfLife)}" 2>/dev/null | grep "^$$ ")
          [ "$now" = "$last" ] && kill -9 $$
          last=$now
        done
      ) </dev/null >/dev/null 2>&1 &
      echo; echo "\(Self.marker) $start"
      if [ $start = \(Start.attached.rawValue) ]; then
        exec "$1" -L "$2" -N -u -C attach-session -t "=$3"
      fi
      exec "$1" -L "$2" -f /dev/null -u -C start-server \\; \
      set-option -s message-limit 0 \\; \
      set-option -g default-terminal xterm-256color \\; \
      set-option -g window-style "\(TerminalStyle.tmuxStyle)" \\; \
      new-session -s "$3" -x "$4" -y "$5" /bin/sh -c "$6" \\; \
      resize-window -t "=$3:" -x "$4" -y "$5"
      """
    return line(
      script,
      session,
      String(columns),
      String(rows),
      Self.shellScript,
      String(checkInterval)
    )
  }

  /// Runs in a new session: the user's login shell, without a sign that it is inside tmux.
  ///
  /// So `tmux` typed in a tab means the user's own server, and programs don't wrap their escape
  /// sequences for a tmux that isn't drawing the screen. The sh of FreeBSD only knows `-l` since
  /// 13.5 and 14.3.
  private static let shellScript = """
    unset TMUX TMUX_PANE TERM_PROGRAM TERM_PROGRAM_VERSION
    export COLORTERM=truecolor
    s=${SHELL:-/bin/sh}
    case ${s##*/} in
    sh) "$s" -l -n -c : </dev/null >/dev/null 2>&1 && exec "$s" -l; exec "$s" ;;
    bash|dash|ash|zsh|fish|ksh|ksh93|mksh|nu|xonsh) exec "$s" -l ;;
    *) exec "$s" ;;
    esac
    """

  /// Looks for a session, and prints nothing.
  ///
  /// The exit status is 0 if it's there, and 1 if not.
  func checkCommand(session: String) -> String {
    line(
      """
      unset TMUX
      "$1" -L "$2" has-session -t "=$3" 2>/dev/null
      """,
      session
    )
  }

  /// Prints the names of all sessions.
  ///
  /// Fails if tmux doesn't say, but not if there's nothing to say because its server isn't running.
  var listCommand: String {
    line(
      """
      echo
      unset TMUX
      if a=$("$1" -L "$2" list-sessions -F "#{session_name}" 2>&1); then
        echo "$a"
      else
        case $a in "no server running"*|"error connecting"*) ;; *) exit 1 ;; esac
      fi
      """
    )
  }

  /// Ends sessions and what runs in them, and prints the names of those that were there.
  ///
  /// Fails if tmux itself can't run.
  func endCommand(sessions: [String]) -> String {
    line(
      """
      echo
      unset TMUX
      t=$1 l=$2
      "$t" -V >/dev/null 2>&1 || exit 1
      shift 2
      for s; do
        "$t" -L "$l" kill-session -t "=$s" 2>/dev/null && echo "$s"
      done
      exit 0
      """,
      sessions
    )
  }

  /// Finds out which program has a session's terminal.
  ///
  /// Prints "idle" while that's the shell, else "busy" and the program's name on the next line. It
  /// fails if it can't tell. tmux itself only knows the name, and for a script that's the shell's.
  func programCommand(session: String) -> String {
    line(
      """
      echo
      unset TMUX
      p=$("$1" -L "$2" display-message -p -t "=$3:" "#{pane_pid}" 2>/dev/null)
      case $p in ""|*[!0-9]*) exit 1 ;; esac
      if [ -r "/proc/$p/stat" ]; then
        g=$(cat "/proc/$p/stat")
        set -- ${g##*) }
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
      """,
      session
    )
  }

  /// A script for sh, with the path of tmux as $1, the socket as $2, and `arguments` from $3 on.
  private func line(_ script: String, _ arguments: String...) -> String {
    line(script, arguments)
  }

  private func line(_ script: String, _ arguments: [String]) -> String {
    let words = [script, "tern", path, socket] + arguments
    return "/bin/sh -c " + words.map(ShellSession.shellQuote).joined(separator: " ")
  }
}

/// The program that has a terminal.
nonisolated enum TerminalOccupant: Equatable, Sendable {
  /// The shell waits at its prompt.
  case shell
  case program(String)

  /// Reads the output of `TmuxServer.programCommand`, or returns nil if it doesn't say.
  init?(output: String) {
    let lines = output.split(whereSeparator: \.isNewline).map(String.init)
    // The name after "busy" can be anything, even "idle".
    if let index = lines.firstIndex(of: "busy") {
      self = .program(lines.dropFirst(index + 1).first ?? "")
    } else if lines.contains("idle") {
      self = .shell
    } else {
      return nil
    }
  }
}
