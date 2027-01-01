import Foundation
import TernSSH

/// What it takes to start a coding agent on a server.
nonisolated struct AgentStart: Sendable {
  /// What to call it from here on, which nobody has used before.
  var id: String
  /// The agent's name, for people.
  var name: String
  /// Where it works, with `~` for the user's home.
  var folder: String
  /// The command line that speaks ACP.
  var command: String
  /// The tmux that keeps it running without a connection, or nil to end it with this one.
  var tmux: TmuxServer?

  static func newID() -> String { UUID().uuidString.lowercased() }
}

nonisolated extension TmuxServer {
  /// The tmux server for agents, next to this one for tabs.
  ///
  /// tmux may crash if something starts or ends just as Tern attaches to a tab. Nobody attaches to
  /// this server, so agents don't have to wait for tabs.
  var forAgents: TmuxServer { TmuxServer(path: path, socket: socket + "-agents") }
}

nonisolated extension SSHConnection {
  /// Looks for programs on the server, without starting them.
  ///
  /// - Parameter names: The names of the programs.
  /// - Returns: Those that are there.
  /// - Throws: `CancellationError` if this task is cancelled first, an `SSHClientError` if the
  ///   server refuses, doesn't answer in time or the connection ends, or a
  ///   `NetworkTransport.Failure` if the network fails.
  func findPrograms(_ names: [String]) async throws -> [FoundProgram] {
    let programs = try await unsafe ask(TernBuffer()) { connection, out, error in
      unsafe Data(names.joined(separator: "\n").utf8).withSlice {
        unsafe tern_agents_find(connection, $0, out, error)
      }
    }
    return try unsafe programs.takeJSON()
  }

  /// Looks into a folder on the server.
  ///
  /// - Parameter path: The folder. `~` is the user's home.
  /// - Returns: The folder with its full path.
  /// - Throws: `SSHClientError.folderMissing` if it isn't there, or the same as `findPrograms`.
  func folder(at path: String) async throws -> RemoteFolder {
    let folder = try await unsafe ask(TernBuffer()) { connection, out, error in
      unsafe Data(path.utf8).withSlice {
        unsafe tern_agents_folder(connection, $0, out, error)
      }
    }
    return try unsafe folder.takeJSON()
  }

  /// The agents on the server that Tern started, on this device or another.
  ///
  /// - Throws: The same as `findPrograms`.
  func agents() async throws -> [HeldAgent] {
    let agents = try await unsafe ask(TernBuffer()) { connection, out, error in
      unsafe tern_agents_list(connection, out, error)
    }
    return try unsafe agents.takeJSON()
  }

  /// Starts an agent.
  ///
  /// Without tmux it only really does once somebody attaches to it.
  ///
  /// - Parameter start: What to start, and where.
  /// - Returns: The full path of the folder that it works in.
  /// - Throws: `SSHClientError.folderMissing` if there's no such folder, or the same as
  ///   `findPrograms`.
  func startAgent(_ start: AgentStart) async throws -> String {
    let folder = try await unsafe ask(TernBuffer()) { connection, out, error in
      unsafe Data(start.id.utf8).withSlice { id in
        unsafe Data(start.name.utf8).withSlice { name in
          unsafe Data(start.folder.utf8).withSlice { folder in
            unsafe Data(start.command.utf8).withSlice { command in
              unsafe Data((start.tmux?.path ?? "").utf8).withSlice { path in
                unsafe Data((start.tmux?.socket ?? "").utf8).withSlice { socket in
                  let start = unsafe TernAgentStart(
                    id: id,
                    name: name,
                    folder: folder,
                    command: command,
                    tmux_path: path,
                    tmux_socket: socket
                  )
                  return unsafe tern_agents_start(connection, start, out, error)
                }
              }
            }
          }
        }
      }
    }
    return unsafe folder.takeString()
  }

  /// Stops agents and deletes what the server kept of them.
  ///
  /// The sessions that they saved stay.
  ///
  /// - Parameter ids: Their IDs. Those that aren't there are fine.
  /// - Throws: The same as `findPrograms`.
  func stopAgents(_ ids: [String]) async throws {
    // There's nothing to get back, so Rust never writes to this.
    _ = try await unsafe ask(()) { connection, _, error in
      unsafe Data(ids.joined(separator: "\n").utf8).withSlice {
        unsafe tern_agents_stop(connection, $0, error)
      }
    }
  }

  /// Attaches to an agent.
  ///
  /// One that isn't there is no error: reading it says so.
  ///
  /// - Parameters:
  ///   - id: Its ID.
  ///   - previous: An attachment to the same agent, to go on from there, or nil to hear the whole
  ///     conversation. Not one that ended with `AgentClosing.taken`.
  /// - Returns: The agent.
  /// - Throws: The same as `findPrograms`.
  func openAgent(_ id: String, after previous: SSHAgent? = nil) async throws -> SSHAgent {
    let raw = try await unsafe ask(OpaquePointer?.none) { connection, out, error in
      unsafe Data(id.utf8).withSlice { id in
        guard let previous else { return unsafe tern_agent_open(connection, id, nil, out, error) }
        return unsafe previous.handle.use { unsafe tern_agent_open(connection, id, $0, out, error) }
      }
    }
    guard let raw = unsafe raw else { throw SSHClientError(RustError.unexplained) }
    return unsafe SSHAgent(RustHandle(owning: raw, freedBy: tern_agent_free))
  }
}

/// A coding agent on a server that Tern is attached to.
nonisolated final class SSHAgent: Sendable {
  fileprivate let handle: RustHandle

  fileprivate init(_ handle: consuming RustHandle) {
    self.handle = handle
  }

  /// Waits for news, or returns nil if this task is cancelled.
  ///
  /// One read at a time. The last change is always `closed`.
  func read() async -> [AgentChange]? {
    let slot = unsafe Slot(TernBuffer())
    guard
      await unsafe RustTask(handle.use { unsafe tern_agent_read($0, slot.pointer) })
        .finishUnlessCancelled()
    else { return nil }
    do {
      return try unsafe slot.value.takeJSON()
    } catch {
      // Both sides come from the same build, and a test compares them.
      preconditionFailure("Rust and Swift disagree about the changes: \(error)")
    }
  }

  /// Does what the user wants.
  ///
  /// What comes of it is among the changes.
  ///
  /// - Parameter action: What the user wants.
  /// - Returns: False if that isn't possible right now. Then nothing happens.
  func act(_ action: AgentAction) -> Bool {
    guard let json = try? JSONEncoder().encode(action) else { return false }
    return unsafe json.withSlice { action in
      unsafe handle.use { unsafe tern_agent_act($0, action) }
    }
  }

  /// Lets go of the agent.
  ///
  /// It goes on, unless it has no tmux. A read that is waiting ends at once.
  func close() { unsafe handle.use { unsafe tern_agent_close($0) } }
}

nonisolated extension TernBuffer {
  /// Takes the bytes as JSON.
  ///
  /// Call this once, as with `take`.
  ///
  /// - Returns: The value.
  /// - Throws: A `DecodingError` if they aren't JSON for such a value.
  fileprivate consuming func takeJSON<Value: Decodable>() throws -> Value {
    let data = unsafe take { unsafe Data($0) }
    return try JSONDecoder().decode(Value.self, from: data)
  }
}
