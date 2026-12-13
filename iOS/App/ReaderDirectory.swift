import SwiftUI
import UniformTypeIdentifiers

struct ReaderDirectory: View {
    @ObservedObject var session: MobileSession
    let folder: PaperEntry?
    @MobileState private var search = ""
    @MobileState private var importing = false

    var body: some View {
        let items = session.contents(of: folder, matching: search)
        List {
            Section {
                ForEach(items) { item in
                    if item.isFolder {
                        NavigationLink(value: item) {
                            Label(item.name, systemImage: "folder.fill").padding(.vertical, 7)
                        }
                    } else {
                        Button { session.download(item) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "doc.text").font(.title3).frame(width: 22)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name).foregroundStyle(.primary).lineLimit(2).truncationMode(.middle)
                                    if let bytes = item.size, bytes >= 0 {
                                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "arrow.down.circle").font(.title3).foregroundStyle(.tint)
                            }
                            .padding(.vertical, 5).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下载 \(item.name) 到「文件」")
                    }
                }
            } header: {
                HStack {
                    Text(folder?.path ?? "Document").lineLimit(1).truncationMode(.middle).textCase(nil)
                    Spacer()
                    Text("\(items.count) 项").monospacedDigit()
                }
            }
        }
        .overlay {
            if items.isEmpty {
                if search.isEmpty {
                    ContentUnavailableView("文件夹为空", systemImage: "folder",
                                           description: Text("从「文件」选一份 PDF 上传到这里。"))
                } else { ContentUnavailableView.search(text: search) }
            }
        }
        .navigationTitle(folder?.name ?? "电子纸")
        .navigationBarTitleDisplayMode(folder == nil ? .large : .inline)
        .searchable(text: $search, prompt: "搜索当前文件夹")
        .refreshable { await session.refresh() }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { Task { await session.refresh() } } label: { Label("刷新目录", systemImage: "arrow.clockwise") }
                Menu {
                    Label(session.host, systemImage: "wifi")
                    Button("断开连接", systemImage: "eject", role: .destructive) { session.disconnect() }
                } label: { Label("连接选项", systemImage: "ellipsis.circle") }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                if let notice = session.notice {
                    HStack {
                        Text(notice).lineLimit(2).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button { session.notice = nil } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.accessibilityLabel("关闭提示")
                            .buttonStyle(.plain)
                    }.font(.subheadline)
                }
                Button {
                    importing = true
                } label: {
                    Label("从「文件」上传 PDF", systemImage: "arrow.up.doc")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                if session.notice == nil {
                    Text("轻点 PDF 下载到「文件」").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: 600).frame(maxWidth: .infinity)
            .background(.bar)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf]) { result in
            switch result {
            case .success(let url):
                search = ""
                session.importPDF(url, in: folder)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { session.prompt = .error(error.localizedDescription) }
            }
        }
    }
}
