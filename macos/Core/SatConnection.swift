import Foundation
import Network
import Security
import Darwin

/// Single TLS 1.3 connection to the Android phone with pipelined request correlation.
/// Each socket is mutually authenticated via Ed25519 challenge-response on connect.
public final class SatConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private func acquireLock() { lock.lock() }
    private func releaseLock() { lock.unlock() }

    private var recvBuffer = Data()
    private var readOffset = 0
    private var requestCounter: UInt32 = 0
    private var pending: [UInt32: CheckedContinuation<Data, Error>] = [:]
    private var timeoutItems: [UInt32: DispatchWorkItem] = [:]
    private var closed = false

    public let expectedCertSha256Hex: String
    public var observedCertSha256Hex: String? {
        let v = observedBox.value
        return v.isEmpty ? nil : v
    }

    public static func makeTLSParameters(expectedCertSha256Hex: String, observedBox: ObservedCertBox) -> NWParameters {
        let tlsOpts = NWProtocolTLS.Options()
        let secOpts = tlsOpts.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOpts, tls_protocol_version_t.TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(secOpts, tls_protocol_version_t.TLSv13)
        sec_protocol_options_set_verify_block(secOpts, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
                complete(false)
                return
            }
            let certData = SecCertificateCopyData(leaf) as Data
            let hex = CryptoBox.sha256Hex(certData)
            observedBox.set(hex)
            let expected = expectedCertSha256Hex.lowercased()
            if expected.isEmpty || hex.lowercased() == expected {
                complete(true)
            } else {
                complete(false)
            }
        }, DispatchQueue.global(qos: .userInitiated))

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.enableKeepalive = true
        tcpOpts.keepaliveIdle = 10
        tcpOpts.keepaliveInterval = 5
        tcpOpts.keepaliveCount = 3

        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        params.includePeerToPeer = false
        return params
    }

    private let observedBox: ObservedCertBox

    public init(endpoint: NWEndpoint, expectedCertSha256Hex: String, label: String = "SAT-Conn") throws {
        self.expectedCertSha256Hex = expectedCertSha256Hex
        self.observedBox = ObservedCertBox()
        self.queue = DispatchQueue(label: "app.sat.conn.\(label)", qos: .userInitiated)
        let params = SatConnection.makeTLSParameters(expectedCertSha256Hex: expectedCertSha256Hex, observedBox: observedBox)
        self.connection = NWConnection(to: endpoint, using: params)
    }

    public func open(timeout: TimeInterval = 12.0) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let finished = NSLock()
            var completed = false

            func finish(_ result: Result<Void, Error>) {
                finished.lock()
                if completed { finished.unlock(); return }
                completed = true
                finished.unlock()
                switch result {
                case .success: cont.resume()
                case .failure(let e): cont.resume(throwing: e)
                }
            }

            connection.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    finish(.success(()))
                    self.startReceiving()
                case .failed(let err):
                    let e = SatError(code: StatusCode.disconnected, message: "Connection failed: \(err.localizedDescription)")
                    finish(.failure(e))
                    self.failAll(e)
                case .cancelled:
                    let e = SatError(code: StatusCode.disconnected, message: "Connection cancelled")
                    finish(.failure(e))
                    self.failAll(e)
                default:
                    break
                }
            }

            let q = queue
            q.async { [connection] in
                connection.start(queue: q)
            }

            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(SatError(code: StatusCode.timedout, message: "TLS connection timed out")))
            }
        }
    }

    private func nextRequestId() throws -> UInt32 {
        acquireLock()
        defer { releaseLock() }
        guard !closed else { throw SatError(code: StatusCode.disconnected, message: "Connection is closed") }
        requestCounter &+= 1
        if requestCounter == 0 { requestCounter = 1 }
        var candidate = requestCounter
        while pending[candidate] != nil {
            candidate &+= 1
            if candidate == 0 { candidate = 1 }
        }
        requestCounter = candidate
        return candidate
    }

    private var heartbeatTimer: DispatchSourceTimer?

    private func startHeartbeat() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5.0, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.acquireLock()
            let isClosed = self.closed
            self.releaseLock()
            guard !isClosed, self.isAuthenticatedFlag else { return }
            Task { [weak self] in
                _ = try? await self?.ping()
            }
        }
        heartbeatTimer = t
        t.resume()
    }

    public func ping() async throws -> (UInt64, UInt64, UInt64) {
        let nonce = UInt64.random(in: 1...UInt64.max)
        let w = ByteWriter()
        w.u64(nonce)
        let data = try await sendFrame(opcode: Op.ping, payload: w.toData(), timeout: 10)
        let r = try ByteReader(data).statusOrThrow()
        let echoed = try r.u64()
        let serverMs = try r.u64()
        let total = try r.u64()
        let avail = try r.u64()
        _ = (echoed, serverMs)
        return (total, avail, echoed)
    }

    public func authenticate(macInstallId: String, macSeed32: Data) async throws {
        let macIdPub = try CryptoBox.ed25519Public(fromSeed: macSeed32)
        let clientNonce = CryptoBox.randomData(32)
        var req = ByteWriter()
        req.string(macInstallId)
        req.bytes(macIdPub)
        req.bytes(clientNonce)

        let beginData = try await sendFrame(opcode: Op.authBegin, payload: req.toData(), timeout: 15)
        let br = try ByteReader(beginData).statusOrThrow()
        let serverNonce = try br.bytes(maxLen: 64)
        let phonePub = try br.bytes(maxLen: 64)
        let phoneSig = try br.bytes(maxLen: 64)
        guard serverNonce.count == 32, phonePub.count == 32, phoneSig.count == 64 else {
            throw SatError(code: StatusCode.auth, message: "Malformed AUTH_BEGIN response")
        }

        let transcript = CryptoBox.authTranscript(clientNonce: clientNonce, serverNonce: serverNonce, macIdPub: macIdPub, phoneIdPub: phonePub)
        guard CryptoBox.ed25519Verify(pub: phonePub, message: transcript, signature: phoneSig) else {
            throw SatError(code: StatusCode.auth, message: "Phone identity signature invalid — possible man-in-the-middle")
        }

        let macSig = try CryptoBox.ed25519Sign(seed: macSeed32, message: transcript)
        var finish = ByteWriter()
        finish.bytes(macSig)
        let finData = try await sendFrame(opcode: Op.authFinish, payload: finish.toData(), timeout: 15)
        _ = try ByteReader(finData).statusOrThrow()
        self.verifiedPhonePublicKey = phonePub
        self.isAuthenticatedFlag = true
        startHeartbeat()
    }

    public private(set) var verifiedPhonePublicKey: Data?
    private var isAuthenticatedFlag: Bool = false

    /// Performs pairing handshake step 1 and returns phone pairing details + SAS code.
    public struct PairStartReply {
        public let phoneInstallId: String
        public let phonePubKey: Data
        public let sas: String
        public let z: Data
        public let macNonce: Data
        public let phoneNonce: Data
        public let macEphPub: Data
        public let phoneEphPub: Data
        public let macIdPub: Data
    }

    public func pairStart(macInstallId: String, macName: String, macIdPub: Data) async throws -> PairStartReply {
        let (ephPriv, ephPub) = CryptoBox.generateX25519()
        self.pairEphemeralPriv = ephPriv
        let macNonce = CryptoBox.randomData(32)

        let w = ByteWriter()
        w.string(macInstallId)
        w.string(macName)
        w.bytes(macIdPub)
        w.bytes(ephPub)
        w.bytes(macNonce)

        let data = try await sendFrame(opcode: Op.pairStart, payload: w.toData(), timeout: 15)
        let r = try ByteReader(data).statusOrThrow()
        let phoneInstallId = try r.string()
        let phoneIdPub = try r.bytes(maxLen: 64)
        let phoneEphPub = try r.bytes(maxLen: 64)
        let phoneNonce = try r.bytes(maxLen: 64)
        let serverSas = try r.string()
        guard phoneIdPub.count == 32, phoneEphPub.count == 32, phoneNonce.count == 32 else {
            throw SatError(code: StatusCode.io, message: "Malformed PAIR_START response")
        }
        guard let ephPriv = pairEphemeralPriv else {
            throw SatError(code: StatusCode.io, message: "Missing ephemeral key")
        }
        let z = try CryptoBox.x25519SharedSecret(privateRaw: ephPriv, peerPublicRaw: phoneEphPub)
        let localSas = CryptoBox.computeSas(z: z, macNonce: macNonce, phoneNonce: phoneNonce, macEphPub: ephPub, phoneEphPub: phoneEphPub, macIdPub: macIdPub, phoneIdPub: phoneIdPub)
        guard localSas == serverSas else {
            throw SatError(code: StatusCode.auth, message: "SAS mismatch between endpoints — aborting pairing")
        }
        return PairStartReply(
            phoneInstallId: phoneInstallId, phonePubKey: phoneIdPub, sas: localSas, z: z,
            macNonce: macNonce, phoneNonce: phoneNonce, macEphPub: ephPub, phoneEphPub: phoneEphPub, macIdPub: macIdPub
        )
    }

    private var pairEphemeralPriv: Data?

    public func pairConfirm(macAccepted: Bool, macIdPub: Data, reply: PairStartReply, timeout: TimeInterval = 125) async throws -> (phoneSignature: Data, certHex: String, phoneInstallId: String) {
        let proof = CryptoBox.pairProof(z: reply.z, macIdPub: reply.macIdPub, phoneIdPub: reply.phonePubKey, phoneNonce: reply.phoneNonce)
        let w = ByteWriter()
        w.bool(macAccepted)
        w.bytes(proof)
        let data = try await sendFrame(opcode: Op.pairDecision, payload: w.toData(), timeout: timeout)
        let r = try ByteReader(data).statusOrThrow()
        let sig = try r.bytes(maxLen: 64)
        let certHex = try r.string()
        let phoneInstallId = try r.string()
        guard sig.count == 64 else {
            throw SatError(code: StatusCode.io, message: "Invalid pairing signature length")
        }
        let expectedTranscript = CryptoBox.pairCompleteTranscript(
            macNonce: reply.macNonce, phoneNonce: reply.phoneNonce, macIdPub: reply.macIdPub, phoneIdPub: reply.phonePubKey
        )
        guard CryptoBox.ed25519Verify(pub: reply.phonePubKey, message: expectedTranscript, signature: sig) else {
            throw SatError(code: StatusCode.auth, message: "Phone pairing signature verification failed")
        }
        // Cross-check pinned TLS certificate hash from handshake against phone-reported hash
        if let observed = observedCertSha256Hex, !observed.isEmpty {
            if observed.lowercased() != certHex.lowercased() {
                throw SatError(code: StatusCode.auth, message: "TLS certificate fingerprint mismatch during pairing")
            }
        }
        return (sig, certHex, phoneInstallId)
    }

    public func hello(clientName: String, maxChunk: Int) async throws -> (maxChunk: Int, deviceName: String, modelId: String, androidRelease: String, apiLevel: Int) {
        let w = ByteWriter()
        w.string(clientName)
        w.string("1.0.0")
        w.u32(UInt32(maxChunk))
        let data = try await sendFrame(opcode: Op.hello, payload: w.toData(), timeout: 10)
        let r = try ByteReader(data).statusOrThrow()
        let negotiated = Int(try r.u32())
        _ = try r.u32() // serverMaxConcurrent
        let name = try r.string()
        let model = try r.string()
        let release = try r.string()
        let api = Int(try r.u32())
        return (negotiated, name, model, release, api)
    }

    public func sendFrame(opcode: UInt16, payload: Data, timeout: TimeInterval = 15) async throws -> Data {
        let requestId: UInt32 = try nextRequestId()

        let frameData = SatFrame(opcode: opcode, requestId: requestId, payload: payload).encoded()

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            acquireLock()
            if closed {
                releaseLock()
                cont.resume(throwing: SatError(code: StatusCode.disconnected, message: "Connection closed"))
                return
            }
            pending[requestId] = cont
            releaseLock()

            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.acquireLock()
                let pendingCont = self.pending.removeValue(forKey: requestId)
                self.timeoutItems.removeValue(forKey: requestId)
                self.releaseLock()
                pendingCont?.resume(throwing: SatError(code: StatusCode.timedout, message: "Request 0x\(String(opcode, radix: 16)) timed out after \(Int(timeout))s"))
            }
            acquireLock()
            timeoutItems[requestId] = timeoutItem
            releaseLock()
            queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

            connection.send(content: frameData, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let error = error, let self = self else { return }
                self.acquireLock()
                let c = self.pending.removeValue(forKey: requestId)
                let t = self.timeoutItems.removeValue(forKey: requestId)
                self.releaseLock()
                t?.cancel()
                c?.resume(throwing: SatError(code: StatusCode.disconnected, message: "Send failed: \(error.localizedDescription)"))
            })
        }
    }

    private func startReceiving() {
        queue.async { [weak self] in self?.receiveNext() }
    }

    private func receiveNext() {
        acquireLock()
        let isClosed = closed
        releaseLock()
        guard !isClosed else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.acquireLock()
                self.recvBuffer.append(data)
                self.releaseLock()
                self.drainFrames()
            }
            if let error = error {
                self.close(withError: SatError(code: StatusCode.disconnected, message: "Connection closed: \(error.localizedDescription)"))
                return
            }
            if isComplete {
                self.close(withError: SatError(code: StatusCode.disconnected, message: "Socket closed by peer"))
                return
            }
            self.receiveNext()
        }
    }

    private func drainFrames() {
        while true {
            acquireLock()
            let available = recvBuffer.count - readOffset
            if available < ProtocolConst.headerSize {
                releaseLock()
                return
            }
            // Parse fixed 24-byte header from recvBuffer[readOffset...]
            let headerStart = readOffset
            let magic = recvBuffer.withUnsafeBytes { ($0.loadUnaligned(fromByteOffset: headerStart, as: UInt32.self)).bigEndian }
            if magic != ProtocolConst.magic {
                releaseLock()
                close(withError: SatError(code: StatusCode.io, message: "Corrupted frame magic in stream"))
                return
            }
            let ver = UInt16(recvBuffer[headerStart + 4]) << 8 | UInt16(recvBuffer[headerStart + 5])
            let opcode = UInt16(recvBuffer[headerStart + 6]) << 8 | UInt16(recvBuffer[headerStart + 7])
            let ridData = recvBuffer.subdata(in: (headerStart + 8)..<(headerStart + 12))
            let requestId = ridData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            let lenData = recvBuffer.subdata(in: (headerStart + 16)..<(headerStart + 24))
            let payloadLen = lenData.withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
            _ = ver

            if payloadLen > UInt64(ProtocolConst.maxPayload) {
                releaseLock()
                close(withError: SatError(code: StatusCode.io, message: "Frame payload exceeds limit"))
                return
            }
            let totalLen = ProtocolConst.headerSize + Int(payloadLen)
            if available < totalLen {
                releaseLock()
                return
            }
            let payload = recvBuffer.subdata(in: (headerStart + ProtocolConst.headerSize)..<(headerStart + totalLen))
            readOffset += totalLen
            if readOffset > 4 * 1024 * 1024 && readOffset * 2 >= recvBuffer.count {
                recvBuffer = Data(recvBuffer[readOffset...])
                readOffset = 0
            }
            let cont = pending.removeValue(forKey: requestId)
            let t = timeoutItems.removeValue(forKey: requestId)
            releaseLock()

            t?.cancel()
            cont?.resume(returning: payload)
        }
    }

    private func failAll(_ error: Error) {
        acquireLock()
        let all = pending
        pending.removeAll()
        let timers = timeoutItems
        timeoutItems.removeAll()
        releaseLock()
        timers.values.forEach { $0.cancel() }
        for (_, c) in all { c.resume(throwing: error) }
    }

    public func close(withError error: Error = SatError(code: StatusCode.disconnected, message: "Disconnected")) {
        acquireLock()
        if closed {
            releaseLock()
            return
        }
        closed = true
        releaseLock()
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        connection.cancel()
        failAll(error)
    }
}

public final class ObservedCertBox: @unchecked Sendable {
    private let lock = NSLock()
    private func acquireLock() { lock.lock() }
    private func releaseLock() { lock.unlock() }
    private var stored: String = ""

    public init() {}

    public var value: String {
        acquireLock(); defer { releaseLock() }
        return stored
    }

    public func set(_ hex: String) {
        acquireLock()
        stored = hex
        releaseLock()
    }
}

