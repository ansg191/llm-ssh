import SwiftData
import SwiftUI

@main struct MyApp: App {
    @State private var settings: AppSettings
    @State private var model: AppModel

    init() {
        let settings = AppSettings()
        _settings = State(initialValue: settings)
        _model = State(initialValue: AppModel(settings: settings))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .environment(settings)
        }
        .modelContainer(for: AppSchema.models)
    }
}
