# Ion Networking Benchmarks

![Track C: External Competitor Benchmark Suites](https://raw.githubusercontent.com/OpenLuau/Ion/assets/upstream.svg)

![Track A: Matched-Semantics Moving Speed](https://raw.githubusercontent.com/OpenLuau/Ion/assets/chart.svg)

![Track B: Compressed Networking 2D Pareto Frontier](https://raw.githubusercontent.com/OpenLuau/Ion/assets/pareto.svg)

This suite compares eight implementations across three separate tracks plus a dedicated GC and leak benchmark:

- **Ion v0.2 (AOT)** (`0.2.0-aot`): Ion v0.2 with optional wire-identical full-network AOT (`Compiled.create`), typed outbound sends (matching Blink and Zap), single-pass bounds-safe client inbound, and always-on atomic server `decodeSafe` (`leaked = 0`).
- **Ion v0.2** (`0.2.0-runtime`): Pure-Luau Ion v0.2 with zero build step, zero codegen, and generalized primitive/struct loops (no schema-specific shortcuts).
- **Ion v0.1** (`0.1.0-baseline`): Frozen prior release compiled with matched-semantics settings (`shareRepeats = false`).
- **Blink 0.18.9** (`86b04ef`), **Zap 0.6.29** (`v0.6.29`), **ByteNet 0.4.3** (`d826282`), **Packet 1.0.0** (`3237637`).
- **raw buffer**: Hand-tuned direct `buffer.write*`/`buffer.read*` theoretical Luau floor using SIMD `buffer.readvectorf32x3`/`writevectorf32x3`, 1-bit boolean bitpacking, direct per-event writer dispatch, zero-wrapper client streaming with lookahead, flat atomic upload validation, and hand-written Track B `sendMany`, `onView`, and `delta` baselines.

All runs enforce a mandatory 64-check contract gate (roundtrip equality, strict ordering, buffer-copy isolation, multi-player isolation, RPC semantics, hostile malformed-packet rejection, and Track C upstream schema roundtrips) before publishing results.

## Track C: All 8 Published External Benchmark Suites

Track C runs all eight published benchmark suites from across the Luau/Roblox networking ecosystem (51 workloads grouped into 9 suite groups) through the same isolated process harness and matched-semantics methodology (`shareRepeats = false`).

### Upstream Suite Provenance

| Suite | Repository | Pinned Commit | Source Path | Workloads |
| --- | --- | --- | --- | ---: |
| **Blink (0.18.9) / QuickNet** | `1Axen/blink` | `86b04ef50101` | `benchmark/src/shared/benches` | 4 |
| **Satset (v0.6.0) Static** | `bookek/satset` | `41f6894fa2f0` | `benchmarks/src/shared/benches` | 12 |
| **Satset (v0.6.0) Moving** | `bookek/satset` | `41f6894fa2f0` | `benchmarks/src/shared/PayloadVariants.luau` | 12 |
| **BlinkBlox Scenarios** | `XopoIII/BlinkBlox` | `f176395788c0` | `benchmark/Scenarios.luau` | 4 |
| **Relay event-v1** | `steven-dinh/relay` | `31eb41a23a59` | `benchmarks/contracts/event-v1.luau` | 4 |
| **VirtualNet Payloads** | `Virtualdesign0/VirtualNet` | `4e7d72b01bb9` | `benchmarks/Payloads.luau` | 5 |
| **NetRay-Compile** | `AstaWasTaken/NetRay-Compile` | `bf31a779fe8d` | `Benchmark/Benchmark.idl` | 3 |
| **Courier RPG Schedule** | `XoifaiI/Courier` | `16dc42663c1d` | `bench/schemas/Bench.blink` | 3 |
| **Lync Suite** | `Axp3cter/Lync` | `3dbcbd31fd95` | `bench/suite` | 4 |

QuickNet reuses Blink's benchmark suite verbatim. The repositories for **Zap**, **ByteNet**, **Packet**, **Warp**, **Jolt**, **Red**, and **BridgeNet2** were audited and verified to ship no upstream benchmark suites.

### Per-Suite Geometric Mean Matrix (`-O2` Interpreter)

Each suite is normalized so `1.00x` equals the fastest complete networking library in that suite (excluding `raw buffer`). The headline row averages all nine suite groups with equal weight so larger suites do not drown out smaller ones. Lower is faster.

| Upstream Suite | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Blink / QuickNet (4) | **1.00x** | 1.38x | 1.52x | 1.74x | 2.90x | 3.25x | 3.65x (2/4) | 1.31x |
| Satset (Static) (12) | **1.00x** | 1.37x | 1.44x | 1.52x | 2.32x | 7.16x | 3.17x (7/12) | 1.20x |
| Satset (Moving) (12) | **1.00x** | 1.36x | 1.44x | 1.51x | 2.29x | 7.32x | 3.17x (7/12) | 1.28x |
| BlinkBlox Scenarios (4) | **1.00x** | 2.10x | 1.78x | 2.53x | 2.51x | 2.75x | 4.19x | 1.13x |
| Relay event-v1 (4) | **1.00x** | 1.61x | 1.67x | 1.50x | 1.51x | 2.14x | 3.23x | 1.01x |
| VirtualNet Payloads (5) | **1.00x** | 1.77x | 1.59x | 1.46x | 1.78x | 3.43x | 3.13x | 1.24x |
| NetRay-Compile (3) | **1.00x** | 1.80x | 1.66x | 1.66x | 1.96x | 2.77x | 3.65x | 1.29x |
| Courier Schedule (3) | **1.00x** | 1.92x | 2.27x | 1.14x | 1.30x | 2.12x (2/3) | 3.04x | 0.94x |
| Lync Suite (4) | **1.00x** | 1.67x | 2.43x | 1.69x | 1.68x | 2.99x | 5.15x | 1.49x |
| **All 8 Suites (`-O2` interpreter)** | **1.00x** | 1.65x | 1.73x | 1.61x | 1.97x | 3.40x (50/51) | 3.55x (39/51) | 1.20x |

### Per-Suite Geometric Mean Matrix (`--codegen -O2`)

| Upstream Suite | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Blink / QuickNet (4) | **1.00x** | 1.41x | 1.40x | 4.73x | 7.85x | 6.64x | 8.97x (2/4) | 1.02x |
| Satset (Static) (12) | **1.00x** | 1.39x | 1.77x | 3.36x | 5.07x | 13.51x | 7.07x (7/12) | 0.86x |
| Satset (Moving) (12) | **1.00x** | 1.36x | 1.73x | 3.28x | 4.75x | 12.72x | 6.89x (7/12) | 0.90x |
| BlinkBlox Scenarios (4) | **1.00x** | 2.42x | 1.95x | 4.36x | 4.50x | 4.12x | 6.48x | 0.79x |
| Relay event-v1 (4) | **1.00x** | 1.55x | 1.98x | 2.07x | 2.33x | 2.61x | 4.35x | 0.68x |
| VirtualNet Payloads (5) | **1.00x** | 1.85x | 1.95x | 2.51x | 3.04x | 5.16x | 4.81x | 0.85x |
| NetRay-Compile (3) | **1.00x** | 2.00x | 1.66x | 2.49x | 2.94x | 3.71x | 4.99x | 0.81x |
| Courier Schedule (3) | **1.00x** | 1.95x | 2.73x | 2.00x | 2.28x | 2.96x (2/3) | 4.50x | 0.67x |
| Lync Suite (4) | **1.00x** | 1.71x | 2.38x | 2.29x | 2.21x | 3.43x | 6.40x | 0.86x |
| **All 8 Suites (`--codegen -O2`)** | **1.00x** | 1.71x | 1.92x | 2.88x | 3.55x | 5.11x (50/51) | 5.89x (39/51) | 0.82x |

Key takeaways from Track C:

- Under the **bytecode interpreter (`-O2`)**, **Ion v0.2 (AOT)** sweeps **all 9 of 9 suite groups** at **1.00x** overall (**1.61x** faster than Blink, **1.97x** faster than Zap). Pure-Luau **Ion v0.2** (**1.65x**, zero build step) essentially ties AOT-compiled Blink (**1.61x**) and beats Ion v0.1 (**1.73x**) and Zap (**1.97x**).
- Under **Luau Native Codegen (`--codegen -O2`)**, **Ion v0.2 (AOT)** leads **all 9 of 9 suite groups** at **1.00x** overall (within **1.22x** of the hand-tuned `raw buffer` ceiling at **0.82x**, beating `raw buffer` on Blink/QuickNet at 1.00x vs 1.02x, **2.88x** faster than Blink, and **3.55x** faster than Zap). Pure-Luau **Ion v0.2** (**1.71x**, zero build step) beats Ion v0.1 (**1.92x**), Blink (**2.88x**) by 1.68x, and Zap (**3.55x**) by 2.08x.
- **Satset Static vs Moving:** Matched semantics (`shareRepeats = false`) keeps static and moving ratios aligned for every adapter (`Ion v0.2 AOT` 1.00x vs 1.00x, `Blink` 3.36x vs 3.28x in `--codegen`), confirming no repeat-caching shortcuts.
- **Wire size wins on upstream schemas:** Ion v0.2's automatic 1-bit boolean array bitpacking cuts raw wire bytes by **7.8x** on `blink/booleans_1000` (128,000 B vs 1,003,000 B for Blink and Zap) and `satset/booleans_*` (25,600 B vs 200,600 B). Automatic struct bit-header hoisting also trims wire size on `blinkblox/world_stream_50` (137,500 B vs Blink's 146,500 B), `courier/schedule_64msg` (16,683 B vs Blink's 17,002 B and Zap's 17,796 B), and `netray/car_4800_batched40` (138,664 B vs Zap's 157,864 B).
- **Completeness:** ByteNet 0.4.3 lacks tagged-union support (`50/51`, `courier/tagged_unions` unsupported). Packet 1.0.0 enforces an 8,000-byte per-player upload budget and drops 12 large upload bursts (`39/51`). Incomplete or unsupported rows take a consistent 10x DNF cap penalty matching Track A alongside their completion counters.

<details>
<summary>Full 51-case Track C breakdown (`--codegen -O2`, median time per workload)</summary>

#### Blink / QuickNet (1,000 events/tick)

| Case | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `blink/entities_1000/upload` | **9.87 ms** | 17.64 ms | 12.13 ms | 33.14 ms | 48.99 ms | 46.73 ms | limit (>8 KB) | 14.06 ms |
| `blink/entities_1000/download` | **7.29 ms** | 16.09 ms | 11.81 ms | 31.80 ms | 48.42 ms | 47.28 ms | 58.78 ms | 6.30 ms |
| `blink/booleans_1000/upload` | 6.35 ms | **6.15 ms** | 7.84 ms | 34.33 ms | 62.75 ms | 46.06 ms | limit (>8 KB) | 5.95 ms |
| `blink/booleans_1000/download` | **5.38 ms** | 5.60 ms | 8.31 ms | 33.82 ms | 62.61 ms | 46.82 ms | 44.57 ms | 5.01 ms |

#### Satset Static (200 events/tick, constant payload)

| Case | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `satset/single_static/upload` | **21.8 µs** | 28.6 µs | 24.6 µs | 40.8 µs | 41.3 µs | 77.6 µs | 134 µs | 22.1 µs |
| `satset/single_static/download` | **18.1 µs** | 30.5 µs | 37.5 µs | 55.8 µs | 57.5 µs | 76.5 µs | 126 µs | 11.7 µs |
| `satset/mixed_static/upload` | **65.4 µs** | 149 µs | 143 µs | 151 µs | 230 µs | 448 µs | limit (>8 KB) | 58.8 µs |
| `satset/mixed_static/download` | **66.0 µs** | 145 µs | 153 µs | 160 µs | 247 µs | 455 µs | 344 µs | 44.2 µs |
| `satset/entities_static/upload` | **1.83 ms** | 3.27 ms | 2.50 ms | 6.56 ms | 9.81 ms | 9.53 ms | limit (>8 KB) | 2.05 ms |
| `satset/entities_static/download` | **1.58 ms** | 3.35 ms | 2.50 ms | 6.69 ms | 10.07 ms | 9.41 ms | 11.44 ms | 1.33 ms |
| `satset/booleans_static/upload` | 1.25 ms | **1.18 ms** | 1.69 ms | 7.89 ms | 13.65 ms | 9.78 ms | limit (>8 KB) | 1.20 ms |
| `satset/booleans_static/download` | **1.22 ms** | 1.25 ms | 1.73 ms | 8.13 ms | 12.97 ms | 9.92 ms | 9.36 ms | 1.04 ms |
| `satset/strings_static/upload` | 2.14 ms | 2.10 ms | **2.10 ms** | 2.96 ms | 5.76 ms | 969.88 ms | limit (>8 KB) | 1.83 ms |
| `satset/strings_static/download` | **1.99 ms** | 2.12 ms | 2.07 ms | 2.99 ms | 5.52 ms | 997.54 ms | 2.71 ms | 1.77 ms |
| `satset/vectors_static/upload` | **305 µs** | 335 µs | 1.28 ms | 2.04 ms | 3.17 ms | 3.16 ms | limit (>8 KB) | 268 µs |
| `satset/vectors_static/download` | **279 µs** | 319 µs | 1.28 ms | 2.02 ms | 3.29 ms | 3.09 ms | 2.75 ms | 227 µs |

#### Satset Moving (200 events/tick, rotating `PayloadVariants`)

| Case | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `satset/single_moving/upload` | **22.0 µs** | 28.7 µs | 24.3 µs | 40.9 µs | 42.0 µs | 74.8 µs | 130 µs | 22.6 µs |
| `satset/single_moving/download` | **18.4 µs** | 31.1 µs | 37.8 µs | 54.1 µs | 60.0 µs | 78.7 µs | 127 µs | 11.7 µs |
| `satset/mixed_moving/upload` | **66.9 µs** | 152 µs | 148 µs | 156 µs | 230 µs | 440 µs | limit (>8 KB) | 61.5 µs |
| `satset/mixed_moving/download` | **58.4 µs** | 150 µs | 153 µs | 165 µs | 258 µs | 455 µs | 346 µs | 50.0 µs |
| `satset/entities_moving/upload` | **2.65 ms** | 4.29 ms | 3.16 ms | 10.76 ms | 11.75 ms | 11.67 ms | limit (>8 KB) | 3.61 ms |
| `satset/entities_moving/download` | **2.63 ms** | 3.70 ms | 3.47 ms | 7.80 ms | 11.46 ms | 11.71 ms | 12.86 ms | 1.70 ms |
| `satset/booleans_moving/upload` | **1.61 ms** | 2.00 ms | 1.89 ms | 8.39 ms | 14.39 ms | 13.32 ms | limit (>8 KB) | 1.75 ms |
| `satset/booleans_moving/download` | **1.19 ms** | 1.29 ms | 1.80 ms | 8.81 ms | 13.38 ms | 10.71 ms | 9.41 ms | 1.25 ms |
| `satset/strings_moving/upload` | **2.29 ms** | 2.39 ms | 2.40 ms | 3.30 ms | 5.66 ms | 816.94 ms | limit (>8 KB) | 2.17 ms |
| `satset/strings_moving/download` | **2.23 ms** | 2.33 ms | 2.36 ms | 3.17 ms | 5.62 ms | 964.79 ms | 3.11 ms | 2.07 ms |
| `satset/vectors_moving/upload` | **289 µs** | 292 µs | 1.27 ms | 2.02 ms | 3.29 ms | 3.13 ms | limit (>8 KB) | 237 µs |
| `satset/vectors_moving/download` | 315 µs | **282 µs** | 1.30 ms | 2.06 ms | 3.23 ms | 3.12 ms | 2.80 ms | 241 µs |

#### BlinkBlox, Relay, VirtualNet, NetRay-Compile, Courier, and Lync

| Case | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `blinkblox/many_events_128` | **237 µs** | 388 µs | 749 µs | 1.03 ms | 1.04 ms | 817 µs | 1.41 ms | 135 µs |
| `blinkblox/crowd_broadcast_50` | **2.10 ms** | 7.07 ms | 3.14 ms | 14.56 ms | 16.42 ms | 12.79 ms | 22.41 ms | 2.40 ms |
| `blinkblox/unreliable_input` | **38.0 µs** | 83.8 µs | 65.0 µs | 139 µs | 134 µs | 125 µs | 197 µs | 30.1 µs |
| `blinkblox/world_stream_50` | **926 µs** | 2.63 ms | 1.65 ms | 3.02 ms | 3.15 ms | 3.86 ms | 4.95 ms | 704 µs |
| `relay/tiny_steady_c2s` | **78.4 µs** | 129 µs | 129 µs | 111 µs | 104 µs | 160 µs | 278 µs | 47.6 µs |
| `relay/state_steady_c2s` | **80.4 µs** | 124 µs | 164 µs | 147 µs | 149 µs | 203 µs | 370 µs | 52.6 µs |
| `relay/state_burst_c2s` | **42.3 µs** | 67.9 µs | 91.3 µs | 89.5 µs | 161 µs | 138 µs | 206 µs | 32.0 µs |
| `relay/state_broadcast_8p` | **295 µs** | 415 µs | 624 µs | 997 µs | 922 µs | 816 µs | 1.32 ms | 213 µs |
| `virtualnet/tiny_200` | **22.0 µs** | 28.4 µs | 31.2 µs | 44.0 µs | 34.8 µs | 78.9 µs | 127 µs | 22.4 µs |
| `virtualnet/small_200` | **59.3 µs** | 118 µs | 94.3 µs | 102 µs | 120 µs | 244 µs | 221 µs | 42.1 µs |
| `virtualnet/medium_100` | **59.6 µs** | 109 µs | 118 µs | 134 µs | 190 µs | 366 µs | 223 µs | 47.4 µs |
| `virtualnet/large_32` | **58.5 µs** | 88.0 µs | 131 µs | 172 µs | 268 µs | 330 µs | 208 µs | 50.5 µs |
| `virtualnet/frame_entity_200` | **31.0 µs** | 94.4 µs | 88.2 µs | 135 µs | 171 µs | 222 µs | 279 µs | 28.2 µs |
| `netray/car_4800_batched40` | **2.29 ms** | 4.34 ms | 3.18 ms | 4.03 ms | 5.49 ms | 7.18 ms | 7.48 ms | 1.64 ms |
| `netray/state_sparse_s2c` | **440 µs** | 893 µs | 799 µs | 1.30 ms | 1.43 ms | 1.76 ms | 2.71 ms | 376 µs |
| `netray/state_changing_s2c` | **429 µs** | 898 µs | 785 µs | 1.27 ms | 1.40 ms | 1.75 ms | 2.64 ms | 372 µs |
| `courier/schedule_8msg` | **153 µs** | 318 µs | 334 µs | 290 µs | 327 µs | 403 µs | 497 µs | 104 µs |
| `courier/schedule_64msg` | **311 µs** | 638 µs | 643 µs | 663 µs | 798 µs | 1.04 ms | 1.20 ms | 209 µs |
| `courier/tagged_unions` | **46.4 µs** | 80.6 µs | 209 µs | 91.3 µs | 99.5 µs | unsupported | 339 µs | 31.2 µs |
| `lync/empty_flush_1000` | **29.2 µs** | 29.7 µs | 70.7 µs | 33.5 µs | 31.2 µs | 87.0 µs | 317 µs | 19.5 µs |
| `lync/empty_event_200` | **29.9 µs** | 34.3 µs | 96.4 µs | 45.2 µs | 32.6 µs | 74.3 µs | 109 µs | 25.7 µs |
| `lync/fanout_10p` | **67.1 µs** | 139 µs | 121 µs | 231 µs | 233 µs | 196 µs | 310 µs | 50.9 µs |
| `lync/motion_burst_200` | **34.1 µs** | 121 µs | 77.5 µs | 158 µs | 201 µs | 218 µs | 312 µs | 43.3 µs |

</details>

## Track A: Matched-Semantics Speed (`-O2` Interpreter & `--codegen -O2`)

Every workload uses freshly mutating inputs per tick (no repeat-sharing tricks). Each `(adapter, row)` runs in a fresh isolated `luau` process across 3 passes with randomized ordering. Values show median time per burst (lower is faster).

### Track A (`-O2` Interpreter)

| Case | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `single_u8/upload` | **28.4 µs** | 35.8 µs | 38.2 µs | 39.9 µs | 39.6 µs | 75.4 µs | 126 µs | 36.1 µs |
| `single_u8/download` | **27.0 µs** | 38.9 µs | 52.5 µs | 50.7 µs | 57.0 µs | 77.9 µs | 129 µs | 36.6 µs |
| `mixed_game_frame/upload` | **14.8 µs** | 28.4 µs | 29.0 µs | 21.5 µs | 29.4 µs | 42.1 µs | 50.1 µs | 14.8 µs |
| `mixed_game_frame/download` | **13.8 µs** | 27.7 µs | 32.8 µs | 23.8 µs | 31.7 µs | 42.7 µs | 51.1 µs | 14.7 µs |
| `entities_frame/upload` | **144 µs** | 310 µs | 232 µs | 241 µs | 384 µs | 497 µs | 533 µs | 191 µs |
| `entities_frame/download` | **131 µs** | 292 µs | 232 µs | 244 µs | 386 µs | 500 µs | 572 µs | 194 µs |
| `mixed_burst/upload` | **125 µs** | 260 µs | 213 µs | 146 µs | 231 µs | 475 µs | limit (>8 KB) | 140 µs |
| `mixed_burst/download` | **112 µs** | 238 µs | 218 µs | 166 µs | 251 µs | 499 µs | 370 µs | 144 µs |
| `entities_burst/upload` | **3.92 ms** | 7.04 ms | 5.65 ms | 6.48 ms | 9.72 ms | 12.29 ms | limit (>8 KB) | 3.65 ms |
| `entities_burst/download` | **3.62 ms** | 6.60 ms | 5.63 ms | 6.49 ms | 9.97 ms | 12.21 ms | 13.88 ms | 3.68 ms |
| `booleans_burst/upload` | **4.56 ms** | 5.40 ms | 7.55 ms | 8.69 ms | 12.62 ms | 14.24 ms | limit (>8 KB) | 7.72 ms |
| `booleans_burst/download` | **4.39 ms** | 5.09 ms | 7.43 ms | 8.79 ms | 12.99 ms | 14.25 ms | 14.58 ms | 7.85 ms |
| `strings_burst/upload` | **2.70 ms** | 3.05 ms | 2.86 ms | 3.05 ms | 5.53 ms | 858.93 ms | limit (>8 KB) | 2.52 ms |
| `strings_burst/download` | **2.40 ms** | 2.97 ms | 2.89 ms | 3.07 ms | 5.56 ms | 857.11 ms | 3.46 ms | 2.50 ms |
| `vectors_burst/upload` | **1.51 ms** | 1.56 ms | 1.56 ms | 1.89 ms | 3.26 ms | 3.36 ms | limit (>8 KB) | 2.10 ms |
| `vectors_burst/download` | **1.25 ms** | 1.35 ms | 1.58 ms | 1.92 ms | 3.22 ms | 3.39 ms | 3.02 ms | 2.11 ms |
| **Geomean (`-O2` interpreter)** | **1.00x** | 1.54x | 1.56x | 1.55x | 2.31x | 5.66x | 4.41x (11/16) | 1.25x |

### Track A (`--codegen -O2`)

| Case | Ion v0.2 (AOT) | Ion v0.2 | Ion v0.1 | Blink 0.18.9 | Zap 0.6.29 | ByteNet 0.4.3 | Packet 1.0.0 | raw buffer |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `single_u8/upload` | **22.3 µs** | 28.6 µs | 23.7 µs | 41.1 µs | 40.0 µs | 75.7 µs | 126 µs | 22.0 µs |
| `single_u8/download` | **18.8 µs** | 30.7 µs | 36.5 µs | 53.8 µs | 58.0 µs | 78.1 µs | 127 µs | 11.8 µs |
| `mixed_game_frame/upload` | **9.1 µs** | 19.0 µs | 20.0 µs | 23.6 µs | 31.9 µs | 37.3 µs | 47.2 µs | 8.2 µs |
| `mixed_game_frame/download` | **7.8 µs** | 16.3 µs | 21.0 µs | 29.1 µs | 36.0 µs | 37.3 µs | 48.0 µs | 8.2 µs |
| `entities_frame/upload` | **54.0 µs** | 145 µs | 94.4 µs | 259 µs | 391 µs | 405 µs | 480 µs | 68.2 µs |
| `entities_frame/download` | **48.7 µs** | 110 µs | 100 µs | 259 µs | 394 µs | 418 µs | 517 µs | 64.6 µs |
| `mixed_burst/upload` | **70.3 µs** | 157 µs | 163 µs | 154 µs | 234 µs | 443 µs | limit (>8 KB) | 59.5 µs |
| `mixed_burst/download` | **60.1 µs** | 153 µs | 159 µs | 169 µs | 274 µs | 464 µs | 358 µs | 51.2 µs |
| `entities_burst/upload` | **2.31 ms** | 3.81 ms | 3.47 ms | 7.28 ms | 10.85 ms | 10.65 ms | limit (>8 KB) | 2.71 ms |
| `entities_burst/download` | **1.93 ms** | 3.83 ms | 3.51 ms | 7.18 ms | 10.75 ms | 11.69 ms | 13.03 ms | 1.60 ms |
| `booleans_burst/upload` | **1.78 ms** | 2.25 ms | 2.47 ms | 9.37 ms | 13.24 ms | 9.97 ms | limit (>8 KB) | 1.80 ms |
| `booleans_burst/download` | **1.66 ms** | 1.75 ms | 2.43 ms | 9.08 ms | 12.92 ms | 9.99 ms | 9.59 ms | 1.59 ms |
| `strings_burst/upload` | 2.36 ms | 2.38 ms | **2.32 ms** | 3.20 ms | 5.65 ms | 924.76 ms | limit (>8 KB) | 2.18 ms |
| `strings_burst/download` | **2.16 ms** | 2.52 ms | 2.41 ms | 3.22 ms | 5.80 ms | 901.32 ms | 3.15 ms | 2.03 ms |
| `vectors_burst/upload` | 307 µs | **303 µs** | 1.27 ms | 2.03 ms | 3.26 ms | 3.14 ms | limit (>8 KB) | 275 µs |
| `vectors_burst/download` | **307 µs** | 317 µs | 1.32 ms | 1.98 ms | 3.23 ms | 3.11 ms | 2.86 ms | 270 µs |
| **Geomean (`--codegen -O2`)** | **1.00x** | 1.59x | 1.90x | 3.33x | 4.83x | 10.20x | 7.04x (11/16) | 0.95x |

Bold cells highlight the fastest networking library in each row (excluding the hand-tuned `raw buffer` theoretical floor). Packet 1.0.0 enforces an 8,000-byte per-player upload budget and drops the five largest upload bursts (`11/16` completed; dropped rows take a 10x DNF cap penalty matching `bench/chart.py`, applied consistently across Track A and Track C).

## Track B: Compressed Networking Pareto (`--codegen -O2`)

Track B measures the dimensions that govern real game networks: wire bytes, encode + decode CPU cost, 900 B unreliable UDP MTU entity packing, multi-player fanout, Wire v0.2 batch framing (`sendMany`), zero-allocation view decoding (`onView`), RPC latency, and hostile decode defense. Offline Zstd-L1 sizes approximate Roblox's RakNet/Zstd transport on the same packets.

### 100-Entity Snapshot, 10%-Dirty Delta, and 900 B Unreliable MTU

All variants (including Ion v0.2 and Ion v0.2 AOT) are measured end-to-end through full network send/flush/deliver framing, with one-time input preparation performed outside timed loops.

| Variant | Snap Raw | Snap Zstd-L1 | Snap Enc + Dec | Delta (10% Dirty) | Delta Enc + Dec | 900 B MTU | MTU Enc + Dec |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Ion v0.2 (AOT)** | 2,953 B | 1,609 B | **25.2 µs** | **105 B** (84 B Zstd) | **7.1 µs** | 69 ents | **10.1 µs** |
| **Ion v0.2 (AOT SoA Cols)** | **2,769 B** | **746 B** | 30.0 µs | 2,769 B (full) | 29.8 µs | - | - |
| **Ion v0.2 (AOT SoA)** | **2,769 B** | **746 B** | 38.1 µs | **105 B** (84 B Zstd) | **7.1 µs** | **76 ents** | 19.1 µs |
| **Ion v0.2 (SoA+deltaID)** | **2,769 B** | **746 B** | 84.8 µs | **105 B** (84 B Zstd) | 15.1 µs | **76 ents** | 44.1 µs |
| **Ion v0.2 (bit-hoisted)** | 2,953 B | 1,609 B | 104.7 µs | **105 B** (84 B Zstd) | 15.3 µs | 69 ents | 42.8 µs |
| Blink 0.18.9 | 4,153 B | 1,895 B | 116.5 µs | 4,153 B (full) | 117.4 µs | 52 ents | 40.6 µs |
| Zap 0.6.29 | 3,553 B | 1,798 B | 146.1 µs | 3,553 B (full) | 139.2 µs | 52 ents | 52.2 µs |
| ByteNet 0.4.3 | 4,153 B | 1,838 B | 151.5 µs | 4,153 B (full) | 164.9 µs | 52 ents | 55.9 µs |
| Packet 1.0.0 | 4,203 B | 1,805 B | 187.9 µs | 4,203 B (full) | 190.2 µs | 52 ents | 65.4 µs |
| Ion v0.1 (bitflags+f16) | 3,052 B | 1,650 B | 284.1 µs | 3,052 B (full) | 283.0 µs | 64 ents | 95.5 µs |
| raw buffer (floor) | 2,952 B | 1,670 B | 21.4 µs | 103 B (80 B Zstd) | 4.1 µs | 69 ents | 9.5 µs |

When clients read snapshot fields directly via zero-row-allocation `onView` (`snapshot_view_100`), **Ion v0.2 (AOT)** decodes 100 entities in **7.2 µs** (17.1 µs total encode + decode, versus 14.0 µs / 3.7 µs decode for hand-written `raw buffer` `onView`) and **Ion v0.2 (AOT SoA)** decodes 100 entities in **13.0 µs** at **746 B Zstd-L1**.

### Broadcast Fanout, Bulk Batch (`sendMany`), RPC, and Hostile Decode Defense (`--codegen -O2`)

| Adapter | `fanout_32` | `fanout_100` | `bulk_batch_1000` | `rpc_lookup` | `hostile_decode` (600 bad frames) |
| --- | ---: | ---: | ---: | ---: | --- |
| **Ion v0.2 (AOT)** | 4.0 µs | 10.2 µs | **10.4 µs** (1,004 B `sendMany`) | 2.2 µs | **1.3 µs** (`leaked=0/600`) |
| **Ion v0.2** | **3.3 µs** | **9.2 µs** | **10.4 µs** (1,004 B `sendMany`) | 2.6 µs | 2.0 µs (`leaked=0/600`) |
| Ion v0.1 | 8.3 µs | 23.5 µs | 175.6 µs (2,000 B) | 2.8 µs | 15.4 µs (`leaked=0/600`) |
| Blink 0.18.9 | 16.5 µs | 47.7 µs | 271.0 µs (2,000 B) | 2.9 µs | 57.7 µs (**`leaked=200/600`**) |
| Zap 0.6.29 | 15.8 µs | 50.5 µs | 326.6 µs (2,000 B) | **2.1 µs** | 59.2 µs (**`leaked=200/600`**) |
| ByteNet 0.4.3 | 5.9 µs | 14.4 µs | 379.5 µs (2,000 B) | unsupported | 15.7 µs (**`leaked=200/600`**) |
| Packet 1.0.0 | 6.0 µs | 14.9 µs | 642.8 µs (2,000 B) | 20.2 µs | 1.4 µs (`leaked=0/600`) |
| raw buffer (floor) | 1.6 µs | 4.7 µs | 9.9 µs (1,004 B `sendMany`) | 0.1 µs | 0.5 µs (`leaked=0/600`) |

Hostile frames are built dynamically from each adapter's real emitted wire packets (valid prefix + trailing garbage, truncated payloads, injected `NaN` floats, corrupt lengths, and unknown IDs) and evaluated over a dedicated 600-frame counting window (`100` passes × `6` frames) separated from warmup. Blink, Zap, and ByteNet dispatch the valid prefix event before encountering the trailing corruption, leaking 200 callbacks across the 600 hostile frames, whereas Ion's zero-`pcall` atomic server `decodeSafe` rejects the entire frame in 1.3–2.0 µs with `leaked=0/600`.

## GC, Memory Churn, and Leak Check

Measured serially in fresh isolated processes (one adapter at a time, separate from timed CPU passes) across 200 mixed bursts (accumulating positive per-burst `gcinfo()` deltas so incremental sweeps cannot hide churn) and 10 create/traffic/destroy cycles (`--codegen -O2`):

| Adapter | Churn (200 bursts) | Live Heap (32 peers) | Retained KB | Steady Leak / Cycle | GC Collect | GC Live Trace |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Ion v0.2 (AOT)** | 1,469 KB | **501 KB** | 837 KB\* | **0.00 KB** | 191 µs | 209 µs |
| **Ion v0.2** | **1,453 KB** | 1,344 KB | **0 KB** | 0.10 KB | 162 µs | 183 µs |
| Ion v0.1 | 1,516 KB | 2,031 KB | **0 KB** | 0.10 KB | 107 µs | 295 µs |
| Blink 0.18.9 | 2,003 KB | 1,776 KB | 1 KB | **0.00 KB** | 156 µs | 187 µs |
| Zap 0.6.29 | 2,105 KB | 713 KB | 1 KB | **0.00 KB** | 145 µs | 150 µs |
| ByteNet 0.4.3 | 1,816 KB | 987 KB | **0 KB** | 0.10 KB | **57.7 µs** | **141 µs** |
| Packet 1.0.0 | 1,875 KB | 1,319 KB | 2 KB | **0.00 KB** | 109 µs | 201 µs |
| raw buffer (floor) | 1,361 KB | 361 KB | 0 KB | **0.00 KB** | 53.8 µs | 36.2 µs |

\*`Ion v0.2 (AOT)` lazy-loads its compiled module on first `createPair` call, so `Retained KB` includes the one-time compiled module load while `Steady Leak / Cycle` remains `0.00 KB`.

## Parallel Luau Crossover Lab (Roblox Studio)

Standalone `luau` runs single-threaded, so Actor scaling cannot be measured honestly outside Roblox Studio. Ion ships a dedicated Studio benchmark place (`parallel.project.json` + `bench/parallel/`) that compares Serial (0 Actors) against 2, 4, and 8 Actors across:

- Outbound per-player spatial interest culling + `Ion.soa` frame encoding + sharded `SharedTable` outbox drain (16 to 100 players × 128 to 1,024 entities).
- Inbound raw-buffer atomic `decodeSafe` + validation bursts (4 to 64 concurrent client bursts).

Build and run in Roblox Studio:

```sh
rojo build parallel.project.json -o parallel.rbxl
```

Open `parallel.rbxl` in Studio and press Run (F8) to print exact per-workload crossover ratios on your CPU. As a rule of thumb, keep single-threaded `Ion.net` (zero Actor overhead) for standard per-frame events and small broadcasts; opt into `Ion.createPool` + `Ion.createOutbox` + `{ parallel = true }` when per-tick culling, encoding, or inbound decode work exceeds roughly 1 ms on the main thread.

## Reproducing the benchmarks

The [`.github/workflows/benchmarks.yml`](.github/workflows/benchmarks.yml) workflow runs the full benchmark suite on pushes to `main` (when `src/`, `tools/`, `bench/`, or `rokit.toml` change) and on manual `workflow_dispatch`. It publishes the four SVGs (`upstream.svg`, `chart.svg`, `chart-small.svg`, `pareto.svg`) and JSON datasets (`results.json`, `memory.json`, `pareto.json`, `upstream.json`) to the orphan `assets` branch plus workflow artifacts. Generated `bench/*.svg` and `bench/*.json` files are ignored on `main`.

To run locally, the runner auto-fetches pinned upstream commits for Blink, Zap, ByteNet, Packet, and Satset fixtures into `bench/.cache/` and compiles Ion v0.2 AOT bindings automatically.

```sh
# Mandatory 64-check contract verification only
python3 bench/benchmark.py --verify

# Full 8-adapter suite across Track A, Track B, Track C (all 8 external suites), and GC (--codegen -O2)
python3 bench/benchmark.py --passes 3 --aa-check --flag "--codegen -O2"

# Primary -O2 bytecode interpreter verification across all tracks
python3 bench/benchmark.py --passes 3 --flag=-O2 --out-prefix o2_ --no-chart

# Re-render light/dark SVGs from existing JSON artifacts
python3 bench/chart.py
```

### Environment and methodology

All measurements run on Linux x86_64 (AMD Ryzen 7 5800X) using Luau `0.750.0` (pinned in `rokit.toml`). Track A and Track C launch one isolated `luau` process per `(adapter, case)`, while Track B launches one isolated `luau` process per `(adapter, pass)` (executing that adapter's Pareto variants inside the process), so heap fragmentation, JIT code cache, and GC state never bleed across libraries. The GC and memory suite runs serially (one process at a time) so heap and GC timings never contend for CPU cores or allocator locks.

Track A and Track C both apply a consistent 10x DNF cap penalty (`MAX_REL = 10.0`) to resource-limited or unsupported rows alongside explicit `done/total` completion counts. `hostile_decode` constructs malformed packets dynamically from each adapter's real wire packets and evaluates an explicit 600-frame hostile window separated from warmup while asserting `leaked = 0` on strict atomic adapters. Running with `--aa-check` executes an identical-adapter A/A check (`blink` vs `blink`) to measure baseline timing jitter (median 1.11%, max 2.34% on microsecond frame rows) and writes calibrated drift metadata to the report JSON (avoiding `aaNoise: null` mismatches). Offline Zstd-L1 sizes are computed in Python via `zstandard` at level 1 on real emitted wire packets to approximate Roblox's RakNet/Zstd transport without claiming exact engine wire bytes.
