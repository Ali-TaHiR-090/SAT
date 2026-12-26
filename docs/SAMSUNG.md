# Samsung One UI 9 Reliability Guide (Galaxy A25)

Tested reference device: **Samsung Galaxy A25 (`SM-A256E`)**, **Android 17 (API 37)**, **One UI 9.0** (`ro.build.version.oneui = 90000`).

Samsung devices apply aggressive background management and network power-saving beyond AOSP defaults. SAT uses Android-recommended mechanisms so the server survives screen-off and stays discoverable — and provides settings for the remaining Samsung knobs.

## What SAT already does automatically

1. **Foreground Service of type `specialUse`**
   - Android 15+ enforces a ~6-hour-per-day timeout on `dataSync` foreground services. Running a long-lived Wi-Fi file server under `dataSync` would cause Android to stop it after 6 hours.
   - SAT declares `android:foregroundServiceType="specialUse"` with `PROPERTY_SPECIAL_USE_FGS_SUBTYPE` explaining local Wi-Fi file serving, plus `FOREGROUND_SERVICE_SPECIAL_USE` permission. `specialUse` is not subject to the `dataSync` timeout and is also not blocked from `BOOT_COMPLETED` auto-start.
   - A persistent low-priority notification (`SAT — Simple As That`) stays visible with live status and a **Stop** action.
2. **Wake lock and Wi-Fi lock while serving**
   - Holds `PARTIAL_WAKE_LOCK` (`SAT:ServerWake`) and `WIFI_MODE_FULL_LOW_LATENCY` `WifiLock` while the server is running, keeping the CPU and Wi-Fi radio responsive for streaming.
3. **Multicast lock**
   - Holds `WifiManager.MulticastLock` so mDNS multicast packets are not dropped by the Wi-Fi driver.
4. **Foreground service lifecycle**
   - Returns `START_STICKY` and starts via `startForegroundService` (calls `startForeground()` immediately in `onCreate` before TLS/socket initialization, avoiding 5-second start timeout crashes on One UI).
   - Exempted from Doze battery whitelist when the user enables battery exemption.

## Recommended one-time settings on Galaxy A25 / One UI 9

1. **Disable battery optimization for SAT (Android Doze)**
   - In SAT on Android tap **Exempt from Battery Optimization** and confirm Allow — or use Android Settings → Apps → SAT → Battery → **Unrestricted**.
2. **Samsung "Unrestricted" battery profile**
   - Settings → Apps → SAT → Battery → select **Unrestricted**.
   - Why: Samsung's "Optimized" mode can restrict network/background execution even for foreground services after long idle periods.
3. **(Optional but helpful) Never sleeping apps**
   - Settings → Battery → Background usage limits → **Never sleeping apps** → add **SAT**.
4. **Allow new pairing prompts to be seen**
   - Keep Notifications permission enabled (SAT requests `POST_NOTIFICATIONS` on Android 13+). Pairing prompts appear both in-app at the top and as a high-priority notification showing the 6-digit code.
5. **Wi-Fi stays on during sleep**
   - Settings → Connections → Wi-Fi → ⋮ → Intelligent Wi-Fi: avoid aggressive "Turn off Wi-Fi when not in use" features (names vary on One UI 9). Standard Wi-Fi auto-join on `Flash-Home` works normally.

## Permissions & storage security on Samsung

- **All files access** (`MANAGE_EXTERNAL_STORAGE`):
  - Must be declared in `AndroidManifest.xml`, otherwise Android's Settings switch (`AppManageExternalStorageActivity`) appears **disabled**. SAT declares it.
  - Enable on Android Settings → Apps → SAT → or via SAT's **Enable Full Storage** button which opens `Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION`.
- **Scoped Storage (SAF)**:
  - Android 11+ blocks selecting internal storage root (`primary:`) or `Download` root in `ACTION_OPEN_DOCUMENT_TREE` (picker displays *"Can't use this folder — To protect your privacy, choose another folder"*).
  - Specific subfolders (`DCIM`, `Pictures`, `Movies`, `Music`, `Documents`, and subfolders inside `Download`) ARE selectable. SAT supports multiple granted SAF trees simultaneously.

## Known ADB interaction caveat during development

`adb shell am instrument ...` **force-stops the whole application package when instrumentation finishes** (`Force stopping ... finished inst`), which stops the running foreground server too.

- During testing: run instrumented tests **first**, then start the server (`am start -n .../.MainActivity` and tap **Start Wireless Server**).
- The user-facing app is never affected by this — it only happens with Android's test instrumentation runner.

## Debugging on Samsung

```bash
adb logcat -s SAT-Server:I SAT-NSD:I SAT-PairStore:W SAT-Storage:W
adb shell dumpsys activity services app.sat.android
adb shell dumpsys deviceidle whitelist | grep sat
```
