import Foundation
import SwiftData
import SwiftUI

struct ContentView: View {
  @Environment(AppModel.self)
  private var model
  @Query(filter: #Predicate<AgentSessionRecord> { $0.phaseRaw == "needsYou" })
  private var waitingAgents: [AgentSessionRecord]

  var body: some View {
    @Bindable var model = model
    TabView(selection: $model.selectedTab) {
      Tab("Hosts", systemImage: "server.rack", value: AppTab.hosts) {
        HostsView()
      }
      Tab("Agents", systemImage: "chevron.left.chevron.right", value: AppTab.agents) {
        AgentsView()
      }
      // One that ended with its connection doesn't wait any more.
      .badge(waitingAgents.count { $0.isKept || model.isAttached($0) })
      Tab("Tasks", systemImage: "sparkle", value: AppTab.tasks) {
        TasksView()
      }
      Tab("Keys", systemImage: "key", value: AppTab.keys) {
        KeysView()
      }
    }
    .tint(Theme.accent)
    .preferredColorScheme(.dark)
  }
}

#Preview {
  ContentView()
    .previewEnvironment()
}
