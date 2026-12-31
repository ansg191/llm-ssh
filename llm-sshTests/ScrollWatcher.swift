#if os(iOS)
  import QuartzCore
  import SwiftUI
  import UIKit

  /// Shows a view, and looks at every frame whether its scroll view is at its end.
  @MainActor
  final class ScrollWatcher: NSObject {
    /// What was wrong with a frame.
    struct Miss: Equatable, CustomStringConvertible {
      /// What the test did at the time.
      var step: String
      /// How far the end was from the bottom of the screen.
      var distance: Int

      var description: String { "\(step): \(distance) points" }
    }

    /// What the test does now.
    var step = ""
    /// The frames that weren't at the end, without repetitions.
    private(set) var misses: [Miss] = []
    private(set) var frameCount = 0
    private let window: UIWindow
    private var displayLink: CADisplayLink?

    init(_ view: some View, in scene: UIWindowScene) {
      window = UIWindow(windowScene: scene)
      super.init()
      window.rootViewController = UIHostingController(rootView: view)
      window.makeKeyAndVisible()
      displayLink = CADisplayLink(target: self, selector: #selector(look))
      displayLink?.add(to: .main, forMode: .common)
    }

    /// The scroll view that takes most of the screen.
    var scrollView: UIScrollView? {
      first(UIScrollView.self) { !($0 is UITextView) && $0.bounds.width > 300 }
    }

    /// Puts the cursor in the text field, which brings up the keyboard.
    func startTyping() { first(UITextView.self) { $0.isEditable }?.becomeFirstResponder() }

    func stopTyping() { window.endEditing(true) }

    func close() {
      displayLink?.invalidate()
      window.isHidden = true
    }

    private func first<Found: UIView>(
      _ type: Found.Type,
      where isRight: (Found) -> Bool
    ) -> Found? {
      var views: [UIView] = [window]
      while !views.isEmpty {
        let view = views.removeFirst()
        if let view = view as? Found, isRight(view) { return view }
        views += view.subviews
      }
      return nil
    }

    @objc private func look() {
      guard let scrollView else { return }
      frameCount += 1
      let insets = scrollView.adjustedContentInset
      let end = scrollView.contentSize.height + insets.bottom - scrollView.bounds.height
      let distance = max(-insets.top, end) - scrollView.contentOffset.y
      let miss = Miss(step: step, distance: Int(distance.rounded()))
      if abs(distance) > 1, misses.last != miss { misses.append(miss) }
    }
  }
#endif
