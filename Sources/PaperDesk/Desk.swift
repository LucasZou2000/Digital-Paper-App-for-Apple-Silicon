import SwiftUI
import CryptoKit
import UniformTypeIdentifiers

enum DeskSheet: Hashable, Identifiable {
    case connect, sync, newFolder, transfer, conflicts
    case download(PaperEntry), receive(PaperEntry, URL), remove(Shelf, PaperEntry)
    case syncFolder(Shelf, PaperEntry), compare
    var id: Self { self }
}

@MainActor final class Desk: ObservableObject {
    @Published var local = LibraryPane(.local)
    @Published var device = LibraryPane(.reader)
    @Published var localRoot: URL?
    @Published private(set) var directory: URL?
    @Published private(set) var reader: Reader?
    @Published private(set) var deviceID = ""
    @Published private(set) var preview: PreviewTarget?
    @Published private(set) var previewVersion = 0
    @Published var sheet: DeskSheet? {
        didSet { if sheet != nil { autoConnect.cancel() } }
    }
    @Published var error: String?
    @Published var taskLabel = ""
    @Published private(set) var stopping = false
    @Published var progress: Double?
    @Published var notice = "" { didSet { backupFolder = nil; downloadedItem = nil } }
    @Published private(set) var backupFolder: URL?
    @Published private(set) var downloadedItem: URL?
    @Published private(set) var link: FolderLink?
    @Published private(set) var conflicts: [SyncConflict] = []
    @Published var pending: SendRequest?
    @Published var sharing = false

    @Published private(set) var listing: Task<Void, Never>?
    private var job: Task<Void, Never>?
    private let defaults: UserDefaults
    private var linkKey: String { "linked." + syncSettingsKey }

    let autoConnect: AutoConnect
    private(set) var canReconnect = false
    var lastHost: String? { defaults.string(forKey: "readerHost") }
    var savedHosts: [String: String] { defaults.dictionary(forKey: "readerHosts") as? [String: String] ?? [:] }
    @Published var autoConnectEnabled: Bool {
        didSet {
            defaults.set(autoConnectEnabled, forKey: "autoConnect")
            if autoConnectEnabled { autoConnect.tick(self, requested: true) }
            else { autoConnect.cancel() }
        }
    }

    init(defaults: UserDefaults = .standard, autoConnect: AutoConnect? = nil) {
        self.defaults = defaults
        self.autoConnect = autoConnect ?? AutoConnect()
        autoConnectEnabled = defaults.object(forKey: "autoConnect") as? Bool ?? true
    }

    var busy: Bool { job != nil }
    var connected: Bool { reader != nil }
    var syncSettingsKey: String {
        "sync." + Data(SHA256.hash(data: Data(deviceID.utf8))).base64EncodedString()
    }
    var remote: String { device.folder }
    var index: [PaperEntry] { device.entries }
    var folders: [String] { ["Document"] + index.filter(\.isFolder).map(\.path).sorted() }
    var downloadSelection: PaperEntry? {
        if let preview { return preview.shelf == .reader ? preview.file : nil }
        return device.current
    }

    func canGoUp(_ shelf: Shelf) -> Bool {
        shelf == .reader ? remote != "Document" : directory != nil && directory?.path != localRoot?.path
    }

    func open(_ file: PaperEntry, on shelf: Shelf) {
        let pane = shelf == .local ? local : device
        guard let item = pane.files.first(where: { $0.id == file.id }) else { return }
        if item.isFolder {
            if shelf == .local {
                showLocal(URL(fileURLWithPath: item.path, isDirectory: true), root: false)
            } else {
                device.move(to: item.path)
            }
            return
        }
        guard PreviewPolicy.allows(item.size) else {
            error = PreviewPolicy.tooLarge.message
            return
        }
        if shelf == .local { local.selected = item.id }
        else {
            guard connected else { return }
            device.selected = item.id
        }
        preview = PreviewTarget(shelf: shelf, file: item)
    }

    func closePreview() { preview = nil }

    private func reconcilePreview(_ shelf: Shelf, reload: Bool = true) {
        guard let target = preview, target.shelf == shelf else { return }
        let pane = shelf == .local ? local : device
        guard let file = pane.entries.first(where: { $0.id == target.file.id && !$0.isFolder }) else {
            closePreview()
            return
        }
        guard PreviewPolicy.allows(file.size) else {
            closePreview()
            error = PreviewPolicy.tooLarge.message
            return
        }
        preview = PreviewTarget(shelf: shelf, file: file)
        if reload { previewVersion += 1 }
    }

    func showLocal(_ url: URL, root: Bool = true, select path: String? = nil,
                   refreshing: Bool = false, quiet: Bool = false) {
        listing?.cancel()
        let folder = url.standardizedFileURL
        listing = Task {
            defer { if !Task.isCancelled { listing = nil } }
            do {
                let entries = try await PaperEntry.readDirectory(folder)
                try Task.checkCancellation()
                if let path, !entries.contains(where: { $0.path == path && !$0.isFolder }) {
                    throw PaperError("无法打开这份 PDF。请确认文件存在且不是隐藏文件或符号链接。")
                }
                if refreshing {
                    guard directory == folder else { return }
                    local.replace(entries)
                    reconcilePreview(.local)
                    return
                }
                if root {
                    localRoot = folder
                    defaults.set(folder.path, forKey: "library")
                }
                directory = folder
                local.replace(entries, in: folder.path)
                if root || preview?.shelf == .local { closePreview() }
                if let path, let item = local.files.first(where: { $0.id == path }) {
                    local.selected = item.id
                    open(item, on: .local)
                }
            } catch {
                if !Task.isCancelled && !quiet { self.error = error.localizedDescription }
            }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "打开文件夹"
        panel.directoryURL = directory ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let url = panel.url { showLocal(url) }
    }

    func choosePDFs(send: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = send ? [.pdf, .folder] : [.pdf]
        panel.canChooseFiles = true
        panel.canChooseDirectories = send
        if send { panel.resolvesAliases = false }
        panel.allowsMultipleSelection = send
        panel.directoryURL = directory
        panel.prompt = send ? "查看上传清单" : "打开"
        if panel.runModal() == .OK { accept(panel.urls, send: send, external: send) }
    }

    @discardableResult
    func accept(_ urls: [URL], send: Bool = false, to destination: String? = nil, external: Bool = false) -> Bool {
        guard !busy, sheet == nil, let first = urls.first, urls.allSatisfy(\.isFileURL) else { return false }
        if send {
            let target = destination ?? remote
            guard connected, folders.contains(target) else { return false }
            pending = SendRequest(urls: urls, target: target, external: external)
            sheet = .transfer
        } else if first.hasDirectoryPath || (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            showLocal(first)
        } else if first.pathExtension.lowercased() == "pdf" {
            showLocal(first.deletingLastPathComponent(), select: first.standardizedFileURL.path)
        } else { return false }
        return true
    }

    func goUp(_ shelf: Shelf) {
        guard canGoUp(shelf) else { return }
        if shelf == .local, let directory {
            showLocal(directory.deletingLastPathComponent(), root: false)
        } else {
            device.move(to: (remote as NSString).deletingLastPathComponent)
        }
    }

    func attach(_ session: Reader, serial: String, entries: [PaperEntry],
                savedHost: String? = nil, automatic: Bool = false) {
        if !automatic { autoConnect.cancel(); autoConnect.resume() }
        canReconnect = savedHost != nil
        if let savedHost {
            var hosts = savedHosts
            hosts[Wire.digest(Data(serial.utf8))] = savedHost
            defaults.set(hosts, forKey: "readerHosts")
            defaults.set(savedHost, forKey: "readerHost")
        }
        reader?.previews.clear()
        if preview?.shelf == .reader { closePreview() }
        reader = session
        deviceID = serial
        device.replace(entries, in: "Document")
        notice = "已连接 · \(entries.filter { !$0.isFolder }.count) 份文档"
        sheet = nil
        conflicts = []
        link = nil
        guard let data = defaults.data(forKey: linkKey) else { return }
        do {
            let saved = try JSONDecoder().decode(FolderLink.self, from: data)
            link = saved
            synchronizeLink(initial: entries, automatic: automatic)
        } catch {
            let message = "无法读取自动同步设置。请在「同步文件夹」中重新选择目录。"
            if automatic { notice = message } else { self.error = message }
        }
    }

    func disconnect(manual: Bool = true) {
        guard !busy else { return }
        if manual { autoConnect.pause() }
        canReconnect = false
        link = nil
        conflicts = []
        sharing = false
        if preview?.shelf == .reader { closePreview() }
        reader?.previews.clear()
        reader = nil
        device = LibraryPane(.reader)
        deviceID = ""
        if manual {
            notice = autoConnectEnabled ? "已断开，本次运行暂停自动连接。可在「电子纸」菜单恢复查找。" : "已断开连接"
        } else {
            notice = "电子纸暂时离线，将自动尝试重连"
        }
    }

    func refresh(_ shelf: Shelf) {
        if shelf == .local, let dir = directory {
            showLocal(dir, refreshing: true)
        } else if shelf == .reader, let reader {
            run("刷新目录") {
                try await self.reloadRemote(reader)
                self.notice = "已刷新电子纸目录"
            }
        }
    }

    func reloadRemote(_ reader: Reader, reloadPreview: Bool = true) async throws {
        let entries = try await reader.entries()
        try Task.checkCancellation()
        guard reader === self.reader else { throw CancellationError() }
        replaceIndex(entries, reloadPreview: reloadPreview)
    }

    func replaceIndex(_ entries: [PaperEntry], reloadPreview: Bool = true) {
        let missing = remote != "Document" && !entries.contains { $0.isFolder && $0.path == remote }
        device.replace(entries, in: missing ? "Document" : nil)
        if reloadPreview { reader?.previews.clear() }
        reconcilePreview(.reader, reload: reloadPreview)
    }

    func run(_ label: String, quiet: Bool = false, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        taskLabel = label
        notice = ""
        job = Task {
            defer { job = nil; progress = nil; taskLabel = ""; stopping = false }
            do { try await action() }
            catch {
                if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) {
                    notice = "任务已停止，已完成的项目会保留。请刷新后查看。"
                } else if quiet {
                    notice = taskLabel + "未完成 · " + error.localizedDescription
                } else {
                    self.error = taskLabel + "\n" + error.localizedDescription
                }
            }
        }
    }

    func stop() {
        guard let job else { return }
        stopping = true
        job.cancel()
    }

    func newFolder(_ name: String) {
        guard let reader else { return }
        let parent = remote
        let path = parent + "/" + name
        sheet = nil
        run("新建文件夹") {
            try await reader.ensureFolder(path)
            try await self.reloadRemote(reader, reloadPreview: false)
            if self.remote == parent { self.device.move(to: path) }
            self.notice = "文件夹已就绪 · \(name)"
        }
    }

    func transfer(_ plan: SendPlan) {
        let files = plan.uploads
        guard let reader, !busy, !files.isEmpty else { return }
        guard plan.target == "Document" || index.contains(where: {
            $0.isFolder && $0.path == plan.target && $0.id == plan.folderID
        }) else {
            sheet = nil
            error = "电子纸目录已变化，请刷新并重新选择目标。"
            return
        }
        let destination = ReaderFolder(path: plan.target, id: plan.folderID)
        let skipped = plan.items.count - files.count
        let verb = pending?.external == true ? "上传" : "传送"
        sheet = nil
        run(verb + "到电子纸") {
            for (n, file) in files.enumerated() {
                try Task.checkCancellation()
                let path = plan.target + "/" + file.relativePath
                self.taskLabel = "\(verb) \(n+1)/\(files.count) · \(file.relativePath)"
                self.progress = Double(n) / Double(files.count)
                let bytes = try await file.reviewedBytes()
                try await reader.uploadNew(bytes, to: path, under: destination)
            }
            self.progress = 1
            self.notice = "已\(verb) \(files.count) 份，跳过 \(skipped) 项 · \(plan.target)"
            self.taskLabel = "刷新电子纸目录"
            try await self.reloadRemote(reader, reloadPreview: false)
        }
    }

    func save(_ file: PaperEntry) {
        guard let reader, !busy else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = file.displayName + "（电子纸）.pdf"
        panel.directoryURL = directory
        panel.message = "原样保存电子纸上的最新 PDF，保留已有的独立笔迹批注。请选择新的文件名。"
        panel.prompt = "保存副本"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run("取回最新副本") {
            try await reader.saveLatest(file, to: url)
            self.notice = "已保存 \(url.lastPathComponent)"
            self.downloadedItem = url
            if let dir = self.directory, dir.path == url.deletingLastPathComponent().path {
                let files = try await PaperEntry.readDirectory(dir)
                if self.directory == dir { self.local.replace(files) }
            }
        }
    }

    func sync(_ plan: FolderSync, actions: [SyncAction]) {
        guard let reader else { return }
        sheet = nil
        run("手动比较与补齐") {
            self.progress = 0
            let report = try await plan.run(actions, download: { try await reader.currentBytes($0) },
                               upload: { try await reader.uploadNew($0, to: $1) },
                               progress: { [weak self] count, name in
                await self?.updateProgress(count, actions.count, name, operation: "手动处理")
            })
            self.notice = report.summary
            self.backupFolder = report.backupFolder
            self.taskLabel = "刷新文件列表"
            try await self.reloadRemote(reader)
            if let dir = self.directory {
                let entries = try await PaperEntry.readDirectory(dir)
                if self.directory == dir { self.local.replace(entries) }
            }
        }
    }

    func configureLink(local: URL, remote: String) throws {
        guard connected, !busy, !deviceID.isEmpty else { throw PaperError("请连接电子纸后再设置。") }
        var chosen = try FolderLink(local: local, remote: remote, entries: index)
        if let link, chosen.local == link.local, chosen.remote == link.remote,
           chosen.localID == link.localID, chosen.folderID == link.folderID,
           chosen.volumeID == link.volumeID { chosen = link }
        defaults.set(try JSONEncoder().encode(chosen), forKey: linkKey)
        link = chosen
        conflicts = []
        synchronizeLink()
    }

    func unlinkFolder() {
        guard !busy, connected else { return }
        defaults.removeObject(forKey: linkKey)
        link = nil
        conflicts = []
        notice = "已停止自动同步，两端文件及备份均保留"
    }

    // Select both versions for inspection. As with a normal click, never open a preview implicitly.
    func locate(_ conflict: SyncConflict) {
        guard !busy, let link, conflict.linkID == link.id, let entry = conflict.action.entry else { return }
        sheet = nil
        run("定位两个版本") {
            try link.validate(self.index)
            let file = try conflict.action.scope.child(conflict.id)
            let folder = file.deletingLastPathComponent()
            let files = try await PaperEntry.readDirectory(folder)
            try Task.checkCancellation()
            guard files.contains(where: { $0.path == file.path && !$0.isFolder }),
                  self.index.contains(where: { $0.id == entry.id && $0.path == entry.path }) else {
                throw PaperError("文档位置已改变，请重新同步。")
            }
            self.listing?.cancel()
            self.listing = nil
            self.closePreview()
            self.localRoot = link.local
            self.directory = folder
            self.local.replace(files, in: folder.path)
            self.local.selected = file.path
            self.reader?.previews.invalidate(entry.id)
            self.device.move(to: entry.parent)
            self.device.selected = entry.id
            self.notice = "已选中两个版本。双击可分别查看，检查后点「处理冲突」。"
        }
    }

    func synchronizeLink(initial: [PaperEntry]? = nil, automatic: Bool = false,
                         resolution: (SyncConflict, SyncConflict.Choice)? = nil) {
        guard let reader, let link, !busy else { return }
        if let (conflict, _) = resolution {
            guard conflict.linkID == link.id, conflicts.contains(where: {
                $0.id == conflict.id && $0.action.localHash == conflict.action.localHash &&
                $0.action.entry?.id == conflict.action.entry?.id && $0.remoteHash == conflict.remoteHash
            }) else {
                sheet = nil
                error = "这次选择已过期，请重新检查同步文件夹。"
                return
            }
        }
        let scope = FolderSync(local: link.local, remote: link.remote, deviceID: deviceID)
        sheet = nil
        run(resolution == nil ? "检查同步文件夹" : "重新核对冲突版本", quiet: automatic) {
            let entries: [PaperEntry]
            if let initial { entries = initial }
            else { entries = try await reader.entries() }
            try Task.checkCancellation()
            try link.validate(entries)
            if resolution == nil { self.device.replace(entries, in: link.remote) }
            // A reader can wake up in the middle of a local reading session.
            if automatic { await self.listing?.value; try Task.checkCancellation() }
            if resolution == nil && !(automatic && self.preview?.shelf == .local) {
                self.showLocal(link.local, quiet: automatic)
                let openFolder = self.listing
                await openFolder?.value
                try Task.checkCancellation()
                guard self.directory == link.local, openFolder?.isCancelled == false else {
                    throw PaperError("未能打开同步文件夹，请检查本机路径及访问权限。")
                }
            }
            let report = try await scope.reconcile(link: link, entries: entries, peer: .device(reader),
                                                    resolution: resolution) { [weak self] n, total, path in
                await self?.updateProgress(n, total, path)
            }
            if let (conflict, _) = resolution {
                self.conflicts.removeAll { $0.id == conflict.id }
            } else {
                self.conflicts = report.conflicts
            }
            self.notice = report.changes.summary
            self.backupFolder = report.changes.backupFolder
            self.taskLabel = "刷新同步文件夹"
            try await self.reloadRemote(reader)
            if let directory = self.directory {
                let files = try await PaperEntry.readDirectory(directory)
                if self.directory == directory {
                    self.local.replace(files)
                    if !automatic || (report.changes.downloaded > 0 &&
                        (directory == link.local || directory.path.hasPrefix(link.local.path + "/"))) {
                        self.reconcilePreview(.local)
                    }
                }
            }
            if !automatic && !self.conflicts.isEmpty { self.sheet = .conflicts }
        }
    }

    private func updateProgress(_ count: Int, _ total: Int, _ path: String, operation: String = "同步") {
        progress = Double(count) / Double(total)
        taskLabel = "\(operation) \(count)/\(total) · \(path)"
    }
}

extension Desk {
    func openOnReader(_ file: PaperEntry, page: Int = 1) {
        guard let reader, !file.isFolder else { return }
        run("在电子纸上打开") {
            let current = try await reader.lookup(file.path)
            guard current.id == file.id, !current.isFolder else { throw PaperError("文档已更换，请刷新。") }
            try await reader.open(current, page: page)
            self.notice = "已在电子纸上打开第 \(page) 页"
        }
    }

    func download(_ tree: DeviceTree, into directory: DiskItem, from session: Reader, internalTransfer: Bool = false) {
        guard !busy, reader === session else { return }
        let verb = internalTransfer ? "传送" : "下载"
        sheet = nil
        run(verb + "到本机") {
            let copy = try await session.copyToMac(tree, into: directory) { [weak self] n, total, file in
                await self?.fileProgress(n, total, verb + " · " + file)
            }
            self.notice = "已\(verb) \(tree.files.count) 份 PDF · \(copy.url.lastPathComponent)"
            self.downloadedItem = copy.url
            if self.directory?.standardizedFileURL == directory.url.standardizedFileURL {
                try await self.refreshLocalAfterAction()
            }
        }
    }

    func syncWarning(for file: PaperEntry, on shelf: Shelf) -> String? {
        guard let link else { return nil }
        let base = (shelf == .local ? link.local.path : link.remote).lowercased()
        let path = file.path.lowercased()
        if file.isFolder && (path == base || base.hasPrefix(path + "/")) {
            return "此文件夹包含已关联的同步目录。移除后自动同步将无法使用原目录，需重新设置。"
        }
        if path.hasPrefix(base + "/") {
            return "此项目位于同步目录中。另一端仍有副本时，下次同步可能会将它补回。"
        }
        return nil
    }

    func trash(_ file: PaperEntry, confirmed: DiskItem) {
        guard !busy, local.entries.contains(file), confirmed.url.path == file.path,
              confirmed.isFolder == file.isFolder, directory?.path == file.parent else {
            sheet = nil
            error = "本机文库已变化，请刷新后重试。"
            return
        }
        sheet = nil
        run("移到废纸篓") {
            try Task.checkCancellation()
            try await Task.detached(priority: .userInitiated) { try confirmed.moveToTrash() }.value
            self.conflicts.removeAll { conflict in
                let path = conflict.action.scope.local.appendingPathComponent(conflict.id).path
                return path == file.path || path.hasPrefix(file.path + "/")
            }
            self.notice = "已移到废纸篓 · \(file.name)"
            try await self.refreshLocalAfterAction()
        }
    }

    func removeFromReader(_ tree: DeviceTree, session: Reader, backups: URL = RemovalBackups.directory) {
        guard !busy, reader === session else { return }
        sheet = nil
        run("备份并从电子纸删除") {
            let batch = try RemovalBackups.createBatch(under: backups)
            do {
                try await session.removeAfterBackup(tree, into: batch) { [weak self] n, total, file in
                    await self?.fileProgress(n, total, file)
                }
            } catch {
                self.notice = "删除未完成，请检查电子纸与本机备份"
                self.backupFolder = batch.url
                throw error
            }
            let removed = Set(tree.entries.map(\.id))
            self.conflicts.removeAll { $0.action.entry.map { removed.contains($0.id) } == true }
            self.replaceIndex(self.index.filter { !removed.contains($0.id) }, reloadPreview: false)
            self.notice = "已从电子纸删除 · \(tree.root.name)"
            self.backupFolder = batch.url
            if let fresh = try? await session.entries(), self.reader === session {
                self.replaceIndex(fresh, reloadPreview: false)
            }
        }
    }

    private func fileProgress(_ n: Int, _ total: Int, _ name: String) {
        taskLabel = "\(n)/\(total) · \(name)"
        progress = Double(n - 1) / Double(max(total, 1))
    }

    private func refreshLocalAfterAction() async throws {
        guard let folder = directory else { return }
        let files = try await PaperEntry.readDirectory(folder)
        guard directory == folder else { return }
        local.replace(files)
        reconcilePreview(.local, reload: false)
    }
}

// Use the property wrapper explicitly. The macOS 27 standalone CLT can ship the
// newer @State macro declaration without its SwiftUIMacros compiler plugin.
typealias ViewState<Value> = SwiftUI.State<Value>
