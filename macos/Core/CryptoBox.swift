import Foundation
import CryptoKit
import Security

public enum CryptoBox {
    public static let authPrefix = Data("SAT-AUTH-V1".utf8)
    public static let pairCompletePrefix = Data("SAT-PAIR-COMPLETE-V1".utf8)
    public static let pairSasPrefix = Data("SAT-PAIR-SAS-V1".utf8)
    public static let pairProofPrefix = Data("SAT-PAIR-PROOF-V1".utf8)

    public static func randomData(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return Data(bytes)
    }

    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func sha256Hex(_ data: Data) -> String {
        sha256(data).map { String(format: "%02x", $0) }.joined()
    }

    public static func hmacSHA256(key: Data, message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    public static func concat(_ parts: Data...) -> Data {
        var out = Data()
        for p in parts { out.append(p) }
        return out
    }

    public static func hexToBytes(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        return out
    }

    public static func bytesToHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func generateEd25519() -> (seed: Data, pub: Data) {
        let key = Curve25519.Signing.PrivateKey()
        return (key.rawRepresentation, key.publicKey.rawRepresentation)
    }

    public static func ed25519Public(fromSeed seed: Data) throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation
    }

    public static func ed25519Sign(seed: Data, message: Data) throws -> Data {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        return try key.signature(for: message)
    }

    public static func ed25519Verify(pub: Data, message: Data, signature: Data) -> Bool {
        guard pub.count == 32, signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub) else { return false }
        return key.isValidSignature(signature, for: message)
    }

    public static func generateX25519() -> (priv: Data, pub: Data) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        return (key.rawRepresentation, key.publicKey.rawRepresentation)
    }

    public static func x25519SharedSecret(privateRaw: Data, peerPublicRaw: Data) throws -> Data {
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateRaw)
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicRaw)
        let secret = try priv.sharedSecretFromKeyAgreement(with: peer)
        return secret.withUnsafeBytes { Data($0) }
    }

    public static func computeSas(z: Data, macNonce: Data, phoneNonce: Data,
                                  macEphPub: Data, phoneEphPub: Data,
                                  macIdPub: Data, phoneIdPub: Data) -> String {
        let transcript = concat(pairSasPrefix, z, macNonce, phoneNonce, macEphPub, phoneEphPub, macIdPub, phoneIdPub)
        let digest = sha256(transcript)
        let u32 = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let code = u32 % 1_000_000
        return String(format: "%06d", code)
    }

    public static func pairProof(z: Data, macIdPub: Data, phoneIdPub: Data, phoneNonce: Data) -> Data {
        hmacSHA256(key: z, message: concat(pairProofPrefix, macIdPub, phoneIdPub, phoneNonce))
    }

    public static func authTranscript(clientNonce: Data, serverNonce: Data, macIdPub: Data, phoneIdPub: Data) -> Data {
        concat(authPrefix, clientNonce, serverNonce, macIdPub, phoneIdPub)
    }

    public static func pairCompleteTranscript(macNonce: Data, phoneNonce: Data, macIdPub: Data, phoneIdPub: Data) -> Data {
        concat(pairCompletePrefix, macNonce, phoneNonce, macIdPub, phoneIdPub)
    }
}
