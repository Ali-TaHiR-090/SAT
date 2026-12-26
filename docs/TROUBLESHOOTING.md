# Troubleshooting SAT

## Mac does not discover the Android phone

1. **Confirm phone server is running:** Open SAT on Android → status pill should say **RUNNING** with a visible persistent notification. Check `Port` and that **Bonjour/mDNS: advertising** is shown.
2. **Same Wi-Fi network:** Both Mac and phone must be on the same Wi-Fi network (guest Wi-Fi networks often enable *AP/client isolation* which blocks mDNS multicast and client-to-client TCP).
3. **Local Network permission on macOS:** System Settings → **Privacy & Security → Local Network** → turn ON `SAT`. Restart SAT.app after changing.
4. **VPN interference:** Temporarily disconnect Proton VPN / Tailscale on Mac or phone (or enable LAN access in VPN settings) and retry.
5. **Check Bonjour manually on Mac:**
   ```bash
   dns-sd -B _sat._tcp local.
   # Leave running 5 seconds; expect a line Add ... _sat._tcp. SAT-...
   ```
6. **Check phone logs:**
   ```bash
   adb logcat -d -s SAT-Server:I SAT-NSD:I
   ```

## Phone is discovered, but Pair fails

- **"Pairing is disabled on the phone":** enable **Allow pairing requests from Macs** on Android SAT screen.
- **Timed out waiting for Android approval:** Pairing prompts auto-expire after 120 seconds and never reappear once expired (no stale buttons that can't be tapped). Start pairing again on Mac and tap **Allow & Pair** on phone within 2 minutes.
- **"Verification code mismatch or pairing cancelled":** Make sure you started pairing from the Mac and are comparing the current code on both screens. Never pair by trusting a device you didn't initiate.
- **Revoked earlier on phone:** Revocation removes Mac's public key immediately. Simply pair again.

## Mount fails or says "File system extension not enabled"

- macFUSE's File System Extensions are enabled in:
  **System Settings → General → Login Items & Extensions → Extensions → By Category → File System Extensions**.
  Turn **ON** both `macFUSE` and `macFUSE (local)`.
- Verify mount flags in Terminal:
  ```bash
  mount | grep macfuse
  # Expected flags include: local, fskit
  ```
- **Volume mounts but Finder doesn't show it in Locations sidebar:** Check Finder → Settings → Sidebar → enable **External disks** / **Connected servers**. Also verify volume mounted at `/Volumes/...` and not with `nobrowse` (SAT never passes `nobrowse`).
- **Stale volume left after a forced process kill (`d?????????` in `/Volumes` or "Device not configured"):**
  - Never force-kill (`kill -9`) a mounted `satfs` — always unmount cleanly first.
  - Gracefully unmount via `umount "/Volumes/Samsung Galaxy A25"` or SIGTERM to `SAT` (`kill -TERM $(pgrep -x SAT)`).
  - If an old hard-killed mount persists, quitting the corresponding user-level `io.macfuse.app...` extension host process (`kill -TERM <pid>` found via `pgrep -l macfuse` — no sudo) releases `fskitd` teardown cleanly. Never kill other apps' mounts (e.g. Tether NFS mounts).

## Transfer speed seems slow

- Galaxy A25 Wi-Fi is **Wi-Fi 5 (802.11ac) 1x1 433 Mbps max link** — theoretical max is ~54 MB/s; real-world TCP goodput is typically 20–35 MB/s depending on router.
- Keep phone screen on or battery set to **Unrestricted** on One UI (Samsung throttles Wi-Fi under Doze if screen off without exemptions).
- Adjust chunk size (512 KB – 4 MB) and connection pool size (2–16) in **SAT Settings → Performance & Caching**.
- Direct protocol TCP baseline vs FUSE-mounted throughput can be measured with `satbench` to separate Wi-Fi radio limit from filesystem overhead.

## "Can't use this folder" in Android folder picker

Expected Android scoped-storage behavior for root of internal storage (`primary:`). Either:
- Tap **Enable Full Storage (All Files Access)** in SAT to use Android's official All files access Settings toggle, or
- Select a **specific subfolder** such as `DCIM`, `Pictures`, `Movies`, or `Documents` in SAF picker.

## Builds fail inside a nested sandbox / CI

- `sandbox-exec: sandbox_apply: Operation not permitted` from Swift macro plugins (`SwiftUIMacros.StateMacro`): pass `OTHER_SWIFT_FLAGS="-disable-sandbox"` (`export EXTRA_SWIFT_FLAGS="-disable-sandbox"` with `scripts/build-macos.sh`). This only disables compiler-internal macro sandboxing for subprocesses; it does not change macOS security.
- `'fuse3/fuse.h' file not found`: ensure macFUSE 5.5.0 is installed and `HEADER_SEARCH_PATHS` includes `/usr/local/include` (set in `project.yml`).
- Homebrew bottle install failing under sandbox: install tools outside nested sandboxes or use official upstream tarballs (`scripts/env.sh` documents paths).
