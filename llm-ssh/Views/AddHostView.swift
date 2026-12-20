import SwiftUI

/// Add-host form. Saving only adds the host to the in-memory list.
struct AddHostView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var address = ""
    @State private var port = "22"
    @State private var osIndex = 0
    @State private var group = "homelab"
    @State private var identityID: UUID?

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !address.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    TextField("Name", text: $name, prompt: Text("web-05"))
                        .plainTextInput()
                    TextField("Address", text: $address, prompt: Text("user@host"))
                        .plainTextInput()
                    TextField("Port", text: $port)
                }
                Section("Details") {
                    Picker("OS", selection: $osIndex) {
                        ForEach(MockData.operatingSystems.indices, id: \.self) { index in
                            Text(MockData.operatingSystems[index].name).tag(index)
                        }
                    }
                    Picker("Group", selection: $group) {
                        ForEach(model.groups) { group in
                            Text(group.name).tag(group.name)
                        }
                    }
                    Picker("Identity", selection: $identityID) {
                        ForEach(model.identities) { identity in
                            Text(identity.name).tag(Optional(identity.id))
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.sheet)
            .navigationTitle("Add host")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.addHost(
                            name: name.trimmingCharacters(in: .whitespaces),
                            address: address.trimmingCharacters(in: .whitespaces),
                            osIndex: osIndex,
                            group: group
                        )
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
            .onAppear { identityID = model.defaultIdentityID }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
    }
}

#Preview {
    AddHostView()
        .environment(AppModel())
}
