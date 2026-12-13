import Combine
import PDFKit
import SwiftUI

// PDFKit performs the search incrementally. Only retain a bounded set of results.
@MainActor final class TextFinder: ObservableObject {
    private var subscriptions = Set<AnyCancellable>()
    private weak var view: PaperView?
    private weak var document: PDFDocument?
    private var matches = [PDFSelection]()
    private let limit = 500
    @Published private(set) var count = 0
    @Published private(set) var position = 0
    @Published private(set) var searching = false
    @Published private(set) var started = false
    var status: String {
        if !started { return "回车查找" }
        if count == 0 { return searching ? "正在搜索…" : "未找到" }
        return "\(position) / \(count)" + (count == limit ? "+" : "")
    }

    func find(_ text: String, in view: PaperView) {
        clear()
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let document = view.document else { return }
        self.view = view
        self.document = document
        started = true
        searching = true
        let events = NotificationCenter.default
        events.publisher(for: .PDFDocumentDidFindMatch, object: document)
            .compactMap { $0.userInfo?[PDFDocumentFoundSelectionKey] as? PDFSelection }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.didMatchString($0) }
            .store(in: &subscriptions)
        events.publisher(for: .PDFDocumentDidEndFind, object: document)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.searching = false }
            .store(in: &subscriptions)
        document.beginFindString(query, withOptions: .caseInsensitive)
    }

    private func didMatchString(_ result: PDFSelection) {
        guard searching, result.pages.first?.document === document, count < limit else { return }
        matches.append(result)
        count = matches.count
        if count == 1 { move(by: 1) }
        if count == limit { stop() }
    }

    func move(by step: Int) {
        guard !matches.isEmpty, view?.document === document else { return }
        let index = (position - 1 + step + count) % count
        position = index + 1
        view?.setCurrentSelection(matches[index])
        view?.go(to: matches[index])
    }

    private func stop() {
        searching = false
        subscriptions.removeAll()
        document?.cancelFindString()
    }

    func clear() {
        stop()
        if view?.document === document { view?.setCurrentSelection(nil) }
        view = nil
        document = nil
        matches.removeAll()
        started = false
        position = 0
        count = 0
    }
}

struct FindBar: View {
    let pdf: PaperView
    @Binding var presented: Bool
    @StateObject private var finder = TextFinder()
    @ViewState private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("查找 PDF 正文", text: $text)
                .textFieldStyle(.plain).focused($focused)
                .onSubmit { submit() }
                .onChange(of: text) { finder.clear() }
            if finder.searching { ProgressView().controlSize(.small) }
            Text(finder.status).foregroundStyle(.secondary).monospacedDigit()
                .help("最多显示前 500 处。扫描件和手写笔迹需要文字层才能检索。")
            Button { finder.move(by: -1) } label: { Image(systemName: "chevron.up") }
                .help("上一处").keyboardShortcut("g", modifiers: [.command, .shift]).disabled(finder.count == 0)
            Button { submit() } label: { Image(systemName: "chevron.down") }
                .help("下一处").keyboardShortcut("g").disabled(text.isEmpty)
            Button("完成") { presented = false }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18).frame(height: 40)
        .onAppear { focused = true }
        .onDisappear { finder.clear() }
    }

    private func submit() {
        if finder.count > 0 { finder.move(by: 1) }
        else if !finder.searching { finder.find(text, in: pdf) }
    }
}

struct MarkedPage: Identifiable {
    let id: Int
    let count: Int
    let inkCount: Int
    let excerpt: String

    static func notes(on page: PDFPage) -> [PDFAnnotation] {
        page.annotations.filter { $0.type != "Link" && $0.type != "Popup" && $0.type != "Widget" }
    }

    // Scan on demand, yielding between batches so long manuals stay responsive.
    @MainActor static func collect(_ document: PDFDocument) async throws -> [MarkedPage] {
        var result = [MarkedPage]()
        for index in 0..<document.pageCount {
            if index.isMultiple(of: 12) {
                await Task.yield()
                try Task.checkCancellation()
            }
            guard let page = document.page(at: index) else { continue }
            let marks = notes(on: page)
            guard !marks.isEmpty else { continue }
            let excerpt = marks.compactMap(\.contents).first { !$0.isEmpty }
            result.append(MarkedPage(id: index, count: marks.count,
                                     inkCount: marks.filter { $0.type == "Ink" }.count,
                                     excerpt: String((excerpt ?? "标记或笔迹").prefix(100))))
        }
        return result
    }
}

struct MarkedPages: View {
    let document: PDFDocument
    let select: (PDFPage) -> Void
    @ViewState private var rows: [MarkedPage]?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("批注页", systemImage: "pencil.tip").font(.headline)
                if let rows {
                    Spacer()
                    let ink = rows.reduce(0) { $0 + $1.inkCount }
                    Text("独立笔迹批注 \(ink) 条").font(.callout).foregroundStyle(.secondary)
                        .help("按 PDF 的 Ink 批注计数，一条批注可能包含多笔。已合入页面的笔迹无法单独计数。")
                }
            }
            if let rows {
                if rows.isEmpty {
                    Text("没有找到 PDF 批注。若刚写完，请先在电子纸上保存，再按 ⌘R 刷新。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding()
                } else {
                    List(rows) { row in
                        Button {
                            if let page = document.page(at: row.id) { select(page) }
                        } label: {
                            HStack {
                                Text("第 \(row.id + 1) 页").fontWeight(.medium)
                                Text(row.excerpt).lineLimit(1).foregroundStyle(.secondary)
                                Spacer()
                                Text(row.inkCount > 0 ? "\(row.count) 条 · 笔迹 \(row.inkCount)" : "\(row.count) 条")
                                    .font(.caption).foregroundStyle(.secondary).fixedSize()
                            }.padding(.vertical, 4).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }.listStyle(.plain)
                }
            } else { ProgressView("正在查找批注…").padding() }
        }
        .padding(14).frame(width: 350, height: rows?.isEmpty == false ? 330 : 155)
        .task { rows = try? await MarkedPage.collect(document) }
    }
}
