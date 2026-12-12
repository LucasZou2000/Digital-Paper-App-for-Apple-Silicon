import Foundation

enum Shelf: String {
    case local = "本机", reader = "电子纸"
}

/// Selection belongs to a pane. Only an explicit open creates a PreviewTarget.
struct LibraryPane {
    let shelf: Shelf
    private(set) var entries: [PaperEntry] = []
    private(set) var files: [PaperEntry] = []
    private(set) var folder: String
    var selected: String?
    var query = "" { didSet { if oldValue != query { filter() } } }

    init(_ shelf: Shelf) {
        self.shelf = shelf
        folder = shelf == .reader ? "Document" : ""
    }

    var current: PaperEntry? {
        guard let selected else { return nil }
        return files.first { $0.id == selected }
    }

    mutating func replace(_ items: [PaperEntry], in path: String? = nil) {
        if let path {
            selected = nil
            folder = path
            query = ""
        }
        entries = items.sorted(by: PaperEntry.byName)
        filter()
    }

    mutating func move(to path: String) {
        selected = nil
        folder = path
        query = ""
        filter()
    }

    private mutating func filter() {
        let prefix = folder + "/"
        if shelf == .local && query.isEmpty { files = entries }
        else {
            files = entries.filter {
                if query.isEmpty { return $0.parent == folder }
                return (shelf == .local || $0.path.hasPrefix(prefix)) && $0.name.localizedStandardContains(query)
            }
        }
        if selected != nil && current == nil { selected = nil }
    }
}

struct PreviewTarget: Identifiable {
    let shelf: Shelf
    let file: PaperEntry
    var id: String { shelf.rawValue + "/" + file.id }
}
