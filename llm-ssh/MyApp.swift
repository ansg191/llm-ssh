import SwiftData
import SwiftUI

@main struct MyApp: App {
  /// Covers all windows: active while any of them is.
  @Environment(\.scenePhase)
  private var scenePhase
  @State private var settings: AppSettings
  @State private var model: AppModel
  private let container: ModelContainer

  init() {
    #if DEBUG
      let uiTesting = UITesting.isActive
    #else
      let uiTesting = false
    #endif
    let container: ModelContainer
    do {
      container = try ModelContainer(
        for: Schema(AppSchema.models),
        configurations: ModelConfiguration(isStoredInMemoryOnly: uiTesting)
      )
    } catch {
      fatalError("Couldn't open the database: \(error)")
    }
    #if DEBUG
      let settings = uiTesting ? AppSettings(defaults: UITesting.freshDefaults()) : AppSettings()
      if uiTesting { UITesting.prepare(container.mainContext) }
    #else
      let settings = AppSettings()
    #endif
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
    .onChange(of: scenePhase) { model.scenePhaseChanged(to: scenePhase) }
  }
}
