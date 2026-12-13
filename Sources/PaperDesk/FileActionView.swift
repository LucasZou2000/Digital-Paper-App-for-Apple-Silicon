import SwiftUI

/// The item is captured on right-click, independently of the List selection.
struct FileActionView: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.dismiss) private var dismiss
    let file: PaperEntry
    let shelf: Shelf
    var deleting = false
    var paneDestination: URL?

    @ViewState private var tree: DeviceTree?
    @ViewState private var session: Reader?
    @ViewState private var localItem: DiskItem?
    @ViewState private var destination: DiskItem?
    @ViewState private var failure: String?
    @ViewState private var destinationError: String?

    private var internalTransfer: Bool { paneDestination != nil }
    private var title: String {
        if deleting { return shelf == .local ? "移到废纸篓" : "从电子纸删除" }
        return internalTransfer ? "传送到本机" : "下载到本机"
    }
    private var enabled: Bool {
        if desk.busy || failure != nil { return false }
        if shelf == .local { return deleting && localItem != nil }
        return tree != nil && session != nil && desk.reader === session && (deleting || destination != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(title, systemImage: deleting ? "trash" : (internalTransfer ? "arrow.left" : "arrow.down.doc"))
                .font(.title2.bold())
            GroupBox {
                VStack(alignment: .leading, spacing: 7) {
                    Label(file.name, systemImage: file.isFolder ? "folder" : "doc.text")
                        .font(.headline).lineLimit(2).truncationMode(.middle)
                    Text(file.path).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
                        .textSelection(.enabled).help(file.path)
                    if let tree {
                        let details = tree.byteCount.map {
                            " · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
                        } ?? ""
                        Text("\(tree.files.count) 份 PDF\(details)").font(.callout)
                    } else if failure == nil && shelf == .reader {
                        ProgressView("正在核对电子纸目录…").controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            if deleting {
                if shelf == .reader {
                    Text(file.isFolder ? "将删除整个电子纸文件夹及所有子目录和 PDF。" : "将删除电子纸上的这份 PDF 和其中的笔迹。")
                        .font(.headline)
                    Text("先在电子纸上保存笔迹并停止书写。应用会先在本机备份并核对内容。设备没有废纸篓，删除后可从「电子纸 → 查看删除备份」找回副本。")
                        .foregroundStyle(.secondary)
                } else {
                    Text(file.isFolder ? "整个文件夹都会移到 Mac 废纸篓，包括未显示的文件、非 PDF 文件和其中的备份。" :
                         "只将本机的这份 PDF 移到 Mac 废纸篓，电子纸上的文件不受影响。")
                }
                if let warning = desk.syncWarning(for: file, on: shelf) {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            } else {
                HStack {
                    Label(internalTransfer ? "本机目标" : "下载位置", systemImage: "folder")
                    Spacer()
                    if !internalTransfer { Button("选择文件夹…") { chooseFolder() } }
                }
                if let destination {
                    Text(destination.url.path).lineLimit(2).truncationMode(.middle).help(destination.url.path)
                }
                if let destinationError { Text(destinationError).foregroundStyle(.red) }
                Text("只复制本次选择的内容，保留原始 PDF 和笔迹。同名项目会自动加编号，不覆盖原件，不改变同步设置。")
                    .foregroundStyle(.secondary)
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if deleting {
                    Button(shelf == .local ? "移到废纸篓" : "备份并删除", role: .destructive) {
                        if let localItem { desk.trash(file, confirmed: localItem) }
                        else if let tree, let session { desk.removeFromReader(tree, session: session) }
                    }.disabled(!enabled)
                } else {
                    Button(internalTransfer ? "传送" : "下载") {
                        if let tree, let session, let destination {
                            desk.download(tree, into: destination, from: session, internalTransfer: internalTransfer)
                        }
                    }.keyboardShortcut(.defaultAction).disabled(!enabled)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true).padding(24).frame(width: 520)
        .task {
            if !deleting {
                setFolder(paneDestination ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
            }
            do {
                if shelf == .local {
                    localItem = try DiskItem(URL(fileURLWithPath: file.path, isDirectory: file.isFolder), folder: file.isFolder)
                } else if let reader = desk.reader {
                    session = reader
                    tree = try await reader.tree(file)
                } else { throw PaperError("请重新连接电子纸。") }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    private func setFolder(_ folder: URL?) {
        destination = nil
        destinationError = nil
        do {
            guard let folder else { throw PaperError("请选择保存目录。") }
            destination = try DiskItem(folder, folder: true)
        } catch { destinationError = error.localizedDescription }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination?.url
        panel.prompt = "选择下载位置"
        if panel.runModal() == .OK { setFolder(panel.url) }
    }
}
