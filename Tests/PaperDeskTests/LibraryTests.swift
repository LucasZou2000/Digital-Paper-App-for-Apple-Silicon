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

@MainActor @Test func localRefreshKeepsTheSelectedPDFUntilRemoval() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let file = root.appendingPathComponent("book.pdf")
    try Data().write(to: file)
    let desk = Desk()
    desk.showLocal(root.appendingPathComponent("no-such-folder"), root: false)
    desk.showLocal(root, root: false)
    await desk.listing?.value
    #expect(desk.error == nil)
    #expect(desk.files.first?.id == file.path)
    desk.selected = file.path
    desk.refresh()
    await desk.listing?.value
    #expect(desk.current?.name == file.lastPathComponent)
    try fm.removeItem(at: file)
    desk.refresh()
    await desk.listing?.value
    #expect(desk.current == nil)
    #expect(desk.selected == nil)
}

@MainActor @Test func aliasedRootKeepsSelectionAndParentBoundary() async throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let actual = temp.appendingPathComponent("Library", isDirectory: true)
    let alias = temp.appendingPathComponent("Shortcut", isDirectory: true)
    let nested = actual.appendingPathComponent("Notes", isDirectory: true)
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }
    try fm.createSymbolicLink(at: alias, withDestinationURL: actual)
    let url = alias.appendingPathComponent("Example.pdf")
    try Data().write(to: url)
    let desk = Desk()
    desk.localRoot = alias
    desk.showLocal(alias, root: false, select: url.path)
    await desk.listing?.value
    #expect(desk.current?.path == url.path)
    desk.enter(try #require(desk.files.first { $0.isFolder }))
    await desk.listing?.value
    #expect(desk.canGoUp)
    desk.goUp()
    await desk.listing?.value
    #expect(desk.directory?.path == alias.path)
    #expect(!desk.canGoUp)
}

@MainActor @Test func navigationKeepsOnlyVisibleSelectionsAndRestoresEachShelf() {
    let desk = Desk()
    let first = PaperEntry(id: "1", path: "Document/第 2 课.pdf", isFolder: false)
    let last = PaperEntry(id: "2", path: "Document/第 10 课.pdf", isFolder: false)
    let folder = PaperEntry(id: "3", path: "Document/A", isFolder: true)
    let inside = PaperEntry(id: "4", path: "Document/A/第 2 课.pdf", isFolder: false)
    let mac = PaperEntry(id: "5", path: "/books/Foo.pdf", isFolder: false)
    desk.localFiles = [mac]
    desk.query = "foo"
    desk.selected = mac.id
    desk.replaceIndex([last, inside, first, folder])
    desk.shelf = .reader
    #expect(desk.files == [folder, first, last])
    desk.selected = first.id
    desk.query = "2 课"
    #expect(Set(desk.files) == [first, inside])
    #expect(desk.current == first)
    desk.shelf = .local
    #expect(desk.current == mac)
    #expect(desk.query == "foo")
    desk.shelf = .reader
    #expect(desk.current == first)
    #expect(desk.query == "2 课")
    desk.enter(folder)
    #expect(desk.query.isEmpty && desk.selected == nil)
    #expect(desk.files == [inside])
    desk.selected = inside.id
    desk.goUp()
    #expect(desk.current == nil)
    desk.selected = first.id
    desk.query = "10"
    #expect(desk.files == [last])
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

@Test func sendReadsExactlyTheBytesReviewedEvenWithSameSizeEdits() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let url = root.appendingPathComponent("Notes.pdf")
    let bytes = Data("%PDF-1.7\nfirst\n%%EOF\n".utf8)
    try bytes.write(to: url)
    let plan = SendPlan([url], to: "Document", existing: [])
    let item = try #require(plan.uploads.first)
    let snapshot = try await item.reviewedBytes()
    try Data("%PDF-1.7\nlater\n%%EOF\n".utf8).write(to: url)
    #expect(snapshot == bytes)
    await #expect(throws: PaperError.self) { try await item.reviewedBytes() }
    let other = root.appendingPathComponent("Source.pdf")
    try bytes.write(to: other)
    try fm.removeItem(at: url)
    try fm.createSymbolicLink(at: url, withDestinationURL: other)
    await #expect(throws: PaperError.self) { try await item.reviewedBytes() }
    try (bytes + Data("2 0 obj\nink".utf8)).write(to: other)
    #expect(SendPlan([other], to: "Document", existing: []).uploads.isEmpty)
}
