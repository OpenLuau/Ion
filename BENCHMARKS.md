# Networking benchmarks

[Raw samples](bench/results.csv) · [Harness](bench/Upstream.luau) · [Reproduce the chart](#reproduce-the-chart)

![Geometric means for client uploads and server downloads](docs/assets/summary.svg)

**Ion led both directions** with the lowest median in 26 of 28 cases. Blink took 2.98× as long on uploads and 3.08× on downloads by geometric mean.

**How often does your data change?** Across both directions, Blink took 4.73× as long on static inputs and 1.67× as long on moving inputs. Ion can send one identical payload with a repeat count and reuse its decoded value. Every logical event still invokes its callback. The moving rows better represent frequently changing updates.

Zap led Satset SingleValue (static upload) at 16.50 µs versus Ion’s 17.65 µs. Zap led Satset SingleValue (moving upload) at 17.55 µs versus Ion’s 17.75 µs. The tables round to the nearest microsecond. See [timing variation](#timing-variation) for the spread across rounds.

For 30 more scenarios, the previous Ion build and a serial versus parallel Studio trial, see [Gameplay performance](docs/Performance.md).

## What goes into each burst?

The runner loads the upstream payload factories directly. It preserves sends per frame and replaces the original Studio loops with a fixed number of headless samples.

| Suite | Sends per burst | Data in each send |
|---|---:|---|
| [Blink](https://github.com/1Axen/blink/tree/86b04ef50101fea622f7b701eaf936924040e5cd/benchmark/src/shared/benches) | 1,000 | 100 entities with six byte fields each, or 1,000 true booleans |
| [Satset](https://github.com/bookek/satset/tree/41f6894fa2f0ac2f5c5ff609808736a951179dcb/benchmarks/src/shared/benches) | 200 | One byte, one mixed player record, 100 entities, 1,000 randomized booleans, 100 short strings or 100 vectors |

**Static** repeats the same input. **Moving** uses Satset’s [per-frame and per-send changes](https://github.com/bookek/satset/blob/41f6894fa2f0ac2f5c5ff609808736a951179dcb/benchmarks/src/shared/PayloadVariants.luau). Mixed includes ID, health, name, position, velocity, running state, animation and team. Satset supplies workloads only.

Tables show **median milliseconds per burst**. The fastest complete result in each row is bold. Treat small differences as noise until repeated on your hardware.

## Client → server

Both suites ship this direction. [Packet’s receiver](https://github.com/KashTheKing/library/blob/32376378c512a26ec0612cacd4d7031dfe33e3d2/packages/src/Packet/init.luau#L565-L569) drops buffers that put a player over its 8,000-byte budget. Only the single-byte cases fit. DNF means no callbacks arrived for that burst. Packet has no upload mean.

<!-- upload -->
| Source / payload | Variant | Ion | Blink | Zap | ByteNet | Packet |
|---|---|---:|---:|---:|---:|---:|
| Blink / Entities | static | **6.101** | 38.880 | 47.931 | 49.152 | DNF |
| Blink / Booleans | static | **4.159** | 22.563 | 36.155 | 50.082 | DNF |
| Satset / SingleValue | static | 0.018 | 0.026 | **0.016** | 0.054 | 0.102 |
| Satset / SingleValue | moving | 0.018 | 0.026 | **0.018** | 0.056 | 0.109 |
| Satset / Mixed | static | **0.066** | 0.134 | 0.146 | 1.183 | DNF |
| Satset / Mixed | moving | **0.101** | 0.131 | 0.153 | 1.155 | DNF |
| Satset / Entities | static | **1.095** | 7.003 | 8.002 | 8.089 | DNF |
| Satset / Entities | moving | **3.319** | 6.462 | 8.391 | 9.458 | DNF |
| Satset / Booleans | static | **0.683** | 4.433 | 6.836 | 9.213 | DNF |
| Satset / Booleans | moving | **3.224** | 5.520 | 7.719 | 10.143 | DNF |
| Satset / Strings | static | **0.145** | 2.802 | 2.764 | 1,339.927 | DNF |
| Satset / Strings | moving | **2.615** | 3.514 | 3.252 | 1,601.969 | DNF |
| Satset / Vectors | static | **0.472** | 1.608 | 2.028 | 3.079 | DNF |
| Satset / Vectors | moving | **0.870** | 1.584 | 2.436 | 3.514 | DNF |
<!-- upload -->

[View the upload chart](docs/assets/upload.svg)

## Server → one client

This extra comparison reverses the same 14 bursts. All five libraries delivered every message.

<!-- download -->
| Source / payload | Variant | Ion | Blink | Zap | ByteNet | Packet |
|---|---|---:|---:|---:|---:|---:|
| Blink / Entities | static | **5.934** | 38.444 | 54.422 | 49.550 | 65.139 |
| Blink / Booleans | static | **4.312** | 23.899 | 54.422 | 52.910 | 44.388 |
| Satset / SingleValue | static | **0.033** | 0.054 | 0.066 | 0.074 | 0.120 |
| Satset / SingleValue | moving | **0.029** | 0.046 | 0.056 | 0.061 | 0.106 |
| Satset / Mixed | static | **0.084** | 0.180 | 0.249 | 1.267 | 0.321 |
| Satset / Mixed | moving | **0.120** | 0.158 | 0.221 | 1.124 | 0.286 |
| Satset / Entities | static | **1.218** | 6.491 | 11.258 | 9.369 | 12.088 |
| Satset / Entities | moving | **3.011** | 7.429 | 9.787 | 8.720 | 13.206 |
| Satset / Booleans | static | **0.676** | 4.732 | 10.345 | 9.646 | 8.792 |
| Satset / Booleans | moving | **2.817** | 6.626 | 11.908 | 10.054 | 8.688 |
| Satset / Strings | static | **0.159** | 2.455 | 3.080 | 1,462.033 | 3.037 |
| Satset / Strings | moving | **1.987** | 2.596 | 3.153 | 2,061.705 | 2.867 |
| Satset / Vectors | static | **0.456** | 1.459 | 2.405 | 2.718 | 2.273 |
| Satset / Vectors | moving | **0.722** | 1.392 | 2.352 | 2.744 | 2.284 |
<!-- download -->

[View the download chart](docs/assets/download.svg)

**Why are ByteNet strings so slow?** Each burst writes 20,000 strings. ByteNet 0.4.3 calls `dyn_alloc` for [every string](https://github.com/ffrostfall/ByteNet/blob/d8262827b573efad10593c7d1dae451a78fe98b5/src/dataTypes/string.luau). Its [buffer writer](https://github.com/ffrostfall/ByteNet/blob/d8262827b573efad10593c7d1dae451a78fe98b5/src/process/bufferWriter.luau#L40-L49) allocates and copies the buffer even when it has space. Those timings count in the mean.

## Timing variation

Each round shows the geometric mean of case medians in **µs per burst**, across both directions. Compare rounds within a row. Packet's mean covers only its 16 completed cases. The directional scores above require all 14 cases.

<!-- noise -->
| Library | Complete cases | Typical variation | Round 1 | Round 2 | Round 3 |
|---|---:|---:|---:|---:|---:|
| Ion | 28/28 | 14.2% | 666.0 | 510.8 | 485.4 |
| Blink | 28/28 | 15.1% | 1,958.0 | 1,540.2 | 1,421.3 |
| Zap | 28/28 | 13.1% | 2,593.7 | 1,998.2 | 1,898.4 |
| ByteNet | 28/28 | 12.4% | 9,173.7 | 7,468.1 | 7,164.9 |
| Packet | 16/28 | 13.4% | 2,356.7 | 1,811.4 | 1,704.7 |
<!-- noise -->

Typical variation is the median across cases of each case’s median absolute deviation divided by its median time, using all 30 samples. It measures burst-to-burst variation. The [revision and settings audit](docs/Performance.md#headless-revision-check) compares identical copies of Ion to estimate how much scores can move with no code change.

All five libraries ran faster in the third round than in the first. Blink took 2.94×, 3.02× and 2.93× as long as Ion across the three rounds. The published 3.03× combines all 30 measurements **before** taking each case median, so it can fall outside the range of round scores.

## Method

The published samples use Ion runtime `fd9a443`. The CSV records that revision’s measurements. Rerun the comparison for timings of later checkouts.

- **Timing.** Windows x64, Intel Core Ultra 7 255H, Luau `--codegen -O2`. Three rounds run each suite and direction in fresh processes, reversing suite and direction order in round two. Inputs use seed 0. Libraries share prepared inputs and rotate through all five positions twice per round. Two warmups per case and round check values and order. Each round then measures ten bursts and checks callback counts. Passes 1–10, 11–20 and 21–30 identify the rounds in the CSV.
- **Score.** Add send and receive times within each burst, then take the median. Divide by the fastest completed median in that row. Take the geometric mean of all 14 ratios per library and divide by the best complete mean in that direction. Each row weighs equally. A 1.31× score means 31% more time.
- **Scope.** One sender and one receiver use reliable events. The timer covers encoding, flushing to in-memory remotes, decoding and callback dispatch. Spawn and defer run immediately. Compilation, input generation, network transit, engine compression and scheduling delays are excluded. The two endpoints share one machine. These are stress tests, not frame-rate or player-capacity estimates.

| Library | Configuration |
|---|---|
| Ion | [Matching schema](bench/Schema.luau), all eight bindings compiled, checked writes, `batch`, `sync` and `shareRepeats` enabled. Client sends use `:Sender()`. Server sends use `:FireClient()`. |
| Blink 0.18.9 and [Zap 0.6.29](https://github.com/red-blox/zap/releases/tag/v0.6.29) | Generated from each suite’s definitions with manual flushing. Only output paths, flush control and the mirrored direction change. |
| ByteNet 0.4.3 | Packet API with heartbeat flush. Both peers share the negotiated packet ID and field order locally. |
| [Packet 1.0.0](https://github.com/KashTheKing/library/tree/32376378c512a26ec0612cacd4d7031dfe33e3d2/packages/src/Packet) | Suphi’s Packet via `kashtheking/packet` with heartbeat flush and default limits. |

### Ion settings

```luau
local net = Ion.create("Game", events, {
    compiled = require(storage.Compiled),
    batch = true,
    sync = true,
    shareRepeats = true,
})
```

Use matching bindings and settings on both peers. Keep synchronous listeners short and non-yielding. Treat shared values as read-only. This test uses one send per input, with no changes to the upstream payloads. Warmups can establish repeat references for later uploads. The CSV records the actual buffer bytes for each burst.

## Reproduce the chart

Run from Ion’s root with Git, Python 3.10+, Lune (tested with 0.10.5), native-capable Luau and Zap 0.6.29 on PATH. Keep these checkouts clean.

```sh
git clone https://github.com/1Axen/blink.git ../blink
git -C ../blink checkout 86b04ef50101fea622f7b701eaf936924040e5cd
git clone https://github.com/bookek/satset.git ../satset
git -C ../satset checkout 41f6894fa2f0ac2f5c5ff609808736a951179dcb
git clone https://github.com/ffrostfall/ByteNet.git ../ByteNet
git -C ../ByteNet checkout d8262827b573efad10593c7d1dae451a78fe98b5
git clone https://github.com/KashTheKing/library.git ../packet-library
git -C ../packet-library checkout 32376378c512a26ec0612cacd4d7031dfe33e3d2

python tools/benchmark.py --blink ../blink --satset ../satset --bytenet ../ByteNet --packet ../packet-library
python tools/chart.py
```

Use `--zap PATH` or `LUAU_BIN` for local executables. For a quick check, add `--rounds 1 --passes 1 --out ../trial.csv`. The chart command expects the default three rounds of ten passes in `bench/results.csv` and refreshes the tables and SVGs. Update hardware and result commentary when publishing another run.

Luau executable SHA-256 for this run was `d3871f5bf6e4ac6b8ce994039416b1619fb00b5e2d8c9bc48ea11436d49bb3b0`.
