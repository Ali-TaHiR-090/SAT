import Foundation
import SATCore

final class JsonLineOutput {
    private let lock = NSLock()
    private let handle: FileHandle

    init(handle: FileHandle = FileHandle.standardOutput) {
        self.handle = handle
    }

    func send(_ dict: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        guard JSONSerialization.isValidJSONObject(dict),
              var data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return }
        data.append(0x0A) // '\n'
        try? handle.write(contentsOf: data)
    }
}

struct SatfsConfig: Decodable {
    let deviceInstallId: String
    let deviceDisplayName: String
    let mountPoint: String
    let expectedCertSha256: String
    let pinnedPhonePubKeyHex: String
    let macInstallId: String
    let macIdentitySeedHex: String
    let chunkSizeKB: Int
    let poolSize: Int
    let cacheTtlSeconds: Double
}

enum PathUtil {
    /// Normalizes a FUSE mount path (like "/DCIM/a.txt" or "/") into SAT canonical wire path.
    static func canonical(_ fusePath: String) -> String {
        let parts = fusePath.split(separator: "/", omittingEmptySubsequences: true)
        if parts.isEmpty { return "/" }
        return "/" + parts.joined(separator: "/")
    }

    static func parentAndName(_ canonicalPath: String) -> (parent: String, name: String) {
        if canonicalPath == "/" { return ("/", "") }
        guard let idx = canonicalPath.lastIndex(of: "/") else { return ("/", canonicalPath) }
        let parent = String(canonicalPath[..<idx])
        let name = String(canonicalPath[canonicalPath.index(after: idx)...])
        return (parent.isEmpty ? "/" : parent, name)
    }

    static func join(_ parent: String, _ name: String) -> String {
        if parent == "/" { return "/" + name }
        return parent + "/" + name
    }

    static func attrFor(_ info: EntryInfo, ino: UInt64) -> SatAttr {
        var a = SatAttr()
        a.size = info.isDir ? 0 : info.size
        a.mtime_ms = info.mtimeMs
        a.mode = info.mode
        a.nlink = info.isDir ? 2 : 1
        a.ino = ino
        return a
    }
}
