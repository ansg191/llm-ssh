import Foundation
import SwiftData
import SwiftUI

struct HostEditorView: View {
  let target: HostEditorTarget

  @Environment(AppModel.self)
  private var model
  @Environment(\.modelContext)
  private var context
  @Environment(\.dismiss)
  private var dismiss
  @Query(sort: \HostGroupRecord.name)
  private var groups: [HostGroupRecord]
  @Query(sort: \IdentityRecord.createdAt)
  private var identities: [IdentityRecord]
  @Query(sort: \HostRecord.name)
  private var allHosts: [HostRecord]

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
  @State private var usesPersistentSessions: Bool
  @State private var tmuxPath: String
  @State private var tmuxDetection: TmuxDetection?
  /// The address that `tmuxDetection` is about.
  @State private var detectedAddress: String
  /// Addresses whose tabs are forgotten on Save.
  @State private var forgottenAddresses: Set<String> = []
  /// The programs of coding agents that a test found, and the address where it did.
  @State private var foundAgents: (programs: [FoundProgram], address: String)?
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
      _usesPersistentSessions = State(initialValue: true)
      _tmuxPath = State(initialValue: "")
      _tmuxDetection = State(initialValue: nil)
      _detectedAddress = State(initialValue: "")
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
      _usesPersistentSessions = State(initialValue: host.usesPersistentSessions)
      _tmuxPath = State(initialValue: host.tmuxPath)
      _tmuxDetection = State(initialValue: host.tmuxDetection)
      _detectedAddress = State(initialValue: host.address)
    }
  }

  private var existing: HostRecord? {
    if case .edit(let host) = target { return host }
    return nil
  }

  private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

  private var trimmedHostname: String { hostname.trimmingCharacters(in: .whitespaces) }

  private var trimmedUser: String { user.trimmingCharacters(in: .whitespaces) }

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

  private var trimmedTmuxPath: String { tmuxPath.trimmingCharacters(in: .whitespaces) }

  /// What was found, or nil if the address has changed since.
  ///
  /// The user is part of it: another one can have another PATH, or a tmux of their own.
  private var currentTmuxDetection: TmuxDetection? {
    userAddress == detectedAddress ? tmuxDetection : nil
  }

  private var tmux: TmuxAvailability {
    TmuxAvailability(currentTmuxDetection, customPath: trimmedTmuxPath)
  }

  private var defaultIdentityName: String {
    identities.first { $0.isDefault && $0.isAllowed }.map { "Default (\($0.name))" }
      ?? "Default"
  }

  var body: some View {
    NavigationStack {
      Form {
        Section(
          content: {
            LabeledTextField(label: "Name", text: $name, prompt: "web-05")
            LabeledTextField(label: "Host", text: $hostname, prompt: "10.0.0.5 or host.lan")
            LabeledTextField(label: "User", text: $user, prompt: "root")
            LabeledContent("Port") {
              TextField("Port", value: $port, format: .number.grouping(.never))
                .multilineTextAlignment(.trailing)
                .numberKeyboard()
            }
          },
          header: {
            Text("Connection")
          },
          footer: {
            if let problem {
              Text(problem).foregroundStyle(Theme.danger)
            }
          }
        )

        Section(
          content: {
            LabeledTextField(label: "Jump host", text: $proxyJump, prompt: "bastion")
            if !jumpCandidates.isEmpty {
              Menu("Use a saved host") {
                ForEach(jumpCandidates) { host in
                  Button(host.name) { proxyJump = host.name }
                }
              }
            }
          },
          header: {
            Text("Route")
          },
          footer: {
            Text(
              """
              Works like ProxyJump in ssh_config: a saved host's name or user@host:port. Leave it \
              empty to connect directly.
              """
            )
          }
        )

        Section(
          content: {
            Button(action: runTest) {
              HStack {
                Text("Test connection")
                Spacer()
                switch tester.state {
                case .testing: ProgressView().controlSize(.small)
                case .succeeded:
                  Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.danger)
                case .idle: EmptyView()
                }
              }
            }
            .disabled(trimmedHostname.isEmpty || tester.isTesting)
          },
          footer: {
            switch tester.state {
            case .idle: Text("Signs in with these settings and fills in the OS and version.")
            case .testing(let step): Text(step)
            case .succeeded(let message): Text(message).foregroundStyle(Theme.success)
            case .failed(let message): Text(message).foregroundStyle(Theme.danger)
            }
          }
        )

        sessionsSection
        agentsSection

        Section(
          content: {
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
          },
          header: {
            Text("Details")
          },
          footer: {
            VStack(alignment: .leading, spacing: 6) {
              if group?.isProd == true, !isProd {
                Text("Treated as production because the \(group?.name ?? "") group is.")
              }
              Text(
                """
                The agent leaves production hosts alone unless you allow it under Keys → Safety \
                rules.
                """
              )
              if let hint = existing?.identityFileHint, !hint.isEmpty {
                Text(
                  "Your ssh config used \(hint). Import that key on the Keys screen to use it here."
                )
              }
            }
          }
        )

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
      .sheet(
        item: $tester.hostKeyPrompt,
        onDismiss: {
          tester.answerHostKeyPrompt(trust: false)
        },
        content: { prompt in
          HostKeyPromptView(prompt: prompt) { trust in
            tester.answerHostKeyPrompt(trust: trust)
          }
        }
      )
      .confirmationDialog(
        "Delete \(existing?.name ?? "host")?",
        isPresented: $confirmDelete,
        titleVisibility: .visible,
        actions: {
          Button("Delete host", role: .destructive) {
            if let existing {
              dismiss()
              model.delete(existing, in: context)
            }
          }
        },
        message: {
          if let existing { Text(KeptTabsText.deletion(of: existing)) }
        }
      )
    }
    .editorSheetStyle()
  }

  private var sessionsSection: some View {
    Section(
      content: {
        Toggle(
          "Persistent sessions",
          isOn: tmux.allowsPersistentSessions ? $usesPersistentSessions : .constant(false)
        )
        .disabled(!tmux.allowsPersistentSessions)
        if usesPersistentSessions || !tmux.allowsPersistentSessions || !trimmedTmuxPath.isEmpty {
          LabeledContent("tmux path") {
            TextField("tmux path", text: $tmuxPath, prompt: Text(tmuxPathPrompt))
              .font(.mono(14))
              .foregroundStyle(tmux == .wrongPath ? Theme.danger : Theme.text)
              .multilineTextAlignment(.trailing)
              .plainTextInput()
          }
        }
        if !tabsElsewhere.isEmpty {
          Button("Forget tabs at other addresses", role: .destructive) {
            forgottenAddresses.formUnion(tabsElsewhere.map(\.address))
          }
        }
      },
      header: {
        Text("Sessions")
      },
      footer: {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(persistenceNotes, id: \.text) { note in
            switch note.tone {
            case .plain: Text(note.text)
            case .good: Text(note.text).foregroundStyle(Theme.success)
            case .bad: Text(note.text).foregroundStyle(Theme.danger)
            }
          }
        }
      }
    )
  }

  /// The host's coding agents as they will be once this is saved.
  private var agents: HostAgents {
    var agents = existing?.agents ?? HostAgents()
    if let foundAgents, foundAgents.address == userAddress {
      agents.programs = foundAgents.programs
    } else if existing?.address != userAddress {
      // What was found is about another server.
      agents.programs = nil
    }
    return agents
  }

  private var agentsSection: some View {
    let agents = agents
    let isProd = isProd || group?.isProd == true
    let summary = agents.summary(isProd: isProd)
    return Section(
      content: {
        if let existing {
          NavigationLink(
            destination: {
              HostAgentsView(
                host: existing,
                unsaved: .init(programs: agents.programs, isProd: isProd)
              )
            },
            label: { LabeledContent("Agents", value: summary) }
          )
        } else {
          LabeledContent("Agents", value: summary)
        }
      },
      footer: {
        if agents.programs != nil, agents.all.isEmpty {
          Text(
            """
            Install an agent on \(trimmedName.isEmpty ? "the server" : trimmedName), such as \
            opencode or fx, or add one by its command.
            """
          )
        } else {
          Text("Coding agents on this server that you can talk to in the Agents tab.")
        }
      }
    )
  }

  private var tmuxPathPrompt: String {
    guard let detection = currentTmuxDetection, !detection.isInconclusive else {
      return "Automatic"
    }
    return detection.found?.path ?? "Not found"
  }

  private var userAddress: String {
    HostRecord.address(user: trimmedUser, hostname: trimmedHostname, port: port)
  }

  /// The tabs that run on at other addresses than the one in the form.
  private var tabsElsewhere: [(address: String, count: Int)] {
    let counts = existing?.keptTabs.countsByAddress ?? []
    return counts.filter {
      $0.address != userAddress && !forgottenAddresses.contains($0.address)
    }
  }

  private var persistenceNotes: [PersistenceNote] {
    let name = trimmedName.isEmpty ? trimmedHostname : trimmedName
    return PersistenceNote.notes(
      isOn: usesPersistentSessions,
      tmux: tmux,
      customPath: trimmedTmuxPath,
      foundPath: currentTmuxDetection?.found?.path,
      host: name.isEmpty ? "The server" : name,
      keptTabs: existing?.keptTabs.count(at: userAddress) ?? 0,
      elsewhere: tabsElsewhere
    )
  }

  private func runTest() {
    let settings = HostTester.Settings(
      name: trimmedName,
      hostname: trimmedHostname,
      port: port,
      user: trimmedUser,
      proxyJump: proxyJump.trimmingCharacters(in: .whitespaces),
      identity: identity,
      tmuxPath: trimmedTmuxPath
    )
    tester.test(settings, context: context) { findings in
      if let os = findings.os {
        osFamily = os.family
        osVersion = os.version
      }
      let address = HostRecord.address(
        user: settings.user,
        hostname: settings.hostname,
        port: settings.port
      )
      // If this look didn't get to its end, what was found before still counts. That may be about
      // the address that was in the form before.
      let isNews = address == userAddress && currentTmuxDetection?.isInconclusive != false
      if let tmux = findings.tmux, !tmux.isInconclusive || isNews {
        tmuxDetection = tmux
        detectedAddress = address
      }
      if let programs = findings.agents { foundAgents = (programs, address) }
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
    // This compares with the address that the host had so far.
    let programs = agents.programs
    host.name = trimmedName
    host.hostname = trimmedHostname
    host.user = trimmedUser
    host.port = port
    host.proxyJump = proxyJump.trimmingCharacters(in: .whitespaces)
    host.osFamily = osFamily
    host.osVersion = osVersion.trimmingCharacters(in: .whitespaces)
    host.isProd = isProd
    host.group = group
    host.identity = identity
    host.usesPersistentSessions = usesPersistentSessions
    host.tmuxPath = trimmedTmuxPath
    host.tmuxDetection = currentTmuxDetection
    host.agents.programs = programs
    // The user may have gone back to one of them since.
    host.keptTabs.forgetTabs(at: forgottenAddresses.subtracting([host.address]))
    try? context.save()
    dismiss()
  }
}

#Preview {
  HostEditorView(target: .new(group: nil))
    .previewEnvironment()
}
