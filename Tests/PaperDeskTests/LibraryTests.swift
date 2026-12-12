import Testing
import Foundation
@testable import PaperDesk

func fixtureReader() throws -> Reader {
    Reader(try ReaderAddress("127.0.0.1"), identity: PaperIdentity(clientID: "fixture", privateKey: Data(), certificate: Data()))
}

@MainActor @Test func refreshRestoresFilteredSelectionAndFetchesInkAgain() throws {
    let desk = Desk()
    let folder = PaperEntry(id: "a", path: "Document/Books", isFolder: true)
    let pdf = PaperEntry(id: "b", path: "Document/Books/notes.pdf", isFolder: false)
    let other = PaperEntry(id: "b", path: "Document/elsewhere.pdf", isFolder: false)
    desk.attach(try fixtureReader(), serial: "mock", entries: [folder, pdf])
    desk.open(folder, on: .reader)
    desk.device.query = "notes"
    desk.device.selected = pdf.id
    #expect(desk.preview == nil)
    desk.open(pdf, on: .reader)
    let previous = desk.previewVersion
    desk.replaceIndex([folder, pdf])
    #expect(desk.device.current == pdf)
    #expect(desk.device.query == "notes")
    #expect(desk.previewVersion > previous)
    desk.replaceIndex([folder, other])
    #expect(desk.device.selected == nil)
    desk.replaceIndex([])
    #expect(desk.remote == "Document")
    #expect(desk.preview == nil)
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
    #expect(desk.local.files.first?.id == file.path)
    desk.local.selected = file.path
    desk.refresh(.local)
    await desk.listing?.value
    #expect(desk.local.current?.name == file.lastPathComponent)
    try fm.removeItem(at: file)
    desk.refresh(.local)
    await desk.listing?.value
    #expect(desk.local.current == nil)
    #expect(desk.local.selected == nil)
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
    #expect(desk.local.current?.path == url.path)
    desk.open(try #require(desk.local.files.first { $0.isFolder }), on: .local)
    await desk.listing?.value
    #expect(desk.canGoUp(.local))
    desk.goUp(.local)
    await desk.listing?.value
    #expect(desk.directory?.path == alias.path)
    #expect(!desk.canGoUp(.local))
}

@MainActor @Test func navigationKeepsOnlyVisibleSelectionsAndRestoresEachShelf() {
    let desk = Desk()
    let first = PaperEntry(id: "1", path: "Document/第 2 课.pdf", isFolder: false)
    let last = PaperEntry(id: "2", path: "Document/第 10 课.pdf", isFolder: false)
    let folder = PaperEntry(id: "3", path: "Document/A", isFolder: true)
    let inside = PaperEntry(id: "4", path: "Document/A/第 2 课.pdf", isFolder: false)
    let mac = PaperEntry(id: "5", path: "/books/Foo.pdf", isFolder: false)
    desk.local.replace([mac])
    desk.local.query = "foo"
    desk.local.selected = mac.id
    desk.replaceIndex([last, inside, first, folder])
    #expect(desk.device.files == [folder, first, last])
    desk.device.selected = first.id
    desk.device.query = "2 课"
    #expect(Set(desk.device.files) == [first, inside])
    #expect(desk.device.current == first)
    #expect(desk.local.current == mac)
    #expect(desk.local.query == "foo")
    #expect(desk.preview == nil)
    desk.open(folder, on: .reader)
    #expect(desk.remote == "Document") // A filtered-out row is no longer actionable.
    desk.device.query = ""
    desk.open(folder, on: .reader)
    #expect(desk.device.query.isEmpty && desk.device.selected == nil)
    #expect(desk.device.files == [inside])
    desk.device.selected = inside.id
    desk.goUp(.reader)
    #expect(desk.device.current == nil)
    desk.device.selected = first.id
    desk.device.query = "10"
    #expect(desk.device.files == [last])
    #expect(desk.device.selected == nil)
    #expect(desk.local.current == mac)
}

@MainActor @Test func previewIsExplicitAndIndependentOfSelection() {
    let desk = Desk()
    let a = PaperEntry(id: "a", path: "/books/One.pdf", isFolder: false)
    let b = PaperEntry(id: "b", path: "/books/Two.pdf", isFolder: false)
    let big = PaperEntry(id: "big", path: "/books/Large.pdf", isFolder: false, size: 300_000_001)
    desk.local.replace([b, a, big])
    desk.local.selected = a.id
    #expect(desk.preview == nil)
    desk.open(a, on: .local)
    desk.local.selected = b.id
    #expect(desk.preview?.file == a)
    desk.open(big, on: .local)
    #expect(desk.error == PreviewPolicy.tooLarge.message)
    #expect(desk.preview?.file == a)
    desk.open(b, on: .local)
    #expect(desk.preview?.file == b)
    desk.closePreview()
    #expect(desk.local.current == b)
    #expect(desk.preview == nil)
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
