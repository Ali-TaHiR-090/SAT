# Contributing to SAT

SAT ("Simple As That") mounts an Android phone's shared storage as a native wireless volume in macOS Finder.

## Project layout

- `android/` — Kotlin Android companion app, SAF storage engine, TLS 1.3 server, mDNS advertiser.
- `macos/` — SwiftUI macOS app, menu bar app, `satfs` FUSE daemon (via macFUSE's user-space FSKit backend), networking, transfer engine, and tests.
- `shared/protocol/` — Wire protocol specification and cross-platform test vectors (crypto, SAS, frame codec).
- `scripts/` — Reproducible build, install, and integration test scripts.
- `benchmarks/` — Benchmark harness and methodology (results are always measured on real hardware, never fabricated).
- `docs/` — Architecture decision records, security model, Samsung One UI guidance, limitations, troubleshooting, and development log.

## Building

See [README.md](README.md) for prerequisites and step-by-step build commands.

### Ground rules

1. **Never weaken macOS security.** No kernel extensions, no Reduced Security, no SIP changes, no AMFI boot-args. SAT uses macFUSE's user-space FSKit backend.
2. **Never use USB for application file transfers.** ADB is for installing APKs, logs, and test orchestration only.
3. **Protect user data.** All write/destructive tests run inside a dedicated `SAT_Test` folder. Writes use staging files and atomic rename; never overwrite a user's file non-atomically.
4. **Never commit secrets.** Keystores, private keys, provisioning profiles, and passwords belong in environment variables, GitHub Actions Secrets, or the OS keystore/keychain.
5. **Cross-language changes.** Any change to wire framing, status codes, or crypto transcript strings must update `shared/protocol/PROTOCOL.md`, `shared/protocol/test-vectors.json`, and run both Android unit tests and macOS XCTest suites to prove interoperability.
6. **Honest reporting.** Do not claim features or benchmarks work without running them on real hardware and recording actual numbers.

## Pull requests

- Keep PRs focused and include tests for new behavior.
- Update `CHANGELOG.md` under `[Unreleased]`.
- Ensure CI passes for both `android-build` and `macos-build`.
