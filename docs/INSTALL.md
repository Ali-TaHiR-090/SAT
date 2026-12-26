# Installation and Setup Guide

## Supported systems

- **macOS:** 15.4 or later on Apple Silicon (`arm64`). Developed and tested on macOS 27.3, M1 MacBook Air.
- **Android:** API 26+ (Android 8.0) minimum declared; Android 11+ recommended for reliable SAF tree and scoped-storage behavior. Primary tested device: Samsung Galaxy A25 (`SM-A256E`), Android 17 (API 37), One UI 9.0.

## Installing from GitHub Releases (recommended)

### Mac component

1. Install **macFUSE 5.5.0** from its official release DMG (or https://macfuse.io). SHA-256 for the official `macfuse-5.5.0.dmg` is:
   `92c21ef2db4199bcf5bddc8e6efb57b23ecb9715f74ab38cba2c77ab226d3830`
2. Enable **macFUSE** and **macFUSE (local)** in System Settings → General → Login Items & Extensions → File System Extensions.
3. Open **`SAT-<version>-macOS-arm64.dmg`**, drag **SAT.app** to `/Applications`.
4. Because builds are **Apple Development signed (not notarized)** without a paid Developer ID, macOS Gatekeeper will block direct double-click the first time:
   - Open **System Settings → Privacy & Security**, scroll to **Security**, and click **Open Anyway** beside SAT.
   - (Or `xattr -d com.apple.quarantine /Applications/SAT.app` after inspecting the DMG — `open` Right-click → Open is simplest via GUI.)
5. Click **Allow** on the **Local Network** permission prompt when SAT browses Bonjour.

### Android component

1. Download **`SAT-<version>-android.apk`**.
2. Verify SHA-256 checksum printed in the GitHub Release notes if desired.
3. Install on Android. Android shows an "unknown sources" prompt for your browser/file manager — allow it for this install.
   - Release APKs are signed with the project's release keystore; debug builds use a different debug signature and application ID (`app.sat.android.debug`), so debug and release can coexist.
4. Open SAT, grant storage access (Full Storage recommended), exempt battery optimization, and start the server.

## Auto-mount settings on macOS

In SAT macOS → Settings (or Devices view checkboxes):
- **Automatically mount trusted paired devices** (`globalAutoMount`): when ON, any paired device with `autoMount` enabled (default ON per device unless disabled) and `confirmBeforeMount` disabled will mount automatically on discovery.
- **Require confirmation before auto-mount**: per-device checkbox "Confirm before auto-mount" — when enabled, device auto-connects but waits for you to click Mount (never auto-mounts without your confirmation).
- **Automatically reconnect to trusted devices**: keeps lightweight authenticated session pool alive using TCP keepalive.
- **Mount at login**: registers SAT as a macOS login item via `SMAppService.mainApp.register()` (can be toggled off anytime; macOS Settings → General → Login Items also lists SAT).

## Uninstalling cleanly

1. Unmount phone volume in Finder (Eject) or click Unmount in SAT.
2. Quit SAT from menu bar (`SAT → Quit SAT`) — this cleanly unmounts all mounted SAT volumes and releases sockets.
3. Drag `SAT.app` from Applications to Trash.
4. Optional residual SAT metadata (safe to delete after quitting SAT):
   - `~/Library/Application Support/SAT/`
   - `~/Library/Logs/SAT/`
   - Keychain entries with service `app.sat.macos` (via Keychain Access)
5. On Android: Settings → Apps → SAT → Storage → Clear data (resets pairings), or uninstall SAT, and revoke All files access if enabled. Remove macFUSE separately via its uninstaller only if no other macFUSE software needs it.
