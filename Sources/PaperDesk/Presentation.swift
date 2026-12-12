import SwiftUI

/// A separate window so a meeting can share just the reader, without the library.
struct Presentation: View {
    @EnvironmentObject private var desk: Desk
    @ViewState private var frame: NSImage?
    @ViewState private var paused = false
    @ViewState private var obscured = false
    @ViewState private var lastUpdate: Date?
    @ViewState private var failure: String?
    @ViewState private var angle = 0
    @ViewState private var interval = 500
    @ViewState private var retry = 0

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { area in
                ZStack {
                    Color.black
                    if !desk.sharing || desk.reader == nil {
                        message("尚未开始投屏", "display")
                    } else if obscured {
                        message("画面已隐藏", "eye.slash")
                    } else if let failure {
                        VStack(spacing: 16) {
                            message(failure, "wifi.exclamationmark")
                            Button("重试") { retry += 1 }.buttonStyle(.borderedProminent)
                        }
                    } else if let frame {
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
            HStack(spacing: 16) {
                Circle().fill(failure != nil ? Color.red : (live ? .green : .secondary)).frame(width: 8, height: 8)
                if let lastUpdate {
                    Text(lastUpdate, style: .time).monospacedDigit().foregroundStyle(.secondary)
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
                }.disabled(obscured)
                Button {
                    frame = nil
                    paused = false
                    obscured.toggle()
                } label: {
                    Label(obscured ? "显示" : "隐藏", systemImage: obscured ? "eye" : "eye.slash")
                }.keyboardShortcut("h", modifiers: [.command, .shift])
            }
            .disabled(!desk.sharing || !desk.connected).padding(.horizontal, 18).frame(height: 48)
        }
        .frame(minWidth: 530, minHeight: 420)
        .task(id: "\(desk.deviceID)-\(live)-\(interval)-\(retry)") { await stream() }
        .onDisappear { desk.sharing = false; frame = nil }
    }

    private var live: Bool { desk.sharing && desk.connected && !paused && !obscured }

    private func message(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon).foregroundStyle(.white.opacity(0.85)).padding()
    }

    private func stream() async {
        guard live, let reader = desk.reader else {
            if !desk.sharing { frame = nil; lastUpdate = nil }
            return
        }
        failure = nil
        do {
            while !Task.isCancelled {
                let next = ContinuousClock.now.advanced(by: .milliseconds(interval))
                let bytes = try await reader.screenshot()
                try Task.checkCancellation()
                guard let image = NSImage(data: bytes), image.isValid else {
                    throw PaperError("无法解码当前屏幕图像。")
                }
                frame = image
                lastUpdate = Date()
                try await Task.sleep(until: next, clock: .continuous)
            }
        } catch {
            if !Task.isCancelled { frame = nil; failure = error.localizedDescription }
        }
    }
}
