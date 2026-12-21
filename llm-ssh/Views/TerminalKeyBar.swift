#if os(iOS)
import SwiftTerm
import SwiftUI
import UIKit

/// Keys a phone keyboard lacks, shown under the terminal. It sits on top of the software
/// keyboard when that's up, and above the home indicator when it isn't.
struct TerminalKeyBar: View {
    let tab: ShellTab
    /// Switches from typing in the shell to the command bar.
    var onAsk: (() -> Void)?
    @State private var control = false
    @State private var keyboardVisible = false

    /// SwiftTerm posts this when it clears its control modifier after a key.
    private static let controlReset = Notification.Name("SwiftTerm.TerminalView.controlModifierReset")

    var body: some View {
        HStack(spacing: 5) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let onAsk {
                        KeyCap(icon: "sparkle", accent: true, action: onAsk)
                            .accessibilityLabel("Describe a command")
                    }
                    KeyCap(label: "esc") { send([0x1B]) }
                    KeyCap(label: "ctrl", selected: control) {
                        control.toggle()
                        tab.terminalView.controlModifier = control
                    }
                    KeyCap(icon: "arrow.right.to.line") { send([0x09]) }
                    ForEach(["~", "|", "/", "-"], id: \.self) { symbol in
                        // insertText applies the ctrl modifier, like typed keys.
                        KeyCap(label: symbol) { tab.terminalView.insertText(symbol) }
                    }
                }
                .padding(.horizontal, 8)
            }
            // Fade the scrolling keys out under the pinned ones, so it's clear there's more.
            .mask(
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 16)
                }
            )
            // Arrows stay pinned: they're the keys used most.
            RepeatingKeyCap(icon: "arrow.left") { arrow("D") }
            RepeatingKeyCap(icon: "arrow.down") { arrow("B") }
            RepeatingKeyCap(icon: "arrow.up") { arrow("A") }
            RepeatingKeyCap(icon: "arrow.right") { arrow("C") }
            KeyCap(icon: keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard") {
                if keyboardVisible {
                    _ = tab.terminalView.resignFirstResponder()
                } else {
                    _ = tab.terminalView.becomeFirstResponder()
                }
            }
            .accessibilityLabel(keyboardVisible ? "Hide keyboard" : "Show keyboard")
            .padding(.trailing, 8)
        }
        .padding(.vertical, 6)
        .background(Theme.bar.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
        .task {
            for await _ in NotificationCenter.default.notifications(named: Self.controlReset, object: tab.terminalView) {
                control = false
            }
        }
        .task {
            for await _ in NotificationCenter.default.notifications(named: UIResponder.keyboardWillShowNotification) {
                keyboardVisible = true
            }
        }
        .task {
            for await _ in NotificationCenter.default.notifications(named: UIResponder.keyboardWillHideNotification) {
                keyboardVisible = false
            }
        }
        .onAppear { keyboardVisible = tab.terminalView.isFirstResponder }
    }

    private func send(_ bytes: [UInt8]) {
        tab.terminalView.send(bytes)
    }

    /// Cursor keys, in the form the running program asked for (application or normal mode).
    private func arrow(_ final: Character) {
        let application = tab.terminalView.getTerminal().applicationCursor
        send([0x1B, application ? UInt8(ascii: "O") : UInt8(ascii: "["), UInt8(ascii: final.unicodeScalars.first!)])
    }
}

private struct KeyCapFace: View {
    var label: String?
    var icon: String?
    var selected = false
    var accent = false

    var body: some View {
        Group {
            if let icon {
                Image(systemName: icon).font(.system(size: 14, weight: .medium))
            } else if let label {
                Text(label).font(.mono(13, weight: .medium))
            }
        }
        .foregroundStyle(selected ? Theme.onAccent : accent ? Theme.accent : Theme.text)
        .frame(minWidth: 32, minHeight: 34)
        .padding(.horizontal, label.map { $0.count > 1 ? 6 : 0 } ?? 0)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? Theme.accent : Theme.surfaceRaised)
        )
        .contentShape(Rectangle())
    }
}

private struct KeyCap: View {
    var label: String?
    var icon: String?
    var selected = false
    var accent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            KeyCapFace(label: label, icon: icon, selected: selected, accent: accent)
        }
        .buttonStyle(.plain)
    }
}

/// A key that repeats while held, like the arrows on a hardware keyboard.
private struct RepeatingKeyCap: View {
    let icon: String
    let action: () -> Void
    @State private var repeating: Task<Void, Never>?

    var body: some View {
        KeyCapFace(icon: icon, selected: repeating != nil)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard repeating == nil else { return }
                        action()
                        repeating = Task {
                            try? await Task.sleep(for: .milliseconds(450))
                            while !Task.isCancelled {
                                action()
                                try? await Task.sleep(for: .milliseconds(70))
                            }
                        }
                    }
                    .onEnded { _ in
                        repeating?.cancel()
                        repeating = nil
                    }
            )
            .onDisappear { repeating?.cancel() }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}
#endif
