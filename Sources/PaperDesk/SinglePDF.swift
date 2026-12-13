import Foundation
import CryptoKit
import Darwin

/// Scratch space stays outside Documents. The picker or the network request
/// holds a strong reference until it no longer needs the file.
final class StagedPDF: Sendable, Identifiable {
    let id = UUID()
    let url: URL
    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("PaperDesk-Transfers", isDirectory: true)

    static func discardPreviousSession() {
        // Called once on process launch, never on scene activation.
        try? FileManager.default.removeItem(at: root)
    }

    static func validateName(_ name: String) throws {
        guard !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              name.lowercased().hasSuffix(".pdf"), name.utf8.count <= 255,
              PaperEntry.validPath("Document/" + name) else {
            throw PaperError("文件名不适合传输，请改用普通的 PDF 文件名。")
        }
    }

    init(_ name: String) throws {
        try Self.validateName(name)
        let folder = Self.root.appendingPathComponent(id.uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        url = folder.appendingPathComponent(name, isDirectory: false)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            try? fm.removeItem(at: folder)
            throw PaperError("无法创建临时文件，请检查设备剩余空间。")
        }
        close(fd)
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

/// URLSession delivers data on a serial delegate queue. Consume the result
/// only after the last callback. A nil file verifies a write without saving a second copy.
final class PDFStream: @unchecked Sendable {
    private let file: FileHandle?
    private var hash = SHA256()
    private var header = Data(), tail = Data()
    private(set) var count: Int64 = 0

    init(file: FileHandle? = nil) { self.file = file }

    func append(_ bytes: Data) throws {
        try file?.write(contentsOf: bytes)
        if header.count < 1024 { header.append(bytes.prefix(1024 - header.count)) }
        tail = bytes.count >= 4096 ? Data(bytes.suffix(4096)) : Data((tail + bytes).suffix(4096))
        hash.update(data: bytes)
        count += Int64(bytes.count)
    }

    func digest() throws -> SHA256.Digest {
        try Wire.validatePDF(header: header, tail: tail)
        return hash.finalize()
    }
}

/// The confirmed payload is immutable even if the original file in iCloud changes.
/// Only the multipart envelope is staged, with no unbounded in-memory Data copies.
struct SingleUpload: Sendable, Identifiable {
    let body: StagedPDF
    var id: UUID { body.id }
    let originalName: String
    let folder: ReaderFolder
    let bytes: Int64
    let digest: SHA256.Digest
    let boundary: String
    let name: String
    var path: String { folder.path + "/" + name }

    // iOS can reclaim temporary storage while a confirmation is on screen.
    // Stop before creating a device record if the multipart file disappeared.
    func checkBody() throws {
        let extra = Wire.multipartHeader(filename: name, boundary: boundary).count + Wire.multipartEnd(boundary).count
        var info = stat()
        guard lstat(body.url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == bytes + Int64(extra) else {
            throw PaperError("待上传的临时文件已失效，请重新选择 PDF。")
        }
    }

    init(file: URL, originalName: String, folder: ReaderFolder, entries: [PaperEntry]) throws {
        try Task.checkCancellation()
        try StagedPDF.validateName(originalName)
        guard file.isFileURL, folder.path == "Document" || entries.contains(where: {
            $0.isFolder && $0.id == folder.id && $0.path == folder.path
        }) else { throw PaperError("电子纸目录已变化，请刷新后重新选择。") }
        let taken = Set(entries.filter { $0.parent == folder.path }.map { $0.name.lowercased() })
        var candidate = originalName.precomposedStringWithCanonicalMapping
        var number = 1
        while taken.contains(candidate.lowercased()) {
            number += 1
            candidate = "\((originalName as NSString).deletingPathExtension) (\(number)).pdf"
        }
        try StagedPDF.validateName(candidate)
        let boundary = "PaperDesk-\(UUID().uuidString)"
        let stage = try StagedPDF("upload.pdf")
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PaperError("无法读取所选文件，请在「文件」里确认它已下载。") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var initial = stat()
        guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG else {
            throw PaperError("请选择一份普通 PDF 文件。")
        }
        let output = try FileHandle(forWritingTo: stage.url)
        defer { try? output.close() }
        try output.write(contentsOf: Wire.multipartHeader(filename: candidate, boundary: boundary))
        let stream = PDFStream(file: output)
        while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: 1_048_576) }),
              !chunk.isEmpty {
            try Task.checkCancellation()
            try stream.append(chunk)
        }
        var current = stat()
        guard lstat(file.path, &current) == 0, current.st_ino == initial.st_ino, current.st_dev == initial.st_dev,
              current.st_size == stream.count, current.st_size == initial.st_size,
              current.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec else {
            throw PaperError("读取时文件发生了变化，请重新选择。")
        }
        self.digest = try stream.digest()
        try output.write(contentsOf: Wire.multipartEnd(boundary))
        try output.synchronize()
        self.folder = folder
        self.originalName = originalName
        self.name = candidate
        self.boundary = boundary
        self.body = stage
        self.bytes = stream.count
    }
}
