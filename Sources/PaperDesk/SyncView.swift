import SwiftUI

extension SyncAction.Kind {
    var caption: String {
        switch self {
        case .upload: "发送新增"
        case .download: "取回新增"
        case .backup: "检查批注"
        case .conflict: "核对同名"
        }
    }
    var icon: String {
        switch self {
        case .upload: "arrow.right"
        case .download: "arrow.left"
        case .backup: "pencil.and.outline"
        case .conflict: "doc.on.doc"
        }
    }
}

struct SyncRows: View {
    let changes: [SyncAction]
    @Binding var excluded: Set<String>

    var body: some View {
        List(changes) { action in
            HStack(spacing: 10) {
                Toggle("同步此文件", isOn: Binding(
                    get: { !excluded.contains(action.id) },
                    set: { if $0 { excluded.remove(action.id) } else { excluded.insert(action.id) } }
                )).labelsHidden().toggleStyle(.checkbox).accessibilityLabel(action.relativePath)
                side(action.localPath)
                Label(action.kind.caption, systemImage: action.kind.icon)
                    .foregroundStyle(action.kind == .conflict ? Color.orange : Color.accentColor)
                    .frame(width: 104)
                side(action.readerPath)
            }.padding(.vertical, 5)
        }.listStyle(.plain)
    }

    private func side(_ name: String?) -> some View {
        Text(name ?? "—").lineLimit(1).truncationMode(.middle)
            .foregroundStyle(name == nil ? .tertiary : .primary)
            .help(name ?? "此处还没有这份文件")
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SyncView: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @ViewState private var local: URL?
    @ViewState private var remote = "Document"
    @ViewState private var onlyBackup = false
    @ViewState private var plan: FolderSync?
    @ViewState private var changes: [SyncAction] = []
    @ViewState private var failure: String?
    @ViewState private var scanning: Task<Void, Never>?
    @ViewState private var excluded = Set<String>()
    private var selected: [SyncAction] { changes.filter { !excluded.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("同步文件夹", systemImage: "arrow.triangle.2.circlepath").font(.title2.bold())
                Spacer()
                Picker("方向", selection: $onlyBackup) {
                    Text("双向补齐").tag(false)
                    Text("只从电子纸取回").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(scanning != nil)
            }
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("本机", systemImage: "desktopcomputer").font(.headline)
                    HStack {
                        Text(local?.path ?? "请选择文件夹").lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).help(local?.path ?? "")
                        Spacer()
                        Button("选择…") { chooseLocal() }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Divider().frame(height: 45)
                VStack(alignment: .leading, spacing: 8) {
                    Label("电子纸", systemImage: "ipad").font(.headline)
                    FolderPicker(target: $remote).labelsHidden().lineLimit(1).truncationMode(.middle)
                        .help(remote).frame(maxWidth: .infinity)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.disabled(scanning != nil)
            Text(onlyBackup
                 ? "逐份取回勾选的 PDF 核对笔迹。内容有差异时另存到 PaperDesk Backups，保留本机原稿。"
                 : "补齐两端缺少的 PDF，不同步删除。内容有差异时，将电子纸副本另存到 PaperDesk Backups。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            GroupBox {
                if scanning != nil {
                    ProgressView("正在比较文件…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let failure {
                    Text(failure).foregroundStyle(.red).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if plan == nil || changes.isEmpty {
                    Text(plan == nil ? "预览差异会比较两端的所有子目录，不受文库搜索条件影响" : "当前方向没有需要处理的文件")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SyncRows(changes: changes, excluded: $excluded)
                }
            }.frame(height: 265)
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if plan != nil && !changes.isEmpty {
                    Button(selected.isEmpty ? "全选" : "取消全选") {
                        let paths = Set(changes.map(\.id))
                        if selected.isEmpty { excluded.subtract(paths) } else { excluded.formUnion(paths) }
                    }.buttonStyle(.link)
                }
                Button("预览差异") { compare() }.disabled(scanning != nil || local == nil)
                Button("执行 \(plan != nil ? selected.count : 0) 项") {
                    if let plan {
                        remember(plan)
                        desk.sync(plan, actions: selected)
                    }
                }.buttonStyle(.borderedProminent).disabled(scanning != nil || plan == nil || selected.isEmpty)
            }
        }
        .padding(24).frame(width: 766)
        .onAppear {
            let old = UserDefaults.standard.dictionary(forKey: desk.syncSettingsKey) as? [String: String]
            onlyBackup = old?["direction"] == "pull"
            if let folder = desk.directory {
                local = folder
                remote = desk.remote
            } else {
                local = old?["local"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                remote = old?["remote"].flatMap { desk.folders.contains($0) ? $0 : nil } ?? desk.remote
            }
        }
        .onChange(of: local) { reset() }
        .onChange(of: remote) { reset() }
        .onChange(of: onlyBackup) { reset() }
        .onDisappear { scanning?.cancel() }
    }

    private func chooseLocal() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = local
        if panel.runModal() == .OK { local = panel.url }
    }

    private func remember(_ sync: FolderSync) {
        let settings = ["local": sync.local.path, "remote": sync.remote, "direction": onlyBackup ? "pull" : "both"]
        UserDefaults.standard.set(settings, forKey: desk.syncSettingsKey)
    }

    private func reset() {
        plan = nil
        failure = nil
        changes = []
        excluded = []
    }

    private func compare() {
        guard let local, let reader = desk.reader else { return }
        let scope = FolderSync(local: local, remote: remote, deviceID: desk.deviceID, onlyBackup: onlyBackup)
        reset()
        scanning = Task {
            defer { scanning = nil }
            do {
                let entries = try await reader.entries()
                guard remote == "Document" || entries.contains(where: { $0.path == remote && $0.isFolder })
                else { throw PaperError("电子纸目录已变化，请刷新后重试。") }
                let work = Task.detached(priority: .userInitiated) { try scope.plan(entries: entries) }
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                desk.replaceIndex(entries, reloadPreview: false)
                changes = result
                plan = scope
            } catch { failure = error.localizedDescription }
        }
    }
}
