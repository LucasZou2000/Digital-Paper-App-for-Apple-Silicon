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
                Toggle("处理此文件", isOn: Binding(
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
    var manualOnly = false
    var focus: PreviewTarget?
    @ViewState private var local: URL?
    @ViewState private var remote = "Document"
    private enum Mode { case manual, pull }
    @ViewState private var mode = Mode.manual
    @ViewState private var confirming = false
    private var onlyBackup: Bool { mode == .pull }
    @ViewState private var plan: FolderSync?
    @ViewState private var changes: [SyncAction] = []
    @ViewState private var failure: String?
    @ViewState private var scanning: Task<Void, Never>?
    @ViewState private var excluded = Set<String>()
    private var selected: [SyncAction] { changes.filter { !excluded.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label(manualOnly ? "手动比较文件夹" : "自动同步文件夹",
                      systemImage: manualOnly ? "rectangle.split.2x1" : "arrow.triangle.2.circlepath")
                    .font(.title2.bold())
                Spacer()
                if manualOnly {
                    Picker("比较方式", selection: $mode) {
                        Text("双向补齐").tag(Mode.manual)
                        Text("只从电子纸取回").tag(Mode.pull)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(scanning != nil)
                }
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
            if manualOnly { manual } else { automatic }
        }
        .padding(24).frame(width: 766)
        .onAppear {
            let old = manualOnly ? UserDefaults.standard.dictionary(forKey: desk.syncSettingsKey) as? [String: String] : nil
            if let focus {
                local = focus.shelf == .local ? URL(fileURLWithPath: focus.file.path, isDirectory: true) : desk.directory
                remote = focus.shelf == .reader ? focus.file.path : desk.remote
            } else if !manualOnly, let link = desk.link {
                local = link.local
                remote = desk.folders.contains(link.remote) ? link.remote : ""
            } else if let folder = desk.directory {
                local = folder
                remote = desk.remote
            } else {
                local = old?["local"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                remote = old?["remote"].flatMap { desk.folders.contains($0) ? $0 : nil } ?? desk.remote
            }
            if manualOnly, let old { mode = old["direction"] == "pull" ? .pull : .manual }
        }
        .onChange(of: local) { reset() }
        .onChange(of: remote) { reset() }
        .onChange(of: mode) { reset() }
        .onDisappear { scanning?.cancel() }
    }

    @ViewBuilder private var automatic: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if let link = desk.link {
                    Label("此设备已启用自动同步", systemImage: "checkmark.circle.fill").font(.headline)
                    Text(link.local.path + "  ↔  " + link.remote).textSelection(.enabled)
                    Divider()
                }
                Label("每次连接此设备，左侧打开本机文件夹，右侧打开电子纸目录。", systemImage: "rectangle.split.2x1")
                Label("双向同步所有子目录里的 PDF。单侧修改会更新另一侧，双侧修改等你选择。", systemImage: "arrow.left.arrow.right")
                Label("替换前在本机 PaperDesk Backups 留存旧版。单侧删除的文件会从另一侧补回。", systemImage: "externaldrive")
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        if !desk.folders.contains(remote) {
            Text("原电子纸目录已不存在，请重新选择目录。").foregroundStyle(.red)
        }
        if let failure { Text(failure).foregroundStyle(.red) }
        HStack {
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            if desk.link != nil {
                Button("停止自动同步") { desk.unlinkFolder() }
                    .help("仅取消这台电子纸的关联，保留所有文件和备份")
            }
            Spacer()
            if let link = desk.link, link.local == local, link.remote == remote {
                Button("立即同步") { desk.synchronizeLink() }.buttonStyle(.borderedProminent)
            }
            Button(desk.link == nil ? "设为同步文件夹…" : "重新设置…") { confirming = true }
                .disabled(local == nil || !desk.folders.contains(remote))
                .alert("启用自动双向同步？", isPresented: $confirming) {
                    Button("取消", role: .cancel) {}
                    Button("确认并立即同步") {
                        guard let local else { return }
                        do { try desk.configureLink(local: local, remote: remote) }
                        catch { failure = error.localizedDescription }
                    }
                } message: {
                    Text("本机  \(local?.path ?? "")\n电子纸  \(remote)\n\n两个目录及子目录中的 PDF 都会同步。请确认没有不希望发送的文件。")
                }
        }
    }

    @ViewBuilder private var manual: some View {
        Text(onlyBackup
             ? "逐份取回勾选的 PDF 核对笔迹。内容有差异时另存到 PaperDesk Backups，保留本机原稿。"
             : "本次只补齐两端缺少的 PDF，不设置自动同步。内容有差异时，将电子纸副本另存到 PaperDesk Backups。")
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
            Button("预览差异") { compare() }.disabled(scanning != nil || local == nil || !desk.folders.contains(remote))
            Button("执行 \(plan != nil ? selected.count : 0) 项") {
                if let plan {
                    remember(plan)
                    desk.sync(plan, actions: selected)
                }
            }.buttonStyle(.borderedProminent).disabled(scanning != nil || plan == nil || selected.isEmpty)
        }
    }

    private func chooseLocal() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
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

struct ConflictView: View {
    @EnvironmentObject private var desk: Desk
    @ViewState private var selectedID: String?
    @ViewState private var answer: SyncConflict.Choice?

    var body: some View {
        if let conflict = desk.conflicts.first(where: { $0.id == selectedID }) ?? desk.conflicts.first {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("选择保留的版本", systemImage: "doc.on.doc").font(.title2.bold())
                    Spacer()
                    Text("待处理 \(desk.conflicts.count) 份").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    if desk.conflicts.count > 1 {
                        Picker("待处理文件", selection: Binding(get: { conflict.id }, set: { id in
                            answer = nil
                            selectedID = id
                        })) {
                            ForEach(desk.conflicts) { Text($0.id).tag($0.id) }
                        }
                    }
                    Text(conflict.id).font(.headline).textSelection(.enabled)
                        .lineLimit(3).truncationMode(.middle).help(conflict.id)
                    Text(conflict.reason.text)
                }
                VStack(alignment: .leading, spacing: 10) {
                    choice(.mac, "用本机版本更新电子纸（\(conflict.localSize) 字节）")
                    choice(.reader, "用电子纸版本更新本机（\(conflict.remoteSize) 字节）")
                    choice(.keepBoth, "保留两份，另存电子纸副本到本机备份目录")
                }
                Text("按整份 PDF 处理。替换前先将旧版存入 PaperDesk Backups。保留两份会让两端各自保持原样，之后任一版本再修改时会重新询问。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("稍后处理") { desk.sheet = nil }.keyboardShortcut(.cancelAction)
                    Button("在文库定位两份文件") { desk.locate(conflict) }
                    Spacer()
                    Button("重新检查") { desk.synchronizeLink() }
                    Button("确认选择") {
                        if let answer { desk.synchronizeLink(resolution: (conflict, answer)) }
                    }.buttonStyle(.borderedProminent).disabled(answer == nil)
                }
            }.padding(24).frame(width: 524).onChange(of: conflict.id) { answer = nil }
        }
    }

    private func choice(_ option: SyncConflict.Choice, _ title: String) -> some View {
        Button { answer = option } label: {
            Label(title, systemImage: answer == option ? "circle.inset.filled" : "circle")
                .foregroundStyle(.primary, Color.accentColor)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(answer == option ? .isSelected : [])
    }
}
