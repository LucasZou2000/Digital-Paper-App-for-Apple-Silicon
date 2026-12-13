import SwiftUI
import UniformTypeIdentifiers

struct LibraryPaneView: View {
    @EnvironmentObject private var desk: Desk
    @Binding var pane: LibraryPane
    var compact = false
    @ViewState private var hovered: String?
    @ViewState private var rows = [String: CGRect]()
    @ViewState private var listBounds = CGRect.zero

    private var remote: Bool { pane.shelf == .reader }
    private var available: Bool { remote ? desk.connected : desk.directory != nil }
    private var icon: String { remote ? "ipad" : "desktopcomputer" }
    private var title: String {
        if !available { return remote ? "尚未连接" : "未选择文件夹" }
        return remote ? pane.folder : (desk.directory?.lastPathComponent ?? pane.folder)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if pane.files.isEmpty { empty } else { list }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay {
            if hovered == pane.folder && (!remote || desk.connected) && !desk.busy {
                RoundedRectangle(cornerRadius: 12).stroke(.tint, lineWidth: 3).padding(4).allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: "library-drop")
        .onPreferenceChange(FolderFrames.self) { rows = $0 }
        .onDrop(of: [.fileURL], delegate: LibraryDrop(desk: desk, remote: remote,
            rows: rows, listBounds: listBounds, hovered: $hovered))
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.title2).foregroundStyle(.tint)
                Text(pane.shelf.rawValue).font(.title3.weight(.semibold))
                if remote {
                    Circle().fill(desk.connected ? Color.green : .secondary.opacity(0.4)).frame(width: 7, height: 7)
                }
                Spacer()
                if !remote {
                    if desk.listing != nil { ProgressView().controlSize(.small) }
                    Button { desk.chooseFolder() } label: { Label("更换文件夹", systemImage: "folder") }
                        .disabled(desk.busy).help("打开本机文件夹")
                } else if desk.connected {
                    Button { desk.sheet = .newFolder } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                        .disabled(desk.busy).help("在电子纸上新建文件夹")
                }
                Button { desk.refresh(pane.shelf) } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .disabled(!available || desk.busy).help("刷新此目录和已展开的预览")
            }.buttonStyle(.borderless).labelStyle(.iconOnly).frame(height: 24)
            HStack(spacing: 10) {
                Button { desk.goUp(pane.shelf) } label: { Image(systemName: "chevron.up") }
                    .disabled(!desk.canGoUp(pane.shelf)).help("上一级")
                if !remote, let folder = desk.directory {
                    Label(title, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        .contentShape(Rectangle()).draggable(folder)
                        .help("\(folder.path)\n拖到右侧可发送整个文件夹")
                } else {
                    Text(title).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(available ? .primary : .secondary).help(pane.folder)
                }
                Spacer()
                if available {
                    Text("\(pane.files.count) 项").monospacedDigit().foregroundStyle(.secondary)
                }
            }.buttonStyle(.borderless)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(remote ? "搜索此文件夹和子目录" : "搜索当前目录", text: $pane.query)
                    .textFieldStyle(.plain).disabled(!available)
                if !pane.query.isEmpty {
                    Button { pane.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("清除搜索")
                }
            }.padding(.horizontal, 10).frame(height: 30)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }.padding(16).background(Color(nsColor: .windowBackgroundColor))
    }

    private var list: some View {
        List(pane.files, selection: $pane.selected) { file in
            HStack(spacing: 10) {
                Image(systemName: file.isFolder ? "folder.fill" : "doc.text")
                    .font(.title3).foregroundStyle(file.isFolder ? Color.accentColor : .secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.displayName).lineLimit(compact ? 2 : 1).truncationMode(.middle)
                    if remote && !pane.query.isEmpty {
                        Text(file.parent).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if file.isFolder {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                } else if let bytes = file.size {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
            }.padding(.vertical, 6).contentShape(Rectangle())
                .modifier(LibraryDrag(file: file, remote: remote, hovering: hovered == file.path))
                .tag(file.id).help(file.path)
        }
        .listStyle(.inset)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("library-drop")) } action: { listBounds = $0 }
        .contextMenu(forSelectionType: String.self) { ids in
            if let file = item(ids) {
                Button(file.isFolder ? "打开文件夹" : "展开预览") { desk.open(file, on: pane.shelf) }
                    .disabled(!file.isFolder && !PreviewPolicy.allows(file.size))
                transfer(file)
            }
        } primaryAction: { ids in
            if let file = item(ids) { desk.open(file, on: pane.shelf) }
        }
        .onKeyPress(.return) {
            guard let file = pane.current else { return .ignored }
            desk.open(file, on: pane.shelf)
            return .handled
        }
    }

    private func item(_ ids: Set<String>) -> PaperEntry? {
        guard let id = ids.first else { return nil }
        return pane.files.first { $0.id == id }
    }

    @ViewBuilder private func transfer(_ file: PaperEntry) -> some View {
        if remote && !file.isFolder {
            Button("保存副本…") { desk.save(file) }.disabled(desk.busy)
        } else if !remote && desk.connected {
            Button("发送到电子纸…") {
                desk.accept([URL(fileURLWithPath: file.path, isDirectory: file.isFolder)], send: true)
            }.disabled(desk.busy)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let file = pane.current, compact && file == desk.preview?.file {
                Label("正在预览", systemImage: "eye").font(.callout).foregroundStyle(.secondary)
                Spacer()
            } else if let file = pane.current {
                if !file.isFolder && !PreviewPolicy.allows(file.size) {
                    Text("超过 300 MB，无法预览").font(.callout).foregroundStyle(.secondary)
                        .help(PreviewPolicy.tooLarge.message)
                } else {
                    Button { desk.open(file, on: pane.shelf) } label: {
                        Label(file.isFolder ? "打开" : "预览", systemImage: file.isFolder ? "folder" : "eye")
                    }.buttonStyle(.borderedProminent)
                }
                Spacer(minLength: 0)
                transfer(file)
            } else if available {
                Text(remote ? "可拖入 PDF 或文件夹" : (compact ? "双击或回车打开" : "单击选择，双击或回车打开"))
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if !compact && !remote && desk.connected && pane.files.contains(where: { !$0.isFolder }) {
                    Button("发送列表…") {
                        desk.accept(pane.files.filter { !$0.isFolder }.map { URL(fileURLWithPath: $0.path) }, send: true)
                    }.disabled(desk.busy).help("检查当前列表中的 PDF，不含子文件夹")
                }
            } else {
                Text(remote ? "连接后可取回笔迹" : "可拖入 PDF 或文件夹").font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
        }.padding(.horizontal, 16).frame(height: 48).background(Color(nsColor: .windowBackgroundColor))
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: !pane.query.isEmpty ? "magnifyingglass" : icon)
                .font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
            if !pane.query.isEmpty {
                Text("没有匹配项").font(.headline)
                Button("清除搜索") { pane.query = "" }.buttonStyle(.link)
            } else if !available {
                Text(remote ? "连接 Digital Paper" : "打开本机文库").font(.title3.bold())
                Text(remote ? "解锁电子纸并连接同一 Wi-Fi" : "选择存放 PDF 的文件夹").foregroundStyle(.secondary)
                if remote {
                    Button("连接电子纸…") { desk.sheet = .connect }.buttonStyle(.borderedProminent)
                } else {
                    Button("选择文件夹…") { desk.chooseFolder() }.buttonStyle(.borderedProminent)
                }
            } else {
                Text("此处没有 PDF").font(.headline)
                if remote { Text("从左侧或访达拖入 PDF 或文件夹").foregroundStyle(.secondary) }
            }
            Spacer()
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(18)
    }
}

private struct FolderFrames: PreferenceKey {
    static let defaultValue = [String: CGRect]()
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct LibraryDrag: ViewModifier {
    let file: PaperEntry
    let remote: Bool
    let hovering: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if !remote {
            content.draggable(URL(fileURLWithPath: file.path, isDirectory: file.isFolder))
        } else if file.isFolder {
            content
                .background(.tint.opacity(hovering ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    if hovering {
                        RoundedRectangle(cornerRadius: 6).stroke(.tint, lineWidth: 2).allowsHitTesting(false)
                    }
                }
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: FolderFrames.self,
                        value: [file.path: proxy.frame(in: .named("library-drop"))])
                })
        } else { content }
    }
}

/// Only the pane owns a drop target. Registering individual List rows can
/// prevent the remaining list background from accepting Finder drops.
@MainActor struct LibraryDrop: DropDelegate {
    let desk: Desk
    let remote: Bool
    let rows: [String: CGRect]
    let listBounds: CGRect
    @Binding var hovered: String?

    private var available: Bool { !desk.busy && desk.sheet == nil && (!remote || desk.connected) }

    func destination(at point: CGPoint) -> String {
        guard remote else { return desk.local.folder }
        guard listBounds.contains(point) else { return desk.remote }
        return rows.first(where: { $0.value.insetBy(dx: -10, dy: -3).contains(point) })?.key ?? desk.remote
    }

    func validateDrop(info: DropInfo) -> Bool { available && info.hasItemsConforming(to: [.fileURL]) }
    func dropEntered(info: DropInfo) { hovered = destination(at: info.location) }
    func dropExited(info: DropInfo) { hovered = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        let path = destination(at: info.location)
        if hovered != path { hovered = path }
        return DropProposal(operation: available ? .copy : .forbidden)
    }

    func performDrop(info: DropInfo) -> Bool {
        hovered = nil
        return receive(info.itemProviders(for: [.fileURL]), at: info.location)
    }

    func receive(_ providers: [NSItemProvider], at point: CGPoint) -> Bool {
        guard available, !providers.isEmpty else { return false }
        let target = destination(at: point)
        let reader = desk.reader
        // Start every load before returning to AppKit. Finder may deliver the
        // URLs in a different order, so retain the original selection order.
        let count = providers.count
        var urls = [URL?](repeating: nil, count: count)
        var remaining = count
        for (index, provider) in providers.enumerated() {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor in
                    if let url, url.isFileURL { urls[index] = url }
                    remaining -= 1
                    guard remaining == 0, available, !remote || desk.reader === reader else { return }
                    let files = urls.compactMap { $0 }
                    guard files.count == count else {
                        desk.error = "未能读取全部拖入的文件，请在访达中确认后重试。"
                        return
                    }
                    desk.accept(files, send: remote, to: remote ? target : nil)
                }
            }
        }
        return true
    }
}
