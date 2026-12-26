import Foundation
import Network

public struct DiscoveredDevice: Identifiable, Equatable {
    public var id: String { installId }
    public let installId: String
    public let displayName: String
    public let modelId: String
    public let certSha256Hex: String
    public let endpoint: NWEndpoint
    public let serviceName: String

    public static func == (lhs: DiscoveredDevice, rhs: DiscoveredDevice) -> Bool {
        lhs.installId == rhs.installId && lhs.displayName == rhs.displayName
    }
}

/// Live Bonjour browser for `_sat._tcp` services. Never asks the user for an IP address.
public final class BonjourDiscovery: @unchecked Sendable {
    private var browser: NWBrowser?
    private let lock = NSLock()
    private var devicesById: [String: DiscoveredDevice] = [:]
    private var restartWorkItem: DispatchWorkItem?
    private var stopped = false

    public var onDevicesChanged: (([DiscoveredDevice]) -> Void)?

    public init() {}

    public func start() {
        lock.lock()
        stopped = false
        lock.unlock()
        startBrowser()
    }

    private func startBrowser() {
        lock.lock()
        if stopped { lock.unlock(); return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: ProtocolConst.serviceType, domain: nil), using: .tcp)
        self.browser = b
        lock.unlock()

        b.stateUpdateHandler = { [weak self] state in
            NSLog("SAT-Discovery: browser state = \(state)")
            guard let self = self else { return }
            switch state {
            case .ready:
                break
            case .failed, .waiting:
                self.scheduleRestart()
            default:
                break
            }
        }

        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self else { return }
            self.ingest(results)
        }

        b.start(queue: DispatchQueue(label: "app.sat.bonjour.browser"))
    }

    private func ingest(_ results: Set<NWBrowser.Result>) {
        var updated: [String: DiscoveredDevice] = [:]
        NSLog("SAT-Discovery: browseResultsChangedHandler count = \(results.count)")
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            var txt: [String: String] = [:]
            if case .bonjour(let record) = result.metadata {
                txt = record.dictionary
            }
            let lowerTxt = Dictionary(uniqueKeysWithValues: txt.map { ($0.key.lowercased(), $0.value) })
            guard lowerTxt["proto"] == "1", let installId = lowerTxt["id"], !installId.isEmpty else { continue }
            let display = lowerTxt["model"]?.isEmpty == false ? lowerTxt["model"]! : name
            let modelId = lowerTxt["model_id"] ?? ""
            let fp = lowerTxt["fp"] ?? ""
            let device = DiscoveredDevice(
                installId: installId,
                displayName: display,
                modelId: modelId,
                certSha256Hex: fp,
                endpoint: result.endpoint,
                serviceName: name
            )
            updated[installId] = device
        }

        lock.lock()
        devicesById = updated
        let sorted = Array(updated.values).sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let cb = onDevicesChanged
        lock.unlock()
        cb?(sorted)
    }

    public func currentDevices() -> [DiscoveredDevice] {
        lock.lock(); defer { lock.unlock() }
        return Array(devicesById.values)
    }

    private func scheduleRestart() {
        lock.lock()
        if stopped { lock.unlock(); return }
        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.startBrowser()
        }
        restartWorkItem = item
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3.0, execute: item)
    }

    public func stop() {
        lock.lock()
        stopped = true
        restartWorkItem?.cancel()
        let b = browser
        browser = nil
        lock.unlock()
        b?.cancel()
    }

    /// Resolves a specific phone by persistent installation ID via fresh Bonjour discovery (handles IP changes).
    public static func resolveEndpoint(forInstallId installId: String, timeout: TimeInterval = 12.0) async throws -> (NWEndpoint, String, String) {
        try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var finished = false
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: ProtocolConst.serviceType, domain: nil), using: .tcp)

            let finish: @Sendable (Result<(NWEndpoint, String, String), Error>) -> Void = { result in
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                browser.cancel()
                switch result {
                case .success(let v): cont.resume(returning: v)
                case .failure(let e): cont.resume(throwing: e)
                }
            }

            browser.browseResultsChangedHandler = { results, _ in
                for r in results {
                    if case .bonjour(let record) = r.metadata {
                        var lower: [String: String] = [:]
                        for (k, v) in record.dictionary { lower[k.lowercased()] = v }
                        if lower["id"] == installId {
                            let name = (lower["model"].map { $0.isEmpty } == false) ? lower["model"]! : "Android Device"
                            let fp = lower["fp"] ?? ""
                            finish(.success((r.endpoint, fp, name)))
                            return
                        }
                    }
                }
            }
            browser.stateUpdateHandler = { state in
                if case .failed(let err) = state {
                    finish(.failure(SatError(code: StatusCode.disconnected, message: "Bonjour browse failed: \(err.localizedDescription)")))
                }
            }
            browser.start(queue: DispatchQueue.global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(SatError(code: StatusCode.timedout, message: "Device is not currently advertising on this Wi-Fi network")))
            }
        }
    }
}
