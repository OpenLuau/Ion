# Gameplay performance

[Five-library comparison](../BENCHMARKS.md) · [Parallel Luau](#parallel-luau-in-studio) · [Compiler output](#compiler-output)

## Headless revision check

**The two archived charts came from runs with different timing baselines.** In the earlier chart, a bar at 3.01× meant Blink took 3.01 times Ion's upload time. The 1× bar resets to the fastest complete mean in each run. Use absolute times and an interleaved control to compare revisions.

| All 28 bursts, geometric mean of medians | 96bfff1 archive | fd9a443 archive | Change in time |
|---|---:|---:|---:|
| Ion | 530.43 µs | 732.15 µs | +38.0% |
| Blink | 1,612.01 µs | 2,115.00 µs | +31.2% |
| Zap | 2,108.46 µs | 2,831.86 µs | +34.3% |
| ByteNet | 7,917.25 µs | 10,640.57 µs | +34.4% |

Recover each CSV with `git show <revision>:bench/results.csv`. All four libraries with complete scores slowed between sessions. Neither archive records CPU clocks, core assignment, temperature or background load, so the data cannot identify the machine-level cause.

### Same-process comparison

For each suite and direction, the same native Luau process timed both revisions with their own generated bindings, a second copy of the current configuration, and two settings variants. Each case used the same prepared inputs, two warmups and 20 measured samples per round. Five rounds gave **100 samples per case and configuration**. Library order rotated within each round. No Studio or network calls were timed.

| Configuration | Upload µs | Download µs | All 28 µs |
|---|---:|---:|---:|
| Earlier Ion (96bfff1) | 559.20 | 617.30 | 587.53 |
| Current Ion (fd9a443) | 548.44 | 592.89 | **570.24** |
| Current Ion, identical copy | 550.59 | 602.51 | 575.96 |
| Current Ion, ordinary client Fire | 567.78 | 595.36 | 581.41 |
| Current Ion, adaptive allocation | 567.22 | 611.80 | 589.09 |

Current Ion took **2.9% less time** overall and led the old version in all five rounds. Its identical copy took 1.0% longer overall. The median absolute gap between their per-case medians was 1.4%, with a 90th percentile of 3.3%. Individual bursts varied more, with typical relative median absolute deviation of 8.2%. These are empirical noise estimates, not statistical cutoffs.

Three case medians increased. Satset moving entity uploads took 6.6% longer in aggregate and were slower in four rounds. The largest change was on receive (1,900 → 2,030 µs). Blink static boolean downloads took 6.0% longer and were slower in three rounds, mostly on send (4,129 → 4,386 µs). Satset moving entity downloads rose 2.8%, close to the 2.6% gap between identical copies in that case. Component medians need not add to the total median.

**Follow-up on the two largest changes.** Four fresh rounds of 50 samples each isolated just those cases. Static boolean downloads measured 2,896.10 → 2,884.85 µs and moving entity uploads 2,429.25 → 2,421.35 µs. Both changes were under 0.4% in the opposite direction. Pairing each runtime with the other revision’s generated bindings produced no consistent explanation. The larger slowdowns did not reproduce in isolation. Keep the mixed-workload results when evaluating a game that sends several payload types.

### Choosing one configuration

The preliminary screen used nine measured bursts per case and a single configuration across both directions. Lower times are better. The [published comparison](../BENCHMARKS.md) uses fresh samples, with no per-event switches or discarded rounds.

| Compiled configuration | Geometric mean µs |
|---|---:|
| Checked, batched, synchronous, repeat sharing, bound client sender | **556.46** |
| Same with ordinary client Fire | 568.61 |
| Same with adaptive allocation | 586.09 |
| Same with scheduled callbacks | 855.58 |
| Trusted server writes, sharing off | 924.56 |
| Checked writes, sharing off | 951.09 |
| Immediate checked sends, sharing off | 1,159.29 |

Repeat sharing dominates the static cases. On moving data alone, checked sends without sharing took 619.58 µs versus 630.14 µs with sharing in the screen. Measure with your own inputs. Use synchronous callbacks only for short work that never yields. Scheduled callbacks use immediate coroutine resumption in this harness.

## Gameplay scenarios against 96bfff1

The table below preserves the initial 15-pass trial. A separate 25-pass rerun measured **1.255×** overall. The request and coroutine-listener slowdowns reversed to 1.089× and 1.066× speedups. The 32 KiB join payload took 7.2% longer on the rerun. These scenarios use a different workload mix and do not contribute to the five-library score.

The four-group geometric mean improved **1.233×**. Fanout led at 2.082×, followed by Payloads at 1.051×, Bursts at 1.031× and Small at 1.025×. Exclude the three all-player broadcasts and the equal-case mean of the other 27 is **1.032×**. A request and reply took 11% longer and a single coroutine listener took 9% longer. Retest these paths if they dominate your game.

For an unchanged queued `FireAll`, the server now hands one frame to the Roblox broadcast remote at flush. At 100 peers this changed 100 transport calls to one with the same 500 aggregate payload bytes. A private append still splits the queue to keep private data local. The fanout rows measure server Luau work with a reused mock roster, excluding real engine calls, delivery and client decoding. The 15.16× result applies only to that CPU work.

The original [28 bursts](../BENCHMARKS.md) were essentially flat in a separate Ion-only control. The geometric mean of median burst times was 738.61 µs before and 741.00 µs after (+0.32%). Static changed from 646.93 to 651.22 µs and moving from 881.38 to 880.25 µs. We ran the same checked, compiled, repeat-sharing configuration in both orders with 20 measured samples per revision and case.

### Reproduce

```sh
python tools/scenarios.py --against 96bfff1 --passes 15 --out scenarios.csv
```

Run from a Git checkout with the baseline revision, Lune and Luau on PATH. Use only trusted revisions because the tool runs their generator and runtime. The [harness](../bench/Scenarios.luau) uses the same [schema](../bench/TrafficSchema.luau) with each revision's generator. Native Luau (`--codegen -O2`) runs base, current, current, base in separate processes. Each rotates case order with two warmups and 15 timed samples. Results are medians over 30 samples per version. Each sample averages many iterations and checks delivery counts and checksums. The coroutine cases resume immediately. Other non-fanout traffic loops back in memory.

Times are **µs per scenario iteration**. Speedup divides baseline by current, so below 1× is slower. Compute the geometric mean within each group, then across the four groups. Small differences vary between runs and machines.

| Group | Scenario | Before | After | Speedup |
|---|---|---:|---:|---:|
| Bursts | Batch listener | 8.069 | 8.151 | 0.990× |
| Bursts | Bulk actions | 6.899 | 5.895 | 1.170× |
| Bursts | Changing with sharing | 7.061 | 6.938 | 1.018× |
| Bursts | Changing without sharing | 4.979 | 5.011 | 0.994× |
| Bursts | Coroutine inventory | 49.245 | 51.314 | 0.960× |
| Bursts | Frozen repeat | 12.813 | 11.918 | 1.075× |
| Bursts | Individual actions | 7.673 | 7.816 | 0.982× |
| Bursts | Unreliable overflow | 47.797 | 44.306 | 1.079× |
| Fanout | 32 personalized | 14.500 | 13.178 | 1.100× |
| Fanout | Except sender | 5.246 | 5.525 | 0.950× |
| Fanout | Public then private | 5.925 | 5.742 | 1.032× |
| Fanout | Round update 100 | 8.665 | 0.572 | 15.156× |
| Fanout | Round update 32 | 3.006 | 0.552 | 5.450× |
| Fanout | Round update 8 | 1.099 | 0.573 | 1.917× |
| Fanout | Team of 16 | 3.369 | 3.393 | 0.993× |
| Payloads | Flags plain | 3.167 | 2.692 | 1.176× |
| Payloads | Inventory compiled | 8.164 | 8.023 | 1.018× |
| Payloads | Inventory plain | 25.322 | 22.840 | 1.109× |
| Payloads | Join data 32 KiB | 54.582 | 55.352 | 0.986× |
| Payloads | Mixed chat and score | 9.507 | 9.203 | 1.033× |
| Payloads | Movement unreliable | 6.798 | 6.499 | 1.046× |
| Payloads | Reliable overflow | 32.404 | 32.323 | 1.003× |
| Small | Coroutine listener | 1.434 | 1.566 | 0.916× |
| Small | Empty tick | 0.140 | 0.114 | 1.231× |
| Small | Long ID | 0.856 | 0.870 | 0.984× |
| Small | No subscribers | 0.755 | 0.727 | 1.038× |
| Small | Request and reply | 1.793 | 1.990 | 0.901× |
| Small | Score immediate | 0.407 | 0.383 | 1.063× |
| Small | Score queued | 0.752 | 0.698 | 1.077× |
| Small | Three listeners | 0.913 | 0.890 | 1.026× |

## Parallel Luau in Studio

Use [Actor routing](API.md#parallel-batch-processing) for expensive independent work. Serial won the two smallest trials. Eight Actors won the two largest. Moving a one-item batch to another VM costs more than a short loop.

| Batches × observers × candidates | Serial ms | 2 Actors | 4 Actors | 8 Actors | Best |
|---|---:|---:|---:|---:|---|
| 4 × 1 × 16 | 0.0544 | 0.3135 | 0.3181 | 0.3285 | Serial |
| 16 × 8 × 128 | 0.6373 | 0.8669 | 0.8022 | 0.9221 | Serial |
| 16 × 16 × 512 | 3.0197 | 2.5665 | 1.9205 | 1.6977 | 1.78× |
| 32 × 32 × 1024 | 30.2158 | 17.4232 | 10.5203 | 7.1292 | 4.24× |

Build `rojo build parallel.project.json -o IonParallel.rbxl`, open it in Studio and press Play. Look for `IONPAR done` in Output. The [trial](../bench/parallel/InterestTest.server.luau) loops real Ion frames through an in-memory transport on one server. Workers are ready before timing. Each `FireMany` produces one run. Serial and parallel paths [filter nearby entities and encode visible IDs](../bench/parallel/Interest.luau) and check the sum of output lengths. Input sizes are benchmark constants. Bound them on the server in a real game.

Each cell is the median wall time from first send to final completion over 15 rotated trials after two warmups. This includes encoding, serial decoding, dispatch, worker message copies and synchronization. It excludes startup, network latency and real client activity. Measure on your target devices before picking a pool size.

## Compiler output

Static Luau 0.742 `luau-compile -O2` statistics for Windows x64 and ARM64 count emitted instructions across all branches. These are separate from the timing runtime and do not measure instructions executed per event or ARM hardware speed. Use `--text`, `--codegenir`, `--codegenasm` and `--codegennull --record-stats=function --stats-file=stats.json` separately with `--target=x64_ms` or `--target=a64`.

| Network function | Bytecode before → after | x64 | ARM64 |
|---|---:|---:|---:|
| append | 244 → 234 | 4683 → 4468 | 3098 → 2974 |
| receive | 728 → 697 | 17478 → 16274 | 11928 → 11079 |
| decodeFrame | 590 → 575 | 9088 → 8565 | 6793 → 6361 |
| deliverRun | 131 → 131 | 3203 → 3203 | 2181 → 2181 |
| bindRuns | 62 → 38 | 1235 → 859 | 838 → 584 |
| Invoke | 146 → 107 | 3592 → 2944 | 2261 → 1845 |
| bindSender | 190 → 235 | 3692 → 4591 | 2720 → 3330 |
| flush | 62 → 81 | 1397 → 1840 | 852 → 1098 |
| drain | 193 → 203 | 5114 → 5355 | 3142 → 3276 |

Reusing the parsed frame header and removing duplicate dispatch work shrank decoding. The checked bulk byte writer packs an ID and value into one 16-bit write. The query writer shares work with ordinary sends. Some cost moved into helpers. Sender setup, broadcast handling and the client flush specialization add code, and the full runtime did not uniformly shrink. The table includes both directions of change.
