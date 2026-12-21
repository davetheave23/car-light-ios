import SwiftUI

// This file is what was missing from the old build: it provides the app's entry point.
// Without an @main type, the compiler produced an empty main() that returned immediately,
// so the app launched and exited straight away.
@main
struct CarLightApp: App {
    @StateObject private var led = LEDController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(led)
        }
    }
}
