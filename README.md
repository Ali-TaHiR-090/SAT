# SAT — Simple As That

**Mount your Android phone's storage as a native wireless drive in macOS Finder.** No IP addresses, no browser file manager, no USB cable, no kernel extensions, no lowering macOS security settings.

![Platform](https://img.shields.io/badge/macOS-15.4%2B%20(Apple%20Silicon)-blue) ![Android](https://img.shields.io/badge/Android-11%2B%20(Tested%20on%20Android%2017)-green) ![License](https://img.shields.io/badge/license-MIT-lightgrey)

---

## What SAT Does

SAT pairs two small apps — a native **macOS** app and an **Android** companion app — so that your Android phone appears as a real volume in **Finder → Locations** (for example, **`Samsung Galaxy A25`** mounted at `/Volumes/Samsung Galaxy A25`).

Once paired, you can:
- Browse your phone's folders directly in Finder
- Drag and drop files both ways (Mac ↔ Android)
- Open files directly (Preview, Quick Look, video players, documents)
- Create folders, rename, move, and delete files and folders
- Leave SAT in the menu bar; optionally auto-mount trusted phones when they appear on your home Wi-Fi

Under the hood:
- Discovery is automatic via **mDNS/Bonjour** (`_sat._tcp`).
- Communication is **TLS 1.3 encrypted** with **pinned phone certificate fingerprints** and **Ed25519 mutual challenge-response authentication**.
- Pairing requires matching a **6-digit Short Authentication String (SAS)** (X25519 ECDH) on **both screens** plus tapping **Allow** on Android. Unknown devices on the network are never trusted.
- Filesystem mounting uses **macFUSE 5.5+'s user-space FSKit backend** (`-o backend=fskit,local`). **SIP stays on, no kernel extension is loaded, and Reduced Security is never needed.**
- File writes to existing files go through **staging files + `fsync` + atomic `rename(2)` commit** so interrupted writes never corrupt or half-overwrite your existing phone files.
- SAT includes a verified **resumable Transfer Manager** (SHA-256 verification, conflict policies `Replace` / `Skip` / `Keep Both`, cancel/retry, automatic retry after network drops) plus live byte-level progress for FUSE I/O.

---

## Reference Hardware Tested

| Component | Tested Hardware / Version |
|---|---|
| Mac | Apple MacBook Air M1 (`arm64`), macOS 27.3 (`26C62`), Xcode 27.3 |
| Android phone | Samsung Galaxy A25 (`SM-A256E`), Android 17 (API 37), One UI 9.0 |
| Filesystem bridge | macFUSE 5.5.0 (FSKit backend, `libfuse3`) |

Prioritizes Apple Silicon and modern Android (scoped storage). Other modern Android phones and Apple Silicon Macs are expected to work; please report hardware specifics when filing issues.

---

## Screenshots

| macOS app (mounted & paired) | Finder volume window |
|---|---|
| ![SAT macOS app mounted](docs/images/sat_macos_app.png) | ![Finder showing Samsung Galaxy A25](docs/images/finder_mounted_volume.png) |

| Android companion (release APK, serving) | Secure SAS pairing on Android |
|---|---|
| ![Android SAT companion app running](docs/images/android_companion_app.png) | ![6-digit SAS pairing card on Android](docs/images/pairing_sas_android.png) |

![Quick Look on mounted volume](docs/images/finder_quicklook.png)

---

## Download Latest Release (v0.2.2)

- macOS Apple Silicon DMG (**v0.2.2**): [SAT-0.2.2-macOS-arm64.dmg](https://github.com/Ali-TaHiR-090/SAT/releases/download/v0.2.2/SAT-0.2.2-macOS-arm64.dmg)
- Android signed release APK (**unchanged from v0.2.0**): [SAT-0.2.0-android.apk](https://github.com/Ali-TaHiR-090/SAT/releases/download/v0.2.2/SAT-0.2.0-android.apk)
- Checksums: `SHA256SUMS.txt` on the [Release page](https://github.com/Ali-TaHiR-090/SAT/releases/tag/v0.2.2)

**Clean mount lifecycle (v0.2.2, Mac)**: fixes the occasional macFUSE *"Unexpected Error — An unexpected error occurred while mounting the macFUSE volume"* popup by letting macFUSE's own FSKit mount service handle clean unmounts (no more raw `unmount(2)` races), cleaning up `/Volumes` mount folders automatically, preventing overlapping auto-mount retries, and tolerating brief Wi-Fi/Bonjour hiccups (5 min grace instead of 90 s). Close-to-background from v0.2.1 is unchanged: closing the window keeps SAT running mounted with the Dock icon hidden.


### New in v0.2.0
- **Clean menu bar option (Mac)**: **Settings → Menu Bar → Show SAT icon in menu bar** (or right in the menu bar dropdown) removes the small SAT icon from your menu bar. Reopen SAT anytime via its **Dock icon**. SAT keeps running and mounting in the background.
- **Background without notification clutter (Android)**: notification mode selector with **Enabled (Always)**, **Only during transfers (default)**, and **Disabled (Never)**. In **Only during transfers**, no notification sits in your shade while idle — when a file transfer runs, a notification appears with a **progress bar and live speed** (`27% · 21.3 MB/s`) and hides again when finished.
- **SAT-branded notification icon**: notifications and the tiny status bar icon now show SAT's **drive logo** (not Android's generic upload arrow).
- Signing honesty: APK signed with SAT release keystore (`apksigner` v2 verified). DMG app signed **Apple Development** (not notarized — see Gatekeeper steps below).

---

## Measured Benchmarks & Physical Hardware Verification

All figures below are **measured on physical hardware** (`satbench` native binary) over Wi-Fi — nothing simulated or estimated.

- **Link & environment**: 5 GHz 802.11ac (`5745 MHz`), negotiated link `433 Mbps`, RSSI `−28 dBm`, phone IP `192.168.1.6`, ICMP ping RTT `min 5.20 / avg 6.14 / max 8.08 ms` (0% loss).
- **Mount**: `-o backend=fskit,local` → mount table `macfuse, local, ... fskit` (`/dev/disk4s1` on `/Volumes/Samsung Galaxy A25`).
- **Cache-bypass & integrity**: `F_NOCACHE` set on benchmark read and write fds (prevents page-cache illusion); every file's full streamed SHA-256 on write compared to full read-back SHA-256 (`sha256_verified_full_stream == true` for every size below).
- **Full JSON + verbatim stdout**: [`benchmarks/results/`](benchmarks/results/) (`benchmark_summary.json`, `bench_1gb_and_1k.json`, `bench_full_run_stdout.txt`, `benchmark_conditions.json`).

| Workload | Write | Read (with SHA-256) | Avg `open`+`close` (20×) | Full-stream SHA-256 |
|---|---|---|---|---|
| 1 KB | 0.11 s (latency-bound) | 0.03 s | 20.65 ms | PASS |
| 1 MB | 4.39 MB/s | 10.43 MB/s | 21.65 ms | PASS |
| 100 MB | **17.02 MB/s** | **22.15 MB/s** | 19.89 ms | PASS |
| 1 GB | **17.34 MB/s** | **18.88 MB/s** | 24.55 ms | PASS |
| 5 GB (>4 GiB) | **14.13 MB/s** (362.34 s) | **18.62 MB/s** (275.00 s) | 35.67 ms | PASS |

*Provenance on 5 GB*: measured on an earlier full-ladder run immediately prior (`benchmarks/results/bench_full_run_stdout.txt` verbatim); the subsequent 15s metadata-cache change affects small metadata lookups, not sequential 4 MiB streaming. Together with 1 GB from the final run, this proves 64-bit offsets beyond 4 GiB with byte-exact SHA-256.

**Small-file workload (1,000 files × 1 KB, final run)**:
- Create+write: **6.3 files/s**, **0 errors** (bound by per-file Android flash commit durability, not Wi-Fi bandwidth).
- Cold directory listing: **694.5 ms**; warm repeat listing: **296.3 ms**; average small-file open+read: **44.47 ms**; bulk delete of 1,000 files: **48.98 s**.
- Metadata optimization found by benchmarking: `FUSE_FILL_DIR_PLUS` + serving FSKit `access()` from cached `EntryInfo` + coherent 15s metadata TTLs reduced cold 1,000-entry listing from **14,844 ms → 694.5 ms (~21×)** and warm listing from **13,302 ms → 296.3 ms (~45×)**.

**Comparison to direct network baseline (no FUSE)**:
- Direct SAT protocol RPC (`direct-bench`, 100 MB, single socket, 2 MiB chunks): write **19.49 MB/s**, read **20.88 MB/s**. Mounted FSKit read (22.15 MB/s on 100 MB with 6-socket pool) is on par with raw single-socket RPC, while write (17.02–17.34 MB/s) is ~11% below single-socket direct due to FUSE/FSKit write-commit round trips.

**Battery & thermals**: phone unplugged on battery; level went from **36% → 35%** during the final 6m07s 1 GB + 1,000-file run, and from **58% → 35%** across ~2 hours of continuous multi-GB Wi-Fi benchmark/UI testing. Peak observed phone battery temperature **33.3 °C**. Test client process RSS on Mac stayed ~3.9 → 5.4 MB (4 MiB streaming buffers).

### Workload scope requested during testing
- **10 GB**: skipped at user's explicit request to save time — 5 GB had already completed with SHA-256 PASS. `satbench` still supports `--max-gib 10`.
- **Small-file count**: shortened from 10,000 to **1,000 default** at user's request after observing creation rate. `--small-files 10000` runs the full 10,000 workload.

### Verified on physical Galaxy A25 + M1 Mac
- 16/16 Android JVM unit tests, 5/5 Android instrumented tests on device, 7/7 macOS XCTest unit tests.
- `satbench fs-test` **11/11 pass** — including after Wi-Fi recovery and on the final **Release DMG `SAT.app` + signed Release APK** stack.
- Transfer Manager suite **7/7 pass against signed Release APK**: concurrent uploads, progress/speed/ETA, phone-side SHA-256 equality, `Skip` non-overwrite, `Keep Both` rename, mid-transfer cancel with zero partial destination file, verified downloads ([result JSON](benchmarks/results/transfer_manager_release_e2e.json)).
- Real Finder operations verified over Wi-Fi: volume in **Locations** sidebar, drag-and-drop both directions, Quick Look, New Folder (menu & keyboard), Rename, Move to Trash (`.Trashes/501`), overwrite conflict dialogs (`Keep Both` and `Replace` verified on phone), **Finder File → Eject** clean unmount.
- **Reliability & security tests**:
  - Phone **screen off / Dozing**: 8 MB read from mount completed in **0.84 s** with SHA-256 match; foreground service stayed alive.
  - Phone **Wi-Fi toggled off for 20 s** (`21:46:55`–`21:47:15` phone-local log): cached `ls` returned instantly during outage; after Wi-Fi returned at `t=25.7 s`, first uncached `ls` failed fast with `EIO` and mount **recovered automatically on the same mount by `t=29.0 s` (3.3 s after link return, no remount needed)**; `fs-test` 11/11 pass afterwards.
  - Android app **force-stop + relaunch**: Mac mounted again **without re-pairing** (`fs-test` 11/11 pass).
  - Mac app **full quit & plain relaunch** (no test flags): remembered pairing used; `Connect & Mount` mounted in <3 s without re-pairing.
  - **Revocation on phone**: toast confirmed removal; live I/O on already-mounted volume **immediately failed** (`SatServer` re-checks `paired.findByInstallId` on every RPC); clean unmount worked; remount attempt rejected with explicit banner `"Mount failed: This Mac is not paired with this phone (or was revoked)"`. Clean re-pair with real SAS `302027` verified on both screens then succeeded.
  - Clean `SIGTERM` / Quit / Finder Eject leave `/Volumes` containing only `Macintosh HD` (no orphaned mounts).

**Not run / not claimed** (honest scope): Android emulator tests (physical hardware used throughout); 10 GB and 10,000-file full runs (skipped/shortened per user request); Mac sleep/wake end-to-end recovery (code implements sleep/wake pool reconnect, but non-root scheduled wake requires privileges and remaining UI/interruption tests were skipped at user's request); Developer ID notarization (free-team Apple Development signing only).

## Quick Start (End Users)

### 1. Install macFUSE 5.5.0 on your Mac (one time)

SAT uses macFUSE's **user-space FSKit backend** (not its legacy kernel extension):

1. Download macFUSE 5.5.0 (or newer) from [macfuse.io](https://macfuse.io) / [GitHub releases](https://github.com/macfuse/macfuse/releases).
2. Run its `.pkg` installer with default settings (admin password prompt).
   - You do **not** need to boot into Recovery Mode or allow kernel extensions. Homebrew cask caveats mentioning kexts refer to the optional kernel backend, not the FSKit backend.
3. Open **System Settings → General → Login Items & Extensions → Extensions → By Category → File System Extensions** and turn **ON** both:
   - `macFUSE`
   - `macFUSE (local)` (required for volumes to appear as local volumes in Finder and unmount from Finder).

> SIP remains enabled and security settings remain Full Security throughout.

### 2. Install the SAT Android app

1. Download **`SAT-<version>-android.apk`** from [GitHub Releases](https://github.com/Ali-TaHiR-090/SAT/releases).
2. Install it on your Android phone (allow install from your browser/file manager if prompted by Android).
3. Open **SAT** on your phone:
   - For **Full Shared Storage** (recommended — one unified root containing `DCIM`, `Download`, `Documents`, `Movies`, etc.):
     Tap **Enable Full Storage (All Files Access)** → Android's official **All files access** Settings page opens → turn **Allow permission** ON → go back to SAT.
   - Or choose **Scoped Storage (SAF)**: tap **Add Folder to Share (SAF Picker)** and select individual folders such as `DCIM`, `Pictures`, `Movies`, `Music` (Android's scoped-storage policy blocks picking the root of internal storage directly).
   - Tap **Start Wireless Server** (or it starts automatically after folder grant).
4. For reliable background transfers on **Samsung One UI**: in SAT tap **Open App Battery Settings** → **Battery → Unrestricted** (see [docs/SAMSUNG.md](docs/SAMSUNG.md)).

### 3. Install SAT on your Mac

1. Download **`SAT-<version>-macOS-arm64.dmg`** from [GitHub Releases](https://github.com/Ali-TaHiR-090/SAT/releases).
2. Open the DMG and drag **`SAT.app`** to **Applications**.
3. **First launch (Gatekeeper):**
   - Releases built by the project are signed with **Apple Development** (free developer team certificate), not notarized with a paid Apple Developer ID. macOS will show *"Apple cannot check it for malicious software"* or *"cannot be opened because the developer cannot be verified"* on first double-click.
   - Open **System Settings → Privacy & Security**, scroll down to **Security**, and click **Open Anyway** next to SAT — or **right-click `SAT.app` → Open → Open**.
   - We never claim notarization unless notarized with Developer ID credentials; see [Known Limitations](docs/LIMITATIONS.md).
4. When macOS asks **"SAT would like to find and connect to devices on your local network"**, click **Allow** (needed for Bonjour discovery and Wi-Fi TCP connections).

### 4. Pair and Mount

1. Open **SAT** on your Mac (and SAT on your Android phone for the first pairing so you see the code and Allow button).
2. Under **Nearby Android Devices**, click **Pair…** next to your phone (e.g. `Samsung Galaxy A25`).
3. Both screens display the **same 6-digit verification code**. Confirm they match.
4. Click **Codes Match — Continue** on Mac, then tap **Allow & Pair** on Android.
5. SAT mounts your phone immediately in Finder (`/Volumes/Samsung Galaxy A25`) and opens a Finder window. Your Mac remembers this phone from now on — **no re-pairing needed**.

To make it mount automatically whenever both are on the same Wi-Fi:
- In SAT on Mac enable **Automatically mount trusted paired devices** (and optionally **Mount at login**).

---

## Building from Source

### Prerequisites

- **macOS (Apple Silicon)**: macOS 15.4+, Xcode 16.3+ (developed with Xcode 27.3), `xcodegen`, macFUSE 5.5.0 installed (for `libfuse3` headers and library).
- **Android**: JDK 21 (Temurin/Corretto/OpenJDK), Android SDK `platforms;android-36` and `build-tools;36.0.0`, `adb` (for development/debug only — never used for file transfer).
- **GitHub CLI** `gh` (only if publishing releases).

### macOS

```bash
brew install xcodegen
# If building inside a nested sandbox that blocks Swift macro plugin sandbox-exec:
# export EXTRA_SWIFT_FLAGS="-disable-sandbox"
scripts/build-macos.sh
scripts/package-dmg.sh "" "" 0.1.0
```

To sign with a specific Apple Development team:
```bash
SAT_DEVELOPMENT_TEAM=XXXXXXXXXX scripts/build-macos.sh
```

Run macOS unit tests:
```bash
cd macos
xcodegen generate
xcodebuild -project SAT.xcodeproj -scheme SATTests test CODE_SIGNING_ALLOWED=NO
```

### Android

```bash
cd android
echo "sdk.dir=$HOME/Library/Android/sdk" > local.properties
./gradlew testDebugUnitTest assembleDebug        # debug APK
./gradlew assembleRelease                        # release APK (uses keystore.properties / env if present)
```

Release APK signing (never commit keystores or passwords): set `android/keystore.properties` (gitignored) with `storeFile`, `storePassword`, `keyAlias`, `keyPassword`, or pass environment variables `SAT_KEYSTORE_PATH`, `SAT_KEYSTORE_PASSWORD`, `SAT_KEY_ALIAS`, `SAT_KEY_PASSWORD`.

Run Android instrumented tests on a connected phone (note: **`am instrument` stops the running app process when it finishes**, so run tests *before* starting the server):
```bash
./gradlew assembleDebugAndroidTest
adb install -r app/build/outputs/apk/debug/app-debug.apk
adb install -r app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
adb shell am instrument -w app.sat.android.debug.test/androidx.test.runner.AndroidJUnitRunner
```

### Benchmarks and Native FS Verification

Build `satbench` and run against a mounted volume:
```bash
cd macos
xcodegen generate
xcodebuild -project SAT.xcodeproj -scheme satbench -configuration Release build CODE_SIGNING_ALLOWED=NO
# Find built binary in DerivedData Build/Products/Release/satbench
satbench fs-test "/Volumes/Samsung Galaxy A25"
satbench bench "/Volumes/Samsung Galaxy A25" --max-gib 5 --small-files 1000 --out ../benchmarks/results/bench.json
```

`fs-test` and `bench` only read/write inside `<mountpoint>/SAT_Test` and `<mountpoint>/SAT_Bench_<timestamp>` and clean up after themselves; `satbench` exits non-zero if any integrity or small-file check fails (`all_ok` in JSON).

---

## Repository Layout

```text
android/            Kotlin Android app (SAF + All-files POSIX storage backends, TLS 1.3 server, mDNS, UI)
macos/              SwiftUI macOS app, menu bar app, satfs FUSE daemon, C libfuse3 bridge, Transfer Manager, tests, benchmark tool
shared/protocol/    Wire protocol v1 specification and cross-platform test vectors (JSON)
scripts/            Reproducible build and DMG packaging scripts
benchmarks/         Benchmark harness and measured result JSON files
docs/               Architecture ADR, security, One UI guide, troubleshooting, limitations, development log
.github/workflows/  Android and macOS CI and release pipelines
```

## Documentation

- [Architecture and Technology Research](docs/ARCHITECTURE.md) — FSKit vs macFUSE FSKit vs File Provider vs SMB/NFS/WebDAV/SFTP, with citations and live findings
- [Protocol Specification](shared/protocol/PROTOCOL.md)
- [Security Model](docs/SECURITY.md)
- [Installation Guide](docs/INSTALL.md)
- [Samsung One UI 9 Reliability Guide](docs/SAMSUNG.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [Known Limitations](docs/LIMITATIONS.md)
- [Finder Testing](docs/FINDER_TESTING.md)
- [Development Log](docs/DEVELOPMENT_LOG.md)

## License

MIT License — see [LICENSE](LICENSE).

SAT links against macFUSE's user-space `libfuse3` at runtime (macFUSE is separately licensed and installed by the user from macFUSE's official distribution).
