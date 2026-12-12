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
    let view = PDFView(frame: CGRect(x: 0, y: 0, width: 540, height: 720))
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
    #expect(pages.first?.excerpt == note.contents)
}
