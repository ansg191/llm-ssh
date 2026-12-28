#if os(iOS)
  import UIKit
#endif

/// Asks iOS to let Tern run on for a while after it leaves the screen, while a session is live.
///
/// A suspended app can lose its sockets, and its shells with them. iOS gives about 30 seconds,
/// which covers a short switch to another app.
final class BackgroundHold {
  /// Asks for the time, and returns what gives it back, or nil if there is none to have.
  ///
  /// The argument runs when the time is up. The time has to be given back before it returns.
  typealias Begin = @MainActor (_ onExpiry: @escaping @MainActor () -> Void) -> (() -> Void)?

  private let begin: Begin
  private var end: (() -> Void)?
  /// The time ran out, so there's no more until the app comes back to the foreground.
  private var isUsedUp = false

  init(begin: @escaping Begin = { BackgroundHold.beginBackgroundTask(onExpiry: $0) }) {
    self.begin = begin
  }

  var isHeld: Bool { end != nil }

  /// Allows a new hold after the time ran out.
  ///
  /// Call it when the app is on its way back to the foreground: iOS gives new time after that.
  func renew() {
    isUsedUp = false
  }

  /// Starts or ends the hold to match what's wanted.
  func update(isWanted: Bool) {
    if !isWanted {
      release()
    } else if end == nil, !isUsedUp {
      end = begin { [weak self] in
        self?.isUsedUp = true
        self?.release()
      }
    }
  }

  private func release() {
    end?()
    end = nil
  }

  private static func beginBackgroundTask(
    onExpiry: @escaping @MainActor () -> Void
  ) -> (() -> Void)? {
    #if os(iOS)
      let task = UIApplication.shared.beginBackgroundTask(
        withName: "SSH sessions",
        expirationHandler: onExpiry
      )
      guard task != .invalid else { return nil }
      return { UIApplication.shared.endBackgroundTask(task) }
    #else
      return nil
    #endif
  }
}
