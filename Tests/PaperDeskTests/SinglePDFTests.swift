import Foundation
import Testing
@testable import PaperDesk

struct SinglePDFTests {
    private let folder = ReaderFolder(path: "Document", id: nil)

    @Test func uploadMatchesDesktopWireFormatAcrossChunkBoundaries() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("笔迹 + Paper.PDF")
        var bytes = Data("%PDF-1.7\n".utf8)
        bytes.append(Data(repeating: 32, count: 2_097_150 - bytes.count))
        bytes.append(Data("%%EOF\n".utf8))
        try bytes.write(to: file)
        var temp: URL?
        do {
            let draft = try SingleUpload(file: file, originalName: file.lastPathComponent, folder: folder, entries: [])
            try draft.checkBody()
            temp = draft.body.url
            #expect(draft.bytes == bytes.count)
            #expect(try Data(contentsOf: draft.body.url) == Wire.multipart(filename: draft.name, pdf: bytes, boundary: draft.boundary))
            try Data("partial".utf8).write(to: draft.body.url)
            #expect(throws: PaperError.self) { try draft.checkBody() }
        }
        let location = try #require(temp)
        #expect(!FileManager.default.fileExists(atPath: location.path))
    }

    @Test func providerNamesAndReaderPathsCannotEscapeStaging() throws {
        for value in ["../outside.pdf", "foo/bar.pdf", ".hidden.pdf", "paper.pdf/other.pdf",
                      "paper:notes.pdf", "a\\b.pdf", "x.txt", "test\n.pdf", String(repeating: "a", count: 255) + ".pdf"] {
            #expect(throws: PaperError.self) { try StagedPDF.validateName(value) }
        }
        try StagedPDF.validateName("卷 1 + 笔迹.PDF")
    }

    @Test func badInputNeverBecomesAnUpload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("unfinished.pdf")
        try Data("%PDF-1.7\n%%EOF\nIncomplete revision".utf8).write(to: file)
        #expect(throws: PaperError.self) {
            try SingleUpload(file: file, originalName: file.lastPathComponent, folder: folder, entries: [])
        }
        let link = dir.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: PaperError.self) {
            try SingleUpload(file: link, originalName: link.lastPathComponent, folder: folder, entries: [])
        }
    }
}
