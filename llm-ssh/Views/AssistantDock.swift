import SwiftUI

/// The bar docked under the terminal: describe a command, and Tern types it at the prompt
/// for you to check and run. Questions and analysis live in the ✦ assistant instead.
struct CommandDock: View {
    @Bindable var assistant: AssistantSession
    var focused: FocusState<Bool>.Binding
    /// Switches to typing in the terminal.
    var onShell: () -> Void
    /// A generated command was typed at the prompt.
    var onInserted: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = assistant.generationError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                    Text(error).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        assistant.clearGenerationError()
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.dangerSoft)
            }
            HStack(spacing: 8) {
                Button(action: onShell) {
                    Text("$_")
                        .font(.mono(14, weight: .semibold))
                        .foregroundStyle(Theme.textMuted)
                        .frame(width: 44, height: 44)
                        .card(radius: 12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Type in the terminal")

                HStack(spacing: 8) {
                    Image(systemName: "sparkle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    // A vertical field doesn't end editing on Return, so the keyboard stays up from
                    // send until the command is in the terminal. Return arrives as a newline instead.
                    TextField("Describe a command", text: $assistant.commandDraft,
                              prompt: Text(placeholder).foregroundStyle(Theme.textMuted), axis: .vertical)
                        .lineLimit(1...3)
                        .font(.system(size: 15))
                        .foregroundStyle(assistant.isGenerating ? Theme.textMuted : Theme.text)
                        .autocorrectionDisabled()
                        .focused(focused)
                        .submitLabel(.go)
                        .onChange(of: assistant.commandDraft) { old, new in
                            guard new.contains(where: \.isNewline) else { return }
                            // Return adds one newline; a paste can bring several, which become spaces.
                            let pressedReturn = new.count == old.count + 1
                            assistant.commandDraft = new
                                .split(whereSeparator: \.isNewline)
                                .joined(separator: " ")
                                .trimmingCharacters(in: .whitespaces)
                            if pressedReturn { generate() }
                        }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .card(radius: 12, stroke: Theme.accent.opacity(focused.wrappedValue ? 1 : 0.55))
                .shadow(color: Theme.accent.opacity(focused.wrappedValue ? 0.3 : 0), radius: 10)

                if assistant.isGenerating {
                    Button {
                        assistant.cancelGeneration()
                    } label: {
                        ProgressView()
                            .tint(Theme.accent)
                            .frame(width: 44, height: 44)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surfaceRaised))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel")
                } else {
                    Button(action: generate) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(width: 44, height: 44)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(assistant.commandDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Write command")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(Theme.bar.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
    }

    private var placeholder: String {
        assistant.plannedModelName == nil ? "Add an API key in Keys to write commands" : "Describe a command"
    }

    private func generate() {
        assistant.generateCommand(onInserted: onInserted)
    }
}

/// The model name, as a menu to switch Claude models when a Claude provider is set up.
struct ModelMenu: View {
    @Bindable var assistant: AssistantSession
    var short = true

    var body: some View {
        if assistant.canChooseModel {
            Menu {
                Picker("Model", selection: $assistant.claudeModel) {
                    ForEach(ClaudeModelChoice.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(short ? assistant.claudeModel.shortName : assistant.plannedModelName ?? assistant.claudeModel.displayName)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textSecondary)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("Model: \(assistant.claudeModel.displayName)")
        } else {
            Text(assistant.plannedModelName ?? "No model set up")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textMuted)
                .lineLimit(1)
        }
    }
}

