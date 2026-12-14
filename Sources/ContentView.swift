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

    var body: some View {
        NavigationStack {
            List {
                if downloader.files.isEmpty {
                    Text("还没有下载的文件").foregroundStyle(.secondary)
                } else {
                    Section(footer: Text("也可以在「文件」App →「我的 iPhone」→「网页音频」里找到。")) {
                        ForEach(downloader.files, id: \.self) { url in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent).lineLimit(2)
                                    Text(fileSize(url)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                                    .buttonStyle(.borderless)
                            }
                            .swipeActions {
                                Button(role: .destructive) { downloader.delete(url) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("已下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func fileSize(_ url: URL) -> String {
        let n = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return mb(Int64(n))
    }
}

func mb(_ bytes: Int64) -> String {
    String(format: "%.1f MB", Double(bytes) / 1_048_576)
}
