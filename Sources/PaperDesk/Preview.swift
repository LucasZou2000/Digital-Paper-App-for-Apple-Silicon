import SwiftUI
import PDFKit
import CryptoKit

private struct PDFSurface: NSViewRepresentable {
    let pdf: PDFView
    func makeNSView(context: Context) -> PDFView { pdf }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

private final class PageController: ObservableObject {
    let view = PDFView()
    @Published var index = 1
    @Published var noteCount = 0
    @Published var jump = ""
    var count: Int { view.document?.pageCount ?? 0 }

    init() {
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.autoScales = true
        view.backgroundColor = .windowBackgroundColor
    }

    func update() {
        guard let doc = view.document, let page = view.currentPage else { return }
        let current = doc.index(for: page)
        guard current != NSNotFound else { return }
        index = current + 1
        jump = String(index)
        noteCount = MarkedPage.notes(on: page).count
    }

    func go() {
        if let number = Int(jump), (1...max(count, 1)).contains(number),
           let page = view.document?.page(at: number - 1) {
            view.go(to: page)
        }
        jump = String(index)
    }

    func follow(_ node: PDFOutline) {
        if let dest = node.destination { view.go(to: dest) }
        else if let action = node.action as? PDFActionGoTo { view.go(to: action.destination) }
    }
}

struct Preview: View {
    @EnvironmentObject private var desk: Desk
    let entry: PaperEntry
    let device: Reader?
    @StateObject private var pages = PageController()
    @ViewState private var loading = false
    @ViewState private var failure: String?
    @ViewState private var ready = false
    @ViewState private var reload = 0
    @ViewState private var bookmarks = false
    @ViewState private var finding = false
    @ViewState private var marks = false

    private var positionKey: String {
        let scope = device == nil ? "mac" : desk.deviceID
        let identity = Data((scope + "\0" + entry.id).utf8)
        return "page." + Data(SHA256.hash(data: identity)).base64EncodedString()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { desk.closePreview() } label: {
                    Label("收起", systemImage: "sidebar.right")
                }
                .keyboardShortcut(finding || bookmarks || marks ? nil : .cancelAction)
                .help("收起预览，返回双栏（Esc）")
                Text(entry.name).lineLimit(1).truncationMode(.middle).font(.headline).help(entry.path)
                Spacer()
                if ready && loading { ProgressView().controlSize(.small) }
                if let device {
                    Button {
                        let number = pages.index
                        desk.run("在电子纸上打开") {
                            try await device.open(entry, page: number)
                            desk.notice = "已在电子纸上打开第 \(number) 页"
                        }
                    } label: { Label("在电子纸打开", systemImage: "ipad") }.disabled(!ready || desk.busy)
                    Button { desk.save(entry) } label: {
                        Label("保存副本", systemImage: "square.and.arrow.down")
                    }.disabled(desk.busy || loading).help("从电子纸取回最新保存的 PDF，保留笔迹")
                } else {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                    } label: { Image(systemName: "folder") }.help("在访达中显示")
                    if desk.connected {
                        Button {
                            desk.accept([URL(fileURLWithPath: entry.path)], send: true)
                        } label: { Label("发送到电子纸", systemImage: "arrow.up.doc") }.disabled(desk.busy)
                    }
                }
            }
            .padding(.horizontal, 18).frame(height: 48)
            Divider()
            if ready, let failure {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text("刷新失败，仍显示上次读取的版本。").help(failure)
                    Spacer()
                    Button("重试") { reload += 1 }
                }.padding(.horizontal, 18).frame(height: 38)
                Divider()
            }
            if finding && ready {
                FindBar(pdf: pages.view, presented: $finding)
                Divider()
            }
            ZStack {
                PDFSurface(pdf: pages.view).opacity(ready ? 1 : 0)
                if !ready, let failure {
                    VStack(spacing: 12) {
                        Image(systemName: "doc.badge.ellipsis").font(.largeTitle)
                        Text(failure).multilineTextAlignment(.center)
                        Button("重新载入") { reload += 1 }
                    }.padding(25)
                } else if !ready { ProgressView("正在读取 PDF…") }
            }
            Divider()
            controls.disabled(!ready)
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: pages.view)) { _ in
            pages.update()
            if ready { UserDefaults.standard.set(pages.index, forKey: positionKey) }
        }
        .task(id: "\(desk.previewVersion)-\(reload)") { await load() }
        .onDisappear {
            pages.view.document?.cancelFindString()
            pages.view.document = nil
            ready = false
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if let outline = pages.view.document?.outlineRoot, outline.numberOfChildren > 0 {
                Button { bookmarks = true } label: { Image(systemName: "list.bullet") }
                    .keyboardShortcut("b").help("搜索 PDF 目录")
                    .popover(isPresented: $bookmarks, arrowEdge: .top) {
                        Bookmarks(root: outline) { node in
                            bookmarks = false
                            pages.follow(node)
                        }
                    }
            }
            Button { pages.view.goToPreviousPage(nil) } label: {
                Image(systemName: "chevron.left")
            }.disabled(pages.index <= 1).help("上一页")
            TextField("页码", text: $pages.jump).frame(width: 50)
                .multilineTextAlignment(.center).onSubmit { pages.go() }
            Text("/ \(String(pages.count))").monospacedDigit().foregroundStyle(.secondary)
            Button { pages.view.goToNextPage(nil) } label: {
                Image(systemName: "chevron.right")
            }.disabled(pages.index >= pages.count).help("下一页")
            Spacer()
            Button { finding.toggle() } label: { Image(systemName: "magnifyingglass") }
                .help("查找正文（⌘F）").keyboardShortcut("f")
            Button { marks = true } label: {
                HStack(spacing: 3) {
                    Image(systemName: "pencil.tip")
                    if pages.noteCount > 0 { Text("\(pages.noteCount)").monospacedDigit() }
                }
            }
            .help("查看全部批注页（⇧⌘B）").keyboardShortcut("b", modifiers: [.command, .shift])
            .popover(isPresented: $marks, arrowEdge: .top) {
                if let doc = pages.view.document {
                    MarkedPages(document: doc) { page in
                        marks = false
                        pages.view.go(to: page)
                    }
                }
            }
            Divider().frame(height: 16)
            Button { pages.view.zoomOut(nil) } label: { Image(systemName: "minus.magnifyingglass") }.help("缩小")
            Button { pages.view.autoScales = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("自动适应")
            Button { pages.view.zoomIn(nil) } label: { Image(systemName: "plus.magnifyingglass") }.help("放大")
        }
        .buttonStyle(.borderless).padding(.horizontal, 18).frame(height: 42)
    }

    private func load() async {
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            failure = nil
            let doc: PDFDocument?
            if let device {
                let data = try await device.preview(entry)
                try Task.checkCancellation()
                doc = PDFDocument(data: data)
            } else {
                let url = try await PreviewPolicy.localURL(for: entry)
                try Task.checkCancellation()
                doc = PDFDocument(url: url)
            }
            guard let doc, !doc.isLocked, doc.pageCount > 0 else {
                throw PaperError("PDF 受密码保护或无法预览。")
            }
            try Task.checkCancellation()
            let saved = ready ? pages.index : UserDefaults.standard.integer(forKey: positionKey)
            let zoom = ready && !pages.view.autoScales ? pages.view.scaleFactor : nil
            finding = false
            bookmarks = false
            marks = false
            ready = false
            pages.view.document = doc
            if let zoom { pages.view.scaleFactor = zoom }
            else { pages.view.autoScales = true }
            if saved > 1, let last = doc.page(at: min(saved, doc.pageCount) - 1) {
                pages.view.go(to: last)
            }
            pages.update()
            ready = true
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}
