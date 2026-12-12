import Foundation
import Testing
import PDFKit
@testable import PaperDesk

@Test func readerAddresses() throws {
    #expect(try ReaderAddress(" DigitalPaper.local ").host == "digitalpaper.local")
    #expect(try ReaderAddress("[fe80::1%en7]").host == "[fe80::1%25en7]")
    #expect(try ReaderAddress("192.0.2.1").host == "192.0.2.1")
    for bad in ["", "http://paper.local", "10.1.2.3:6089", "test@a.local", "paper.local/dir", "a.b", "1.2.3.999"] {
        #expect(throws: PaperError.self) { try ReaderAddress(bad) }
    }
}

@Test func encodedPathsAndWireFormat() throws {
    #expect(Wire.encode("Document/cafe\u{301} C++ 纸.pdf") == "Document%2Fcaf%C3%A9+C%2B%2B+%E7%BA%B8.pdf")
    #expect(try Wire.sessionCookie(from: "Credentials=abc==; Path=/; Secure") == "Credentials=abc==")
    #expect(throws: PaperError.self) { try Wire.sessionCookie(from: "Credentials=bad\nCookie: data") }
    #expect(throws: PaperError.self) { try Wire.validatePDF(Data("%PDF-1.7".utf8)) }
    let pdf = Data("%PDF-1.7\nsample\r\n%%EOF\n".utf8)
    try Wire.validatePDF(pdf)
    let edited = pdf + Data("5 0 obj\nupdated note".utf8)
    #expect(throws: PaperError.self) { try Wire.validatePDF(edited) }
    try Wire.validatePDF(edited + Data("\nendobj\n%%EOF\r\n \0".utf8))
    let form = Wire.multipart(filename: "1 + .pdf", pdf: pdf, boundary: "test")
    #expect(form.range(of: pdf) != nil)
    #expect(String(decoding: form, as: UTF8.self).contains("filename=\"1+%2B+.pdf\""))
}

@Test func indexDecoding() throws {
    let list = #"{"count":"3","entry_list":[{"entry_id":"a-1","entry_type":"document","entry_path":"Document/图.pdf","file_size":"9271"}]}"#
    let entries = try JSONDecoder().decode(EntryList.self, from: Data(list.utf8))
    #expect(entries.truncated)
    #expect(entries.entries.first?.size == 9271)
    for bad in ["Document/../x", "Document/a//b", "/Users/other", "Document/ab\\c"] {
        #expect(!PaperEntry.validPath(bad))
    }
    #expect(!PaperEntry.validID("../file"))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PAPERDESK_LOOPBACK"] == "1"))
func loopbackProtocol() async throws {
    let address = try ReaderAddress("127.0.0.1")
    let setup = Registration(address)
    let serial = try await setup.serialNumber()
    try #require(serial == "MOCK-DPT-001")
    try await setup.begin()
    await #expect(throws: (any Error).self) { try await setup.complete(pin: "9999") }
    try await setup.begin()
    let identity = try await setup.complete(pin: "1234")
    // A replaced certificate must not inherit access from another URLSession.
    let unrelated = PaperIdentity(clientID: identity.clientID, privateKey: identity.privateKey,
                                  certificate: Data([0x00]))
    let untrusted = Reader(address, identity: unrelated)
    await #expect(throws: (any Error).self) { try await untrusted.authenticate() }
    let reader = Reader(address, identity: identity)
    try await reader.authenticate()
    let all = try await reader.entries()
    let sample = try #require(all.first { $0.name == "sample.pdf" })
    // A second login expires the first. Commands are never replayed. Concurrent
    // reads on the original reader must share a single renewal and recover.
    let second = Reader(address, identity: identity)
    try await second.authenticate()
    do {
        try await reader.open(sample, page: 1)
        Issue.record("Should not replay a PUT after expiration")
    } catch let failure as HTTPFailure {
        #expect(failure.status == 401)
    }
    async let afterWake = reader.entries()
    async let screen = reader.screenshot()
    async let preview = reader.preview(sample)
    let (refreshed, image, mapped) = try await (afterWake, screen, preview)
    #expect(refreshed == all)
    #expect(NSImage(data: image) != nil)
    let file = try await reader.download(sample)
    #expect(mapped == file)
    #expect(reader.previews.byteCount == file.count)
    #expect(PDFDocument(data: mapped)?.pageCount == 1)
    let doc = try #require(PDFDocument(data: file))
    #expect(doc.page(at: 0)?.annotations.count == 1)
    try await reader.open(sample, page: 1)
    let frame = try await reader.screenshot()
    #expect(NSImage(data: frame) != nil)
    #expect(try await reader.screenshot() != frame)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try await reader.saveLatest(sample, to: tmp)
    let fresh = try Data(contentsOf: tmp)
    #expect(reader.previews.byteCount == 0)
    #expect(try await reader.preview(sample) == fresh)
    #expect(mapped == file)
    #expect(file != fresh)
    #expect(file.count == fresh.count)
    #expect(PDFDocument(data: fresh)?.page(at: 0)?.annotations.first?.contents == "Fresh ink test note")
    #expect(try await reader.lookup(sample.path) == sample)
    await #expect(throws: PaperError.self) { try await reader.saveLatest(sample, to: tmp) }
    #expect(try Data(contentsOf: tmp) == fresh)
    let path = "Document/C++ 教材/\(tmp.lastPathComponent)"
    try await reader.uploadNew(fresh, to: path)
    let remote = try await reader.lookup(path)
    #expect(try await reader.download(remote) == fresh)
    await #expect(throws: PaperError.self) { try await reader.uploadNew(fresh, to: path) }
    let huge = PaperEntry(id: "declared-large", path: "Document/a.pdf", isFolder: false)
    await #expect(throws: PaperError.self) { try await reader.preview(huge) }
    let partial = PaperEntry(id: "partial", path: "Document/b.pdf", isFolder: false)
    await #expect(throws: HTTPFailure.self) { try await reader.preview(partial) }
}
