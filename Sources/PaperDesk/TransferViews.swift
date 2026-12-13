import SwiftUI

struct FolderPicker: View {
    @EnvironmentObject var desk: Desk
    @Binding var target: String

    var body: some View {
        Picker("电子纸", selection: $target) {
            if target.isEmpty { Text("选择电子纸目录…").tag("").disabled(true) }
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
    private let request: SendRequest
    @ViewState private var target: String
    @ViewState private var preview: SendPlan?
    private var verb: String { request.external ? "上传" : "传送" }

    init(request: SendRequest) {
        self.request = request
        _target = ViewState(initialValue: request.target)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(verb + "到电子纸", systemImage: request.external ? "arrow.up.doc" : "arrow.right")
                .font(.title2.bold())
            if request.external {
                FolderPicker(target: $target).lineLimit(1).truncationMode(.middle).help(target)
            } else {
                Label(target, systemImage: "ipad").lineLimit(2).truncationMode(.middle).help(target)
            }
            if let preview, preview.target == target {
                let uploads = preview.uploads
                let bytes = uploads.reduce(Int64(0)) { $0 + $1.bytes }
                Text("\(verb) \(uploads.count) 份 PDF · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))　跳过 \(preview.items.count - uploads.count) 项")
                    .font(.headline)
                if preview.hasFolders {
                    Text("保留所选文件夹和子目录层次，只复制 PDF。空目录、隐藏项、链接、文件包和备份目录会跳过。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                List(preview.items) { item in
                    HStack {
                        Label(item.relativePath, systemImage: item.skip == nil ? "doc.text" : "minus.circle")
                            .lineLimit(1).truncationMode(.middle).help("\(item.url.path)\n→ \(target)/\(item.relativePath)")
                        Spacer()
                        Text(item.skip ?? ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))
                            .foregroundStyle(.secondary).fixedSize()
                    }
                }.frame(height: min(250, CGFloat(30 * preview.items.count + 24))).border(.quaternary)
            } else {
                ProgressView("正在检查 PDF 和文件夹…").frame(maxWidth: .infinity, minHeight: 100)
            }
            HStack {
                Text("仅复制一次，不改变同步设置，不覆盖同名文件。").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(verb) {
                    if let preview, preview.target == target { desk.transfer(preview) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(preview?.target != target || preview?.uploads.isEmpty != false || desk.busy)
            }
        }.padding(24).frame(width: 590)
        .onDisappear { desk.pending = nil }
        .task(id: target) {
            let folder = target, urls = request.urls, entries = desk.index
            let work = Task.detached(priority: .userInitiated) {
                SendPlan(urls, to: folder, existing: entries)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { preview = result }
        }
    }
}
