import SwiftUI
import CryptoKit
import UniformTypeIdentifiers
import PDFKit

enum Shelf: String, CaseIterable, Identifiable {
    case local = "本机", reader = "电子纸"
    var id: Self { self }
}
enum DeskSheet: String, Identifiable {
    case connect, sync, newFolder, transfer
    var id: Self { self }
}

@MainActor final class Desk: ObservableObject {
    @Published var shelf: Shelf = .local {
        didSet {
            guard oldValue != shelf else { return }
            listing?.cancel()
            listing = nil
            focus[oldValue] = (query, selected)
            invalidateList()
            selected = nil
            query = focus[shelf]?.query ?? ""
            selected = focus[shelf]?.selection
            refreshSelection(reloadPreview: false)
        }
    }
    @Published var localRoot: URL?
    @Published var directory: URL?
    @Published var localFiles: [PaperEntry] = [] { didSet { if shelf == .local { invalidateList() } } }
    @Published var reader: Reader?
    @Published var deviceID = ""
    @Published var remote = "Document" {
        didSet {
            guard oldValue != remote else { return }
            focus[.reader] = nil
            if shelf == .reader { visible = nil; clearSelection() }
        }
    }
    @Published private(set) var index: [PaperEntry] = [] { didSet { if shelf == .reader { invalidateList() } } }
    @Published var selected: String?
    @Published var query = "" {
        didSet {
            guard oldValue != query else { return }
            visible = nil
            refreshSelection(reloadPreview: false)
        }
    }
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
    private var focus: [Shelf: (query: String, selection: String?)] = [:]
    private var ordered: [PaperEntry]?
    private var visible: [PaperEntry]?
    private var job: Task<Void, Never>?
    var busy: Bool { job != nil }
    var connected: Bool { reader != nil }
    var syncSettingsKey: String {
        "sync." + Data(SHA256.hash(data: Data(deviceID.utf8))).base64EncodedString()
    }
    var destination: String { remote == "Document" ? "电子纸" : (remote as NSString).lastPathComponent }
    var folderName: String { shelf == .local ? (directory?.lastPathComponent ?? "本机") : destination }
    var folders: [String] { ["Document"] + index.filter(\.isFolder).map(\.path).sorted() }
    var canGoUp: Bool { shelf == .reader ? remote != "Document" : directory?.path != localRoot?.path }

    private func invalidateList() {
        ordered = nil
        visible = nil
    }

    // Progress updates and page turns must not re-sort the entire library.
    var files: [PaperEntry] {
        if let visible { return visible }
        let items = ordered ?? (shelf == .local ? localFiles : index).sorted(by: PaperEntry.byName)
        ordered = items
        let prefix = remote + "/"
        let result = items.filter {
            if query.isEmpty { return shelf == .local || $0.parent == remote }
            return (shelf == .local || $0.path.hasPrefix(prefix)) && $0.name.localizedStandardContains(query)
        }
        visible = result
        return result
    }

    var current: PaperEntry? {
        guard let selected else { return nil }
        return files.first { $0.id == selected }
    }

    private func clearSelection() {
        selected = nil
        query = ""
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
                    localFiles = entries
                    if shelf == .local { refreshSelection() }
                    return
                }
                if root {
                    localRoot = folder
                    UserDefaults.standard.set(folder.path, forKey: "library")
                }
                listing = nil
                shelf = .local
                clearSelection()
                directory = folder
                localFiles = entries
                selected = path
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

    func enter(_ file: PaperEntry) {
        guard file.isFolder else { return }
        if shelf == .local {
            showLocal(URL(fileURLWithPath: file.path, isDirectory: true), root: false)
        } else {
            remote = file.path
        }
    }

    func goUp() {
        guard canGoUp else { return }
        if shelf == .local, let directory {
            let parent = directory.deletingLastPathComponent()
            showLocal(parent, root: false)
        } else {
            remote = (remote as NSString).deletingLastPathComponent
        }
    }

    func attach(_ session: Reader, serial: String, entries: [PaperEntry]) {
        reader = session
        deviceID = serial
        index = entries
        remote = "Document"
        shelf = .reader
        clearSelection()
        notice = "已连接 · \(entries.filter { !$0.isFolder }.count) 份文档"
        sheet = nil
    }

    func disconnect() {
        sharing = false
        reader = nil
        index = []
        deviceID = ""
        remote = "Document"
        notice = "已断开连接"
        shelf = .local
        focus[.reader] = nil
    }

    func refresh() {
        if shelf == .local {
            guard let dir = directory else { return }
            showLocal(dir, refreshing: true)
        } else if let reader {
            run("刷新目录") {
                try await self.reloadRemote(reader)
                self.notice = "已刷新电子纸目录"
            }
        }
    }

    func reloadRemote(_ reader: Reader, reloadPreview: Bool = true) async throws {
        let entries = try await reader.entries()
        try Task.checkCancellation()
        replaceIndex(entries, reloadPreview: reloadPreview)
    }

    func replaceIndex(_ entries: [PaperEntry], reloadPreview: Bool = true) {
        if index != entries { index = entries }
        if remote != "Document", !index.contains(where: { $0.isFolder && $0.path == remote }) { remote = "Document" }
        if shelf == .reader { refreshSelection(reloadPreview: reloadPreview) }
    }

    private func refreshSelection(reloadPreview: Bool = true) {
        guard let selected else { return }
        if files.contains(where: { $0.id == selected }) {
            // Re-read even if the firmware kept the same timestamp after writing ink.
            if reloadPreview { previewVersion += 1 }
        } else {
            self.selected = nil
        }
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
            if self.shelf == .reader && self.remote == parent { self.remote = path }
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
                if self.directory == dir { self.localFiles = files }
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
                if self.directory == dir { self.localFiles = entries }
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
