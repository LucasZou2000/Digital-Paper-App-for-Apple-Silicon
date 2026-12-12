import SwiftUI
import CryptoKit
import UniformTypeIdentifiers

enum DeskSheet: String, Identifiable {
    case connect, sync, newFolder, transfer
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
    @Published var sheet: DeskSheet?
    @Published var error: String?
    @Published var taskLabel = ""
    @Published private(set) var stopping = false
    @Published var progress: Double?
    @Published var notice = "" { didSet { backupFolder = nil } }
    @Published private(set) var backupFolder: URL?
    @Published var pending: [URL] = []
    @Published var sharing = false

    @Published private(set) var listing: Task<Void, Never>?
    private var job: Task<Void, Never>?
    var busy: Bool { job != nil }
    var connected: Bool { reader != nil }
    var syncSettingsKey: String {
        "sync." + Data(SHA256.hash(data: Data(deviceID.utf8))).base64EncodedString()
    }
    var remote: String { device.folder }
    var index: [PaperEntry] { device.entries }
    var folders: [String] { ["Document"] + index.filter(\.isFolder).map(\.path).sorted() }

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

    func showLocal(_ url: URL, root: Bool = true, select path: String? = nil, refreshing: Bool = false) {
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
                    UserDefaults.standard.set(folder.path, forKey: "library")
                }
                directory = folder
                local.replace(entries, in: folder.path)
                if root || preview?.shelf == .local { closePreview() }
                if let path, let item = local.files.first(where: { $0.id == path }) {
                    local.selected = item.id
                    open(item, on: .local)
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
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
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = send
        panel.directoryURL = directory
        panel.prompt = send ? "查看发送清单" : "打开"
        if panel.runModal() == .OK { accept(panel.urls, send: send) }
    }

    func accept(_ urls: [URL], send: Bool = false) {
        guard !busy, sheet == nil, let first = urls.first, first.isFileURL else { return }
        if first.hasDirectoryPath || (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            showLocal(first)
        } else if send {
            pending = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "pdf" }
            if !pending.isEmpty { sheet = .transfer }
        } else if first.pathExtension.lowercased() == "pdf" {
            showLocal(first.deletingLastPathComponent(), select: first.standardizedFileURL.path)
        }
    }

    func goUp(_ shelf: Shelf) {
        guard canGoUp(shelf) else { return }
        if shelf == .local, let directory {
            showLocal(directory.deletingLastPathComponent(), root: false)
        } else {
            device.move(to: (remote as NSString).deletingLastPathComponent)
        }
    }

    func attach(_ session: Reader, serial: String, entries: [PaperEntry]) {
        reader?.previews.clear()
        if preview?.shelf == .reader { closePreview() }
        reader = session
        deviceID = serial
        device.replace(entries, in: "Document")
        notice = "已连接 · \(entries.filter { !$0.isFolder }.count) 份文档"
        sheet = nil
    }

    func disconnect() {
        sharing = false
        if preview?.shelf == .reader { closePreview() }
        reader?.previews.clear()
        reader = nil
        device = LibraryPane(.reader)
        deviceID = ""
        notice = "已断开连接"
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

    func run(_ label: String, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        taskLabel = label
        notice = ""
        job = Task {
            defer { job = nil; progress = nil; taskLabel = ""; stopping = false }
            do { try await action() }
            catch {
                if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) {
                    notice = "任务已停止，已完成的项目会保留。请刷新后查看。"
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
        guard let reader, !busy, !files.isEmpty, folders.contains(plan.target) else { return }
        let skipped = plan.items.count - files.count
        sheet = nil
        run("发送 PDF") {
            for (n, file) in files.enumerated() {
                try Task.checkCancellation()
                let path = plan.target + "/" + file.url.lastPathComponent
                self.taskLabel = "发送 \(n+1)/\(files.count) · \(file.url.lastPathComponent)"
                self.progress = Double(n) / Double(files.count)
                let bytes = try await file.reviewedBytes()
                try await reader.uploadNew(bytes, to: path)
            }
            self.progress = 1
            self.notice = "已发送 \(files.count) 份，跳过 \(skipped) 份 · \(plan.target)"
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
        panel.message = "从电子纸重新读取已保存的最新版本。请选择新的文件名，原稿会保留。"
        panel.prompt = "保存副本"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run("取回最新副本") {
            try await reader.saveLatest(file, to: url)
            self.notice = "已保存 \(url.lastPathComponent)"
            if let dir = self.directory, dir.path == url.deletingLastPathComponent().path {
                let files = try await PaperEntry.readDirectory(dir)
                if self.directory == dir { self.local.replace(files) }
            }
        }
    }

    func sync(_ plan: FolderSync, actions: [SyncAction]) {
        guard let reader else { return }
        sheet = nil
        run("同步文件夹") {
            self.progress = 0
            let report = try await plan.run(actions, download: { try await reader.download($0) },
                               upload: { try await reader.uploadNew($0, to: $1) },
                               progress: { [weak self] count, name in
                await self?.updateProgress(count, actions.count, name)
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

    private func updateProgress(_ count: Int, _ total: Int, _ path: String) {
        progress = Double(count) / Double(total)
        taskLabel = "同步 \(count)/\(total) · \(path)"
    }
}

// Use the property wrapper explicitly. The macOS 27 standalone CLT can ship the
// newer @State macro declaration without its SwiftUIMacros compiler plugin.
typealias ViewState<Value> = SwiftUI.State<Value>
