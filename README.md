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
satbench bench "/Volumes/Samsung Galaxy A25" --max-gib 10 --out ../benchmarks/results/bench.json
```

`fs-test` and `bench` only read/write inside `<mountpoint>/SAT_Test` and `<mountpoint>/SAT_Bench` and clean up after themselves.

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
