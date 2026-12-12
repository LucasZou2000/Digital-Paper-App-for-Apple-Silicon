import Testing
import Foundation
@testable import PaperDesk

@MainActor @Test func refreshRestoresFilteredSelectionAndFetchesInkAgain() {
    let desk = Desk()
    let folder = PaperEntry(id: "a", path: "Document/Books", isFolder: true)
    let pdf = PaperEntry(id: "b", path: "Document/Books/notes.pdf", isFolder: false)
    let other = PaperEntry(id: "b", path: "Document/elsewhere.pdf", isFolder: false)
    desk.shelf = .reader
    desk.replaceIndex([folder, pdf])
    desk.enter(folder)
    desk.query = "notes"
    desk.selected = pdf.id
    let previous = desk.previewVersion
    desk.replaceIndex([folder, pdf])
    #expect(desk.current == pdf)
    #expect(desk.query == "notes")
    #expect(desk.previewVersion > previous)
    desk.replaceIndex([folder, other])
    #expect(desk.selected == nil)
    desk.replaceIndex([])
    #expect(desk.remote == "Document")
}

@MainActor @Test func localRefreshKeepsTheSelectedPDFUntilRemoval() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("book.pdf")
    try Data().write(to: file)
    let desk = Desk()
    #expect(desk.showLocal(root, root: false))
    desk.selected = try #require(desk.files.first).id
    desk.refresh()
    #expect(desk.current?.name == file.lastPathComponent)
    try fm.removeItem(at: file)
    desk.refresh()
    #expect(desk.current == nil)
    #expect(desk.selected == nil)
}

@Test func sendPlanExplainsDuplicatesAndIgnoresEmptyFilesAndLinks() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let book = root.appendingPathComponent("课本.pdf")
    let note = root.appendingPathComponent("Notes.PDF")
    let empty = root.appendingPathComponent("Empty.pdf")
    let link = root.appendingPathComponent("Link.pdf")
    for url in [book, note] { try Data("%PDF-1.7\nsample\n%%EOF".utf8).write(to: url) }
    try Data().write(to: empty)
    try fm.createSymbolicLink(at: link, withDestinationURL: book)
    let existing = [PaperEntry(id: "n", path: "Document/notes.pdf", isFolder: false)]
    let files = [book, note, book, empty, link]
    let plan = SendPlan(files, to: "Document", existing: existing)
    #expect(plan.uploads.map(\.url) == [book])
    #expect(plan.items.compactMap(\.skip) == ["设备已有", "清单重名", "文件不可用", "文件不可用"])
    #expect(SendPlan(files, to: "Document/Notes", existing: existing).uploads.count == 2)
}
