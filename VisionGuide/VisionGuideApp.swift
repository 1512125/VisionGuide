import SwiftUI

@main
struct VisionGuideApp: App {
    init() {
        GlassesStream.configure()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
