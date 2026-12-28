import Testing

@testable import llm_ssh

@Suite("Time in the background")
struct BackgroundHoldTests {
  private let system = FakeBackgroundTime()

  @Test func holdsOnceWhileWanted() {
    let hold = system.makeHold()
    hold.update(isWanted: false)
    #expect(system.begun == 0)
    hold.update(isWanted: true)
    hold.update(isWanted: true)
    #expect(hold.isHeld)
    #expect(system.begun == 1)
    hold.update(isWanted: false)
    hold.update(isWanted: false)
    #expect(!hold.isHeld)
    #expect(system.ended == 1)
  }

  /// iOS kills an app that still holds a background task after its time is up.
  @Test func endsWhenTheTimeIsUp() {
    let hold = system.makeHold()
    hold.update(isWanted: true)
    system.expire()
    #expect(!hold.isHeld)
    #expect(system.ended == 1)
    // No new one until the app has been back.
    hold.update(isWanted: true)
    #expect(system.begun == 1)
    hold.renew()
    hold.update(isWanted: true)
    #expect(system.begun == 2)
    #expect(system.ended == 1)
  }

  @Test func copesWithoutAnyTime() {
    system.isAvailable = false
    let hold = system.makeHold()
    hold.update(isWanted: true)
    #expect(!hold.isHeld)
    hold.update(isWanted: false)
    #expect(system.ended == 0)
  }
}

/// Stands in for iOS, counting what was asked of it.
final class FakeBackgroundTime {
  var isAvailable = true
  private(set) var begun = 0
  private(set) var ended = 0
  private var onExpiry: (() -> Void)?

  var isHeld: Bool { begun > ended }

  func makeHold() -> BackgroundHold {
    BackgroundHold { [self] onExpiry in
      guard isAvailable else { return nil }
      begun += 1
      self.onExpiry = onExpiry
      return { self.ended += 1 }
    }
  }

  func expire() {
    onExpiry?()
  }
}
