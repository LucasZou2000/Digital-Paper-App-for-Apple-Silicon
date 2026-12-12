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
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("发送 \(desk.pending.count) 份 PDF", systemImage: "arrow.up.doc").font(.title2.bold())
            FolderPicker(target: $target)
            List(desk.pending, id: \.self) { file in
                Label(file.lastPathComponent, systemImage: "doc").lineLimit(1).help(file.path)
            }.frame(height: min(250, CGFloat(30 * desk.pending.count + 24))).border(.quaternary)
            HStack {
                Text("同名文件自动跳过").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("发送") { desk.transfer(to: target) }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 475).onAppear { target = desk.remote }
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
    private var filtered: [SyncAction] { onlyBackup ? changes.filter { $0.kind != .upload } : changes }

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
                    if panel.runModal() == .OK { local = panel.url; plan = nil }
                }
            }.disabled(scanning != nil)
            FolderPicker(target: $remote).disabled(scanning != nil).onChange(of: remote) { plan = nil }
            Picker("方向", selection: $onlyBackup) {
                Text("双向补齐").tag(false)
                Text("只从电子纸取回").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            Text("含子目录。只补齐缺失的 PDF，不同步删除。同名文件有差异时，将电子纸上的完整 PDF 另存至本机所选目录下的 PaperDesk Backups，保留原稿和笔迹。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            GroupBox {
                if scanning != nil {
                    ProgressView("正在比较文件…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let failure {
                    Text(failure).foregroundStyle(.red).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if plan == nil || filtered.isEmpty {
                    Text(plan == nil ? "预览后可检查每一项操作" : "当前方向没有需要处理的文件")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(filtered) { action in
                        HStack {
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
                Button("预览差异") { compare() }.disabled(scanning != nil || local == nil)
                Button("执行 \(plan != nil ? filtered.count : 0) 项") {
                    if let plan {
                        remember(plan)
                        desk.sync(plan, actions: filtered)
                    }
                }.buttonStyle(.borderedProminent).disabled(scanning != nil || plan == nil || filtered.isEmpty)
            }
        }
        .padding(24).frame(width: 550)
        .onAppear {
            let old = UserDefaults.standard.dictionary(forKey: desk.syncSettingsKey) as? [String: String]
            local = old?["local"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? desk.directory
            remote = old?["remote"].flatMap { desk.folders.contains($0) ? $0 : nil } ?? desk.remote
        }
        .onDisappear { scanning?.cancel() }
    }

    private func remember(_ sync: FolderSync) {
        UserDefaults.standard.set(["local": sync.local.path, "remote": sync.remote], forKey: desk.syncSettingsKey)
    }

    private func compare() {
        guard let local, let reader = desk.reader else { return }
        let scope = FolderSync(local: local, remote: remote, deviceID: desk.deviceID)
        plan = nil
        failure = nil
        changes = []
        scanning = Task {
            defer { scanning = nil }
            do {
                let entries = try await reader.entries()
                guard remote == "Document" || entries.contains(where: { $0.path == remote && $0.isFolder })
                else { throw PaperError("电子纸目录已变化，请刷新后重试。") }
                let work = Task.detached(priority: .userInitiated) { try scope.plan(entries: entries) }
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                desk.replaceIndex(entries)
                changes = result
                plan = scope
            } catch { failure = error.localizedDescription }
        }
    }
}
