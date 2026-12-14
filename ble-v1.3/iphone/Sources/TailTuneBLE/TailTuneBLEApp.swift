import SwiftUI

@main
struct TailTuneBLEApp: App {
  @StateObject private var model = AppModel()
  private let renewal = SigningRenewal.shared
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      RootView()
        .environmentObject(model)
        .environmentObject(model.metadata)
        .onChange(of: scenePhase, initial: true) { _, phase in
          if phase == .active {
            model.setForeground(true)
            renewal.refresh()
          }
          if phase == .background { model.setForeground(false) }
        }
        .alert(
          "TailTune",
          isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.dismissError() } }
          )
        ) {
          Button("OK", role: .cancel) { model.dismissError() }
        } message: {
          Text(model.errorMessage ?? "Unknown error")
        }
    }
  }
}
