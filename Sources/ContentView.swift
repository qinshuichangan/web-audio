import SwiftUI
import WebKit

struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ContentView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var downloader: Downloader
    @FocusState private var addressFocused: Bool
    @State private var showFound = false
    @State private var showFiles = false
    @AppStorage(Settings.autoDownload) private var autoDownload = false
    @AppStorage(Settings.renameByTime) private var renameByTime = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("输入网址", text: $model.address)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit { model.go(model.address) }
                Button { model.reloadOrStop() } label: {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .onChange(of: addressFocused) { model.editingAddress = $0 }

            ProgressView(value: model.isLoading ? model.progress : 0)
                .progressViewStyle(.linear)
                .opacity(model.isLoading ? 1 : 0)
                .frame(height: 2)

            WebViewHost(webView: model.webView)

            HStack {
                Button { model.webView.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!model.canGoBack)
                Spacer()
                Button { model.webView.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!model.canGoForward)
                Spacer()
                Button { showFound = true } label: {
                    Label("音频 \(model.found.count)", systemImage: "waveform")
                        .font(.body.weight(model.found.isEmpty ? .regular : .semibold))
                }
                Spacer()
                Button { downloader.refreshFiles(); showFiles = true } label: {
                    Image(systemName: "folder")
                }
                Spacer()
                Menu {
                    Toggle("自动下载（下完返回上一页）", isOn: $autoDownload)
                    Toggle("用时间重命名", isOn: $renameByTime)
                } label: {
                    Image(systemName: autoDownload ? "gearshape.fill" : "gearshape")
                }
            }
            .font(.title3)
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .sheet(isPresented: $showFound) {
            FoundListView(model: model, downloader: downloader)
        }
        .sheet(isPresented: $showFiles) {
            FilesView(downloader: downloader)
        }
    }
}

struct FoundListView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var downloader: Downloader
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.found.isEmpty {
                    Text("还没发现音频。先在网页上点一下播放，再回来看。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.found) { item in
                    FoundRow(item: item, state: downloader.state(for: item)) {
                        downloader.start(item, in: model.webView) { model.titleFor(item.url) }
                    }
                    .contextMenu {
                        Button { UIPasteboard.general.string = item.url } label: {
                            Label("复制地址", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            .navigationTitle("发现的音频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("清空") { model.found.removeAll() }
                        .disabled(model.found.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

struct FoundRow: View {
    let item: FoundMedia
    let state: DLState?
    let download: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName).lineLimit(2)
                Text([item.host, item.tag].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                switch state {
                case .running(let w, let t):
                    if t > 0 {
                        ProgressView(value: Double(w), total: Double(t))
                        Text("\(mb(w)) / \(mb(t))").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("下载中… \(mb(w))").font(.caption2).foregroundStyle(.secondary)
                    }
                case .done(let url):
                    Text("已保存：\(url.lastPathComponent)").font(.caption).foregroundStyle(.green)
                case .already(let url):
                    Text("下载过了：\(url.lastPathComponent)").font(.caption).foregroundStyle(.secondary)
                case .failed(let msg):
                    Text(msg).font(.caption).foregroundStyle(.red)
                case nil:
                    EmptyView()
                }
            }
            Spacer(minLength: 0)
            switch state {
            case .running:
                ProgressView()
            case .done(let url), .already(let url):
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
            case .failed:
                Button("重试", action: download).buttonStyle(.bordered)
            case nil:
                Button("下载", action: download).buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 2)
    }
}

struct FilesView: View {
    @ObservedObject var downloader: Downloader
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<URL>()
    @State private var exportedCount: Int?
    @State private var renaming: URL?
    @State private var newName = ""
    @State private var renameError: String?

    private var selecting: Bool { editMode.isEditing }

    var body: some View {
        NavigationStack {
            List(selection: $selection) {
                if downloader.files.isEmpty {
                    Text("还没有下载的文件").foregroundStyle(.secondary)
                } else {
                    Section(footer: Text("也可以在「文件」App →「我的 iPhone」→「网页音频」里找到。")) {
                        ForEach(downloader.files, id: \.self) { url in
                            row(url)
                        }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle(selecting ? "已选 \(selection.count) 个" : "已下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if selecting {
                        Button(selection.count == downloader.files.count ? "全不选" : "全选") {
                            if selection.count == downloader.files.count {
                                selection.removeAll()
                            } else {
                                selection = Set(downloader.files)
                            }
                        }
                    } else {
                        Button("选择") { editMode = .active }
                            .disabled(downloader.files.isEmpty)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if selecting {
                        Button("取消") { editMode = .inactive; selection.removeAll() }
                    } else {
                        Button("完成") { dismiss() }
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    if selecting {
                        Button {
                            let urls = downloader.files.filter { selection.contains($0) }
                            FolderExporter.present(urls) { done in
                                if done {
                                    exportedCount = urls.count
                                    editMode = .inactive
                                    selection.removeAll()
                                }
                            }
                        } label: {
                            Label("导出到「文件」（\(selection.count)）", systemImage: "square.and.arrow.down.on.square")
                        }
                        .disabled(selection.isEmpty)
                    }
                }
            }
            .alert("导出完成", isPresented: Binding(get: { exportedCount != nil }, set: { if !$0 { exportedCount = nil } })) {
                Button("好") { exportedCount = nil }
            } message: {
                Text("已导出 \(exportedCount ?? 0) 个文件")
            }
            .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("新名字", text: $newName)
                Button("取消", role: .cancel) { renaming = nil }
                Button("确定") {
                    if let url = renaming { renameError = downloader.rename(url, to: newName) }
                    renaming = nil
                }
            } message: {
                Text("不写扩展名的话，会沿用原来的（.\(renaming?.pathExtension ?? "")）")
            }
            .alert("没能重命名", isPresented: Binding(get: { renameError != nil }, set: { if !$0 { renameError = nil } })) {
                Button("好") { renameError = nil }
            } message: {
                Text(renameError ?? "")
            }
        }
    }

    private func row(_ url: URL) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent).lineLimit(2)
                Text(fileSize(url)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !selecting {
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.borderless)
            }
        }
        .swipeActions {
            Button(role: .destructive) { downloader.delete(url) } label: {
                Label("删除", systemImage: "trash")
            }
            Button { startRename(url) } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.orange)
        }
        .contextMenu {
            Button { startRename(url) } label: { Label("重命名", systemImage: "pencil") }
        }
    }

    private func startRename(_ url: URL) {
        newName = url.deletingPathExtension().lastPathComponent
        renaming = url
    }

    private func fileSize(_ url: URL) -> String {
        let n = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return mb(Int64(n))
    }
}

/// 系统的「存储到文件」：选一个文件夹，把这些文件复制过去。
/// 直接用 UIKit 弹出（包在 SwiftUI 的 sheet 里时「保存」按钮没反应）
@MainActor
final class FolderExporter: NSObject, UIDocumentPickerDelegate {
    private static var current: FolderExporter?   // 选择器只弱引用 delegate，这里留住
    private let onFinish: (Bool) -> Void

    private init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }

    static func present(_ urls: [URL], onFinish: @escaping (Bool) -> Void) {
        guard !urls.isEmpty, let top = topViewController() else { return }
        let exporter = FolderExporter(onFinish: onFinish)
        current = exporter
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = exporter
        picker.modalPresentationStyle = .formSheet
        top.present(picker, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var vc = window?.rootViewController
        while let p = vc?.presentedViewController, !p.isBeingDismissed { vc = p }
        return vc
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        onFinish(true)
        Self.current = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onFinish(false)
        Self.current = nil
    }
}

func mb(_ bytes: Int64) -> String {
    String(format: "%.1f MB", Double(bytes) / 1_048_576)
}
