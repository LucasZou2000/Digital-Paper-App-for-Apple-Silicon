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
