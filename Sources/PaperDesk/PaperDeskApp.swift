import SwiftUI

/// A single SwiftUI Window can be destroyed on close. Its open action must survive
/// the view, including when the presentation is the only remaining window.
@MainActor final class LibraryWindows: NSObject, NSApplicationDelegate {
    static let id = "library"
    var openWindow: OpenWindowAction?

    func showLibrary() {
        if let window = NSApp.windows.first(where: {
            $0.identifier?.rawValue == Self.id && ($0.isVisible || $0.isMiniaturized)
        }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow?(id: Self.id)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard openWindow != nil else { return true }
        showLibrary()
        return false
    }
}

@main
struct PaperDeskApp: App {
    @NSApplicationDelegateAdaptor(LibraryWindows.self) private var windows
    @Environment(\.openWindow) private var openWindow
    @StateObject private var desk = Desk()

    var body: some Scene {
        Window("PaperDesk", id: LibraryWindows.id) {
            LibraryView()
                .environmentObject(desk)
                .tint(Color(red: 0.04, green: 0.47, blue: 0.45))
                .onAppear {
                    windows.openWindow = openWindow
                    #if PAPERDESK_WINDOW_TEST
                    WindowTest.start(desk, openWindow)
                    #endif
                }
                .onOpenURL { url in
                    windows.showLibrary()
                    desk.accept([url])
                }
        }
        .defaultSize(width: 1130, height: 775)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("显示文库") { windows.showLibrary() }.keyboardShortcut("1")
                Divider()
                Button("打开 PDF…") { windows.showLibrary(); desk.choosePDFs(send: false) }
                    .keyboardShortcut("o").disabled(desk.busy || desk.sheet != nil)
                Button("打开文件夹…") { windows.showLibrary(); desk.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(desk.busy || desk.sheet != nil)
                Divider()
                Button("发送 PDF…") { windows.showLibrary(); desk.choosePDFs(send: true) }
                    .keyboardShortcut("u").disabled(!desk.connected || desk.busy || desk.sheet != nil)
                Button("同步文件夹…") { windows.showLibrary(); desk.sheet = .sync }
                    .keyboardShortcut("s", modifiers: [.command, .shift]).disabled(!desk.connected || desk.busy || desk.sheet != nil)
            }
        }

        Window("电子纸投屏", id: "presentation") {
            Presentation().environmentObject(desk)
                .onAppear { windows.openWindow = openWindow }
        }
        .defaultSize(width: 700, height: 850)
    }
}

struct LibraryView: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.openWindow) private var openWindow
    @ViewState private var targeted = false

    var body: some View {
        NavigationSplitView {
            ShelfView().navigationSplitViewColumnWidth(min: 245, ideal: 304, max: 425)
        } detail: {
            VStack(spacing: 0) {
                Group {
                    if let file = desk.current, !file.isFolder {
                        Preview(entry: file, device: desk.shelf == .reader ? desk.reader : nil)
                            .id(file.id)
                    } else { StartView() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if desk.busy || !desk.notice.isEmpty {
                    Divider()
                    HStack(spacing: 10) {
                        if desk.busy {
                            if let progress = desk.progress {
                                ProgressView(value: progress).frame(width: 95)
                            } else { ProgressView().controlSize(.small) }
                            Text(desk.taskLabel).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button(desk.stopping ? "正在停止…" : "停止") { desk.stop() }
                                .disabled(desk.stopping).help("若正在创建文档，会先完成当前文件")
                        } else {
                            Text(desk.notice).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if let folder = desk.backupFolder {
                                Button("查看新备份") {
                                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                                }.help(folder.path)
                            }
                            Button { desk.notice = "" } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain).help("关闭提示")
                        }
                    }.foregroundStyle(.secondary).padding(.horizontal, 18).frame(height: 40)
                }
            }.frame(minWidth: 530, minHeight: 480)
        }
        .navigationTitle("PaperDesk")
        .frame(minWidth: 830, minHeight: 550)
        .toolbar {
            ToolbarItemGroup {
                Button { desk.chooseFolder() } label: { Label("打开文件夹", systemImage: "folder") }
                    .help("打开本机文件夹").disabled(desk.busy)
                Button { desk.choosePDFs(send: false) } label: { Label("打开 PDF", systemImage: "doc.badge.plus") }
                    .help("打开本机 PDF").disabled(desk.busy)
            }
            ToolbarItemGroup {
                Button { desk.choosePDFs(send: true) } label: { Label("发送", systemImage: "arrow.up.doc") }
                    .help("发送一份或多份 PDF").disabled(!desk.connected || desk.busy)
                Button { desk.sheet = .sync } label: { Label("同步", systemImage: "arrow.triangle.2.circlepath") }
                    .help("预览文件夹同步和批注备份").disabled(!desk.connected || desk.busy)
                Button {
                    desk.sharing = true
                    openWindow(id: "presentation")
                } label: { Label("投屏", systemImage: "rectangle.on.rectangle") }
                    .help("在独立窗口显示电子纸画面").disabled(!desk.connected)
            }
            ToolbarItem {
                if desk.connected {
                    Menu {
                        Button("刷新设备目录") { desk.shelf = .reader; desk.refresh() }
                        Button("断开连接") { desk.disconnect() }
                    } label: { Label("已连接", systemImage: "checkmark.circle.fill") }
                        .disabled(desk.busy)
                } else {
                    Button { desk.sheet = .connect } label: {
                        Label("连接电子纸", systemImage: "cable.connector").labelStyle(.titleAndIcon)
                    }
                }
            }
        }
        .overlay {
            if targeted { RoundedRectangle(cornerRadius: 14).stroke(.tint, lineWidth: 3).padding(5).allowsHitTesting(false) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, !desk.busy else { return false }
            desk.accept(urls, send: desk.shelf == .reader && desk.connected)
            return true
        } isTargeted: { targeted = $0 }
        .onAppear {
            if desk.shelf == .local, desk.directory == nil, desk.listing == nil,
               let path = UserDefaults.standard.string(forKey: "library"),
               FileManager.default.fileExists(atPath: path) {
                desk.showLocal(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        .sheet(item: $desk.sheet) { sheet in
            switch sheet {
            case .connect: ConnectView()
            case .sync: SyncView()
            case .newFolder: NewFolderView()
            case .transfer: TransferView()
            }
        }
        .alert("操作未完成", isPresented: Binding(get: { desk.error != nil }, set: { if !$0 { desk.error = nil } })) {
            Button("好") { desk.error = nil }
        } message: { Text(desk.error ?? "") }
    }
}

private struct ShelfView: View {
    @EnvironmentObject private var desk: Desk

    var body: some View {
        VStack(spacing: 10) {
            Picker("位置", selection: $desk.shelf) {
                ForEach(Shelf.allCases) { shelf in
                    Label(shelf.rawValue, systemImage: shelf == .local ? "desktopcomputer" : "ipad").tag(shelf)
                }
            }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.top, 9)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(desk.shelf == .reader ? "搜索此文件夹和子目录" : "搜索当前目录", text: $desk.query)
                    .textFieldStyle(.plain)
                if !desk.query.isEmpty {
                    Button { desk.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 10).frame(height: 30)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal, 12)
            HStack(spacing: 9) {
                Button { desk.goUp() } label: { Image(systemName: "chevron.left") }
                    .disabled(!desk.canGoUp).help("上一级")
                Text(desk.folderName).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    .help(desk.shelf == .local ? desk.directory?.path ?? "" : desk.remote)
                Spacer()
                if desk.listing != nil { ProgressView().controlSize(.small) }
                if desk.shelf == .reader && desk.connected {
                    Button { desk.sheet = .newFolder } label: { Image(systemName: "folder.badge.plus") }
                        .disabled(desk.busy).help("新建电子纸文件夹")
                }
                Button { desk.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(desk.busy || (desk.shelf == .local ? desk.directory == nil : !desk.connected))
                    .keyboardShortcut("r").help("刷新目录并重新读取所选 PDF（⌘R）")
            }.buttonStyle(.borderless).padding(.horizontal, 16).frame(height: 27)
            let files = desk.files
            if files.isEmpty {
                emptyShelf
            } else {
                List(selection: $desk.selected) {
                    ForEach(files) { file in
                        if file.isFolder {
                            Button { desk.enter(file) } label: {
                                HStack {
                                    Image(systemName: "folder.fill").foregroundStyle(.tint)
                                    Text(file.name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }.padding(.vertical, 6).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(file.path).tag(file.id)
                        } else {
                            HStack(spacing: 10) {
                                Image(systemName: "doc.text").font(.title3)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.displayName).lineLimit(2)
                                    if desk.shelf == .reader && !desk.query.isEmpty {
                                        Text(file.parent).lineLimit(1).truncationMode(.middle)
                                            .font(.caption).foregroundStyle(.secondary)
                                    } else if let bytes = file.size {
                                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }.padding(.vertical, 3).tag(file.id).help(file.path)
                        }
                    }
                }
                .listStyle(.sidebar)
                .onKeyPress(.return) {
                    guard let item = desk.current, item.isFolder else { return .ignored }
                    desk.enter(item)
                    return .handled
                }
            }
            if desk.shelf == .local && desk.connected {
                let pdfs = files.filter { !$0.isFolder }
                if !pdfs.isEmpty {
                    Button {
                        desk.accept(pdfs.map { URL(fileURLWithPath: $0.path) }, send: true)
                    } label: {
                        Label("发送列表中的 \(pdfs.count) 份 PDF…", systemImage: "arrow.up.doc")
                    }
                    .disabled(desk.busy).help("仅检查当前列表中的 PDF，不包含子文件夹")
                }
            }
            Divider()
            HStack {
                Circle().fill(desk.connected ? Color.green : .secondary.opacity(0.6)).frame(width: 7, height: 7)
                Text(desk.connected ? "电子纸已连接" : "本机模式")
                Spacer()
                Text("\(files.count) 项").monospacedDigit()
            }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 12)
        }
    }

    private var emptyShelf: some View {
        VStack(spacing: 10) {
            Spacer()
            if !desk.query.isEmpty {
                Text("没有匹配项")
            } else if desk.shelf == .local && desk.directory == nil {
                Image(systemName: "folder").font(.title2)
                Button("选择本机文件夹…") { desk.chooseFolder() }.buttonStyle(.link)
            } else if desk.shelf == .reader && !desk.connected {
                Button("连接电子纸…") { desk.sheet = .connect }.buttonStyle(.link)
            } else {
                Text("此处没有 PDF")
                if desk.shelf == .reader { Text("拖入 PDF 即可发送").font(.callout) }
            }
            Spacer()
        }.foregroundStyle(.secondary)
    }
}

private struct StartView: View {
    @EnvironmentObject private var desk: Desk
    private var remote: Bool { desk.shelf == .reader }
    private var ready: Bool { remote ? desk.connected : desk.directory != nil }

    var body: some View {
        VStack(spacing: 22) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 108, height: 108)
            VStack(spacing: 9) {
                Text(ready ? desk.folderName : (remote ? "连接电子纸" : "PaperDesk"))
                    .font(.system(size: 27, weight: .semibold, design: .rounded)).lineLimit(2)
                if ready {
                    let items = desk.files
                    let pdfs = items.filter { !$0.isFolder }
                    let bytes = pdfs.compactMap(\.size).reduce(0, +)
                    Text("\(pdfs.count) 份 PDF · \(items.count - pdfs.count) 个文件夹" +
                         (bytes > 0 ? " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : ""))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                Text(subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                if remote && !desk.connected {
                    Button("连接电子纸…") { desk.sheet = .connect }.buttonStyle(.borderedProminent)
                    Button("返回本机") { desk.shelf = .local }
                } else if remote {
                    Button("发送 PDF…") { desk.choosePDFs(send: true) }.buttonStyle(.borderedProminent)
                    Button("同步文件夹…") { desk.sheet = .sync }
                } else {
                    Button("打开文件夹…") { desk.chooseFolder() }.buttonStyle(.borderedProminent)
                    if desk.connected { Button("同步文件夹…") { desk.sheet = .sync } }
                    else { Button("连接电子纸…") { desk.sheet = .connect } }
                }
            }.controlSize(.large).disabled(desk.busy)
            if !ready {
                Text("也可以直接拖入 PDF 或文件夹").foregroundStyle(.secondary).font(.callout)
            }
        }.padding(40)
    }

    private var subtitle: String {
        if remote && !ready { return "解锁 Digital Paper，连接后可查看文档、取回批注或投屏。" }
        if !ready { return "在 Mac 上阅读 PDF，连接电子纸后同步手写批注与共享画面。" }
        if remote { return "在侧栏选择文档预览，或拖入 PDF 发送到此目录。" }
        return "在侧栏选择 PDF 预览，点击文件夹浏览其中的文档。"
    }
}
