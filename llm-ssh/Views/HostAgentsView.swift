import Foundation
import SwiftData
import SwiftUI

/// The coding agents of a host: which ones the user can start sessions with.
struct HostAgentsView: View {
  /// What a form knows about the host and hasn't saved yet.
  struct Unsaved {
    /// The programs of agents that are on the server, or nil if nobody looked yet.
    var programs: [FoundProgram]?
    var isProd: Bool
  }

  let host: HostRecord
  var unsaved: Unsaved?
  @Environment(\.modelContext)
  private var context
  @State private var isAdding = false

  private var agents: HostAgents {
    var agents = host.agents
    if let unsaved { agents.programs = unsaved.programs }
    return agents
  }

  /// The agents that are there without what makes them speak ACP.
  private var withoutAdapter: [HostAgents.Found] { agents.found.filter { $0.agent == nil } }

  var body: some View {
    let agents = agents
    Form {
      Section(
        content: {
          if agents.found.isEmpty {
            Text(agents.programs == nil ? "Not checked yet" : "None found")
              .foregroundStyle(Theme.textMuted)
          }
          ForEach(agents.found) { found in
            if found.agent == nil {
              LabeledContent(
                content: { Text("Needs adapter").font(.system(size: 13)) },
                label: { label(found.name, detail: found.path) }
              )
            } else {
              Toggle(isOn: isOn(found.id)) { label(found.name, detail: found.path) }
            }
          }
        },
        header: { Text("Found") },
        footer: { Text(foundNote) }
      )
      Section(
        content: {
          ForEach(agents.added) { added in
            Toggle(isOn: isOn(added.id)) { label(added.name, detail: added.command) }
          }
          .onDelete { offsets in
            let ids = offsets.map { agents.added[$0].id }
            change { agents in
              for id in ids { agents.remove(id) }
            }
          }
          Button("Add agent") { isAdding = true }
        },
        header: { Text("Added by you") },
        footer: {
          Text(
            """
            Agents run on the server as \(host.user) and use the logins saved there. On production \
            hosts they stay off until you turn them on here.
            """
          )
        }
      )
    }
    .navigationTitle("Agents on \(host.name)")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .scrollContentBackground(.hidden)
    .background(Theme.sheet)
    .sheet(isPresented: $isAdding) {
      AddAgentView(host: host) { name, command in
        change { $0.add(name: name, command: command) }
      }
    }
  }

  private var foundNote: String {
    let looks = "Tern looks for agents that support ACP when it connects."
    guard withoutAdapter.contains(where: { $0.id == "claude" }) else { return looks }
    return """
      \(looks) Claude Code only does with the claude-agent-acp adapter, which isn't on \(host.name).
      """
  }

  private func label(_ name: String, detail: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(name)
      Text(detail)
        .font(.mono(12))
        .foregroundStyle(Theme.textMuted)
        .lineLimit(1)
        .truncationMode(.middle)
    }
  }

  private func isOn(_ id: String) -> Binding<Bool> {
    Binding(
      get: { host.agents.isOn(id, isProd: unsaved?.isProd ?? host.effectiveIsProd) },
      set: { isOn in change { $0.turn(id, on: isOn) } }
    )
  }

  private func change(_ change: (inout HostAgents) -> Void) {
    change(&host.agents)
    try? context.save()
  }
}

/// Adds an agent that Tern doesn't know by the command that starts it.
private struct AddAgentView: View {
  private enum Verdict: Equatable {
    case answered(canLoad: Bool)
    case failed(String)
  }

  let host: HostRecord
  let onAdd: (_ name: String, _ command: String) -> Void
  @Environment(AppModel.self)
  private var model
  @Environment(\.dismiss)
  private var dismiss
  @State private var name = ""
  @State private var command = ""
  /// The agent that is being tried.
  @State private var trial: AgentSession?
  @State private var verdict: Verdict?

  private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

  private var trimmedCommand: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }

  private var isComplete: Bool { !trimmedName.isEmpty && !trimmedCommand.isEmpty }

  var body: some View {
    NavigationStack {
      Form {
        Section(
          content: {
            LabeledTextField(label: "Name", text: $name, prompt: "goose")
            LabeledContent("Command") {
              TextField("Command", text: $command, prompt: Text("goose acp"))
                .font(.mono(14))
                .multilineTextAlignment(.trailing)
                .plainTextInput()
            }
          },
          header: { Text("Agent") },
          footer: {
            Text(
              """
              The command that starts the agent as an ACP server. Tern runs it on \(host.name), in \
              the folder you pick.
              """
            )
          }
        )
        Section(
          content: {
            Button(action: test) {
              HStack {
                Text("Test agent")
                Spacer()
                if trial != nil {
                  ProgressView().controlSize(.small)
                } else if let verdict {
                  switch verdict {
                  case .answered:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                  case .failed:
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.danger)
                  }
                }
              }
            }
            .disabled(!isComplete || trial != nil)
          },
          footer: { note }
        )
      }
      .navigationTitle("Add agent")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            onAdd(trimmedName, trimmedCommand)
            dismiss()
          }
          .disabled(!isComplete)
        }
      }
    }
    .editorSheetStyle()
    .hostKeyPrompt(for: model.shellSession(for: host))
    .onChange(of: command) { verdict = nil }
    .onChange(of: trial?.link) { judge() }
    .onChange(of: trial?.state) { judge() }
    .onDisappear { finish(nil) }
  }

  @ViewBuilder
  private var note: some View {
    switch verdict {
    case .answered(let canLoad):
      VStack(alignment: .leading, spacing: 6) {
        Text("\(trimmedName) answered.").foregroundStyle(Theme.success)
        Text(
          canLoad
            ? "It can continue earlier sessions."
            : "It can't continue earlier sessions, so those end with the agent."
        )
      }
    case .failed(let reason): Text(reason).foregroundStyle(Theme.danger)
    case nil:
      if let trial {
        if case .connecting(let step) = trial.shell.phase { Text(step) } else { Text("Starting…") }
      }
    }
  }

  private func test() {
    verdict = nil
    let agent = CodingAgent(id: "trial", name: trimmedName, command: trimmedCommand)
    let trial = model.makeAgentSession(with: agent, on: host)
    self.trial = trial
    trial.open()
    Task {
      try? await Task.sleep(for: .seconds(40))
      if self.trial === trial { finish(.failed("\(agent.name) didn't answer.")) }
    }
  }

  /// Looks whether the agent has said enough.
  private func judge() {
    guard let trial else { return }
    if case .interrupted(let interruption) = trial.link {
      switch interruption {
      case .lost(let reason), .notConnected(let reason), .failed(let reason):
        finish(.failed(reason))
      case .exited(let status, let complaint):
        finish(.failed(AgentText.exited(status: status, complaint: complaint, isSaved: false)))
      case .elsewhere: finish(.failed("The host's address changed."))
      case .taken: finish(.failed("\(trial.agent.name) is open on another device."))
      }
    } else if let problem = trial.state.problem {
      finish(.failed(problem.message))
    } else if trial.isAttached, trial.state.phase != .starting {
      finish(.answered(canLoad: trial.state.canLoad))
    }
  }

  private func finish(_ verdict: Verdict?) {
    guard let trial else { return }
    self.trial = nil
    self.verdict = verdict
    Task { await trial.stop() }
  }
}
