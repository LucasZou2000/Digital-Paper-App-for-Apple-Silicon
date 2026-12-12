import Foundation
import Testing
@testable import PaperDesk

struct PreviewCacheTests {
    private let pdf = Data("%PDF-1.7\nsome body\n%%EOF\n".utf8)

    private func entry(_ id: String, _ date: String? = "today") -> PaperEntry {
        PaperEntry(id: id, path: "Document/\(id).pdf", isFolder: false, size: Int64(pdf.count), modified: date)
    }

    @Test func decimalLimitAndLocalGrowthAreCheckedBeforeOpening() async throws {
        #expect(PreviewPolicy.allows(300_000_000))
        #expect(!PreviewPolicy.allows(300_000_001))
        let deskFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        try pdf.write(to: deskFile)
        defer { try? FileManager.default.removeItem(at: deskFile) }
        let stale = PaperEntry(id: deskFile.path, path: deskFile.path, isFolder: false, size: Int64(pdf.count))
        let handle = try FileHandle(forWritingTo: deskFile)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 300_000_000)
        #expect(try await PreviewPolicy.localURL(for: stale) == deskFile)
        try handle.truncate(atOffset: 300_000_001)
        await #expect(throws: PaperError.self) { try await PreviewPolicy.localURL(for: stale) }
        let oversized = PaperEntry(id: "big", path: "Document/big.pdf", isFolder: false, size: 300_000_001)
        await #expect(throws: PaperError.self) {
            try await PreviewCache().load(oversized) { _ in Issue.record("Must not request the body") }
        }
    }

    @Test func rollingLimitIncludesIncomingChunksAndEvictsLeastRecentFile() async throws {
        let cache = PreviewCache(limit: pdf.count * 2)
        var network = [String]()
        for name in ["a", "b", "a", "c", "a", "b"] {
            let bytes = try await cache.load(entry(name)) { sink in
                network.append(name)
                try sink.append(pdf.prefix(7))
                #expect(cache.byteCount <= pdf.count * 2)
                try sink.append(pdf.dropFirst(7))
                #expect(cache.byteCount <= pdf.count * 2)
            }
            #expect(bytes == pdf)
        }
        #expect(network == ["a", "b", "c", "b"])
        #expect(cache.byteCount == pdf.count * 2)
        cache.clear()
        #expect(cache.byteCount == 0)
    }

    @Test func lostOrInaccurateLengthNeverBypassesTheBudget() async throws {
        let cache = PreviewCache(limit: pdf.count)
        for size: Int64? in [nil, 1] {
            let file = PaperEntry(id: "x", path: "Document/x.pdf", isFolder: false, size: size)
            await #expect(throws: PaperError.self) {
                try await cache.load(file) { sink in
                    try sink.append(pdf)
                    try sink.append(Data([0]))
                }
            }
            #expect(cache.byteCount == 0)
        }
        await #expect(throws: PaperError.self) {
            try await cache.load(entry("bad")) { try $0.append(pdf.dropLast(4)) }
        }
        #expect(cache.byteCount == 0)
    }

    @Test func invalidationDiscardsLateWritesAndStaleStamps() async throws {
        let cache = PreviewCache(limit: pdf.count * 3)
        var requests = 0
        for stamp in ["one", "one", "two", nil, nil] {
            _ = try await cache.load(entry("x", stamp)) { sink in
                requests += 1
                try sink.append(pdf)
            }
        }
        #expect(requests == 4)
        await #expect(throws: CancellationError.self) {
            try await cache.load(entry("late")) { sink in
                try sink.append(pdf.prefix(10))
                cache.clear()
                try sink.append(pdf.dropFirst(10))
            }
        }
        #expect(cache.byteCount == 0)
    }

    @Test func savingACopyOnlyInvalidatesTheMatchingDocument() async throws {
        let cache = PreviewCache(limit: pdf.count * 3)
        _ = try await cache.load(entry("a")) { try $0.append(pdf) }
        _ = try await cache.load(entry("b")) { sink in
            try sink.append(pdf.prefix(7))
            cache.invalidate("a")
            try sink.append(pdf.dropFirst(7))
        }
        #expect(cache.byteCount == pdf.count)
        _ = try await cache.load(entry("b")) { _ in Issue.record("Unrelated preview was lost") }
        let result = try await cache.load(entry("a")) { sink in
            cache.invalidate("a")
            try sink.append(pdf)
        }
        #expect(result == pdf)
        #expect(cache.byteCount == pdf.count)
        _ = try await cache.load(entry("a", " \n")) { try $0.append(pdf) }
        #expect(cache.byteCount == pdf.count)
    }
}
