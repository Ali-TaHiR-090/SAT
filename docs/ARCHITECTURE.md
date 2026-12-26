# SAT — Architecture and Technology Selection (Phase 1 Research)

Date: 2026-12-26
Target reference hardware:
- **Mac**: MacBook Air, Apple M1 (`arm64`), macOS **27.3** (build `26C62`), Xcode **27.3**, Swift **6.4.4**.
- **Phone**: Samsung Galaxy A25 (`SM-A256E`, device codename `a25x`), **Android 17** (API **37**), **One UI 9.0** (`ro.build.version.oneui = 90000`), shared storage 225 GB total / 129 GB free, Wi-Fi 5 (`802.11ac`, 5 GHz, 433 Mbps link, RSSI ≈ −30 dBm, IP `192.168.1.6`).
- **Mac network**: IP `192.168.1.3` on the same `/24` subnet (`192.168.1.0/24`), ping RTT ≈ 5.8 ms, application firewall disabled. Tailscale and Proton VPN network extensions are installed on the Mac (local LAN traffic verified reachable).

---

## 1. Filesystem technology investigation

The brief's preferred investigation order was followed, testing APIs and entitlements against macOS 27.3 / Xcode 27.3 and current (late 2026) upstream issue trackers. The options are **not** interchangeable.

### 1.1 FSKit (Apple's native user-space filesystem framework, macOS 15.4+)

**What it is:** ExtensionKit app extension (`.appex`) implementing `FSUnaryFileSystem` + `UnaryFileSystemExtension`. Runs in user space, sandboxed, no kernel extension, SIP untouched. Mounts via `mount -t <FSShortName>`, Disk Arbitration (`diskutil mount`), or `FSClient.mountSingleVolume(resource:bundleID:options:)` (macOS 27.0+, needs `com.apple.developer.fskit.mount`).

**What we found on this machine:**
- `FSKit.framework` and Swift interfaces are present in MacOSX27.3.sdk (`FSUnaryFileSystem`, `FSVolume`, `FSItem`, `FSClient`, etc.).
- Extension point is `com.apple.fskit.fsmodule` (Apple's own `exfat`, `msdos`, `ftp` FSKit extensions live in `/System/Library/ExtensionKit/Extensions`).
- Runtime enablement is a per-user toggle in System Settings → General → Login Items & Extensions → File System Extensions. No Recovery Mode or Reduced Security is required.

**Blockers and limitations:**
1. **Paid Apple Developer Program required to load our own module.** `com.apple.developer.fskit.fsmodule` is a restricted capability. Apple's DTS confirmed on the developer forums (thread 860680, macOS 27) that a **free Personal Team** cannot get provisioning profiles with FSKit Module capability. This Mac's Xcode is signed into **Personal Team `DD38FDZ6KC`** (`isFreeProvisioningTeam = 1`). Ad-hoc/self-signed `.appex` bundles pass `codesign --verify` but `fskitd` rejects them at load time; bypassing that requires `amfi_get_out_of_my_way=1` boot-args (disabling AMFI), which is explicitly prohibited.
2. **Apple FSKit network-filesystem maturity (macOS 26 / 27).** Reproduced upstream issues as of November–December 2026 (macFUSE #1188, #1196, #1222, #1231):
   - FSKit caches the last-reported file size and pads short reads up to the cached size rather than treating a short read as EOF (data-integrity hazard if a file shrinks externally).
   - Zero-length `FUSE_READ` replies could be reported as full-length reads without writing caller buffers (issue #1196).
   - FSKit does not expose a per-file `fsync` callback, and on macOS 27 its `close` callback cannot return errors to `close(2)` (macFUSE 5.5.0 release notes).
   - Apple DTS stated on the FSKit forum (thread 842736) that FSKit is not currently in a place where it can properly support a network file system without careful mitigation.
   - Heavy-write stalls / `FSYNCDIR` storms in macFUSE 5.5.0 on macOS 27.3 (#1246, #1247, reported Dec 2026) and failed `pwrite` byte residue (#1248) are tracked upstream.

**Verdict:** Best long-term native primitive on paper, **blocked for us today** by paid-ADP provisioning and subject to FSKit network-FS caveats. Revisited cleanly because our FS layer is modular — an `FSUnaryFileSystem` adapter can be added later without touching networking or the transfer engine.

### 1.2 macFUSE

**Backends:**
- **Kernel extension (VFS) backend:** Full FUSE feature set and best raw performance, but on Apple Silicon requires booting into Recovery, selecting **Reduced Security** and allowing third-party kernel extensions, plus a kext approval and reboot. **Rejected** — prompt and project rules forbid weakening security or SIP.
- **macFUSE 5.5.0 FSKit backend (`-o backend=fskit`):** Runs **entirely in user space** through macFUSE's own Apple-signed FSKit module (`io.macfuse.app.fsmodule.macfuse` and `io.macfuse.app.fsmodule.macfuse-local` — already carrying Apple's paid-team FSKit entitlement inside macFUSE 5.5.0's signed installer!). Our code does **not** need the restricted FSKit entitlement because it links `libfuse3` (`libfuse3.dylib` universal arm64/x86_64/arm64e) as a normal user-space FUSE server. macFUSE 5.5.0 explicitly supports unsigned FUSE server binaries (fixed Intel crash for unsigned FS binaries, #1205).
  - `-o local` with FSKit: supported since macFUSE 5.1 (macOS 15.4+); macFUSE 5.5.0 release notes: *"Fix Disk Arbitration integration for volumes mounted with the `local` option so they appear as local volumes in Finder and can be unmounted through Finder."*
  - `-o volname=<name>`: supported since 5.1.
  - `-o daemon_timeout` and improved request cancellation / `FUSE_INTERRUPT` handling added in 5.5.0.

**Live smoke test performed on this Mac (2026-12-26):**
- Downloaded official `macfuse-5.5.0.dmg` from `macfuse/macfuse` GitHub releases; verified SHA-256 `92c21ef2db4199bcf5bddc8e6efb57b23ecb9715f74ab38cba2c77ab226d3830` matches the official `.sha256` file.
- User installed via macOS GUI Installer and enabled both macFUSE File System Extensions (`enabledModules.plist` contains `io.macfuse.app.fsmodule.macfuse` and `io.macfuse.app.fsmodule.macfuse-local`).
- Compiled a minimal C `libfuse3` program and mounted with `-o backend=fskit,local,volname=SATSmoke` to `/Volumes/SAT Smoke Test` **as non-root user `foen`**.
- Result: `mount` reported `/dev/disk4s1 on /Volumes/SAT Smoke Test (macfuse, local, nodev, nosuid, noowners, noatime, fskit, mounted by foen)`. `ls` and `cat` worked through the volume. Non-root `umount "/Volumes/SAT Smoke Test"` returned 0, removed the mount table entry, and `fskitd` removed `/Volumes/SAT Smoke Test` cleanly with zero leftover directories in `/Volumes`.
- `diskutil unmount` did not unmount while the daemon held the mount; `umount` (and clean FUSE loop exit) is the reliable programmatic unmount path.

**Verdict: Selected.** Gives a real volume in `/Volumes/<Device Name>` (visible in Finder under Locations with `local`), full POSIX-like operation set (random-access `pread`/`pwrite`, create, unlink, mkdir, rmdir, rename, truncate, statfs), zero kext, SIP enabled, free Personal Team compatibility, and **our own code sits on the data path**.

### 1.3 Apple File Provider API

- Appears in Finder sidebar under a provider location (like iCloud Drive), not as a real mounted volume (`/Volumes/...` device).
- Replicated File Provider (`NSFileProviderReplicatedExtension`) materializes items into local on-disk storage; non-replicated (`NSFileProviderExtension`) is legacy/deprecated for new designs and has weaker on-demand semantics.
- Finder semantics differ from an external drive: open-in-place, arbitrary random writes, mmap and streaming tools are mediated by File Provider materialization and `NSFileCoordinator`, and POSIX tools often don't treat it like a normal drive.
- Non-replicated File Provider signing/loading behavior on macOS 27 with a Personal Team is unverified (FileProvider Testing Mode entitlement is also paid-only, though standard File Provider extensions with App Groups can use free teams).

**Verdict: Rejected as primary.** The product vision explicitly calls for an external-SSD-like mounted volume, not a cloud-sync folder.

### 1.4 Native network filesystems — SMB and NFS

- **SMB (`/sbin/mount_smbfs`, NetFS `NetFSMountURLSync`):**
  - Built into macOS; `soft` mount option exists. Non-root Android cannot bind TCP 445; macOS `smbfs` support for non-standard ports via URL is unreliable. Implementing a complete SMB2/3 server (durable handles, locks, oplocks/leases, NTFS streams, reparse points, durable write semantics) on Android is a large project in itself.
  - Even with a solid SMB server, **macOS's kernel SMB client moves the bytes**: our app cannot provide true per-byte progress, user-initiated cancel/resume, or SHA-256 verification of Finder drag-and-drop copies. Write durability relies on SMB `FLUSH`/close over TCP; ungraceful disconnects on non-`soft` mounts can stall Finder.
- **NFS (`/sbin/mount_nfs`, NetFS):**
  - Built into macOS; `mount_nfs` supports explicit `port=` and `mountport=` so an Android server on unprivileged high TCP ports works without root. Supports `soft`, `timeo`, `retrans`, `intr` (soft-timeout fail-fast — Finder never hangs indefinitely on network loss), and kernel attribute TTL caching (`acregmin`, `acregmax`, `acdirmin`, `acdirmax`).
  - NFSv3 `READDIRPLUS` is efficient; `COMMIT` gives write durability boundaries.
  - Same fundamental data-path limitation as SMB: kernel client moves bytes, so our Transfer Management UI cannot show exact byte progress or perform cancel/resume/SHA-256 on Finder copies.
  - NFSv4 adds state (leases, stateids) and server reboot recovery complexity.

**Verdict:** Not chosen as primary because the data-path bypass breaks core Section 8/9 requirements. **Retained as an architectural fallback option** because our transport and storage layers are modular (an NFS server frontend can sit on the same Android `StorageEngine` interface without changing `SafStorage`).

### 1.5 WebDAV, SFTP/SSHFS, custom kernel extensions

- **WebDAV (`/sbin/mount_webdav`):** Finder's WebDAV volume support is notorious for `.DS_Store` churn, slow directory listings, partial PUT/byte-range limitations (`Range` header support varies and macOS WebDAV writes whole files on close via PUT), HTTP keep-alive lockups, and poor multi-GB transfer behavior. Prompt specifically warns that running a WebDAV server does not guarantee a high-quality native Finder experience. **Rejected.**
- **SFTP / SSHFS over macFUSE:** Running an SSH server on Android is awkward (Android cannot use OpenSSH easily without heavy native packaging; pure-Kotlin SSH servers like Apache MINA SSHD add large dependencies and key management complexity), requires password/key entry into sshfs arguments, and still sits on FUSE on macOS. Our direct custom binary protocol over TLS 1.3 + FUSE is faster, simpler, uses Bonjour with zero credentials typed, and gives native resumable transfer control. **Rejected.**
- **Custom kernel extension / SIP bypass / AMFI bypass:** **Rejected unconditionally.**

---

## 2. Selected architecture summary

```
┌──────────────────────────── macOS (Apple Silicon, macOS 15.4+ / tested on 27.3) ───────────────────────────┐
│ Finder / Quick Look / POSIX apps                                                                          │
│        │ VFS + Disk Arbitration                                                                          │
│ macFUSE 5.5.0 FSModule (.appex, Apple-signed by macFUSE; FSKit backend, user-space, no kext)               │
│        ▲ local FUSE channel (libfuse3, -o backend=fskit,local,volname=<DeviceName>)                        │
│ satfs helper process (in SAT.app/Contents/Helpers/satfs; spawned/supervised by SAT.app)                    │
│   ├── FUSE bridge (CSATFuse C shim → Swift)                                                                │
│   ├── Inode/path map + TTL metadata & directory cache + read-ahead buffer cache (bounded RAM)              │
│   ├── FUSE write coordinator (stage via server OPEN, stream WRITE chunks, FLUSH fsync, RELEASE commit)     │
│   ├── Transfer Activity tracker (byte progress, speed, ETA streamed to UI)                                 │
│   └── SAT Client Core: Bonjour discovery (NWBrowser), NWConnection TLS 1.3 + cert SHA-256 pinning,        │
│        Ed25519 mutual auth, multiplexed pipelined RPC over connection pool (default 6 sockets)             │
│                                                                                                           │
│ SAT.app (SwiftUI + MenuBarExtra)                                                                          │
│   ├── Device discovery, pairing sheet (6-digit SAS verification), paired devices & revocation             │
│   ├── Mount/unmount lifecycle, orphan prevention, sleep/wake & NWPathMonitor network recovery             │
│   ├── Transfer Management window (verified resumable transfers via XFER_* + drag-and-drop inbox)           │
│   └── Keychain (Ed25519 private key, pinned device keys), SMAppService login item, UNUserNotificationCenter│
└───────────────────────────────────────────────────┬───────────────────────────────────────────────────────┘
                                                    │ Wi-Fi TCP (TLS 1.3 + Ed25519 auth), mDNS _sat._tcp
                                                    ▼
┌──────────────────────── Android 17 / One UI 9 (Galaxy A25 SM-A256E) ───────────────────────────────────────┐
│ SatForegroundService (`specialUse` FGS — no 6h dataSync timeout; WifiLock + partial WakeLock)              │
│   ├── NsdManager advertisement (_sat._tcp with TXT id, model, fp) + MulticastLock                          │
│   ├── SatServer (SSLServerSocket TLS 1.3, bounded per-connection coroutine semaphore, pipelined framing)   │
│   ├── PairingCoordinator (6-digit SAS ECDH X25519 + HMAC proof + explicit Allow tap; pairing time window)  │
│   ├── PairedDeviceStore & IdentityManager (Ed25519, Keystore AES-256-GCM encrypted files)                  │
│   └── StorageEngine (SAF DocumentsContract batch queries, ParcelFileDescriptor Os.pread/Os.pwrite,         │
│        staged atomic write commits, backup-swap rename, resumable XFER with SHA-256 verification)          │
└───────────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

### Why this architecture wins over the alternatives

1. **True external-drive Finder experience without weakening macOS security:** real `/Volumes/<DeviceName>` volume via Disk Arbitration (`local`), visible in Finder Locations and unmountable from Finder, no kext, no Recovery Mode, SIP fully enabled.
2. **Meets Section 8/9 transfer requirements that kernel-mounted NFS/SMB cannot:** every byte of Finder I/O passes through our `satfs` engine and our protocol, so we implement streaming, configurable chunks, bounded memory, pipelining, resumable verified transfers, cancellation, and SHA-256 integrity.
3. **Free Personal Team compatible:** macFUSE's signed FSKit extension carries Apple's entitlement; no $99/yr developer membership required for local testing or user installs.
4. **Security without custom crypto:** TLS 1.3 (Apple BoringSSL on macOS, Conscrypt on Android) for transport encryption, plus Ed25519 challenge-response mutual authentication and pinned server certificates. Pairing uses X25519 ECDH with a 6-digit Short Authentication String (numeric comparison on both screens) + HMAC key-confirmation proof + explicit Allow tap on Android. Unknown devices are never trusted automatically.
5. **Data safety by construction:**
   - FUSE writes go to server-side staging files (`.sat-write-<uuid>`), never in-place over an existing destination. `FLUSH` truncates to logical size and runs `fsync` (surfacing `ENOSPC`/`EIO` via `FUSE_FLUSH` on close, bypassing FSKit's inability to report `close` errors). `RELEASE` commits via atomic backup-swap rename in the same directory. Uncommitted stages from dropped connections are discarded after a grace period, leaving user files untouched.
   - Resumable manager transfers write `.sat-xfer-<key>.part` with persistent sidecars, verify size and SHA-256, then atomically rename into place. Interrupted copies never leave a corrupt-looking destination file.
6. **Scoped storage respected:** uses Storage Access Framework (`ACTION_OPEN_DOCUMENT_TREE` for shared storage root `primary:`) with persistable URI permissions and batched `DocumentsContract` child queries. No root, no `MANAGE_EXTERNAL_STORAGE` required, no Android security bypass. Random access is done on real SAF `ParcelFileDescriptor` file descriptors via `android.system.Os.pread`/`pwrite`.

### Key design mitigations for FSKit network-FS quirks

- **Short-read / stale-size protection:** every `OPEN` returns authoritative `fstat` size; `getattr` refreshes via a short TTL cache (default 2 s, configurable, `0` disables); writes/truncates immediately update local cached sizes; staged writes publish new size only after commit. Within a handle's lifetime `satfs` tracks known logical size and never lies to FSKit about file length.
- **No `fsync`/`close` data loss:** all write durability work (`ftruncate` + `fsync`) happens in `FLUSH`, which macFUSE 5.5.0 sends on close and which returns errors to the caller. `RELEASE` only performs same-directory metadata rename.
- **Bounded I/O concurrency and no `FSYNCDIR` storms:** `fsyncdir` is a cheap `OK` (our writes already fsync staged files on `FLUSH`); `readdir` uses offset cookies backed by cached sorted listings so concurrent or repeated directory enumerations never restart from entry 0 or wedge.
- **Fail-fast on dead links:** RPC timeouts (15 s metadata, 60 s chunk I/O, 5 s heartbeat) and socket `unmount` on clean exit; SAT.app unmounts volumes via `unmount(2)`/`umount` on network loss grace expiry or explicit disconnect so the volume never becomes an inaccessible stale entry in Finder.

## 3. Minimum supported versions

- **macOS:** 15.4 minimum when using macFUSE's FSKit backend (`backend=fskit` requires FSKit, introduced in macOS 15.4; non-local/local refinements require 15.4+ / 26+ for non-local — we use `local` which works on 15.4+ and is fully Disk-Arbitration integrated on 5.5.0). Primary target: macOS 26/27 on Apple Silicon. Intel Macs are supported by macFUSE universal binaries, though we only test and claim Apple Silicon.
- **Android:** minimum SDK **26** (Android 8.0) declared for API compatibility of core SAF/Keystore/TLS APIs — but `ACTION_OPEN_DOCUMENT_TREE` persistable root and modern TLS 1.3/Ed25519 behavior are best on Android 11+ (API 30+). Recommended minimum: **Android 11 (API 30)**; primary tested target: **Android 17 (API 37), One UI 9.0**. (We will set `minSdk 26` and gate newer APIs with `Build.VERSION.SDK_INT` checks, documenting tested range honestly.)

## 4. Installation requirements

1. **macFUSE 5.5.0** (official `.dmg`/`.pkg` from macfuse.io or GitHub releases, SHA-256 verified). Admin password once for Installer.app.
2. Enable **macFUSE** and **macFUSE (local)** in System Settings → General → Login Items & Extensions → File System Extensions (toggle once; on macOS 27.2+/27.3 no reboot was needed — verified live on 27.3).
3. **SAT Android APK** installed on phone. Grant Storage Access Framework access to internal shared storage root via system folder picker, and exempt SAT from battery optimization (One UI: Battery → Unrestricted) for reliable background serving.
4. Pair once via 6-digit code confirmation. After that SAT remembers, discovers via Bonjour, authenticates automatically with Ed25519, and optionally auto-mounts.
