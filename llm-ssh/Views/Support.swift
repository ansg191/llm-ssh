import SwiftData
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum Clipboard {
    static func copy(_ string: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = string
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }
}

extension View {
    /// Environment for previews: sample data in memory, fresh settings.
    func previewEnvironment() -> some View {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "preview") ?? .standard)
        return environment(AppModel(settings: settings, context: PreviewContainer.shared.mainContext))
            .environment(settings)
            .modelContainer(PreviewContainer.shared)
            .preferredColorScheme(.dark)
    }

    /// Dark sheet styling shared by the editor forms.
    func editorSheetStyle() -> some View {
        scrollContentBackground(.hidden)
            .background(Theme.sheet)
            .tint(Theme.accent)
            .preferredColorScheme(.dark)
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    @ViewBuilder
    func numberKeyboard() -> some View {
        #if os(iOS)
        keyboardType(.numberPad)
        #else
        self
        #endif
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    var monospaced = false
    var valueColor = Theme.text

    var body: some View {
        Group {
            if monospaced {
                // Long machine values (fingerprints, keys) get their own line under the label.
                VStack(alignment: .leading, spacing: 4) {
                    labelText
                    Text(value)
                        .font(.mono(12))
                        .foregroundStyle(valueColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    labelText
                    Spacer(minLength: 12)
                    Text(value)
                        .foregroundStyle(valueColor)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    /// Never wraps: the value gives up width first.
    private var labelText: some View {
        Text(label)
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
            .fixedSize()
    }
}

/// Form row with a visible label and a right-aligned text field.
struct LabeledTextField: View {
    let label: String
    @Binding var text: String
    var prompt = ""

    var body: some View {
        LabeledContent(label) {
            TextField(label, text: $text, prompt: Text(prompt))
                .multilineTextAlignment(.trailing)
                .plainTextInput()
        }
    }
}

struct TagPill: View {
    let text: String
    var color = Theme.accent
    var background = Theme.warnBG

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(background))
    }
}
