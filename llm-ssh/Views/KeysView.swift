import SwiftUI

struct KeysView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Keys")
                        .font(.system(size: 32, weight: .bold))
                        .tracking(-0.64)
                        .foregroundStyle(Theme.text)
                        .padding(.bottom, 6)

                    SectionLabel("Identities")
                    GroupedCard {
                        ForEach(model.identities) { identity in
                            IdentityRow(
                                identity: identity,
                                isDefault: identity.id == model.defaultIdentityID,
                                onMakeDefault: { model.defaultIdentityID = identity.id },
                                onRenew: { model.renew(identity) }
                            )
                        }
                    }

                    SectionLabel("Model").padding(.top, 10)
                    GroupedCard {
                        MenuRow(title: "Provider", selection: $model.provider, options: MockData.providers)
                        MenuRow(title: "Fallback when offline", selection: $model.offlineFallback,
                                options: MockData.offlineFallbacks)
                    }

                    SectionLabel("Safety rules").padding(.top, 10)
                    GroupedCard {
                        ToggleRow(title: "Auto-run read-only commands", isOn: $model.autoRunReadOnly)
                        ToggleRow(title: "Face ID for sudo & deletes", isOn: $model.biometricsForSudo)
                        ToggleRow(title: "Redact secrets before sending", subtitle: "Keys, tokens, .env values",
                                  isOn: $model.redactSecrets)
                        ToggleRow(title: "Let agent run on prod hosts", subtitle: "Hosts tagged prod stay manual",
                                  isOn: $model.agentOnProd)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(Theme.background)
            .hideNavigationBar()
        }
    }
}

struct IdentityRow: View {
    let identity: Identity
    let isDefault: Bool
    var onMakeDefault: () -> Void
    var onRenew: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(identity.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(identity.detail)
                    .font(.mono(11.5))
                    .foregroundStyle(Theme.textMuted)
            }
            Spacer()
            if isDefault {
                Text("Default").font(.system(size: 12)).foregroundStyle(Theme.success)
            } else if identity.kind == .certificate {
                Button("Renew", action: onRenew)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Use as default", systemImage: "checkmark", action: onMakeDefault)
                .disabled(isDefault)
        }
    }
}

struct MenuRow: View {
    let title: String
    @Binding var selection: String
    let options: [String]

    var body: some View {
        HStack {
            Text(title).font(.system(size: 15)).foregroundStyle(Theme.text)
            Spacer()
            Menu {
                Picker(title, selection: $selection) {
                    ForEach(options, id: \.self) { Text($0).tag($0) }
                }
            } label: {
                Text("\(selection) ›")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

struct ToggleRow: View {
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15)).foregroundStyle(Theme.text)
                if let subtitle {
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.textMuted)
                }
            }
        }
        .tint(Theme.accent)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

#Preview {
    KeysView()
        .environment(AppModel())
        .preferredColorScheme(.dark)
}
