import Foundation
import Darwin

public enum ProtocolConst {
    public static let magic: UInt32 = 0x53415431
    public static let version: UInt16 = 1
    public static let headerSize = 24
    public static let maxPayload = 8 * 1024 * 1024
    public static let responseFlag: UInt16 = 0x8000
    public static let serviceType = "_sat._tcp"
}

public enum Op {
    public static let authBegin: UInt16 = 0x0001
    public static let authFinish: UInt16 = 0x0002
    public static let unpair: UInt16 = 0x0003
    public static let ping: UInt16 = 0x0004
    public static let hello: UInt16 = 0x0005

    public static let pairStart: UInt16 = 0x0010
    public static let pairDecision: UInt16 = 0x0011

    public static let statfs: UInt16 = 0x0100
    public static let stat: UInt16 = 0x0101
    public static let readdir: UInt16 = 0x0102
    public static let openFile: UInt16 = 0x0103
    public static let read: UInt16 = 0x0104
    public static let write: UInt16 = 0x0105
    public static let flush: UInt16 = 0x0106
    public static let release: UInt16 = 0x0107
    public static let create: UInt16 = 0x0108
    public static let unlink: UInt16 = 0x0109
    public static let mkdir: UInt16 = 0x010A
    public static let rmdir: UInt16 = 0x010B
    public static let rename: UInt16 = 0x010C
    public static let setattr: UInt16 = 0x010D
    public static let hash: UInt16 = 0x010E
    public static let access: UInt16 = 0x010F

    public static let xferStart: UInt16 = 0x0200
    public static let xferWrite: UInt16 = 0x0201
    public static let xferCommit: UInt16 = 0x0202
    public static let xferAbort: UInt16 = 0x0203
    public static let xferQuery: UInt16 = 0x0204
}

public enum StatusCode {
    public static let ok: Int32 = 0
    public static let noent: Int32 = 1
    public static let exist: Int32 = 2
    public static let notdir: Int32 = 3
    public static let isdir: Int32 = 4
    public static let notempty: Int32 = 5
    public static let acces: Int32 = 6
    public static let inval: Int32 = 7
    public static let nospc: Int32 = 8
    public static let exdev: Int32 = 9
    public static let notsup: Int32 = 10
    public static let io: Int32 = 11
    public static let disconnected: Int32 = 12
    public static let timedout: Int32 = 13
    public static let auth: Int32 = 14
    public static let conflict: Int32 = 15
    public static let canceled: Int32 = 16
    public static let busy: Int32 = 17
    public static let fbig: Int32 = 18
    public static let nametoolong: Int32 = 19
    public static let pairingDisabled: Int32 = 20
}

public enum OpenFlag {
    public static let write: UInt32 = 1
    public static let truncate: UInt32 = 2
    public static let create: UInt32 = 4
    public static let exclusive: UInt32 = 8
    public static let append: UInt32 = 16
}

public enum ConflictPolicy: UInt32, Codable, CaseIterable {
    case fail = 0
    case replace = 1
    case skip = 2
    case keepBoth = 3

    public var label: String {
        switch self {
        case .fail: return "Ask / Fail if exists"
        case .replace: return "Replace"
        case .skip: return "Skip"
        case .keepBoth: return "Keep Both (rename)"
        }
    }
}

public enum RenameFlag {
    public static let overwrite: UInt32 = 1
    public static let noReplace: UInt32 = 2
    public static let swap: UInt32 = 4
}

public enum SetAttrMask {
    public static let size: UInt32 = 1
    public static let mtime: UInt32 = 2
    public static let atime: UInt32 = 4
    public static let mode: UInt32 = 8
    public static let uidgid: UInt32 = 16
}

public enum EntryKind {
    public static let file: UInt8 = 1
    public static let dir: UInt8 = 2
}

public let defaultFileMode: UInt32 = 0o100644
public let defaultDirMode: UInt32 = 0o40755

public struct EntryInfo: Equatable, Codable {
    public var name: String
    public var kind: UInt8
    public var size: UInt64
    public var mtimeMs: Int64
    public var mode: UInt32

    public init(name: String, kind: UInt8, size: UInt64, mtimeMs: Int64, mode: UInt32) {
        self.name = name
        self.kind = kind
        self.size = size
        self.mtimeMs = mtimeMs
        self.mode = mode
    }

    public var isDir: Bool { kind == EntryKind.dir }

    public init(reader: ByteReader) throws {
        self.name = try reader.string()
        self.kind = try reader.u8()
        self.size = try reader.u64()
        self.mtimeMs = try reader.i64()
        self.mode = try reader.u32()
    }

    public func write(to w: ByteWriter) {
        w.string(name)
        w.u8(kind)
        w.u64(size)
        w.i64(mtimeMs)
        w.u32(mode)
    }
}

public struct SatError: Error, LocalizedError {
    public let code: Int32
    public let messageText: String

    public init(code: Int32, message: String) {
        self.code = code
        self.messageText = message
    }

    public var errorDescription: String? {
        return messageText.isEmpty ? "SAT error \(code)" : messageText
    }

    /// Positive Darwin errno value (for FUSE callbacks which return -errno).
    public var posixErrno: Int32 {
        switch code {
        case StatusCode.ok: return 0
        case StatusCode.noent: return ENOENT
        case StatusCode.exist, StatusCode.conflict: return EEXIST
        case StatusCode.notdir: return ENOTDIR
        case StatusCode.isdir: return EISDIR
        case StatusCode.notempty: return ENOTEMPTY
        case StatusCode.acces, StatusCode.auth, StatusCode.pairingDisabled: return EACCES
        case StatusCode.inval: return EINVAL
        case StatusCode.nospc: return ENOSPC
        case StatusCode.exdev: return EXDEV
        case StatusCode.notsup: return ENOTSUP
        case StatusCode.timedout: return ETIMEDOUT
        case StatusCode.canceled: return ECANCELED
        case StatusCode.busy: return EBUSY
        case StatusCode.fbig: return EFBIG
        case StatusCode.nametoolong: return ENAMETOOLONG
        default: return EIO
        }
    }

    public static func from(_ error: Error) -> SatError {
        if let se = error as? SatError { return se }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            return SatError(code: StatusCode.io, message: ns.localizedDescription)
        }
        return SatError(code: StatusCode.io, message: error.localizedDescription)
    }
}

public final class ByteWriter {
    public private(set) var data = Data()

    public init() {}

    public func u8(_ v: UInt8) {
        data.append(v)
    }

    public func bool(_ v: Bool) {
        data.append(v ? 1 : 0)
    }

    public func u16(_ v: UInt16) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public func u32(_ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public func i32(_ v: Int32) {
        u32(UInt32(bitPattern: v))
    }

    public func u64(_ v: UInt64) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    public func i64(_ v: Int64) {
        u64(UInt64(bitPattern: v))
    }

    public func raw(_ d: Data) {
        data.append(d)
    }

    public func string(_ s: String) {
        let b = Data(s.utf8)
        precondition(b.count <= 1_048_576, "Protocol string too long")
        u32(UInt32(b.count))
        data.append(b)
    }

    public func bytes(_ d: Data) {
        u32(UInt32(d.count))
        data.append(d)
    }

    public func toData() -> Data { data }
}

public final class ByteReader {
    private let data: Data
    private var pos: Int = 0

    public init(_ data: Data) {
        self.data = data
        self.pos = 0
    }

    public var remaining: Int { data.count - pos }

    private func need(_ n: Int) throws {
        if n < 0 || remaining < n {
            throw SatError(code: StatusCode.inval, message: "Truncated protocol payload (need \(n), have \(remaining))")
        }
    }

    public func u8() throws -> UInt8 {
        try need(1)
        defer { pos += 1 }
        return data[pos]
    }

    public func bool() throws -> Bool { try u8() != 0 }

    public func u16() throws -> UInt16 {
        try need(2)
        defer { pos += 2 }
        let a = UInt16(data[pos])
        let b = UInt16(data[pos + 1])
        return (a << 8) | b
    }

    public func u32() throws -> UInt32 {
        try need(4)
        defer { pos += 4 }
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(data[pos + i]) }
        return v
    }

    public func i32() throws -> Int32 { Int32(bitPattern: try u32()) }

    public func u64() throws -> UInt64 {
        try need(8)
        defer { pos += 8 }
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(data[pos + i]) }
        return v
    }

    public func i64() throws -> Int64 { Int64(bitPattern: try u64()) }

    public func raw(_ n: Int) throws -> Data {
        try need(n)
        defer { pos += n }
        if n == 0 { return Data() }
        return data.subdata(in: pos..<(pos + n))
    }

    public func rawInto(_ dest: UnsafeMutableRawPointer, count n: Int) throws {
        try need(n)
        guard n > 0 else { return }
        data.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                dest.copyMemory(from: base.advanced(by: pos), byteCount: n)
            }
        }
        pos += n
    }

    public func string() throws -> String {
        let len = Int(try u32())
        guard len >= 0, len <= 1_048_576, len <= remaining else {
            throw SatError(code: StatusCode.inval, message: "Invalid string length \(len)")
        }
        let d = try raw(len)
        return String(decoding: d, as: UTF8.self)
    }

    public func bytes(maxLen: Int = 8 * 1024 * 1024) throws -> Data {
        let len = Int(try u32())
        guard len >= 0, len <= maxLen, len <= remaining else {
            throw SatError(code: StatusCode.inval, message: "Invalid byte blob length \(len)")
        }
        return try raw(len)
    }

    /// Reads leading `u32 status` + `string message`, throws SatError on non-OK, else returns self.
    @discardableResult
    public func statusOrThrow() throws -> ByteReader {
        let code = Int32(try u32())
        let message = try string()
        if code != StatusCode.ok {
            throw SatError(code: code, message: message)
        }
        return self
    }
}

public struct SatFrame {
    public let opcode: UInt16
    public let requestId: UInt32
    public let payload: Data

    public init(opcode: UInt16, requestId: UInt32, payload: Data) {
        self.opcode = opcode
        self.requestId = requestId
        self.payload = payload
    }

    public var isResponse: Bool { (opcode & ProtocolConst.responseFlag) != 0 }

    public func encoded() -> Data {
        var out = Data(capacity: ProtocolConst.headerSize + payload.count)
        var magic = ProtocolConst.magic.bigEndian
        var ver = ProtocolConst.version.bigEndian
        var op = opcode.bigEndian
        var rid = requestId.bigEndian
        var flags: UInt32 = 0
        var len = UInt64(payload.count).bigEndian
        withUnsafeBytes(of: &magic) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &ver) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &op) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &rid) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &flags) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}
