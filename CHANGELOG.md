# Changelog

All notable changes to SAT ("Simple As That") are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). macOS and Android components are versioned together for coordinated releases.

## [0.2.2] - 2026-12-28

### Fixed
- **macFUSE "Unexpected Error" popup on mount (`MFMount` `mount(8) returned 69` / `Failed to initialize volume`)**:
  - Removed raw `unmount(2)` calls that raced macFUSE's own `fuse_unmount` / Disk Arbitration teardown (`fuse: failed to unmount DADiskRef`). Clean unmount now goes through `fuse_exit` → `fuse_loop_mt` return → `fuse_unmount` (`MFMount`), which unmounts via Disk Arbitration and **removes the `/Volumes/<Name>` mount-point folder automatically** (verified across 5/5 consecutive mount/unmount cycles with zero leftover folders and zero `MFMount` errors). Raw `unmount(2)` remains only as a last-resort watchdog after a timeout.
  - Fixed `cleanupForTerminationSync` (Quit / SIGTERM) calling `unmountPath` before `requestUnmount()` and exiting after 0.3 s — it now requests clean helper unmount and waits up to 14 s for macFUSE to finish.
  - Fixed overlapping auto-mounts and rapid remount hammering: `connectAndMount` no longer flips state to `.connected` before mounting finishes, guards against concurrent mount sessions for the same phone, never leaves `deviceStates` stuck on `Mounting…` after helper exit, and backs off **45 s** after a mount failure instead of retrying every 10 s maintenance tick.
  - Reuse stale **empty** `/Volumes/<Name>` mount-point folders directly so volumes mount at `/Volumes/<DeviceName>` instead of climbing `2`, `3`, `4`, `5`.
  - Increased Bonjour-disappearance auto-unmount grace from **90 s to 5 minutes** (and never while active I/O is running) so brief Wi-Fi/mDNS hiccups do not unmount/remount your drive.
  - `satfs` now logs and sends the real `fuse_mount` error message to SAT's window banner instead of swallowing `errBuf`.

## [0.2.1] - 2026-12-27

### Changed
- **Close window keeps SAT running in background with phone still mounted**: closing the SAT window (red close button, `Cmd+W`, or Dock menu **Close Window & Run in Background (Keep Mounted)**) no longer quits SAT or unmounts your phone. While no window is open, SAT switches to `.accessory` activation policy so its **icon also disappears from the Dock** (and works alongside the optional menu bar icon toggle — both hidden means zero Dock/menu-bar clutter while the volume stays mounted in Finder).
- **Reopen anytime from Launchpad / Spotlight / `open -a SAT`** (or the menu bar icon if enabled): Dock icon reappears (`regular` activation policy while a window is open) and main window comes forward. Single-instance handoff uses `DistributedNotificationCenter` so relaunching `SAT.app` while hidden in `.accessory` mode reliably opens the existing instance's window instead of spawning a second process.
- **Explicit Quit (`Cmd+Q` / `Quit SAT (Unmount)` / SIGTERM)** cleanly unmounts the phone and exits (verified no orphaned mounts).

## [0.2.0] - 2026-12-27

### Added
- **Optional menu bar icon on macOS**: new Settings → **Menu Bar** toggle ("Show SAT icon in menu bar"), also available in the menu bar dropdown itself. Turn off for a completely clean menu bar — SAT keeps running and auto-mounting in the background. Reopen the main window anytime from the **Dock icon**, Launchpad, or Spotlight (implemented `applicationShouldHandleReopen`).
- **Three background notification modes on Android** (in Reliability & Permissions card alongside system notification permission status):
  - `Enabled — Always show status notification`: classic persistent status notification.
  - `Only during transfers (auto progress bar & speed)` (**default**): **no notification when idle** while server keeps serving in background; during a real transfer a notification appears with a **progress bar and live speed** (e.g. `27% · 21.3 MB/s`, plus MB transferred / filename when expanded) and **disappears automatically** after transfer finishes (~3s smooth holdover).
  - `Disabled — Never show notification while serving`: runs with no status/transfer notification in the shade. Pairing approval requests still always notify on Android.
- **Custom SAT drive notification icon**: new monochrome vector small icon (`ic_stat_sat`) modeled on SAT's launcher drive logo with cut-out detail slots, plus SAT's blue app icon as large icon on notifications — replaces Android's generic upload-arrow (`stat_sys_upload`) and info (`ic_dialog_info`) icons for status, transfer, and pairing notifications.

### Changed & Fixed
- Replaced SwiftUI `MenuBarExtra` with a native AppKit **`NSStatusItem` controller** (`MenuBarController`). `MenuBarExtra(isInserted:)` triggered an unbounded `AppGraph.sceneList` recursion / stack overflow on macOS 27 when `App.body` re-evaluated during pairing; `NSStatusBar` insertion/removal does not touch SwiftUI's scene graph and was verified both ON and OFF on the Release build.
- Android transfer notification title formatted compactly (`34% · 16.0 MB/s`) with `subText` removed so Samsung One UI's collapsed row never truncates speed. Determinate progress bars used for downloads/known-size transfers and indeterminate bar for streaming uploads where final byte count isn't known in advance; speed and % are also visible in collapsed text.
- Added `ACTION_NOTIFICATION_MODE_CHANGED` immediate service refresh when user switches modes in Android UI; settings persist across restarts and app upgrades.
- Cleaned up orphaned pairing notifications left over from killed previous processes on server start (when no pairing request is actually pending).
- Android Settings button now opens **System Notification Settings** when permission is already granted ("Manage System Notification Permission"), and re-prompts when not granted.
- macOS Settings window now scrolls cleanly with all groups visible; metadata cache TTL slider range aligned to 0–30 s (default 15 s); macOS and Android default versions set to `0.2.0` (`versionCode 2`).

## [0.1.0] - 2026-12-26

First public release of **SAT — Simple As That**, mounting Android shared storage as a native wireless volume in macOS Finder.

### Added
- **Native wireless volume in Finder**: appears in Finder **Locations** under its device name (e.g. `Samsung Galaxy A25` at `/Volumes/Samsung Galaxy A25`) via **macFUSE 5.5.0's user-space FSKit backend** (`-o backend=fskit,local`). No kernel extension, no SIP change, no Reduced Security, no USB data cable, no IP address typing, no browser UI.
- **Zero-config discovery**: mDNS/Bonjour advertising (`_sat._tcp`) from Android with TXT metadata (`id`, `model`, `model_id`, `proto`, certificate fingerprint `fp`) and `NWBrowser` browsing on macOS that follows IP changes.
- **Security and pairing**:
  - TLS 1.3 only (server minimum & maximum TLS 1.3), ECDSA P-256 self-signed certificate generated in Kotlin DER without BouncyCastle, certificate SHA-256 pinning pinned forever after pairing.
  - X25519 ECDH ephemeral pairing with 6-digit **Short Authentication String (SAS)** computed and verified locally on both devices, HMAC-SHA256 `pairProof` verification before Android approval UI, explicit Allow/Decline card + notification on Android.
  - Mutual **Ed25519 challenge-response authentication** on every socket; macOS private seed in **Keychain**, Android identity & paired device list encrypted with **AES-256-GCM in Android Keystore**.
  - Path traversal protection (`..`, control chars, NUL, canonical symlink escape checks rooted at `/storage/emulated/0`), internal temp/staging filename filtering, and revocation on phone (removes device from encrypted paired store, immediately blocking its authentication).
- **Dual Android storage backends** (scoped storage respected, no root required):
  - **All Files Access POSIX backend** (official Android Settings `MANAGE_EXTERNAL_STORAGE` toggle): full unified view of internal shared storage with `pread`/`pwrite` random access, canonical symlink jail, handle-aware `setattr`, mtime updates, and clean abort semantics. New files are visible in the POSIX namespace immediately (required by macOS `NSFileCoordinator`/`.TemporaryItems`); overwrites of existing files stage into sibling `.sat-write-*` files and commit via `fsync` + atomic `Os.rename` (with `ftruncate` to exact size).
  - **Multi-tree SAF backend**: aggregates multiple user-picked SAF folders under virtual `/` (Android blocks picking root `primary:` directly), carrying per-entry originating `treeUri`, backup-swap staged commit on overwrite and `renameDocument`/`moveDocument` staging.
- **macOS SwiftUI app + MenuBarExtra**:
  - Devices view (nearby Bonjour devices, pair/unpair Forget, Mount/Unmount, Open in Finder, Send Files to Download…), per-device auto-connect/auto-mount and confirmation toggle, global auto-mount/auto-reconnect settings, Transfers window (Transfer Manager), Settings scene (chunk size, pool size, cache TTL, login item via `SMAppService`), live byte throughput and active file tracking, system notifications.
  - Clean unmount on Quit / SIGTERM / parent pipe EOF so volumes never orphan in `/Volumes`.
  - Single-instance guard and orphan unmount supervision.
- **Verified resumable Transfer Manager**: `XFER_*` resumable uploads with `.sat-xfer-*` staging on phone, chunked transfer with resumable `.satpart` downloads on Mac, SHA-256 integrity verification of complete stream before atomic commit, conflict policies `Replace` / `Skip` / `Rename (Keep Both)` (`conflict_test (1).bin`) / `Fail`, cancel/retry, transient-error auto-retry, progress %, speed and ETA.
- **Filesystem engine (`satfs` + `CSATFuse`)**: pipelined TLS 1.3 client pool (configurable size, default 6), sequential write coalescing (2 MiB bounded buffers drained on flush/fsync/release), TTL directory & attribute caches with `readdir` metadata prefetch (`FUSE_FILL_DIR_PLUS`), cached `access()` fast path to avoid FSKit `access` RTT storms, 15s `statfs` cache, `negative_timeout=0`, cache self-healing on `NOENT`, FSKit short-read/zero-read protection, `F_NOCACHE`-friendly streaming. Supports create, open, read, write, flush, fsync, release, getattr, handle-aware setattr (size/mtime), mkdir, unlink, rmdir, rename/move, statfs, readdir, access. Rejects `RENAME_SWAP` with `ENOTSUP` rather than destructive overwrite. Spotlight indexing disabled via `.metadata_never_index`.
- **Android UI & One UI lifecycle resilience**: programmatic Material-style UI (server status, Wi-Fi link speed/port, connected Macs, storage mode status & pickers, battery optimization shortcuts, paired devices with Revoke, active transfers), foreground service `specialUse` (avoids Android 15+ 6-hour `dataSync` timeout), `PARTIAL_WAKE_LOCK`, `WIFI_MODE_FULL_LOW_LATENCY` WifiLock and `MulticastLock`, `BootReceiver` for auto-start preference, friendly Samsung model name mapping (`SM-A256E` → `Samsung Galaxy A25`).

### Testing & Tooling
- **`SATFinderDriver`**: real Accessibility-driven Finder UI test harness (AX menu press, row selection, drag-and-drop via CGEvents, keyboard shortcuts, conflict dialog buttons, ScreenCaptureKit window-only screenshots).
- **`satbench`**: native Swift verification and benchmark binary — `fs-test` (11 functional filesystem checks), `bench` (streaming 4 MiB chunks, `F_NOCACHE`, full-stream SHA-256 equality verification, configurable `--max-gib` default 5 and `--small-files` default 1000, strict non-zero exit on any failure with `all_ok` JSON field), `direct-bench` (protocol-only baseline bypassing FUSE).
- **CI (GitHub Actions)**:
  - Android (`ubuntu-latest`, JDK 21): JVM unit tests, debug APK, secret-signed release APK verified by `apksigner`, artifact upload.
  - macOS (`macos-15-intel`, Xcode 16.4, verified SHA-256 macFUSE 5.5.0 install, prebuilt XcodeGen): XCTest unit tests on host arch, `ARCHS=arm64` Release cross-compile with `lipo` check, ad-hoc signed CI DMG verified by `hdiutil verify`.
  - Release pipeline (`workflow_dispatch` / tag push): builds release APK signed with GitHub Secrets keystore, verifies with `apksigner`, and creates/updates draft release on manual dispatch.

### Fixed (post field-testing)
- FSKit network-filesystem `ENOENT` negative-cache race (`negative_timeout = 0`).
- Stale userspace cache when files changed on phone (`NOENT` self-healing invalidation).
- FUSE `create` `setattr` returning `stat` of uncommitted staging target (handle-aware `setattr` now).
- Invisible new files at target path breaking `NSFileCoordinator` / `.TemporaryItems` renames (direct POSIX creation of new files; staging kept for overwrites).
- `XFER_WRITE` cumulative `newOffset` double-add client bug and pipeline offset gaps.
- Unauthenticated heartbeat killing pairing sockets and 35s unauth watchdog killing human pairing approval (heartbeat starts post-auth, pairing sockets allowed 180 s, `finally` cleanup clears approval card & notification).
- FSKit `access()` callback RTT storm on directory listings (cached `access`, `FUSE_FILL_DIR_PLUS`, coherent 15s metadata TTLs).
- Release `satfs` pool pre-connect failing intermittently from 6 concurrent mDNS browsers (single shared Bonjour endpoint for initial connect + one fresh retry) and generic exit-code banner clobbering specific pre-connect error messages.
