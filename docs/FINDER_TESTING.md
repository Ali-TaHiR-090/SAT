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
