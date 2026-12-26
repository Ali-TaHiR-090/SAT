import XCTest
import Foundation
import Darwin
@testable import SATCore

final class SATCoreTests: XCTestCase {

    private func vectors() -> [String: Any] {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("shared/protocol/test-vectors.json")
            if FileManager.default.fileExists(atPath: candidate.path),
               let data = try? Data(contentsOf: candidate),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
            dir = dir.deletingLastPathComponent()
        }
        XCTFail("Could not find shared/protocol/test-vectors.json")
        return [:]
    }

    func testSasAndHmacMatchSharedVectors() throws {
        let tv = vectors()
        let sasObj = try XCTUnwrap(tv["sas"] as? [String: String])
        let sas = CryptoBox.computeSas(
            z: CryptoBox.hexToBytes(sasObj["z_hex"]!)!,
            macNonce: CryptoBox.hexToBytes(sasObj["macNonce_hex"]!)!,
            phoneNonce: CryptoBox.hexToBytes(sasObj["phoneNonce_hex"]!)!,
            macEphPub: CryptoBox.hexToBytes(sasObj["macEphPub_hex"]!)!,
            phoneEphPub: CryptoBox.hexToBytes(sasObj["phoneEphPub_hex"]!)!,
            macIdPub: CryptoBox.hexToBytes(sasObj["macIdPub_hex"]!)!,
            phoneIdPub: CryptoBox.hexToBytes(sasObj["phoneIdPub_hex"]!)!
        )
        XCTAssertEqual(sas, sasObj["sas"])

        let proofObj = try XCTUnwrap(tv["pairProof"] as? [String: String])
        let proof = CryptoBox.pairProof(
            z: CryptoBox.hexToBytes(proofObj["z_hex"]!)!,
            macIdPub: CryptoBox.hexToBytes(proofObj["macIdPub_hex"]!)!,
            phoneIdPub: CryptoBox.hexToBytes(proofObj["phoneIdPub_hex"]!)!,
            phoneNonce: CryptoBox.hexToBytes(proofObj["phoneNonce_hex"]!)!
        )
        XCTAssertEqual(CryptoBox.bytesToHex(proof), proofObj["hmac_sha256_hex"])
    }

    func testTranscriptsMatchSharedVectors() throws {
        let tv = try XCTUnwrap(vectors())
        let sas = try XCTUnwrap(tv["sas"] as? [String: String])
        let macId = CryptoBox.hexToBytes(sas["macIdPub_hex"]!)!
        let phoneId = CryptoBox.hexToBytes(sas["phoneIdPub_hex"]!)!

        var cNonce = Data(), sNonce = Data(), mNonce = Data(), pNonce = Data()
        for i in 0..<32 {
            cNonce.append(UInt8(11 + i))
            sNonce.append(UInt8(41 + i))
            mNonce.append(UInt8(101 + i))
            pNonce.append(UInt8(201 + i))
        }

        let auth = CryptoBox.authTranscript(clientNonce: cNonce, serverNonce: sNonce, macIdPub: macId, phoneIdPub: phoneId)
        XCTAssertEqual(CryptoBox.bytesToHex(auth), tv["authTranscript_hex"] as? String)

        let pc = CryptoBox.pairCompleteTranscript(macNonce: mNonce, phoneNonce: pNonce, macIdPub: macId, phoneIdPub: phoneId)
        XCTAssertEqual(CryptoBox.bytesToHex(pc), tv["pairCompleteTranscript_hex"] as? String)
    }

    func testEd25519Rfc8032AndSignVerifyInterop() throws {
        let tv = vectors()
        let ed = try XCTUnwrap(tv["ed25519_rfc8032_vector1"] as? [String: String])
        let seed = CryptoBox.hexToBytes(ed["seed_hex"]!)!
        let pub = CryptoBox.hexToBytes(ed["public_hex"]!)!
        let msg = CryptoBox.hexToBytes(ed["message_hex"]!)!
        let expectedSig = CryptoBox.hexToBytes(ed["signature_hex"]!)!

        // CryptoKit uses randomized/hedged nonce derivation (signatures are valid RFC 8032 Ed25519 signatures
        // verified deterministically by Java JCA and CryptoKit alike; byte hex need not equal deterministic test vector).
        let sig = try CryptoBox.ed25519Sign(seed: seed, message: msg)
        XCTAssertEqual(sig.count, 64)
        XCTAssertTrue(CryptoBox.ed25519Verify(pub: pub, message: msg, signature: expectedSig))
        XCTAssertTrue(CryptoBox.ed25519Verify(pub: pub, message: msg, signature: sig))
        XCTAssertFalse(CryptoBox.ed25519Verify(pub: pub, message: Data([1]), signature: sig))
        if let jh = tv["ed25519_java_hello_vector"] as? [String: String] {
            let jm = CryptoBox.hexToBytes(jh["message_hex"]!)!
            let js = CryptoBox.hexToBytes(jh["signature_hex"]!)!
            XCTAssertTrue(CryptoBox.ed25519Verify(pub: pub, message: jm, signature: js))
        }

        let pair = CryptoBox.generateEd25519()
        let derivedPub = try CryptoBox.ed25519Public(fromSeed: pair.seed)
        XCTAssertEqual(derivedPub, pair.pub)
        let msg2 = Data("interoperability-check".utf8)
        let sig2 = try CryptoBox.ed25519Sign(seed: pair.seed, message: msg2)
        XCTAssertTrue(CryptoBox.ed25519Verify(pub: derivedPub, message: msg2, signature: sig2))
    }

    func testX25519Rfc7748() throws {
        let tv = vectors()
        let x = try XCTUnwrap(tv["x25519_rfc7748_vector1"] as? [String: String])
        let priv = CryptoBox.hexToBytes(x["private_hex"]!)!
        let pub = CryptoBox.hexToBytes(x["public_hex"]!)!
        let z = try CryptoBox.x25519SharedSecret(privateRaw: priv, peerPublicRaw: pub)
        XCTAssertEqual(CryptoBox.bytesToHex(z), x["shared_hex"])
    }

    func testByteWriterReaderRoundTripAndLimits() throws {
        let w = ByteWriter()
        w.u8(255); w.u16(65535); w.u32(UInt32.max); w.i64(-42); w.bool(true)
        w.string("Samsung Galaxy — ÅÄÖ 123")
        w.bytes(Data([1, 2, 3]))

        let r = ByteReader(w.toData())
        XCTAssertEqual(try r.u8(), 255)
        XCTAssertEqual(try r.u16(), 65535)
        XCTAssertEqual(try r.u32(), UInt32.max)
        XCTAssertEqual(try r.i64(), -42)
        XCTAssertTrue(try r.bool())
        XCTAssertEqual(try r.string(), "Samsung Galaxy — ÅÄÖ 123")
        XCTAssertEqual(try r.bytes(), Data([1, 2, 3]))
        XCTAssertEqual(r.remaining, 0)
        XCTAssertThrowsError(try r.u32())
    }

    func testEntryInfoAndStatusErrnoMapping() throws {
        let info = EntryInfo(name: "photo.jpg", kind: EntryKind.file, size: 12_345_678_901, mtimeMs: 1_765_000_000_123, mode: defaultFileMode)
        let w = ByteWriter()
        info.write(to: w)
        let parsed = try EntryInfo(reader: ByteReader(w.toData()))
        XCTAssertEqual(info, parsed)

        XCTAssertEqual(SatError(code: StatusCode.noent, message: "").posixErrno, ENOENT)
        XCTAssertEqual(SatError(code: StatusCode.notsup, message: "").posixErrno, ENOTSUP)
        XCTAssertEqual(SatError(code: StatusCode.nospc, message: "").posixErrno, ENOSPC)
        XCTAssertEqual(SatError(code: StatusCode.canceled, message: "").posixErrno, ECANCELED)
        XCTAssertEqual(SatError(code: StatusCode.timedout, message: "").posixErrno, ETIMEDOUT)
    }

    func testFrameEncodingHeaderMatchesSpec() {
        let payload = Data([0xAA, 0xBB, 0xCC])
        let frame = SatFrame(opcode: Op.stat, requestId: 0x01020304, payload: payload)
        let bytes = frame.encoded()
        XCTAssertEqual(bytes.count, 24 + 3)
        XCTAssertEqual(bytes[0], 0x53) // S
        XCTAssertEqual(bytes[1], 0x41) // A
        XCTAssertEqual(bytes[2], 0x54) // T
        XCTAssertEqual(bytes[3], 0x31) // 1
        XCTAssertEqual(bytes[6], 0x01) // Op.stat high
        XCTAssertEqual(bytes[7], 0x01) // Op.stat low (0x0101)
        XCTAssertEqual(bytes[23], 3) // payload length LSB
    }
}
