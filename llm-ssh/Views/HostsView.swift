import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct SSHConfigImportPayload: Identifiable {
    let id = UUID()
    let text: String
    let fileName: String
}

struct HostsView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings
    @Environment(\.modelContext) private var context
    @Query(sort: \HostRecord.name) private var hosts: [HostRecord]
    @Query(sort: \HostGroupRecord.name) private var groups: [HostGroupRecord]

    @State private var query = ""
    @State private var showNewGroup = false
    @State private var showConfigPicker = false
    @State private var configImport: SSHConfigImportPayload?
    @State private var importError: String?

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var matches: [HostRecord] {
        hosts.filter {
            $0.name.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.hostname.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.user.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.osLabel.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var recent: [HostRecord] {
        Array(hosts
            .filter { $0.lastConnectedAt != nil }
            .sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }
            .prefix(4))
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

                    if hosts.isEmpty {
                        emptyState.padding(.top, 8)
                    } else if !trimmedQuery.isEmpty {
                        SectionLabel("Matches").padding(.top, 8)
                        hostList(matches)
                        if matches.isEmpty { taskHint }
                    } else {
                        let shown = recent.isEmpty ? Array(hosts.prefix(4)) : recent
                        SectionLabel(recent.isEmpty ? "Hosts" : "Recent sessions").padding(.top, 8)
                        hostList(shown)
                        allHostsLink
                    }

                    if !hosts.isEmpty || !groups.isEmpty {
                        SectionLabel("Groups").padding(.top, 14)
                        groupsGrid
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .hideNavigationBar()
            .navigationDestination(for: HostRoute.self) { route in
                switch route {
                case .terminal(let host):
                    SessionView(host: host, session: model.shellSession(for: host), assistant: model.assistant(for: host))
                case .group(let group): GroupDetailView(group: group)
                case .allHosts: AllHostsView()
                }
            }
        }
        .sheet(item: $model.hostEditor) { target in
            HostEditorView(target: target)
        }
        .sheet(isPresented: $showNewGroup) {
            GroupEditorView(group: nil)
        }
        .sheet(item: $configImport) { payload in
            SSHConfigImportView(payload: payload)
        }
        .fileImporter(isPresented: $showConfigPicker, allowedContentTypes: [.item]) { result in
            handleConfigPick(result)
        }
        .alert("Couldn't read that file", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .confirmationDialog(
            "Delete \(model.hostPendingDeletion?.name ?? "host")?",
            isPresented: Binding(
                get: { model.hostPendingDeletion != nil },
                set: { if !$0 { model.hostPendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: model.hostPendingDeletion
        ) { host in
            Button("Delete host", role: .destructive) { model.delete(host, in: context) }
        } message: { _ in
            Text("This only removes it from Tern. Nothing changes on the server.")
        }
    }

    private var header: some View {
        HStack {
            Text("Hosts")
                .font(.system(size: 32, weight: .bold))
                .tracking(-0.64)
            Spacer()
            Menu {
                Button("Add host", systemImage: "plus") { model.hostEditor = .new(group: nil) }
                Button("New group", systemImage: "folder.badge.plus") { showNewGroup = true }
                Button("Import ssh config…", systemImage: "square.and.arrow.down") { showConfigPicker = true }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Theme.surface))
                    .overlay(Circle().strokeBorder(Theme.border))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add")
        }
        .foregroundStyle(Theme.text)
    }

    private var askField: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle")
                .foregroundStyle(Theme.accent)
            TextField("Ask or connect", text: $query,
                      prompt: Text("“restart nginx on the web boxes”").foregroundStyle(Theme.textMuted))
                .font(.system(size: 15))
                .foregroundStyle(Theme.text)
                .plainTextInput()
                .submitLabel(.go)
                .onSubmit(submit)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .card(radius: 14)
    }

    private func hostList(_ list: [HostRecord]) -> some View {
        VStack(spacing: 10) {
            ForEach(list) { host in
                HostListRow(host: host, groups: groups)
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("No hosts yet")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("Add a server by hand, import the hosts from an ssh config file, or load a few sample hosts to look around.")
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add host") { model.hostEditor = .new(group: nil) }
                .buttonStyle(.tern(.primary))
            HStack(spacing: 10) {
                Button("Import ssh config") { showConfigPicker = true }
                    .buttonStyle(.tern(.secondary))
                Button("Load samples") { SampleData.insert(into: context) }
                    .buttonStyle(.tern(.secondary))
            }
        }
        .padding(16)
        .card()
    }

    private var taskHint: some View {
        Button(action: submit) {
            HStack(spacing: 10) {
                Image(systemName: "sparkle").foregroundStyle(Theme.accent)
                Text("No host matches. Ask Tern to “\(trimmedQuery)”")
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

    private var allHostsLink: some View {
        Button {
            model.hostPath.append(.allHosts)
        } label: {
            HStack {
                Text("All hosts").foregroundStyle(Theme.text)
                Spacer()
                Text("\(hosts.count)").foregroundStyle(Theme.textMuted)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
            }
            .font(.system(size: 15))
            .padding(14)
            .card()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var groupsGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
            ForEach(groups) { group in
                Button {
                    model.hostPath.append(.group(group))
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(group.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                            if group.isProd { TagPill(text: "prod") }
                        }
                        let count = group.hosts?.count ?? 0
                        Text(count == 1 ? "1 host" : "\(count) hosts")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textMuted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .card()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            dashedCard(title: "New group", subtitle: "Organize hosts") { showNewGroup = true }
            dashedCard(title: "Import", subtitle: "~/.ssh/config") { showConfigPicker = true }
        }
    }

    private func dashedCard(title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(subtitle).font(.system(size: 13))
            }
            .foregroundStyle(Theme.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .card(dashed: true)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func submit() {
        let text = trimmedQuery
        guard !text.isEmpty else { return }
        if let host = hosts.first(where: {
            $0.name.caseInsensitiveCompare(text) == .orderedSame || $0.hostname.caseInsensitiveCompare(text) == .orderedSame
        }) {
            model.open(host)
        } else {
            // The agent leaves production hosts out unless the safety rule allows them.
            let candidates = hosts.filter { settings.agentOnProd || !$0.effectiveIsProd }
            model.startTask(text, hostNames: candidates.prefix(3).map(\.name))
        }
        query = ""
    }

    private func handleConfigPick(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                configImport = SSHConfigImportPayload(text: text, fileName: url.lastPathComponent)
            } catch {
                importError = error.localizedDescription
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }
}

/// A host card with its context menu (connect, edit, move, delete).
struct HostListRow: View {
    let host: HostRecord
    let groups: [HostGroupRecord]
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.open(host)
        } label: {
            HostRow(host: host, isLive: model.isLive(host), tabs: model.tabCount(for: host))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Connect", systemImage: "terminal") { model.open(host) }
            Button("Edit", systemImage: "pencil") { model.hostEditor = .edit(host) }
            Menu("Move to group", systemImage: "folder") {
                Button("No group") { host.group = nil }
                ForEach(groups) { group in
                    Button(group.name) { host.group = group }
                }
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { model.hostPendingDeletion = host }
        }
    }
}

struct HostRow: View {
    let host: HostRecord
    var isLive = false
    var tabs = 0

    var body: some View {
        HStack(spacing: 12) {
            Text(host.badge)
                .font(.mono(13, weight: .semibold))
                .foregroundStyle(host.osFamily.tint.foreground)
                .minimumScaleFactor(0.7)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(host.osFamily.tint.background))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    if host.effectiveIsProd { TagPill(text: "prod") }
                }
                Text("\(host.subtitle) · \(host.osLabel)")
                    .font(.mono(12))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Group {
                if isLive {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("● live").foregroundStyle(Theme.success)
                        Text(tabs == 1 ? "1 tab" : "\(tabs) tabs").foregroundStyle(Theme.textMuted)
                    }
                } else if let last = host.lastConnectedAt {
                    Text(last, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                        .foregroundStyle(Theme.textMuted)
                } else {
                    Text("New").foregroundStyle(Theme.textMuted)
                }
            }
            .font(.system(size: 12))
        }
        .padding(14)
        .card()
        .contentShape(Rectangle())
    }
}

struct AllHostsView: View {
    @Environment(AppModel.self) private var model
    @Query(sort: \HostRecord.name) private var hosts: [HostRecord]
    @Query(sort: \HostGroupRecord.name) private var groups: [HostGroupRecord]
    @State private var search = ""

    private var filtered: [HostRecord] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return hosts }
        return hosts.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.hostname.localizedCaseInsensitiveContains(q)
                || $0.osLabel.localizedCaseInsensitiveContains(q) || ($0.group?.name.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(filtered) { host in
                    HostListRow(host: host, groups: groups)
                }
                if filtered.isEmpty {
                    Text(hosts.isEmpty ? "No hosts yet." : "No hosts match “\(search)”.")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.textMuted)
                        .padding(.top, 40)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(Theme.background)
        .navigationTitle("All hosts")
        .searchable(text: $search, prompt: "Name, address, OS or group")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.hostEditor = .new(group: nil)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add host")
            }
        }
    }
}

#Preview {
    HostsView()
        .previewEnvironment()
}
