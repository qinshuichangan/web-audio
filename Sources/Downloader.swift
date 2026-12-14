import Foundation
import WebKit
import CryptoKit

enum DLState: Equatable {
    case running(Int64, Int64)   // 已下载字节, 总字节（0 = 未知）
    case done(URL)
    case already(URL)            // 以前下载过，没有再存一份
    case failed(String)
}

enum DLError: LocalizedError {
    case http(Int)
    case notMedia(String)
    case page(String)

    var errorDescription: String? {
        switch self {
        case .http(let c): return "服务器返回 \(c)"
        case .notMedia(let m): return "拿到的是网页（\(m)），不是音频"
        case .page(let m): return m
        }
    }
}

@MainActor
final class Downloader: ObservableObject {
    @Published var states: [String: DLState] = [:]
    @Published var files: [URL] = []

    /// 音频地址 → 文件名（下载过的地址不再下载）
    private var urlIndex: [String: String]
    /// 文件名 → 内容的 SHA-256（地址变了但内容一样的，也不再存一份）
    private var hashIndex: [String: String]
    private static let urlIndexKey = "urlIndex"
    private static let hashIndexKey = "hashIndex"

    nonisolated static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init() {
        urlIndex = UserDefaults.standard.dictionary(forKey: Self.urlIndexKey) as? [String: String] ?? [:]
        hashIndex = UserDefaults.standard.dictionary(forKey: Self.hashIndexKey) as? [String: String] ?? [:]
        refreshFiles()
    }

    private func saveIndex() {
        UserDefaults.standard.set(urlIndex, forKey: Self.urlIndexKey)
        UserDefaults.standard.set(hashIndex, forKey: Self.hashIndexKey)
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent(name).path)
    }

    func refreshFiles() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: Self.folder,
                                                includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey],
                                                options: [.skipsHiddenFiles])) ?? []
        files = urls
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return a > b
            }
    }

    /// 列表里显示的状态：这次下载的，或者以前下载过、文件还在的
    func state(for item: FoundMedia) -> DLState? {
        if let s = states[item.url] {
            switch s {
            case .done(let u), .already(let u):
                if !FileManager.default.fileExists(atPath: u.path) { return nil }
            default: break
            }
            return s
        }
        if let name = urlIndex[item.url], exists(name) {
            return .already(Self.folder.appendingPathComponent(name))
        }
        return nil
    }

    func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        let name = url.lastPathComponent
        hashIndex[name] = nil
        for (k, v) in urlIndex where v == name { urlIndex[k] = nil }
        for (k, v) in states where v == .done(url) || v == .already(url) { states[k] = nil }
        saveIndex()
        refreshFiles()
    }

    /// 自动下载的音频下完、而且没有别的在下载时调用（用来返回上一页）
    var onAutoDone: ((FoundMedia) -> Void)?

    /// 手动重命名。没写扩展名就沿用原来的。返回错误信息，成功返回 nil
    func rename(_ url: URL, to input: String) -> String? {
        var name = Naming.clean(input)
        if name.isEmpty { return "名字不能是空的" }
        let oldExt = url.pathExtension
        if !oldExt.isEmpty, (name as NSString).pathExtension.lowercased() != oldExt.lowercased() {
            name += "." + oldExt
        }
        let oldName = url.lastPathComponent
        if name == oldName { return nil }
        let dest = Self.folder.appendingPathComponent(name)
        // 只改大小写时目标「已存在」其实是自己
        if FileManager.default.fileExists(atPath: dest.path), name.lowercased() != oldName.lowercased() {
            return "已经有叫「\(name)」的文件了"
        }
        do {
            try FileManager.default.moveItem(at: url, to: dest)
        } catch {
            return error.localizedDescription
        }
        if let h = hashIndex.removeValue(forKey: oldName) { hashIndex[name] = h }
        for (k, v) in urlIndex where v == oldName { urlIndex[k] = name }
        for (k, v) in states {
            if v == .done(url) { states[k] = .done(dest) }
            if v == .already(url) { states[k] = .already(dest) }
        }
        saveIndex()
        refreshFiles()
        return nil
    }

    func start(_ item: FoundMedia, in web: WKWebView, auto: Bool = false, title: @escaping () -> String) {
        switch state(for: item) {
        case .running, .done, .already: return
        default: break
        }
        states[item.url] = .running(0, 0)
        Task {
            do {
                let (tmp, rawName) = try await fetch(item, web)
                let name = UserDefaults.standard.bool(forKey: Settings.renameByTime)
                    ? Naming.withTime(fallback: rawName)
                    : Naming.withTitle(title(), fallback: rawName)
                let result = try await finish(tmp, name: name, url: item.url)
                states[item.url] = result
                refreshFiles()
                if auto, case .done = result, !isAnyRunning { onAutoDone?(item) }
            } catch {
                states[item.url] = .failed(error.localizedDescription)
            }
        }
    }

    private var isAnyRunning: Bool {
        states.values.contains { if case .running = $0 { return true } else { return false } }
    }

    /// 内容和已有文件一样就丢掉新下载的，否则按名字保存
    private func finish(_ tmp: URL, name: String, url: String) async throws -> DLState {
        let folder = Self.folder
        let newHash = try await Task.detached { try Hashing.sha256(tmp) }.value

        // 补算还没记录过的旧文件
        let known = hashIndex
        let missing = files.map(\.lastPathComponent).filter { known[$0] == nil }
        if !missing.isEmpty {
            let computed: [String: String] = await Task.detached {
                var r: [String: String] = [:]
                for n in missing { r[n] = try? Hashing.sha256(folder.appendingPathComponent(n)) }
                return r
            }.value
            hashIndex.merge(computed) { _, b in b }
        }

        if let same = hashIndex.first(where: { $0.value == newHash && exists($0.key) })?.key {
            try? FileManager.default.removeItem(at: tmp)
            urlIndex[url] = same
            saveIndex()
            return .already(folder.appendingPathComponent(same))
        }

        let saved = try Naming.place(tmp, name: name)
        hashIndex[saved.lastPathComponent] = newHash
        urlIndex[url] = saved.lastPathComponent
        saveIndex()
        return .done(saved)
    }

    // 先由 App 直接下载（带上网页的 Cookie），不行再让网页自己去读
    private func fetch(_ item: FoundMedia, _ web: WKWebView) async throws -> (URL, String) {
        var firstError: Error?
        if !item.isBlob, let u = URL(string: item.url), let s = u.scheme?.lowercased(), s == "http" || s == "https" {
            do { return try await direct(item, u, web) } catch { firstError = error }
        }
        do {
            return try await viaPage(item, web)
        } catch {
            if let firstError {
                throw DLError.page("直接下载失败：\(firstError.localizedDescription)；网页内读取也失败：\(error.localizedDescription)")
            }
            throw error
        }
    }

    private func direct(_ item: FoundMedia, _ u: URL, _ web: WKWebView) async throws -> (URL, String) {
        let cookies: [HTTPCookie] = await withCheckedContinuation { c in
            web.configuration.websiteDataStore.httpCookieStore.getAllCookies { c.resume(returning: $0) }
        }
        for ck in cookies { HTTPCookieStorage.shared.setCookie(ck) }

        var req = URLRequest(url: u)
        if let ua = try? await web.evaluateJavaScript("navigator.userAgent") as? String {
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if !item.page.isEmpty { req.setValue(item.page, forHTTPHeaderField: "Referer") }

        let key = item.url
        let fetcher = Fetcher { written, total in
            Task { @MainActor [weak self] in
                guard let self, case .running = self.states[key] else { return }
                self.states[key] = .running(written, total)
            }
        }
        let (tmp, resp) = try await fetcher.run(req)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            try? FileManager.default.removeItem(at: tmp)
            throw DLError.http(h.statusCode)
        }
        if let m = resp.mimeType?.lowercased(), m.hasPrefix("text/") {
            try? FileManager.default.removeItem(at: tmp)
            throw DLError.notMedia(m)
        }
        let name = Naming.fileName(suggested: resp.suggestedFilename, url: u, mime: resp.mimeType ?? item.mime)
        return (tmp, name)
    }

    private func viaPage(_ item: FoundMedia, _ web: WKWebView) async throws -> (URL, String) {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        fm.createFile(atPath: tmp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tmp)
        var ok = false
        defer {
            try? handle.close()
            if !ok { try? fm.removeItem(at: tmp) }
        }

        let chunk = 4 * 1024 * 1024
        var start = 0
        var total = 0
        var type = item.mime
        var frame = item.frame
        repeat {
            let args: [String: Any] = ["u": item.url, "s": start, "n": chunk]
            let result: Any?
            do {
                result = try await web.callAsyncJavaScript(readChunkJS, arguments: args, in: frame, contentWorld: .page)
            } catch {
                // 原来的 iframe 可能已经没了，换主页面再试一次
                guard frame != nil, start == 0 else { throw error }
                frame = nil
                result = try await web.callAsyncJavaScript(readChunkJS, arguments: args, in: nil, contentWorld: .page)
            }
            guard let d = result as? [String: Any],
                  let b64 = d["data"] as? String,
                  let size = (d["size"] as? NSNumber)?.intValue,
                  let data = Data(base64Encoded: b64) else {
                throw DLError.page("网页返回的数据不对")
            }
            if let t = d["type"] as? String, !t.isEmpty { type = t }
            total = size
            if data.isEmpty { break }
            try handle.write(contentsOf: data)
            start += data.count
            states[item.url] = .running(Int64(start), Int64(total))
        } while start < total
        try handle.close()

        let lowerType = type.lowercased()
        if lowerType.hasPrefix("text/") { throw DLError.notMedia(lowerType) }
        ok = true
        return (tmp, Naming.fileName(suggested: nil, url: URL(string: item.url), mime: type))
    }
}

enum Settings {
    static let autoDownload = "autoDownload"
    static let renameByTime = "renameByTime"
}

enum Hashing {
    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let data = try h.read(upToCount: 1 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// 带进度的下载
final class Fetcher: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private var cont: CheckedContinuation<(URL, URLResponse), Error>?
    private var savedTo: URL?

    init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func run(_ req: URLRequest) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { c in
            self.cont = c
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            session.downloadTask(with: req).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, max(totalBytesExpectedToWrite, 0))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        if (try? FileManager.default.moveItem(at: location, to: tmp)) != nil { savedTo = tmp }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        let c = cont
        cont = nil
        if let error { c?.resume(throwing: error); return }
        guard let f = savedTo, let r = task.response else {
            c?.resume(throwing: URLError(.cannotCreateFile))
            return
        }
        c?.resume(returning: (f, r))
    }
}

enum Naming {
    static let extByMime: [String: String] = [
        "audio/mpeg": "mp3", "audio/mp3": "mp3",
        "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/m4a": "m4a",
        "audio/aac": "aac", "audio/aacp": "aac",
        "audio/wav": "wav", "audio/x-wav": "wav", "audio/wave": "wav",
        "audio/ogg": "ogg", "audio/opus": "opus", "audio/webm": "webm",
        "audio/flac": "flac", "audio/x-flac": "flac",
        "audio/amr": "amr",
        "application/vnd.apple.mpegurl": "m3u8", "application/x-mpegurl": "m3u8", "audio/mpegurl": "m3u8",
        "video/mp4": "mp4", "video/webm": "webm",
    ]

    /// 用下载完成的时间当文件名，扩展名沿用原来的
    static func withTime(fallback: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        let ext = (fallback as NSString).pathExtension
        let t = f.string(from: Date())
        return ext.isEmpty ? t : "\(t).\(ext)"
    }

    /// 用网页标题当文件名，扩展名沿用原来的；没有标题就用原来的名字
    static func withTitle(_ title: String, fallback: String) -> String {
        let t = clean(title)
        guard !t.isEmpty else { return fallback }
        let ext = (fallback as NSString).pathExtension
        return ext.isEmpty ? t : "\(t).\(ext)"
    }

    /// 去掉文件名里不能用的字符
    static func clean(_ s: String) -> String {
        var t = s
        for ch in ["/", "\\", ":", "*", "?", "\"", "<", ">", "|", "\n", "\r", "\t"] {
            t = t.replacingOccurrences(of: ch, with: " ")
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if t.count > 100 { t = String(t.prefix(100)) }
        return t
    }

    static func fileName(suggested: String?, url: URL?, mime: String?) -> String {
        var base = suggested ?? ""
        if base.isEmpty || base.lowercased() == "unknown" {
            base = url.map { $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent } ?? ""
        }
        if url?.scheme == "blob" || base.isEmpty || base == "/" {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd_HHmmss"
            base = "audio_" + f.string(from: Date())
        }
        base = base.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if base.count > 120 { base = String(base.prefix(120)) }
        let ext = (base as NSString).pathExtension
        if ext.isEmpty || ext.count > 5,
           let m = mime?.lowercased().split(separator: ";").first.map({ $0.trimmingCharacters(in: .whitespaces) }),
           let e = extByMime[m] {
            base += "." + e
        }
        return base
    }

    /// 移到 Documents（「文件」App 里能看到），重名自动加 -2、-3…
    static func place(_ tmp: URL, name: String) throws -> URL {
        let fm = FileManager.default
        let folder = Downloader.folder
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var dest = folder.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = folder.appendingPathComponent(ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)")
            n += 1
        }
        try fm.moveItem(at: tmp, to: dest)
        return dest
    }
}
