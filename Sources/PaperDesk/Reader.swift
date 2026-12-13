import Foundation

// Endpoint and message conventions follow dpt-rp1-py (see THIRD_PARTY_NOTICES.md).
actor Registration {
    private let http: Channel
    private var pending: PairingExchange?

    init(_ address: ReaderAddress) { http = Channel(address) }

    func serialNumber(timeout: TimeInterval = 7) async throws -> String {
        struct Info: Decodable { let serial_number: String }
        let reply = try await http.call("GET", "/register/information", timeout: timeout)
        let serial = try reply.decoded(Info.self).serial_number
        guard !serial.isEmpty, serial.count <= 128 else { throw PaperError("没有收到电子纸的设备编号。") }
        return serial
    }

    func begin() async throws {
        await cancel()
        do {
            let pin = try await http.call("POST", "/register/pin").decoded([String: String].self)
            var exchange = try PairingExchange(pinReply: pin)
            let reply = try await http.call("POST", "/register/hash", body: JSONEncoder().encode(exchange.hashRequest))
            try exchange.validate(hashReply: reply.decoded([String: String].self))
            pending = exchange
        } catch {
            await cancel()
            throw error
        }
    }

    func complete(pin: String) async throws -> PaperIdentity {
        guard var exchange = pending else { throw PaperError("请先请求配对码。") }
        pending = nil
        do {
            let message = try exchange.certificateRequest(pin: pin)
            let reply = try await http.call("POST", "/register/ca", body: JSONEncoder().encode(message))
            let result = try exchange.finish(certificateReply: reply.decoded([String: String].self))
            try await http.call("POST", "/register", body: JSONEncoder().encode(result.request))
            await cancel()
            return result.identity
        } catch {
            await cancel()
            throw error
        }
    }

    func cancel() async {
        pending = nil
        // A dismissed pairing sheet cancels its caller. Let the short cleanup
        // request finish independently so the PIN prompt can disappear too.
        await Task {
            _ = try? await http.call("PUT", "/register/cleanup", timeout: 4)
        }.value
    }
}

/// Both a one-time drop and a linked sync can pin the selected parent, even
/// when some directories below it still have to be created.
struct ReaderFolder: Sendable {
    let path: String
    let id: String?
}

#if os(macOS)
private extension FolderLink {
    var destination: ReaderFolder { ReaderFolder(path: remote, id: folderID) }
}
#endif

actor Reader {
    private let http: Channel
    private let identity: PaperIdentity
    private var cookie: String?
    private var login: Task<Void, Error>?
    #if os(macOS)
    private var pngOnly = false
    nonisolated let previews = PreviewCache()
    #endif

    init(_ address: ReaderAddress, identity: PaperIdentity) {
        self.identity = identity
        http = Channel(address, certificate: identity.certificate)
    }

    // No other request shares a new session yet. Keep these requests in the
    // caller's task so opening the manual connection dialog can cancel them.
    func initialEntries() async throws -> [PaperEntry] {
        try Task.checkCancellation()
        try await signIn()
        return try await entries()
    }

    func checkSession() async throws {
        guard let cookie else { throw PaperError("电子纸尚未登录。") }
        // Resolve a single root entry. Do not renew an expired session here:
        // a fresh connection should trigger the saved folder sync once.
        do {
            try await http.call("GET", "/resolve/entry/path/Document", cookie: cookie, timeout: 5)
        } catch let error as HTTPFailure where [400, 404, 405, 501].contains(error.status) {
            // A firmware without root lookup can still return its document index.
            try await http.call("GET", "/documents2?entry_type=all", cookie: cookie, timeout: 12)
        }
    }

    func authenticate() async throws {
        // Refresh and screen capture can race after the device wakes up. Share one
        // nonce exchange so that a second challenge cannot invalidate the first.
        if let login { return try await login.value }
        let task = Task { try await signIn() }
        login = task
        defer { login = nil }
        try await task.value
    }

    private func signIn() async throws {
        struct Challenge: Decodable { let nonce: String }
        let challenge = try await http.call("GET", "/auth/nonce/\(identity.clientID)").decoded(Challenge.self)
        let body = ["client_id": identity.clientID, "nonce_signed": try identity.signature(for: challenge.nonce)]
        let response = try await http.call("PUT", "/auth", body: JSONEncoder().encode(body))
        cookie = try Wire.sessionCookie(from: response.http.value(forHTTPHeaderField: "Set-Cookie"))
    }

    @discardableResult
    private func send(_ method: String, _ path: String, body: Data? = nil, upload: URL? = nil, type: String = "application/json",
                      timeout: TimeInterval? = nil, pdf: PDFSink? = nil) async throws -> Reply {
        guard let cookie else { throw PaperError("请先连接电子纸。") }
        try Task.checkCancellation()
        do {
            return try await http.call(method, path, cookie: cookie, body: body, upload: upload,
                                       type: type, timeout: timeout, pdf: pdf)
        } catch let error as HTTPFailure where method == "GET" && error.status == 401 {
            // Retry only a read, exactly once. A write or delete may already have taken effect.
            try Task.checkCancellation()
            if self.cookie == cookie { try await authenticate() }
            try Task.checkCancellation()
            return try await http.call(method, path, cookie: self.cookie, timeout: timeout, pdf: pdf)
        }
    }

    func entries() async throws -> [PaperEntry] {
        let all = try await send("GET", "/documents2?entry_type=all").decoded(EntryList.self)
        var items = all.entries
        if all.truncated {
            // Some firmware truncates a large flat list. Never plan a sync against a partial result.
            let root = try await lookup("Document")
            items = [root]
            var pending = [root.id]
            var seen: Set<String> = [root.id]
            while let id = pending.popLast() {
                let children = try await send("GET", "/folders/\(id)/entries2").decoded(EntryList.self)
                guard !children.truncated else { throw PaperError("设备没有返回完整目录，已停止读取。") }
                for child in children.entries {
                    guard seen.insert(child.id).inserted else { throw PaperError("设备返回了重复的目录项。") }
                    items.append(child)
                    if child.isFolder { pending.append(child.id) }
                }
            }
        }
        guard Set(items.map(\.path)).count == items.count, Set(items.map(\.id)).count == items.count else {
            throw PaperError("设备目录中出现重名或重复编号，请刷新后重试。")
        }
        return items.filter { $0.path != "Document" }
    }

    func lookup(_ path: String) async throws -> PaperEntry {
        guard PaperEntry.validPath(path) else { throw PaperError("电子纸路径不合法。") }
        let reply = try await send("GET", "/resolve/entry/path/" + Wire.encode(path))
        let result = try reply.decoded(PaperEntry.self)
        guard result.path == path else { throw PaperError("设备返回的路径不匹配，操作已停止。") }
        return result
    }

    /// Single-file transfers are deliberately independent of the desktop sync engine.
    func exportPDF(_ entry: PaperEntry) async throws -> StagedPDF {
        guard !entry.isFolder, PaperEntry.validID(entry.id) else { throw PaperError("请选择一份 PDF。") }
        let current = try await lookup(entry.path)
        guard current.id == entry.id, !current.isFolder else {
            throw PaperError("电子纸上的文档已更换，请刷新后重试。")
        }
        let output = try StagedPDF(current.name)
        let handle = try FileHandle(forWritingTo: output.url)
        defer { try? handle.close() }
        let stream = PDFStream(file: handle)
        try await receive(current, into: stream)
        _ = try stream.digest()
        try handle.synchronize()
        try Task.checkCancellation()
        return output
    }

    private func receive(_ file: PaperEntry, into stream: PDFStream) async throws {
        let sink = PDFSink(limit: nil) { try stream.append($0) }
        try await send("GET", "/documents/\(file.id)/file", timeout: 90, pdf: sink)
        try Task.checkCancellation()
    }

    func uploadSingle(_ item: SingleUpload) async throws -> PaperEntry {
        let root = try await checkedRoot(item.folder)
        try await requireMissing(item.path, name: item.name)
        if item.folder.id != nil { _ = try await checkedRoot(item.folder) }
        try item.checkBody()
        let fields = ["file_name": item.name, "parent_folder_id": root.id, "document_source": ""]
        try Task.checkCancellation()
        return try await Self.finishWrite { [self] in
            do {
                let id = try await createDocument(fields, upload: item.body.url, boundary: item.boundary)
                let saved = try await lookup(item.path)
                guard saved.id == id, !saved.isFolder else { throw PaperError("设备返回的文档编号不符。") }
                let check = PDFStream()
                try await receive(saved, into: check)
                guard check.count == item.bytes, try check.digest() == item.digest else {
                    throw PaperError("回读内容与原文件不一致。")
                }
                return saved
            } catch {
                throw PaperError("无法确认上传结果，请先刷新目录检查「\(item.name)」。\n" + error.localizedDescription)
            }
        }
    }

    private func checkedRoot(_ folder: ReaderFolder) async throws -> PaperEntry {
        let root = try await lookup(folder.path)
        guard root.isFolder, folder.path == "Document" || root.id == folder.id else {
            throw PaperError("电子纸目标目录已被替换，已停止写入。请重新选择目录。")
        }
        return root
    }

    private func requireMissing(_ path: String, name: String) async throws {
        do {
            _ = try await lookup(path)
            throw PaperError("电子纸已有「\(name)」，未覆盖。请更名后重试。")
        } catch let failure as HTTPFailure where failure.status == 404 {
            // A confirmed missing path is the only reason to create a document.
        }
    }

    // Honour cancellation before a mutation. Once it starts, let this file
    // finish, including verification, even if the user stops the rest of the batch.
    static func finishWrite<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await Task { try await work() }.value
    }

    private func createDocument(_ fields: [String: String], body: Data? = nil, upload: URL? = nil,
                                boundary: String) async throws -> String {
        struct Created: Decodable { let document_id: String }
        let record = try await send("POST", "/documents2", body: JSONEncoder().encode(fields))
        let id = try record.decoded(Created.self).document_id
        guard PaperEntry.validID(id) else { throw PaperError("设备未返回有效的新文件编号。") }
        try await send("PUT", "/documents/\(id)/file", body: body, upload: upload,
                       type: "multipart/form-data; boundary=\(boundary)", timeout: 90)
        return id
    }
}

#if os(macOS)
extension Reader {
    func preview(_ file: PaperEntry) async throws -> Data {
        guard !file.isFolder, PaperEntry.validID(file.id) else { throw PaperError("请选择 PDF 文件。") }
        return try await previews.load(file) { sink in
            try await self.send("GET", "/documents/\(file.id)/file", timeout: 90, pdf: sink)
        }
    }

    func download(_ file: PaperEntry) async throws -> Data {
        guard !file.isFolder, PaperEntry.validID(file.id) else { throw PaperError("请选择 PDF 文件。") }
        let spool = try PDFSpool()
        let sink = PDFSink(limit: nil) { try spool.append($0) }
        try await send("GET", "/documents/\(file.id)/file", timeout: 90, pdf: sink)
        try Task.checkCancellation()
        return try spool.finish()
    }

    // Neither export nor sync may use the preview cache or re-render pages.
    func currentBytes(_ file: PaperEntry) async throws -> Data {
        let latest = try await lookup(file.path)
        guard latest.id == file.id, !latest.isFolder else {
            throw PaperError("电子纸上的文档已更换，请先刷新。")
        }
        return try await download(latest)
    }

    func tree(_ selected: PaperEntry) async throws -> DeviceTree {
        let index = selected.isFolder ? try await entries() : [try await lookup(selected.path)]
        return try DeviceTree(selected, index: index)
    }

    private func requireCurrent(_ selection: DeviceTree) async throws {
        guard try await tree(selection.root) == selection else {
            throw PaperError("电子纸上的内容已变化，请刷新并重新确认。")
        }
    }

    func copyToMac(_ selection: DeviceTree, into directory: DiskItem,
                   progress: DeviceTree.Progress = { _, _, _ in }) async throws -> DeviceTree.Copy {
        try await requireCurrent(selection)
        return try await selection.copy(into: directory, read: { entry in
            let bytes = try await self.currentBytes(entry)
            self.previews.invalidate(entry.id)
            return bytes
        }, progress: progress)
    }

    // Never called by transfer or sync. Only issue a single DELETE after
    // verifying the backup and rechecking the membership of the reviewed tree.
    func removeAfterBackup(_ selection: DeviceTree, into batch: DiskItem,
                           progress: DeviceTree.Progress = { _, _, _ in }) async throws {
        let root = selection.root
        let copy = try await copyToMac(selection, into: batch) { n, total, name in
            await progress(n, total * 2, "备份 · " + name)
        }
        try await selection.verifyBackup(copy, read: { try await self.currentBytes($0) }) { n, total, name in
            await progress(n + total, total * 2, "核对 · " + name)
        }
        try await requireCurrent(selection)
        let current = try await lookup(root.path)
        guard current.id == root.id, current.isFolder == root.isFolder, current.path != "Document" else {
            throw PaperError("电子纸项目已被替换，未删除。")
        }
        let endpoint = (root.isFolder ? "/folders/" : "/documents/") + root.id
        try await Self.finishWrite { [self] in
            defer { previews.clear() }
            do {
                try await send("DELETE", endpoint, timeout: 90)
                do {
                    _ = try await lookup(root.path)
                } catch let failure as HTTPFailure where failure.status == 404 { return }
            } catch {
                throw PaperError("删除未能确认，请先刷新电子纸目录。已保留本机备份。\n" + error.localizedDescription)
            }
            throw PaperError("设备上的同名项目仍然存在。已保留备份，没有重试删除。")
        }
    }

    func saveLatest(_ file: PaperEntry, to url: URL) async throws {
        guard url.isFileURL, !FileManager.default.fileExists(atPath: url.path) else {
            throw PaperError("为保留原稿，副本需要使用新的文件名。")
        }
        let bytes = try await currentBytes(file)
        previews.invalidate(file.id)
        try Task.checkCancellation()
        try Wire.writeNewPDF(bytes, to: url)
    }

    func open(_ file: PaperEntry, page: Int) async throws {
        guard !file.isFolder, page >= 1 else { throw PaperError("请选择 PDF 页面。") }
        let json = try JSONSerialization.data(withJSONObject: ["document_id": file.id, "page": page])
        try await send("PUT", "/viewer/controls/open2", body: json)
    }

    func screenshot() async throws -> Data {
        if !pngOnly {
            do {
                return try await send("GET", "/system/controls/screen_shot2?query=jpeg", timeout: 8).data
            } catch let failure as HTTPFailure where [400, 404, 405, 501].contains(failure.status) {
                pngOnly = true
            }
        }
        return try await send("GET", "/system/controls/screen_shot", timeout: 8).data
    }

    @discardableResult
    func ensureFolder(_ path: String, under root: ReaderFolder? = nil) async throws -> PaperEntry {
        guard PaperEntry.validPath(path) else { throw PaperError("不能创建这个文件夹。") }
        if let root, path == root.path { return try await checkedRoot(root) }
        do {
            let entry = try await lookup(path)
            guard entry.isFolder else { throw PaperError("同名文档占用了文件夹路径。") }
            return entry
        } catch let e as HTTPFailure where e.status == 404 && path != "Document" {
            let parent = try await ensureFolder((path as NSString).deletingLastPathComponent, under: root)
            let fields = ["folder_name": (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping,
                          "parent_folder_id": parent.id]
            try await send("POST", "/folders2", body: JSONEncoder().encode(fields))
            let entry = try await lookup(path)
            guard entry.isFolder else { throw PaperError("未能在设备上创建目录。") }
            return entry
        }
    }

    // Manual transfers and new files never overwrite a document.
    func uploadNew(_ pdf: Data, to path: String, under destination: ReaderFolder? = nil) async throws {
        _ = try await create(pdf, to: path, source: nil, destination: destination)
    }

    func createLinked(_ pdf: Data, to path: String, source: LinkedSource) async throws -> PaperEntry {
        let id = try await create(pdf, to: path, source: source)
        return try await Task { try await verifyWrite(pdf, path: path, expectedID: id) }.value
    }

    private func create(_ pdf: Data, to path: String, source: LinkedSource?,
                        destination: ReaderFolder? = nil) async throws -> String {
        guard PaperEntry.validPath(path), path.lowercased().hasSuffix(".pdf") else {
            throw PaperError("只能发送 PDF 文件。")
        }
        try Wire.validatePDF(pdf)
        let name = (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
        let parent = (path as NSString).deletingLastPathComponent
        let root = source?.link.destination ?? destination
        if let source, path != source.link.remote + "/" + source.action.relativePath {
            throw PaperError("上传目录已改变，请重新同步。")
        }
        if let root {
            guard path.hasPrefix(root.path + "/") else {
                throw PaperError("目标路径已改变，请重新检查发送清单。")
            }
            // A missing or replaced root must never be silently recreated.
            if parent != root.path, root.path != "Document" { _ = try await checkedRoot(root) }
        }
        let folder = try await ensureFolder(parent, under: root)
        try await requireMissing(path, name: name)
        let boundary = "PaperDesk-\(UUID().uuidString)"
        let data = Wire.multipart(filename: name, pdf: pdf, boundary: boundary)
        let fields = ["file_name": name, "parent_folder_id": folder.id, "document_source": ""]
        if let root, root.path != "Document" { _ = try await checkedRoot(root) }
        try source?.validate()
        return try await Self.finishWrite { [self] in
            try await createDocument(fields, body: data, boundary: boundary)
        }
    }

    func verifyWrite(_ bytes: Data, path: String, expectedID: String? = nil) async throws -> PaperEntry {
        let latest = try await lookup(path)
        guard !latest.isFolder, expectedID == nil || expectedID == latest.id,
              try await download(latest) == bytes else {
            throw PaperError("电子纸返回的内容与发送版本不同，未确认同步。请检查「\(path)」及备份。")
        }
        return latest
    }

    // Only linked sync can update an existing ID, after backing up the observed version.
    // The protocol has no atomic conditional write. Never retry the PUT or delete to recreate.
    func replaceChecked(_ bytes: Data, entry: PaperEntry, matching digest: String,
                        source: LinkedSource? = nil) async throws -> PaperEntry {
        try Wire.validatePDF(bytes)
        if let source { _ = try await checkedRoot(source.link.destination) }
        let boundary = "PaperDesk-\(UUID().uuidString)"
        let body = Wire.multipart(filename: entry.name, pdf: bytes, boundary: boundary)
        guard try await Wire.digest(currentBytes(entry)) == digest else {
            throw PaperError("电子纸上的「\(entry.name)」又有改动，未覆盖。请重新同步。")
        }
        try source?.validate()
        return try await Self.finishWrite { [self] in
            previews.invalidate(entry.id)
            defer { previews.invalidate(entry.id) }
            try await send("PUT", "/documents/\(entry.id)/file", body: body,
                           type: "multipart/form-data; boundary=\(boundary)", timeout: 90)
            return try await verifyWrite(bytes, path: entry.path, expectedID: entry.id)
        }
    }
}
#endif
