import SwiftUI

struct HostsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var showAddHost = false
    @State private var showImportNote = false

    private var filteredHosts: [Host] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.hosts }
        return model.hosts.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || $0.address.localizedCaseInsensitiveContains(q)
                || $0.os.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.hostPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    askField
                    Text("Type a host to connect, or describe a task and Tern picks the hosts.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textMuted)

                    SectionLabel("Recent sessions").padding(.top, 8)
                    VStack(spacing: 10) {
                        ForEach(filteredHosts) { host in
                            NavigationLink(value: host) {
                                HostRow(host: host)
                            }
                            .buttonStyle(.plain)
                        }
                        if filteredHosts.isEmpty {
                            taskHint
                        }
                    }

                    SectionLabel("Groups").padding(.top, 14)
                    groupsGrid
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .hideNavigationBar()
            .navigationDestination(for: Host.self) { host in
                TerminalView(session: model.session(for: host))
            }
            .sheet(isPresented: $showAddHost) {
                AddHostView()
            }
            .alert("Import ~/.ssh/config", isPresented: $showImportNote) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Mocked for now. The real app will let you pick an ssh config file and import its Host entries.")
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Hosts")
                .font(.system(size: 32, weight: .bold))
                .tracking(-0.64)
            Spacer()
            Button {
                showAddHost = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Theme.surface))
                    .overlay(Circle().strokeBorder(Theme.border))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add host")
        }
        .foregroundStyle(Theme.text)
    }

    private var askField: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle")
                .foregroundStyle(Theme.accent)
            TextField("Ask or connect", text: $query, prompt: Text("“restart nginx on the web boxes”").foregroundStyle(Theme.textMuted))
                .font(.system(size: 15))
                .foregroundStyle(Theme.text)
                .plainTextInput()
                .submitLabel(.go)
                .onSubmit {
                    model.connectOrStartTask(query)
                    query = ""
                }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .card(radius: 14)
    }

    private var taskHint: some View {
        Button {
            model.connectOrStartTask(query)
            query = ""
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkle").foregroundStyle(Theme.accent)
                Text("No host matches. Ask Tern to “\(query)”")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "return").foregroundStyle(Theme.textMuted)
            }
            .padding(14)
            .card(stroke: Theme.warnBorder)
        }
        .buttonStyle(.plain)
    }

    private var groupsGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
            ForEach(model.groups) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    Text("\(group.hostCount) hosts · \(group.downCount == 0 ? "all up" : "\(group.downCount) down")")
                        .font(.system(size: 13))
                        .foregroundStyle(group.downCount == 0 ? Theme.textMuted : Theme.danger)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .card()
            }
            Button {
                showImportNote = true
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Import").font(.system(size: 15, weight: .semibold))
                    Text("~/.ssh/config").font(.system(size: 13))
                }
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .card(dashed: true)
            }
            .buttonStyle(.plain)
        }
    }
}

struct HostRow: View {
    let host: Host

    var body: some View {
        HStack(spacing: 12) {
            Text(host.badge)
                .font(.mono(13, weight: .semibold))
                .foregroundStyle(host.tint.foreground)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(host.tint.background))
            VStack(alignment: .leading, spacing: 3) {
                Text(host.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text("\(host.address) · \(host.os)")
                    .font(.mono(12))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            switch host.status {
            case .live(let tabs):
                VStack(alignment: .trailing, spacing: 4) {
                    Text("● live").foregroundStyle(Theme.success)
                    Text("\(tabs) tabs").foregroundStyle(Theme.textMuted)
                }
                .font(.system(size: 12))
            case .lastSeen(let when):
                Text(when)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .padding(14)
        .card()
        .contentShape(Rectangle())
    }
}

#Preview {
    HostsView()
        .environment(AppModel())
        .preferredColorScheme(.dark)
}
