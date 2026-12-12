import SwiftUI

/// Each request finishes before the next one begins. Only connectivity errors
/// are retried. Concealing or closing the window also invalidates late responses.
@MainActor final class ScreenFeed: ObservableObject {
    @Published private(set) var image: NSImage?
    @Published private(set) var lastUpdate: Date?
    @Published private(set) var failure: String?
    @Published private(set) var retry = 0
    private var generation = 0

    func reset() {
        generation += 1
        image = nil
        lastUpdate = nil
        failure = nil
        retry = 0
    }

    func play(interval: Int, fetch: () async throws -> Data) async {
        guard !Task.isCancelled else { return }
        generation += 1
        let current = generation
        failure = nil
        retry = 0
        while current == generation && !Task.isCancelled {
            let next = ContinuousClock.now.advanced(by: .milliseconds(interval))
            do {
                let bytes = try await fetch()
                guard current == generation, !Task.isCancelled else { return }
                guard let frame = NSImage(data: bytes), frame.isValid else {
                    throw PaperError("无法解码当前屏幕图像。")
                }
                image = frame
                lastUpdate = Date()
                retry = 0
                try await Task.sleep(until: next, clock: .continuous)
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                image = nil
                lastUpdate = nil
                if let urlError = error as? URLError, retry < 3,
                   [.timedOut, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost,
                    .notConnectedToInternet].contains(urlError.code) {
                    retry += 1
                    try? await Task.sleep(for: .milliseconds(500 << (retry - 1)))
                } else {
                    retry = 0
                    // A transport error can contain the reader's address or a local path.
                    // Never display raw diagnostics on the shared meeting surface.
                    if let http = error as? HTTPFailure, [401, 403].contains(http.status) {
                        failure = "投屏连接已失效，请按 ⌘1 返回文库重新连接。"
                    } else {
                        failure = "无法获取电子纸画面，请检查连接后重试。"
                    }
                    return
                }
            }
        }
    }
}

/// Keep the meeting surface independent of the library, names and pairing UI.
struct Presentation: View {
    @EnvironmentObject private var desk: Desk
    @StateObject private var feed = ScreenFeed()
    @ViewState private var paused = false
    @ViewState private var obscured = false
    @ViewState private var angle = 0
    @AppStorage("screenInterval") private var interval = 500
    @ViewState private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { area in
                ZStack {
                    Color.black
                    if !desk.sharing || !desk.connected {
                        VStack(spacing: 14) {
                            if desk.connected {
                                Button("开始投屏") { desk.sharing = true }.buttonStyle(.borderedProminent)
                            } else {
                                message("按 ⌘1 返回文库，连接电子纸后开始投屏。", "display")
                            }
                        }
                    } else if obscured {
                        message("画面已隐藏", "eye.slash")
                    } else if let failure = feed.failure {
                        VStack(spacing: 16) {
                            message(failure, "wifi.exclamationmark")
                            Button("重试") { attempt += 1 }.buttonStyle(.borderedProminent)
                        }
                    } else if feed.retry > 0 {
                        message("连接中断，正在重试（\(feed.retry)/3）", "wifi.exclamationmark")
                    } else if let frame = feed.image {
                        let rotated = angle % 2 == 1
                        Image(nsImage: frame).resizable().interpolation(.high).scaledToFit()
                            .frame(width: rotated ? area.size.height : area.size.width,
                                   height: rotated ? area.size.width : area.size.height)
                            .rotationEffect(.degrees(Double(angle * 90)))
                    } else if paused {
                        message("已暂停", "pause.fill")
                    } else { ProgressView().colorScheme(.dark) }
                }
                .frame(width: area.size.width, height: area.size.height)
            }.clipped()
            HStack(spacing: 12) {
                Circle().fill(status.color).frame(width: 8, height: 8)
                Text(status.label).font(.callout)
                if let time = feed.lastUpdate {
                    Text(time, format: .dateTime.hour().minute().second())
                        .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Picker("请求间隔", selection: $interval) {
                    Text("0.25 秒").tag(250)
                    Text("0.5 秒").tag(500)
                    Text("1 秒").tag(1000)
                    Text("2 秒").tag(2000)
                }.labelsHidden().frame(width: 94).help("两次请求之间的最短间隔")
                Button { angle = (angle + 1) % 4 } label: { Image(systemName: "rotate.right") }.help("向右旋转")
                Button { paused.toggle() } label: {
                    Label(paused ? "继续" : "暂停", systemImage: paused ? "play.fill" : "pause.fill")
                }.disabled(obscured || feed.failure != nil || feed.retry > 0)
                Button {
                    feed.reset()
                    paused = false
                    obscured.toggle()
                } label: {
                    Label(obscured ? "显示" : "隐藏", systemImage: obscured ? "eye" : "eye.slash")
                }.keyboardShortcut("h", modifiers: [.command, .shift])
            }
            .disabled(!desk.sharing || !desk.connected).padding(.horizontal, 18).frame(height: 48)
        }
        .frame(minWidth: 540, minHeight: 420)
        .task(id: "\(desk.deviceID)-\(live)-\(interval)-\(attempt)") {
            guard live, let reader = desk.reader else { return }
            await feed.play(interval: max(250, interval)) { try await reader.screenshot() }
        }
        .onChange(of: desk.sharing) { if !desk.sharing { feed.reset(); paused = false } }
        .onDisappear { desk.sharing = false; feed.reset() }
    }

    private var live: Bool { desk.sharing && desk.connected && !paused && !obscured }

    private var status: (label: String, color: Color) {
        if !desk.sharing || !desk.connected { return ("未投屏", .secondary) }
        if obscured { return ("已隐藏", .secondary) }
        if paused { return ("已暂停", .orange) }
        if feed.failure != nil { return ("已中断", .red) }
        if feed.retry > 0 { return ("重连中", .orange) }
        return feed.image == nil ? ("正在连接", .secondary) : ("投屏中", .green)
    }

    private func message(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon).foregroundStyle(.white.opacity(0.85)).padding()
    }
}
