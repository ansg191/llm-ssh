import SwiftData
import SwiftUI

@main struct MyApp: App {
    @State private var settings: AppSettings
    @State private var model: AppModel
    private let container: ModelContainer

    init() {
        let container: ModelContainer
        do {
            container = try ModelContainer(for: Schema(AppSchema.models))
        } catch {
            fatalError("Couldn't open the database: \(error)")
        }
        let settings = AppSettings()
        self.container = container
        _settings = State(initialValue: settings)
        _model = State(initialValue: AppModel(settings: settings, context: container.mainContext))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .environment(settings)
        }
        .modelContainer(container)
    }
}
