import Foundation
import Testing
@testable import PaperDesk

final class FolderSyncTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var local: URL { root.appendingPathComponent("Library") }
    private var sync: FolderSync { FolderSync(local: local, remote: "Document/Books", deviceID: "A") }
    private let page = Data("%PDF-1.7\nfirst\n%%EOF".utf8)
    private let ink = Data("%PDF-1.7\nwith ink\n%%EOF".utf8)

    init() throws {
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func entry(_ path: String, stamp: String? = "one") -> PaperEntry {
        PaperEntry(id: path, path: "Document/Books/" + path, isFolder: false, size: nil, modified: stamp)
    }

    private func pull(_ actions: [SyncAction], bytes: Data) async throws {
        try await sync.run(actions, download: { _ in bytes }, upload: { _, _ in
            Issue.record("Unexpected upload")
        }, progress: { _, _ in })
    }

    private func copies() throws -> [URL] {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: local.path)
        return paths.filter { $0.hasPrefix("PaperDesk Backups/") && $0.hasSuffix(".pdf") }
            .map { local.appendingPathComponent($0) }
    }

    @Test func nestedUploadOnlyAndSubsetDownload() async throws {
        let dir = local.appendingPathComponent("Math")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let book = dir.appendingPathComponent("矩阵 + 空间.PDF")
        for url in [book, dir.appendingPathComponent(".skip.pdf"), dir.appendingPathComponent("abc.txt")] {
            try page.write(to: url)
        }
        let documents = [entry("New/Reader.pdf"), entry(".private.pdf"), entry("PaperDesk Backups/B.pdf")]
        let plan = try sync.plan(entries: documents)
        #expect(plan.map(\.kind) == [.upload, .download])
        #expect(plan.map(\.localPath) == ["Math/矩阵 + 空间.PDF", nil])
        #expect(plan.map(\.readerPath) == [nil, "New/Reader.pdf"])
        try await pull(plan.filter { $0.kind == .download }, bytes: ink)
        let rest = try sync.plan(entries: documents)
        #expect(rest.map(\.kind) == [.upload])
        let expected = page
        try await sync.run(rest, download: { _ in throw CancellationError() }, upload: { source, target in
            #expect(source == expected)
            #expect(target == "Document/Books/Math/矩阵 + 空间.PDF")
        }, progress: { index, _ in #expect(index == 1) })
    }

    @Test func changedLocalAndDeviceAreBothPreserved() async throws {
        let path = "Notes.pdf"
        let dest = local.appendingPathComponent(path)
        let list = [entry(path)]
        try await pull(sync.plan(entries: list), bytes: page)
        #expect(try sync.plan(entries: list).isEmpty)
        let localChanges = Data("%PDF-1.7\nMac\n%%EOF".utf8)
        try localChanges.write(to: dest)
        let changed = try sync.plan(entries: list)
        #expect(changed.map(\.kind) == [.conflict])
        try await pull(changed, bytes: page)
        let later = [entry(path, stamp: "two")]
        let newInk = try sync.plan(entries: later)
        #expect(newInk.map(\.kind) == [.backup])
        try await pull(newInk, bytes: ink)
        #expect(try Data(contentsOf: dest) == localChanges)
        #expect(try Set(copies().map { try Data(contentsOf: $0) }) == [page, ink])
        #expect(try sync.plan(entries: later).isEmpty)
        let other = FolderSync(local: local, remote: sync.remote, deviceID: "B")
        #expect(try other.plan(entries: later).map(\.kind) == [.conflict])
    }

    @Test func explicitPullRechecksInkWithIdenticalSizeAndTimestamp() async throws {
        var backup = sync
        backup.onlyBackup = true
        let edited = Data("%PDF-1.7\nnotes\n%%EOF".utf8)
        #expect(edited.count == page.count)
        let entries = [PaperEntry(id: "book", path: "Document/Books/Sub/Notes.pdf", isFolder: false,
                                  size: Int64(page.count), modified: "unchanged")]
        try await pull(sync.plan(entries: entries), bytes: page)
        #expect(try sync.plan(entries: entries).isEmpty)
        // A local-only path would be illegal to upload. Pull should never inspect it.
        try page.write(to: local.appendingPathComponent("local:only.pdf"))
        for i in 0..<2 {
            let actions = try backup.plan(entries: entries)
            #expect(actions.map(\.kind) == [.backup])
            let report = try await backup.run(actions, download: { _ in edited }, upload: { _, _ in
                Issue.record("Pull may not upload anything")
            }, progress: { _, _ in })
            #expect(report.saved == 1 - i)
            #expect(report.unchanged == i)
        }
        #expect(try copies().count == 1)
        #expect(try Data(contentsOf: local.appendingPathComponent("Sub/Notes.pdf")) == page)
        #expect(try Data(contentsOf: #require(copies().first)) == edited)
        let stale = try backup.plan(entries: entries)
        await #expect(throws: (any Error).self) { try await pull(stale, bytes: page) }
    }

    @Test func missingTimestampAndConflictsDoNotDuplicateBackups() async throws {
        try page.write(to: local.appendingPathComponent("Test.pdf"))
        let unstamped = [entry("test.pdf", stamp: nil)]
        let first = try sync.plan(entries: unstamped)
        #expect(first.map(\.kind) == [.conflict])
        #expect(first.first?.localPath == "Test.pdf")
        #expect(first.first?.readerPath == "test.pdf")
        try await pull(first, bytes: page)
        #expect(try copies().isEmpty)
        for _ in 1...2 {
            let actions = try sync.plan(entries: unstamped)
            #expect(actions.map(\.kind) == [.backup])
            try await pull(actions, bytes: ink)
        }
        #expect(try copies().count == 1)
        #expect(try Data(contentsOf: local.appendingPathComponent("Test.pdf")) == page)
    }

    @Test func summaryDistinguishesNewBackupsFromIdenticalCopies() async throws {
        try page.write(to: local.appendingPathComponent("A.pdf"))
        try ink.write(to: local.appendingPathComponent("B.pdf"))
        let actions = try sync.plan(entries: [entry("A.pdf"), entry("B.pdf"), entry("C.pdf")])
        let bytes = ink
        let report = try await sync.run(actions, download: { _ in bytes }, upload: { _, _ in
            Issue.record("Unexpected upload")
        }, progress: { _, _ in })
        #expect(report.saved == 1)
        #expect(report.unchanged == 1)
        #expect(report.downloaded == 1)
        #expect(report.uploaded == 0)
        let batch = try #require(report.backupFolder)
        #expect(try Data(contentsOf: batch.appendingPathComponent("A.pdf")) == ink)
        #expect(try Data(contentsOf: local.appendingPathComponent("A.pdf")) == page)
    }

    @Test func rejectTraversalLinksAndInterveningWrites() async throws {
        #expect(throws: (any Error).self) { try sync.plan(entries: [entry("../escape.pdf")]) }
        let list = [entry("New/File.pdf")]
        let plan = try sync.plan(entries: list)
        let link = local.appendingPathComponent("New")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        #expect(throws: (any Error).self) { try sync.plan(entries: list) }
        await #expect(throws: (any Error).self) { try await pull(plan, bytes: ink) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("File.pdf").path))
        let another = try sync.plan(entries: [entry("Late.pdf")])
        let late = local.appendingPathComponent("Late.pdf")
        try page.write(to: late)
        await #expect(throws: (any Error).self) { try await pull(another, bytes: ink) }
        #expect(try Data(contentsOf: late) == page)
    }

    @Test func neverDownloadIntoAnExistingApplicationPackage() throws {
        let bundle = local.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) {
            try sync.plan(entries: [entry("Example.app/Contents/Book.pdf")])
        }
    }

    @Test func refuseStaleUploadsAndIncompleteReplies() async throws {
        let path = local.appendingPathComponent("Changed.pdf")
        try page.write(to: path)
        let actions = try sync.plan(entries: [])
        try ink.write(to: path)
        await #expect(throws: (any Error).self) { try await pull(actions, bytes: page) }
        let incoming = try sync.plan(entries: [entry("Invalid.pdf")]).filter { $0.kind == .download }
        await #expect(throws: (any Error).self) {
            try await pull(incoming, bytes: Data("%PDF-1.7".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: local.appendingPathComponent("Invalid.pdf").path))
    }

    @Test func cancellationKeepsOnlyCompletedCheckpoints() async throws {
        let entries = [entry("A.pdf"), entry("B.pdf")]
        let actions = try sync.plan(entries: entries)
        let reader = sync
        let bytes = page
        let transfer = Task {
            try await reader.run(actions, download: { _ in bytes }, upload: { _, _ in },
                                 progress: { _, _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { try await transfer.value }
        #expect(try sync.plan(entries: entries).map(\.relativePath) == ["B.pdf"])
    }
}
