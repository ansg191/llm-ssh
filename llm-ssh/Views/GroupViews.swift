import SwiftData
import SwiftUI

struct GroupDetailView: View {
    let group: HostGroupRecord

    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Query(sort: \HostGroupRecord.name) private var groups: [HostGroupRecord]
    @State private var showEditor = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    let count = group.hosts?.count ?? 0
                    Text(count == 1 ? "1 host" : "\(count) hosts")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textMuted)
                    if group.isProd { TagPill(text: "production") }
                }
                .padding(.bottom, 4)

                ForEach(group.hostList) { host in
                    HostListRow(host: host, groups: groups)
                }

                Button {
                    model.hostEditor = .new(group: group)
                } label: {
                    Label("Add host to \(group.name)", systemImage: "plus")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.textMuted)
                        .frame(maxWidth: .infinity)
                        .padding(14)
                        .card(dashed: true)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(Theme.background)
        .navigationTitle(group.name)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { showEditor = true }
            }
        }
        .sheet(isPresented: $showEditor) {
            GroupEditorView(group: group) {
                // Leave the screen before deleting so nothing renders a deleted model.
                model.popRoute()
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    context.delete(group)
                    try? context.save()
                }
            }
        }
    }
}

struct GroupEditorView: View {
    let group: HostGroupRecord?
    var onDelete: (() -> Void)?

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var groups: [HostGroupRecord]

    @State private var name: String
    @State private var isProd: Bool
    @State private var confirmDelete = false

    init(group: HostGroupRecord?, onDelete: (() -> Void)? = nil) {
        self.group = group
        self.onDelete = onDelete
        _name = State(initialValue: group?.name ?? "")
        _isProd = State(initialValue: group?.isProd ?? false)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    private var nameTaken: Bool {
        groups.contains {
            $0.persistentModelID != group?.persistentModelID
                && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledTextField(label: "Name", text: $name, prompt: "staging")
                    Toggle("Production", isOn: $isProd)
                } footer: {
                    if nameTaken {
                        Text("A group called \(trimmedName) already exists.").foregroundStyle(Theme.danger)
                    } else {
                        Text("Every host in a production group counts as a production host.")
                    }
                }
                if group != nil {
                    Section {
                        Button("Delete group", role: .destructive) { confirmDelete = true }
                    } footer: {
                        Text("Its hosts stay in Tern, without a group.")
                    }
                }
            }
            .navigationTitle(group == nil ? "New group" : "Edit group")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(trimmedName.isEmpty || nameTaken)
                }
            }
            .confirmationDialog("Delete \(group?.name ?? "group")?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete group", role: .destructive) {
                    dismiss()
                    onDelete?()
                }
            }
        }
        .editorSheetStyle()
    }

    private func save() {
        let target: HostGroupRecord
        if let group {
            target = group
        } else {
            target = HostGroupRecord()
            context.insert(target)
        }
        target.name = trimmedName
        target.isProd = isProd
        try? context.save()
        dismiss()
    }
}
