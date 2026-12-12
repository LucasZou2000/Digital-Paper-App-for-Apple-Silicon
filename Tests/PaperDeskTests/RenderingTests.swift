import SwiftUI
import Testing
import PDFKit
@testable import PaperDesk

// Optional local check. Only the file specified by the developer is processed.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PAPERDESK_TEST_PDF"] != nil))
@MainActor func renderLibrary() async throws {
    let env = ProcessInfo.processInfo.environment
    let file = URL(fileURLWithPath: try #require(env["PAPERDESK_TEST_PDF"]))
    let parent = file.deletingLastPathComponent()
    let doc = try #require(PDFDocument(url: file))
    try #require(doc.pageCount > 0)
    let app = NSApplication.shared
    let icon = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("dist/PaperDesk.app/Contents/Resources/PaperDesk.icns")
    if let image = NSImage(contentsOf: icon) { app.applicationIconImage = image }
    let desk = Desk()
    desk.localRoot = parent
    desk.showLocal(parent, root: false)
    await desk.listing?.value
    try #require(desk.local.files.contains { $0.path == file.path })
    guard let folder = env["PAPERDESK_RENDER_DIR"] else { return }
    let view = NSHostingView(rootView: LibraryView().environmentObject(desk)
        .background(Color(nsColor: .windowBackgroundColor)))
    let bounds = NSRect(x: 0, y: 0, width: 1130, height: 740)
    let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = view
    view.frame = bounds
    for name in ["library", "selection", "reading"] {
        if name == "selection" {
            desk.attach(try fixtureReader(), serial: "render", entries: [
                PaperEntry(id: "math", path: "Document/数学", isFolder: true),
                PaperEntry(id: "sample", path: "Document/笔记与题解.pdf", isFolder: false, size: 4_560_201),
                PaperEntry(id: "big", path: "Document/参考手册.pdf", isFolder: false, size: 312_000_000)
            ])
            desk.local.selected = file.path
            desk.device.selected = "sample"
        }
        if name == "reading" { desk.open(try #require(desk.local.current), on: .local) }
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        view.layoutSubtreeIfNeeded()
        if name != "reading" {
            #expect(desk.preview == nil)
            #expect(surface(view) == nil)
        }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1130, pixelsHigh: 740,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        try bytes.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
    // PDFView presents tiled layers which may not appear in off-screen bitmaps.
    // Verify its live document and layout separately from PDFKit page rasterization.
    func surface(_ node: NSView) -> PDFView? {
        if let pdf = node as? PDFView { return pdf }
        for child in node.subviews {
            if let found = surface(child) { return found }
        }
        return nil
    }
    let pdf = try #require(surface(view))
    #expect(pdf.document?.pageCount == doc.pageCount)
    #expect(pdf.currentPage != nil)
    #expect(pdf.visiblePages.count > 0)
    #expect(pdf.bounds.width > 0 && pdf.scaleFactor > 0)
    if let last = pdf.document?.page(at: doc.pageCount - 1) {
        pdf.go(to: last)
        for _ in 0..<30 {
            if pdf.visiblePages.contains(last) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        print("Final navigation", pdf.visiblePages.compactMap { pdf.document?.index(for: $0) })
        #expect(pdf.visiblePages.contains(last))
        let before = pdf.document
        desk.refresh(.local)
        await desk.listing?.value
        for _ in 0..<60 where pdf.document === before {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(surface(view) === pdf)
        #expect(pdf.document !== before)
        let refreshed = try #require(pdf.document?.page(at: doc.pageCount - 1))
        for _ in 0..<60 where pdf.currentPage !== refreshed || !pdf.visiblePages.contains(refreshed) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(pdf.currentPage === refreshed)
        #expect(pdf.visiblePages.contains(refreshed))
        print("Page indices after refresh", pdf.visiblePages.compactMap { pdf.document?.index(for: $0) })
    }
    if let root = doc.outlineRoot, root.numberOfChildren > 0 {
        let rows = Bookmark.collect(root)
        #expect(rows.count >= root.numberOfChildren)
        print("Indexed \(rows.count) bookmarks")
    }
    for i in Set([0, doc.pageCount / 2, doc.pageCount - 1]) {
        let page = try #require(doc.page(at: i))
        let preview = page.thumbnail(of: NSSize(width: 595, height: 842), for: .cropBox)
        #expect(preview.isValid)
        let image = try #require(preview.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: image))
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        try bytes.write(to: URL(fileURLWithPath: folder).appendingPathComponent("page-\(i+1).png"))
    }
    let marked = try await MarkedPage.collect(doc)
    print("Indexed \(marked.count) pages with annotations")
    if let term = env["PAPERDESK_TEST_FIND"] {
        let finder = TextFinder()
        finder.find(term, in: pdf)
        for _ in 0..<600 where finder.searching { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!finder.searching)
        #expect(finder.count > 0)
        print("Document search returned \(finder.count) matches")
        finder.clear()
    }
    print("PDFKit rendered \(doc.pageCount)-page document, \(desk.local.files.count) library entries")

    // Replace only a disposable copy. The last good document must stay on
    // screen until a complete replacement is available.
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sandbox) }
    let copy = sandbox.appendingPathComponent("Reading + notes 01.pdf")
    try fm.copyItem(at: file, to: copy)
    desk.showLocal(sandbox, root: false, select: copy.path)
    await desk.listing?.value
    try #require(desk.local.current?.path == copy.path)
    for _ in 0..<60 where surface(view) === pdf || surface(view)?.currentPage == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    let copyView = try #require(surface(view))
    let good = try #require(copyView.document)
    #expect(copyView !== pdf)
    try Data("incomplete".utf8).write(to: copy, options: .atomic)
    window.appearance = NSAppearance(named: .darkAqua)
    window.setContentSize(NSSize(width: 830, height: 550))
    desk.refresh(.local)
    await desk.listing?.value
    try await Task.sleep(for: .milliseconds(500))
    #expect(surface(view) === copyView)
    #expect(copyView.document === good)
    #expect(copyView.currentPage != nil)
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let preview = try #require(bitmap.representation(using: .png, properties: [:]))
    try preview.write(to: URL(fileURLWithPath: folder).appendingPathComponent("failed-refresh.png"))
    try fm.removeItem(at: copy)
    try fm.copyItem(at: file, to: copy)
    desk.refresh(.local)
    await desk.listing?.value
    for _ in 0..<60 where copyView.document === good || copyView.currentPage == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(copyView.document !== good)
    #expect(copyView.document?.pageCount == doc.pageCount)
    #expect(copyView.currentPage != nil)
    desk.closePreview()
    for _ in 0..<30 where surface(view) != nil { try await Task.sleep(for: .milliseconds(50)) }
    #expect(surface(view) == nil)
    #expect(desk.local.current?.path == copy.path)
    #expect(desk.device.current?.id == "sample")
}

// Read-only planning benchmark for an opt-in local tree. No upload closure is invoked.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PAPERDESK_TEST_TREE"] != nil))
func planLibrary() throws {
    let path = try #require(ProcessInfo.processInfo.environment["PAPERDESK_TEST_TREE"])
    let local = URL(fileURLWithPath: path, isDirectory: true)
    let plan = FolderSync(local: local, remote: "Document/Check", deviceID: "dry-run")
    let actions = try plan.plan(entries: [])
    #expect(!actions.isEmpty)
    #expect(actions.allSatisfy { $0.kind == .upload })
    #expect(Set(actions.map(\.relativePath)).count == actions.count)
    print("Prepared \(actions.count) distinct paths without transferring any files")
}
