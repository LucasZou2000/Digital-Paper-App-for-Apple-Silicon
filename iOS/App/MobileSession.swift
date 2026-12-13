import Foundation
import Combine

/// The phone owns one foreground operation at a time. Browsing never fetches a PDF.
@MainActor final class MobileSession: ObservableObject {
    enum Prompt: Identifiable {
        case upload(SingleUpload)
        case error(String)
        var id: String {
            switch self {
            case .upload(let file): file.id.uuidString
            case .error(let text): text
            }
        }
    }

    @Published var host: String
    @Published var remember = true
    @Published var path: [PaperEntry] = []
    @Published var prompt: Prompt?
    @Published var export: StagedPDF?
    @Published var notice: String?
    @Published private(set) var reader: Reader?
    @Published private(set) var entries: [PaperEntry] = []
    @Published private(set) var activity: String?
    @Published private(set) var awaitingPIN = false
    @Published private(set) var canPairAgain = false
    private var pairing: (registration: Registration, serial: String, address: ReaderAddress)?
    private var task: Task<Void, Never>?
    private var store: IdentityStore?
    private let defaults: UserDefaults
    private var triedReconnect = false

    init(defaults: UserDefaults = .standard, store: IdentityStore? = nil) {
        self.defaults = defaults
        self.store = store
        host = defaults.string(forKey: "lastReader") ?? ""
    }

    var busy: Bool { activity != nil }
    var connected: Bool { reader != nil }

    func reconnectOnce() {
        guard !triedReconnect else { return }
        triedReconnect = true
        if !host.isEmpty { connect(reconnect: true) }
    }

    private func records() throws -> IdentityStore {
        if let store { return store }
        let live = try IdentityStore.live
        store = live
        return live
    }

    func connect(forcePair: Bool = false, reconnect: Bool = false) {
        guard !connected, !awaitingPIN else { return }
        perform("正在连接电子纸…") {
            self.canPairAgain = false
            let address = try ReaderAddress(self.host)
            let registration = Registration(address)
            let serial = try await registration.serialNumber()
            try Task.checkCancellation()
            self.canPairAgain = true
            if !forcePair, let saved = try self.records().read(serial) {
                try await self.signIn(address, serial: serial, identity: saved, save: false)
            } else if reconnect {
                self.notice = "未找到这台电子纸的配对记录，请确认设备后连接。"
            } else {
                try await registration.begin()
                self.pairing = (registration, serial, address)
                self.awaitingPIN = true
            }
        }
    }

    func pair(_ code: String) {
        guard !busy, let pending = pairing else { return }
        let pin = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pin.isEmpty else { return }
        perform("正在核对配对码…") {
            defer { self.pairing = nil; self.awaitingPIN = false }
            let identity = try await pending.registration.complete(pin: pin)
            try await self.signIn(pending.address, serial: pending.serial, identity: identity, save: self.remember)
        }
    }

    func cancelPairing() {
        guard !busy, let pending = pairing else { return }
        pairing = nil
        awaitingPIN = false
        perform("正在结束配对…") { await pending.registration.cancel() }
    }

    private func signIn(_ address: ReaderAddress, serial: String, identity: PaperIdentity, save: Bool) async throws {
        let connection = Reader(address, identity: identity)
        let list = try await connection.initialEntries()
        try Task.checkCancellation()
        if save { try records().save(identity, for: serial) }
        host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if remember { defaults.set(host, forKey: "lastReader") }
        else { defaults.removeObject(forKey: "lastReader") }
        entries = list.sorted(by: PaperEntry.byName)
        canPairAgain = false
        reader = connection
    }

    func disconnect() {
        guard !busy else { return }
        reader = nil
        entries = []
        path = []
        export = nil
        notice = nil
    }

    func contents(of folder: PaperEntry?, matching query: String) -> [PaperEntry] {
        let parent = folder?.path ?? "Document"
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { $0.parent == parent && (search.isEmpty || $0.name.localizedStandardContains(search)) }
    }

    func refresh() async {
        guard !busy, let reader else { return }
        perform("正在刷新目录…") {
            let new = try await reader.entries()
            let folders = Dictionary(uniqueKeysWithValues: new.filter(\.isFolder).map { ($0.id, $0.path) })
            let valid = self.path.prefix { folders[$0.id] == $0.path }
            if valid.count != self.path.count {
                self.path = Array(valid)
                self.notice = "目录已变化，已返回上级文件夹。"
            }
            self.entries = new.sorted(by: PaperEntry.byName)
        }
        await task?.value
    }

    func importPDF(_ url: URL, in folder: PaperEntry?) {
        guard connected, path.last == folder else { return }
        let destination = ReaderFolder(path: folder?.path ?? "Document", id: folder?.id)
        let existing = entries
        perform("正在从「文件」读取 PDF…") {
            let draft = try await Self.prepare(url, in: destination, entries: existing)
            self.prompt = .upload(draft)
        }
    }

    // File providers may materialize an iCloud file in this coordinated read.
    // Drop the scoped URL as soon as the immutable upload body is ready.
    nonisolated private static func prepare(_ url: URL, in folder: ReaderFolder,
                                           entries: [PaperEntry]) async throws -> SingleUpload {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        var issue: NSError?
        var result: Result<SingleUpload, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &issue) { local in
            result = Result {
                try SingleUpload(file: local, originalName: url.lastPathComponent, folder: folder, entries: entries)
            }
        }
        if let issue { throw issue }
        guard let result else { throw PaperError("文件提供方没有返回 PDF，请重新选择。") }
        return try result.get()
    }

    func upload(_ item: SingleUpload) {
        guard let reader, !busy else { return }
        guard item.folder.path == (path.last?.path ?? "Document"), item.folder.id == path.last?.id else {
            prompt = .error("目标目录已改变，请重新选择文件。")
            return
        }
        perform("正在上传并回读核对，请保持前台…") {
            let saved = try await reader.uploadSingle(item)
            self.entries.removeAll { $0.id == saved.id || $0.path == saved.path }
            self.entries.append(saved)
            self.entries.sort(by: PaperEntry.byName)
            self.notice = "已上传并核对 · " + saved.name
        }
    }

    func download(_ item: PaperEntry) {
        guard let reader, !item.isFolder, entries.contains(item) else { return }
        perform("正在下载「\(item.name)」…") { self.export = try await reader.exportPDF(item) }
    }

    private func perform(_ label: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        activity = label
        notice = nil
        task = Task {
            defer { activity = nil; task = nil }
            do { try await operation() }
            catch let error as URLError {
                prompt = .error(error.localizedDescription + "\n请解锁电子纸，确认两台设备在同一 Wi-Fi，并允许 PaperDesk 访问本地网络。")
            } catch { prompt = .error(error.localizedDescription) }
        }
    }
}
