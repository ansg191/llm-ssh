import Foundation
import Testing
import XCUIAutomation

/// Drives the app through its main screens.
///
/// Each launch starts with an empty in-memory database and fresh settings (see UITesting.swift in
/// the app).
@MainActor
@Suite(.serialized)
struct TernUITests {
  private nonisolated static let environment = ProcessInfo.processInfo.environment

  nonisolated static var serverAvailable: Bool {
    environment["TERN_TEST_SSH_PORT"] != nil && environment["TERN_TEST_SSH_KEY"] != nil
  }

  /// How long to wait for the UI to change.
  ///
  /// Hosted CI simulators can take 20 s over a single XCUITest step; a passing wait returns as soon
  /// as the element shows up.
  private nonisolated static let patience: TimeInterval = 30

  private func launch(_ arguments: [String] = [], withTestKey: Bool = false) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["-ui-testing"] + arguments
    if withTestKey, let key = Self.environment["TERN_TEST_SSH_KEY"] {
      app.launchEnvironment["TERN_TEST_SSH_KEY"] = key
    }
    app.launch()
    // On slow CI simulators the app is sometimes gone right after a launch reports success.
    // Try once more; an app that really crashes at launch fails the second time too.
    if !app.wait(for: .runningForeground, timeout: 30) {
      print("Tern wasn't running after launch (state \(app.state.rawValue)); launching again")
      app.launch()
      #expect(
        app.wait(for: .runningForeground, timeout: 30),
        "Tern didn't stay running after launch"
      )
    }
    return app
  }

  private func type(_ text: String, into label: String, in app: XCUIApplication) {
    let field = app.textFields[label]
    field.tap()
    field.typeText(text)
  }

  private func text(containing fragment: String, in app: XCUIApplication) -> XCUIElement {
    // Any element type: iOS 27.0 doesn't expose a form footer as static text, though 27.3 does.
    app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment))
      .firstMatch
  }

  /// Quits the app so the next test's launch doesn't have to.
  ///
  /// On slow CI simulators XCUITest sometimes fails to terminate an app that already passed its
  /// checks; that isn't Tern's fault.
  private func close(_ app: XCUIApplication) {
    withKnownIssue(
      "XCUITest can fail to terminate the app on slow simulators",
      isIntermittent: true
    ) {
      app.terminate()
    }
  }

  /// Every visible label, for failure messages.
  private func screenText(_ app: XCUIApplication) -> String {
    app.staticTexts.allElementsBoundByIndex.map(\.label).filter { !$0.isEmpty }.joined(
      separator: " | "
    )
  }

  private func openNewHost(in app: XCUIApplication) {
    app.buttons["Add host"].firstMatch.tap()
    #expect(app.navigationBars["Add host"].waitForExistence(timeout: Self.patience))
  }

  @Test func addsAHostByHand() {
    let app = launch()
    defer { close(app) }
    #expect(app.staticTexts["No hosts yet"].waitForExistence(timeout: Self.patience))
    openNewHost(in: app)

    let test = app.buttons["Test connection"]
    let save = app.buttons["Save"]
    #expect(test.exists)
    #expect(!test.isEnabled)
    #expect(!save.isEnabled)

    type("box", into: "Name", in: app)
    type("10.0.0.9", into: "Host", in: app)
    type("ops", into: "User", in: app)
    #expect(test.isEnabled)
    #expect(save.isEnabled)

    save.tap()
    #expect(app.staticTexts["box"].waitForExistence(timeout: Self.patience))
    #expect(!app.staticTexts["No hosts yet"].exists)
  }

  @Test func refusesADuplicateName() {
    let app = launch(["-sample-data"])
    defer { close(app) }
    #expect(app.staticTexts["web-01"].waitForExistence(timeout: Self.patience))
    app.buttons["Add"].firstMatch.tap()
    app.buttons["Add host"].firstMatch.tap()
    type("web-01", into: "Name", in: app)
    type("10.0.0.9", into: "Host", in: app)
    #expect(
      text(containing: "already called web-01", in: app).waitForExistence(timeout: Self.patience)
    )
    #expect(!app.buttons["Save"].isEnabled)
  }

  @Test func showsTheSampleHosts() {
    let app = launch(["-sample-data"])
    defer { close(app) }
    #expect(app.staticTexts["web-01"].waitForExistence(timeout: Self.patience))
    #expect(app.staticTexts["homelab-nas"].exists)
    #expect(app.staticTexts["k8s-cp-01"].exists)
  }

  @Test func testConnectionNeedsAKey() {
    let app = launch()
    defer { close(app) }
    #expect(app.staticTexts["No hosts yet"].waitForExistence(timeout: Self.patience))
    openNewHost(in: app)
    type("127.0.0.1", into: "Host", in: app)
    type("tern", into: "User", in: app)
    app.buttons["Test connection"].tap()
    #expect(
      text(containing: "No key to sign in with", in: app).waitForExistence(timeout: Self.patience)
    )
  }

  @Test(
    .enabled(if: TernUITests.serverAvailable, "Run scripts/test.sh to start the test SSH server")
  )
  func testConnectionFillsInTheOS() throws {
    let port = try #require(Self.environment["TERN_TEST_SSH_PORT"])
    let user = Self.environment["TERN_TEST_SSH_USER"] ?? "tern"
    let os = Self.environment["TERN_TEST_SSH_OS"] ?? "Alpine"
    let app = launch(withTestKey: true)
    defer { close(app) }
    #expect(app.staticTexts["No hosts yet"].waitForExistence(timeout: Self.patience))
    openNewHost(in: app)
    type("test-server", into: "Name", in: app)
    type("127.0.0.1", into: "Host", in: app)
    type(user, into: "User", in: app)
    // Put the cursor after the default "22", clear it, then type the test port.
    let portField = app.textFields["Port"]
    portField.tap()
    portField.doubleTap()  // selects the "22"
    portField.typeText(port)
    #expect(portField.value as? String == port)

    app.buttons["Test connection"].tap()
    let trust = app.buttons["Trust and connect"]
    try #require(
      trust.waitForExistence(timeout: 15),
      "No host key prompt. Screen: \(screenText(app))"
    )
    #expect(app.staticTexts["Trust this server?"].exists)
    trust.tap()

    #expect(
      text(containing: "Found \(os)", in: app).waitForExistence(timeout: 20),
      "Screen: \(screenText(app))"
    )
    // The form only has the rows that are on the screen.
    let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", os)).firstMatch
    for _ in 0..<5 where !row.exists && !app.staticTexts[os].exists { app.swipeUp() }
    #expect(row.exists || app.staticTexts[os].exists)
  }

  @Test func showsEachFeaturesDefaultModel() {
    let app = launch()
    defer { close(app) }
    app.buttons["Keys"].firstMatch.tap()
    let provider = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Provider'"))
      .firstMatch
    #expect(provider.waitForExistence(timeout: Self.patience))
    provider.tap()
    let expected = [
      "commandBar": "Sonnet 5.5", "assistant": "Opus 5.5", "tasks": "Opus 5.5",
      "safetyCheck": "Haiku 5.5",
    ]
    for (feature, model) in expected {
      let menu = app.buttons["model.\(feature)"]
      #expect(menu.waitForExistence(timeout: Self.patience), "\(feature)")
      #expect(menu.label.contains(model), "\(feature): \(menu.label)")
    }
  }

  @Test func tasksStartEmpty() {
    let app = launch()
    defer { close(app) }
    app.buttons["Tasks"].firstMatch.tap()
    #expect(app.staticTexts["No tasks yet"].waitForExistence(timeout: Self.patience))
    // The send button only shows once there's something to send.
    #expect(!app.buttons["Start task"].exists)
    let field =
      app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
    field.tap()
    field.typeText("check disk space")
    #expect(app.buttons["Start task"].waitForExistence(timeout: Self.patience))
  }

  @Test func agentsStartEmpty() {
    let app = launch()
    defer { close(app) }
    app.buttons["Agents"].firstMatch.tap()
    #expect(app.staticTexts["No agent sessions yet"].waitForExistence(timeout: Self.patience))
    app.buttons["New session"].firstMatch.tap()
    #expect(
      text(containing: "Add a host first", in: app).waitForExistence(timeout: Self.patience),
      "The sheet shows: \(screenText(app))"
    )
  }

  @Test func listsAgentSessionsByWhatTheyNeed() {
    let app = launch(["-sample-data", "-sample-agents"])
    defer { close(app) }
    app.buttons["Agents"].firstMatch.tap()
    for label in ["Add a health check to the API", "Wants to run npm test", "opencode on web-01"] {
      #expect(
        text(containing: label, in: app).waitForExistence(timeout: Self.patience),
        "\(label) is missing. The screen shows: \(screenText(app))"
      )
    }
    // Nothing is connected, so nobody knows whether that one still works.
    #expect(text(containing: "Was working when you disconnected", in: app).exists)
    #expect(text(containing: "Update the dependencies", in: app).exists)
  }

  @Test func turnsAHostsAgentsOff() {
    let app = launch(["-sample-data", "-sample-agents"])
    defer { close(app) }
    let host = text(containing: "web-01", in: app)
    #expect(host.waitForExistence(timeout: Self.patience))
    host.press(forDuration: 1)
    let edit = app.buttons["Edit"].firstMatch
    #expect(edit.waitForExistence(timeout: Self.patience))
    edit.tap()
    #expect(app.navigationBars["Edit host"].waitForExistence(timeout: Self.patience))
    let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Agents, '")).firstMatch
    for _ in 0..<5 where !row.isHittable { app.swipeUp() }
    #expect(row.label == "Agents, 3 on")
    row.tap()
    let toggle = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'goose'")).firstMatch
    #expect(
      toggle.waitForExistence(timeout: Self.patience),
      "The page shows: \(screenText(app))"
    )
    // Claude Code is there, but not its adapter.
    #expect(text(containing: "Needs adapter", in: app).exists)
    toggle.switches.firstMatch.tap()
    app.navigationBars.buttons.firstMatch.tap()
    #expect(row.waitForExistence(timeout: Self.patience))
    #expect(row.label == "Agents, 2 on")
  }
}
