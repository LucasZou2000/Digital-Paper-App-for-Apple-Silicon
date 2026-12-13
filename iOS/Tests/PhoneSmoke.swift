import Foundation
import PDFKit
import UIKit

/// Run against a freshly started Integration/reader.py only. Neither the
/// signing account nor any real reader credentials participate in this test.
@main @MainActor struct PhoneSmoke {
    static func ready(_ session: MobileSession) async throws {
        let limit = ContinuousClock.now + .seconds(45)
        while session.busy {
            if ContinuousClock.now > limit { throw PaperError("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .error(let message) = session.prompt { throw PaperError(message) }
    }

    static func check(_ condition: Bool, _ reason: String) throws {
        guard condition else { throw PaperError("Check failed: " + reason) }
    }

    static func main() async throws {
        let fm = FileManager.default
        let id = UUID().uuidString
        let root = fm.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let defaults = UserDefaults(suiteName: id)!
        defer { try? fm.removeItem(at: root); defaults.removePersistentDomain(forName: id) }
        let store = IdentityStore(root: root.appendingPathComponent("Identity"))
        let session = MobileSession(defaults: defaults, store: store)
        session.host = "127.0.0.1"
        let reg = Registration(try ReaderAddress(session.host))
        try check(try await reg.serialNumber() == "MOCK-DPT-001", "loopback device")
        session.connect()
        try await ready(session)
        try check(session.awaitingPIN && !session.connected, "pair flow")
        session.cancelPairing()
        try await ready(session)
        try check(!session.awaitingPIN && !session.connected, "pair cancel")
        session.connect()
        try await ready(session)
        session.pair("1234")
        try await ready(session)
        try check(session.connected && !session.awaitingPIN, "connected")
        let folders = session.contents(of: nil, matching: "Note")
        guard let folder = folders.first, let sample = session.contents(of: folder, matching: "").first,
              sample.name == "sample.pdf" else { throw PaperError("Missing fixture") }
        session.path = [folder]
        try check(session.export == nil && session.contents(of: folder, matching: "none").isEmpty, "navigation only")
        session.download(sample)
        try await ready(session)
        guard let scratch = session.export?.url else { throw PaperError("Download failed") }
        let raw = try Data(contentsOf: scratch)
        session.export = nil
        try check(!fm.fileExists(atPath: scratch.path), "picker cleanup")
        guard let doc = PDFDocument(data: raw), let page = doc.page(at: 0) else { throw PaperError("PDF") }
        for offset in [0, 80] {
            let ink = PDFAnnotation(bounds: CGRect(x: 20, y: 200 + offset, width: 90, height: 48),
                                    forType: .ink, withProperties: nil)
            let stroke = UIBezierPath()
            stroke.move(to: CGPoint(x: 2, y: 2))
            stroke.addLine(to: CGPoint(x: 72, y: 32))
            ink.add(stroke)
            page.addAnnotation(ink)
        }
        guard let bytes = doc.dataRepresentation() else { throw PaperError("Annotations") }
        let file = root.appendingPathComponent("sample.pdf")
        try bytes.write(to: file)
        session.importPDF(file, in: folder)
        try await ready(session)
        guard case .upload(let draft) = session.prompt else { throw PaperError("No draft") }
        try check(draft.name == "sample (2).pdf", "collision name")
        session.prompt = nil
        await session.refresh()
        try check(session.contents(of: folder, matching: "").count == 1, "cancel before writing")
        try fm.removeItem(at: draft.body.url)
        session.upload(draft)
        while session.busy { try await Task.sleep(for: .milliseconds(20)) }
        guard case .error = session.prompt else { throw PaperError("Missing upload body should stop") }
        session.prompt = nil
        await session.refresh()
        try check(session.contents(of: folder, matching: "").count == 1, "no empty remote record")
        let other = root.appendingPathComponent("手写 + 测试.pdf")
        try bytes.write(to: other)
        session.importPDF(other, in: folder)
        try await ready(session)
        guard case .upload(let upload) = session.prompt else { throw PaperError("No upload") }
        session.prompt = nil
        try raw.write(to: other, options: .atomic)
        session.upload(upload)
        try await ready(session)
        guard let saved = session.contents(of: folder, matching: "手写").first else { throw PaperError("Missing upload") }
        session.download(saved)
        try await ready(session)
        guard let output = session.export?.url else { throw PaperError("Missing export") }
        let result = try Data(contentsOf: output)
        try check(result == bytes, "unchanged PDF bytes")
        let opened = PDFDocument(data: result)?.page(at: 0)
        try check(opened?.annotations.filter { $0.type == "Ink" }.count == 2, "two Ink annotations")
        try check(opened?.string?.contains("PaperDesk") == true, "body")
        session.export = nil
        session.upload(upload)
        while session.busy { try await Task.sleep(for: .milliseconds(20)) }
        guard case .error = session.prompt else { throw PaperError("Repeated upload should stop") }
        session.prompt = nil
        session.disconnect()
        let next = MobileSession(defaults: defaults, store: store)
        next.reconnectOnce()
        try await ready(next)
        try check(next.connected && next.entries.count == 3 && next.host == session.host, "saved reconnect")
        next.download(sample)
        try await ready(next)
        try check(try Data(contentsOf: next.export!.url) == raw, "original retained")
        next.disconnect()
        print("PASS: phone pairing, cancel, reconnect, browse/search, Files staging, duplicate protection, upload/readback, original bytes and 2 Ink annotations")
    }
}
