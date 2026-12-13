import Foundation
import Testing
@testable import PaperDesk

final class IdentityStoreTests {
    private let store = IdentityStore(root: FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString))
    private let identity = PaperIdentity(clientID: "example-client-with-long-id", privateKey: Data(repeating: 77, count: 96),
                                         certificate: Data([0, 4, 3, 2]))

    deinit { try? FileManager.default.removeItem(at: store.root) }

    private func location(_ serial: String, key: Bool) -> URL {
        let name = Wire.digest(Data(serial.utf8))
        return store.root.appendingPathComponent(key ? "LocalKeys/\(name).key" : "PairedDevices/\(name).sealed")
    }

    @Test func sealedRecordRoundTripAndPermissions() throws {
        let serial = "device/1"
        #expect(try store.read(serial) == nil)
        #expect(!FileManager.default.fileExists(atPath: store.root.path))
        try store.save(identity, for: serial)
        let key = location(serial, key: true)
        let record = location(serial, key: false)
        let first = try Data(contentsOf: record)
        #expect(first.range(of: identity.privateKey) == nil)
        #expect(first.range(of: Data(identity.clientID.utf8)) == nil)
        #expect(try Data(contentsOf: key).count == 32)
        for path in [store.root, key.deletingLastPathComponent(), record.deletingLastPathComponent(), key, record] {
            let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
            let mode = try #require(attrs[.posixPermissions] as? NSNumber)
            #expect(mode.intValue == (path == key || path == record ? 0o600 : 0o700))
        }
        let reopened = IdentityStore(root: store.root)
        let decoded = try #require(try reopened.read(serial))
        #expect(decoded.clientID == identity.clientID)
        #expect(decoded.privateKey == identity.privateKey)
        #expect(decoded.certificate == identity.certificate)
        try reopened.save(identity, for: serial)
        #expect(try Data(contentsOf: record) != first)
        #expect(try reopened.read("device/2") == nil)
    }

    @Test func rejectTamperingAndCrossDeviceCopies() throws {
        try store.save(identity, for: "A")
        try store.save(identity, for: "B")
        let a = location("A", key: false)
        let b = location("B", key: false)
        let key = try Data(contentsOf: location("A", key: true))
        #expect(try Data(contentsOf: location("B", key: true)) != key)
        var file = try Data(contentsOf: a)
        try file.write(to: b)
        try key.write(to: location("B", key: true))
        #expect(throws: PaperError.self) { try store.read("B") }
        file[file.count - 1] ^= 1
        try file.write(to: a)
        #expect(throws: PaperError.self) { try store.read("A") }
        try store.save(identity, for: "A")
        #expect(try store.read("A")?.privateKey == identity.privateKey)
    }

    @Test func failClosedOnSharedOrLinkedKey() throws {
        try store.save(identity, for: "A")
        let key = location("A", key: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key.path)
        #expect(throws: PaperError.self) { try store.read("A") }
        let target = store.root.appendingPathComponent("real")
        try FileManager.default.moveItem(at: key, to: target)
        try FileManager.default.createSymbolicLink(at: key, withDestinationURL: target)
        #expect(throws: PaperError.self) { try store.read("A") }
        #expect(throws: PaperError.self) { try store.save(identity, for: "A") }
    }

    @Test func truncatedKeyRequiresNewPairingAndNeverRepairsOnRead() throws {
        try store.save(identity, for: "A")
        let file = location("A", key: true)
        try Data().write(to: file)
        #expect(throws: PaperError.self) { try store.read("A") }
        #expect(try Data(contentsOf: file).isEmpty)
        try store.save(identity, for: "A")
        #expect(try Data(contentsOf: file).count == 32)
        #expect(try store.read("A")?.clientID == identity.clientID)
    }
}
