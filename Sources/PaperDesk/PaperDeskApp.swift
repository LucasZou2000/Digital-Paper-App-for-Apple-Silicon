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
                    #else
                    desk.autoConnect.start(desk)
                    #endif
                }
                .onOpenURL { url in
                    windows.showLibrary()
                    desk.accept([url])
                }
        }
        .defaultSize(width: 1130, height: 775)
        .commands {
            CommandMenu("电子纸") {
                Toggle("自动连接已配对的电子纸", isOn: $desk.autoConnectEnabled)
                Button("立即查找已配对的电子纸") { desk.autoConnect.tick(desk, requested: true) }
                    .disabled(!desk.autoConnectEnabled || desk.connected || desk.busy || desk.sheet != nil)
                Divider()
                Button("手动比较与补齐…") { windows.showLibrary(); desk.sheet = .compare }
                    .disabled(!desk.connected || desk.busy || desk.sheet != nil)
                Button("查看删除备份") {
                    if FileManager.default.fileExists(atPath: RemovalBackups.directory.path) {
                        NSWorkspace.shared.open(RemovalBackups.directory)
                    } else { windows.showLibrary(); desk.notice = "本机还没有电子纸删除备份" }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("显示文库") { windows.showLibrary() }.keyboardShortcut("1")
                Divider()
                Button("打开 PDF…") { windows.showLibrary(); desk.choosePDFs(send: false) }
                    .keyboardShortcut("o").disabled(desk.busy || desk.sheet != nil)
                Button("打开文件夹…") { windows.showLibrary(); desk.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(desk.busy || desk.sheet != nil)
                Divider()
                Button("刷新文库") {
                    if let target = desk.preview { desk.refresh(target.shelf) }
                    else { desk.refresh(.local); desk.refresh(.reader) }
                }.keyboardShortcut("r").disabled(desk.busy || desk.sheet != nil)
                Button("上传 PDF 或文件夹…") { windows.showLibrary(); desk.choosePDFs(send: true) }
                    .keyboardShortcut("u").disabled(!desk.connected || desk.busy || desk.sheet != nil)
                Button("下载到本机…") {
                    if let file = desk.downloadSelection {
                        windows.showLibrary()
                        desk.sheet = .download(file)
                    }
                }.keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(!desk.connected || desk.busy || desk.sheet != nil || desk.downloadSelection == nil)
                Button("自动同步文件夹…") { windows.showLibrary(); desk.sheet = .sync }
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

    var body: some View {
        VStack(spacing: 0) {
            if let target = desk.preview {
                NavigationSplitView {
                    LibraryPaneView(pane: target.shelf == .local ? $desk.local : $desk.device, compact: true)
                        .navigationSplitViewColumnWidth(min: 264, ideal: 304, max: 425)
                } detail: {
                    Preview(entry: target.file, device: target.shelf == .reader ? desk.reader : nil)
                        .id(target.id)
                        .frame(minWidth: 526, minHeight: 460)
                }
            } else {
                HSplitView {
                    LibraryPaneView(pane: $desk.local).frame(minWidth: 350, maxWidth: .infinity)
                    LibraryPaneView(pane: $desk.device).frame(minWidth: 350, maxWidth: .infinity)
                }
            }
            status
        }
        .navigationTitle("PaperDesk")
        .frame(minWidth: 830, minHeight: 550)
        .toolbar { toolbar }
        .onAppear {
            if desk.directory == nil, desk.listing == nil, let path = UserDefaults.standard.string(forKey: "library"),
               FileManager.default.fileExists(atPath: path) {
                desk.showLocal(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        .onDisappear { desk.reader?.previews.clear() }
        .sheet(item: $desk.sheet) { sheet in
            switch sheet {
            case .connect: ConnectView()
            case .sync: SyncView()
            case .compare: SyncView(manualOnly: true)
            case .syncFolder(let shelf, let file): SyncView(focus: PreviewTarget(shelf: shelf, file: file))
            case .download(let file): FileActionView(file: file, shelf: .reader)
            case .receive(let file, let folder): FileActionView(file: file, shelf: .reader, paneDestination: folder)
            case .remove(let shelf, let file): FileActionView(file: file, shelf: shelf, deleting: true)
            case .conflicts: ConflictView()
            case .newFolder: NewFolderView()
            case .transfer:
                if let request = desk.pending { TransferView(request: request) }
            }
        }
        .alert("操作未完成", isPresented: Binding(get: { desk.error != nil }, set: { if !$0 { desk.error = nil } })) {
            Button("好") { desk.error = nil }
        } message: { Text(desk.error ?? "") }
    }

    @ViewBuilder private var status: some View {
        if desk.busy || !desk.notice.isEmpty || !desk.conflicts.isEmpty {
            Divider()
            HStack(spacing: 10) {
                if desk.busy {
                    if let progress = desk.progress {
                        ProgressView(value: progress).frame(width: 95)
                    } else { ProgressView().controlSize(.small) }
                    Text(desk.taskLabel).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(desk.stopping ? "正在停止…" : "停止") { desk.stop() }
                        .disabled(desk.stopping).help("已开始写入电子纸的文件会先完成，再停止后续项目")
                } else {
                    Text(desk.notice).lineLimit(1).truncationMode(.middle).help(desk.notice)
                    Spacer()
                    if !desk.conflicts.isEmpty {
                        Button("处理冲突（\(desk.conflicts.count)）") { desk.sheet = .conflicts }
                            .buttonStyle(.borderedProminent)
                    }
                    if let folder = desk.backupFolder {
                        Button("查看新备份") {
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }.help(folder.path)
                    }
                    if let file = desk.downloadedItem {
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                            .help(file.path)
                    }
                    if !desk.notice.isEmpty {
                        Button { desk.notice = "" } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).help("关闭提示")
                    }
                }
            }.foregroundStyle(.secondary).padding(.horizontal, 18).frame(height: 40)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { desk.chooseFolder() } label: { Label("打开文件夹", systemImage: "folder") }
                .help("打开本机文件夹").disabled(desk.busy)
            Button { desk.choosePDFs(send: false) } label: { Label("打开 PDF", systemImage: "doc.badge.plus") }
                .help("打开本机 PDF").disabled(desk.busy)
        }
        ToolbarItemGroup {
            Button { desk.choosePDFs(send: true) } label: { Label("上传", systemImage: "arrow.up.doc") }
                .help("从访达选择 PDF 或文件夹上传").disabled(!desk.connected || desk.busy)
            Button {
                if let file = desk.downloadSelection { desk.sheet = .download(file) }
            } label: { Label("下载", systemImage: "arrow.down.doc") }
                .help("下载选中的电子纸项目，可另选本机目录")
                .disabled(!desk.connected || desk.busy || desk.downloadSelection == nil)
            Button { desk.sheet = .sync } label: { Label("同步", systemImage: "arrow.triangle.2.circlepath") }
                .help("设置连接时自动同步的目录").disabled(!desk.connected || desk.busy)
            Button {
                desk.sharing = true
                openWindow(id: "presentation")
            } label: { Label("投屏", systemImage: "rectangle.on.rectangle") }
                .help("在独立窗口显示电子纸画面").disabled(!desk.connected)
        }
        ToolbarItem {
            if desk.connected {
                Menu {
                    Button("刷新设备目录") { desk.refresh(.reader) }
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
}
