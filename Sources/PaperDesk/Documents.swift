import Foundation
import CryptoKit
import Darwin

struct PaperEntry: Identifiable, Hashable, Sendable, Decodable {
    let id: String
    let path: String
    let isFolder: Bool
    let size: Int64?
    let modified: String?

    let name: String
    let parent: String
    var displayName: String { isFolder ? name : (name as NSString).deletingPathExtension }

    init(id: String, path: String, isFolder: Bool, size: Int64? = nil, modified: String? = nil) {
        self.id = id
        self.path = path
        self.name = (path as NSString).lastPathComponent
        self.parent = (path as NSString).deletingLastPathComponent
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
    }

    enum Keys: String, CodingKey {
        case id = "entry_id", path = "entry_path", type = "entry_type"
        case size = "file_size", date = "modified_date"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let path = try fields.decode(String.self, forKey: .path)
        let id = try fields.decode(String.self, forKey: .id)
        let type = try fields.decode(String.self, forKey: .type)
        guard Self.validPath(path), Self.validID(id), ["folder", "document"].contains(type) else {
            throw PaperError("设备返回了无法识别的文档记录。")
        }
        let number = try? fields.decode(Int64.self, forKey: .size)
        let text = try? fields.decode(String.self, forKey: .size)
        self.init(id: id, path: path, isFolder: type == "folder",
                  size: number ?? text.flatMap(Int64.init), modified: try? fields.decode(String.self, forKey: .date))
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [45, 46, 95].contains($0)
        }
    }

    static func validPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.first == "Document" && parts.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\")
                && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    static func byName(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.path < rhs.path : order == .orderedAscending
    }

    // Directory enumeration may block on a cloud or network file provider.
    static func readDirectory(_ directory: URL) async throws -> [PaperEntry] {
        try localContents(directory)
    }

    static func localContents(_ directory: URL) throws -> [PaperEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .isPackageKey]
        let root = directory.resolvingSymlinksInPath()
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys),
                                                           options: [.skipsHiddenFiles]).compactMap { url in
            try Task.checkCancellation()
            guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true,
                  values.isPackage != true, values.isDirectory == true ||
                  (values.isRegularFile == true && url.pathExtension.lowercased() == "pdf") else { return nil }
            // FileManager may enumerate /var as /private/var. Keep the same
            // spelling as the selected root for selection and parent navigation.
            let path = directory.appendingPathComponent(url.lastPathComponent, isDirectory: values.isDirectory == true).path
            return Self(id: path, path: path, isFolder: values.isDirectory == true,
                        size: values.fileSize.map(Int64.init))
        }
    }
}

struct EntryList: Decodable {
    let entries: [PaperEntry]
    let truncated: Bool

    enum Keys: String, CodingKey { case items = "entry_list", count }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let count = (try? c.decode(Int.self, forKey: .count))
            ?? (try? c.decode(String.self, forKey: .count)).flatMap(Int.init)
        entries = try c.decode([PaperEntry].self, forKey: .items)
        truncated = (count ?? entries.count) != entries.count
    }
}

enum Wire {
    // Matches the reader's application/x-www-form-urlencoded path segments.
    static func encode(_ text: String) -> String {
        var result = ""
        for b in text.precomposedStringWithCanonicalMapping.utf8 {
            switch b {
            case 32: result += "+"
            case 48...57, 65...90, 97...122, 45, 46, 95, 126: result.unicodeScalars.append(UnicodeScalar(b))
            default: result += String(format: "%%%02X", b)
            }
        }
        return result
    }

    static func multipart(filename: String, pdf: Data, boundary: String) -> Data {
        var data = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(encode(filename))\"\r\n".utf8)
        data.append(Data("Content-Type: application/pdf\r\n\r\n".utf8))
        data.append(pdf)
        data.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return data
    }

    static func sessionCookie(from header: String?) throws -> String {
        guard let header, let pair = header.split(separator: ";").first, pair.hasPrefix("Credentials="),
              pair.count > "Credentials=".count, pair.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw PaperError("设备没有返回有效会话，请重新连接。") }
        return String(pair)
    }

    static func digest(_ bytes: Data) -> String {
        encodeDigest(SHA256.hash(data: bytes))
    }

    private static func encodeDigest(_ digest: SHA256.Digest) -> String {
        Data(digest).base64EncodedString().replacingOccurrences(of: "/", with: "_")
    }

    // Avoid mapping a file another application may truncate while it is being
    // saved. A scan holds one chunk, even for files too large to preview.
    static func fingerprint(_ url: URL) throws -> (hash: String, size: Int) {
        let invalid = PaperError("无法稳定读取「\(url.lastPathComponent)」，请保存文件后重新同步。")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var initial = stat()
        guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG else { throw invalid }
        var hasher = SHA256()
        var size = 0
        while true {
            try Task.checkCancellation()
            let chunk = try autoreleasepool { try handle.read(upToCount: 1_048_576) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            size += chunk.count
        }
        var final = stat()
        guard lstat(url.path, &final) == 0, initial.st_dev == final.st_dev, initial.st_ino == final.st_ino,
              size == initial.st_size, size == final.st_size,
              initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec,
              initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec else { throw invalid }
        return (encodeDigest(hasher.finalize()), size)
    }

    static func readLocal(_ url: URL, matching expected: String? = nil) throws -> Data {
        try Task.checkCancellation()
        guard url.isFileURL,
              try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular
        else { throw PaperError("请选择常规 PDF 文件。") }
        let bytes = try Data(contentsOf: url)
        try validatePDF(bytes)
        if let expected, digest(bytes) != expected {
            throw PaperError("本地文件在预览后发生了变化，请重新检查：\(url.lastPathComponent)")
        }
        try Task.checkCancellation()
        return bytes
    }

    // Stage beside the destination, so an interrupted transfer cannot leave a
    // partial .pdf for the next sync. Private permissions apply from creation.
    static func withStagedPDF(_ data: Data, beside url: URL, commit: (URL) throws -> Void) throws {
        try Task.checkCancellation()
        let stage = url.deletingLastPathComponent().appendingPathComponent(".paperdesk-\(UUID().uuidString).tmp")
        let fd = open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(stage.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        try Task.checkCancellation()
        try commit(stage)
    }

    static func writeNewPDF(_ data: Data, to url: URL) throws {
        try withStagedPDF(data, beside: url) { stage in
            guard renamex_np(stage.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw PaperError("「\(url.lastPathComponent)」已存在，未覆盖。") }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    // An earlier EOF may still be present after an interrupted incremental ink save.
    static func validatePDF(_ data: Data) throws {
        guard data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil,
              let end = data.suffix(4096).range(of: Data("%%EOF".utf8), options: .backwards),
              data[end.upperBound...].allSatisfy({ [0, 9, 10, 12, 13, 32].contains($0) }) else {
            throw PaperError("PDF 数据不完整，已停止传输。")
        }
    }
}

/// A direct send only includes the reviewed files. A fresh device-side lookup
/// still guards each creation, even if the directory changed after preview.
struct SendPlan: Sendable {
    struct Item: Identifiable, Sendable {
        let id: Int
        let url: URL
        let bytes: Int64
        let skip: String?
        fileprivate let digest: String?

        func reviewedBytes() async throws -> Data {
            guard let digest else { throw PaperError("请重新检查发送清单。") }
            return try Wire.readLocal(url, matching: digest)
        }
    }

    let target: String
    let items: [Item]
    var uploads: [Item] { items.filter { $0.skip == nil } }

    init(_ urls: [URL], to target: String, existing: [PaperEntry]) {
        self.target = target
        let occupied = Set(existing.map { $0.path.lowercased() })
        var planned = Set<String>()
        items = urls.enumerated().map { i, url in
            let path = target + "/" + url.lastPathComponent
            let key = path.lowercased()
            let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let skip: String?
            var digest: String?
            if !PaperEntry.validPath(path) || !url.isFileURL || url.pathExtension.lowercased() != "pdf"
                || info?.isSymbolicLink == true || info?.isRegularFile != true || (info?.fileSize ?? 0) == 0 {
                skip = "文件不可用"
            } else if occupied.contains(key) {
                skip = "设备已有"
            } else if planned.contains(key) {
                skip = "清单重名"
            } else if let bytes = try? Wire.readLocal(url) {
                planned.insert(key)
                digest = Wire.digest(bytes)
                skip = nil
            } else {
                skip = "无法读取或 PDF 不完整"
            }
            return Item(id: i, url: url, bytes: Int64(info?.fileSize ?? 0), skip: skip, digest: digest)
        }
    }
}
