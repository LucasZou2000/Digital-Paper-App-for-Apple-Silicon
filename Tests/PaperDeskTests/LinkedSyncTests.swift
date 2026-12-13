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
        SyncPeer(read: { _ in await self.data }, create: { data, path, source in
            try source.validate()
            await self.edit(data)
            return PaperEntry(id: "doc", path: path, isFolder: false)
        }, replace: { data, entry, hash, source in
            try source.validate()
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

    @Test func anAnswerFromAnEarlierLinkCannotOverwriteANewPair() async throws {
        try mac.write(to: file)
        let paper = SimulatedPaper(ink)
        let conflict = try #require(try await run(paper).conflicts.first)
        let newLink = try FolderLink(local: root, remote: folder.path, entries: index)
        await #expect(throws: PaperError.self) {
            try await self.scope.reconcile(link: newLink, entries: self.index, peer: paper.peer,
                                           resolution: (conflict, .mac))
        }
        #expect(await paper.data == ink)
        #expect(try backups().isEmpty)
    }

    @Test func aPenEditDuringTheBackupCannotReplaceTheLocalDocumentWithOldBytes() async throws {
        try mac.write(to: file)
        let paper = SimulatedPaper(original)
        let conflict = try #require(try await run(paper).conflicts.first)
        var peer = paper.peer
        let latest = ink
        peer.read = { _ in
            let result = await paper.data
            await paper.edit(latest)
            return result
        }
        await #expect(throws: PaperError.self) {
            try await self.scope.reconcile(link: self.link, entries: self.index, peer: peer,
                                           resolution: (conflict, .reader))
        }
        #expect(try Data(contentsOf: file) == mac)
        #expect(await paper.data == ink)
        #expect(try await run(paper).conflicts.count == 1)
    }

    @Test func aLocalEditDuringNetworkChecksCannotOverwriteTheReader() async throws {
        let paper = SimulatedPaper(ink)
        try mac.write(to: file)
        let pending = try #require(try await run(paper).conflicts.first)
        var peer = paper.peer
        let target = file, edited = original
        let replace = peer.replace
        peer.replace = { bytes, entry, digest, source in
            try edited.write(to: target, options: .atomic)
            return try await replace(bytes, entry, digest, source)
        }
        await #expect(throws: PaperError.self) {
            try await self.scope.reconcile(link: self.link, entries: self.index, peer: peer,
                                           resolution: (pending, .mac))
        }
        #expect(await paper.data == ink)
        #expect(try Data(contentsOf: file) == edited)
        #expect(try backups() == [ink])
    }

    @Test func stopPreventsANewWriteButLetsAnExistingWriteFinish() async throws {
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await Reader.finishWrite { _ = Issue.record("Started a cancelled write") }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let active = Task {
            try await Reader.finishWrite {
                started.continuation.yield()
                for await _ in release.stream { break }
                try Task.checkCancellation()
                return true
            }
        }
        for await _ in started.stream { break }
        active.cancel()
        release.continuation.finish()
        started.continuation.finish()
        #expect(try await active.value)
    }

    @Test func newCopiesArePrivateAndIncompleteWritesNeverBecomePDFs() throws {
        let large = Data("%PDF-1.7\n".utf8) + Data(repeating: 42, count: 2_500_000) + Data("\n%%EOF".utf8)
        try Wire.writeNewPDF(large, to: file)
        #expect(try Wire.fingerprint(file).hash == Wire.digest(large))
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(throws: PaperError.self) { try Wire.writeNewPDF(self.mac, to: self.file) }
        #expect(throws: CancellationError.self) {
            try Wire.withStagedPDF(self.ink, beside: self.file) { _ in throw CancellationError() }
        }
        #expect(try Data(contentsOf: file) == large)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [file.lastPathComponent])
    }

    @Test func olderLinkRemainsReadableButAnotherVolumeIsNotTrusted() throws {
        let data = try JSONEncoder().encode(link)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "volumeID")
        let older = try JSONDecoder().decode(FolderLink.self, from: JSONSerialization.data(withJSONObject: json))
        try older.validate(index)
        json["volumeID"] = "another-volume"
        let changed = try JSONDecoder().decode(FolderLink.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(throws: PaperError.self) { try changed.validateLocal() }
    }
}
