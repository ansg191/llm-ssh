import SwiftUI

struct ContentView: View {
    @State private var model = AppModel()

    var body: some View {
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
        .environment(model)
        .preferredColorScheme(.dark)
    }
}

#Preview {
    ContentView()
}
