# SAT Benchmarks

Repeatable native benchmarking and filesystem verification tool lives in `macos/Bench/main.swift` (built via Xcode scheme `satbench`).

See [docs/BENCHMARKING.md](../docs/BENCHMARKING.md) for full methodology, `F_NOCACHE` cache-bypass behavior, SHA-256 stream verification, and environment condition logging.

## Results directory

- `results/bench_full_10gb.json` — full size ladder (1 KB, 1 MB, 100 MB, 1 GB, 5 GB, 10 GB) + 10,000 small files measured over Wi-Fi on `/Volumes/Samsung Galaxy A25`.
- `results/benchmark_conditions.json` — Wi-Fi band/link/RSSI, Android/One UI version, battery and memory baseline/final, macOS hardware info.
- Additional scenario runs (direct protocol baseline, interruption recovery) are recorded alongside under `results/`.

`results/` JSON files are committed once measured on physical hardware; no placeholder or synthetic benchmark numbers are committed.
