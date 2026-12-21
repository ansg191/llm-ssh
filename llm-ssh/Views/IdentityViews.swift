import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct IdentityDetailView: View {
    @Bindable var identity: IdentityRecord

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \IdentityRecord.createdAt) private var identities: [IdentityRecord]
    @State private var confirmDelete = false
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let violation = identity.policyViolation {
                    Label {
                        Text("\(violation) Tern won't use this key. Delete it and create or import an allowed one.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.danger)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .card(radius: 12, fill: Theme.dangerBG, stroke: Theme.dangerBorder)
                }
                SectionLabel("Name")
                TextField("Name", text: $identity.name)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.text)
                    .plainTextInput()
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                    .card()

                SectionLabel("Public key").padding(.top, 10)
                Text(identity.publicKeyLine)
                    .font(.mono(11.5))
                    .lineSpacing(2)
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .card(fill: Theme.bar)
                HStack(spacing: 10) {
                    Button {
                        Clipboard.copy(identity.publicKeyLine)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.tern(.primary))
                    ShareLink(item: identity.publicKeyLine) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.tern(.secondary))
                }
                Text("Add this line to ~/.ssh/authorized_keys on each server you want to reach with this key.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textMuted)

                SectionLabel("Details").padding(.top, 10)
                GroupedCard {
                    InfoRow(label: "Type", value: identity.typeName)
                    InfoRow(label: "Fingerprint", value: identity.fingerprint, monospaced: true)
                    InfoRow(label: "Stored in", value: identity.storageName)
                    InfoRow(label: "Unlock", value: identity.requiresUserPresence ? "Face ID or passcode" : "While device is unlocked")
                    InfoRow(label: "Origin", value: identity.wasImported ? "Imported" : "Created on this device")
                    InfoRow(label: "Added", value: identity.createdAt.formatted(date: .abbreviated, time: .shortened))
                    InfoRow(label: "Used by", value: usedBy)
                }

                VStack(spacing: 10) {
                    if !identity.isDefault, identity.isAllowed {
                        Button("Use as default key") { makeDefault() }
                            .buttonStyle(.tern(.muted))
                    }
                    Button("Delete key") { confirmDelete = true }
                        .buttonStyle(.tern(.destructive))
                }
                .padding(.top, 14)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(Theme.background)
        .navigationTitle(identity.name)
        .confirmationDialog("Delete \(identity.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete key", role: .destructive, action: delete)
        } message: {
            Text("The private key is erased from this device and can't be recovered. Hosts that use it switch to the default key.")
        }
    }

    private var usedBy: String {
        let names = (identity.hosts ?? []).map(\.name).sorted()
        if names.isEmpty { return identity.isDefault ? "Hosts without a key set" : "No hosts" }
        return names.joined(separator: ", ")
    }

    private func makeDefault() {
        for other in identities { other.isDefault = other.persistentModelID == identity.persistentModelID }
        try? context.save()
    }

    private func delete() {
        let target = identity
        let account = identity.keychainAccount
        let wasDefault = identity.isDefault
        let remaining = identities.filter { $0.persistentModelID != target.persistentModelID }
        dismiss()
        Task {
            // Leave the screen first so nothing renders the deleted model.
            try? await Task.sleep(for: .milliseconds(450))
            KeyStore.deleteKey(account: account)
            context.delete(target)
            if wasDefault { (remaining.first(where: \.isAllowed) ?? remaining.first)?.isDefault = true }
            try? context.save()
        }
    }
}

struct NewIdentityView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var identities: [IdentityRecord]

    @State private var spec: KeySpec
    @State private var name: String
    @State private var requirePresence = true
    @State private var isCreating = false
    @State private var errorMessage: String?

    init() {
        let initial = KeySpec.available.first ?? .ecdsaP384
        _spec = State(initialValue: initial)
        _name = State(initialValue: initial.defaultName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Type", selection: $spec) {
                        ForEach(KeySpec.available) { spec in
                            Text(spec.displayName).tag(spec)
                        }
                    }
                    LabeledTextField(label: "Name", text: $name)
                    Toggle("Require Face ID or passcode", isOn: $requirePresence)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(spec.note)
                        if !spec.requiresSecureEnclave {
                            Text("The private key is kept in this device's Keychain and isn't synced to other devices. Tern can't export it.")
                        }
                    }
                }
                if isCreating {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Creating \(spec.displayName) key…").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.danger)
                    }
                }
            }
            .navigationTitle("New key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create)
                        .disabled(isCreating || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onChange(of: spec) { old, new in
                if name == old.defaultName { name = new.defaultName }
            }
        }
        .interactiveDismissDisabled(isCreating)
        .editorSheetStyle()
    }

    private func create() {
        let spec = spec
        let requirePresence = requirePresence
        isCreating = true
        errorMessage = nil
        Task {
            do {
                let stored = try await Task.detached(priority: .userInitiated) {
                    try KeyStore.generate(spec, requireUserPresence: requirePresence)
                }.value
                let identity = IdentityRecord(
                    name: name.trimmingCharacters(in: .whitespaces),
                    kind: stored.kind,
                    keyBits: stored.bits,
                    publicKeyBlob: stored.publicBlob,
                    keychainAccount: stored.account,
                    requiresUserPresence: requirePresence,
                    wasImported: false
                )
                identity.isDefault = !identities.contains { $0.isDefault && $0.isAllowed }
                context.insert(identity)
                try context.save()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isCreating = false
        }
    }
}

struct ImportKeyView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var identities: [IdentityRecord]

    @State private var parsed: ParsedPrivateKey?
    @State private var name = ""
    @State private var requirePresence = true
    @State private var errorMessage: String?
    @State private var showPicker = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Choose key file…") { showPicker = true }
                    PasteButton(payloadType: String.self) { strings in
                        load(strings.first ?? "", sourceName: nil)
                    }
                } footer: {
                    Text("OpenSSH, PEM or PKCS#8 private keys without a passphrase. \(KeyPolicy.summary) On a Mac, press ⌘⇧. in the file picker to show the hidden ~/.ssh folder.")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.danger)
                    }
                }

                if let parsed {
                    Section("Key") {
                        LabeledContent("Type", value: parsed.algorithmName)
                        LabeledContent("Fingerprint") {
                            Text(SSHKeyFormat.fingerprint(parsed.publicBlob))
                                .font(.mono(11.5))
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledTextField(label: "Name", text: $name)
                        Toggle("Require Face ID or passcode", isOn: $requirePresence)
                    }
                }
            }
            .navigationTitle("Import key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import", action: importKey)
                        .disabled(parsed == nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.item]) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let text = try? String(contentsOf: url, encoding: .utf8) {
                        load(text, sourceName: url.lastPathComponent)
                    } else {
                        errorMessage = "Couldn't read \(url.lastPathComponent) as text."
                    }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
        }
        .editorSheetStyle()
    }

    private func load(_ text: String, sourceName: String?) {
        parsed = nil
        do {
            let key = try SSHKeyFormat.parsePrivateKey(text)
            if let duplicate = identities.first(where: { $0.publicKeyBlob == key.publicBlob }) {
                errorMessage = "This key is already in Tern as \(duplicate.name)."
                return
            }
            parsed = key
            errorMessage = nil
            name = sourceName ?? (key.comment.isEmpty ? "imported key" : key.comment)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importKey() {
        guard let parsed else { return }
        do {
            let stored = try KeyStore.importKey(parsed, requireUserPresence: requirePresence)
            let identity = IdentityRecord(
                name: name.trimmingCharacters(in: .whitespaces),
                kind: stored.kind,
                keyBits: stored.bits,
                publicKeyBlob: stored.publicBlob,
                keychainAccount: stored.account,
                requiresUserPresence: requirePresence,
                wasImported: true
            )
            identity.isDefault = !identities.contains { $0.isDefault && $0.isAllowed }
            context.insert(identity)
            try context.save()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct ProviderSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var keyDraft = ""
    @State private var replacing = false
    @State private var errorMessage: String?

    private var endpointProblem: String? {
        let text = settings.customEndpoint.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        guard let url = URL(string: text), url.host() != nil, url.scheme == "https" || url.scheme == "http" else {
            return "Enter a full URL, like https://llm.example.com/v1."
        }
        return url.scheme == "http" ? "This endpoint isn't encrypted. Use https unless it's on your own network." : nil
    }

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Picker("Provider", selection: $settings.provider) {
                    ForEach(LLMProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                if settings.provider == .custom {
                    LabeledTextField(label: "Endpoint", text: $settings.customEndpoint, prompt: "https://llm.example.com/v1")
                }
            } footer: {
                if settings.provider == .custom, let endpointProblem {
                    Text(endpointProblem).foregroundStyle(Theme.accent)
                }
            }

            Section {
                ForEach(AIFeature.allCases) { feature in
                    LabeledContent {
                        Menu {
                            Picker(feature.displayName, selection: Binding(
                                get: { settings.model(for: feature) },
                                set: { settings.setModel($0, for: feature) }
                            )) {
                                ForEach(ClaudeModelChoice.allCases) { choice in
                                    VStack(alignment: .leading) {
                                        Text(choice.displayName)
                                        Text(choice.summary)
                                    }
                                    .tag(choice)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(settings.model(for: feature).shortName)
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(Theme.accent)
                            .fixedSize()
                        }
                        .accessibilityIdentifier("model.\(feature.rawValue)")
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(feature.displayName)
                            Text(feature.detail)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textMuted)
                        }
                    }
                }
            } header: {
                Text("Models")
            } footer: {
                Text("Opus 5.5: $4 / $20 per million tokens · Sonnet 5.5: $2 / $10 · Haiku 5.5: $0.10 / $0.50 · Fable 5.2: $8 / $40. You can also switch the assistant's model from its header. If Claude declines a request, the API retries it on a model it picks for that kind of request (Haiku has no fallback).")
            }

            Section {
                if settings.hasAPIKey(for: settings.provider), !replacing {
                    LabeledContent("API key") {
                        Text("Saved in Keychain").foregroundStyle(Theme.success)
                    }
                    Button("Replace key") { replacing = true }
                    Button("Delete key", role: .destructive) {
                        run { try settings.deleteAPIKey(for: settings.provider) }
                    }
                } else {
                    SecureField("API key", text: $keyDraft, prompt: Text(settings.provider.keyPlaceholder))
                        .plainTextInput()
                    Button("Save key") {
                        run {
                            try settings.saveAPIKey(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines), for: settings.provider)
                            keyDraft = ""
                            replacing = false
                        }
                    }
                    .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if replacing {
                        Button("Cancel") {
                            keyDraft = ""
                            replacing = false
                        }
                    }
                }
            } header: {
                Text("API key")
            } footer: {
                Text("Kept only in this device's Keychain, never synced.")
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.danger)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .tint(Theme.accent)
        .navigationTitle("Model provider")
        .onChange(of: settings.provider) {
            keyDraft = ""
            replacing = false
            errorMessage = nil
        }
    }

    private func run(_ action: () throws -> Void) {
        do {
            try action()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

#Preview("New key") {
    NewIdentityView()
        .previewEnvironment()
}

#Preview("Identity") {
    NavigationStack {
        IdentityDetailView(identity: try! PreviewContainer.shared.mainContext.fetch(FetchDescriptor<IdentityRecord>())[0])
    }
    .previewEnvironment()
}
