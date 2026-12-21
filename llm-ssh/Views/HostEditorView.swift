import SwiftData
import SwiftUI

struct HostEditorView: View {
    let target: HostEditorTarget

    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \HostGroupRecord.name) private var groups: [HostGroupRecord]
    @Query(sort: \IdentityRecord.createdAt) private var identities: [IdentityRecord]
    @Query(sort: \HostRecord.name) private var allHosts: [HostRecord]

    @State private var name: String
    @State private var hostname: String
    @State private var user: String
    @State private var port: Int
    @State private var proxyJump: String
    @State private var osFamily: OSFamily
    @State private var osVersion: String
    @State private var isProd: Bool
    @State private var group: HostGroupRecord?
    @State private var identity: IdentityRecord?
    @State private var confirmDelete = false
    @State private var tester = HostTester()

    init(target: HostEditorTarget) {
        self.target = target
        switch target {
        case .new(let group):
            _name = State(initialValue: "")
            _hostname = State(initialValue: "")
            _user = State(initialValue: "")
            _port = State(initialValue: 22)
            _proxyJump = State(initialValue: "")
            _osFamily = State(initialValue: .other)
            _osVersion = State(initialValue: "")
            _isProd = State(initialValue: false)
            _group = State(initialValue: group)
            _identity = State(initialValue: nil)
        case .edit(let host):
            _name = State(initialValue: host.name)
            _hostname = State(initialValue: host.hostname)
            _user = State(initialValue: host.user)
            _port = State(initialValue: host.port)
            _proxyJump = State(initialValue: host.proxyJump)
            _osFamily = State(initialValue: host.osFamily)
            _osVersion = State(initialValue: host.osVersion)
            _isProd = State(initialValue: host.isProd)
            _group = State(initialValue: host.group)
            _identity = State(initialValue: host.identity)
        }
    }

    private var existing: HostRecord? {
        if case .edit(let host) = target { return host }
        return nil
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var trimmedHostname: String { hostname.trimmingCharacters(in: .whitespaces) }

    private var nameTaken: Bool {
        allHosts.contains {
            $0.persistentModelID != existing?.persistentModelID
                && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }
    }

    private var problem: String? {
        if nameTaken { return "Another host is already called \(trimmedName)." }
        if !(1...65535).contains(port) { return "Port must be between 1 and 65535." }
        return nil
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && !trimmedHostname.isEmpty && problem == nil
    }

    private var jumpCandidates: [HostRecord] {
        allHosts.filter { $0.persistentModelID != existing?.persistentModelID }
    }

    private var defaultIdentityName: String {
        identities.first(where: { $0.isDefault && $0.isAllowed }).map { "Default (\($0.name))" } ?? "Default"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledTextField(label: "Name", text: $name, prompt: "web-05")
                    LabeledTextField(label: "Host", text: $hostname, prompt: "10.0.0.5 or host.lan")
                    LabeledTextField(label: "User", text: $user, prompt: "root")
                    LabeledContent("Port") {
                        TextField("Port", value: $port, format: .number.grouping(.never))
                            .multilineTextAlignment(.trailing)
                            .numberKeyboard()
                    }
                } header: {
                    Text("Connection")
                } footer: {
                    if let problem {
                        Text(problem).foregroundStyle(Theme.danger)
                    }
                }

                Section {
                    LabeledTextField(label: "Jump host", text: $proxyJump, prompt: "bastion")
                    if !jumpCandidates.isEmpty {
                        Menu("Use a saved host") {
                            ForEach(jumpCandidates) { host in
                                Button(host.name) { proxyJump = host.name }
                            }
                        }
                    }
                } header: {
                    Text("Route")
                } footer: {
                    Text("Works like ProxyJump in ssh_config: a saved host's name or user@host:port. Leave it empty to connect directly.")
                }

                Section {
                    Button(action: runTest) {
                        HStack {
                            Text("Test connection")
                            Spacer()
                            switch tester.state {
                            case .testing: ProgressView().controlSize(.small)
                            case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.danger)
                            case .idle: EmptyView()
                            }
                        }
                    }
                    .disabled(trimmedHostname.isEmpty || tester.isTesting)
                } footer: {
                    switch tester.state {
                    case .idle: Text("Signs in with these settings and fills in the OS and version.")
                    case .testing(let step): Text(step)
                    case .succeeded(let message): Text(message).foregroundStyle(Theme.success)
                    case .failed(let message): Text(message).foregroundStyle(Theme.danger)
                    }
                }

                Section {
                    Picker("OS", selection: $osFamily) {
                        ForEach(OSFamily.allCases) { family in
                            Text(family.displayName).tag(family)
                        }
                    }
                    LabeledTextField(label: "Version", text: $osVersion, prompt: "24.04")
                    Picker("Group", selection: $group) {
                        Text("None").tag(HostGroupRecord?.none)
                        ForEach(groups) { group in
                            Text(group.name).tag(Optional(group))
                        }
                    }
                    Picker("Key", selection: $identity) {
                        Text(defaultIdentityName).tag(IdentityRecord?.none)
                        ForEach(identities.filter { $0.isAllowed || $0 == identity }) { identity in
                            Text(identity.name).tag(Optional(identity))
                        }
                    }
                    Toggle("Production host", isOn: $isProd)
                } header: {
                    Text("Details")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if group?.isProd == true, !isProd {
                            Text("Treated as production because the \(group?.name ?? "") group is.")
                        }
                        Text("The agent leaves production hosts alone unless you allow it under Keys → Safety rules.")
                        if let hint = existing?.identityFileHint, !hint.isEmpty {
                            Text("Your ssh config used \(hint). Import that key on the Keys screen to use it here.")
                        }
                    }
                }

                if existing != nil {
                    Section {
                        Button("Delete host", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add host" : "Edit host")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(!canSave)
                }
            }
            .sheet(item: $tester.hostKeyPrompt, onDismiss: {
                tester.answerHostKeyPrompt(trust: false)
            }) { prompt in
                HostKeyPromptView(prompt: prompt) { trust in
                    tester.answerHostKeyPrompt(trust: trust)
                }
            }
            .confirmationDialog("Delete \(existing?.name ?? "host")?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete host", role: .destructive) {
                    if let existing {
                        dismiss()
                        model.delete(existing, in: context)
                    }
                }
            } message: {
                Text("This only removes it from Tern. Nothing changes on the server.")
            }
        }
        .editorSheetStyle()
    }

    private func runTest() {
        let settings = HostTester.Settings(
            name: trimmedName,
            hostname: trimmedHostname,
            port: port,
            user: user.trimmingCharacters(in: .whitespaces),
            proxyJump: proxyJump.trimmingCharacters(in: .whitespaces),
            identity: identity
        )
        tester.test(settings, context: context) { detected in
            osFamily = detected.family
            osVersion = detected.version
        }
    }

    private func save() {
        let host: HostRecord
        if let existing {
            host = existing
        } else {
            host = HostRecord()
            context.insert(host)
        }
        host.name = trimmedName
        host.hostname = trimmedHostname
        host.user = user.trimmingCharacters(in: .whitespaces)
        host.port = port
        host.proxyJump = proxyJump.trimmingCharacters(in: .whitespaces)
        host.osFamily = osFamily
        host.osVersion = osVersion.trimmingCharacters(in: .whitespaces)
        host.isProd = isProd
        host.group = group
        host.identity = identity
        try? context.save()
        dismiss()
    }
}

#Preview {
    HostEditorView(target: .new(group: nil))
        .previewEnvironment()
}
