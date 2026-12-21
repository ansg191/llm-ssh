import Foundation
import SwiftData

/// A task's whole state. The runner updates it live; it's stored as JSON in the task's record,
/// so finished tasks show the same way.
nonisolated struct TaskSnapshot: Codable, Equatable, Sendable {
    enum Phase: Codable, Equatable, Sendable {
        /// The model is picking the hosts.
        case choosingHosts
        /// Waiting for the user to confirm the hosts.
        case confirmingHosts
        case connecting
        case running
        case paused
        case finished
        case stopped
        case failed(String)
    }

    var prompt: String
    var title: String
    var phase: Phase = .choosingHosts
    var hosts: [TaskHost] = []
    var plan: [TaskPlanItem] = []
    var commands: [TaskCommand] = []
    var summary: String?
    var startedAt = Date.now
    var endedAt: Date?

    var isActive: Bool {
        switch phase {
        case .finished, .stopped, .failed: false
        default: true
        }
    }

    var awaitingUser: Bool {
        phase == .confirmingHosts || commands.contains { $0.state == .awaitingApproval }
    }

    /// Short status for lists.
    var statusLabel: String {
        switch phase {
        case .choosingHosts: "picking hosts"
        case .confirmingHosts: "check hosts"
        case .connecting: "connecting"
        case .running: awaitingUser ? "needs you" : "running"
        case .paused: "paused"
        case .finished: "done"
        case .stopped: "stopped"
        case .failed: "failed"
        }
    }
}

nonisolated struct TaskHost: Codable, Equatable, Identifiable, Sendable {
    enum Status: Codable, Equatable, Sendable {
        case pending
        case connecting
        case ready
        case running
        case failed(String)
    }

    var id: String { name }
    var name: String
    var address: String
    var os: String
    var group: String?
    var isProd: Bool
    var status: Status = .pending

    var isReady: Bool { status == .ready || status == .running }

    @MainActor init(_ host: HostRecord) {
        name = host.name
        address = host.address
        os = host.osFamily == .other && host.osVersion.isEmpty ? "unknown OS" : host.osLabel
        group = host.group?.name
        isProd = host.effectiveIsProd
    }

    /// One line describing the host for a model.
    var promptLine: String {
        var parts = ["- \(name) (\(address)): \(os)"]
        if let group { parts.append("group \(group)") }
        if isProd { parts.append("production") }
        return parts.joined(separator: ", ")
    }
}

nonisolated struct TaskPlanItem: Codable, Equatable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable { case pending, inProgress, done, skipped }

    var id = UUID()
    var title: String
    var status: Status = .pending
}

nonisolated struct TaskCommand: Codable, Equatable, Identifiable, Sendable {
    enum State: Codable, Equatable, Sendable {
        /// The safety-check model is judging it.
        case checking
        case awaitingApproval
        case running
        case finished
        case rejected
        case blocked(String)
        case failed(String)
    }

    enum Approval: String, Codable, Sendable {
        case readOnly
        case safetyCheck
        case user
    }

    var id = UUID()
    /// The plan step that was in progress when the command was proposed.
    var planItemID: UUID?
    var command: String
    var purpose: String
    var hosts: [String]
    var timeLimit: Int
    var needsBiometrics: Bool
    var state: State
    var approval: Approval?
    var safetyNote: String?
    var safetyApproved = false
    var results: [TaskHostResult] = []
}

nonisolated struct TaskHostResult: Codable, Equatable, Identifiable, Sendable {
    var id: String { host }
    var host: String
    var isRunning = true
    var exitStatus: Int?
    var timedOut = false
    var output = ""
    var error: String?

    var succeeded: Bool { !isRunning && error == nil && !timedOut && exitStatus == 0 }
}

/// A task, kept on the device after it finishes.
@Model
final class TaskRecord {
    var taskID = UUID()
    var title: String = ""
    var prompt: String = ""
    var createdAt = Date.now
    var status: String = ""
    var isActive = true
    var hostNames: [String] = []
    var snapshotData = Data()

    init(prompt: String) {
        self.prompt = prompt
        title = prompt
    }

    var snapshot: TaskSnapshot? {
        try? JSONDecoder().decode(TaskSnapshot.self, from: snapshotData)
    }

    func store(_ snapshot: TaskSnapshot) {
        title = snapshot.title
        status = snapshot.statusLabel
        isActive = snapshot.isActive
        hostNames = snapshot.hosts.map(\.name)
        if let data = try? JSONEncoder().encode(snapshot) { snapshotData = data }
    }

    /// Tasks that were running when the app quit can't go on: mark them stopped.
    static func markInterrupted(in context: ModelContext) {
        let active = (try? context.fetch(FetchDescriptor<TaskRecord>(predicate: #Predicate { $0.isActive }))) ?? []
        for record in active {
            var snapshot = record.snapshot ?? TaskSnapshot(prompt: record.prompt, title: record.title)
            snapshot.phase = .failed("Tern was closed while this task ran.")
            snapshot.endedAt = snapshot.endedAt ?? .now
            for index in snapshot.commands.indices {
                switch snapshot.commands[index].state {
                case .checking, .awaitingApproval: snapshot.commands[index].state = .rejected
                case .running: snapshot.commands[index].state = .failed("Tern was closed while it ran.")
                default: break
                }
            }
            record.store(snapshot)
        }
        if !active.isEmpty { try? context.save() }
    }
}
