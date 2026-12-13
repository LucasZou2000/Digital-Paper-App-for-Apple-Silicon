import Foundation
import Testing
@testable import PaperDesk

private actor SimulatedPaper {
    var data: Data
    init(_ bytes: Data) { data = bytes }

    func edit(_ bytes: Data) { data = bytes }

    func replace(_ bytes: Data, was digest: String) throws {
        guard Wire.digest(data) == digest else { throw PaperError("stale") }
        data = bytes
    }

    nonisolated var peer: SyncPeer {
        SyncPeer(read: { _ in await self.data }, create: { data, path in
            await self.edit(data)
            return PaperEntry(id: "doc", path: path, isFolder: false)
        }, replace: { data, entry, hash in
            try await self.replace(data, was: hash)
            return entry
        })
    }
}

final class LinkedSyncTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let folder = PaperEntry(id: "dir", path: "Document/Books", isFolder: true)
    private let note = PaperEntry(id: "doc", path: "Document/Books/笔记.pdf", isFolder: false, size: 20, modified: "same")
    private let original = Data("%PDF-1.7\nfirst\n%%EOF".utf8)
    private let mac = Data("%PDF-1.7\nlocal\n%%EOF".utf8)
    private let ink = Data("%PDF-1.7\nnotes\n%%EOF".utf8)
    private var file: URL { root.appendingPathComponent("笔记.pdf") }
    private var scope: FolderSync { FolderSync(local: root, remote: folder.path, deviceID: "DPT") }
    private var index: [PaperEntry] { [folder, note] }
    private let link: FolderLink

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        link = try FolderLink(local: root, remote: folder.path, entries: [folder])
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func backups() throws -> [Data] {
        try FileManager.default.subpathsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("PaperDesk Backups/") && $0.hasSuffix(".pdf") }
            .map { try Data(contentsOf: root.appendingPathComponent($0)) }
    }

    @discardableResult
    private func run(_ paper: SimulatedPaper, _ decision: (SyncConflict, SyncConflict.Choice)? = nil) async throws -> LinkedReport {
        try await scope.reconcile(link: link, entries: index, peer: paper.peer, resolution: decision)
    }

    @Test func oneSideChangesEvenWithSameMetadataAndNoPropagatedDeletion() async throws {
        let paper = SimulatedPaper(original)
        #expect(try await run(paper).changes.downloaded == 1)
        #expect(try Data(contentsOf: file) == original)
        await paper.edit(ink)
        #expect(try await run(paper).changes.downloaded == 1)
        #expect(try Data(contentsOf: file) == ink)
        #expect(try backups() == [original])
        try mac.write(to: file)
        #expect(try await run(paper).changes.uploaded == 1)
        #expect(await paper.data == mac)
        #expect(try Set(backups()) == [original, ink])
        #expect(try await run(paper).changes.unchanged == 1)
        try FileManager.default.removeItem(at: file)
        #expect(try await run(paper).changes.downloaded == 1)
        #expect(try Data(contentsOf: file) == mac)
        let restored = try await scope.reconcile(link: link, entries: [folder], peer: paper.peer)
        #expect(restored.changes.uploaded == 1)
        #expect(try backups().count == 2)
    }

    @Test func bothChangedAndStaleAnswersNeverOverwriteEitherSide() async throws {
        let paper = SimulatedPaper(original)
        try original.write(to: file)
        try await run(paper)
        try mac.write(to: file)
        await paper.edit(ink)
        let pending = try await run(paper)
        let conflict = try #require(pending.conflicts.first)
        #expect(conflict.reason == .both)
        #expect(try await run(paper).conflicts.count == 1)
        #expect(try backups().isEmpty)
        #expect(await paper.data == ink)
        #expect(try Data(contentsOf: file) == mac)
        await paper.edit(original)
        await #expect(throws: PaperError.self) { try await self.run(paper, (conflict, .mac)) }
        #expect(await paper.data == original)
        await paper.edit(ink)
        try original.write(to: file)
        await #expect(throws: PaperError.self) { try await self.run(paper, (conflict, .reader)) }
        #expect(try Data(contentsOf: file) == original)
        #expect(try backups().isEmpty)
        try mac.write(to: file)
        #expect(try await run(paper, (conflict, .reader)).changes.downloaded == 1)
        #expect(try Data(contentsOf: file) == ink)
        #expect(try backups() == [mac])
        #expect(try await run(paper).conflicts.isEmpty)
    }

    @Test func firstCollisionAndKeepBothAreExplicit() async throws {
        let paper = SimulatedPaper(ink)
        try original.write(to: file)
        let first = try await run(paper)
        let conflict = try #require(first.conflicts.first)
        #expect(conflict.reason == .first)
        try await run(paper, (conflict, .keepBoth))
        #expect(try Data(contentsOf: file) == original)
        #expect(await paper.data == ink)
        #expect(try await run(paper).conflicts.isEmpty)
        #expect(try backups() == [ink])
        try mac.write(to: file)
        let second = try await run(paper)
        let changed = try #require(second.conflicts.first)
        #expect(changed.reason == .separate)
        #expect(try await run(paper, (changed, .mac)).changes.uploaded == 1)
        #expect(await paper.data == mac)
        #expect(try await run(paper).changes.unchanged == 1)
    }

    @Test func replacedDocumentOrFolderIsNotTrustedByPath() async throws {
        let paper = SimulatedPaper(original)
        try await run(paper)
        await paper.edit(ink)
        let replacement = PaperEntry(id: "other", path: note.path, isFolder: false)
        let report = try await scope.reconcile(link: link, entries: [folder, replacement], peer: paper.peer)
        #expect(report.conflicts.first?.reason == .replaced)
        #expect(try Data(contentsOf: file) == original)
        let newFolder = PaperEntry(id: "new", path: folder.path, isFolder: true)
        #expect(throws: PaperError.self) { try self.link.validate([newFolder]) }
        #expect(throws: PaperError.self) { try self.link.validate([]) }
        let moved = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        #expect(throws: PaperError.self) { try self.link.validate(self.index) }
    }

    @Test func backupFailureBlocksReplacement() async throws {
        let paper = SimulatedPaper(original)
        try await run(paper)
        try Data().write(to: root.appendingPathComponent("PaperDesk Backups"))
        try mac.write(to: file)
        await #expect(throws: (any Error).self) { try await self.run(paper) }
        #expect(await paper.data == original)
        #expect(try Data(contentsOf: file) == mac)
    }
}
