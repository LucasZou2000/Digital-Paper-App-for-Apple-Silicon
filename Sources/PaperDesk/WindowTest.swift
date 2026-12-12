#if PAPERDESK_WINDOW_TEST
import SwiftUI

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

    static func start(_ desk: Desk, _ action: OpenWindowAction) {
        guard !started else { return }
        started = true
        Task { @MainActor in
            await waitFor("initial library") { visible("library").count == 1 }
            desk.shelf = .reader
            desk.remote = "Document/Books"
            desk.query = "A4"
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
                  desk.shelf == .reader, desk.remote == "Document/Books", desk.query == "A4" else {
                fail("lost session or duplicated a window")
            }
            print("PASS: close/reopen ×3, minimize, presentation, repeated reopen and library state")
            exit(0)
        }
    }
}
#endif
