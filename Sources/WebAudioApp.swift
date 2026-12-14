import SwiftUI

@main
struct WebAudioApp: App {
    @StateObject private var model = BrowserModel()
    @StateObject private var downloader = Downloader()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model, downloader: downloader)
                .onAppear {
                    model.onFound = { [weak model = model, weak downloader = downloader] item in
                        guard let model, let downloader,
                              UserDefaults.standard.bool(forKey: Settings.autoDownload) else { return }
                        downloader.start(item, in: model.webView, auto: true) { [weak model] in
                            model?.titleFor(item.url) ?? ""
                        }
                    }
                    downloader.onAutoDone = { [weak model = model] item in
                        model?.goBack(from: item.mainPage)
                    }
                }
        }
    }
}
