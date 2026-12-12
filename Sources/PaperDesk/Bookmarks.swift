import SwiftUI
import PDFKit

struct Bookmark: Identifiable {
    let id: Int
    let title: String
    let depth: Int
    let node: PDFOutline

    static func collect(_ root: PDFOutline) -> [Bookmark] {
        var rows = [Bookmark]()
        var seen = Set<ObjectIdentifier>()
        func walk(_ parent: PDFOutline, depth: Int) {
            guard depth < 24, seen.insert(ObjectIdentifier(parent)).inserted else { return }
            for i in 0..<parent.numberOfChildren {
                guard rows.count < 20_000 else { return }
                guard let child = parent.child(at: i) else { continue }
                rows.append(Bookmark(id: rows.count, title: child.label ?? "未命名书签", depth: depth, node: child))
                walk(child, depth: depth + 1)
            }
        }
        walk(root, depth: 0)
        return rows
    }
}

struct Bookmarks: View {
    let root: PDFOutline
    let select: (PDFOutline) -> Void
    @ViewState private var rows = [Bookmark]()
    @ViewState private var search = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 10) {
            TextField("搜索 PDF 目录", text: $search).textFieldStyle(.roundedBorder).focused($focused)
            List(search.isEmpty ? rows : rows.filter { $0.title.localizedStandardContains(search) }) { item in
                Button { select(item.node) } label: {
                    HStack {
                        Text(item.title).fontWeight(item.depth == 0 ? .semibold : .regular).lineLimit(2)
                        Spacer()
                        if let label = item.node.destination?.page?.label {
                            Text(label).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3).padding(.leading, search.isEmpty ? CGFloat(min(4, item.depth)) * 12 : 0)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.listStyle(.plain)
        }
        .padding(12).frame(width: 380, height: 395)
        .onAppear { rows = Bookmark.collect(root); focused = true }
    }
}
