import SwiftUI

// This file provides the app's entry point. Without an @main type the compiler produces an empty
// main() that returns immediately, which is why the original build launched and exited at once.
@main
struct CarLightApp: App {
    @StateObject private var led = LEDController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(led)
                .onChange(of: scenePhase) { phase in
                    if phase != .active { led.saveSettings() }   // settings are also saved about once a second
                }
        }
    }
}
