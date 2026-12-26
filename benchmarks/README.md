# SAT Benchmarks

Repeatable native benchmarking and filesystem verification tool lives in `macos/Bench/main.swift` (built via Xcode scheme `satbench`).

See [docs/BENCHMARKING.md](../docs/BENCHMARKING.md) for full methodology, `F_NOCACHE` cache-bypass behavior, full-stream SHA-256 verification, and environment condition logging.

## Committed measured results (`results/`)

All files here are **real measurements on physical hardware** (MacBook Air M1 over Wi-Fi ↔ Samsung Galaxy A25, All Files Access POSIX mode). No placeholders, estimates, or synthetic numbers are committed.

- `results/benchmark_summary.json` — curated combined record with provenance notes for each workload:
  - 1 KB / 1 MB / 100 MB / 1 GB + 1,000 small files from the final shortened run on the release-candidate engine (`bench_1gb_and_1k.json`).
  - 5 GB (>4 GiB) measured numbers from the earlier full-ladder run, preserved verbatim from `bench_full_run_stdout.txt` (run stopped before 10 GB per user request — 10 GB is **not** reported as measured).
- `results/bench_1gb_and_1k.json` — raw `satbench` JSON output of the final run (`all_ok: true`, full-stream SHA-256 hashes for every size, small-file create/list/read/delete metrics, resident memory and CPU time).
- `results/bench_1gb_and_1k_stdout.txt` — verbatim `satbench` stdout for that run.
- `results/bench_full_run_stdout.txt` — verbatim stdout of the earlier full run including `5 GB ... SHA-256 verify=PASS` and the note where 10 GB was stopped by user request.
- `results/direct_bench_100mb.json` — direct protocol RPC baseline (no FUSE/FSKit, single socket, 2 MiB chunks) for 100 MB write/read.
- `results/benchmark_conditions.json` — Wi-Fi SSID/band/channel/link speed/RSSI, Android/One UI/macOS versions, mount flags, and phone battery/temperature/RSS memory before and after the runs (randomized MAC/BSSID strings trimmed).
- `results/fs_test_final_stdout.txt` — final `satbench fs-test` output (11 passed, 0 failed).
- `results/transfer_manager_release_e2e.json` — Transfer Manager 7/7 checks passing (`ok: true`, `failures: []`) against the signed **Release** Android APK.

## Reproducing

```bash
satbench fs-test "/Volumes/Samsung Galaxy A25"
satbench bench "/Volumes/Samsung Galaxy A25" --max-gib 5 --small-files 1000 --out bench.json
# For the full stress ladder (long duration):
satbench bench "/Volumes/Samsung Galaxy A25" --max-gib 10 --small-files 10000 --out bench_full_10gb.json
```
