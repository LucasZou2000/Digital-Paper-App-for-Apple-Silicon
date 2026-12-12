import Foundation
import Security
import Darwin

struct PaperError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ReaderAddress: Hashable, Sendable {
    let host: String

    init(_ raw: String) throws {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        var ipv4 = in_addr(), ipv6 = in6_addr()
        let pair = value.split(separator: "%", omittingEmptySubsequences: false)
        if inet_pton(AF_INET, value, &ipv4) == 1 {
            host = value
        } else if (1...2).contains(pair.count), inet_pton(AF_INET6, String(pair[0]), &ipv6) == 1,
                  pair.count == 1 || pair[1].wholeMatch(of: #/[a-z0-9_.-]+/#) != nil {
            host = "[" + value.replacingOccurrences(of: "%", with: "%25") + "]"
        } else if value.wholeMatch(of: #/[a-z0-9_-]+(\.[a-z0-9_-]+)*\.local\.?/#) != nil {
            host = value
        } else {
            throw PaperError("请输入电子纸的 IP 或 .local 主机名，不带 http、端口或路径。")
        }
    }
}

struct HTTPFailure: LocalizedError {
    let status: Int
    var errorDescription: String? {
        switch status {
        case 401, 403: return "电子纸拒绝了请求（\(status)）。请检查配对码或重新连接。"
        case 404: return "电子纸上没有找到此项目或功能。"
        case 409: return "设备上已有同名项目，未覆盖。"
        case 507: return "电子纸空间不足。"
        default: return "电子纸返回 HTTP \(status)。请解锁设备并刷新。"
        }
    }
}

struct Reply {
    let data: Data
    let http: HTTPURLResponse
    func decoded<T: Decodable>(_ type: T.Type) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw PaperError("无法读取设备响应。请确认地址属于兼容的 Digital Paper。") }
    }
}

// A device issues its own CA during PIN registration. Trust only that anchor,
// not public CAs, and don't require the changing LAN address to be in the SAN.
private final class DeviceTrust: NSObject, URLSessionTaskDelegate, Sendable {
    let anchor: Data?
    init(_ anchor: Data?) { self.anchor = anchor }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let anchor, let cert = SecCertificateCreateWithData(nil, anchor as CFData),
              SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil)
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}

/// Receive bounded chunks on URLSession's serial delegate queue. Returning a
/// stream of chunks to an async consumer would allow an unbounded write backlog.
private final class PreviewReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let sink: PreviewSink
    private let done: AsyncThrowingStream<HTTPURLResponse, Error>.Continuation
    private var failure: Error?

    init(_ sink: PreviewSink, done: AsyncThrowingStream<HTTPURLResponse, Error>.Continuation) {
        self.sink = sink
        self.done = done
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            if http.statusCode != 200 { failure = HTTPFailure(status: http.statusCode) }
            else if http.value(forHTTPHeaderField: "Content-Range") != nil {
                failure = PaperError("电子纸只返回了部分文件，请重试。")
            } else if http.expectedContentLength > Int64(sink.limit)
                        || (http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? 0) > Int64(sink.limit) {
                failure = PreviewPolicy.tooLarge
            }
        } else { failure = PaperError("设备响应无效。") }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do { try sink.append(data) }
        catch { failure = error; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let problem = failure ?? error { done.finish(throwing: problem) }
        else if let http = task.response as? HTTPURLResponse {
            done.yield(http)
            done.finish()
        } else { done.finish(throwing: PaperError("设备没有返回预览。")) }
    }

    static func receive(_ request: URLRequest, in session: URLSession, sink: PreviewSink) async throws -> Reply {
        let (responses, done) = AsyncThrowingStream<HTTPURLResponse, Error>.makeStream()
        let task = session.dataTask(with: request)
        task.delegate = PreviewReceiver(sink, done: done)
        task.resume()
        defer { task.cancel() }
        for try await http in responses { return Reply(data: Data(), http: http) }
        throw CancellationError()
    }
}

final class Channel: Sendable {
    private let endpoint: String
    private let session: URLSession

    init(_ address: ReaderAddress, certificate: Data? = nil) {
        endpoint = certificate == nil ? "http://\(address.host):8080" : "https://\(address.host):8443"
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 300
        session = URLSession(configuration: config, delegate: DeviceTrust(certificate), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    @discardableResult
    func call(_ method: String, _ path: String, cookie: String? = nil, body: Data? = nil,
              type: String = "application/json", timeout: TimeInterval? = nil, preview: PreviewSink? = nil) async throws -> Reply {
        guard path.hasPrefix("/"), let url = URL(string: endpoint + path) else {
            throw PaperError("设备地址格式不正确。")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if let body {
            request.setValue(type, forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        if let preview { return try await PreviewReceiver.receive(request, in: session, sink: preview) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PaperError("设备响应无效。") }
        guard (200..<300).contains(http.statusCode) else { throw HTTPFailure(status: http.statusCode) }
        return Reply(data: data, http: http)
    }
}

enum IdentityStore {
    private static func query(_ serial: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.LucasZou2000.PaperDesk.device",
         kSecAttrAccount as String: serial]
    }

    static func read(_ serial: String) throws -> PaperIdentity? {
        var request = query(serial)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw PaperError("无法读取钥匙串（\(status)），请允许 PaperDesk 访问配对记录。")
        }
        return try JSONDecoder().decode(PaperIdentity.self, from: data)
    }

    static func save(_ identity: PaperIdentity, for serial: String) throws {
        let match = query(serial)
        let values: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(identity),
                                      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemAdd(match.merging(values) { _, v in v } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(match as CFDictionary, values as CFDictionary)
        }
        guard status == errSecSuccess else { throw PaperError("设备已配对，但钥匙串保存失败（\(status)）。") }
    }
}
