import SwiftUI
import UniformTypeIdentifiers
import Testing
@testable import PaperDesk

final class FolderTransferTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let pdf = Data("%PDF-1.7\ncontent\n%%EOF\n".utf8)

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func write(_ path: String, bytes: Data? = nil) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (bytes ?? pdf).write(to: url)
        return url
    }

    @Test func sendsRootAndNestedPathsWithoutFlatteningOrExportingBackups() throws {
        let folder = root.appendingPathComponent("CS + 数学", isDirectory: true)
        try write("CS + 数学/第一册/作业.PDF")
        try write("CS + 数学/第二册/作业.PDF")
        try write("CS + 数学/.git/secret.pdf")
        try write("CS + 数学/Private.app/Contents/Skip.pdf")
        try write("CS + 数学/PaperDesk Backups/old.pdf")
        try write("CS + 数学/notes.txt")
        try write("CS + 数学/incomplete.pdf", bytes: pdf + Data("unfinished".utf8))
        let separate = try write("额外.pdf")
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("cycle"), withDestinationURL: root)
        let plan = SendPlan([folder, separate, folder], to: "Document", existing: [])
        #expect(plan.hasFolders)
        #expect(Set(plan.uploads.map(\.relativePath)) == ["CS + 数学/第一册/作业.PDF", "CS + 数学/第二册/作业.PDF", "额外.pdf"])
        #expect(plan.uploads.count == 3)
        #expect(plan.items.filter { $0.skip == "清单重名" }.count == 2)
        #expect(plan.items.contains { $0.relativePath.hasSuffix("incomplete.pdf") && $0.skip != nil })
    }

    @Test func existingPathsMergeAndAFileBlockingADirectoryIsSkipped() throws {
        let folder = root.appendingPathComponent("course", isDirectory: true)
        try write("course/old.PDF")
        try write("course/More/Old.pdf")
        try write("course/Blocked/New.pdf")
        try write("Empty/notes.txt")
        let remote = [
            PaperEntry(id: "f", path: "Document/Course", isFolder: true),
            PaperEntry(id: "a", path: "Document/Course/OLD.pdf", isFolder: false),
            PaperEntry(id: "b", path: "Document/Course/Blocked", isFolder: false)
        ]
        let plan = SendPlan([folder, root.appendingPathComponent("Empty")], to: "Document", existing: remote)
        #expect(plan.uploads.map(\.relativePath) == ["Course/More/Old.pdf"])
        #expect(Set(plan.items.compactMap(\.skip)) == ["设备已有", "文件夹与文档同名", "没有可发送的 PDF"])
    }

    @Test func replacingAParentWithALinkInvalidatesEvenIdenticalBytes() async throws {
        let folder = root.appendingPathComponent("Book", isDirectory: true)
        let chapter = folder.appendingPathComponent("Chapters")
        try write("Book/Chapters/One.pdf")
        let item = try #require(SendPlan([folder], to: "Document", existing: []).uploads.first)
        #expect(try await item.reviewedBytes() == pdf)
        let moved = root.appendingPathComponent("Other")
        try FileManager.default.moveItem(at: chapter, to: moved)
        try FileManager.default.createSymbolicLink(at: chapter, withDestinationURL: moved)
        await #expect(throws: PaperError.self) { try await item.reviewedBytes() }
    }

    @Test func largePDFFingerprintChecksTheFirstAndLastBytesAcrossChunks() async throws {
        let body = Data("%PDF-1.7\n".utf8) + Data(repeating: 32, count: 2_097_140) + Data("%%EOF".utf8)
        let valid = try write("big.pdf", bytes: body)
        let invalid = try write("bad.pdf", bytes: body + Data("2 0 obj".utf8))
        let plan = SendPlan([valid, invalid], to: "Document", existing: [])
        #expect(plan.uploads.map(\.url) == [valid])
        #expect(try await plan.uploads.first?.reviewedBytes() == body)
    }

    @MainActor @Test func finderAndLocalDropsUseTheChosenTargetAndNeverStartSync() async throws {
        let desk = Desk()
        let reader = try fixtureReader()
        let folder = PaperEntry(id: "dest", path: "Document/课程", isFolder: true)
        desk.attach(reader, serial: "test", entries: [folder])
        let dir = root.appendingPathComponent("手动打开 A+B", isDirectory: true)
        let file = try write("手动打开 A+B/1.pdf")
        try write("Finder/课本.pdf")
        let external = root.appendingPathComponent("Finder", isDirectory: true)
        desk.showLocal(dir, root: false)
        await desk.listing?.value
        let drop = LibraryDrop(desk: desk, remote: true, rows: [folder.path: CGRect(x: 10, y: 90, width: 370, height: 40)],
                               listBounds: CGRect(x: 0, y: 100, width: 390, height: 420), hovered: .constant(nil))
        let point = CGPoint(x: 42, y: 110)
        #expect(drop.destination(at: CGPoint(x: 42, y: 95)) == "Document")
        #expect(drop.destination(at: CGPoint(x: 42, y: 300)) == "Document")
        let finder = NSItemProvider()
        finder.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { reply in
            reply(external.dataRepresentation, nil)
            return nil
        }
        let local = NSItemProvider()
        local.register(dir)
        #expect(local.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
        #expect(drop.receive([finder, local, NSItemProvider(object: file as NSURL)], at: point))
        for _ in 0..<100 where desk.pending == nil { try await Task.sleep(for: .milliseconds(15)) }
        #expect(desk.sheet == .transfer && desk.pending?.target == folder.path)
        #expect(desk.pending?.urls == [external, dir, file])
        #expect(desk.directory == dir && desk.remote == "Document")
        #expect(!desk.busy && desk.link == nil && desk.preview == nil)
        #expect(!desk.accept([dir], send: true))
        desk.sheet = nil
        desk.pending = nil
        #expect(desk.accept([dir], send: true))
        #expect(desk.pending?.target == "Document" && desk.pending?.urls == [dir])
        desk.sheet = nil
        desk.pending = nil
        desk.disconnect()
        #expect(!desk.accept([dir], send: true))
        #expect(desk.pending == nil)
    }
}
