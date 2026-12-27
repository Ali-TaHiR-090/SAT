import Foundation

public struct PairedDevice: Codable, Equatable, Identifiable {
    public var id: String { installId }
    public var installId: String
    public var displayName: String
    public var modelId: String
    public var phonePublicKeyHex: String
    public var phoneCertSha256Hex: String
    public var autoConnect: Bool
    public var autoMount: Bool
    public var confirmBeforeMount: Bool
    public var lastConnectedMs: Int64
    public var pairedAtMs: Int64

    public init(installId: String, displayName: String, modelId: String,
                phonePublicKeyHex: String, phoneCertSha256Hex: String,
                autoConnect: Bool = true, autoMount: Bool = true, confirmBeforeMount: Bool = true,
                pairedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
                lastConnectedMs: Int64 = 0) {
        self.installId = installId
        self.displayName = displayName
        self.modelId = modelId
        self.phonePublicKeyHex = phonePublicKeyHex
        self.phoneCertSha256Hex = phoneCertSha256Hex
        self.autoConnect = autoConnect
        self.autoMount = autoMount
        self.confirmBeforeMount = confirmBeforeMount
        self.pairedAtMs = pairedAtMs
        self.lastConnectedMs = lastConnectedMs
    }
}

public enum AppPreferences {
    private static let defaults = UserDefaults.standard

    public static var globalAutoMount: Bool {
        get { defaults.object(forKey: "sat.globalAutoMount") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "sat.globalAutoMount") }
    }

    public static var globalAutoReconnect: Bool {
        get { defaults.object(forKey: "sat.globalAutoReconnect") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "sat.globalAutoReconnect") }
    }

    public static var mountAtLogin: Bool {
        get { defaults.object(forKey: "sat.mountAtLogin") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "sat.mountAtLogin") }
    }

    public static var chunkSizeKB: Int {
        get { let v = defaults.integer(forKey: "sat.chunkSizeKB"); return v > 0 ? v : 2048 }
        set { defaults.set(newValue, forKey: "sat.chunkSizeKB") }
    }

    public static var connectionPoolSize: Int {
        get { let v = defaults.integer(forKey: "sat.poolSize"); return v > 0 ? v : 6 }
        set { defaults.set(max(1, min(16, newValue)), forKey: "sat.poolSize") }
    }

    public static var cacheTtlSeconds: Double {
        get { defaults.object(forKey: "sat.cacheTtl") as? Double ?? 15.0 }
        set { defaults.set(max(0, min(30, newValue)), forKey: "sat.cacheTtl") }
    }

    public static var showMenuBarIcon: Bool {
        get { defaults.object(forKey: "sat.showMenuBarIcon") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "sat.showMenuBarIcon") }
    }

    public static var verifySha256InManager: Bool {
        get { defaults.object(forKey: "sat.verifySha256") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "sat.verifySha256") }
    }

    public static var maxConcurrentTransfers: Int {
        get { let v = defaults.integer(forKey: "sat.maxConcurrentTransfers"); return v > 0 ? v : 3 }
        set { defaults.set(max(1, min(8, newValue)), forKey: "sat.maxConcurrentTransfers") }
    }
}

public final class PairedDeviceStore: @unchecked Sendable {
    public static let shared = PairedDeviceStore()

    private let lock = NSLock()
    private var items: [String: PairedDevice] = [:]
    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("SAT", isDirectory: true)
        self.fileURL = fileURL ?? dir.appendingPathComponent("paired-devices.json")
        try? FileManager.default.createDirectory(at: self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        load()
    }

    public func all() -> [PairedDevice] {
        lock.lock(); defer { lock.unlock() }
        return items.values.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    public func find(installId: String) -> PairedDevice? {
        lock.lock(); defer { lock.unlock() }
        return items[installId]
    }

    public func upsert(_ device: PairedDevice) {
        lock.lock()
        items[device.installId] = device
        lock.unlock()
        persist()
    }

    public func remove(installId: String) {
        lock.lock()
        items.removeValue(forKey: installId)
        lock.unlock()
        KeychainStore.delete(account: "phone.\(installId).pub")
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if let arr = try? JSONDecoder().decode([PairedDevice].self, from: data) {
            lock.lock()
            for d in arr { items[d.installId] = d }
            lock.unlock()
        }
    }

    private func persist() {
        lock.lock()
        let arr = Array(items.values)
        lock.unlock()
        if let data = try? JSONEncoder.pretty.encode(arr) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}
