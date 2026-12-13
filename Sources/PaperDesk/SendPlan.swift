import Foundation
import Darwin

/// A one-way copy never creates a folder link or modifies its sync baseline.
struct SendRequest: Sendable {
    let urls: [URL]
    let target: String
    var external = false
}

struct SendPlan: Sendable {
    fileprivate struct Directory: Sendable {
        let url: URL
        let volume: dev_t
        let number: ino_t

        func check() throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_dev == volume, info.st_ino == number else {
                throw PaperError("本机文件夹「\(url.lastPathComponent)」已改变，请重新查看清单。")
            }
        }
    }

    struct Item: Identifiable, Sendable {
        let id: Int
        let url: URL
        let relativePath: String
        let bytes: Int64
        let skip: String?
        fileprivate let digest: String?
        fileprivate let parents: [Directory]

        func reviewedBytes() async throws -> Data {
            guard let digest else { throw PaperError("请重新检查发送清单。") }
            for directory in parents { try directory.check() }
            return try Wire.readLocal(url, matching: digest)
        }
    }

    let target: String
    let folderID: String?
    let items: [Item]
    let uploads: [Item]
    let hasFolders: Bool

    init(_ urls: [URL], to target: String, existing: [PaperEntry]) {
        self.target = target
        folderID = existing.first { $0.isFolder && $0.path == target }?.id
        var scan = Scan(target: target)
        for entry in existing where entry.path.hasPrefix(target + "/") {
            let key = entry.path.lowercased()
            if entry.isFolder { scan.folders[key] = entry.name }
            else { scan.files.insert(key) }
        }
        for url in urls {
            if Task.isCancelled { break }
            scan.visit(url, prefix: "", parents: [])
        }
        items = scan.items
        uploads = items.filter { $0.skip == nil }
        hasFolders = scan.hasFolders
    }

    private struct Scan {
        let target: String
        var files = Set<String>()
        var folders = [String: String]()
        var planned = Set<String>()
        var items = [Item]()
        var hasFolders = false

        mutating func visit(_ url: URL, prefix: String, parents: [Directory]) {
            let name = url.lastPathComponent
            let relative = prefix + name
            let path = target + "/" + relative
            let key = path.lowercased()
            func skipped(_ reason: String) -> Item {
                Item(id: items.count, url: url, relativePath: relative, bytes: 0, skip: reason, digest: nil, parents: [])
            }
            var info = stat()
            guard url.isFileURL, !name.isEmpty, !name.contains("/"), !name.contains(":"),
                  PaperEntry.validPath(path), lstat(url.path, &info) == 0,
                  info.st_mode & S_IFMT != S_IFLNK else {
                items.append(skipped("文件不可用"))
                return
            }
            let directory = info.st_mode & S_IFMT == S_IFDIR
            if !directory && !parents.isEmpty && url.pathExtension.lowercased() != "pdf" { return }
            guard let flags = try? url.resourceValues(forKeys: [.isHiddenKey, .isAliasFileKey, .isPackageKey]),
                  flags.isHidden != true, flags.isAliasFile != true, !name.hasPrefix(".") else {
                items.append(skipped("隐藏项、替身或不可读"))
                return
            }
            if directory {
                hasFolders = true
                guard flags.isPackage != true, name.lowercased() != "paperdesk backups" else {
                    items.append(skipped("忽略文件包或备份目录"))
                    return
                }
                guard !files.contains(key), !planned.contains(key) else {
                    items.append(skipped("文件夹与文档同名"))
                    return
                }
                let parent = Directory(url: url, volume: info.st_dev, number: info.st_ino)
                guard let children = try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                ), (try? parent.check()) != nil else {
                    items.append(skipped("无法读取文件夹"))
                    return
                }
                // Keep the spelling of existing reader folders on case-sensitive firmware.
                let folder = folders[key] ?? name
                folders[key] = folder
                let start = items.count
                let ancestry = parents + [parent]
                let ordered = children.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                for child in ordered {
                    if Task.isCancelled { return }
                    visit(child, prefix: prefix + folder + "/", parents: ancestry)
                }
                if parents.isEmpty && items.count == start { items.append(skipped("没有可发送的 PDF")) }
                return
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, url.pathExtension.lowercased() == "pdf" else {
                items.append(skipped("文件不可用"))
                return
            }
            if files.contains(key) || folders[key] != nil { items.append(skipped("设备已有")) }
            else if planned.contains(key) { items.append(skipped("清单重名")) }
            else if let file = try? Wire.fingerprint(url, checkPDF: true) {
                planned.insert(key)
                items.append(Item(id: items.count, url: url, relativePath: relative, bytes: Int64(file.size),
                                  skip: nil, digest: file.hash, parents: parents))
            } else { items.append(skipped("无法读取或 PDF 不完整")) }
        }
    }
}
