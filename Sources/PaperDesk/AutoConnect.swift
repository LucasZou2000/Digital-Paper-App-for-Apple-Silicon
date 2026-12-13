import Foundation

struct SavedConnection: Sendable {
    let reader: Reader
    let serial: String
    let host: String
    let entries: [PaperEntry]
}

/// Only previously successful addresses and Sony's Bonjour service are candidates.
/// A serial selects a local identity. The pinned TLS session must still authenticate.
struct SavedReaderSearch: Sendable {
    var store: @Sendable () throws -> IdentityStore = { try .live }
    var discover: @MainActor @Sendable () async -> [String] = { await Discovery.advertisedHosts() }
    var identify: @Sendable (ReaderAddress) async throws -> String = {
        try await Registration($0).serialNumber(timeout: 3)
    }

    func find(last: String?, hosts: [String: String]) async -> SavedConnection? {
        guard let store = try? store(), let saved = try? store.savedIDs(), !saved.isEmpty else { return nil }
        var tried = Set<ReaderAddress>()
        func attempt(_ candidates: [String]) async -> SavedConnection? {
            for host in candidates {
                if Task.isCancelled { return nil }
                guard let address = try? ReaderAddress(host), tried.insert(address).inserted else { continue }
                do {
                    let serial = try await identify(address)
                    try Task.checkCancellation()
                    guard saved.contains(Wire.digest(Data(serial.utf8))),
                          let identity = try store.read(serial) else { continue }
                    let reader = Reader(address, identity: identity)
                    let entries = try await reader.initialEntries()
                    try Task.checkCancellation()
                    return SavedConnection(reader: reader, serial: serial, host: host, entries: entries)
                } catch {
                    // An offline or unknown device never starts PIN registration.
                    if Task.isCancelled { return nil }
                }
            }
            return nil
        }
        // Earlier builds saved only readerHost. Learn a per-device address on success.
        let known = saved.sorted().compactMap { hosts[$0] }
        if let found = await attempt([last].compactMap { $0 } + known) { return found }
        guard !Task.isCancelled else { return nil }
        return await attempt(discover())
    }
}

/// One schedule for the app's lifetime, independent of SwiftUI window recreation.
@MainActor final class AutoConnect {
    nonisolated static let cadence: Duration = .seconds(300)
    private let interval: Duration
    private let search: SavedReaderSearch
    private let check: @Sendable (Reader) async throws -> Void
    private var timer: Task<Void, Never>?
    private(set) var attempt: Task<Void, Never>?
    private var generation = 0
    private var paused = false

    init(interval: Duration = AutoConnect.cadence, search: SavedReaderSearch = .init(),
         check: @escaping @Sendable (Reader) async throws -> Void = { try await $0.checkSession() }) {
        self.interval = interval
        self.search = search
        self.check = check
    }

    deinit { timer?.cancel(); attempt?.cancel() }

    func start(_ desk: Desk) {
        // Reopening a closed library can retry an offline reader, without
        // installing another timer or undoing a deliberate disconnection.
        guard timer == nil else {
            if !desk.connected { tick(desk) }
            return
        }
        tick(desk)
        let interval = interval
        timer = Task { [weak self, weak desk] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, let desk else { return }
                self.tick(desk)
            }
        }
    }

    func cancel() {
        generation += 1
        attempt?.cancel()
        attempt = nil
    }

    func pause() { paused = true; cancel() }
    func resume() { paused = false }

    private func available(_ desk: Desk) -> Bool {
        desk.autoConnectEnabled && !paused && !desk.busy && desk.sheet == nil && desk.error == nil &&
            !desk.sharing && desk.conflicts.isEmpty && desk.preview?.shelf != .reader
    }

    func tick(_ desk: Desk, requested: Bool = false) {
        if requested { resume() }
        guard attempt == nil, available(desk) else { return }
        let ticket = generation
        attempt = Task { [weak self, weak desk] in
            guard let self, let desk else { return }
            defer { if self.generation == ticket { self.attempt = nil } }
            guard !Task.isCancelled, self.available(desk) else { return }
            if let reader = desk.reader {
                guard desk.canReconnect else { return }
                do { try await self.check(reader); return }
                catch {
                    guard !Task.isCancelled, self.available(desk), desk.reader === reader else { return }
                    desk.disconnect(manual: false)
                }
            }
            let found = await self.search.find(last: desk.lastHost, hosts: desk.savedHosts)
            guard !Task.isCancelled, self.available(desk), !desk.connected else { return }
            if let found {
                desk.attach(found.reader, serial: found.serial, entries: found.entries,
                            savedHost: found.host, automatic: true)
            } else if requested {
                desk.notice = "未找到可连接的已配对电子纸，将在下次检查时重试"
            }
        }
    }
}
