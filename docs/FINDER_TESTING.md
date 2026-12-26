# Finder Testing Methodology

SAT is designed so the Android phone appears in **Finder → Locations** as a real volume (`Samsung Galaxy A25` at `/Volumes/Samsung Galaxy A25`). Mounting success alone is **not** sufficient evidence of Finder compatibility; tests must exercise Finder and real macOS file coordination.

## Layers of testing

1. **Native filesystem semantics (`satbench fs-test`)**
   - Native POSIX calls on the mounted volume (`open`, `pread`, `pwrite`, `fsync`, `rename`, `unlink`, `rmdir`, `mkdir`, `stat`, `setattr`).
   - Verifies POSIX visibility, `ENOTEMPTY` rules, atomic shrink on overwrite, cross-directory move, concurrent writes, UTF-8 names, mtime, and clean removal.
2. **macOS Foundation / `NSFileCoordinator` semantics**
   - `FileManager.createFile`, `copyItem`, `moveItem`, `removeItem`, `setAttributes` — these internally use macOS `.TemporaryItems/NSIRD_...` staging and `NSFileCoordinator` patterns similar to Finder. They caught and helped us fix namespace visibility on new staged files.
3. **Real Finder UI interactions (via Accessibility driver)**
   - `SATFinderDriver.app` (signed test harness, `macos/FinderDriver/`) uses macOS Accessibility (`AXUIElement`, `CGEvent`) and ScreenCaptureKit only after explicit user grant in System Settings.
   - Workloads driven inside actual Finder windows:
     - Verify volume listed under Finder sidebar **Locations**.
     - Open mounted volume window and source folder window side by side.
     - Drag-and-drop files Mac → Android and Android → Mac.
     - Select a file and press Space for **Quick Look** preview.
     - **New Folder** (`Shift+Cmd+N`), **Rename** (`Return` to edit name, `Return` to commit).
     - **Move to Trash** (`Cmd+Delete`) → verify item moves into phone `.Trashes/<uid>/` and disappears from original folder in Finder.
     - **Overwrite conflict** (`Cmd+C` then `Cmd+V` of same filename) → verify Finder's Replace/Keep Both dialog appears and selected action is honored safely.
     - Copy large folders and thousands of small files through Finder window drag/paste.
     - Open images with Preview and videos to verify opening directly from the mounted volume works.
4. **Disconnect and failure behavior in Finder**
   - Wi-Fi drop / phone Wi-Fi off during Finder browsing → volume behavior and recovery.
   - Eject from Finder → volume unmounts cleanly, helper exits cleanly, no stale entries remain in `/Volumes`.

## Reproducing real Finder tests

1. Grant `SATFinderDriver` **Accessibility** and **Screen Recording** in System Settings → Privacy & Security.
2. Launch `SAT.app` and mount the paired phone (or `open SAT.app`).
3. Drive `SATFinderDriver` via JSON commands dropped into `/tmp/sat-finder-driver/cmd.json` (results written to `/tmp/sat-finder-driver/result_<id>.json`), or run Finder menu/keyboard workflows manually.

## Privacy & safety rules for test data

- Test files are placed in `/tmp/sat-finder-src` on Mac and `SAT_Test` folders on phone — never in user's personal folders.
- Personal phone folders are read for directory listing/latency checks only; no personal files are modified or deleted during testing.

---

## Measured Real-Finder Results (Galaxy A25 SM-A256E ↔ M1 MacBook Air, Wi-Fi only)

All Finder tests below were executed against the live FSKit volume `/Volumes/Samsung Galaxy A25` (mounted over Wi-Fi, not USB) using a signed Accessibility-enabled test driver (`SATFinderDriver.app`) that performed real Finder menu actions, real `CGEvent` mouse drag-and-drop, and real keyboard shortcuts inside actual Finder windows. Content was cross-checked on the phone (including `.Trashes/501` and hashes).

| Finder Interaction | Result | How Verified |
|---|---|---|
| Volume listed in Finder sidebar under **Locations** with device name | **PASS** | AX sidebar labels contained `'Samsung Galaxy A25'` alongside `'Macintosh HD'` and `'iCloud Drive'` under `'Locations'` header |
| Finder window opens on `/Volumes/Samsung Galaxy A25` showing phone folders (`DCIM`, `Pictures`, `Download`, `Documents`, `Movies`, etc.) with timestamps | **PASS** | AX tree contained `DCIM` icon + folder entries; visually verified in screenshots |
| **Drag-and-drop Mac → Android** (dragged `DragFromMac.txt` in Finder window onto mounted volume window) | **PASS** | File appeared at `/sdcard/SAT_Test/DragFromMac.txt` on phone with exact byte content verified via `cat` |
| **Drag-and-drop Android → Mac** (dragged `PhoneOrigin.txt` from volume window into local `inbox` folder in Finder) | **PASS** | File appeared at local `inbox/PhoneOrigin.txt` with exact content |
| **Quick Look** preview (`Space` on phone image file `SATTestImage.png` / icon PNG in Finder) | **PASS** | Quick Look floating preview panel rendered the phone image (visually verified screenshot with image content and `Open with Preview` button) |
| **New Folder** via Finder `File → New Folder` menu | **PASS** | Folder created on phone `/sdcard/SAT_Test` (verified via phone filesystem) |
| **New Folder** via Finder keyboard `Shift+Cmd+N` | **PASS** | `KeyboardFolder` directory created on phone |
| **Rename** via Finder (`Return` on selected row, type new name, `Return`) | **PASS** | `FinderCreatedDir` renamed to `FinderRenamedDir` on phone (old name gone, new name present) |
| **Move to Trash** via Finder `File → Move to Trash` | **PASS** | Original path removed on phone; file appeared inside phone `/sdcard/.Trashes/501/` |
| **Move to Trash** via keyboard `Cmd+Delete` | **PASS** | Test items observed in `/sdcard/.Trashes/501/` and removed from original path |
| **Overwrite conflict dialog** on Finder Copy & Paste (`Cmd+C` → `Cmd+V` with same filename) | **PASS** | Native Finder dialog displayed: `Keep Both | Stop | Replace` |
| — Choosing **Replace** in Finder dialog | **PASS** | Phone file content replaced with Mac file's new bytes (verified via `cat` on phone) |
| — Choosing **Keep Both** in Finder dialog | **PASS** | Original phone file content unchanged; new copy (`ConflictTest 3.txt`) created with Mac payload |

Notes on native macOS behavior observed during testing:
- **Single-file conflict dialog on macOS** uses buttons **`Keep Both` / `Stop` / `Replace`** (no `Skip` button — macOS only shows `Skip`/`Apply to all` for multi-item batch conflicts). All three SAT conflict policies (`Replace`, `Skip`, `Keep Both`) are additionally exposed and verified in SAT's Transfer Manager UI and engine tests.
- `.TemporaryItems/NSIRD_...` staging used by macOS `NSFileManager` / `NSFileCoordinator` is supported and exercised during Finder operations.
- Testing on clean Finder windows without overlapping other apps was important: synthetic keyboard/mouse events go to the frontmost window, and our harness needed correct macOS virtual keycodes (`N` = 45, `C` = 8, `V` = 9, `Return` = 36, `Delete` = 51) with clean modifier release on `keyUp`.

## 2026-12-26 — Additional Finder unmount test and scope note

- **Finder `File → Eject "Samsung Galaxy A25"`** (driven via Accessibility `AXMenu` press on the real Finder menu): **PASS**. Volume unmounted cleanly, `/Volumes` contained only `Macintosh HD` and `satfs` exited cleanly with no orphaned mount.
- Subsequent Quick Look / extra Finder UI recaptures were skipped per explicit user instruction ("skip the UI tests"). Earlier verified rows in the table above remain valid on physical hardware.
