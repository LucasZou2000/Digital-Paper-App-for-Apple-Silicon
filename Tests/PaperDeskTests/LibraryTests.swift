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
