# SAT Wire Protocol Specification — Version 1

SAT ("Simple As That") uses a multiplexed, pipelined binary RPC protocol over **TLS 1.3** on TCP. mDNS/Bonjour handles discovery. Long-term Ed25519 identity keys handle mutual authentication and pairing. No protocol operation ever depends on USB transport.

## 1. Discovery (mDNS / Bonjour)

- Service type: `_sat._tcp` (Android `NsdManager` registers `_sat._tcp.`).
- Service instance name: `SAT-<shortModel>-<id6>` (unique per phone installation).
- TXT records:
  - `id`: phone's persistent random installation UUID string (36 chars, hyphens).
  - `model`: friendly device display name, e.g. `Samsung Galaxy A25`.
  - `model_id`: raw hardware model, e.g. `SM-A256E`.
  - `proto`: `"1"`.
  - `fp`: lowercase hex SHA-256 of the phone's current self-signed TLS leaf certificate DER (64 hex chars). Used for TLS server certificate pinning even during initial pairing.
- Clients match discovered services by TXT `id` against remembered devices. IP addresses and ports are resolved dynamically by Bonjour/Network.framework (`NWEndpoint.service`) and are never persisted or typed by the user.

## 2. Transport and Security

- Every TCP connection wraps **TLS 1.3 only** (`min = max = TLSv1.3`), TCP_NODELAY enabled.
- Phone acts as TLS server with a persistent self-signed ECDSA P-256 certificate (SHA-256 signature), stored in Android private storage with its private key encrypted by an Android Keystore AES-256-GCM key.
- macOS verifies the server leaf certificate SHA-256 against the expected fingerprint (`fp` from mDNS at pair time, or the stored pinned fingerprint after pairing) inside `sec_protocol_options_set_verify_block`. Connection fails (`complete(false)`) on mismatch.
- Mutual client authentication is performed in the application layer using **Ed25519** long-term identity keys:
  - Phone long-term Ed25519 private key seed (32 bytes) is generated once and stored AES-256-GCM encrypted under an Android Keystore key.
  - Mac long-term Ed25519 private key raw bytes (32 bytes) are stored in **macOS Keychain** (`kSecClassGenericPassword`, service `app.sat.macos`).
- Both sides use X25519 (`Curve25519.KeyAgreement` / JCA `"X25519"`) for ephemeral ECDH during pairing.
- Raw 32-byte Ed25519 / X25519 keys are converted to/from JCA DER via fixed prefixes (see `test-vectors.json`).

### Fixed DER prefixes for JCA (`Android`)

| Key type | X.509 SubjectPublicKeyInfo prefix (12 bytes hex) | PKCS#8 PrivateKeyInfo prefix (16 bytes hex) |
|---|---|---|
| Ed25519 (`OID 1.3.101.112`) | `302a300506032b6570032100` | `302e020100300506032b657004220420` |
| X25519 (`OID 1.3.101.110`) | `302a300506032b656e032100` | `302e020100300506032b656e04220420` |

### Ed25519 signing note (cross-platform)

macOS CryptoKit (`Curve25519.Signing`) uses randomized/hedged nonce derivation when producing signatures, so `signature(for:)` bytes are **not** byte-identical to RFC 8032 fixed test vectors, but are standard RFC 8032 Ed25519 signatures and verify identically in Java JCA (`Ed25519`) and CryptoKit. Android JCA (Conscrypt) signs deterministically. Both platforms verify signatures with public-key verification and also match on all HMAC-SHA256 and SHA-256 values (SAS, pair proof, transcripts), which are tested against `test-vectors.json`. `test-vectors.json` includes `ed25519_java_hello_vector` for cross-verification in both directions.

## 3. Frame Header (24 bytes, big-endian)

| Offset | Size | Type | Field | Value |
|---|---|---|---|---|
| 0 | 4 | `u32` | `magic` | `0x53415431` (`"SAT1"`) |
| 4 | 2 | `u16` | `version` | `1` |
| 6 | 2 | `u16` | `opcode` | Request opcode `0x0001..0x0FFF`. Response has bit 15 set: `opcode \| 0x8000`. |
| 8 | 4 | `u32` | `requestId` | Correlates response to request; unique per connection among in-flight requests. |
| 12 | 4 | `u32` | `flags` | Reserved (`0`). |
| 16 | 8 | `u64` | `payloadLength` | Number of bytes following this header. Must be `<= 8 MiB`. |

### Primitive encodings inside `payload`

All integers big-endian. Strings and byte blobs are length-prefixed unless noted as "trailing raw bytes".

- `u8`, `u16`, `u32`, `u64` (`Long` signed on JVM but unsigned semantics on wire), `i64`, `i32`
- `bool`: `u8` (`0` = false, `1` = true)
- `string`: `u32 byteLength` + UTF-8 bytes (no NUL terminator; max 1 MiB)
- `bytes`: `u32 byteLength` + raw bytes (max 8 MiB)
- `rawTail`: remaining bytes of `payload` (used for `READ` and `WRITE` data so file bytes are never copied into nested arrays or base64)

### Responses

Every response payload begins with:
- `u32 status` (`Status` code below)
- `string message` (UTF-8 human-readable detail; empty string `""` on `OK` — never contains secrets)
- followed by opcode-specific fields.

### SAT Status Codes (protocol-defined, NOT raw OS errno numbers)

OS errno constants differ between Linux/Android and macOS (e.g. `EOPNOTSUPP` = 95 on Linux vs `ENOTSUP` = 45 on Darwin), so status codes are explicitly mapped on the Mac client to Darwin `errno` values.

| Code | Name | macOS `errno` mapping |
|---|---|---|
| 0 | `OK` | `0` |
| 1 | `NOENT` | `ENOENT` (2) |
| 2 | `EXIST` | `EEXIST` (17) |
| 3 | `NOTDIR` | `ENOTDIR` (20) |
| 4 | `ISDIR` | `EISDIR` (21) |
| 5 | `NOTEMPTY` | `ENOTEMPTY` (39) |
| 6 | `ACCES` | `EACCES` (13) |
| 7 | `INVAL` | `EINVAL` (22) |
| 8 | `NOSPC` | `ENOSPC` (28) |
| 9 | `EXDEV` | `EXDEV` (18) |
| 10 | `NOTSUP` | `ENOTSUP` (45) |
| 11 | `IO` | `EIO` (5) |
| 12 | `DISCONNECTED` | `EIO` (5) / `EHOSTDOWN` (64) depending on caller |
| 13 | `TIMEDOUT` | `ETIMEDOUT` (60) |
| 14 | `AUTH` | `EACCES` (13) |
| 15 | `CONFLICT` | `EEXIST` (17) |
| 16 | `CANCELED` | `ECANCELED` (89) |
| 17 | `BUSY` | `EBUSY` (16) |
| 18 | `FBIG` | `EFBIG` (27) |
| 19 | `NAMETOOLONG` | `ENAMETOOLONG` (63) |
| 20 | `PAIRING_DISABLED` | `EACCES` (13) |

## 4. Paths and Names

- Paths on wire are UTF-8 strings rooted at the granted SAF tree root:
  - Root directory is `"/"`.
  - Child paths are `"/DCIM"`, `"/DCIM/Camera/IMG_0001.jpg"` (leading slash, no trailing slash except root).
- Server validation (`PathSanitizer`) rejects:
  - NUL (`U+0000`) or control characters `< 0x20` in segments.
  - Segments equal to `"."` or `".."` (root `"/"` alone is allowed and normalizes to zero segments).
  - Empty segments (`//` is rejected as invalid), segments with UTF-8 length `> 255` bytes.
  - Path UTF-8 length `> 4096` bytes or `> 128` segments.
- SAT internal temporary prefixes are reserved, hidden from `READDIR`, and blocked from direct client mutation:
  - `.sat-write-` (FUSE staged writes)
  - `.sat-xfer-` (resumable transfer partials)
  - `.sat-bak-` (atomic swap backups, deleted immediately after commit)
- Symlinks, hard links, block/character devices, and FIFOs are **not** created over the filesystem (`NOTSUP` — macFUSE handles named pipes metadata-only or we return `ENOTSUP`). Android scoped storage does not expose POSIX symlinks.

## 5. Structures

### `EntryInfo`

| Field | Type | Notes |
|---|---|---|
| `name` | `string` | Basename; `"."`? No — actual name (`""` or root name for root; macOS uses parent path anyway). |
| `kind` | `u8` | `1` = regular file, `2` = directory |
| `size` | `u64` | File byte length (`0` for directories) |
| `mtimeMs` | `i64` | Modification time in milliseconds since Unix epoch |
| `mode` | `u32` | Suggested POSIX mode: `0o100644` files, `0o40755` directories |

`EntryInfo` wire order: `string name`, `u8 kind`, `u64 size`, `i64 mtimeMs`, `u32 mode` (37 bytes fixed overhead + name bytes).

### `OpenMode` bitmask (`u32`)

- `1` (`WRITE`): open writable
- `2` (`TRUNCATE`): truncate to zero on open
- `4` (`CREATE`): create if missing
- `8` (`EXCLUSIVE`): fail `EXIST` if already exists (requires `CREATE`)
- `16` (`APPEND`): start logical size at current end (writes still take explicit `offset` from FUSE)

### Conflict Policy (`u32`) — used in `CREATE`/`OPEN`/`XFER_START`

- `0` `FAIL` — fail with `EXIST` (or `CONFLICT` for `XFER_START`) if destination exists (unless writing into an existing file opened explicitly for update by FUSE `O_WRONLY`/`O_RDWR`, where `FAIL` + `TRUNCATE`/update means update-in-place via staging).
- `1` `REPLACE` — replace existing destination via atomic swap.
- `2` `SKIP` — skip (return `CONFLICT` for `XFER_START` with `resumeOffset` 0, or for `OPEN` return `CONFLICT`).
- `3` `KEEP_BOTH` — choose a non-conflicting name `name (1).ext`, `name (2).ext`, … and report the actual resulting path in response.

## 6. Opcodes

### 6.1 Pairing (unauthenticated socket only, only while phone pairing window is open)

`PAIR_START` (`0x0010`)
- Request: `string macInstallId`, `string macDeviceName`, `bytes macIdentityPub` (32 raw bytes, encoded as `bytes` → `u32 len` + data), `bytes macEphPub` (32), `bytes macNonce` (32).
- Response: `string phoneDeviceId`, `bytes phoneIdentityPub` (32), `bytes phoneEphPub` (32), `bytes phoneNonce` (32), `string sas` (6 digits).
- Both sides compute:
  - `Z` = X25519 shared secret (32 bytes)
  - `transcript` = UTF8(`"SAT-PAIR-SAS-V1"`) ‖ `Z` ‖ `macNonce` ‖ `phoneNonce` ‖ `macEphPub` ‖ `phoneEphPub` ‖ `macIdentityPub` ‖ `phoneIdentityPub`
  - `u32` big-endian first 4 bytes of `SHA-256(transcript)`, modulo `1,000,000`, zero-padded to 6 decimal digits.
- Mac displays `sas` (computed locally and cross-checked against phone's `sas` string). Phone UI displays the same `sas` with Allow / Deny buttons (when phone pairing window allows and user taps Allow; if user taps Deny, phone resolves Allow to false).
- Phone keeps `Z` and pending pairing context associated with the connection.

`PAIR_DECISION` (`0x0011`)
- Request: `bool macAccepted`, `bytes macPairProof` (32).
  - `macPairProof = HMAC-SHA256(key = Z, msg = UTF8("SAT-PAIR-PROOF-V1") ‖ macIdentityPub ‖ phoneIdentityPub ‖ phoneNonce)`.
- Server verifies `macAccepted == true` and constant-time `MessageDigest.isEqual` of `macPairProof`. Then waits (up to 120 seconds) for the Android user's decision (`Allow` / `Deny` on phone UI; if the phone pairing policy is auto-accept only when pairing window open — default requires explicit phone tap for first pairing; see Android settings `requirePhoneConfirmationForPairing` default true).
- On approval:
  - Phone adds `(macInstallId, macDeviceName, macIdentityPub)` to Keystore-encrypted `PairedDeviceStore`.
  - Response (`PAIR_DECISION` response): `bytes phoneSignature` (64 bytes):
    `Sign_Ed25519(phoneIdentityPriv, UTF8("SAT-PAIR-COMPLETE-V1") ‖ macNonce ‖ phoneNonce ‖ macIdentityPub ‖ phoneIdentityPub)`.
  - Mac verifies `phoneSignature` with `phoneIdentityPub`, and verifies that TLS leaf certificate SHA-256 observed during handshake equals the `fp` used for pinning.
  - Mac saves `phoneIdentityPub` and `certSha256Hex` for that `phoneDeviceId`.
- On decline or timeout: `ACCES` status, message `"Pairing declined on Android device"` or `"Pairing timed out"`.

### 6.2 Authentication (required on every connection before any FS op)

Each pooled TCP/TLS connection independently performs mutual challenge-response (fast: 2 RTT, ~20 ms on LAN, done once per connection at pool setup).

`AUTH_BEGIN` (`0x0001`)
- Request: `string macInstallId`, `bytes macIdentityPub` (32), `bytes clientNonce` (32).
- Server checks `macIdentityPub` is registered in `PairedDeviceStore` (for that `macInstallId` — if installId was forgotten on phone, `AUTH` status).
- Response: `bytes serverNonce` (32), `bytes phoneIdentityPub` (32), `bytes phoneSignature` (64).
  - `phoneSignature = Sign_Ed25519(phoneIdentityPriv, authTranscript(clientNonce, serverNonce, macIdentityPub, phoneIdentityPub))`
  - `authTranscript(c, s, m, p)` = `UTF8("SAT-AUTH-V1") ‖ c ‖ s ‖ m ‖ p` (concatenation: ASCII prefix 11 bytes + 4 × 32 = 139 bytes).

`AUTH_FINISH` (`0x0002`)
- Request: `bytes macSignature` (64):
  - `Sign_Ed25519(macIdentityPriv, authTranscript(clientNonce, serverNonce, macIdentityPub, phoneIdentityPub))`
  - Note: client computes `authTranscript` using its own `macIdentityPub` (and asserts server's `macIdentityPub` echoed/expected matches).
- Server verifies signature with stored Mac public key → marks socket authenticated for that `macInstallId`.

`UNPAIR` (`0x0003`) *(authenticated)*
- Request: none.
- Server removes calling `macInstallId` from `PairedDeviceStore`, replies `OK`, closes all active sockets for that `macInstallId` (including this one after writing response).

`PING` (`0x0004`)
- Request: `u64 nonce`.
- Response: `u64 nonce`, `u64 serverTimeMs`, `u64 totalBytes`, `u64 availBytes`. Allowed on authenticated sockets (and unauthenticated sockets respond with `AUTH` status — except pairing sockets must not be used as unauthenticated ping oracles; `PING` requires auth). Handled with high priority (bypasses worker semaphore).

`HELLO` (`0x0005`) *(authenticated)*
- Request: `string clientName`, `string clientVersion`, `u32 maxChunkSizeRequested`.
- Response: `u32 negotiatedMaxChunk` (`min(requested, serverMax=4 MiB)`), `u32 serverMaxConcurrent`, `string deviceName`, `string modelId`, `string androidRelease`, `u32 apiLevel`.

### 6.3 Filesystem Operations *(authenticated)*

`STATFS` (`0x0100`) — req: none. Resp: `u64 totalBytes`, `u64 availBytes`, `u32 blockSize` (`4096`), `u32 nameMax` (`255`).

`STAT` (`0x0101`) — req: `string path`. Resp: `EntryInfo`.

`READDIR` (`0x0102`)
- Req: `string path`, `u32 offsetIndex` (0-based index into name-sorted non-internal children; FUSE cookie = `index + 1`), `u32 maxCount` (`0` = server default `4096`).
- Resp: `u32 count`, `EntryInfo[count]`, `bool hasMore`, `u32 nextOffsetIndex` (`offsetIndex + count`).
- Server caches resolved child lists per directory for a short TTL (~2 s) and invalidates immediately on any mutation touching that directory so pagination pages are consistent.

`OPEN` (`0x0103`)
- Req: `string path`, `u32 openMode`, `u32 conflictPolicy`.
- Resp: `u64 handleId`, `EntryInfo info`, `string actualPath` (canonical relative path with leading `/` — may differ from request if `KEEP_BOTH` picked a new name).
- Read handles open SAF fd in mode `"r"`. Write handles create staging `.sat-write-<uuid>` in destination parent directory:
  - `TRUNCATE` or new file: empty stage, `logicalSize = 0`.
  - Update without truncate on existing file: stage is initialized by local phone-flash copy of original file (bounded 256 KiB buffer), `logicalSize` = original size (or `fstat` size).
  - Handle stores target `parentDocId`, `targetName`, `stagingDocId`, `stagingUri`, `fd`, `logicalSize`, `committed` state.

`READ` (`0x0104`)
- Req: `u64 handleId`, `u64 offset`, `u32 length` (`length` clamped by client to `negotiatedMaxChunk`).
- Resp: `u32 bytesRead`, then `bytesRead` **trailing raw bytes**. At EOF `bytesRead` may be `0`. `offset` is unsigned 64-bit (files > 4 GB and > 10 GB supported natively).

`WRITE` (`0x0105`)
- Req: `u64 handleId`, `u64 offset`, `u32 length`, then `length` **trailing raw bytes**.
- Resp: `u64 bytesWritten` (always equals requested `length` on `OK`; partial loop handled inside server via `Os.pwrite` loop; on failure returns error status and never pretends success).

`FLUSH` (`0x0106`)
- Req: `u64 handleId`, `bool fsync`.
- For write handles: `Os.ftruncate(fd, logicalSize)` + `Os.fsync(fd)`. Returns `OK` with updated `EntryInfo` (reflecting staged size). Because `fsync` errors (`ENOSPC`, `EIO`) are returned on `FLUSH` — which macFUSE 5.5.0 sends on file close — durability/space errors surface to the calling macOS process via `flush`/`close` even though FSKit `close` itself cannot return errors.

`RELEASE` (`0x0107`)
- Req: `u64 handleId`, `bool commit` (FUSE `release` passes `commit = true` unless an unrecoverable write error occurred; FUSE `release` after `flush` normally commits).
- Write handle with `commit = true` and `committed == false`: performs atomic swap into target (backup-swap for overwrite) and returns `EntryInfo info`, `string finalPath`. With `commit = false`: deletes staging file and returns `EntryInfo` + `finalPath` of original target. Handle always removed from open table and fd closed.

`CREATE` (`0x0108`)
- Req: `string path`, `bool isDir`, `u32 openMode` (for files, e.g. `WRITE|CREATE|TRUNCATE` plus `EXCLUSIVE` only if `O_EXCL`), `u32 conflictPolicy` (`0` fail, `1` replace, `3` keepBoth). If `isDir=false`, file is opened via staging `OPEN` (existing file succeeds unless `EXCLUSIVE` is set). Resp: `u64 handleId` (`0` for directories), `EntryInfo info`, `string actualPath`.

`UNLINK` (`0x0109`)
- Req: `string path`. Target must be a non-directory (`ISDIR` if dir). `UNLINK` on path never deletes directories. If a file is currently open in FUSE handles, macFUSE handles POSIX semantics or we unlink path immediately (SAF deletes path; already-open read `ParcelFileDescriptor` on Android remains valid until closed — real POSIX unlink semantics!). Resp: `OK`.

`MKDIR` (`0x010A`)
- Req: `string path`, `u32 conflictPolicy` (`0` fail → `EXIST` if exists; `3` keepBoth). Resp: `EntryInfo`, `string actualPath`.

`RMDIR` (`0x010B`)
- Req: `string path`. Fails `NOTEMPTY` if directory has any non-internal child; fails `BUSY` if root `/`. Resp: `OK`.

`RENAME` (`0x010C`)
- Req: `string oldPath`, `string newPath`, `u32 flags` (`1` = `OVERWRITE`, `2` = `NOREPLACE`, `4` = `RENAME_SWAP` unsupported → `NOTSUP`).
- Semantics:
  - `oldPath` must exist (`NOENT`); root `/` cannot be renamed (`BUSY`); `newPath` parent must exist and be dir (`NOENT` / `NOTDIR`).
  - Reject moving directory into itself or its own subtree (`newPath` starts with `oldPath + "/"`) → `INVAL`.
  - If `oldPath` and `newPath` canonical paths equal → `OK` no-op.
  - Target exists: if `NOREPLACE` or `!OVERWRITE` → `EXIST`. Else check POSIX type rules (file→dir = `ISDIR`, dir→file = `NOTDIR`, dir→non-empty dir = `NOTEMPTY`) then backup-swap atomically.
  - Same parent → `renameDocument`; different parent → `moveDocument` (with rename for filename change); fallback safe recursive copy+delete only if provider rejects `moveDocument`.
  - Updates server cached `targetPath` on any open handles pointing at moved paths.
  - Resp: `EntryInfo` (at `newPath`).

`SETATTR` (`0x010D`)
- Req: `string path`, `u32 mask` (protocol bits: `1` = SIZE, `2` = MTIME, `4` = ATIME, `8` = MODE, `16` = UIDGID — translated from libfuse `FUSE_SET_ATTR_*` in `CSATFuse`), `u64 size`, `i64 mtimeMs`, `u32 mode`, `u64 handleId` (`0` if no open handle).
- SIZE: `Os.ftruncate` on open writable handle fd (if provided & writable) or a newly opened `"rw"` fd → close. Updates `logicalSize` of any open handle for that path so subsequent `READ`s see truncated size.
- MODE / UIDGID / ATIME: accepted as no-op (`OK`) so macOS Finder attribute flags (`UF_ARCHIVE`, `UF_HIDDEN`), `chmod` and `chown` never fail copies.
- MTIME-only: Android `ExternalStorageProvider` ignores `last_modified` writes over SAF; mtime updates automatically on content writes/truncation. Returned `EntryInfo` carries the actual current mtime (documented limitation).
- Resp: `EntryInfo` (fresh `stat` of path).

`HASH` (`0x010E`)
- Req: `string path`.
- Resp: `u64 sizeBytes`, `bytes sha256` (32 bytes length-prefixed). Streamed with 1 MiB buffer — never loads whole file in RAM.

`ACCESS` (`0x010F`)
- Req: `string path`, `u32 mode` (POSIX `R_OK`=4, `W_OK`=2, `X_OK`=1 — checked against `isDir` and storage permission). If entry missing → `NOENT`. Resp: `OK`.

### 6.4 Resumable Verified Transfers (used by macOS Transfer Manager and recovery)

Upload state lives in `.sat-xfer-<key>.part` inside destination parent directory and a small JSON sidecar in app-private `filesDir/xfers/<key>.json`. `key` = lowercase hex `SHA-256(UTF8(destPath) ‖ UTF8("|") ‖ decimal(totalSize))` first 24 hex chars (12 bytes) — deterministic per destination+size so resume works after reconnects and Android restarts. `xferToken` on wire is this `key` string.

`XFER_START` (`0x0200`)
- Req: `string destPath`, `u64 totalSize`, `bytes expectedSha256` (32 bytes if non-empty; empty array `len=0` if hash unknown/skip verify), `u32 conflictPolicy` (`1` replace, `2` skip, `3` keepBoth).
- Server: computes `key`. Checks `.part` & sidecar:
  - If existing sidecar matches `(destPath, totalSize, expectedSha256)` and `.part` exists → opens `.part`, truncates to `min(actualSize, totalSize)` to drop any torn tail write, `resumeOffset` = resulting `.part` size.
  - Else if `destPath` already exists and `conflictPolicy == SKIP` → does **not** overwrite; returns status `CONFLICT` with `resumeOffset = 0` and `skipped = true` flag in response.
  - Else creates new empty `.sat-xfer-<key>.part`, writes sidecar, `resumeOffset = 0`.
- Resp: `u64 resumeOffset`, `string xferToken`, `string actualDestPath`, `bool skipped`. If `skipped == false` and `actualDestPath != destPath` (`KEEP_BOTH` chose a new name), server records `actualDestPath` in sidecar so later chunks/commits land at `actualDestPath` even if retry uses `KEEP_BOTH` (resume path first looks up sidecar by token).
  - Note: if client retries `XFER_START` with original `destPath` and `KEEP_BOTH` after partial progress, server checks token-keyed sidecar first by computing key from original request and reuses sidecar's `actualDestPath` — deterministic and idempotent.

`XFER_WRITE` (`0x0201`)
- Req: `string xferToken`, `u64 offset`, `u32 length`, then `length` trailing raw bytes.
- Server opens/caches `.part` handle by `xferToken` (sidecar validated — rejects unknown tokens with `NOENT`). Writes via `Os.pwrite` at `offset`. Every 8 MiB written or on explicit query, persists flushed offset to sidecar after `Os.fsync`. Resp: `u64 newOffset` (`offset + bytesWritten`). Client pipelines writes with offsets monotonically increasing; server rejects out-of-order `offset > currentWrittenOffset` (gap) with `INVAL` so resume offsets never skip unwritten holes silently (offsets `< currentWrittenOffset` equal to already-written data are idempotently allowed).

`XFER_COMMIT` (`0x0200 + 3` = `0x0203`? No — sequential explicit codes below)
Actual code: `XFER_COMMIT` (`0x0202`)
- Req: `string xferToken`.
- Server: `Os.fsync`, close handle, verify `.part` size == `totalSize` (`IO` if mismatch — client may resend missing tail), if `expectedSha256` non-empty compute streamed SHA-256 and require constant-time match (`IO` `"SHA-256 mismatch"` on failure — destination is NOT touched).
- Atomically renames/moves `.part` into `actualDestPath` (backup-swap if replacing). Deletes sidecar. Resp: `EntryInfo info`, `string finalPath`.

`XFER_ABORT` (`0x0203`)
- Req: `string xferToken`. Closes handle, deletes `.part` file and sidecar (idempotent — missing sidecar still returns `OK` after best-effort delete of `.part` by name). Resp: `OK`.

`XFER_QUERY` (`0x0204`)
- Req: `string destPath`, `u64 totalSize`, `bytes expectedSha256`. Computes `key` and checks sidecar/`.part` without creating anything. Resp: `u64 resumeOffset`, `string xferToken`, `bool hasPartial`.

## 7. Connection Lifecycle, Timeouts, and Reconnection

- Pool of `N` persistent TLS connections per mounted session (default `6`, configurable `2..16`). FUSE requests are load-balanced across pool sockets and pipelined up to 16 in-flight requests per socket (bounded window prevents unbounded RAM growth).
- Application heartbeat (`PING` every 5 seconds when idle, with per-request RPC timeout = `15 s` for metadata ops, `60 s` for `READ`/`WRITE` chunks to tolerate transient Wi-Fi stalls — and each `READ` chunk max 4 MiB so 60s allows down to ~70 KB/s before timing out).
- If socket errors/closes:
  - Client marks socket dead, fails in-flight requests on that socket with `DISCONNECTED` (FUSE returns `EIO` for active in-flight syscalls — never hangs forever, never returns corrupted partial data as success).
  - Background reconnect loop with exponential backoff (`1s, 2s, 4s, 8s, 15s, 30s` cap, ±20% jitter) rediscovering the phone via Bonjour `id` (survives phone IP changes, router restarts, Wi-Fi roam).
  - Uncommitted write handles on phone belonging to a dead connection are aborted (staging `.sat-write-*` deleted) after socket close grace period (3 seconds grace so brief `satfs` reconnect on the same mount does not discard handles? Simpler and safer: handles are bound to `handleId` globally on server with a 30-second orphan TTL when no owning socket references them — on socket loss, mark handles for deferred cleanup in 30s; if `satfs` reconnects within 30s it can still `RELEASE(commit=true)` open handles! Otherwise janitor deletes staging files after 30s and leaves user's original target untouched!). That gives interrupted FUSE write recovery AND zero corruption.
- Android tracks `lastActivityMs` per socket; closes unauthenticated sockets after 30s and authenticated sockets after 60s of complete silence (missed >12 pings).

## 8. Finder & macOS-specific Conventions

- `satfs` mounts via `libfuse3` with `-o backend=fskit,local,volname=<DeviceDisplayName>`.
- `.metadata_never_index` is created at the volume root on first mount (empty regular file via SAF `CREATE` with `KEEP_BOTH`? If it exists leave it; create only if missing with `FAIL` and ignore `EXIST` error) so Spotlight never indexes the network-backed volume.
- `.DS_Store` and `._*` AppleDouble files are normal files stored on the phone (scoped storage allows dotfiles except some OEM `MediaStore` behaviors — `DocumentsContract` on `ExternalStorageProvider` creates dotfiles cleanly via filesystem rename/create; tested on Galaxy A25). If a specific filesystem disallows dotfiles, document and emulate AppleDouble in xattr sidecars; our primary target stores them directly.
- Trash: `.Trashes` directory and per-user `.Trashes/<uid>` work as normal directories; moving items to Trash uses `RENAME` into `.Trashes/<uid>/...`.
