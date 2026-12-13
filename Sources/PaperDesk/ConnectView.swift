import SwiftUI

// Resolve only devices advertised as Digital Paper. No subnet probing.
final class Discovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var hosts: [String: String] = [:]
    private let browser = NetServiceBrowser()
    private var pending: [NetService] = []

    func start() {
        browser.delegate = self
        browser.searchForServices(ofType: "_digitalpaper._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.delegate = nil
        browser.stop()
        pending.forEach { $0.delegate = nil; $0.stop() }
        pending.removeAll()
    }

    @MainActor static func advertisedHosts() async -> [String] {
        let discovery = Discovery()
        discovery.start()
        defer { discovery.stop() }
        do { try await Task.sleep(for: .seconds(5)) } catch { return [] }
        return discovery.hosts.values.sorted()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        pending.append(service)
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        hosts[service.name] = nil
        pending.removeAll { $0 == service }
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        for data in service.addresses ?? [] {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = data.withUnsafeBytes { bytes -> Bool in
                guard let addr = bytes.bindMemory(to: sockaddr.self).baseAddress else { return false }
                return getnameinfo(addr, socklen_t(data.count), &buffer, socklen_t(buffer.count),
                                   nil, 0, NI_NUMERICHOST) == 0
            }
            if ok {
                let host = String(cString: buffer)
                if hosts[service.name] == nil || !host.contains(":") { hosts[service.name] = host }
            }
        }
        if hosts[service.name] == nil, let name = service.hostName { hosts[service.name] = name }
    }
}

struct ConnectView: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @StateObject private var discovery = Discovery()
    @AppStorage("readerHost") private var lastHost = "digitalpaper.local"
    @ViewState private var host = ""
    @ViewState private var pin = ""
    @ViewState private var pairing: Registration?
    @ViewState private var serial = ""
    @ViewState private var remember = true
    @ViewState private var working = false
    @ViewState private var message: String?
    @ViewState private var job: Task<Void, Never>?
    @FocusState private var pinFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("连接 Digital Paper", systemImage: "ipad.and.iphone").font(.title2.bold())
            if pairing != nil {
                Text("请在电子纸上查看配对码，并在下方输入。配对码不会保存。")
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("电子纸显示的配对码", text: $pin).focused($pinFocused)
                    .textFieldStyle(.roundedBorder).controlSize(.large).disabled(working)
                Toggle("在本机加密保存配对记录，供以后连接使用", isOn: $remember)
                    .disabled(working)
                if remember && desk.autoConnectEnabled {
                    Text("下次启动会自动连接，离线时每 5 分钟重试。可在「电子纸」菜单关闭。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("密钥与记录分开保存在当前用户目录，不读取钥匙串。同一账户下能读取两者的程序仍可解密。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("解锁电子纸，接入同一 Wi-Fi 或使用可传数据的 USB 线。可选择发现的设备，或输入电子纸的 IP 地址。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(discovery.hosts.keys.sorted(), id: \.self) { name in
                    Button {
                        host = discovery.hosts[name] ?? host
                    } label: {
                        HStack {
                            Label(name, systemImage: "ipad")
                            Spacer()
                            Text(discovery.hosts[name] ?? "").foregroundStyle(.secondary)
                        }.padding(6)
                    }.disabled(working)
                }
                TextField("IP 地址或 .local 主机名", text: $host)
                    .textFieldStyle(.roundedBorder).controlSize(.large).disabled(working)
                Text("首次使用本地加密存储需在电子纸上重新配对一次。不会读取旧钥匙串。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message {
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                Button("取消") { job?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                if pairing == nil && message != nil {
                    Button("重新配对") { connect(force: true) }.disabled(working)
                }
                Button(pairing == nil ? "连接" : "确认配对") { connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || (pairing == nil ? host.isEmpty : pin.isEmpty))
            }
        }
        .padding(26).frame(width: 460)
        .onAppear { host = lastHost; discovery.start() }
        .onDisappear {
            job?.cancel()
            discovery.stop()
            if let pairing { Task { await pairing.cancel() } }
            pin = ""
        }
    }

    private func connect(force: Bool = false) {
        message = nil
        working = true
        job = Task { @MainActor in
            defer { working = false }
            do {
                let address = try ReaderAddress(host)
                let identity: PaperIdentity
                let isNew = pairing != nil
                if let registration = pairing {
                    let code = pin.trimmingCharacters(in: .whitespacesAndNewlines)
                    pin = ""
                    pairing = nil
                    identity = try await registration.complete(pin: code)
                    try Task.checkCancellation()
                } else {
                    let registration = Registration(address)
                    serial = try await registration.serialNumber()
                    try Task.checkCancellation()
                    if !force, let stored = try IdentityStore.live.read(serial) {
                        identity = stored
                    } else {
                        try await registration.begin()
                        if Task.isCancelled { await registration.cancel(); return }
                        pairing = registration
                        pinFocused = true
                        return
                    }
                }
                let reader = Reader(address, identity: identity)
                let items = try await reader.initialEntries()
                try Task.checkCancellation()
                if remember && isNew { try IdentityStore.live.save(identity, for: serial) }
                desk.attach(reader, serial: serial, entries: items, savedHost: remember ? host : nil)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
