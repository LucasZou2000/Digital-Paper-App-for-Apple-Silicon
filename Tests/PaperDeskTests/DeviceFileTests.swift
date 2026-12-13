import SwiftUI
import Testing
@testable import PaperDesk

final class DeviceFileTests {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let folder = PaperEntry(id: "folder", path: "Document/教材", isFolder: true)
    private let file = PaperEntry(id: "one", path: "Document/教材/A.pdf", isFolder: false)
    private let pdf = Data("%PDF-1.7\nnotes\n%%EOF".utf8)
    private let edit = Data("%PDF-1.7\nlater\n%%EOF".utf8)

    init() throws { try fm.createDirectory(at: root, withIntermediateDirectories: false) }
    deinit { try? fm.removeItem(at: root) }

    @Test func downloadCreatesAnIndependentNumberedCopyAndNeverWritesSyncState() async throws {
        let tree = try DeviceTree(file, index: [folder, file])
        let target = try DiskItem(root, folder: true)
        let original = root.appendingPathComponent("A.pdf")
        try pdf.write(to: original)
        let incoming = edit
        let result = try await tree.copy(into: target, read: { _ in incoming })
        #expect(result.url.lastPathComponent == "A (2).pdf")
        #expect(try Data(contentsOf: result.url) == edit)
        #expect(try Data(contentsOf: original) == pdf)
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == ["A (2).pdf", "A.pdf"])
    }

    @Test func folderDownloadKeepsSubfoldersAndDoesNotMergeIntoExistingPaths() async throws {
        let sub = PaperEntry(id: "sub", path: "Document/教材/B", isFolder: true)
        let other = PaperEntry(id: "two", path: "Document/教材/B/A.pdf", isFolder: false)
        let tree = try DeviceTree(folder, index: [file, sub, other, folder])
        let out = root.appendingPathComponent("教材")
        try fm.createSymbolicLink(at: out, withDestinationURL: root)
        let first = pdf, second = edit
        let result = try await tree.copy(into: DiskItem(root, folder: true), read: { entry in
            entry.id == "one" ? first : second
        })
        #expect(result.url.lastPathComponent == "教材 (2)")
        #expect(try Data(contentsOf: result.url.appendingPathComponent("A.pdf")) == first)
        #expect(try Data(contentsOf: result.url.appendingPathComponent("B/A.pdf")) == second)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("A.pdf").path))
    }

    @Test func changesToEitherCopyInvalidateDeletionEvenWhenSizesMatch() async throws {
        let tree = try DeviceTree(folder, index: [file, folder])
        let first = pdf, second = edit
        let copy = try await tree.copy(into: DiskItem(root, folder: true), read: { _ in first })
        try await tree.verifyBackup(copy, read: { _ in first })
        await #expect(throws: PaperError.self) { try await tree.verifyBackup(copy, read: { _ in second }) }
        try second.write(to: copy.url.appendingPathComponent("A.pdf"))
        await #expect(throws: PaperError.self) { try await tree.verifyBackup(copy, read: { _ in first }) }
    }

    @Test func unsafeOrUnrelatedRemoteItemsCannotEnterTheReviewedTree() throws {
        let document = PaperEntry(id: "root", path: "Document", isFolder: true)
        #expect(throws: PaperError.self) { try DeviceTree(document, index: [document]) }
        let swapped = PaperEntry(id: "changed", path: file.path, isFolder: false)
        #expect(throws: PaperError.self) { try DeviceTree(self.file, index: [swapped]) }
        for name in ["../Escape.pdf", "missing/A.pdf", "other.txt", ".hidden.pdf", "a.PDF"] {
            let bad = PaperEntry(id: "b", path: folder.path + "/" + name, isFolder: false)
            #expect(throws: PaperError.self) { try DeviceTree(self.folder, index: [self.folder, self.file, bad]) }
        }
        let elsewhere = PaperEntry(id: "outside", path: "Document/教材2/A.pdf", isFolder: false)
        #expect(try DeviceTree(folder, index: [folder, elsewhere]).entries == [folder])
    }

    @Test func changingDestinationDuringReadAbortsWithoutFollowingALink() async throws {
        let dest = root.appendingPathComponent("Target", isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        let target = try DiskItem(dest, folder: true)
        let tree = try DeviceTree(file, index: [file])
        let original = root.appendingPathComponent("Original"), parent = root, bytes = pdf
        await #expect(throws: PaperError.self) {
            try await tree.copy(into: target, read: { _ in
                try FileManager.default.moveItem(at: dest, to: original)
                try FileManager.default.createSymbolicLink(at: dest, withDestinationURL: parent)
                return bytes
            })
        }
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("A.pdf").path))
    }

    @Test func deletionBackupBatchesArePrivateAndRejectRedirects() throws {
        let vault = root.appendingPathComponent("PaperDesk Backups", isDirectory: true)
        let deleted = vault.appendingPathComponent("Deleted", isDirectory: true)
        let a = try RemovalBackups.createBatch(under: deleted)
        let b = try RemovalBackups.createBatch(under: deleted)
        #expect(a.url != b.url)
        for folder in [vault, deleted, a.url, b.url] {
            let permissions = try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            #expect(permissions == 0o700)
        }
        let alias = vault.appendingPathComponent("Redirect")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        #expect(throws: PaperError.self) { try RemovalBackups.createBatch(under: alias) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: deleted.path)
        #expect(throws: PaperError.self) { try RemovalBackups.createBatch(under: deleted) }
    }

    @Test func trashUsesTheReviewedObjectAndHasNoPermanentDeleteFallback() throws {
        let url = root.appendingPathComponent("A.pdf")
        try pdf.write(to: url)
        let item = try DiskItem(url, folder: false)
        var submitted = [URL]()
        #expect(throws: CancellationError.self) {
            try item.moveToTrash { submitted.append($0); throw CancellationError() }
        }
        #expect(submitted == [url])
        #expect(try Data(contentsOf: url) == pdf)
        try edit.write(to: url, options: .atomic)
        #expect(throws: PaperError.self) { try item.moveToTrash { submitted.append($0) } }
        #expect(submitted == [url])
        #expect(try Data(contentsOf: url) == edit)
    }

    @MainActor @Test func rightToLeftDragIsTransferAndFinderFilesAreUploads() async throws {
        let desk = Desk()
        desk.attach(try fixtureReader(), serial: "test", entries: [folder, file])
        desk.showLocal(root, root: false)
        await desk.listing?.value
        let left = LibraryDrop(desk: desk, remote: false, rows: [:], listBounds: .zero, hovered: .constant(nil))
        let right = LibraryDrop(desk: desk, remote: true, rows: [:], listBounds: .zero, hovered: .constant(nil))
        #expect(left.receive([PaneDrag.reader(folder)], at: .zero))
        for _ in 0..<100 where desk.sheet == nil { try await Task.sleep(for: .milliseconds(15)) }
        #expect(desk.sheet == .receive(folder, root))
        #expect(desk.pending == nil && desk.link == nil)
        desk.sheet = nil
        #expect(right.receive([PaneDrag.local(root)], at: .zero))
        for _ in 0..<100 where desk.sheet == nil { try await Task.sleep(for: .milliseconds(15)) }
        #expect(desk.sheet == .transfer && desk.pending?.external == false)
        desk.sheet = nil
        desk.pending = nil
        #expect(right.receive([NSItemProvider(object: root as NSURL)], at: .zero))
        for _ in 0..<100 where desk.sheet == nil { try await Task.sleep(for: .milliseconds(15)) }
        #expect(desk.sheet == .transfer && desk.pending?.external == true)
        #expect(!desk.busy && desk.link == nil)
    }
}
