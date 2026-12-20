import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            Tab("Hosts", systemImage: "server.rack", value: AppTab.hosts) {
                HostsView()
            }
            Tab("Tasks", systemImage: "sparkle", value: AppTab.tasks) {
                AgentTaskView()
            }
            Tab("Keys", systemImage: "key", value: AppTab.keys) {
                KeysView()
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) {
            if scenePhase == .active { model.sceneBecameActive() }
        }
    }
}

#Preview {
    ContentView()
        .previewEnvironment()
}
