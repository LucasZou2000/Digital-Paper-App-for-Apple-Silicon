import Foundation
import Testing
@testable import PaperDesk

private actor AddressLog {
    var hosts = [String]()
    func visit(_ address: ReaderAddress) { hosts.append(address.host) }
}

@MainActor private final class DiscoveryCount {
    var calls = 0
}

final class AutoConnectTests {
    let id = UUID().uuidString
    var store: IdentityStore {
        IdentityStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(id))
    }
    let testIdentity = PaperIdentity(clientID: "test", privateKey: Data([1]), certificate: Data([2]))

    deinit {
        try? FileManager.default.removeItem(at: store.root)
        UserDefaults.standard.removePersistentDomain(forName: id)
    }

    @Test func noPairingMeansNoNetworkAndNoNewFiles() async throws {
        let storage = store
        let finder = SavedReaderSearch(store: { storage }, discover: {
            Issue.record("Unexpected Bonjour request")
            return []
        }, identify: { _ in
            Issue.record("Unexpected network request")
            return "unknown"
        })
        #expect(await finder.find(last: "previous.local", hosts: [:]) == nil)
        #expect(!FileManager.default.fileExists(atPath: storage.root.path))
    }

    @Test func onlySavedAddressesAndBonjourCandidatesAreTriedOnce() async throws {
        let storage = store
        for serial in ["A", "B"] { try storage.save(testIdentity, for: serial) }
        let ids = try storage.savedIDs().sorted()
        try #require(ids.count == 2)
        let addresses = AddressLog()
        let finder = SavedReaderSearch(store: { storage }, discover: {
            ["old.local", "new.local", "new.local", "invalid.example.org"]
        }, identify: { address in
            await addresses.visit(address)
            return "not-paired"
        })
        let saved = [ids[0]: "OLD.local", ids[1]: "second.local", "removed": "forgotten.local"]
        #expect(await finder.find(last: "old.local", hosts: saved) == nil)
        #expect(await addresses.hosts == ["old.local", "second.local", "new.local"])
    }

    @MainActor @Test func startsImmediatelyAndRepeatsUntilPausedOrDisabled() async throws {
        #expect(AutoConnect.cadence == .seconds(300))
        let storage = store
        try storage.save(testIdentity, for: "A")
        let count = DiscoveryCount()
        let finder = SavedReaderSearch(store: { storage }, discover: { count.calls += 1; return [] })
        let monitor = AutoConnect(interval: .milliseconds(60), search: finder)
        let defaults = try #require(UserDefaults(suiteName: id))
        let desk = Desk(defaults: defaults, autoConnect: monitor)
        monitor.start(desk)
        #expect(monitor.attempt != nil)
        for _ in 0..<120 where count.calls < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(count.calls >= 2)
        desk.disconnect()
        let paused = count.calls
        try await Task.sleep(for: .milliseconds(150))
        #expect(count.calls == paused)
        monitor.tick(desk, requested: true)
        await monitor.attempt?.value
        #expect(count.calls > paused)
        desk.autoConnectEnabled = false
        let stopped = count.calls
        try await Task.sleep(for: .milliseconds(150))
        #expect(count.calls == stopped)
        #expect(!Desk(defaults: defaults).autoConnectEnabled)
    }

    @MainActor @Test func manualConnectionCancelsDiscoveryAndNoScansOverlap() async throws {
        let storage = store
        try storage.save(testIdentity, for: "A")
        let count = DiscoveryCount()
        let gate = AsyncStream<Void>.makeStream()
        let finder = SavedReaderSearch(store: { storage }, discover: {
            count.calls += 1
            for await _ in gate.stream { break }
            return ["ignored.local"]
        }, identify: { _ in
            Issue.record("A cancelled discovery must not start a login")
            return "A"
        })
        let monitor = AutoConnect(search: finder)
        let desk = Desk(defaults: try #require(UserDefaults(suiteName: id)), autoConnect: monitor)
        monitor.start(desk)
        let first = try #require(monitor.attempt)
        for _ in 0..<100 where count.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        monitor.start(desk)
        monitor.tick(desk)
        #expect(monitor.attempt == first && count.calls == 1)
        desk.sheet = .connect
        gate.continuation.finish()
        await first.value
        monitor.tick(desk)
        #expect(first.isCancelled && monitor.attempt == nil)
        #expect(desk.sheet == .connect && desk.error == nil && !desk.connected)
    }

    @MainActor @Test func foregroundWorkAndUnsavedSessionsAreLeftAlone() async throws {
        let storage = store
        try storage.save(testIdentity, for: "A")
        let finder = SavedReaderSearch(store: { storage }, discover: {
            Issue.record("Unexpected background discovery")
            return []
        })
        let monitor = AutoConnect(search: finder, check: { _ in Issue.record("Unwanted heartbeat") })
        let desk = Desk(defaults: try #require(UserDefaults(suiteName: id)), autoConnect: monitor)
        let reader = try fixtureReader()
        desk.attach(reader, serial: "A", entries: [])
        monitor.tick(desk)
        await monitor.attempt?.value
        #expect(desk.savedHosts.isEmpty && desk.reader === reader)
        desk.attach(reader, serial: "A", entries: [], savedHost: "reader.local")
        desk.sharing = true
        monitor.tick(desk)
        #expect(monitor.attempt == nil)
        desk.sharing = false
        desk.run("测试传输") {}
        monitor.tick(desk)
        #expect(monitor.attempt == nil)
    }
}
