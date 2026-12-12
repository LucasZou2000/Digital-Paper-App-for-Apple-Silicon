import SwiftUI

private struct FolderPicker: View {
    @EnvironmentObject var desk: Desk
    @Binding var target: String

    var body: some View {
        Picker("电子纸", selection: $target) {
            ForEach(desk.folders, id: \.self) { path in
                Text(path).tag(path)
            }
        }
    }
}

struct NewFolderView: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    private var clean: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("在电子纸上新建文件夹").font(.title3.bold())
            Text(desk.remote).foregroundStyle(.secondary)
            TextField("文件夹名称", text: $name).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("创建") { desk.newFolder(clean) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(clean.hasPrefix(".") || clean.contains("/") || clean.contains(":") ||
                              !PaperEntry.validPath("Document/" + clean))
            }
        }.padding(24).frame(width: 390)
    }
}

struct TransferView: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @ViewState private var target = "Document"
    @ViewState private var preview: SendPlan?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("发送清单", systemImage: "arrow.up.doc").font(.title2.bold())
            FolderPicker(target: $target)
            if let preview, preview.target == target {
                let uploads = preview.uploads
                let bytes = uploads.reduce(Int64(0)) { $0 + $1.bytes }
                Text("发送 \(uploads.count) 份 · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))　跳过 \(preview.items.count - uploads.count) 份")
                    .font(.headline)
                List(preview.items) { item in
                    HStack {
                        Label(item.url.lastPathComponent, systemImage: item.skip == nil ? "doc" : "minus.circle")
                            .lineLimit(1).truncationMode(.middle).help(item.url.path)
                        Spacer()
                        Text(item.skip ?? ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                }.frame(height: min(250, CGFloat(30 * preview.items.count + 24))).border(.quaternary)
            } else {
                ProgressView("检查文件…").frame(maxWidth: .infinity, minHeight: 100)
            }
            HStack {
                Text("同名文件不会覆盖，已有批注保留。").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("发送") {
                    if let preview, preview.target == target { desk.transfer(preview) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(preview?.target != target || preview?.uploads.isEmpty != false || desk.busy)
            }
        }.padding(24).frame(width: 510)
        .onAppear { target = desk.remote }
        .onDisappear { desk.pending = [] }
        .task(id: target) {
            let folder = target, urls = desk.pending, entries = desk.index
            let work = Task.detached(priority: .userInitiated) {
                SendPlan(urls, to: folder, existing: entries)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { preview = result }
        }
    }
}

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
        case .upload: "arrow.up"
        case .download: "arrow.down"
        case .backup: "pencil.and.outline"
        case .conflict: "doc.on.doc"
        }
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
            Label("同步文件夹", systemImage: "arrow.triangle.2.circlepath").font(.title2.bold())
            HStack {
                Text("本机")
                Text(local?.path ?? "请选择文件夹").lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(local?.path ?? "")
                Spacer()
                Button("选择…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.directoryURL = local
                    if panel.runModal() == .OK { local = panel.url }
                }
            }.disabled(scanning != nil)
            FolderPicker(target: $remote).disabled(scanning != nil)
            Picker("方向", selection: $onlyBackup) {
                Text("双向补齐").tag(false)
                Text("只从电子纸取回").tag(true)
            }.pickerStyle(.segmented).labelsHidden().disabled(scanning != nil)
            Text(onlyBackup
                 ? "逐份回读勾选的 PDF，即使修改时间未变也会核对笔迹。有差异的副本存入 PaperDesk Backups，不上传、不覆盖原稿。"
                 : "含子目录。只补齐缺失的 PDF，不同步删除。同名文件有差异时，将电子纸副本另存至 PaperDesk Backups。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            GroupBox {
                if scanning != nil {
                    ProgressView("正在比较文件…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let failure {
                    Text(failure).foregroundStyle(.red).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if plan == nil || changes.isEmpty {
                    Text(plan == nil ? "预览后可检查每一项操作" : "当前方向没有需要处理的文件")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(changes) { action in
                        HStack {
                            Toggle("同步此文件", isOn: Binding(
                                get: { !excluded.contains(action.id) },
                                set: { if $0 { excluded.remove(action.id) } else { excluded.insert(action.id) } }
                            )).labelsHidden().toggleStyle(.checkbox).accessibilityLabel(action.relativePath)
                            Label(action.kind.caption, systemImage: action.kind.icon)
                                .foregroundStyle(action.kind == .conflict ? Color.orange : Color.accentColor)
                                .frame(width: 98, alignment: .leading)
                            Text(action.relativePath).lineLimit(1).truncationMode(.middle).help(action.relativePath)
                        }
                    }.listStyle(.plain)
                }
            }.frame(height: 205)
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
        .padding(24).frame(width: 550)
        .onAppear {
            let old = UserDefaults.standard.dictionary(forKey: desk.syncSettingsKey) as? [String: String]
            onlyBackup = old?["direction"] == "pull"
            local = old?["local"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? desk.directory
            remote = old?["remote"].flatMap { desk.folders.contains($0) ? $0 : nil } ?? desk.remote
        }
        .onChange(of: local) { reset() }
        .onChange(of: remote) { reset() }
        .onChange(of: onlyBackup) { reset() }
        .onDisappear { scanning?.cancel() }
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
