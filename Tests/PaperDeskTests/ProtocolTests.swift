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
    await #expect(throws: PaperError.self) {
        try await reader.replaceChecked(file, entry: remote, matching: Wire.digest(file))
    }
    #expect(try await reader.download(remote) == fresh)
    let updated = try await reader.replaceChecked(file, entry: remote, matching: Wire.digest(fresh))
    #expect(updated.id == remote.id)
    #expect(try await reader.download(remote) == file)
    let annotated = try await verifyInkExport(reader, source: fresh)
    try await verifyFolderDrop(reader, original: file, annotated: annotated)
    try await verifyDownloadAndRemoval(reader, original: file, annotated: annotated)
    try await verifyReplacedRoot(reader, pdf: annotated)
    try await verifyReconnect(reader, original: file, edited: fresh, annotated: annotated)
    let huge = PaperEntry(id: "declared-large", path: "Document/a.pdf", isFolder: false)
    await #expect(throws: PaperError.self) { try await reader.preview(huge) }
    let partial = PaperEntry(id: "partial", path: "Document/b.pdf", isFolder: false)
    await #expect(throws: HTTPFailure.self) { try await reader.preview(partial) }
    await #expect(throws: HTTPFailure.self) { try await reader.download(partial) }
    #expect(reader.previews.byteCount == 0)
    try await verifyAutomaticConnection(reader, identity: identity, serial: serial,
                                        original: file, edited: fresh, annotated: annotated)
}

@MainActor private func verifyDownloadAndRemoval(_ reader: Reader, original: Data, annotated: Data) async throws {
    let id = UUID().uuidString
    let base = "Document/Actions-" + id
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    func directory(_ name: String) throws -> DiskItem {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        return try DiskItem(folder, folder: true)
    }
    let left = try directory("Left"), chosen = try directory("Downloaded"), backups = try directory("Deleted")
    try await reader.uploadNew(annotated, to: base + "/Part/Ink.pdf")
    let folder = try await reader.lookup(base)
    let ink = try await reader.lookup(base + "/Part/Ink.pdf")
    let defaults = try #require(UserDefaults(suiteName: id))
    defer { defaults.removePersistentDomain(forName: id) }
    let desk = Desk(defaults: defaults)
    desk.attach(reader, serial: "actions", entries: try await reader.entries())
    desk.showLocal(left.url, root: false)
    await desk.listing?.value
    let tree = try await reader.tree(folder)
    desk.sheet = .download(folder)
    desk.download(tree, into: chosen, from: reader)
    try await waitForSync(desk)
    let output = try #require(desk.downloadedItem)
    #expect(try Data(contentsOf: output.appendingPathComponent("Part/Ink.pdf")) == annotated)
    #expect(try fm.contentsOfDirectory(atPath: left.url.path).isEmpty)
    #expect(desk.directory == left.url && desk.link == nil && desk.pending == nil)
    desk.sheet = .receive(ink, left.url)
    desk.download(try await reader.tree(ink), into: left, from: reader, internalTransfer: true)
    try await waitForSync(desk)
    #expect(try Data(contentsOf: left.url.appendingPathComponent("Ink.pdf")) == annotated)
    #expect(desk.local.files.map(\.name) == ["Ink.pdf"])
    let afterCopy = try await reader.entries()
    #expect(afterCopy.sorted(by: PaperEntry.byName) == desk.index)
    #expect(try await reader.currentBytes(ink) == annotated)
    #expect(defaults.dictionary(forKey: desk.syncSettingsKey) == nil)
    #expect(try fm.contentsOfDirectory(atPath: backups.url.path).isEmpty)

    // A new member after confirmation prevents any deletion.
    try await reader.uploadNew(original, to: base + "/New.pdf")
    await #expect(throws: PaperError.self) { try await reader.removeAfterBackup(tree, into: backups) }
    #expect(try await reader.currentBytes(ink) == annotated)
    let next = try await reader.lookup(base + "/New.pdf")
    try await reader.removeAfterBackup(try await reader.tree(next), into: backups)
    #expect(try Data(contentsOf: backups.url.appendingPathComponent("New.pdf")) == original)
    #expect(try await reader.entries().allSatisfy { $0.id != next.id })
    #expect(try await reader.currentBytes(ink) == annotated)

    // Simulate a concurrent change after the backup, before its verification.
    let reviewed = try await reader.tree(folder)
    let unsafe = try directory("Stale")
    await #expect(throws: PaperError.self) {
        try await reader.removeAfterBackup(reviewed, into: unsafe) { n, total, _ in
            if n == total {
                _ = try? await reader.replaceChecked(original, entry: ink, matching: Wire.digest(annotated))
            }
        }
    }
    #expect(try await reader.currentBytes(ink) == original)
    #expect(try Data(contentsOf: unsafe.url.appendingPathComponent(folder.name + "/Part/Ink.pdf")) == annotated)
    _ = try await reader.replaceChecked(annotated, entry: ink, matching: Wire.digest(original))
    desk.device.move(to: ink.parent)
    desk.open(ink, on: .reader)
    #expect(desk.preview?.file.id == ink.id)
    desk.sheet = .remove(.reader, folder)
    let vault = root.appendingPathComponent("PaperDesk Backups/Deleted", isDirectory: true)
    desk.removeFromReader(try await reader.tree(folder), session: reader, backups: vault)
    try await waitForSync(desk)
    let batch = try #require(desk.backupFolder)
    #expect(batch.deletingLastPathComponent().path == vault.path)
    #expect(try Data(contentsOf: batch.appendingPathComponent(folder.name + "/Part/Ink.pdf")) == annotated)
    #expect(desk.preview == nil && desk.remote == "Document" && desk.sheet == nil)
    #expect(desk.index.allSatisfy { $0.path != base && !$0.path.hasPrefix(base + "/") })
    #expect(try await reader.entries().allSatisfy { $0.path != base && !$0.path.hasPrefix(base + "/") })
    #expect(try Data(contentsOf: left.url.appendingPathComponent("Ink.pdf")) == annotated)
}

@MainActor private func verifyFolderDrop(_ reader: Reader, original: Data, annotated: Data) async throws {
    let id = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: id))
    defer { defaults.removePersistentDomain(forName: id) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
    let book = root.appendingPathComponent("资料 + 教材", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["A", "B"] {
        let folder = book.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try original.write(to: folder.appendingPathComponent("同名.PDF"))
    }
    let extra = root.appendingPathComponent("笔迹.pdf")
    try annotated.write(to: extra)
    let target = "Document/Drop-" + id
    let prior = target + "/资料 + 教材/A/同名.PDF"
    try await reader.uploadNew(annotated, to: prior)
    let synced = root.appendingPathComponent("Linked", isDirectory: true)
    try FileManager.default.createDirectory(at: synced, withIntermediateDirectories: false)
    let linkedTarget = "Document/Synced-" + id
    try await reader.ensureFolder(linkedTarget)
    let desk = Desk(defaults: defaults)
    desk.attach(reader, serial: "drop", entries: try await reader.entries())
    try desk.configureLink(local: synced, remote: linkedTarget)
    try await waitForSync(desk)
    let originalLink = try #require(desk.link)
    desk.device.move(to: "Document")
    desk.showLocal(book)
    await desk.listing?.value
    #expect(desk.accept([book, extra], send: true, to: target))
    let request = try #require(desk.pending)
    let plan = SendPlan(request.urls, to: request.target, existing: desk.index)
    #expect(plan.uploads.map(\.relativePath) == ["资料 + 教材/B/同名.PDF", "笔迹.pdf"])
    #expect(plan.items.compactMap(\.skip) == ["设备已有"])
    #expect(try await reader.entries().count == desk.index.count)
    desk.transfer(plan)
    try await waitForSync(desk)
    #expect(desk.directory == book && desk.remote == "Document" && desk.link == originalLink)
    #expect(try FileManager.default.contentsOfDirectory(atPath: synced.path).isEmpty)
    #expect(defaults.dictionary(forKey: desk.syncSettingsKey) == nil)
    for (path, expected) in [(prior, annotated), (target + "/资料 + 教材/B/同名.PDF", original),
                             (target + "/笔迹.pdf", annotated)] {
        let file = try #require(desk.index.first(where: { $0.path == path }))
        #expect(try await reader.currentBytes(file) == expected)
    }
    #expect(SendPlan(request.urls, to: target, existing: desk.index).uploads.isEmpty)
    let notes = try await reader.lookup(target + "/笔迹.pdf")
    let download = root.appendingPathComponent("另存", isDirectory: true)
    try FileManager.default.createDirectory(at: download, withIntermediateDirectories: false)
    desk.sheet = .download(notes)
    desk.download(try await reader.tree(notes), into: try DiskItem(download, folder: true), from: reader)
    try await waitForSync(desk)
    #expect(try Data(contentsOf: download.appendingPathComponent("笔迹.pdf")) == annotated)
    #expect(desk.directory == book && desk.link == originalLink && desk.remote == "Document")
    #expect(try FileManager.default.contentsOfDirectory(atPath: synced.path).isEmpty)
    #expect(desk.syncWarning(for: notes, on: .reader) == nil)
    #expect(desk.syncWarning(for: try await reader.lookup(linkedTarget), on: .reader) != nil)
    let stale = ReaderFolder(path: target, id: "previous-folder-id")
    await #expect(throws: PaperError.self) {
        try await reader.uploadNew(original, to: target + "/New/Unsafe.pdf", under: stale)
    }
    #expect(try await reader.entries().allSatisfy { !$0.path.hasPrefix(target + "/New") })
    desk.disconnect()
    desk.attach(reader, serial: "drop", entries: try await reader.entries())
    try await waitForSync(desk)
    #expect(desk.link == originalLink && desk.directory == synced && desk.remote == linkedTarget)
}

@MainActor
private func verifyAutomaticConnection(_ initial: Reader, identity: PaperIdentity, serial: String,
                                       original: Data, edited: Data, annotated: Data) async throws {
    let id = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: id))
    defer { defaults.removePersistentDomain(forName: id) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
    let local = root.appendingPathComponent("Local", isDirectory: true)
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = IdentityStore(root: root.appendingPathComponent("Support"))
    try store.save(identity, for: serial)
    let file = local.appendingPathComponent("Notes.pdf")
    let remote = "Document/Auto-" + id
    let path = remote + "/Notes.pdf"
    try await initial.uploadNew(original, to: path)
    let item = try await initial.lookup(path)
    let previous = Desk(defaults: defaults)
    previous.attach(initial, serial: serial, entries: try await initial.entries())
    try previous.configureLink(local: local, remote: remote)
    try await waitForSync(previous)
    previous.disconnect()
    _ = try await initial.replaceChecked(edited, entry: item, matching: Wire.digest(original))

    // Simulate a changed address and the single last-host preference in older builds.
    defaults.set("old.local", forKey: "readerHost")
    let search = SavedReaderSearch(store: { store }, discover: { ["127.0.0.1"] }, identify: { address in
        if address.host == "old.local" { return "UNPAIRED" }
        return try await Registration(address).serialNumber()
    })
    let monitor = AutoConnect(search: search)
    let desk = Desk(defaults: defaults, autoConnect: monitor)
    monitor.start(desk)
    monitor.start(desk)
    await monitor.attempt?.value
    try await waitForSync(desk)
    let session = try #require(desk.reader)
    #expect(desk.deviceID == serial && desk.remote == remote)
    #expect(desk.lastHost == "127.0.0.1")
    #expect(desk.savedHosts == [Wire.digest(Data(serial.utf8)): "127.0.0.1"])
    #expect(try Data(contentsOf: file) == edited)

    // A healthy session must not download all documents again at every tick.
    _ = try await session.replaceChecked(annotated, entry: item, matching: Wire.digest(edited))
    monitor.tick(desk)
    await monitor.attempt?.value
    #expect(desk.reader === session && !desk.busy)
    #expect(try Data(contentsOf: file) == edited)

    // Expire the live session. Recover and sync without closing an unrelated local book.
    let book = root.appendingPathComponent("Reading.pdf")
    try original.write(to: book)
    desk.showLocal(root, root: false, select: book.path)
    await desk.listing?.value
    let version = desk.previewVersion
    try await initial.authenticate()
    monitor.tick(desk)
    await monitor.attempt?.value
    try await waitForSync(desk)
    #expect(desk.connected && desk.reader !== session)
    #expect(try Data(contentsOf: file) == annotated)
    #expect(desk.preview?.file.path == book.path && desk.previewVersion == version)

    // Conflicts remain accessible from the status bar without a surprise sheet.
    try original.write(to: file)
    try await initial.authenticate()
    _ = try await initial.replaceChecked(edited, entry: item, matching: Wire.digest(annotated))
    monitor.tick(desk)
    await monitor.attempt?.value
    try await waitForSync(desk)
    #expect(desk.conflicts.count == 1 && desk.sheet == nil)
    #expect(try Data(contentsOf: file) == original)
    desk.disconnect()
    monitor.tick(desk)
    #expect(monitor.attempt == nil && !desk.connected)
}

private func verifyReplacedRoot(_ reader: Reader, pdf: Data) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try pdf.write(to: root.appendingPathComponent("ShouldStayLocal.pdf"))
    let path = "Document/Folder-\(UUID().uuidString)"
    let old = PaperEntry(id: "old", path: path, isFolder: true)
    let link = try FolderLink(local: root, remote: path, entries: [old])
    let scope = FolderSync(local: root, remote: path, deviceID: "test")
    // The snapshot predates the device replacing the folder at this exact path.
    try await reader.ensureFolder(path)
    await #expect(throws: (any Error).self) {
        try await scope.reconcile(link: link, entries: [old], peer: .device(reader))
    }
    #expect(try await reader.entries().allSatisfy { !$0.path.hasPrefix(path + "/") })
}

@MainActor
private func verifyInkExport(_ reader: Reader, source: Data) async throws -> Data {
    let doc = try #require(PDFDocument(data: source))
    let page = try #require(doc.page(at: 0))
    let body = try #require(page.string)
    #expect(body.contains("PaperDesk loopback document"))
    for offset in [0, 80] {
        let stroke = PDFAnnotation(bounds: CGRect(x: 40, y: 250 + offset, width: 120, height: 48),
                                   forType: .ink, withProperties: nil)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 4, y: 4))
        path.line(to: NSPoint(x: 76, y: 42))
        stroke.add(path)
        page.addAnnotation(stroke)
    }
    let bytes = try #require(doc.dataRepresentation())
    let name = "Document/Ink/\(UUID().uuidString).pdf"
    try await reader.uploadNew(bytes, to: name)
    let item = try await reader.lookup(name)
    let output = FileManager.default.temporaryDirectory.appendingPathComponent(item.name)
    defer { try? FileManager.default.removeItem(at: output) }
    try await reader.saveLatest(item, to: output)
    let exported = try Data(contentsOf: output)
    #expect(exported == bytes)
    let copy = try #require(PDFDocument(data: exported))
    let copyPage = try #require(copy.page(at: 0))
    let strokes = copyPage.annotations.filter { $0.type == "Ink" }
    try #require(strokes.count == 2)
    #expect(try await MarkedPage.collect(copy).first?.inkCount == 2)
    #expect(strokes.allSatisfy { $0.paths?.count == 1 })
    // Edit an in-memory copy only. PaperDesk's transfer path never removes annotations.
    copyPage.removeAnnotation(strokes[0])
    let revised = try #require(copy.dataRepresentation())
    let reopened = try #require(PDFDocument(data: revised))
    let edited = try #require(reopened.page(at: 0))
    #expect(edited.string == body)
    #expect(edited.annotations.filter { $0.type == "Ink" }.count == 1)
    #expect(try await MarkedPage.collect(reopened).first?.inkCount == 1)
    #expect(edited.annotations.contains { $0.contents == "Fresh ink test note" })
    #expect(try Data(contentsOf: output) == bytes)
    #expect(try await reader.currentBytes(item) == bytes)
    return bytes
}

@MainActor
private func verifyReconnect(_ reader: Reader, original: Data, edited: Data, annotated: Data) async throws {
    let id = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: id))
    defer { defaults.removePersistentDomain(forName: id) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let local = folder.appendingPathComponent("Test.pdf")
    try original.write(to: local)
    let remote = "Document/Test-\(id)"
    try await reader.ensureFolder(remote)
    let first = Desk(defaults: defaults)
    let entries = try await reader.entries()
    first.attach(reader, serial: "reader-A", entries: entries)
    defaults.set(["local": folder.path, "remote": remote], forKey: first.syncSettingsKey)
    first.disconnect()
    first.attach(reader, serial: "reader-A", entries: entries)
    #expect(first.link == nil && !first.busy)
    try first.configureLink(local: folder, remote: remote)
    try await waitForSync(first)
    let doc = try await reader.lookup(remote + "/Test.pdf")
    #expect(try await reader.download(doc) == original)
    first.disconnect()

    let desk = Desk(defaults: defaults)
    desk.attach(reader, serial: "reader-B", entries: entries)
    #expect(desk.link == nil && !desk.busy)
    desk.disconnect()
    try await reader.uploadNew(annotated, to: remote + "/Class/Ink.pdf")
    try edited.write(to: local)
    desk.attach(reader, serial: "reader-A", entries: try await reader.entries())
    try await waitForSync(desk)
    #expect(desk.directory?.path == folder.path)
    #expect(desk.remote == remote)
    #expect(try Data(contentsOf: folder.appendingPathComponent("Class/Ink.pdf")) == annotated)
    #expect(try await reader.download(doc) == edited)
    desk.disconnect()

    try original.write(to: local)
    _ = try await reader.replaceChecked(annotated, entry: doc, matching: Wire.digest(edited))
    let another = folder.appendingPathComponent("A.pdf")
    try edited.write(to: another)
    try await reader.uploadNew(original, to: remote + "/A.pdf")
    desk.attach(reader, serial: "reader-A", entries: try await reader.entries())
    try await waitForSync(desk)
    #expect(desk.sheet == .conflicts)
    #expect(desk.conflicts.map(\.id) == ["A.pdf", "Test.pdf"])
    // Handle the second item while the first stays pending.
    let pending = try #require(desk.conflicts.last)
    #expect(pending.reason == .both)
    #expect(try Data(contentsOf: local) == original)
    #expect(try await reader.download(doc) == annotated)
    desk.locate(pending)
    try await waitForSync(desk)
    #expect(desk.local.current?.path == local.path)
    #expect(desk.device.current?.id == doc.id)
    #expect(desk.preview == nil && desk.conflicts.count == 2)
    desk.synchronizeLink(resolution: (pending, .reader))
    try await waitForSync(desk)
    #expect(desk.conflicts.map(\.id) == ["A.pdf"] && desk.sheet == .conflicts)
    #expect(try Data(contentsOf: local) == annotated)
    let saved = try #require(desk.backupFolder)
    #expect(try Data(contentsOf: saved.appendingPathComponent("Test.pdf")) == original)
    let remaining = try #require(desk.conflicts.first)
    desk.synchronizeLink(resolution: (remaining, .keepBoth))
    try await waitForSync(desk)
    #expect(desk.conflicts.isEmpty && desk.sheet == nil)
    #expect(try Data(contentsOf: another) == edited)
    let copy = try #require(desk.backupFolder)
    #expect(try Data(contentsOf: copy.appendingPathComponent("A.pdf")) == original)
    desk.unlinkFolder()
    desk.disconnect()
    desk.attach(reader, serial: "reader-A", entries: try await reader.entries())
    #expect(desk.link == nil && !desk.busy)
    #expect(try Data(contentsOf: local) == annotated)
}

@MainActor
private func waitForSync(_ desk: Desk) async throws {
    for _ in 0..<500 where desk.busy { try await Task.sleep(for: .milliseconds(20)) }
    try #require(!desk.busy)
    try #require(desk.error == nil)
}
