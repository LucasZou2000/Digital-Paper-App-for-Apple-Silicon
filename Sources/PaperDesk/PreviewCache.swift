import Foundation
import Darwin

enum PreviewPolicy {
    // Match Finder's decimal MB. Sync and explicit saves have no preview quota.
    static let limit = 300_000_000
    static let tooLarge = PaperError("文件超过 300 MB，无法预览。仍可传输或保存副本。")

    static func allows(_ size: Int64?) -> Bool { (size ?? 0) <= Int64(limit) }

    static func localURL(for file: PaperEntry) async throws -> URL {
        guard !file.isFolder, allows(file.size) else { throw tooLarge }
        let url = URL(fileURLWithPath: file.path)
        let info = try FileManager.default.attributesOfItem(atPath: file.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let size = info[.size] as? NSNumber else { throw PaperError("无法读取本机 PDF。") }
        guard allows(size.int64Value) else { throw tooLarge }
        return url
    }
}

/// tmpfile unlinks its directory entry before returning. The descriptor is
/// needed only while writing. PDFKit can read the finished mapping on demand.
/// URLSession appends on one serial queue. A transfer only calls finish
/// after that task completes. PreviewCache also guards access with its lock.
final class PDFSpool: @unchecked Sendable {
    private let stream: UnsafeMutablePointer<FILE>
    private(set) var count = 0

    init() throws {
        guard let stream = tmpfile() else { throw PaperError("无法创建 PDF 临时文件。") }
        self.stream = stream
    }

    deinit { fclose(stream) }

    func append(_ chunk: Data) throws {
        guard !chunk.isEmpty else { return }
        let written = chunk.withUnsafeBytes { fwrite($0.baseAddress, 1, $0.count, stream) }
        guard written == chunk.count else { throw PaperError("无法暂存 PDF，请检查 Mac 剩余空间。") }
        count += written
    }

    func finish() throws -> Data {
        guard count > 0, fflush(stream) == 0,
              let base = mmap(nil, count, PROT_READ, MAP_PRIVATE, fileno(stream), 0),
              base != MAP_FAILED else { throw PaperError("无法读取 PDF 临时文件。") }
        let bytes = Data(bytesNoCopy: base, count: count, deallocator: .unmap)
        try Wire.validatePDF(bytes)
        return bytes
    }
}

struct PDFSink: Sendable {
    let limit: Int? // nil for explicit transfers, never charged to the preview cache
    let append: @Sendable (Data) throws -> Void
}

/// One library, one active preview request. The lock serializes URLSession
/// callbacks with eviction and cancellation. No lock spans a suspension.
final class PreviewCache: @unchecked Sendable {
    private struct Item {
        let entry: PaperEntry
        let bytes: Data
    }
    private let lock = NSLock()
    private let limit: Int
    private var recent: [Item] = [] // least recently used first
    private var stored = 0
    private var incoming: (id: UUID, file: PDFSpool, cacheID: String?)?

    init(limit: Int = PreviewPolicy.limit) {
        self.limit = min(PreviewPolicy.limit, max(0, limit))
    }

    var byteCount: Int { lock.withLock { stored + (incoming?.file.count ?? 0) } }

    func clear() {
        lock.withLock {
            incoming = nil
            recent.removeAll()
            stored = 0
        }
    }

    /// Saving a fresh copy should not interrupt the PDF being read. A response
    /// already in flight for this ID may finish, but must not refill the cache.
    func invalidate(_ id: String) {
        lock.withLock {
            if incoming?.cacheID == id { incoming?.cacheID = nil }
            if let i = recent.firstIndex(where: { $0.entry.id == id }) {
                stored -= recent.remove(at: i).bytes.count
            }
        }
    }

    func load(_ entry: PaperEntry, fetch: (PDFSink) async throws -> Void) async throws -> Data {
        guard (entry.size ?? 0) <= Int64(limit) else { throw PreviewPolicy.tooLarge }
        let stamped = entry.modified?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let ticket = UUID()
        if let hit = try lock.withLock({ () throws -> Data? in
            try Task.checkCancellation()
            incoming = nil
            if let i = recent.firstIndex(where: { $0.entry.id == entry.id }) {
                let item = recent.remove(at: i)
                if stamped, item.entry == entry, entry.size == Int64(item.bytes.count) {
                    recent.append(item)
                    return item.bytes
                }
                stored -= item.bytes.count
            }
            incoming = (ticket, try PDFSpool(), stamped ? entry.id : nil)
            return nil
        }) { return hit }

        defer { lock.withLock { if incoming?.id == ticket { incoming = nil } } }
        let sink = PDFSink(limit: limit) { [self] data in
            try lock.withLock {
                guard let file = incoming?.file, incoming?.id == ticket else { throw CancellationError() }
                guard data.count <= limit - file.count else { throw PreviewPolicy.tooLarge }
                while stored > limit - file.count - data.count {
                    stored -= recent.removeFirst().bytes.count
                }
                try file.append(data)
            }
        }
        try await fetch(sink)
        return try lock.withLock {
            try Task.checkCancellation()
            guard let file = incoming?.file, incoming?.id == ticket else { throw CancellationError() }
            let bytes = try file.finish()
            if incoming?.cacheID == entry.id, entry.size == Int64(bytes.count) {
                recent.append(Item(entry: entry, bytes: bytes))
                stored += bytes.count
            }
            incoming = nil
            return bytes
        }
    }
}
