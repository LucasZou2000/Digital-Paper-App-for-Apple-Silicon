import Foundation
import Darwin

/// Pin an existing filesystem object across a confirmation dialog or network wait.
/// A directory's contents change during a download, so only pin its identity.
struct DiskItem: Equatable, Sendable {
    let url: URL
    let isFolder: Bool
    private let volume: dev_t
    private let number: ino_t
    private let size: off_t
    private let modified: Int
    private let nanos: Int

    init(_ url: URL, folder: Bool) throws {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG),
              !folder || (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == false else {
            throw PaperError("「\(url.lastPathComponent)」不可用，或路径中存在替身、链接或文件包。")
        }
        self.url = url
        isFolder = folder
        volume = info.st_dev
        number = info.st_ino
        size = folder ? 0 : info.st_size
        modified = folder ? 0 : info.st_mtimespec.tv_sec
        nanos = folder ? 0 : info.st_mtimespec.tv_nsec
    }

    func check() throws {
        guard try DiskItem(url, folder: isFolder) == self else {
            throw PaperError("「\(url.lastPathComponent)」已发生变化，请刷新后重试。")
        }
    }

    func moveToTrash(using recycle: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) throws {
        guard url.path != "/", url.path != FileManager.default.homeDirectoryForCurrentUser.path else {
            throw PaperError("不能移除这个目录。")
        }
        try check()
        try recycle(url) // No permanent-delete fallback on unsupported volumes.
    }
}

/// A fixed, one-way snapshot. It has no access to sync manifests or upload APIs.
struct DeviceTree: Equatable, Sendable {
    let root: PaperEntry
    let entries: [PaperEntry]
    var files: [PaperEntry] { entries.filter { !$0.isFolder } }
    var byteCount: Int64? {
        var total: Int64 = 0
        for item in entries where !item.isFolder {
            guard let size = item.size, size >= 0, size <= Int64.max - total else { return nil }
            total += size
        }
        return total
    }

    init(_ selected: PaperEntry, index: [PaperEntry]) throws {
        guard selected.path.hasPrefix("Document/"), PaperEntry.validPath(selected.path),
              let item = index.first(where: { $0.path == selected.path }),
              item.id == selected.id, item.isFolder == selected.isFolder else {
            throw PaperError("电子纸上的项目已移动或更换，请刷新后重试。")
        }
        root = item
        let below = item.path + "/"
        let children = item.isFolder ? index.filter { $0.path.hasPrefix(below) } : []
        var paths = Set<String>(), folders = Set<String>(), ids = Set<String>()
        entries = [item] + children.sorted { $0.path < $1.path }
        for entry in entries {
            guard PaperEntry.validPath(entry.path), PaperEntry.validID(entry.id),
                  !entry.name.contains(":"), !entry.name.hasPrefix("."),
                  entry.isFolder || entry.name.lowercased().hasSuffix(".pdf"),
                  entry == item || folders.contains(entry.parent),
                  paths.insert(entry.path.lowercased()).inserted, ids.insert(entry.id).inserted else {
                throw PaperError("目录中有无法安全复制的项目「\(entry.path)」。请检查重名、隐藏项及非 PDF 文件。")
            }
            if entry.isFolder { folders.insert(entry.path) }
        }
    }

    typealias Progress = @Sendable (Int, Int, String) async -> Void

    struct Copy: Sendable {
        let url: URL
        let documents: [String: (url: URL, digest: String)]
        let folders: [String: DiskItem]
    }

    private func newName(in directory: URL) throws -> URL {
        let name = root.name as NSString
        var candidate = directory.appendingPathComponent(root.name)
        var info = stat()
        var n = 1
        while lstat(candidate.path, &info) == 0 {
            try Task.checkCancellation()
            n += 1
            let next = root.isFolder ? "\(root.name) (\(n))" : "\(name.deletingPathExtension) (\(n)).\(name.pathExtension)"
            candidate = directory.appendingPathComponent(next)
        }
        guard errno == ENOENT else { throw PaperError("无法检查本机目标，请选择其他文件夹。") }
        return candidate
    }

    func copy(into directory: DiskItem, read: @Sendable (PaperEntry) async throws -> Data,
              progress: Progress = { _, _, _ in }) async throws -> Copy {
        try directory.check()
        guard directory.isFolder else { throw PaperError("请选择本机文件夹。") }
        let output = try newName(in: directory.url)
        var folders = [root.parent: directory]
        var documents = [String: (url: URL, digest: String)]()
        let count = files.count
        for entry in entries {
            try Task.checkCancellation()
            guard let parent = folders[entry.parent] else { throw PaperError("电子纸目录不完整。") }
            let target = entry == root ? output : parent.url.appendingPathComponent(entry.name)
            func checkParents() throws {
                var path = entry.parent
                while let ancestor = folders[path] {
                    try ancestor.check()
                    path = (path as NSString).deletingLastPathComponent
                }
            }
            if entry.isFolder {
                try checkParents()
                guard mkdir(target.path, 0o700) == 0 else {
                    throw PaperError("无法创建「\(target.lastPathComponent)」，未合并或覆盖已有目录。")
                }
                folders[entry.path] = try DiskItem(target, folder: true)
            } else {
                await progress(documents.count + 1, count, entry.name)
                try Task.checkCancellation()
                let pdf = try await read(entry)
                try Task.checkCancellation()
                try Wire.validatePDF(pdf)
                try checkParents()
                try Wire.writeNewPDF(pdf, to: target)
                documents[entry.id] = (target, Wire.digest(pdf))
            }
        }
        return Copy(url: output, documents: documents, folders: folders)
    }

    func verifyBackup(_ copy: Copy, read: @Sendable (PaperEntry) async throws -> Data,
                      progress: Progress = { _, _, _ in }) async throws {
        let documents = files
        for (offset, entry) in documents.enumerated() {
            try Task.checkCancellation()
            await progress(offset + 1, documents.count, entry.name)
            guard let saved = copy.documents[entry.id],
                  try await Wire.digest(read(entry)) == saved.digest,
                  try Wire.fingerprint(saved.url).hash == saved.digest else {
                throw PaperError("「\(entry.name)」与删除备份不一致，已停止删除。请检查最新笔迹。")
            }
        }
        for folder in copy.folders.values { try folder.check() }
    }
}

enum RemovalBackups {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PaperDesk Backups/Deleted", isDirectory: true)
    }

    static func createBatch(under root: URL = RemovalBackups.directory) throws -> DiskItem {
        let fm = FileManager.default
        for folder in [root.deletingLastPathComponent(), root] {
            if mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw PaperError("无法创建删除备份目录。") }
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                throw PaperError("删除备份目录不是本机账户的私有目录，已停止操作。")
            }
        }
        let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let batch = root.appendingPathComponent("\(stamp) \(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: batch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return try DiskItem(batch, folder: true)
    }
}
