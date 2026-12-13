import Foundation

struct SyncAction: Identifiable, Sendable {
    enum Kind: Sendable { case upload, download, backup, conflict }
    let kind: Kind
    let relativePath: String
    var id: String { relativePath }
    var localPath: String? { localHash == nil ? nil : relativePath }
    var readerPath: String? { entry.map { String($0.path.dropFirst(scope.remote.count + 1)) } }

    let entry: PaperEntry?
    let localHash: String?
    let scope: FolderSync
}

struct SyncReport: Sendable {
    var uploaded = 0
    var downloaded = 0
    var saved = 0
    var unchanged = 0
    var backupFolder: URL?

    var summary: String {
        "已发送 \(uploaded) · 取回 \(downloaded) · 新备份 \(saved) · 保持原样 \(unchanged)"
    }
}

/// Manual preview and transfer stay additive. Linked folders use a separate baseline.
struct FolderSync: Sendable, Equatable {
    let local: URL
    let remote: String
    let deviceID: String
    var onlyBackup = false

    private static let backups = "PaperDesk Backups"

    // A changed local hash also needs attention, even with an unchanged reader stamp.
    private struct Stamp: Codable, Equatable {
        let id: String
        let modified: String?
        let size: Int64?
        let localHash: String
        let remoteHash: String
        let backup: String?

        func matches(_ entry: PaperEntry) -> Bool {
            guard let date = modified, !date.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            return date == entry.modified && size == entry.size && id == entry.id
        }
    }

    private struct SyncError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private var manifest: String {
        let key = Wire.digest(Data((deviceID + "\0" + remote).utf8))
        return ".paperdesk-\(key).json"
    }

    func plan(entries: [PaperEntry], verifyAll: Bool = false) throws -> [SyncAction] {
        let previous = try loadManifest(ignorePrevious: verifyAll)
        var files: [String: String] = [:]
        var documents: [String: PaperEntry] = [:]
        let prefix = remote + "/"
        var needed = Set<String>()
        for entry in entries where entry.path.hasPrefix(prefix) && !entry.isFolder {
            try Task.checkCancellation()
            let path = String(entry.path.dropFirst(prefix.count))
            let key = path.lowercased()
            guard key.hasSuffix(".pdf") else { continue }
            try validate(path)
            let parts = key.components(separatedBy: "/")
            if parts.contains(where: { $0.hasPrefix(".") || $0 == Self.backups.lowercased() }) { continue }
            guard documents.updateValue(entry, forKey: key) == nil else {
                throw SyncError("设备中有同名文件：\(path)")
            }
            if onlyBackup {
                var parent = ""
                for part in parts {
                    parent += part
                    needed.insert(parent)
                    parent += "/"
                }
            }
        }

        func scan(_ url: URL, _ parent: String) throws {
            for child in try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isPackageKey], options: [.skipsHiddenFiles]
            ) {
                try Task.checkCancellation()
                let name = child.lastPathComponent
                if name.lowercased() == Self.backups.lowercased() { continue }
                let path = parent + name
                if onlyBackup && !needed.contains(path.lowercased()) { continue }
                switch try itemType(child) {
                case .typeDirectory:
                    if try child.resourceValues(forKeys: [.isPackageKey]).isPackage != true {
                        try scan(child, path + "/")
                    }
                case .typeRegular where name.lowercased().hasSuffix(".pdf"):
                    try validate(path)
                    guard files.updateValue(path, forKey: path.lowercased()) == nil else {
                        throw SyncError("本地有仅大小写不同的同名文件：\(path)")
                    }
                default: continue // Never follow symbolic links.
                }
            }
        }
        try scan(local, "")

        if !onlyBackup {
            for entry in entries where entry.isFolder && entry.path.hasPrefix(prefix) {
                let path = String(entry.path.dropFirst(prefix.count))
                guard files[path.lowercased()] == nil else { throw SyncError("设备上存在同名文件夹：\(path)") }
            }
        }

        var actions: [SyncAction] = []
        for key in Set(files.keys).union(documents.keys).sorted() {
            try Task.checkCancellation()
            let entry = documents[key]
            if onlyBackup && entry == nil { continue }
            guard let relative = files[key] ?? entry.map({ String($0.path.dropFirst(prefix.count)) }) else { continue }
            let file = try child(relative)
            let digest = try files[key].map { _ in try fileHash(file) }
            let kind: SyncAction.Kind
            if let entry {
                if digest == nil {
                    guard try itemType(file) == nil else { throw SyncError("目标已存在：\(relative)") }
                    kind = .download
                } else if let old = previous[key], old.localHash == digest {
                    // A manual pull must also catch ink edits with unchanged size and date.
                    if !onlyBackup, old.matches(entry), try isPreserved(old) { continue }
                    kind = .backup
                } else {
                    kind = .conflict
                }
            } else {
                kind = .upload
            }
            actions.append(SyncAction(kind: kind, relativePath: relative, entry: entry,
                                      localHash: digest, scope: self))
        }
        return actions
    }

    /// The upload callback must also reject names created on the device since planning.
    @discardableResult
    func run(_ actions: [SyncAction],
             download: @Sendable (PaperEntry) async throws -> Data,
             upload: @Sendable (Data, String) async throws -> Void,
             progress: @Sendable (Int, String) async -> Void) async throws -> SyncReport {
        var report = SyncReport()
        var stamps = try loadManifest()
        let date = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let batch = "\(Self.backups)/\(date) \(UUID().uuidString.prefix(8))"
        for (index, action) in actions.enumerated() {
            try Task.checkCancellation()
            guard action.scope == self else { throw SyncError("同步目录已改变，请重新预览。") }
            let path = action.relativePath
            let key = path.lowercased()
            if let entry = action.entry {
                let pdf = try await download(entry)
                try Task.checkCancellation()
                try Wire.validatePDF(pdf)
                let digest = Wire.digest(pdf)
                let file = try child(path, createParents: true)
                var backup: String?
                if let original = action.localHash {
                    guard try fileHash(file) == original else { throw SyncError("本地文件有变化，请重新预览：\(path)") }
                    if original != digest {
                        if let old = stamps[key], old.remoteHash == digest, old.backup != nil, try isPreserved(old) {
                            report.unchanged += 1
                            backup = old.backup
                        } else {
                            let version = batch + "/" + path
                            try Wire.writeNewPDF(pdf, to: child(version, createParents: true))
                            report.saved += 1
                            report.backupFolder = local.appendingPathComponent(batch, isDirectory: true)
                            backup = version
                        }
                    } else {
                        report.unchanged += 1
                    }
                } else {
                    try Wire.writeNewPDF(pdf, to: file)
                    report.downloaded += 1
                }
                let stamp = Stamp(id: entry.id, modified: entry.modified, size: entry.size,
                                  localHash: action.localHash ?? digest, remoteHash: digest, backup: backup)
                // A repeat pull with identical ink should not rewrite a cloud manifest.
                if stamps[key] != stamp {
                    stamps[key] = stamp
                    try JSONEncoder().encode(stamps).write(to: child(manifest), options: .atomic)
                }
            } else {
                let file = try child(path)
                guard let checksum = action.localHash else { throw SyncError("同步计划无效，请重新预览。") }
                let bytes = try Wire.readLocal(file, matching: checksum)
                try await upload(bytes, remote + "/" + path)
                report.uploaded += 1
            }
            await progress(index + 1, path)
        }
        return report
    }

    private func isPreserved(_ stamp: Stamp) throws -> Bool {
        guard let copy = stamp.backup else { return stamp.remoteHash == stamp.localHash }
        guard copy.hasPrefix(Self.backups + "/") else { return false }
        let url = try child(copy)
        guard try itemType(url) == .typeRegular else { return false }
        return try fileHash(url) == stamp.remoteHash
    }

    private func loadManifest(ignorePrevious: Bool = false) throws -> [String: Stamp] {
        try validate(remote)
        guard remote.components(separatedBy: "/").first == "Document", !deviceID.isEmpty,
              local.isFileURL, try itemType(local) == .typeDirectory else {
            throw SyncError("请选择有效的本地文件夹和设备目录。")
        }
        if ignorePrevious { return [:] }
        let file = try child(manifest)
        guard try itemType(file) != nil else { return [:] }
        return try JSONDecoder().decode([String: Stamp].self, from: Data(contentsOf: file))
    }

    private func validate(_ path: String) throws {
        for name in path.components(separatedBy: "/") {
            guard !name.isEmpty, name != ".", name != "..", !name.contains(":"), !name.contains("\\"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SyncError("无法安全同步路径：\(path)")
            }
        }
    }

    private func itemType(_ url: URL) throws -> FileAttributeType? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// Recheck each path component after network waits, including backup and manifest paths.
    func child(_ path: String, createParents: Bool = false) throws -> URL {
        try validate(path)
        var url = local
        guard try itemType(url) == .typeDirectory else { throw SyncError("本地目录已变化，请重新选择。") }
        let parts = path.components(separatedBy: "/")
        for (i, part) in parts.enumerated() {
            url.appendPathComponent(part)
            let isParent = i < parts.count - 1
            if let type = try itemType(url) {
                guard type == (isParent ? .typeDirectory : .typeRegular) else {
                    throw SyncError("路径存在符号链接或类型冲突：\(path)")
                }
                if isParent, try url.resourceValues(forKeys: [.isPackageKey]).isPackage == true {
                    throw SyncError("不能将文档写入应用或文件包：\(path)")
                }
            } else if isParent && createParents {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
        }
        return url
    }

    private func fileHash(_ url: URL) throws -> String {
        try Wire.fingerprint(url).hash
    }

    @discardableResult
    func verifyLocal(_ action: SyncAction) throws -> Int {
        let file = try Wire.fingerprint(child(action.relativePath))
        guard action.scope == self, file.hash == action.localHash else {
            throw PaperError("本机文件「\(action.relativePath)」有新改动，未覆盖。请重新同步。")
        }
        return file.size
    }
}
