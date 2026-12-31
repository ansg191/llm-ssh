import Foundation
import SwiftData
import SwiftTerm
import Testing

@testable import llm_ssh

/// Tabs in tmux end to end, on a tmux server that only these tests use.
@Suite(
  "Persistent sessions",
  .serialized,
  .enabled(if: TestServer.isAvailable, "Run scripts/test.sh to start the test SSH server"),
  .enabled(if: TestServer.hasTmux, "The test server has no tmux")
)
struct TmuxSessionTests: SessionTesting {
  let context: ModelContext
  let session: ShellSession
  let account: String
  let tmux = TmuxTestServer()

  init() throws {
    (context, session, account) = try Self.makeSession(isPersistent: true, tmuxSocket: tmux.socket)
  }

  /// Runs the test, and ends the sessions that it leaves behind.
  ///
  /// - Parameter test: The test to run.
  /// - Throws: What `test` throws, or else why the sessions couldn't be ended.
  private func runWithTmux(_ test: () async throws -> Void) async throws {
    do {
      try await run { try await test() }
    } catch {
      try? await tmux.end()
      throw error
    }
    try await tmux.end()
  }

  private var host: HostRecord {
    get throws { try #require(try context.fetch(FetchDescriptor<HostRecord>()).first) }
  }

  /// Makes the host use a tmux that runs something else before one of its commands.
  ///
  /// - Parameters:
  ///   - script: What to run first, for sh.
  ///   - command: The tmux command to run it before, such as `list-sessions`.
  /// - Throws: An error if the test server can't be reached or has no tmux.
  private func useTmux(thatFirstRuns script: String, for command: String) async throws {
    let connection = try await TestServer.connect()
    defer { connection.close() }
    let real = try #require(try await tmux.program(over: connection)).path
    let path = "/tmp/\(tmux.socket)-tmux"
    let text = """
      #!/bin/sh
      case "$*" in *\(command)*) \(script) ;; esac
      exec \(real) "$@"
      """
    let quoted = ShellSession.shellQuote(text)
    _ = try await connection.exec("echo \(quoted) >\(path); chmod +x \(path)")
    try host.tmuxPath = path
  }

  /// Waits until the tab shows what tmux has for it, row by row.
  ///
  /// - Parameter tab: The tab to look at, which has to be in tmux.
  /// - Throws: An error if the tab isn't in tmux, or tmux can't be asked.
  private func waitForTheSameScreen(in tab: ShellTab) async throws {
    let name = try #require(tab.tmuxSession)
    // Cells that nothing was written to come as NUL.
    func trimmed(_ rows: some Collection<String>) -> [String] {
      rows.map { $0.replacing("\0", with: " ").replacing(/\s+$/, with: "") }
    }
    var (mine, theirs): ([String], [String]) = ([], [])
    for _ in 0..<20 {
      let screen = try await tmux.run("capture-pane -p -t '=\(name):'").output
      theirs = trimmed(screen.components(separatedBy: "\n").dropLast())
      let terminal = tab.terminalView.getTerminal()
      let text = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
      mine = trimmed(text.components(separatedBy: "\n").dropLast().suffix(terminal.rows))
      if mine == theirs { return }
      try await Task.sleep(for: .milliseconds(200))
    }
    #expect(mine == theirs)
  }

  /// Turns the phone, or something like it.
  ///
  /// - Parameters:
  ///   - tab: The tab whose terminal gets another size.
  ///   - columns: The new width in characters.
  ///   - rows: The new height in characters.
  private func resize(_ tab: ShellTab, columns: Int, rows: Int) {
    tab.terminalView.getTerminal().resize(cols: columns, rows: rows)
    tab.sizeChanged(source: tab.terminalView, newCols: columns, newRows: rows)
  }

  /// Ends the connection from the server's side.
  ///
  /// - Parameter session: The session that loses its connection.
  /// - Throws: `TookTooLong` if the session doesn't notice.
  private func lose(_ session: ShellSession) async throws {
    Task {
      // The parent of a command without a time limit is this connection's sshd.
      try? await session.exec("kill -9 $PPID", timeLimit: 0)
    }
    try await wait(for: "the loss") { !session.isLive }
    #expect(isLost(session))
  }

  /// Waits until what tmux kept has replaced the old output with Tern's note at the end.
  ///
  /// - Parameter tab: The tab that is connected again.
  /// - Throws: `TookTooLong` if the note stays.
  private func waitForItsScreen(_ tab: ShellTab) async throws {
    try await wait(for: "the screen from tmux") {
      !tab.recentText(lines: 600).contains("[disconnected]")
    }
  }

  private func waitForPrompt(in tab: ShellTab) async throws {
    try await wait(for: "a prompt") {
      ShellSession.cursorIsAtPrompt(tab.terminalView.getTerminal())
    }
  }

  @Test func keepsTabsRunningWithoutAConnection() async throws {
    try await runWithTmux {
      try await connect()
      let first = try #require(session.selectedTab)
      #expect(first.tmuxSession != nil)
      #expect(session.notice == nil)
      session.newTab()
      let second = try #require(session.selectedTab)
      try await wait(for: "the second shell") { second.isRunning }
      #expect(session.keptTabCount == 2)

      // A screen full of lines and more, in the shell's own state.
      type("here=first; for i in $(seq 1 100); do echo line-$i; done\r", in: first)
      try await waitForScreen(first, toShow: "line-100")
      type("(sleep 2; echo; echo late-$((2*21))) &\r", in: second)
      try await lose(session)
      #expect(first.recentText(lines: 200).contains("[disconnected]"))
      #expect(session.keptTabCount == 2)
      try await Task.sleep(for: .seconds(2))

      try await connect()
      #expect(session.tabs.map(\.id) == [first.id, second.id])
      #expect(session.notice?.text == "Reconnected. Your 2 tabs kept running.")
      try await waitForItsScreen(first)
      // What happened meanwhile is there.
      try await waitForScreen(second, toShow: "late-42")
      type("echo is-$here\r", in: first)
      try await waitForScreen(first, toShow: "is-first")

      // The scrollback is there once and in order.
      let text = lines(of: first)
      let numbers = text.compactMap { $0.wholeMatch(of: /line-(\d+)\s*/)?.1 }.compactMap { Int($0) }
      #expect(numbers == Array(1...100))
      #expect(!first.terminalView.getTerminal().isCurrentBufferAlternate)

      // So does the command bar.
      try await waitForPrompt(in: first)
      session.selectedTabID = first.id
      #expect(session.insertCommand("echo bar-$((40+2))") == .inserted)
      type("\r", in: first)
      try await waitForScreen(first, toShow: "bar-42")
    }
  }

  @Test func bringsBackAFullScreenProgram() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      let terminal = tab.terminalView.getTerminal()
      type("f=$(mktemp); for i in $(seq 1 200); do echo text-$i; done >$f\r", in: tab)
      type("echo before-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "before-2")
      type("/usr/bin/vi $f\r", in: tab)
      try await waitForScreen(tab, toShow: "text-3")
      #expect(terminal.isCurrentBufferAlternate)
      try await lose(session)
      #expect(terminal.isCurrentBufferAlternate)

      try await connect()
      try await waitForItsScreen(tab)
      try await waitForScreen(tab, toShow: "text-3")
      #expect(terminal.isCurrentBufferAlternate)
      #expect(session.insertCommand("echo no") == .fullScreenApp)
      // It still listens: this goes to the end of the file.
      type("G", in: tab)
      try await waitForScreen(tab, toShow: "text-200")

      type(":q!\r", in: tab)
      try await wait(for: "the main screen") { !terminal.isCurrentBufferAlternate }
      try await waitForScreen(tab, toShow: "before-2")
      #expect(!lines(of: tab).contains { $0.contains(/^text-\d/) })
      try await waitForPrompt(in: tab)
      type("echo after-$((2+2)); rm $f\r", in: tab)
      try await waitForScreen(tab, toShow: "after-4")
    }
  }

  /// Up to tmux 3.6 the server doesn't survive clients that come and go at the same moment.
  @Test func bringsBackManyTabsAtOnce() async throws {
    try await runWithTmux {
      try await connect()
      for _ in 0..<3 { session.newTab() }
      try await wait(for: "the shells") { session.tabs.allSatisfy(\.isRunning) }
      let names = Set(session.tabs.compactMap(\.tmuxSession))
      #expect(names.count == 4)
      #expect(try await tmux.sessions() == names)

      // The old clients are still there, as after a change of network.
      var sessions: [ShellSession] = []
      defer { for session in sessions { session.disconnect() } }
      for _ in 0..<4 {
        let next = ShellSession(host: try host, context: context, tmuxSocket: tmux.socket)
        sessions.append(next)
        try await connect(next)
        #expect(next.notice?.text == "Reconnected. Your 4 tabs kept running.")
        #expect(next.keptTabCount == 4)
        #expect(try await tmux.sessions() == names)
      }

      // Without a tmux server they all start a new one.
      for session in sessions + [session] { session.disconnect() }
      try await tmux.end()
      let last = ShellSession(host: try host, context: context, tmuxSocket: tmux.socket)
      sessions.append(last)
      try await connect(last)
      #expect(last.keptTabCount == 4)
      #expect(try await tmux.sessions() == names)
    }
  }

  /// As if Tern had been quit and opened again.
  @Test func findsItsTabsAfterARestart() async throws {
    try await runWithTmux {
      try await connect()
      session.newTab()
      let tab = try #require(session.selectedTab)
      try await wait(for: "the second shell") { tab.isRunning }
      type("here=second\r", in: tab)
      let names = session.tabs.compactMap(\.tmuxSession)
      // Another device's tabs are none of this one's business.
      try await tmux.run("new-session -d -s tern-other")
      session.disconnect()

      let next = ShellSession(host: try host, context: context, tmuxSocket: tmux.socket)
      defer { next.disconnect() }
      #expect(next.keptTabCount == 2)
      try await connect(next)
      #expect(next.tabs.map(\.tmuxSession) == names)
      let back = try #require(next.tabs.last)
      type("echo is-$here\r", in: back)
      try await waitForScreen(back, toShow: "is-second")
      #expect(try await tmux.sessions() == Set(names + ["tern-other"]))
    }
  }

  @Test func asksBeforeItEndsAProgram() async throws {
    try await runWithTmux {
      try await connect()
      let first = try #require(session.selectedTab)
      session.newTab()
      let second = try #require(session.selectedTab)
      try await wait(for: "the second shell") { second.isRunning }
      try await waitForPrompt(in: second)

      // At its prompt there's nothing to lose.
      await session.requestClose(second)
      #expect(session.closingTab == nil)
      #expect(session.tabs.map(\.id) == [first.id])
      #expect(session.keptTabCount == 1)

      try await waitForPrompt(in: first)
      type("sleep 100\r", in: first)
      try await Task.sleep(for: .milliseconds(500))
      await session.requestClose(first)
      let closing = try #require(session.closingTab)
      #expect(closing.tab.id == first.id)
      let program = closing.consequence.prefix { $0 != " " }
      #expect(program == "sleep" || program == "coreutils", "\(closing.consequence)")
      #expect(session.tabs.count == 1)

      session.close(first)
      #expect(!session.isLive)
      try await waitForSessions([])
      #expect(try host.keptTabs.isEmpty)
    }
  }

  /// tmux can let go of a tab whose shell still runs, for example if somebody tells it to.
  @Test func comesBackAfterBeingDetached() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("here=still; echo set-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "set-2")
      let old = try await tmux.clients()
      // It only comes back if that doesn't happen all the time.
      try await Task.sleep(for: .seconds(5))
      try await tmux.run("detach-client -s '=\(try #require(tab.tmuxSession))'")
      for _ in 0..<50 {
        if try await tmux.clients() != old { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      #expect(try await tmux.clients() != old)
      type("echo is-$here\r", in: tab)
      try await waitForScreen(tab, toShow: "is-still")
      #expect(session.phase == .connected)
    }
  }

  private func waitForSessions(_ names: Set<String>) async throws {
    for _ in 0..<50 {
      if try await tmux.sessions() == names { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    #expect(try await tmux.sessions() == names)
  }

  /// tmux only says that a script runs in the shell that runs it.
  @Test func asksAboutScripts() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("f=$(mktemp); printf '#!/bin/sh\\nsleep 100\\ntrue\\n' >$f; chmod +x $f\r", in: tab)
      type("echo made-$((1+1)); $f\r", in: tab)
      try await waitForScreen(tab, toShow: "made-2")
      try await Task.sleep(for: .milliseconds(500))
      await session.requestClose(tab)
      #expect(session.closingTab != nil)
      type("\u{3}", in: tab)
      type("rm $f; echo gone-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "gone-2")
    }
  }

  /// The server restarted, so nothing is left there.
  @Test func startsAgainWhenTheSessionIsGone() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("echo old-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "old-2")
      try await lose(session)
      try await tmux.end()

      try await connect()
      #expect(session.notice == nil)
      type("echo new-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "new-2")
      let text = lines(of: tab)
      let marks = [
        "old-2",
        "[disconnected]",
        "[this session ended on the server",
        "new-2",
      ].map { mark in text.firstIndex { $0.hasPrefix(mark) } }
      #expect(marks.compactMap(\.self).count == 4, "\(text)")
      #expect(marks.compactMap(\.self) == marks.compactMap(\.self).sorted())
      #expect(session.keptTabCount == 1)
    }
  }

  @Test func endsWhenTheShellExits() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("exit\r", in: tab)
      try await wait(for: "the end") { !session.isLive }
      #expect(session.phase == .disconnected("The shell closed."))
      #expect(tab.recentText(lines: 200).contains("[shell closed]"))
      #expect(try host.keptTabs.isEmpty)
      // Connecting again is a fresh start.
      try await connect()
      type("echo again-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "again-2")
      #expect(tab.recentText(lines: 200).contains("[new shell]"))
    }
  }

  /// Without a connection the session can't be ended right away.
  @Test func endsTabsThatWereClosedOffline() async throws {
    try await runWithTmux {
      try await connect()
      let first = try #require(session.selectedTab)
      session.newTab()
      let second = try #require(session.selectedTab)
      try await wait(for: "the second shell") { second.isRunning }
      try await lose(session)
      // Something may have started in there since.
      await session.requestClose(second)
      #expect(session.closingTab?.tab.id == second.id)
      session.dropCloseRequest()
      #expect(session.closingTab == nil)
      #expect(session.tabs.count == 2)
      session.close(second)
      #expect(session.keptTabCount == 1)
      #expect(try await tmux.sessions().count == 2)

      try await connect()
      try await waitForSessions([try #require(first.tmuxSession)])
      try await wait(for: "the list to be done") { (try? host.keptTabs.closed.isEmpty) == true }
      #expect(first.isRunning)
    }
  }

  @Test func leavesRunningTabsAloneWhenSwitchedOff() async throws {
    try await runWithTmux {
      try await connect()
      let old = try #require(session.selectedTab)
      type("here=old\r", in: old)
      try host.usesPersistentSessions = false
      session.newTab()
      let new = try #require(session.selectedTab)
      try await wait(for: "the new shell") { new.isRunning }
      #expect(new.tmuxSession == nil)
      #expect(session.keptTabCount == 1)
      #expect(session.tmuxForNewTabs == nil)
      type("echo new-$((1+1))\r", in: new)
      try await waitForScreen(new, toShow: "new-2")
      try await lose(session)

      try await connect()
      #expect(session.notice?.text == "Reconnected. 1 of your 2 tabs kept running.")
      type("echo is-$here\r", in: old)
      try await waitForScreen(old, toShow: "is-old")
      #expect(new.recentText(lines: 200).contains("[new shell]"))

      // Nor does it come back in tmux once its own session is over.
      try await lose(session)
      try await tmux.end()
      try await connect()
      #expect(old.tmuxSession == nil)
      #expect(session.keptTabCount == 0)
    }
  }

  /// No answer doesn't mean that the session is gone.
  @Test func remembersTabsWhenItGetsNoAnswer() async throws {
    try await runWithTmux {
      try await connect()
      try await lose(session)
      try await useTmux(thatFirstRuns: "sleep 5; exit 0", for: "list-sessions")
      try host.usesPersistentSessions = false
      let attempt = Task { await session.connect() }
      try await wait(for: "the look for the session") {
        session.phase == .connecting("Starting shell…")
      }
      try await Task.sleep(for: .seconds(2))
      #expect(session.phase == .connecting("Starting shell…"))
      session.disconnect()
      await attempt.value
      #expect(try host.keptTabs.count == 1)
      #expect(session.selectedTab?.tmuxSession != nil)
    }
  }

  /// The answer about a tab's program can take a while, and much can happen meanwhile.
  @Test func onlyClosesTheTabThatItAskedAbout() async throws {
    try await runWithTmux {
      // Tern stops waiting after 3 seconds.
      try await useTmux(thatFirstRuns: "sleep 2", for: "display-message")
      try await connect()
      let tab = try #require(session.selectedTab)
      try await waitForPrompt(in: tab)

      // The user leaves the screen.
      let request = Task { await session.requestClose(tab) }
      try await Task.sleep(for: .milliseconds(500))
      session.dropCloseRequest()
      await request.value
      #expect(session.closingTab == nil)
      #expect(session.tabs.map(\.id) == [tab.id])

      // The tab gets another shell. It only does if that doesn't happen all the time.
      try await Task.sleep(for: .seconds(3))
      let old = try await tmux.clients()
      let name = try #require(tab.tmuxSession)
      let detach = #""$0" "$1" "$2" detach-client -s '=\#(name)'"#
      try await useTmux(thatFirstRuns: "\(detach); sleep 2", for: "display-message")
      await session.requestClose(tab)
      #expect(try await tmux.clients() != old)
      #expect(session.tabs.map(\.id) == [tab.id])
      #expect(session.closingTab?.tab.id == tab.id)
      session.dropCloseRequest()

      // If nothing happens meanwhile, the answer closes it.
      try await wait(for: "the shell") { tab.isRunning }
      try await useTmux(thatFirstRuns: ":", for: "display-message")
      await session.requestClose(tab)
      #expect(session.closingTab == nil)
      try await waitForSessions([])
    }
  }

  /// Another user can have another tmux, or none.
  @Test func onlySavesWhatItFoundForTheSameAddress() async throws {
    try await runWithTmux {
      try await connect()
      let detection = try #require(try host.tmuxDetection)
      #expect(detection.found != nil && detection.custom == nil)
      let path = try #require(detection.found?.path)

      // It looks again because of the path, but on the connection of the old user.
      let user = try host.user
      try host.user = "somebody"
      try host.tmuxPath = path
      session.newTab()
      try await wait(for: "the second shell") { session.selectedTab?.isRunning == true }
      #expect(try host.tmuxDetection == detection)

      try host.user = user
      try host.tmuxPath = ""
      session.newTab()
      try await wait(for: "the third shell") { session.selectedTab?.isRunning == true }
      try host.tmuxPath = path
      session.newTab()
      try await wait(for: "the fourth shell") { session.selectedTab?.isRunning == true }
      #expect(try host.tmuxDetection?.custom?.path == path)
    }
  }

  /// The host may be another server now, or the same one by another name.
  @Test func looksForItsTabsAtANewAddress() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("here=still\r", in: tab)
      let old = try host.address
      try await lose(session)
      try host.hostname = "localhost"
      #expect(try host.address != old)
      try await connect()
      type("echo is-$here\r", in: tab)
      try await waitForScreen(tab, toShow: "is-still")
      #expect(try host.keptTabs.open.map(\.address) == [host.address])

      try await lose(session)
      try await tmux.end()
      try host.hostname = TestServer.host
      try await connect()
      try await wait(for: "the note") {
        lines(of: tab).contains { $0.hasPrefix("[your tabs aren't at this address") }
      }
    }
  }

  /// Most servers allow 10 shells on a connection, and the rest mustn't keep those from working.
  @Test func connectsWithMoreTabsThanTheServerAllows() async throws {
    try await runWithTmux {
      try await connect()
      for _ in 0..<11 { session.newTab() }
      func isSettled() -> Bool {
        session.tabs.allSatisfy {
          $0.isRunning || $0.recentText(lines: 9).contains("couldn't open")
        }
      }
      try await wait(for: "the shells", limit: .seconds(30), until: isSettled)
      #expect(session.tabs.contains { !$0.isRunning })
      session.disconnect()
      session.selectedTabID = session.tabs[5].id
      try await connect()
      #expect(session.tabs.count == 12)
      #expect(session.tabs.count(where: \.isRunning) >= 9)
      // The one on screen comes first.
      let tab = session.tabs[5]
      #expect(tab.isRunning)
      // The server has room for the command that ends a tab only once that tab is gone.
      let name = try #require(tab.tmuxSession)
      let record = try host
      session.close(tab)
      try await wait(for: "the end of the tab") { record.keptTabs.closed.isEmpty }
      #expect(try await !tmux.sessions().contains(name))
    }
  }

  /// The tab that is closed was the only one with a shell, but another is on its way.
  @Test func staysConnectedWhileATabOpens() async throws {
    try await runWithTmux {
      try await connect()
      let first = try #require(session.selectedTab)
      session.newTab()
      let second = try #require(session.selectedTab)
      #expect(!second.isRunning)
      session.close(first)
      try await wait(for: "the second shell") { second.isRunning }
      #expect(session.phase == .connected)
      try await waitForSessions([try #require(second.tmuxSession)])

      // The last one ends the session as always.
      type("exit\r", in: second)
      try await wait(for: "the end") { !session.isLive }
    }
  }

  /// The user points the host at another server, and later back at the first one.
  @Test func leavesTabsOnAnotherServerAlone() async throws {
    let other = TmuxTestServer()
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("here=first; echo set-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "set-2")
      session.newTab()
      try await wait(for: "the second shell") { session.tabs.allSatisfy(\.isRunning) }
      let names = session.tabs.compactMap(\.tmuxSession)
      session.disconnect()

      // A second tmux server stands in for another machine.
      let old = try host.address
      try host.hostname = "localhost"
      let away = ShellSession(host: try host, context: context, tmuxSocket: other.socket)
      defer { away.disconnect() }
      try await connect(away)
      #expect(away.tabs.count == 1)
      let fresh = try #require(away.selectedTab)
      try await wait(for: "the note") {
        lines(of: fresh).contains { $0.hasPrefix("[your tabs aren't at this address") }
      }
      let name = try #require(fresh.tmuxSession)
      #expect(!names.contains(name))
      #expect(try await other.sessions() == [name])
      #expect(try host.keptTabs.countsByAddress.map(\.address) == [old, host.address])
      // It can only end once Tern is back there.
      away.disconnect()
      away.close(fresh)

      try host.hostname = TestServer.host
      let back = ShellSession(host: try host, context: context, tmuxSocket: tmux.socket)
      defer { back.disconnect() }
      #expect(back.keptTabCount == 2)
      try await connect(back)
      #expect(back.tabs.map(\.tmuxSession) == names)
      let same = try #require(back.selectedTab)
      type("echo is-$here\r", in: same)
      try await waitForScreen(same, toShow: "is-first")
      // What is closed here is closed for good.
      back.close(try #require(back.tabs.last))
      try await wait(for: "the end of the tab") { (try? host.keptTabs.closed.count) == 1 }
      back.disconnect()
      try await connect(back)
      #expect(back.tabs.map(\.tmuxSession) == [names[0]])
      back.disconnect()

      // The tabs on screen stay behind too.
      try host.hostname = "localhost"
      try await connect(away)
      try await wait(for: "the end of the closed one") {
        (try? host.keptTabs.closed.isEmpty) == true
      }
      #expect(try await !other.sessions().contains(name))
      #expect(away.tabs.count == 1 && away.selectedTab?.isRunning == true)
      #expect(try await tmux.sessions() == [names[0]])
      #expect(try host.keptTabs.count(at: old) == 1)
    }
    try? await other.end()
  }

  /// What stands in for the tabs at another address goes when they return.
  @Test func comesBackFromAnotherServer() async throws {
    let other = TmuxTestServer()
    try await runWithTmux {
      try await connect()
      let name = try #require(session.selectedTab?.tmuxSession)
      session.disconnect()

      try host.hostname = "localhost"
      session.tmuxSocket = other.socket
      try await connect()
      try await wait(for: "the end of the shell") {
        guard let tab = session.selectedTab else { return false }
        if tab.isRunning { type("exit\r", in: tab) }
        return !tab.isRunning
      }

      try host.hostname = TestServer.host
      session.tmuxSocket = tmux.socket
      try await connect()
      #expect(session.tabs.map(\.tmuxSession) == [name])
      #expect(try await tmux.sessions() == [name])

      // Closing a tab still ends what runs in it, even if Tern was told to forget it.
      let tab = try #require(session.selectedTab)
      type("sh -c 'echo on-$((1+1)); sleep 100; true'\r", in: tab)
      try await waitForScreen(tab, toShow: "on-2")
      let address = try host.address
      try host.keptTabs.forgetTabs(at: [address])
      await session.requestClose(tab)
      #expect(session.closingTab?.tab === tab)
      session.dropCloseRequest()
    }
    try? await other.end()
  }

  /// The server restarted while the host had another address.
  @Test func saysThatSessionsEndedWhileItWasElsewhere() async throws {
    let other = TmuxTestServer()
    try await runWithTmux {
      try await connect()
      session.disconnect()
      try host.hostname = "localhost"
      session.tmuxSocket = other.socket
      try await connect()
      session.disconnect()

      try await tmux.end()
      try host.hostname = TestServer.host
      session.tmuxSocket = tmux.socket
      try await connect()
      let tab = try #require(session.selectedTab)
      try await wait(for: "the note") {
        lines(of: tab).contains { $0.hasPrefix("[this session ended on the server") }
      }
    }
    try? await other.end()
  }

  /// tmux is there, but something on the server keeps it from working.
  @Test func saysWhyTmuxDoesNotStart() async throws {
    try await runWithTmux {
      let connection = try await TestServer.connect()
      defer { connection.close() }
      let real = try #require(try await tmux.program(over: connection)).path
      let broken = "/tmp/\(tmux.socket)-broken"
      let script = """
        #!/bin/sh
        case "$*" in *new-session*) echo no room >&2; exit 1 ;; *) exec \(real) "$@" ;; esac
        """
      _ = try await connection.exec(
        "echo \(ShellSession.shellQuote(script)) >\(broken); chmod +x \(broken)"
      )
      try host.tmuxPath = broken
      try await connect()
      let tab = try #require(session.selectedTab)
      #expect(lines(of: tab).contains { $0.hasPrefix("[tmux didn't start (no room), so this") })
      #expect(tab.isRunning && session.keptTabCount == 0)
      #expect(session.tmuxForNewTabs == nil)
      _ = try await connection.exec("rm -f \(broken)")

      try host.tmuxPath = ""
      session.newTab()
      try await wait(for: "the next shell") { session.selectedTab?.isRunning == true }
      #expect(session.keptTabCount == 1)
      #expect(session.tmuxForNewTabs != nil)
    }
  }

  enum Leaving: CaseIterable {
    /// The session is over when its last tab is closed.
    case closingTheLastTab
    /// Right after closing one of two tabs.
    case disconnecting
    /// The same, while a new tab waits for the closed one to end.
    case disconnectingWhileOpening
  }

  /// tmux may crash if one session starts while another ends, also on two connections.
  @Test(arguments: Leaving.allCases)
  func opensTabsAfterTheOldOnesHaveEnded(leaving: Leaving) async throws {
    try await runWithTmux {
      let connection = try await TestServer.connect()
      defer { connection.close() }
      let real = try #require(try await tmux.program(over: connection)).path
      let slow = "/tmp/\(tmux.socket)-slow"
      let log = "\(slow).log"
      let script = """
        #!/bin/sh
        case "$*" in
          *new-session*|*attach-session*) echo start >>\(log) ;;
          *kill-session*) echo end >>\(log); sleep 1; \(real) "$@"; echo ended >>\(log); exit ;;
        esac
        exec \(real) "$@"
        """
      _ = try await connection.exec(
        "echo \(ShellSession.shellQuote(script)) >\(slow); chmod +x \(slow)"
      )
      try host.tmuxPath = slow
      try await connect()
      let tab = try #require(session.selectedTab)
      // How often a tab starts at least. A server that is too busy for it gets another try.
      var startCount = 1
      if leaving != .closingTheLastTab {
        session.newTab()
        startCount += 1
        try await wait(for: "the second shell") { session.tabs.allSatisfy(\.isRunning) }
      }
      session.close(tab)
      if leaving != .closingTheLastTab {
        _ = try await connection.exec(
          "until grep -q end \(log); do sleep 0.1; done",
          timeout: .seconds(10)
        )
        if leaving == .disconnectingWhileOpening {
          session.newTab()
          try await Task.sleep(for: .milliseconds(100))
        }
        session.disconnect()
      }
      #expect(!session.isLive)

      // A task connects without a terminal, and then the user wants one, and another.
      let tabCount = max(session.tabs.count, 1) + 1
      await session.connect(openTerminal: false)
      session.openTabs()
      session.newTab()
      startCount += tabCount
      try await wait(for: "the shells") {
        session.tabs.count == tabCount && session.tabs.allSatisfy(\.isRunning)
      }
      let output = try await connection.exec("cat \(log); rm -f \(slow) \(log)").output
      let events = output.split(separator: "\n")
      #expect(events.count { $0 == "start" } >= startCount, "\(events)")
      #expect(events.contains("ended"), "\(events)")
      #expect(
        !zip(events, events.dropFirst()).contains { $0 == "end" && $1 != "ended" },
        "\(events)"
      )
      #expect(session.keptTabCount == tabCount)
    }
  }

  /// The same goes for a tab that was still starting when the user disconnected.
  @Test func opensTabsAfterOneThatWasStarting() async throws {
    try await runWithTmux {
      let connection = try await TestServer.connect()
      defer { connection.close() }
      let log = "/tmp/\(tmux.socket)-starts"
      // Only clients in control mode have these options.
      try await useTmux(
        thatFirstRuns: "echo start >>\(log); sleep 1; echo started >>\(log)",
        for: "-u\\ -C"
      )
      try await connect()
      session.newTab()
      _ = try await connection.exec(
        "until [ $(grep -cx start \(log)) = 2 ]; do sleep 0.1; done",
        timeout: .seconds(10)
      )
      session.disconnect()
      try await connect()
      try await wait(for: "the shells") {
        session.tabs.count == 2 && session.tabs.allSatisfy(\.isRunning)
      }
      let output = try await connection.exec("cat \(log); rm -f \(log)").output
      let events = output.split(separator: "\n")
      #expect(events.count { $0 == "started" } >= 4, "\(events)")
      #expect(
        !zip(events, events.dropFirst()).contains { $0 == "start" && $1 != "started" },
        "\(events)"
      )
    }
  }

  /// The connection lives on for a moment to end a closed tab, but not for a command that hasn't
  /// left yet.
  @Test func startsNoCommandAfterDisconnecting() async throws {
    try await runWithTmux {
      try await useTmux(thatFirstRuns: "sleep 1", for: "kill-session")
      try await connect()
      let tab = try #require(session.selectedTab)
      session.newTab()
      try await wait(for: "the second shell") { session.tabs.allSatisfy(\.isRunning) }
      let command = Task { try await session.exec("echo ran", timeLimit: 5) }
      // Long enough for it to ask for the user's shell first.
      await Task.yield()
      session.close(tab)
      session.disconnect()
      await #expect(throws: SSHClientError.self) { try await command.value }
    }
  }

  /// tmux's screen replaces the text, and somebody may be reading further up.
  @Test func keepsThePlaceInTheScrollback() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      let view = tab.terminalView
      type("for i in $(seq 1 200); do echo line-$i; done\r", in: tab)
      try await waitForScreen(tab, toShow: "line-200")
      try await waitForPrompt(in: tab)
      for columns in [97, 60] {
        view.scroll(toPosition: 0.3)
        let position = view.scrollPosition
        #expect(position > 0.2 && position < 0.4)
        resize(tab, columns: columns, rows: tab.rows)
        try await Task.sleep(for: .seconds(1))
        try await waitForTheSameScreen(in: tab)
        #expect(abs(view.scrollPosition - position) < 0.02)
      }
    }
  }

  /// tmux keeps as much as the terminal, and all of it comes back.
  @Test func bringsBackAsMuchScrollbackAsTheUserWants() async throws {
    try await runWithTmux {
      var limit = ScrollbackLimit.lines5000
      let first = ShellSession(host: try host, context: context, tmuxSocket: tmux.socket) { limit }
      defer { first.disconnect() }
      func numbers(in tab: ShellTab) -> [Int] {
        tab.recentText(lines: 6000).matches(of: /(?m)^line-(\d+)\s*$/).compactMap { Int($0.1) }
      }
      try await connect(first)
      let tab = try #require(first.selectedTab)
      type("for i in $(seq 1 4000); do echo line-$i; done\r", in: tab)
      try await waitForScreen(tab, toShow: "line-4000")
      #expect(numbers(in: tab) == Array(1...4000))

      try await lose(first)
      try await connect(first)
      try await waitForItsScreen(tab)
      #expect(numbers(in: tab) == Array(1...4000))

      // Less from the next connection on.
      limit = .lines1000
      #expect(tab.scrollbackLines == 5000)
      try await lose(first)
      try await connect(first)
      try await waitForItsScreen(tab)
      #expect(tab.scrollbackLines == 1000)
      let kept = numbers(in: tab)
      #expect(kept.last == 4000)
      #expect((900...1100).contains(kept.count))
      #expect(kept == Array((4001 - kept.count)...4000))
    }
  }

  /// The user opens the host while a task is connecting to it, which needs no terminal.
  @Test func showsItsTabsWhenATaskConnects() async throws {
    try await runWithTmux {
      try await connect()
      session.newTab()
      try await wait(for: "the second shell") { session.tabs.allSatisfy(\.isRunning) }
      let names = session.tabs.map(\.tmuxSession)
      session.disconnect()

      let next = ShellSession(host: try host, context: context, tmuxSocket: tmux.socket)
      defer { next.disconnect() }
      let task = Task { await next.connect(openTerminal: false) }
      try await wait(for: "the start") { next.isBusy }
      next.openTabs()
      #expect(next.tabs.isEmpty)
      await task.value
      try await wait(for: "the tabs") {
        next.tabs.count == 2 && next.tabs.allSatisfy(\.isRunning)
      }
      #expect(next.tabs.map(\.tmuxSession) == names)
    }
  }

  @Test func goesWithoutTmuxWhenThePathIsWrong() async throws {
    try await runWithTmux {
      try host.tmuxPath = "/nowhere/tmux"
      try await connect()
      let tab = try #require(session.selectedTab)
      #expect(tab.tmuxSession == nil)
      #expect(try host.tmux == .wrongPath)
      type("echo plain-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "plain-2")
      // It's looked for again once the path is another.
      try host.tmuxPath = ""
      session.newTab()
      let next = try #require(session.selectedTab)
      try await wait(for: "the next shell") { next.isRunning }
      #expect(next.tmuxSession != nil)
    }
  }

  @Test func followsTheSizeOfTheTerminal() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("stty size\r", in: tab)
      try await waitForScreen(tab, toShow: "\(tab.rows) \(tab.columns)")
      let long = String(repeating: "0123456789", count: 12)
      type("clear; echo '\(long)'; echo long-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "long-2")
      for columns in [97, 31, 60] {
        let rows = tab.rows
        resize(tab, columns: columns, rows: rows)
        // tmux passes on a change that comes soon after another one a little later.
        try await Task.sleep(for: .milliseconds(400))
        type("stty size\r", in: tab)
        try await waitForScreen(tab, toShow: "\(rows) \(columns)")
        let text = tab.recentText(lines: 200).replacingOccurrences(of: "\0", with: "")
        #expect(text.contains(long.prefix(columns) + "\n" + long.dropFirst(columns).prefix(5)))
        try await waitForTheSameScreen(in: tab)
      }
      // With the keyboard up and down, at the end of the scrollback and right after a clear.
      let rows = tab.rows
      type("for i in $(seq 1 100); do echo line-$i; done\r", in: tab)
      try await waitForScreen(tab, toShow: "line-100")
      for count in [rows / 2, rows] {
        resize(tab, columns: tab.columns, rows: count)
        try await waitForTheSameScreen(in: tab)
      }
      resize(tab, columns: tab.columns, rows: rows / 2)
      type("\u{C}", in: tab)
      try await waitForTheSameScreen(in: tab)
      resize(tab, columns: tab.columns, rows: rows)
      try await waitForTheSameScreen(in: tab)

      // The keyboard goes and is right back, and it goes while a program has the screen.
      resize(tab, columns: tab.columns, rows: rows / 2)
      type("\u{C}", in: tab)
      try await waitForTheSameScreen(in: tab)
      resize(tab, columns: tab.columns, rows: rows)
      resize(tab, columns: tab.columns, rows: rows / 2)
      try await Task.sleep(for: .milliseconds(400))
      try await waitForTheSameScreen(in: tab)
      type("\u{C}", in: tab)
      type("/usr/bin/vi\r", in: tab)
      let terminal = tab.terminalView.getTerminal()
      try await wait(for: "the program") { terminal.isCurrentBufferAlternate }
      try await waitForTheSameScreen(in: tab)
      resize(tab, columns: tab.columns, rows: rows)
      try await waitForTheSameScreen(in: tab)
      // tmux looks once a second whether there's another screen.
      try await Task.sleep(for: .milliseconds(1500))
      type(":q!\r", in: tab)
      try await wait(for: "the main screen") { !terminal.isCurrentBufferAlternate }
      try await waitForTheSameScreen(in: tab)
    }
  }

  /// The main screen behind the program has another size by the time it's back.
  @Test func turnsBehindAFullScreenProgram() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      let terminal = tab.terminalView.getTerminal()
      let long = String(repeating: "0123456789", count: 12)
      type("clear; for i in 1 2 3 4 5; do echo \(long); done; echo long-$((1+1))\r", in: tab)
      try await waitForScreen(tab, toShow: "long-2")
      type("/usr/bin/vi\r", in: tab)
      try await waitForScreen(tab, toShow: "~")
      resize(tab, columns: 97, rows: 20)
      try await Task.sleep(for: .milliseconds(500))
      try await waitForTheSameScreen(in: tab)
      #expect(terminal.isCurrentBufferAlternate)
      type(":q!\r", in: tab)
      try await wait(for: "the main screen") { !terminal.isCurrentBufferAlternate }
      try await waitForTheSameScreen(in: tab)
      let text = tab.recentText(lines: 200).replacingOccurrences(of: "\0", with: "")
      #expect(text.contains(long.prefix(97) + "\n" + long.dropFirst(97)))
    }
  }

  /// tmux passes on what comes, but its answer to a question is the only one.
  @Test func answersQuestionsOnce() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type(
        """
        bash -c 'stty -echo; printf "\\033[6n"; IFS= read -r -d R -t 5 a; \
        IFS= read -r -d R -t 1 b; stty echo; echo "got-$((${#a} > 3))-${#b}"'\r
        """,
        in: tab
      )
      try await waitForScreen(tab, toShow: "got-1-0")
      // In there it doesn't look like tmux, so the user's own is a command away.
      type("echo \"in-[$TMUX$TMUX_PANE]-$TERM\"\r", in: tab)
      try await waitForScreen(tab, toShow: "in-[]-xterm-256color")
    }
  }

  @Test func stopsAFloodWithControlC() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      type("awk 'BEGIN { while (1) print \"flood\" }'\r", in: tab)
      try await waitForScreen(tab, toShow: "flood")
      // On a slow machine tmux may hold this back until the next sign of life.
      try await wait(for: "the name of the program", limit: .seconds(30)) { tab.label == "awk" }
      try await Task.sleep(for: .milliseconds(500))
      type("\u{3}", in: tab)
      type("echo quiet-$((2+2))\r", in: tab)
      try await waitForScreen(tab, toShow: "quiet-4", limit: .seconds(15))
      try await wait(for: "the shell", limit: .seconds(30)) { tab.program == nil }
    }
  }

  /// Up to tmux 3.6 the server may crash when a session ends while its client is still behind.
  @Test(arguments: [nil, "seq 1 3000000; exit\r"])
  func endsATabInTheMiddleOfAFlood(command: String?) async throws {
    try await runWithTmux {
      try await connect()
      let first = try #require(session.selectedTab)
      session.newTab()
      let second = try #require(session.selectedTab)
      try await wait(for: "the second shell") { second.isRunning }
      type(command ?? "yes flood\r", in: second)
      try await Task.sleep(for: .milliseconds(500))
      if command == nil { session.close(second) }
      try await wait(for: "the end of the flood", limit: .seconds(60)) { !second.isRunning }
      // tmux looks after its clients once a second.
      try await Task.sleep(for: .seconds(3))
      try await waitForSessions([try #require(first.tmuxSession)])
      type("echo well-$((1+1))\r", in: first)
      try await waitForScreen(first, toShow: "well-2")
    }
  }

  /// A phone that vanishes stops reading, and its connection may stay open or not.
  @Test(arguments: [false, true])
  func letsProgramsRunWhenNobodyReads(isClosed: Bool) async throws {
    try await runWithTmux {
      let (phone, connection) = (try await TestServer.connect(), try await TestServer.connect())
      defer {
        phone.close()
        connection.close()
      }
      // The parent of a command is the sshd of its connection.
      let link = try await phone.exec("echo $PPID").output
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let program = try #require(try await tmux.program(over: connection))
      var server = TmuxServer(path: program.path, socket: tmux.socket)
      server.checkInterval = 2
      let shell = try await phone.openTmux(
        session: "tern-stalled",
        on: server,
        columns: 80,
        rows: 24
      )
      defer { shell.close() }
      let client = try #require(try await tmux.clients().first)
      // Bursts of output, as from a build, with a line for each outside of tmux. It takes many to
      // fill all buffers on the way. After those, a few show that the program still runs, and leave
      // a small computer the time to answer.
      let log = "/tmp/\(tmux.socket)-log"
      let loop = """
        x=$(head -c 600000 /dev/zero | tr '\\0' x); \
        burst() { printf %s "$x"; echo burst >>\(log); sleep $1; }; \
        for i in $(seq 100); do burst 0.05; done; \
        while :; do burst 0.2; done
        """
      let target = "-t '=tern-stalled:'"
      try await tmux.run("send-keys \(target) -l \(ShellSession.shellQuote(loop))")
      try await tmux.run("send-keys \(target) Enter")
      func bursts() async throws -> Int {
        let output = try await connection.exec("grep -c burst \(log)").output
        return Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      }
      let reader = Task { while await shell.read() != nil {} }
      defer { reader.cancel() }
      try await Task.sleep(for: .seconds(1))
      if isClosed {
        phone.close()
      } else {
        // Nothing gets through any more, and nobody notices.
        Task { try? await connection.exec("kill -STOP \(link); sleep 20; kill -CONT \(link)") }
      }
      try await Task.sleep(for: .seconds(7))
      let before = try await bursts()
      try await Task.sleep(for: .seconds(1))
      let after = try await bursts()
      let screen = try await tmux.run("capture-pane -p \(target)").output
      #expect(after > before, "\(screen.suffix(600))")
      #expect(try await tmux.clients().isEmpty)
      // tmux 3.7 doesn't list a client that is stuck on its way out. A dead one stays as a zombie
      // while its sshd is stopped. BusyBox's ps has no -A.
      let processes = "(ps -A -o pid,stat 2>/dev/null || ps -o pid,stat)"
      let running = try await connection.exec("\(processes) | grep '^ *\(client) *[^ Z]'")
      #expect(running.exitStatus == 1, "\(running.output)")
      try await tmux.run("kill-session \(target)")
      _ = try await connection.exec("rm -f \(log)")
    }
  }

  /// With signs of life, a tab stays attached for as long as it's open.
  @Test func staysAttachedWhileTernIsThere() async throws {
    try await runWithTmux {
      let connection = try await TestServer.connect()
      defer { connection.close() }
      let program = try #require(try await tmux.program(over: connection))
      var server = TmuxServer(path: program.path, socket: tmux.socket)
      server.checkInterval = 4
      func open() async throws -> SSHChannel {
        try await connection.openTmux(session: "tern-alive", on: server, columns: 80, rows: 24)
      }
      let shell = try await open()
      #expect(!shell.isReturning)
      // Two looks at whether Tern is there, and a bit.
      try await Task.sleep(for: .seconds(9))
      let clients = try await tmux.clients()
      #expect(clients.count == 1)
      // The next one takes over.
      let next = try await open()
      #expect(next.isReturning)
      let after = try await tmux.clients()
      #expect(after.count == 1)
      #expect(after != clients)
      // Nobody can look up what was typed.
      next.write(Array("secret".utf8)[...])
      try await Task.sleep(for: .milliseconds(300))
      #expect(try await !tmux.run("show-messages").output.contains("send-keys"))
      next.close()
    }
  }

  /// On a busy server, tmux 3.7 and later leave out parts of their answers, and take names for
  /// empty ones.
  @Test func copesWithABusyServer() async throws {
    try await runWithTmux {
      let connection = try await TestServer.connect()
      defer { connection.close() }
      let real = try #require(try await tmux.program(over: connection)).path
      let busy = "/tmp/\(tmux.socket)-busy"
      // Every other answer is cut short, and so is every sign of life. The first session has no
      // name.
      // The system has something to say about every program, which isn't part of any answer.
      let script = """
        #!/bin/sh
        echo "$0: no version information available" >&2
        cut() { if [ -e \(busy).$1 ]; then rm \(busy).$1; return 1; fi; echo >\(busy).$1; }
        case "$*" in
          *@tern_alive*) echo; exit ;;
          *list-clients*) cut clients && { echo; exit; } ;;
          *list-sessions*) cut sessions && { echo; exit; } ;;
          *display-message*) cut message && { echo; exit; } ;;
          *new-session*)
            if cut name; then
              for word; do
                shift
                [ "$word" = tern-busy ] && word=
                set -- "$@" "$word"
              done
            fi ;;
        esac
        exec \(real) "$@"
        """
      _ = try await connection.exec(
        "echo \(ShellSession.shellQuote(script)) >\(busy); chmod +x \(busy)"
      )
      var server = TmuxServer(path: busy, socket: tmux.socket)
      server.checkInterval = 1
      func open() async throws -> SSHChannel {
        try await connection.openTmux(session: "tern-busy", on: server, columns: 80, rows: 24)
      }
      let shell = try await open()
      #expect(!shell.isReturning)
      // The one without a name is gone, and its client doesn't hang.
      #expect(try await tmux.sessions() == ["tern-busy"])
      let processes = "(ps -A -o args 2>/dev/null || ps -o args)"
      var running = 0
      for _ in 0..<20 where running != 2 {
        try await Task.sleep(for: .milliseconds(100))
        // BusyBox puts a name in braces in front.
        let command = "\(processes) | grep -Ec '^([{].*[}] )?\(real) -L \(tmux.socket) .*-C'"
        let output = try await connection.exec(command).output
        running = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      }
      #expect(running == 2, "The server, which was a client's child, and the new client")
      #expect(try await connection.tmuxSessions(on: server) == ["tern-busy"])

      // Nobody can tell whether Tern shows signs of life, so it counts as there.
      try await Task.sleep(for: .seconds(4))
      let clients = try await tmux.clients()
      #expect(clients.count == 1)
      #expect(try await connection.tmuxOccupant(of: "tern-busy", on: server) == .shell)
      // The next one still finds the old client, and takes over.
      let next = try await open()
      #expect(next.isReturning)
      let after = try await tmux.clients()
      #expect(after.count == 1)
      #expect(after != clients)
      next.close()
    }
  }

  @Test func sendsEverythingInOrder() async throws {
    try await runWithTmux {
      try await connect()
      let tab = try #require(session.selectedTab)
      // More than fits in one command, and with characters that mean something to tmux and shells.
      // In several lines, because macOS drops what a line has over 1024 bytes if the shell isn't
      // back at its prompt yet.
      let line = String(repeating: "a;b \\ 'c' \"d\" #{e} é 😀 ~", count: 10)
      let text = Array(repeating: line, count: 4).joined(separator: "\r")
      type("cat >/dev/null <<'END'; echo read-$((1+1))\r", in: tab)
      type("END\r", in: tab)
      try await waitForScreen(tab, toShow: "read-2")
      type("wc -c <<'END'\r\(text)\rEND\r", in: tab)
      try await wait(for: "the count") {
        lines(of: tab).contains {
          $0.trimmingCharacters(in: .whitespaces) == "\(text.utf8.count + 1)"
        }
      }
    }
  }
}

/// The tmux on the test server, on a socket that no other test uses.
///
/// A server that was told to quit takes its time if a client is stuck, and would turn the next test
/// away. scripts/test.sh ends those that are left, and goes by the start of the socket's name.
nonisolated struct TmuxTestServer {
  var socket = "tern-test-\(TestServer.port ?? 0)-\(UUID().uuidString.prefix(8))"

  /// Looks for the server's tmux.
  ///
  /// A test can keep the server so busy that the usual time isn't enough.
  ///
  /// - Parameter connection: The connection to look on.
  /// - Returns: The tmux, or nil if there is none.
  /// - Throws: What `SSHConnection.findTmux` throws.
  func program(over connection: SSHConnection) async throws -> TmuxProgram? {
    try await connection.findTmux(customPath: "", limit: .seconds(60)).found
  }

  @discardableResult
  func run(_ command: String) async throws -> SSHExecResult {
    let connection = try await TestServer.connect()
    defer { connection.close() }
    let path = try #require(try await program(over: connection)).path
    return try await connection.exec("\(path) -L \(socket) \(command)")
  }

  /// Ends the server and all of its sessions, and returns once it's gone.
  ///
  /// It stays until its last client has left, and turns new ones away meanwhile. A client never
  /// leaves if its connection closed before its last line was read, so it's ended after a while.
  /// What a test wrote next to the socket's name in /tmp goes as well.
  ///
  /// - Throws: An error if the test server can't be reached or has no tmux.
  func end() async throws {
    try await run("kill-server; sh -c 'rm -f /tmp/\(socket)-*'")
    for round in 0..<40 {
      let answer = try await run("list-sessions 2>&1").output
      if !answer.contains("exited") { return }
      if round == 10 {
        let connection = try await TestServer.connect()
        defer { connection.close() }
        // Written like this, the pattern doesn't match the shell that runs it.
        _ = try await connection.exec("pkill -9 -f '[t]\(socket.dropFirst())'")
      }
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  /// The names of the sessions.
  ///
  /// One without a name counts as well.
  ///
  /// - Throws: An error if the test server can't be reached or has no tmux.
  func sessions() async throws -> Set<String> {
    let lines = try await list("sessions", format: "#{session_name}:#{session_id}") {
      $0.contains(":$")
    }
    return Set(lines.map { String($0.prefix { $0 != ":" }) })
  }

  /// The process IDs of the clients.
  ///
  /// - Throws: An error if the test server can't be reached or has no tmux.
  func clients() async throws -> [Int] {
    try await list("clients", format: "#{client_pid}") { Int($0) != nil }.compactMap { Int($0) }
  }

  /// Lists something, again if a busy tmux leaves out a part of a line, or all of it.
  ///
  /// - Parameters:
  ///   - things: What to list, as in the tmux command `list-<things>`.
  ///   - format: What tmux writes for each of them, in its own notation.
  ///   - isComplete: Whether a line has all of its parts.
  /// - Returns: The lines from the last of up to 10 tries, even if it isn't complete either.
  /// - Throws: An error if the test server can't be reached or has no tmux.
  private func list(
    _ things: String,
    format: String,
    isComplete: (Substring) -> Bool
  ) async throws -> [Substring] {
    var lines: [Substring] = []
    for _ in 0..<10 {
      lines = try await run("list-\(things) -F '\(format)' 2>/dev/null").output
        .split(separator: "\n", omittingEmptySubsequences: false)
        .dropLast()
      if lines.allSatisfy(isComplete) { break }
    }
    return lines
  }
}
