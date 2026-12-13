import AppKit
import CoreText
import PDFKit
import Testing
@testable import PaperDesk

@MainActor private func sampleBook() throws -> PDFDocument {
    let data = NSMutableData()
    let sink = try #require(CGDataConsumer(data: data))
    var box = CGRect(x: 0, y: 0, width: 480, height: 700)
    let context = try #require(CGContext(consumer: sink, mediaBox: &box, nil))
    for text in ["PaperDesk First", "Another page", "Third PAPERDESK"] {
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 25, y: 600)
        let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 15)])
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        context.endPDFPage()
    }
    context.closePDF()
    return try #require(PDFDocument(data: data as Data))
}

@MainActor @Test func searchMovesBetweenPagesAndClearsStaleMatches() async throws {
    _ = NSApplication.shared
    let view = PaperView(frame: CGRect(x: 0, y: 0, width: 540, height: 720))
    let document = try sampleBook()
    view.document = document
    let finder = TextFinder()
    finder.find("Another", in: view)
    finder.clear()
    finder.find(" paperdesk ", in: view)
    for _ in 0..<200 where finder.searching { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!finder.searching)
    #expect(finder.count == 2)
    #expect(finder.position == 1)
    finder.move(by: -1)
    #expect(finder.position == 2)
    #expect(view.currentSelection?.pages.first === document.page(at: 2))
    finder.move(by: 1)
    #expect(view.currentSelection?.pages.first === document.page(at: 0))
    finder.find("absent", in: view)
    for _ in 0..<200 where finder.searching { try await Task.sleep(for: .milliseconds(20)) }
    #expect(finder.status == "未找到")
    finder.clear()
    #expect(!finder.started && finder.count == 0)
}

@MainActor @Test func zoomKeepsReadingPositionAndExplicitTurnsWorkWithSeveralVisiblePages() throws {
    _ = NSApplication.shared
    let view = PaperView(frame: CGRect(x: 0, y: 0, width: 540, height: 620))
    let book = try sampleBook()
    view.document = book
    view.scaleFactor = 2
    view.turn(1)
    view.contentView.scroll(to: CGPoint(x: 200, y: 1_900))
    view.reflectScrolledClipView(view.contentView)
    let before = view.documentVisibleRect
    let middle = try #require(book.page(at: 1))
    #expect(view.visiblePages == [middle])
    view.scaleFactor = 3
    let after = view.documentVisibleRect
    #expect(abs(after.midX - 8 - (before.midX - 8) * 1.5) < 2)
    #expect(abs(after.midY - 16 - (before.midY - 16) * 1.5) < 2)
    view.scaleFactor = 0.15
    #expect(view.visiblePages.count == 3)
    for (step, page) in [(-1, 0), (1, 1), (1, 2), (1, 2)] {
        view.turn(step)
        #expect(view.currentPage === book.page(at: page))
    }
    view.document = nil
    #expect(view.visiblePages.isEmpty)
    #expect(view.currentPage == nil)
}

@MainActor @Test func readingSurfaceSelectsWordsAndFollowsInternalLinks() throws {
    _ = NSApplication.shared
    let bounds = CGRect(x: 0, y: 0, width: 640, height: 480)
    let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    let view = PaperView(frame: bounds)
    window.contentView = view
    let book = try sampleBook()
    let first = try #require(book.page(at: 0))
    let last = try #require(book.page(at: 2))
    let link = PDFAnnotation(bounds: CGRect(x: 200, y: 500, width: 80, height: 40),
                             forType: .link, withProperties: nil)
    link.action = PDFActionGoTo(destination: PDFDestination(page: last, at: CGPoint(x: 0, y: 700)))
    first.addAnnotation(link)
    view.document = book
    view.scaleFactor = 1
    view.layoutSubtreeIfNeeded()
    let strip = try #require(view.documentView)
    func click(x: CGFloat, y: CGFloat, count: Int) throws {
        let p = CGPoint(x: strip.bounds.midX - 240 + x, y: 8 + 700 - y)
        let location = strip.convert(p, to: nil)
        let target = try #require(strip.hitTest(strip.convert(p, to: strip.superview)))
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                            clickCount: count, pressure: 1))
        }
        target.mouseDown(with: try event(.leftMouseDown))
        target.mouseUp(with: try event(.leftMouseUp))
    }
    try click(x: 40, y: 606, count: 2)
    #expect(view.currentSelection?.string == "PaperDesk")
    try click(x: 240, y: 520, count: 1)
    #expect(view.currentSelection == nil)
    #expect(view.currentPage === last)
}

@MainActor @Test func annotationIndexIgnoresNavigationLinks() async throws {
    _ = NSApplication.shared
    let document = try sampleBook()
    let area = CGRect(x: 0, y: 0, width: 20, height: 20)
    document.page(at: 0)?.addAnnotation(PDFAnnotation(bounds: area, forType: .link, withProperties: nil))
    let note = PDFAnnotation(bounds: area, forType: .text, withProperties: nil)
    note.contents = "Review the margin."
    document.page(at: 1)?.addAnnotation(note)
    document.page(at: 1)?.addAnnotation(PDFAnnotation(bounds: area, forType: .ink, withProperties: nil))
    let pages = try await MarkedPage.collect(document)
    #expect(pages.map(\.id) == [1])
    #expect(pages.first?.count == 2)
    #expect(pages.first?.inkCount == 1)
    #expect(pages.first?.excerpt == note.contents)
}
