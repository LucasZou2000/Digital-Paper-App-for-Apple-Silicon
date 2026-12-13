import SwiftUI

struct MobileConnection: View {
    @ObservedObject var session: MobileSession
    @StateObject private var discovery = Discovery()
    @MobileState private var code = ""
    @FocusState private var editingPIN: Bool

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    Image(systemName: session.awaitingPIN ? "lock.rectangle" : "ipad.and.iphone")
                        .font(.system(size: 28, weight: .medium))
                        .frame(width: 54, height: 54)
                        .foregroundStyle(.tint).background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(session.awaitingPIN ? "在电子纸上查看配对码" : "连接 Digital Paper").font(.headline)
                        Text(session.awaitingPIN ? session.host : "解锁电子纸，接入同一 Wi-Fi。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 6)
            }
            if session.awaitingPIN {
                Section {
                    SecureField("配对码", text: $code)
                        .textContentType(.oneTimeCode).focused($editingPIN)
                        .keyboardType(.asciiCapable).autocorrectionDisabled()
                        .textInputAutocapitalization(.never).submitLabel(.done)
                        .onSubmit { submitPIN() }
                    Toggle("在此设备记住电子纸", isOn: $session.remember)
                } footer: {
                    Text("配对码不会保存。记住设备后，配对记录会在本机加密保存，打开 App 时尝试重连。")
                }
                Section {
                    Button("完成配对") { submitPIN() }.disabled(code.isEmpty)
                    Button("返回") { code = ""; session.cancelPairing() }
                }
            } else {
                if !discovery.hosts.isEmpty {
                    Section("附近的电子纸") {
                        ForEach(discovery.hosts.keys.sorted(), id: \.self) { name in
                            if let host = discovery.hosts[name] {
                                Button {
                                    session.host = host
                                    session.connect()
                                } label: {
                                    HStack {
                                        Label(name, systemImage: "ipad")
                                        Spacer()
                                        Text(host).font(.footnote).foregroundStyle(.secondary)
                                        Image(systemName: "chevron.right").font(.caption)
                                    }
                                }
                            }
                        }
                    }
                }
                Section {
                    TextField("IP 地址或 .local 主机名", text: $session.host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL).submitLabel(.go)
                        .onSubmit { if canConnect { session.connect() } }
                    Button("连接电子纸") { session.connect() }.disabled(!canConnect)
                    if session.canPairAgain {
                        Button("重新配对") { session.connect(forcePair: true) }.disabled(!canConnect)
                    }
                } header: {
                    Text("设备地址")
                } footer: {
                    Text("请允许访问本地网络。如果未发现设备，可输入电子纸 Wi-Fi 设置中显示的 IP 地址。")
                }
                if let notice = session.notice { Text(notice).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("PaperDesk")
        .scrollDismissesKeyboard(.interactively)
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop(); code = "" }
        .onChange(of: session.awaitingPIN) { _, waiting in editingPIN = waiting }
    }

    private var canConnect: Bool { !session.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submitPIN() {
        guard !session.busy else { return }
        let pin = code
        code = ""
        session.pair(pin)
    }
}
