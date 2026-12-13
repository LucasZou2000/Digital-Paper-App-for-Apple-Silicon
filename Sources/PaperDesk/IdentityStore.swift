import Foundation
import CryptoKit
import Darwin

/// No Keychain access, including migration. This protects a copied record, not
/// an attacker with read access to both local files.
struct IdentityStore: Sendable {
    static var live: IdentityStore {
        get throws {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
            return IdentityStore(root: support.appendingPathComponent("io.github.LucasZou2000.PaperDesk"))
        }
    }
    let root: URL
    private var keys: URL { root.appendingPathComponent("LocalKeys") }
    private var records: URL { root.appendingPathComponent("PairedDevices") }
    private let invalid = PaperError("本机配对记录不可用或已损坏。请用电子纸上的配对码重新配对。")

    private func directory(_ url: URL, create: Bool) throws {
        if create, mkdir(url.path, 0o700) != 0 && errno != EEXIST { throw invalid }
        var s = stat()
        if lstat(url.path, &s) != 0 {
            if !create, errno == ENOENT { return }
            throw invalid
        }
        guard (s.st_mode & S_IFMT) == S_IFDIR,
              s.st_uid == geteuid(), (s.st_mode & 0o077) == 0 else { throw invalid }
    }

    private func urls(_ serial: String, create: Bool) throws -> (key: URL, record: URL) {
        guard !serial.isEmpty else { throw invalid }
        try directory(root, create: create)
        #if os(iOS)
        if create {
            var folder = root
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try folder.setResourceValues(attributes)
        }
        #endif
        try directory(keys, create: create)
        try directory(records, create: create)
        let name = Wire.digest(Data(serial.utf8))
        return (keys.appendingPathComponent(name + ".key"), records.appendingPathComponent(name + ".sealed"))
    }

    private func bytes(_ url: URL, keyFile: Bool = false) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw invalid }
        // A truncated key cannot decrypt anything. Only an explicit new pairing
        // may replace it, after the type, ownership and permission checks above.
        if keyFile && info.st_size != 32 { return Data() }
        guard info.st_size > 0, info.st_size < 1_048_576 else { throw invalid }
        guard let data = try handle.readToEnd() else { throw invalid }
        return data
    }

    private func write(_ data: Data, to url: URL, replace: Bool) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw invalid }
        defer { unlink(temp.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temp.path)
        #endif
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        if replace {
            guard rename(temp.path, url.path) == 0 else { throw invalid }
        } else {
            guard link(temp.path, url.path) == 0 else { throw invalid }
        }
    }

    private func context(_ serial: String) -> Data {
        Data(("PaperDesk identity v1\0" + serial).utf8)
    }

    // Enumerate opaque names only. Decrypt a record only after a reader has
    // reported the corresponding serial number.
    func savedIDs() throws -> Set<String> {
        try directory(root, create: false)
        try directory(keys, create: false)
        try directory(records, create: false)
        let fm = FileManager.default
        guard fm.fileExists(atPath: records.path), fm.fileExists(atPath: keys.path) else { return [] }
        let keyNames = Set(try fm.contentsOfDirectory(atPath: keys.path))
        return Set(try fm.contentsOfDirectory(atPath: records.path).compactMap { file in
            guard file.hasSuffix(".sealed") else { return nil }
            let id = String(file.dropLast(".sealed".count))
            return id.count == 44 && keyNames.contains(id + ".key") ? id : nil
        })
    }

    func read(_ serial: String) throws -> PaperIdentity? {
        let paths = try urls(serial, create: false)
        guard let data = try bytes(paths.record) else { return nil }
        guard let key = try bytes(paths.key, keyFile: true), key.count == 32 else { throw invalid }
        do {
            let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: data),
                                         using: SymmetricKey(data: key), authenticating: context(serial))
            return try JSONDecoder().decode(PaperIdentity.self, from: clear)
        } catch { throw invalid }
    }

    func save(_ identity: PaperIdentity, for serial: String) throws {
        let paths = try urls(serial, create: true)
        let key: SymmetricKey
        let saved = try bytes(paths.key, keyFile: true)
        if let saved, saved.count == 32 {
            key = SymmetricKey(data: saved)
        } else {
            key = SymmetricKey(size: .bits256)
            try write(key.withUnsafeBytes { Data($0) }, to: paths.key, replace: saved != nil)
        }
        let encoded = try JSONEncoder().encode(identity)
        guard let sealed = try AES.GCM.seal(encoded, using: key, authenticating: context(serial)).combined
        else { throw invalid }
        try write(sealed, to: paths.record, replace: true)
    }
}
