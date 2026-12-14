import SwiftUI

@main
struct WebAudioApp: App {
    @StateObject private var model = BrowserModel()
    @StateObject private var downloader = Downloader()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model, downloader: downloader)
        }
    }
}
