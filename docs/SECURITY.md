# SAT Security Model

SAT exposes phone storage over a local Wi-Fi network. Security is designed assuming an untrusted local network (other devices on the same Wi-Fi, rogue access points, spoofed mDNS advertisements).

## 1. Encryption in Transit

- All TCP connections between `SAT.app`/`satfs` and the Android phone use **TLS 1.3 only** (`min = max = TLSv1.3`):
  - macOS: Network.framework `NWConnection` with `NWProtocolTLS.Options` (`sec_protocol_options_set_min_tls_protocol_version(..., TLSv13)`).
  - Android: `SSLServerSocket` with `enabledProtocols = ["TLSv1.3"]` (Conscrypt).
- The phone presents a persistent self-signed **ECDSA P-256 / SHA-256withECDSA** X.509 certificate (generated with a small pure-Kotlin DER encoder and JCA signing, avoiding Android's framework BouncyCastle class-shadowing conflicts).

## 2. Server Certificate Pinning (Anti-MITM)

- During Bonjour advertisement the phone publishes `fp` in TXT: lowercase hex `SHA-256` of its current TLS leaf certificate DER.
- macOS pins the server certificate inside `sec_protocol_options_set_verify_block`:
  - At pairing: compares against `fp` from mDNS and cross-checks the observed handshake certificate hash against `PAIR_DECISION`'s returned `certSha256Hex` (must match both).
  - After pairing: `SatClientPool` **always pins TLS to `PairedDevice.phoneCertSha256Hex` recorded at pairing time**, never to a changed mDNS `fp` value.
- On reconnect, the phone's Ed25519 long-term identity public key is also pinned (`phonePublicKeyHex`) and verified on every socket.

## 3. Pairing (Mutual Key Confirmation, Human Consent on Both Devices)

Unknown devices on the network are **never** trusted automatically.

Flow (`PROTOCOL.md` §6.1):
1. Mac generates ephemeral X25519 key pair (`(macEphPriv, macEphPub)`), phone generates `(phoneEphPriv, phoneEphPub)`.
2. Both compute ECDH shared secret `Z = X25519(private, peerPublic)` — 32 bytes.
3. Both compute 6-digit SAS from `SHA-256("SAT-PAIR-SAS-V1" || Z || nonces || publicKeys)` mod 1,000,000:
   - Mac computes SAS **locally** and asserts equality with phone's advertised SAS string (mismatch aborts immediately).
   - Both screens display the code so a human can compare.
4. Mac sends `PAIR_DECISION(macAccepted=true, macPairProof = HMAC-SHA256(Z, "SAT-PAIR-PROOF-V1" || keys || phoneNonce))`.
   - Phone verifies `macPairProof` with constant-time comparison (`MessageDigest.isEqual`) before prompting the user. Without `Z` an active MITM relay cannot forge this proof.
5. Phone explicitly asks the user (**Allow & Pair** / **Deny**) on screen and via notification. Deny or timeout (120s) refuses pairing and clears the prompt.
6. On Allow, phone persists Mac's long-term Ed25519 public key and signs a binding transcript of both nonces and public keys (`"SAT-PAIR-COMPLETE-V1" || ...`). Mac verifies this Ed25519 signature before saving trust.

## 4. Per-Connection Mutual Authentication (Ed25519)

Every pooled socket (and every Transfer Manager socket) performs mutual challenge-response once at connection time:
- Mac sends `clientNonce(32)` + `macIdentityPub(32)` + `macInstallId`.
- Phone checks the key is in its Keystore-encrypted `PairedDeviceStore`; returns `serverNonce(32)`, `phoneIdentityPub(32)` and Ed25519 signature over `authTranscript` (139 bytes).
- Mac verifies `phoneIdentityPub` and signature using `CryptoKit` Ed25519 (public key pinned from pairing).
- Mac returns Ed25519 signature over the same transcript; phone verifies with stored Mac public key before marking socket authenticated.

Notes on CryptoKit: Apple CryptoKit uses randomized/hedged nonce generation when signing; outputs are standard RFC 8032 Ed25519 signatures verified identically by Java JCA and CryptoKit (verified by cross-platform tests). HMAC-SHA256 and SHA-256 values are byte-identical and verified against `shared/protocol/test-vectors.json`.

## 5. Revocation & Unpair

- **On Android**: tap **Revoke** next to a Mac → removes key from encrypted store and **immediately closes all active sockets for that Mac**. Ongoing and future RPCs fail `AUTH`.
- **On Mac**: click **Forget** → calls `UNPAIR` RPC on phone (removes Mac key from Android store and disconnects it), deletes local `PairedDevice` record and deletes associated Keychain entry. Local auto-mount/auto-connect flags stop applying.

## 6. Credential Storage at Rest

| Platform | Secret / Key Material | Protection |
|---|---|---|
| Android | Phone Ed25519 identity seed | Encrypted with AES-256-GCM under a non-exportable **Android Keystore** AES-256 key (`sat_master_key_v1`); file in app-private `filesDir` |
| Android | TLS server private key | PKCS#8 encrypted with the same Android Keystore AES-256-GCM key |
| Android | Paired Mac public keys + metadata | JSON serialized and encrypted with Android Keystore AES-256-GCM (`sat_paired_v1.bin`); atomic temp-file rename |
| macOS | Mac Ed25519 identity private seed (32 bytes) | **macOS Keychain** (`kSecClassGenericPassword`, service `app.sat.macos`, `kSecAttrAccessibleAfterFirstUnlock` — accessible after boot unlock so background auto-connect works) |
| macOS | Pinned phone public key & cert hash | Keychain (pubkey copy) + `~/Library/Application Support/SAT/paired-devices.json` (non-secret public keys/hashes) |
| macOS → `satfs` | Auth config for mount helper | Passed via anonymous **stdin pipe** as first JSON line — never on command-line `argv` (so keys never appear in `ps` or crash-log headers) |

## 7. Filesystem Path Security and Data Integrity

- Server validates all paths with `PathSanitizer`: requires leading `/`, rejects empty/`..`/`.` segments, NUL and control characters (`< 0x20`, `0x7F`), segment > 255 UTF-8 bytes, total path > 4096 bytes or > 128 segments.
- Internal staging prefixes (`.sat-write-`, `.sat-xfer-`, `.sat-bak-`) are hidden from `readdir` and blocked from client mutation (`NOENT`/`ACCES`), so clients cannot clobber in-progress transfers.
- **POSIX backend** additionally enforces canonical path containment within `/storage/emulated/0` using `File.canonicalFile` — **symlink escapes outside shared storage are rejected with `ACCES`** — and never touches root-only or private app directories (`/data/data`). All operations require user-granted Android permissions (`MANAGE_EXTERNAL_STORAGE` or SAF tree grants) and never use root.
- **SAF backend** resolves via `DocumentsContract` tree URIs granted by the user and carries each entry's originating `treeUri`, never crossing outside granted trees.
- **Data safety on writes**: existing files are never opened for in-place overwrite over the network; writes stream into sibling staging files, are `ftruncate`d to logical size and `fsync`ed on `FLUSH`/`fsync` (errors propagate on `FLUSH`, which macFUSE 5.5+ sends on close), and committed via atomic `rename(2)` (or backup-swap on SAF). Uncommitted handles from dead connections are aborted by a janitor after a grace period; failed writes mark the handle so `release` discards staging instead of replacing user's good file.
- **Resumable transfers**: upload partials `.sat-xfer-<key>.part` are hashed with SHA-256 in full before an atomic rename into destination. Download partials `.satpart` on Mac are hashed and compared against phone `HASH` before atomic replacement of local destination.

## 8. macOS Security Posture

- **SIP is never touched.** No kext is loaded. Recovery Mode / Reduced Security is never needed.
- No `amfi_get_out_of_my_way`, no `systemextensionsctl developer on`, no custom boot-args.
- Filesystem mounting uses macFUSE's Apple-signed user-space FSKit File System Extensions (`io.macfuse.app.fsmodule.macfuse` and `macfuse-local`), which run in user space.
- Code signing honesty: local/release builds without a paid Apple Developer ID certificate are **not notarized**; documentation explains Gatekeeper "Open Anyway" instead of pretending otherwise.

## 9. Vulnerability Reporting

Please open a private security advisory on GitHub (`Security → Advisories → New draft security advisory`) or an issue if no private channel is available. Do not post active exploit secrets publicly.
