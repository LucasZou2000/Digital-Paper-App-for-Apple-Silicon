#if PAPERDESK_WINDOW_TEST
import SwiftUI
import PDFKit

// Exercises the app's actual SwiftUI scene graph in its own process. No AX, Dock
// automation, Keychain access or physical device is needed.
@MainActor enum WindowTest {
    private static var started = false
    private static func visible(_ id: String) -> [NSWindow] {
        NSApp.windows.filter { $0.identifier?.rawValue == id && $0.isVisible && !$0.isMiniaturized }
    }

    private static func waitFor(_ label: String, _ predicate: () -> Bool) async {
        for _ in 0..<100 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        fail(label)
    }

    private static func fail(_ label: String) -> Never {
        FileHandle.standardError.write(Data("Window test failed: \(label)\n".utf8))
        exit(1)
    }

    private static func reopen() async {
        let handled = NSApp.delegate?.applicationShouldHandleReopen?(
            NSApp, hasVisibleWindows: !visible("presentation").isEmpty || !visible("library").isEmpty)
        guard handled == false else { fail("delegated to default handler") }
        await waitFor("restore exactly one library") { visible("library").count == 1 }
    }

    private static func surface(_ view: NSView?) -> PaperView? {
        if let pdf = view as? PaperView { return pdf }
        for child in view?.subviews ?? [] {
            if let pdf = surface(child) { return pdf }
        }
        return nil
    }

    private static func checkReading(_ desk: Desk, path: String) async {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        desk.showLocal(file.deletingLastPathComponent(), root: false, select: file.path)
        await desk.listing?.value
        func reader() -> PaperView? { surface(visible("library").first?.contentView) }
        await waitFor("PDF view") { reader()?.currentPage != nil }
        guard let pdf = reader(), let doc = pdf.document, doc.pageCount >= 3 else { fail("need a multi-page PDF") }
        let index = doc.pageCount / 2
        guard let page = doc.page(at: index) else { fail("need a middle page") }
        pdf.go(to: page)
        await waitFor("go to middle of book") { pdf.currentPage === page }
        for _ in 0..<3 {
            visible("library")[0].close()
            await waitFor("close book") { visible("library").isEmpty }
            await reopen()
            await waitFor("restore the page after reopen") {
                guard let view = reader(), let page = view.currentPage else { return false }
                return view.document?.index(for: page) == index && view.visiblePages.contains(page)
            }
        }
        guard desk.preview?.file.path == file.path else { fail("selected book") }
        print("PASS: reopened \(doc.pageCount)-page book on page \(index+1) three times")
    }

    static func start(_ desk: Desk, _ action: OpenWindowAction) {
        guard !started else { return }
        started = true
        Task { @MainActor in
            await waitFor("initial library") { visible("library").count == 1 }
            if let path = ProcessInfo.processInfo.environment["PAPERDESK_TEST_PDF"] {
                await checkReading(desk, path: path)
            }
            weak var oldReader = surface(visible("library").first?.contentView)
            weak var oldDocument = oldReader?.document
            desk.closePreview()
            await waitFor("release the preview") { surface(visible("library").first?.contentView) == nil }
            await waitFor("release the view and its PDF") { oldReader == nil && oldDocument == nil }
            desk.device.move(to: "Document/Books")
            desk.device.query = "A4"
            for _ in 0..<3 {
                visible("library")[0].close()
                await waitFor("close") { visible("library").isEmpty }
                await reopen()
            }
            let library = visible("library")[0]
            library.miniaturize(nil)
            await waitFor("minimize") { library.isMiniaturized }
            await reopen()
            guard visible("library")[0] === library else { fail("lost minimized window") }
            action(id: "presentation")
            await waitFor("presentation") { visible("presentation").count == 1 }
            library.close()
            await waitFor("only presentation") { visible("library").isEmpty }
            await reopen()
            await reopen()
            guard visible("presentation").count == 1, visible("library").count == 1,
                  desk.preview == nil, desk.remote == "Document/Books", desk.device.query == "A4" else {
                fail("lost session or duplicated a window")
            }
            print("PASS: close/reopen ×3, minimize, presentation, repeated reopen and library state")
            exit(0)
        }
    }
}
#endif
