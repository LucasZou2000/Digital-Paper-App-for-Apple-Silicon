import Foundation
import Combine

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
