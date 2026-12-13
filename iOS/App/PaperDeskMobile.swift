import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Explicit wrapper also works with Command Line Tools builds without SwiftUIMacros.
typealias MobileState<Value> = SwiftUI.State<Value>

#if !PAPERDESK_MOBILE_TEST
@main
#endif
struct PaperDeskMobile: App {
    @StateObject private var session = MobileSession()

    init() { StagedPDF.discardPreviousSession() }

    var body: some Scene {
        WindowGroup { MobileRoot(session: session) }
    }
}

struct MobileRoot: View {
    @ObservedObject var session: MobileSession
    var body: some View {
        Group {
            if session.connected {
                NavigationStack(path: $session.path) {
                    ReaderDirectory(session: session, folder: nil)
                        .navigationDestination(for: PaperEntry.self) { folder in
                            ReaderDirectory(session: session, folder: folder)
                        }
                }
            } else {
                NavigationStack { MobileConnection(session: session) }
            }
        }
        .tint(Color(red: 0.03, green: 0.51, blue: 0.46))
        .disabled(session.busy)
        .overlay {
            if let status = session.activity {
                VStack(spacing: 14) {
                    ProgressView()
                    Text(status).font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.center).lineLimit(4).truncationMode(.middle)
                }
                .padding(22).frame(maxWidth: 290)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
                .shadow(color: .black.opacity(0.09), radius: 16, y: 5)
                .accessibilityElement(children: .combine)
            }
        }
        .alert(item: $session.prompt) { prompt in
            switch prompt {
            case .error(let message):
                return Alert(title: Text("操作未完成"), message: Text(message), dismissButton: .default(Text("好")))
            case .upload(let item):
                let size = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
                let renamed = item.name == item.originalName ? "" : "已有同名项目，将给新副本加编号。\n\n"
                return Alert(title: Text("上传到电子纸？"),
                             message: Text(renamed + "\(item.name) · \(size)\n\n目标目录\n\(item.folder.path)"),
                             primaryButton: .default(Text("上传")) { session.upload(item) },
                             secondaryButton: .cancel(Text("取消")))
            }
        }
        .sheet(item: $session.export) { pdf in
            SaveInFiles(file: pdf) { destination in
                session.export = nil
                if let destination { session.notice = "已存到「文件」 · " + destination.lastPathComponent }
            }.ignoresSafeArea()
        }
        .onAppear { session.reconnectOnce() }
    }
}

/// Give Files the original PDF. The system handles the chosen provider, name
/// and any replace prompt. Never turn pages into images or store a provider URL.
struct SaveInFiles: UIViewControllerRepresentable {
    let file: StagedPDF
    let completion: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let owner: SaveInFiles
        init(_ owner: SaveInFiles) { self.owner = owner }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { owner.completion(nil) }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            owner.completion(urls.first)
        }
    }
}
