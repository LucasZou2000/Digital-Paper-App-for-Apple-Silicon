import Foundation

/// Explicit, per-reader opt-in. Manual "last used" paths must never opt someone in.
struct FolderLink: Codable, Equatable, Sendable {
    let id: UUID
    let local: URL
    let remote: String
    let folderID: String?
    let localID: UInt64
    // File numbers can repeat on different volumes. Older links have no volume ID.
    let volumeID: String?

    init(local: URL, remote: String, entries: [PaperEntry], id: UUID = UUID()) throws {
        let folder = local.standardizedFileURL
        self.localID = try Self.directoryID(folder)
        self.volumeID = try Self.volumeID(of: folder)
        guard PaperEntry.validPath(remote) else { throw PaperError("请选择有效的电子纸目录。") }
        self.id = id
        self.local = folder
        self.remote = remote
        self.folderID = entries.first { $0.isFolder && $0.path == remote }?.id
        guard remote == "Document" || folderID != nil else {
            throw PaperError("电子纸同步目录已不存在，请重新设置。")
        }
    }

    private static func directoryID(_ folder: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        guard folder.isFileURL, attributes[.type] as? FileAttributeType == .typeDirectory,
              let number = attributes[.systemFileNumber] as? NSNumber,
              try folder.resourceValues(forKeys: [.isPackageKey]).isPackage != true else {
            throw PaperError("请选择常规本机文件夹。")
        }
        return number.uint64Value
    }

    private static func volumeID(of folder: URL) throws -> String? {
        try URL(fileURLWithPath: folder.path, isDirectory: true)
            .resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    func validateLocal() throws {
        guard try Self.directoryID(local) == localID,
              try (volumeID == nil || Self.volumeID(of: local) == volumeID) else {
            throw PaperError("本机同步文件夹已移动或被替换，请重新设置。")
        }
    }

    func validate(_ entries: [PaperEntry]) throws {
        try validateLocal()
        guard PaperEntry.validPath(remote), remote == "Document" ||
                entries.contains(where: { $0.isFolder && $0.path == remote && $0.id == folderID }) else {
            throw PaperError("同步文件夹已移动或被替换，请重新设置。")
        }
    }
}

struct SyncConflict: Identifiable, Sendable {
    enum Choice: Sendable { case mac, reader, keepBoth }
    enum Reason: Sendable {
        case first, replaced, both, separate
        var text: String {
            switch self {
            case .first: "首次同步，两份同名 PDF 的内容不同。"
            case .replaced: "电子纸的同名文件已被替换。"
            case .both: "自上次同步以来，本机和电子纸都修改过这份 PDF。"
            case .separate: "上次保留了两个版本，此后内容又有变化。"
            }
        }
    }
    let linkID: UUID
    let action: SyncAction
    let remoteHash: String
    let reason: Reason
    let localSize: Int
    let remoteSize: Int
    var id: String { action.relativePath }
}

struct LinkedReport: Sendable {
    var changes = SyncReport()
    var conflicts = [SyncConflict]()
}

/// Carried across network waits so that the source and destination can be
/// checked again at the point where an upload would modify the reader.
struct LinkedSource: Sendable {
    let link: FolderLink
    let action: SyncAction

    func validate() throws {
        try link.validateLocal()
        try action.scope.verifyLocal(action)
    }
}

/// The peer checks the latest bytes before an update and verifies the result.
struct SyncPeer: Sendable {
    var read: @Sendable (PaperEntry) async throws -> Data
    var create: @Sendable (Data, String, LinkedSource) async throws -> PaperEntry
    var replace: @Sendable (Data, PaperEntry, String, LinkedSource) async throws -> PaperEntry

    static func device(_ reader: Reader) -> Self {
        Self(read: { try await reader.currentBytes($0) },
             create: { try await reader.createLinked($0, to: $1, source: $2) },
             replace: { try await reader.replaceChecked($0, entry: $1, matching: $2, source: $3) })
    }
}

private struct LinkedVersion: Codable, Equatable {
    let mac: String
    let paper: String
    let documentID: String
}

extension FolderSync {
    /// Read content even for identical size/time. Some firmware preserves both after an ink edit.
    func reconcile(link: FolderLink, entries: [PaperEntry], peer: SyncPeer,
                   resolution: (SyncConflict, SyncConflict.Choice)? = nil,
                   progress: @Sendable (Int, Int, String) async -> Void = { _, _, _ in }) async throws -> LinkedReport {
        guard !onlyBackup, link.local == local, link.remote == remote, !deviceID.isEmpty else {
            throw PaperError("同步设置已改变，请重新检查。")
        }
        try link.validate(entries)
        let actions: [SyncAction]
        if let (conflict, _) = resolution {
            guard conflict.linkID == link.id, conflict.action.scope == self,
                  let old = conflict.action.entry,
                  entries.contains(where: { !$0.isFolder && $0.id == old.id && $0.path == old.path }) else {
                throw PaperError("文档已更换，请重新同步后选择。")
            }
            actions = [conflict.action]
        } else {
            actions = try plan(entries: entries, verifyAll: true)
        }
        let state = ".paperdesk-linked-\(link.id.uuidString).json"
        let manifest = try child(state)
        var versions: [String: LinkedVersion] = [:]
        if FileManager.default.fileExists(atPath: manifest.path) {
            versions = try JSONDecoder().decode([String: LinkedVersion].self, from: Data(contentsOf: manifest))
        }
        let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let batch = "PaperDesk Backups/\(stamp) \(UUID().uuidString.prefix(8))"
        var result = LinkedReport()

        for (offset, action) in actions.enumerated() {
            try Task.checkCancellation()
            let path = action.relativePath
            let key = path.lowercased()
            await progress(offset + 1, actions.count, path)
            try Task.checkCancellation()
            try link.validateLocal()
            let source = LinkedSource(link: link, action: action)
            let baseline = versions[key]
            var next: LinkedVersion?
            func backup(_ data: Data, matching hash: String) throws {
                try link.validateLocal()
                let copy = try child(batch + "/" + path, createParents: true)
                try Wire.writeNewPDF(data, to: copy)
                guard try Wire.fingerprint(copy).hash == hash else {
                    throw PaperError("无法核对「\(path)」的备份，已停止替换。")
                }
                result.changes.saved += 1
                result.changes.backupFolder = local.appendingPathComponent(batch, isDirectory: true)
            }
            if let entry = action.entry {
                let remotePDF = try await peer.read(entry)
                try Task.checkCancellation()
                try Wire.validatePDF(remotePDF)
                let remoteHash = Wire.digest(remotePDF)
                try link.validateLocal()
                let dest = try child(path, createParents: true)
                if let macHash = action.localHash {
                    let localSize = try verifyLocal(action)
                    let observed = LinkedVersion(mac: macHash, paper: remoteHash, documentID: entry.id)
                    var choice: SyncConflict.Choice?
                    var reason = SyncConflict.Reason.first
                    if let (conflict, answer) = resolution {
                        guard conflict.remoteHash == remoteHash else {
                            throw PaperError("确认前电子纸文件又发生变化，未覆盖。请重新同步。")
                        }
                        choice = answer
                    } else if macHash == remoteHash || baseline == observed {
                        next = observed
                        result.changes.unchanged += 1
                    } else if let baseline {
                        if baseline.documentID != entry.id { reason = .replaced }
                        else if baseline.mac != baseline.paper { reason = .separate }
                        else if baseline.mac == macHash { choice = .reader }
                        else if baseline.paper == remoteHash { choice = .mac }
                        else { reason = .both }
                    }
                    switch choice {
                    case .mac:
                        let localPDF = try Wire.readLocal(dest, matching: macHash)
                        try backup(remotePDF, matching: remoteHash)
                        try Task.checkCancellation()
                        let written = try await peer.replace(localPDF, entry, remoteHash, source)
                        next = LinkedVersion(mac: macHash, paper: macHash, documentID: written.id)
                        result.changes.uploaded += 1
                    case .reader:
                        try backup(Wire.readLocal(dest, matching: macHash), matching: macHash)
                        try Task.checkCancellation()
                        guard try await Wire.digest(peer.read(entry)) == remoteHash else {
                            throw PaperError("备份期间电子纸上的「\(entry.name)」有新改动，未覆盖本机文件。请重新同步。")
                        }
                        try Task.checkCancellation()
                        try replaceLocal(source, bytes: remotePDF)
                        next = LinkedVersion(mac: remoteHash, paper: remoteHash, documentID: entry.id)
                        result.changes.downloaded += 1
                    case .keepBoth:
                        try backup(remotePDF, matching: remoteHash)
                        next = observed
                    case nil:
                        if next == nil {
                            result.conflicts.append(SyncConflict(linkID: link.id, action: action, remoteHash: remoteHash,
                                                                 reason: reason, localSize: localSize, remoteSize: remotePDF.count))
                        }
                    }
                } else {
                    try Wire.writeNewPDF(remotePDF, to: dest)
                    next = LinkedVersion(mac: remoteHash, paper: remoteHash, documentID: entry.id)
                    result.changes.downloaded += 1
                }
            } else if let hash = action.localHash {
                let bytes = try Wire.readLocal(child(path), matching: hash)
                let entry = try await peer.create(bytes, remote + "/" + path, source)
                next = LinkedVersion(mac: hash, paper: hash, documentID: entry.id)
                result.changes.uploaded += 1
            }
            // Checkpoint each completed path, never acknowledge a pending conflict.
            if let next, next != baseline {
                try link.validateLocal()
                versions[key] = next
                try JSONEncoder().encode(versions).write(to: child(state), options: .atomic)
            }
        }
        return result
    }

    private func replaceLocal(_ source: LinkedSource, bytes: Data) throws {
        let path = source.action.relativePath
        try source.link.validateLocal()
        let target = try child(path)
        try Wire.withStagedPDF(bytes, beside: target) { staged in
            var failure: Error?
            var coordination: NSError?
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordination) { url in
                do {
                    guard try child(path).standardizedFileURL == url.standardizedFileURL else {
                        throw PaperError("同步目标已移动，请重新同步。")
                    }
                    try source.validate()
                    try Task.checkCancellation()
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: staged)
                } catch { failure = error }
            }
            if let error = failure ?? coordination { throw error }
        }
    }
}
