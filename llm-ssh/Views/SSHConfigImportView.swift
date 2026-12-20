import SwiftData
import SwiftUI

/// Preview and confirm hosts parsed from an ssh config file.
struct SSHConfigImportView: View {
    let payload: SSHConfigImportPayload

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var hosts: [HostRecord]
    @Query(sort: \HostGroupRecord.name) private var groups: [HostGroupRecord]
    @Query private var identities: [IdentityRecord]

    @State private var result: SSHConfigParseResult
    @State private var selected: Set<String>
    @State private var group: HostGroupRecord?

    init(payload: SSHConfigImportPayload) {
        self.payload = payload
        let result = SSHConfigParser.parse(payload.text)
        _result = State(initialValue: result)
        _selected = State(initialValue: Set(result.entries.map(\.alias)))
    }

    private var existingNames: Set<String> {
        Set(hosts.map { $0.name.lowercased() })
    }

    private var importable: [SSHConfigEntry] {
        result.entries.filter { selected.contains($0.alias) && !existingNames.contains($0.alias.lowercased()) }
    }

    var body: some View {
        NavigationStack {
            Form {
                if result.entries.isEmpty {
                    Section {
                        Text("No hosts found in \(payload.fileName). Only Host blocks with plain names are imported; wildcard blocks like Host * just supply defaults.")
                            .foregroundStyle(Theme.textSecondary)
                    }
                } else {
                    Section {
                        ForEach(result.entries) { entry in
                            let exists = existingNames.contains(entry.alias.lowercased())
                            Toggle(isOn: binding(for: entry.alias)) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.alias).foregroundStyle(Theme.text)
                                    Text(summary(entry))
                                        .font(.mono(11.5))
                                        .foregroundStyle(Theme.textMuted)
                                    if exists {
                                        Text("Already in Tern, will be skipped")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                            }
                            .disabled(exists)
                        }
                    } header: {
                        Text("\(result.entries.count) hosts in \(payload.fileName)")
                    }

                    Section {
                        Picker("Add to group", selection: $group) {
                            Text("None").tag(HostGroupRecord?.none)
                            ForEach(groups) { group in
                                Text(group.name).tag(Optional(group))
                            }
                        }
                    } footer: {
                        Text("Keys aren't copied. Hosts whose IdentityFile matches the name of a key you've imported get that key.")
                    }
                }

                if !result.warnings.isEmpty {
                    Section("Notes") {
                        ForEach(result.warnings, id: \.self) { warning in
                            Text(warning)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .navigationTitle("Import hosts")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importable.isEmpty ? "Import" : "Import \(importable.count)", action: importHosts)
                        .disabled(importable.isEmpty)
                }
            }
        }
        .editorSheetStyle()
    }

    private func binding(for alias: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(alias) },
            set: { isOn in
                if isOn { selected.insert(alias) } else { selected.remove(alias) }
            }
        )
    }

    private func summary(_ entry: SSHConfigEntry) -> String {
        var text = entry.hostname ?? entry.alias
        if let user = entry.user { text = "\(user)@\(text)" }
        if let port = entry.port, port != 22 { text += ":\(port)" }
        if let jump = entry.proxyJump { text += " via \(jump)" }
        return text
    }

    private func importHosts() {
        for entry in importable {
            let host = HostRecord(
                name: entry.alias,
                hostname: entry.hostname ?? entry.alias,
                user: entry.user ?? "",
                port: entry.port ?? 22,
                proxyJump: entry.proxyJump ?? ""
            )
            context.insert(host)
            host.group = group
            if let file = entry.identityFile {
                host.identityFileHint = file
                let keyName = (file as NSString).lastPathComponent
                host.identity = identities.first { $0.name == keyName }
            }
        }
        try? context.save()
        dismiss()
    }
}
