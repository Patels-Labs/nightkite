import SwiftUI

@main
struct LoomApp: App {
    init() { SelfTest.runIfRequested() }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .defaultSize(width: 1440, height: 900)
    }
}

struct ContentView: View {
    var body: some View {
        Text("Loom")
            .font(.largeTitle)
            .frame(minWidth: 800, minHeight: 500)
    }
}
