# Known Limitations and Honest Trade-offs

SAT is real, working software, and like any network filesystem it has boundaries imposed by the underlying OS platforms (macOS FSKit, macFUSE, Android scoped storage) and by its beta status. This document states them plainly rather than hiding them.

## 1. Code signing and notarization of macOS releases

- **Current builds are signed with Apple Development** (a free Personal Team certificate on the build machine) or ad-hoc signed in CI. **They are NOT notarized with a paid Apple Developer ID certificate.**
- Consequence: macOS Gatekeeper warns on first launch of the downloaded DMG app (*"developer cannot be verified"*). Users must use **System Settings → Privacy & Security → Open Anyway** or **right-click → Open**.
- Local mounts still work once opened; we never ask users to disable SIP or Gatekeeper globally.
- **Paid Apple Developer Program ($99/yr)** is not required to *run* SAT on macOS because mounting uses macFUSE's own signed FSKit extension. Paid ADP is only needed if you want your own Developer ID signature + Apple notarization, or your own custom `FSUnaryFileSystem` extension.

## 2. Why FSKit and not FUSE kernel extension or custom FSKit?

- Custom `FSUnaryFileSystem` FSKit extensions require `com.apple.developer.fskit.fsmodule`, which **Apple restricts to paid Apple Developer Program provisioning profiles** (confirmed by Apple DTS on macOS 27). Free Personal Teams and ad-hoc signing are rejected by `fskitd` unless AMFI itself is disabled (`amfi_get_out_of_my_way`), which we refuse to do.
- Kernel-extension FUSE requires Recovery Mode → Reduced Security → kernel extensions on Apple Silicon — also refused.
- Therefore SAT uses **macFUSE 5.5.0's signed user-space FSKit extension** with `libfuse3` (`-o backend=fskit,local,volname=...`).

## 3. Apple FSKit network-filesystem caveats (macOS 26 / 27)

macOS FSKit (also noted by Apple's own DTS on the developer forums and in macFUSE issues #1188, #1196, #1222, #1231, #1214) has known rough edges when backing network filesystems:

- **File size caching & short reads**: FSKit can retain the last stat'd file size and pad short reads up to that size rather than treating a short read as EOF. macFUSE 5.5.0 mitigates some of this (clears buffer tails; returns `EIO` on partial short reads). Our `satfs` engine adds its own guard: it tracks known file size per handle and never returns 0 bytes inside known size (returns `EIO` on mismatch rather than padding with garbage). However, **if another app on your phone modifies/truncates a file on the phone itself while it is cached on Mac, the mount's metadata cache TTL (default 15 s, configurable 0–30 s in Preferences) governs when the new size is seen**; local creates/unlinks/renames/writes on Mac invalidate caches immediately.
- **`fsync` / `close` semantics**: FSKit does not expose a per-file `fsync` callback, and on macOS 27 `close` cannot return errors. SAT mitigates this by running `ftruncate` + **`fsync` on the Android device during `FUSE_FLUSH`** (which macFUSE 5.5+ sends on close and whose return code reaches `flush(2)`), so space (`ENOSPC`) and device errors surface before close, while `release` performs fast metadata commit. Consequence: **creating and closing thousands of tiny files one by one is bounded by per-file flash write/commit cost on the phone** (~5 files/s measured), not by Wi-Fi bandwidth. Bulk copying folders of small files via Transfer Manager or parallel Finder copies helps.
- **Performance & FSKit `access` behavior**: FSKit user-space path is slower than a kernel VFS kext. On macOS 27, FSKit issues multiple `access` callbacks (with FSKit action bitmasks rather than plain POSIX `R_OK`/`W_OK` flags) per file lookup and lazily materializes `FSItem` objects on first directory touch. `satfs` mitigates this by serving `access()` from cached `EntryInfo`, passing `FUSE_FILL_DIR_PLUS` metadata in `readdir`, and using coherent 15 s metadata TTLs (`negative_timeout=0` so brand-new files never hit stale `ENOENT` cache). Measured results and methodology are documented in `docs/BENCHMARKING.md` and `benchmarks/` — no fabricated figures.

## 4. Filesystem operations not supported

- **`RENAME_SWAP` (atomic exchange of two files, `renamex_np(..., RENAME_SWAP)`):** returns `ENOTSUP` (`CSATFuse` passes flags; `FileSystemEngine` returns `-ENOTSUP` for flag `0x2` instead of silently doing a destructive overwrite).
- **Hard links (`link(2)`):** not supported (`ENOSYS`/not implemented — Android scoped storage and shared storage do not expose hard links to apps). Finder doesn't need hard links for normal browsing/copies.
- **Symlinks:** not supported (`symlink` callback not implemented → `ENOTSUP`). Android shared storage is FAT/ext4-simulated and SAF does not expose POSIX symlinks; server canonical path resolution also rejects any symlink escaping `/storage/emulated/0`.
- **Device nodes / FIFOs:** block/character devices not supported; named pipes metadata-only (macFUSE default).
- **POSIX `chmod` / `chown` modes and ownership:** virtual only. All directories report `0755` and files `0644` owned by the mounting user. Permission-flag `setattr` calls are treated as successful no-ops so macOS Finder attribute flags (`UF_ARCHIVE`, `UF_HIDDEN`) never cause copies to fail. Do not rely on the mount for POSIX user/group isolation (transport security is enforced by TLS + Ed25519 authentication at the protocol layer).
- **macOS extended attributes (`xattr`):** `setxattr`/`getxattr` are not implemented (macFUSE returns `ENOTSUP`), so macOS stores resource forks / Finder metadata as AppleDouble `._*` files where supported and ignores unsupported `xattr`s (same model as many SMB/NFS mounts). Android shared storage allows dotfiles on `ExternalStorageProvider` / FAT-like semantics — `.DS_Store` and `.Trashes` work.
- **Spotlight indexing:** intentionally disabled via `.metadata_never_index` on the phone root so macOS Spotlight never continuously crawls Wi-Fi storage.
- **Recycle Bin / Trash behavior:** Finder's **Move to Trash** moves items into `.Trashes/<uid>/` on the phone (real rename on the same volume). Emptying Trash deletes files permanently via `unlink` from `.Trashes`. There is no Android system-level Trash undo integration.

## 5. Storage permissions on Android

- **SAF cannot grant internal storage root:** Android 11+ refuses root `primary:` tree selection in `ACTION_OPEN_DOCUMENT_TREE` ("Can't use this folder — To protect your privacy, choose another folder"). That's an OS rule, not an SAT bug.
  - **Full Storage (All files access)** solves this with Android's official Settings toggle and exposes the entire shared storage (`/storage/emulated/0`) as `/`.
  - **SAF multi-folder** exposes whichever folders you added (DCIM, Pictures, etc.) under `/`, and lets you add more any time.
- **Explicit `touch` of mtime on SAF mode:** `ExternalStorageProvider` ignores `last_modified` updates over SAF. File content modification and truncation update mtime naturally; in **All Files Access (POSIX)** mode `SETATTR` mtime calls `File.setLastModified()` directly and works fully (verified by `satbench fs-test`).
- **Google Play policy:** APKs distributed directly from GitHub Releases can legitimately use `MANAGE_EXTERNAL_STORAGE` (user manually enables All files access). If someone later ships on Google Play, `MANAGE_EXTERNAL_STORAGE` is restricted by Google Play policy to core file-management use cases; the SAF multi-folder mode works without it.
- **Hidden notification modes (Android)**: in **Only during transfers** (default) and **Disabled (Never)**, SAT removes its visible status-bar/shade notification when idle (or always in Disabled) via `stopForeground(Service.STOP_FOREGROUND_REMOVE)` while keeping the server process, socket listener, Wi-Fi lock, and partial wake lock alive. For best reliability on Samsung One UI in these hidden modes, use **Exempt from Battery Optimization** (battery optimization whitelist) so Doze/One UI sleeping apps do not freeze or kill the non-foreground service. Android's own System Settings → **Running services / Foreground services** task-manager entry is an OS-level listing that no app is allowed to hide. In Only-during-transfers mode, transferring immediately re-enters foreground with a live progress-bar + speed notification (falling back to `NotificationManager.notify` if Android blocks foreground re-entry while backgrounded); pairing approval notifications always appear. If system notification permission itself is disabled, Android hides all app notifications including transfer progress.

## 6. Transfers and edge cases

- **Large folder downloads in Transfer Manager UI:** single-file verified transfers are handled in Transfer Manager; **folders are best copied via Finder's mounted volume** (drag folder in/out of `/Volumes/Samsung Galaxy A25`), which streams through our FUSE engine with live byte tracking and staged commit. Single-file queue rejects folders cleanly with a message rather than failing mysteriously.
- **Concurrent writes to the SAME file from two programs:** last commit wins (atomic rename commit per close); macOS advisory locking is local to the mount.
- **Phone reboot or manual server Stop while mounted:** operations on the mount fail with `EIO` after timeouts (or disconnect after 90s of Bonjour absence when volume auto-unmounts). SAT unmounts cleanly when possible and always offers **Mount** again once phone is back.
- **macOS sleep/wake:** TCP sockets break across sleep; SAT's connection pool reconnects broken sockets on demand via fresh Bonjour resolution (handles phone IP changes). Finder may surface a retry prompt if a file copy was actively in-flight across sleep — restart the copy or use Transfer Manager for auto-resume.
- **VPN / firewall interference:** Tailscale or Proton VPN network extensions on Mac (or VPN on phone) can route local traffic differently. Direct `192.168.x.x` LAN access works when VPN allows LAN access ("Allow local network access" in VPN settings). Keep `192.168.0.0/16` local traffic out of full-tunnel VPNs if discovery fails.

## 7. Emulator, sleep/wake and full stress-test scope

Primary development and validation are performed on physical hardware (Galaxy A25 + M1 MacBook Air). CI runs unit tests and builds APK/DMG artifacts on GitHub runners (which do not have phones attached); instrumented tests run locally via `adb`. Android emulator tests were **not** run. The **10 GB** ladder step and the full **10,000 small-file** run were **skipped/shortened at the user's request** (5 GB and 1,000 small files completed with SHA-256 PASS; `--max-gib 10` and `--small-files 10000` remain supported). **Mac sleep/wake** recovery code exists (`handleSystemWake` reconnects pools and refreshes endpoints on wake), and **phone** screen-off (`Dozing`) serving and **phone** Wi-Fi 20s outage recovery were verified on hardware, but Mac host sleep/wake itself was not exercised end-to-end in this session.
