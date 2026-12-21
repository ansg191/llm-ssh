import SwiftData
import SwiftUI

struct KeysView: View {
    @Environment(AppSettings.self) private var settings
    @Query(sort: \IdentityRecord.createdAt) private var identities: [IdentityRecord]

    @State private var showNewKey = false
    @State private var showImport = false

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    header

                    SectionLabel("Identities")
                    if identities.isEmpty {
                        emptyIdentities
                    } else {
                        GroupedCard {
                            ForEach(identities) { identity in
                                NavigationLink {
                                    IdentityDetailView(identity: identity)
                                } label: {
                                    IdentityRow(identity: identity)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    SectionLabel("Model").padding(.top, 10)
                    GroupedCard {
                        NavigationLink {
                            ProviderSettingsView()
                        } label: {
                            HStack {
                                Text("Provider").font(.system(size: 15)).foregroundStyle(Theme.text)
                                Spacer()
                                if !settings.hasAPIKey(for: settings.provider) {
                                    Text("no key").font(.system(size: 12)).foregroundStyle(Theme.accent)
                                }
                                Text("\(settings.provider.displayName) ›")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        MenuRow(title: "Fallback when offline", selection: $settings.offlineFallback)
                    }

                    SectionLabel("Safety rules").padding(.top, 10)
                    GroupedCard {
                        ToggleRow(title: "Auto-run read-only commands", isOn: $settings.autoRunReadOnly)
                        if settings.autoRunReadOnly {
                            ToggleRow(title: "Let Claude approve commands",
                                      subtitle: "Runs commands that do what you asked; tells you why when one needs your OK",
                                      isOn: $settings.modelSafetyCheck)
                        }
                        ToggleRow(title: "Face ID for sudo & deletes", isOn: $settings.biometricsForSudo)
                        ToggleRow(title: "Redact secrets before sending", subtitle: "Keys, tokens, .env values",
                                  isOn: $settings.redactSecrets)
                        ToggleRow(title: "Let agent run on prod hosts", subtitle: "Hosts tagged prod stay manual",
                                  isOn: $settings.agentOnProd)
                        ToggleRow(title: "Confirm hosts for tasks", subtitle: "Check the hosts Tern picked before a task starts",
                                  isOn: $settings.confirmTaskHosts)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(Theme.background)
            .hideNavigationBar()
        }
        .sheet(isPresented: $showNewKey) {
            NewIdentityView()
        }
        .sheet(isPresented: $showImport) {
            ImportKeyView()
        }
    }

    private var header: some View {
        HStack {
            Text("Keys")
                .font(.system(size: 32, weight: .bold))
                .tracking(-0.64)
                .foregroundStyle(Theme.text)
            Spacer()
            Menu {
                Button("New key…", systemImage: "key") { startNewKey() }
                Button("Import private key…", systemImage: "square.and.arrow.down") { showImport = true }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Theme.surface))
                    .overlay(Circle().strokeBorder(Theme.border))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add key")
        }
        .padding(.bottom, 6)
    }

    private var emptyIdentities: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("No keys yet")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("Create a key on this device, or import one you already use. \(KeyPolicy.summary)")
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.textSecondary)
            HStack(spacing: 10) {
                Button("New key", action: startNewKey).buttonStyle(.tern(.primary))
                Button("Import") { showImport = true }.buttonStyle(.tern(.secondary))
            }
        }
        .padding(16)
        .card()
    }

    private func startNewKey() {
        showNewKey = true
    }
}

struct IdentityRow: View {
    let identity: IdentityRecord

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(identity.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    if !identity.isAllowed {
                        TagPill(text: "not allowed", color: Theme.danger, background: Theme.dangerBG)
                    }
                }
                Text("\(identity.algorithm) · \(identity.shortFingerprint)")
                    .font(.mono(11.5))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
            }
            Spacer()
            if identity.isDefault, identity.isAllowed {
                Text("Default").font(.system(size: 12)).foregroundStyle(Theme.success)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textMuted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

struct MenuRow<Option: CaseIterable & Identifiable & Hashable & RawRepresentable>: View
where Option.AllCases: RandomAccessCollection, Option.RawValue == String {
    let title: String
    @Binding var selection: Option
    var label: (Option) -> String = { $0.rawValue }

    var body: some View {
        HStack {
            Text(title).font(.system(size: 15)).foregroundStyle(Theme.text)
            Spacer()
            Menu {
                Picker(title, selection: $selection) {
                    ForEach(Option.allCases) { Text(label($0)).tag($0) }
                }
            } label: {
                Text("\(label(selection)) ›")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

extension MenuRow where Option == OfflineFallback {
    init(title: String, selection: Binding<OfflineFallback>) {
        self.init(title: title, selection: selection, label: { $0.displayName })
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
        .previewEnvironment()
}
