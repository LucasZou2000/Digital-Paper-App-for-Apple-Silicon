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
    @Published var shelf: Shelf = .local { didSet { if oldValue != shelf { clearSelection() } } }
    @Published var localRoot: URL?
    @Published var directory: URL?
    @Published var localFiles: [PaperEntry] = []
    @Published var reader: Reader?
    @Published var deviceID = ""
    @Published var remote = "Document"
    @Published var index: [PaperEntry] = []
    @Published var selected: String?
    @Published var query = "" { didSet { if oldValue != query { selected = nil } } }
    @Published private(set) var previewVersion = 0
    @Published var sheet: DeskSheet?
    @Published var error: String?
    @Published var taskLabel = ""
    @Published var progress: Double?
    @Published var notice = "" { didSet { backupFolder = nil } }
    @Published private(set) var backupFolder: URL?
    @Published var pending: [URL] = []
    @Published var sharing = false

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

    var files: [PaperEntry] {
        let items = shelf == .local ? localFiles : index.filter {
            query.isEmpty ? $0.parent == remote : $0.path.hasPrefix(remote + "/")
        }
        return items.filter { query.isEmpty || $0.name.localizedStandardContains(query) }.sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    var current: PaperEntry? {
        guard let selected else { return nil }
        return (shelf == .local ? localFiles : index).first { $0.id == selected }
    }

    func clearSelection() {
        selected = nil
        query = ""
    }

    @discardableResult
    func showLocal(_ url: URL, root: Bool = true) -> Bool {
        do {
            let url = url.standardizedFileURL
            let files = try PaperEntry.localContents(url)
            if root {
                localRoot = url
                UserDefaults.standard.set(url.path, forKey: "library")
            }
            shelf = .local
            clearSelection()
            directory = url
            localFiles = files
            return true
        } catch {
            self.error = error.localizedDescription
            return false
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
            guard showLocal(first.deletingLastPathComponent()) else { return }
            let path = first.standardizedFileURL.path
            if localFiles.contains(where: { $0.path == path && !$0.isFolder }) {
                selected = path
            } else {
                error = "无法在所选目录中打开这份 PDF。请确认文件存在且不是隐藏文件或符号链接。"
            }
        }
    }

    func enter(_ file: PaperEntry) {
        guard file.isFolder else { return }
        if shelf == .local {
            showLocal(URL(fileURLWithPath: file.path, isDirectory: true), root: false)
        } else {
            clearSelection()
            remote = file.path
        }
    }

    func goUp() {
        guard canGoUp else { return }
        if shelf == .local, let directory {
            let parent = directory.deletingLastPathComponent()
            showLocal(parent, root: parent.path == localRoot?.path)
        } else {
            remote = (remote as NSString).deletingLastPathComponent
            clearSelection()
        }
    }

    func attach(_ session: Reader, serial: String, entries: [PaperEntry]) {
        reader = session
        deviceID = serial
        index = entries
        remote = "Document"
        shelf = .reader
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
    }

    func refresh() {
        if shelf == .local {
            guard let dir = directory else { return }
            do {
                localFiles = try PaperEntry.localContents(dir)
                refreshSelection()
                notice = "已刷新本机目录"
            } catch { self.error = error.localizedDescription }
        } else if let reader {
            run("刷新目录") {
                try await self.reloadRemote(reader)
                self.notice = "已刷新电子纸目录"
            }
        }
    }

    func reloadRemote(_ reader: Reader) async throws {
        let entries = try await reader.entries()
        try Task.checkCancellation()
        replaceIndex(entries)
    }

    func replaceIndex(_ entries: [PaperEntry], reloadPreview: Bool = true) {
        index = entries
        if !folders.contains(remote) { remote = "Document" }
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
            defer { job = nil; progress = nil; taskLabel = "" }
            do { try await action() }
            catch {
                if Task.isCancelled { notice = "任务已停止，已完成的项目会保留" }
                else { self.error = error.localizedDescription }
            }
        }
    }

    func stop() { job?.cancel() }

    func newFolder(_ name: String) {
        guard let reader else { return }
        let path = remote + "/" + name
        sheet = nil
        run("新建文件夹") {
            try await reader.ensureFolder(path)
            try await self.reloadRemote(reader)
            self.remote = path
            self.shelf = .reader
            self.notice = "已打开 \(name)"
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
                try await reader.uploadNew(file.url, to: path)
            }
            self.progress = 1
            try await self.reloadRemote(reader)
            if self.remote != plan.target && self.shelf == .reader { self.clearSelection() }
            self.remote = plan.target
            self.notice = "已发送 \(files.count) 份，跳过 \(skipped) 份"
        }
    }

    func save(_ file: PaperEntry, data: Data) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = file.name
        panel.directoryURL = directory
        panel.prompt = "保存副本"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try data.write(to: url, options: .withoutOverwriting)
                notice = "已保存 \(url.lastPathComponent)"
            } catch { self.error = "保存失败。请使用新文件名。\n" + error.localizedDescription }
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
                self.localFiles = try PaperEntry.localContents(dir)
                if self.shelf == .local { self.refreshSelection() }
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
