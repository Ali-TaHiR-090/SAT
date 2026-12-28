import Foundation
import Combine
import AppKit
import UserNotifications
import Network
import ServiceManagement
import Darwin
import SATCore

struct PairingSheetModel: Identifiable {
    let id = UUID()
    let device: DiscoveredDevice
    let sas: String
    var stageMessage: String
    var isBusy: Bool
    var errorText: String?
}

enum DeviceConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case mounting
    case mounted(String)
    case unmounting
    case error(String)

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .mounting: return "Mounting…"
        case .mounted(let path): return "Mounted at \(path)"
        case .unmounting: return "Unmounting…"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var discoveredDevices: [DiscoveredDevice] = []
    @Published var pairedDevices: [PairedDevice] = []
    @Published var deviceStates: [String: DeviceConnectionState] = [:]
    @Published var deviceRates: [String: Double] = [:]
    @Published var activeMountTransfers: [String: Int] = [:]
    @Published var pairingSheet: PairingSheetModel?
    @Published var statusBanner: String?

    @Published var globalAutoMount: Bool = AppPreferences.globalAutoMount {
        didSet { AppPreferences.globalAutoMount = globalAutoMount }
    }
    @Published var globalAutoReconnect: Bool = AppPreferences.globalAutoReconnect {
        didSet { AppPreferences.globalAutoReconnect = globalAutoReconnect }
    }
    @Published var mountAtLogin: Bool = AppPreferences.mountAtLogin {
        didSet {
            AppPreferences.mountAtLogin = mountAtLogin
            LoginItemManager.setEnabled(mountAtLogin)
        }
    }
    @Published var showMenuBarIcon: Bool = AppPreferences.showMenuBarIcon {
        didSet {
            AppPreferences.showMenuBarIcon = showMenuBarIcon
            applyMenuBarVisibility()
        }
    }

    let transferManager: TransferQueueManager

    private let discovery = BonjourDiscovery()
    private let store = PairedDeviceStore.shared
    private lazy var menuBarController = MenuBarController(model: self)
    private var mountSessions: [String: MountSession] = [:]
    private var lastMountFailureMs: [String: Int64] = [:]
    private var poolByInstallId: [String: SatClientPool] = [:]
    private var poolConnecting: Set<String> = []
    private var maintenanceTimer: Timer?
    private let pathMonitor = NWPathMonitor()
    private let macSeed32: Data
    private let macInstallIdValue: String
    private let macDisplayName: String
    private var lastSeenBonjourMs: [String: Int64] = [:]
    private var missingSinceMs: [String: Int64] = [:]

    // Active pairing context kept off the published model
    private var activePairConnection: SatConnection?
    private var activePairReply: SatConnection.PairStartReply?
    private var activePairDevice: DiscoveredDevice?

    init() {
        self.macSeed32 = (try? KeychainStore.getOrCreateSelfIdentitySeed()) ?? {
            let (seed, _) = CryptoBox.generateEd25519()
            return seed
        }()
        self.macInstallIdValue = KeychainStore.macInstallId()
        self.macDisplayName = Host.current().localizedName ?? "MacBook Air"

        self.transferManager = TransferQueueManager { _ in
            throw SatError(code: StatusCode.io, message: "Transfer manager not configured yet")
        }
        self.transferManager.setConnectionFactory { [weak self] installId in
            guard let self = self else { throw SatError(code: StatusCode.disconnected, message: "Model gone") }
            return try await self.openTransferSocket(installId: installId)
        }

        setupDiscovery()
        installSignalCleanupHandlers()
        reloadPaired()
        setupNotificationsAndLifecycle()
        startMaintenanceTimer()
        discovery.start()
        menuBarController.setVisible(showMenuBarIcon)
        NSLog("SAT: menu bar icon setting=\(showMenuBarIcon), status item inserted=\(menuBarController.isVisibleInMenuBar)")
        #if DEBUG
        scheduleDebugE2EHooksIfRequested()
        #endif
    }

    deinit {
        maintenanceTimer?.invalidate()
    }

    private func applyMenuBarVisibility() {
        if Thread.isMainThread {
            menuBarController.setVisible(showMenuBarIcon)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.menuBarController.setVisible(self.showMenuBarIcon)
            }
        }
    }

    // MARK: - Setup

    private func setupDiscovery() {
        discovery.onDevicesChanged = { [weak self] devices in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.discoveredDevices = devices
                NSLog("SAT: Bonjour devices discovered: %@", devices.map { "\($0.displayName) [\($0.installId.prefix(8))]" }.joined(separator: ", "))
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                for d in devices {
                    self.lastSeenBonjourMs[d.installId] = now
                    self.missingSinceMs.removeValue(forKey: d.installId)
                }
                self.evaluateAutoActions()
            }
        }
    }

    private var signalSources: [DispatchSourceSignal] = []

    private func installSignalCleanupHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                NSLog("SAT: Received signal %d — unmounting volumes and shutting down cleanly", sig)
                self?.quitApplication()
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func setupNotificationsAndLifecycle() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }

        // Network path changes (Wi-Fi switch, interface changes) trigger Bonjour re-discovery
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChange()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "app.sat.pathmonitor"))

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.cleanupForTerminationSync()
        }
    }

    private func startMaintenanceTimer() {
        // Timer only inspects local state — does NOT poll the network. Bonjour pushes discovery updates.
        maintenanceTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateAutoActions()
            }
        }
    }


    #if DEBUG
    /// Debug-only automation hooks for integration testing. They invoke the exact production pairing,
    /// confirmation, and mount/unmount methods (no mocks) and log results for verification scripts.
    /// Compiled out of Release builds. Pairing STILL requires real Android UI Allow approval on the phone.
    private func scheduleDebugE2EHooksIfRequested() {
        let args = CommandLine.arguments
        let resultFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SAT/e2e-result.json")
        try? FileManager.default.createDirectory(at: resultFile.deletingLastPathComponent(), withIntermediateDirectories: true)

        func writeResult(_ dict: [String: Any]) {
            if let d = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) {
                try? d.write(to: resultFile)
            }
        }


        if args.contains("--e2e-xfer-test") {
            runE2EXferTests(resultFile: resultFile)
        }

        if args.contains("--e2e-unmount") {
            try? FileManager.default.removeItem(at: resultFile)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                for id in self.mountSessions.keys {
                    self.unmountDevice(id)
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                writeResult(["action": "unmount", "done": true])
            }
            return
        }

        if args.contains("--e2e-mount") {
            try? FileManager.default.removeItem(at: resultFile)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if let first = self.pairedDevices.first {
                    self.mountFromUI(installId: first.installId)
                } else {
                    writeResult(["action": "mount", "ok": false, "error": "No paired device"])
                }
            }
        }

        if args.contains("--e2e-pair") {
            try? FileManager.default.removeItem(at: resultFile)
            Task { @MainActor in
                // Wait for discovery
                var found: DiscoveredDevice? = nil
                for _ in 0..<30 {
                    if let d = self.discoveredDevices.first(where: { self.pairedDevice(forInstallId: $0.installId) == nil }) {
                        found = d
                        break
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard let device = found else {
                    writeResult(["action": "pair", "ok": false, "error": "No unpaired Android device discovered via Bonjour"])
                    return
                }
                NSLog("E2E: starting pairing with %@", device.displayName)
                self.startPairing(device: device)
                // Wait for SAS ready on pairing sheet
                for _ in 0..<30 {
                    if let sheet = self.pairingSheet, !sheet.isBusy, sheet.sas != "------", sheet.errorText == nil {
                        NSLog("E2E: SAS displayed: %@ — confirming on Mac (phone approval required)", sheet.sas)
                        writeResult(["action": "pair", "stage": "awaiting_phone_approval", "sas": sheet.sas])
                        self.confirmPairingOnMac()
                        // Wait for mount
                        for _ in 0..<60 {
                            if case .mounted(let path) = self.deviceStates[device.installId] ?? .idle {
                                NSLog("E2E: MOUNTED at %@", path)
                                writeResult(["action": "pair", "ok": true, "mounted": true, "path": path, "installId": device.installId])
                                return
                            }
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                        }
                        writeResult(["action": "pair", "ok": false, "error": "Paired but mount timed out: \(self.deviceStates[device.installId]?.label ?? "unknown")"])
                        return
                    }
                    if let err = self.pairingSheet?.errorText {
                        writeResult(["action": "pair", "ok": false, "error": err])
                        return
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                writeResult(["action": "pair", "ok": false, "error": "Timed out preparing pairing SAS"])
            }
        }
    }

    private func runE2EXferTests(resultFile: URL) {
        Task { @MainActor in
            let fm = FileManager.default
            let baseDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SAT/TransferTests")
            try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let remoteDir = "/SAT_Test/manager_xfer"

            func writeOut(_ obj: [String: Any]) {
                if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
                    try? d.write(to: resultFile)
                }
            }

            guard let device = pairedDevices.first else {
                writeOut(["ok": false, "error": "No paired device"])
                return
            }
            let installId = device.installId
            for _ in 0..<30 {
                if poolByInstallId[installId] != nil { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let pool = poolByInstallId[installId] else {
                writeOut(["ok": false, "error": "Pool not connected yet"])
                return
            }

            var report: [String: Any] = ["ok": false, "checks": [] as [String], "failures": [] as [String], "details": [String: Any]()]
            var passes: [String] = []
            var fails: [String] = []
            var details: [String: Any] = [:]
            func check(_ cond: Bool, _ name: String, _ detail: String = "") {
                if cond { passes.append(name) } else { fails.append(name + (detail.isEmpty ? "" : ": " + detail)) }
            }

            // Clean remote test dir via pool if exists
            let existing = try? await pool.readdirAll(remoteDir)
            if let items = existing {
                for it in items {
                    let p = remoteDir + "/" + it.name
                    if it.isDir { try? await pool.rmdir(p) } else { try? await pool.unlink(p) }
                }
            }
            if (try? await pool.stat("/SAT_Test")) == nil {
                _ = try? await pool.mkdir("/SAT_Test")
            }
            if (try? await pool.stat(remoteDir)) == nil {
                _ = try? await pool.mkdir(remoteDir)
            }

            // 1. Create 3 local test files (50 MB, 20 MB, 1 MB) with deterministic bytes
            let sizes = [50, 20, 1]
            var localURLs: [URL] = []
            for (i, mb) in sizes.enumerated() {
                let u = baseDir.appendingPathComponent("src_\(i)_\(mb)MB.bin")
                var data = Data(count: mb * 1024 * 1024)
                data.withUnsafeMutableBytes { raw in
                    let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    for k in stride(from: 0, to: raw.count, by: 4096) { ptr[k] = UInt8((k / 4096 + i) % 251) }
                }
                try? data.write(to: u, options: .atomic)
                localURLs.append(u)
            }

            // Queue all 3 uploads concurrently via TransferQueueManager
            tmEnqueueUploads(localURLs: localURLs, installId: installId, remoteDir: remoteDir, policy: .replace)
            var observedSpeed = false
            var observedETA = false
            var observedProgress = false
            for _ in 0..<120 {
                let items = transferManager.items
                if items.contains(where: { $0.bytesPerSecond > 0 }) { observedSpeed = true }
                if items.contains(where: { $0.status == .active && !$0.etaString.isEmpty }) { observedETA = true }
                if items.contains(where: { $0.progressPercent > 0 }) { observedProgress = true }
                if items.count >= 3 && items.allSatisfy({ $0.status.isTerminal }) { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let upItems = transferManager.items.filter { $0.direction == .upload }
            check(upItems.count == 3 && upItems.allSatisfy { $0.status == .completed }, "All 3 concurrent uploads complete", upItems.map { "\($0.status.label)" }.joined(separator: ","))
            check(observedSpeed && observedProgress, "Progress % and transfer speed reported during uploads")

            // Verify SHA-256 on phone for each uploaded file vs local
            var shaOk = true
            for u in localURLs {
                let remote = remoteDir + "/" + u.lastPathComponent
                let hInfo = try? await pool.hash(remote)
                let localDigest = try? localSha256(u)
                if let hInfo = hInfo, let ld = localDigest {
                    if CryptoBox.bytesToHex(hInfo.sha256) != ld { shaOk = false }
                } else { shaOk = false }
            }
            check(shaOk, "SHA-256 integrity verified on Android matches Mac source")

            // 2. Conflict policies: SKIP must NOT overwrite, KEEP_BOTH must preserve original and add renamed file
            let conflictRemote = remoteDir + "/conflict_test.bin"
            try? await pool.unlink(conflictRemote)
            try? await pool.unlink(remoteDir + "/conflict_test (1).bin")
            let conflictLocal = baseDir.appendingPathComponent("conflict_src.bin")
            try? Data("MAC_NEW_CONTENT".utf8).write(to: conflictLocal)
            // Seed phone conflict file via upload REPLACE first
            tmEnqueueSingleUpload(localURL: conflictLocal, remotePath: conflictRemote, installId: installId, policy: .replace)
            for _ in 0..<40 {
                if transferManager.items.last?.status.isTerminal == true { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let beforeHash = try? await pool.hash(conflictRemote)

            // Upload same name again with SKIP policy from a second local file
            let conflictLocal2 = baseDir.appendingPathComponent("second_src.bin")
            try? Data("DIFFERENT_CONTENT_TO_SKIP".utf8).write(to: conflictLocal2)
            // Different filename -> SKIP wouldn't trigger on filename, so enqueue directly with same remote name via helper
            tmEnqueueSingleUpload(localURL: conflictLocal2, remotePath: conflictRemote, installId: installId, policy: .skip)
            for _ in 0..<40 {
                if transferManager.items.last?.status.isTerminal == true { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let skipStatus = transferManager.items.last?.status
            let afterSkipHash = try? await pool.hash(conflictRemote)
            check(skipStatus == .skipped("already exists") && beforeHash?.sha256 == afterSkipHash?.sha256, "Conflict SKIP never overwrites existing phone data", "\(String(describing: skipStatus))")

            // KEEP_BOTH conflict policy
            tmEnqueueSingleUpload(localURL: conflictLocal2, remotePath: conflictRemote, installId: installId, policy: .keepBoth)
            for _ in 0..<40 {
                if transferManager.items.last?.status.isTerminal == true { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let kbHash = try? await pool.hash(conflictRemote)
            let namesAfter = (try? await pool.readdirAll(remoteDir)).map { $0.map { $0.name } } ?? []
            check(kbHash?.sha256 == beforeHash?.sha256 && namesAfter.count > 3 && namesAfter.contains(where: { $0.contains("conflict_test (") }), "Conflict KEEP_BOTH preserves original and creates renamed file", "\(namesAfter)")

            // 3. Cancellation on large upload leaves NO partial destination file on phone
            let bigCancelLocal = baseDir.appendingPathComponent("cancel_500mb.bin")
            if !fm.fileExists(atPath: bigCancelLocal.path) {
                var data = Data(count: 500 * 1024 * 1024)
                try? data.write(to: bigCancelLocal, options: .atomic)
            }
            let cancelDestRemote = remoteDir + "/cancelled_upload.bin"
            let cancelId = UUID()
            tmEnqueueSingleUploadWithId(id: cancelId, localURL: bigCancelLocal, remotePath: cancelDestRemote, installId: installId, policy: .replace)
            for _ in 0..<200 {
                if let it = transferManager.items.first(where: { $0.id == cancelId }), it.status == .active && it.bytesDone > 8 * 1024 * 1024 {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            transferManager.cancel(id: cancelId)
            for _ in 0..<40 {
                if transferManager.items.first(where: { $0.id == cancelId })?.status == .canceled { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let cancelStatus = transferManager.items.first(where: { $0.id == cancelId })?.status
            let destExistsOnPhone = (try? await pool.stat(cancelDestRemote)) != nil
            check(cancelStatus == .canceled && !destExistsOnPhone, "Cancel stops transfer and leaves NO partial destination file", "status=\(String(describing: cancelStatus)) destExists=\(destExistsOnPhone)")

            // 4. Download verified files back to local and compare SHA-256
            let dlDir = baseDir.appendingPathComponent("downloads")
            try? fm.createDirectory(at: dlDir, withIntermediateDirectories: true)
            for u in localURLs {
                let dest = dlDir.appendingPathComponent(u.lastPathComponent)
                try? fm.removeItem(at: dest)
            }
            transferManager.enqueueDownloads(remotePaths: localURLs.map { remoteDir + "/" + $0.lastPathComponent }, deviceInstallId: installId, localDirectory: dlDir, policy: .replace)
            for _ in 0..<120 {
                let dl = transferManager.items.filter { $0.direction == .download }
                if dl.count == 3 && dl.allSatisfy({ $0.status.isTerminal }) { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let dlItems = transferManager.items.filter { $0.direction == .download }
            var dlShaOk = dlItems.count == 3 && dlItems.allSatisfy { $0.status == .completed }
            for (i, u) in localURLs.enumerated() {
                let localSrc = try? localSha256(u)
                let downloaded = try? localSha256(dlDir.appendingPathComponent(u.lastPathComponent))
                if localSrc != downloaded || downloaded == nil { dlShaOk = false }
            }
            check(dlShaOk, "Downloaded files SHA-256 verified identical to sources")

            // Cleanup remote test dir & big local cancel file
            if let items = try? await pool.readdirAll(remoteDir) {
                for it in items where !it.isDir { try? await pool.unlink(remoteDir + "/" + it.name) }
            }
            _ = try? await pool.rmdir(remoteDir)
            try? fm.removeItem(at: bigCancelLocal)

            details["uploadSpeedsObserved"] = observedSpeed
            details["etaObserved"] = observedETA
            details["remoteFolderNamesAfterKeepBoth"] = namesAfter
            report["checks"] = passes
            report["failures"] = fails
            report["details"] = details
            report["ok"] = fails.isEmpty
            writeOut(report)
            NSLog("SAT: E2E Transfer Manager test finished — passes=%d failures=%d", passes.count, fails.count)
        }
    }

    private func localSha256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        return CryptoBox.sha256Hex(data)
    }

    private func tmEnqueueUploads(localURLs: [URL], installId: String, remoteDir: String, policy: ConflictPolicy) {
        transferManager.defaultConflictPolicy = policy
        transferManager.enqueueUploads(localURLs: localURLs, deviceInstallId: installId, remoteDirectory: remoteDir)
    }

    private func tmEnqueueSingleUpload(localURL: URL, remotePath: String, installId: String, policy: ConflictPolicy) {
        tmEnqueueSingleUploadWithId(id: UUID(), localURL: localURL, remotePath: remotePath, installId: installId, policy: policy)
    }

    private func tmEnqueueSingleUploadWithId(id: UUID, localURL: URL, remotePath: String, installId: String, policy: ConflictPolicy) {
        // Enqueue via public API using parent dir and then patch destination if KEEP_BOTH/conflict requires exact filename:
        // For SKIP/conflict on exact remote filename, enqueue with remoteDirectory = dirname so lastPathComponent determines name.
        // If local filename differs, create a hard link in temp folder with desired basename to exercise exact destination path.
        let fm = FileManager.default
        let desiredName = (remotePath as NSString).lastPathComponent
        let remoteDir = (remotePath as NSString).deletingLastPathComponent
        let tempParent = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SAT/TransferTests/LinkStage")
        try? fm.createDirectory(at: tempParent, withIntermediateDirectories: true)
        let linkURL = tempParent.appendingPathComponent(desiredName)
        try? fm.removeItem(at: linkURL)
        if fm.fileExists(atPath: linkURL.path) {
            try? fm.removeItem(at: linkURL)
        }
        try? fm.linkItem(at: localURL, to: linkURL)
        let sourceForEnqueue = fm.fileExists(atPath: linkURL.path) ? linkURL : localURL
        transferManager.defaultConflictPolicy = policy
        transferManager.enqueueUploads(localURLs: [sourceForEnqueue], deviceInstallId: installId, remoteDirectory: remoteDir, policy: policy, customIds: [id])
    }

    #endif

    private func reloadPaired() {
        pairedDevices = store.all()
    }

    // MARK: - Discovery lookups

    func discoveredDevice(forInstallId id: String) -> DiscoveredDevice? {
        discoveredDevices.first { $0.installId == id }
    }

    func pairedDevice(forInstallId id: String) -> PairedDevice? {
        pairedDevices.first { $0.installId == id }
    }

    func isMounted(_ id: String) -> Bool {
        if let state = deviceStates[id], case .mounted = state { return true }
        return mountSessions[id] != nil
    }

    func stateFor(installId: String) -> DeviceConnectionState {
        deviceStates[installId] ?? .idle
    }

    // MARK: - Pairing

    func startPairing(device: DiscoveredDevice) {
        cancelPairing()
        statusBanner = nil
        let connection: SatConnection
        do {
            connection = try SatConnection(endpoint: device.endpoint, expectedCertSha256Hex: device.certSha256Hex, label: "pair")
        } catch {
            statusBanner = "Failed to create connection: \(error.localizedDescription)"
            return
        }
        activePairConnection = connection
        activePairDevice = device
        pairingSheet = PairingSheetModel(device: device, sas: "------", stageMessage: "Connecting securely over Wi-Fi…", isBusy: true, errorText: nil)

        Task { [weak self] in
            guard let self = self else { return }
            do {
                try await connection.open(timeout: 12)
                if !device.certSha256Hex.isEmpty, let observed = connection.observedCertSha256Hex,
                   observed.lowercased() != device.certSha256Hex.lowercased() {
                    throw SatError(code: StatusCode.auth, message: "Server TLS certificate fingerprint mismatch")
                }
                let (macSeed, macPub) = (self.macSeed32, try CryptoBox.ed25519Public(fromSeed: self.macSeed32))
                _ = macSeed
                let reply = try await connection.pairStart(
                    macInstallId: self.macInstallIdValue,
                    macName: self.macDisplayName,
                    macIdPub: macPub
                )
                guard self.activePairConnection === connection else {
                    connection.close()
                    return
                }
                self.activePairReply = reply
                self.pairingSheet = PairingSheetModel(
                    device: device, sas: reply.sas,
                    stageMessage: "Compare this code with the 6-digit code on \(device.displayName). Then tap Continue and approve on your phone.",
                    isBusy: false, errorText: nil
                )
            } catch {
                if self.activePairConnection === connection {
                    self.pairingSheet = PairingSheetModel(
                        device: device, sas: "------",
                        stageMessage: "Could not start pairing", isBusy: false,
                        errorText: SatError.from(error).errorDescription
                    )
                }
                connection.close()
            }
        }
    }

    func confirmPairingOnMac() {
        guard let sheet = pairingSheet, let device = activePairDevice,
              let conn = activePairConnection, let reply = activePairReply else { return }
        pairingSheet = PairingSheetModel(device: device, sas: sheet.sas, stageMessage: "Waiting for approval on Android — tap Allow in SAT on your phone…", isBusy: true, errorText: nil)

        Task { [weak self] in
            guard let self = self else { return }
            do {
                let (_, certHex, phoneInstallId) = try await conn.pairConfirm(
                    macAccepted: true, macIdPub: reply.macIdPub, reply: reply, timeout: 130
                )
                // Save pairing trust
                let resolvedInstallId = phoneInstallId.isEmpty ? device.installId : phoneInstallId
                let resolvedCert = certHex.isEmpty ? device.certSha256Hex : certHex
                let paired = PairedDevice(
                    installId: resolvedInstallId,
                    displayName: device.displayName,
                    modelId: device.modelId,
                    phonePublicKeyHex: CryptoBox.bytesToHex(reply.phonePubKey),
                    phoneCertSha256Hex: resolvedCert,
                    autoConnect: true,
                    autoMount: true,
                    confirmBeforeMount: false
                )
                NSLog("SAT: Pairing succeeded with %@ (installId=%@) — TLS cert and Ed25519 signatures verified", device.displayName, resolvedInstallId)
                self.store.upsert(paired)
                try? KeychainStore.saveData(reply.phonePubKey, account: "phone.\(resolvedInstallId).pub")
                self.reloadPaired()
                conn.close()
                self.activePairConnection = nil
                self.activePairReply = nil
                self.pairingSheet = nil
                self.postNotification(title: "Paired with \(device.displayName)", body: "Mounting SAT volume in Finder…")
                // Explicit user pairing connects & mounts immediately so Finder is ready right away
                await self.connectAndMount(installId: resolvedInstallId, discoveredOverride: device)
            } catch {
                let msg = SatError.from(error).errorDescription ?? "Pairing failed"
                conn.close()
                self.activePairConnection = nil
                self.activePairReply = nil
                if self.pairingSheet != nil {
                    self.pairingSheet = PairingSheetModel(device: device, sas: sheet.sas, stageMessage: "Pairing did not complete", isBusy: false, errorText: msg)
                }
            }
        }
    }

    func cancelPairing() {
        if let conn = activePairConnection, let reply = activePairReply, let device = activePairDevice {
            let macIdPub = (try? CryptoBox.ed25519Public(fromSeed: macSeed32)) ?? Data()
            let snapshot = reply
            Task {
                _ = try? await conn.pairConfirm(macAccepted: false, macIdPub: macIdPub, reply: snapshot, timeout: 6)
                conn.close()
            }
            _ = device
        } else {
            activePairConnection?.close()
        }
        activePairConnection = nil
        activePairReply = nil
        pairingSheet = nil
    }

    func forgetDevice(installId: String) {
        unmountDevice(installId)
        disconnectPool(installId)
        // Best-effort mutual unpair on phone if currently reachable
        Task { [weak self] in
            guard let self = self else { return }
            if let conn = try? await self.openTransferSocket(installId: installId) {
                _ = try? await conn.sendFrame(opcode: Op.unpair, payload: Data(), timeout: 5)
                conn.close()
            }
            self.store.remove(installId: installId)
            self.reloadPaired()
            self.statusBanner = "Forgot device on this Mac."
        }
        store.remove(installId: installId)
        reloadPaired()
    }

    func updatePairedSettings(installId: String, autoConnect: Bool? = nil, autoMount: Bool? = nil, confirmBeforeMount: Bool? = nil) {
        guard var d = store.find(installId: installId) else { return }
        if let autoConnect = autoConnect { d.autoConnect = autoConnect }
        if let autoMount = autoMount { d.autoMount = autoMount }
        if let confirmBeforeMount = confirmBeforeMount { d.confirmBeforeMount = confirmBeforeMount }
        store.upsert(d)
        reloadPaired()
    }

    // MARK: - Connect / Mount / Unmount

    private func resolveTarget(installId: String, discoveredOverride: DiscoveredDevice? = nil) async throws -> (NWEndpoint, String) {
        if let d = discoveredOverride ?? discoveredDevice(forInstallId: installId) {
            return (d.endpoint, d.certSha256Hex)
        }
        if let p = pairedDevice(forInstallId: installId), !p.phoneCertSha256Hex.isEmpty {
            let (ep, fp, _) = try await BonjourDiscovery.resolveEndpoint(forInstallId: installId, timeout: 12)
            return (ep, p.phoneCertSha256Hex.isEmpty ? fp : p.phoneCertSha256Hex)
        }
        let (ep, fp, _) = try await BonjourDiscovery.resolveEndpoint(forInstallId: installId, timeout: 12)
        return (ep, fp)
    }

    /// Opens a standalone authenticated TLS socket for transfers/unpair/health probes.
    func openTransferSocket(installId: String) async throws -> SatConnection {
        let (endpoint, certHex) = try await resolveTarget(installId: installId)
        let conn = try SatConnection(endpoint: endpoint, expectedCertSha256Hex: certHex, label: "xfer")
        do {
            try await conn.open(timeout: 12)
            try await conn.authenticate(macInstallId: macInstallIdValue, macSeed32: macSeed32)
            if let pinned = pairedDevice(forInstallId: installId)?.phonePublicKeyHex, let verified = conn.verifiedPhonePublicKey {
                if CryptoBox.bytesToHex(verified).lowercased() != pinned.lowercased() {
                    conn.close()
                    throw SatError(code: StatusCode.auth, message: "Phone identity key mismatch — security abort")
                }
            }
            return conn
        } catch {
            conn.close()
            throw error
        }
    }

    func connectAndMount(installId: String, discoveredOverride: DiscoveredDevice? = nil) async {
        // Never launch overlapping mount attempts for the same phone.
        if mountSessions[installId] != nil || deviceStates[installId] == .mounting || deviceStates[installId] == .unmounting {
            return
        }
        deviceStates[installId] = .mounting
        do {
            // Ensure pool connectivity works (validates auth & TLS pinning before mounting)
            try await ensurePoolConnected(installId: installId)

            if isMounted(installId) { return }
            try spawnMountSession(installId: installId, discoveredOverride: discoveredOverride)
            // Keep state .mounting until satfs reports "mounted" (or error/termination).
        } catch {
            NSLog("SAT: Mount failed for %@: %@", installId, error.localizedDescription)
            let msg = SatError.from(error).errorDescription ?? "Mount failed"
            lastMountFailureMs[installId] = Int64(Date().timeIntervalSince1970 * 1000)
            deviceStates[installId] = .error(msg)
            statusBanner = "Mount failed: \(msg)"
        }
    }

    func mountFromUI(installId: String) {
        Task { await connectAndMount(installId: installId) }
    }

    private func ensurePoolConnected(installId: String) async throws {
        if let p = poolByInstallId[installId] {
            // Quick check socket alive via statfs
            if (try? await p.statfs()) != nil { return }
            p.closeAll()
            poolByInstallId[installId] = nil
        }
        if poolConnecting.contains(installId) { return }
        poolConnecting.insert(installId)
        defer { poolConnecting.remove(installId) }

        guard let pinnedPub = pairedDevice(forInstallId: installId)?.phonePublicKeyHex else {
            throw SatError(code: StatusCode.auth, message: "Device is not paired")
        }
        let pool = SatClientPool(
            poolSize: min(3, AppPreferences.connectionPoolSize),
            preferredChunkSize: AppPreferences.chunkSizeKB * 1024,
            macInstallId: macInstallIdValue,
            macSeed32: macSeed32,
            pinnedPhonePubKeyHex: pinnedPub,
            targetProvider: { [weak self] in
                guard let self = self else { throw SatError(code: StatusCode.io, message: "Model gone") }
                return try await self.resolveTarget(installId: installId)
            }
        )
        try await pool.connectAll()
        poolByInstallId[installId] = pool
    }

    private func spawnMountSession(installId: String, discoveredOverride: DiscoveredDevice? = nil) throws {
        guard let device = pairedDevice(forInstallId: installId) else {
            throw SatError(code: StatusCode.auth, message: "Device not in paired list")
        }
        let mountPoint = MountSession.findAvailableMountPoint(volumeName: device.displayName)
        let session = MountSession(deviceInstallId: installId, deviceDisplayName: device.displayName, mountPoint: mountPoint)
        final class SessionErrRef { var msg: String? }
        let sessionErr = SessionErrRef()

        session.onEvent = { [weak self] obj in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard let type = obj["type"] as? String else { return }
                switch type {
                case "mounted":
                    if let mp = obj["mountPoint"] as? String {
                        NSLog("SAT: Volume mounted at %@", mp)
                        self.deviceStates[installId] = .mounted(mp)
                        self.postNotification(title: "\(device.displayName) mounted", body: "Available in Finder at \(mp)")
                        NSWorkspace.shared.open(URL(fileURLWithPath: mp))
                    }
                case "stats":
                    if let bps = obj["bytesPerSec"] as? Double {
                        self.deviceRates[installId] = bps
                    }
                    if let arr = obj["activeTransfers"] as? [[String: Any]] {
                        self.activeMountTransfers[installId] = arr.count
                    }
                case "error":
                    let msg = obj["message"] as? String ?? "Filesystem error"
                    sessionErr.msg = msg
                    self.lastMountFailureMs[installId] = Int64(Date().timeIntervalSince1970 * 1000)
                    self.deviceStates[installId] = .error(msg)
                    self.statusBanner = msg
                default:
                    break
                }
            }
        }

        session.onTermination = { [weak self] exitCode in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.mountSessions[installId] === session {
                    self.mountSessions.removeValue(forKey: installId)
                }
                self.deviceRates[installId] = nil
                self.activeMountTransfers.removeValue(forKey: installId)
                let wasRequested = session.isUnmountRequested
                let stillMounted = MountSession.isPathMounted(session.mountPoint)
                if stillMounted {
                    MountSession.unmountPath(session.mountPoint, force: true)
                }
                MountSession.removeEmptyMountPoint(session.mountPoint)

                let prevState = self.deviceStates[installId] ?? .idle
                switch prevState {
                case .unmounting:
                    self.deviceStates[installId] = .idle
                case .mounting, .error:
                    if wasRequested || exitCode == 0 {
                        self.deviceStates[installId] = .connected
                    } else {
                        let msg = sessionErr.msg ?? "\(device.displayName) mount failed (helper exit code \(exitCode))"
                        self.deviceStates[installId] = .error(msg)
                        self.lastMountFailureMs[installId] = Int64(Date().timeIntervalSince1970 * 1000)
                    }
                default:
                    break
                }
                if !wasRequested && exitCode != 0 {
                    let msg = sessionErr.msg ?? "\(device.displayName) volume unmounted (helper exited with code \(exitCode))"
                    self.statusBanner = msg
                    if case .mounted = prevState {
                        self.deviceStates[installId] = .error(msg)
                    }
                }
            }
        }

        let config = SatfsConfigPayload(
            deviceInstallId: installId,
            deviceDisplayName: device.displayName,
            mountPoint: mountPoint,
            expectedCertSha256: device.phoneCertSha256Hex,
            pinnedPhonePubKeyHex: device.phonePublicKeyHex,
            macInstallId: macInstallIdValue,
            macIdentitySeedHex: CryptoBox.bytesToHex(macSeed32),
            chunkSizeKB: AppPreferences.chunkSizeKB,
            poolSize: AppPreferences.connectionPoolSize,
            cacheTtlSeconds: AppPreferences.cacheTtlSeconds
        )
        mountSessions[installId] = session
        do {
            try session.start(config: config)
        } catch {
            mountSessions.removeValue(forKey: installId)
            throw error
        }
    }

    func unmountDevice(_ installId: String) {
        guard let session = mountSessions[installId] else {
            deviceStates[installId] = .connected
            return
        }
        deviceStates[installId] = .unmounting
        session.requestUnmount()
        // Fallback UI cleanup only after generous macFUSE teardown window; never races clean unmount early.
        DispatchQueue.main.asyncAfter(deadline: .now() + 22.0) { [weak self] in
            guard let self = self else { return }
            if self.mountSessions[installId] === session {
                if MountSession.isPathMounted(session.mountPoint) {
                    MountSession.unmountPath(session.mountPoint)
                }
                MountSession.removeEmptyMountPoint(session.mountPoint)
            }
        }
    }

    func disconnectPool(_ installId: String) {
        poolByInstallId[installId]?.closeAll()
        poolByInstallId[installId] = nil
        if !isMounted(installId) { deviceStates[installId] = .idle }
    }

    func openVolumeInFinder(_ installId: String) {
        if case .mounted(let path) = deviceStates[installId] {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }

    // MARK: - Auto-mount, auto-reconnect, sleep/wake & network recovery

    private func evaluateAutoActions() {
        // Unmount when device is genuinely gone from Bonjour for > 5 min while idle (avoids churn on brief mDNS/Wi-Fi hiccups).
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for (installId, session) in mountSessions where !session.isUnmountRequested {
            let lastSeen = lastSeenBonjourMs[installId] ?? now
            let idleRate = (deviceRates[installId] ?? 0) < 1024
            if now - lastSeen > 300_000 && idleRate && discoveredDevice(forInstallId: installId) == nil {
                unmountDevice(installId)
                statusBanner = "Volume unmounted because \(session.deviceDisplayName) has been off Wi-Fi for 5 minutes."
            }
        }

        // Auto-mount & auto-reconnect for trusted devices
        for p in pairedDevices {
            guard discoveredDevice(forInstallId: p.installId) != nil else { continue }
            if p.autoConnect && globalAutoReconnect {
                if poolByInstallId[p.installId] == nil && !poolConnecting.contains(p.installId) && !isMounted(p.installId) {
                    // Connect pool in background (TCP keepalive handles idle link — no polling)
                    poolConnecting.insert(p.installId)
                    Task { [weak self] in
                        guard let self = self else { return }
                        self.poolConnecting.remove(p.installId)
                        try? await self.ensurePoolConnected(installId: p.installId)
                        if self.poolByInstallId[p.installId] != nil, self.deviceStates[p.installId] == nil || self.deviceStates[p.installId] == .idle {
                            self.deviceStates[p.installId] = .connected
                        }
                    }
                }
            }
            if globalAutoMount && p.autoMount && !isMounted(p.installId) {
                let st = deviceStates[p.installId]
                let busy = mountSessions[p.installId] != nil || st == .mounting || st == .unmounting
                // Back off 45s after a failed mount so auto-mount never hammers macFUSE's mount service.
                let failedRecently = now - (lastMountFailureMs[p.installId] ?? 0) < 45_000
                if !busy && !failedRecently {
                    if !p.confirmBeforeMount {
                        mountFromUI(installId: p.installId)
                    }
                }
            }
        }
    }

    private func handleSystemWake() {
        // Wake: verify pools and mounts recover promptly; prune broken pools for fresh reconnect
        for (id, pool) in poolByInstallId {
            Task { [weak self] in
                guard let self = self else { return }
                do {
                    _ = try await pool.statfs()
                } catch {
                    pool.closeAll()
                    self.poolByInstallId[id] = nil
                    self.evaluateAutoActions()
                }
            }
        }
        statusBanner = "Resumed from sleep — checking wireless drives…"
    }

    private func handleNetworkPathChange() {
        // Network changes trigger discovery refresh and reconnect of pools that fail probes
        for (id, pool) in poolByInstallId {
            Task { [weak self] in
                guard let self = self else { return }
                if (try? await pool.statfs()) == nil {
                    pool.closeAll()
                    self.poolByInstallId[id] = nil
                    self.deviceStates[id] = .idle
                    self.evaluateAutoActions()
                }
            }
        }
    }

    // MARK: - Notifications & quit

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func cleanupForTerminationSync() {
        // 1. Ask every satfs helper to stop its FUSE loop cleanly FIRST so macFUSE (MFMount) unmounts properly.
        for session in mountSessions.values {
            session.requestUnmount()
        }
        // 2. Wait up to 14s for macFUSE to finish unmounting before exiting the app.
        let deadline = Date().addingTimeInterval(14.0)
        while Date() < deadline {
            let anyMounted = mountSessions.values.contains { MountSession.isPathMounted($0.mountPoint) }
            if !anyMounted { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // 3. Fallback only for volumes still mounted after grace period.
        for session in mountSessions.values {
            if MountSession.isPathMounted(session.mountPoint) {
                MountSession.unmountPath(session.mountPoint)
            }
            MountSession.removeEmptyMountPoint(session.mountPoint)
        }
        for (id, _) in poolByInstallId {
            poolByInstallId[id]?.closeAll()
        }
        mountSessions.removeAll()
    }

    func quitApplication() {
        cleanupForTerminationSync()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApp.terminate(nil)
        }
    }
}

enum LoginItemManager {
    static func setEnabled(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                NSLog("SAT login item registration failed: \(error.localizedDescription)")
            }
        }
    }
}
