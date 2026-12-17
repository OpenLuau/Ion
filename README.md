<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/ion-logo-dark.svg">
    <img src="docs/assets/ion-logo-light.svg" width="240" alt="OpenLuau Ion">
  </picture>
</p>
<p align="center"><strong>Pack tight. Verify safe. Go fast.</strong></p>
<p align="center">Compressed, type-safe networking for Roblox and Luau. One flat module, zero required build tools.</p>
<p align="center">
  <a href="https://github.com/OpenLuau/Ion/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/OpenLuau/Ion/ci.yml?branch=main&label=CI&style=for-the-badge"></a>
  <a href="https://github.com/OpenLuau/Ion/actions/workflows/benchmarks.yml"><img alt="Benchmarks" src="https://img.shields.io/github/actions/workflow/status/OpenLuau/Ion/benchmarks.yml?branch=main&label=Benchmarks&style=for-the-badge"></a>
  <a href="docs/API.md#networks-and-channels"><img alt="Remotes · 2 per network" src="https://img.shields.io/badge/Remotes-2_per_network-0088FF?style=for-the-badge"></a>
  <a href="BENCHMARKS.md"><img alt="Luau · New Solver Strict" src="https://img.shields.io/badge/Luau-New_Solver_Strict-3355FF?style=for-the-badge"></a>
  <a href="LICENSE"><img alt="License · MIT" src="https://img.shields.io/github/license/OpenLuau/Ion?style=for-the-badge"></a>
</p>
<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="docs/API.md">API</a> ·
  <a href="docs/cli.md">AOT CLI</a> ·
  <a href="BENCHMARKS.md">Benchmarks</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

Ion packs typed Luau schemas into compact binary buffers over two shared remotes per network (one `RemoteEvent` for reliable traffic and one `UnreliableRemoteEvent` for lossy snapshots). You declare schemas once in plain Luau, get full Luau New Solver type inference on both peers, and pay zero external codegen overhead to get started. When you want peak CPU throughput on hot paths, an optional full-network AOT compiler generates a wire-identical compiled module from the same layout planner.

- **Flat, zero-dependency API:** All codecs (`Ion.u16`, `Ion.f16`, `Ion.vec3Q`, `Ion.rot32`, `Ion.struct`, `Ion.soa`, `Ion.delta`) and networking primitives (`Ion.net`, `Ion.toServer`, `Ion.toClient`, `Ion.rpc`) live on one module with dot-call functions (`ch.send`, `ch.on`, `net.flush`).
- **Automatic wire compression:** Structs hoist booleans, optional flags, and small enums into a shared 32-bit bit-header register. Boolean arrays auto-bitpack to 1 bit per element. Columnar `Ion.soa` and copy-on-write `Ion.delta` cut snapshot traffic by 2.5x to 40x.
- **Honest trust boundaries:** Server inbound frames always run full atomic `decodeSafe` validation (bounds, canonical varints, zero padding bits, finite floats, item and depth budgets) before any listener runs (`leaked = 0`). Client inbound frames decode server traffic in a single bounds-safe pass. Outbound sends trust Luau `--!strict` types by default with opt-in `{ validate = true }` for runtime send checks and `{ stats = true }` for telemetry.
- **Batched per Heartbeat and Wire v0.2 batch opcode:** Messages append into recycled, bounded peer cursors (retaining capacity mid-burst and shrinking on quiet flushes) and flush each Heartbeat, on overflow, or on `net.flush()`. Single-codec channels also support `sendMany` / `broadcastMany` / `onBatch` (Wire v0.2 opcode `254`, packing 1,000 events into 1,004 bytes) and zero-row-allocation `onView` streaming decode for `array` and `soa` payloads.
- **Optional 3-layer Parallel Luau:** Single-threaded networks pay zero overhead. When you need multi-core fanout or off-main-thread inbound decode, opt into `Ion.frameCodec`, sharded `SharedTable` outboxes (`Ion.createOutbox`), managed or BYO Actor pools (`Ion.createPool`), and `{ parallel = true }` channels with `Ion.attachWorker`.

## Quick start

Build `Ion.rbxm` with [Rojo](https://rojo.space/) and drop **Ion** into `ReplicatedStorage` (or point your Rojo tree at `src`).

```sh
rojo build default.project.json -o Ion.rbxm
```

Define a shared protocol ModuleScript in `ReplicatedStorage/Protocol`:

```luau
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ion = require(ReplicatedStorage.Ion)

local Score = Ion.struct({
	points = Ion.u32,
	streak = Ion.u8,
	mvp = Ion.bool,
})
export type Score = Ion.Infer<typeof(Score)>

return Ion.net("Arena", {
	Ready = Ion.toServer(Ion.bool),
	Move = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true }),
	Score = Ion.toClient(Score),
	Lookup = Ion.rpc(Ion.u16, Ion.bool),
})
```

Handle events on the server:

```luau
--!strict
local Protocol = require(game:GetService("ReplicatedStorage").Protocol)

Protocol.Ready.on(function(player, ready)
	if ready then
		Protocol.Score.send(player, {
			points = 1200,
			streak = 4,
			mvp = true,
		})
	end
end)

Protocol.Move.onAsync(function(player, seq, pos)
	-- Pooled coroutine callback for handlers that yield
end)

Protocol.Lookup.handle(function(_player, itemId)
	return itemId < 100
end)
```

Subscribe and send from the client:

```luau
--!strict
local Protocol = require(game:GetService("ReplicatedStorage").Protocol)

Protocol.Score.on(function(score)
	print(score.points, score.streak, score.mvp)
end)

Protocol.Ready.send(true)
local owned = Protocol.Lookup.call(42, 5)
```

Ion validates the schema handshake (`ion/0.2|...`) when clients connect and rejects mismatched channel definitions immediately.

## Compression when bandwidth matters

Standard networking libraries send raw row-major records on every tick. Ion includes three composable layers for tight bandwidth budgets:

- **Bit-header hoisting (automatic):** Every `Ion.struct` sorts fields canonically and packs all `bool`, `opt` presence bits, small `enum`, and `bits(n)` fields into a compact leading bit-header before fixed and dynamic payloads.
- **Columnar SoA (`Ion.soa`):** Transposes homogeneous struct arrays into contiguous per-field byte columns with optional zigzag-delta integer coding and full AOT compilation. Accepts either row arrays or native ECS/Jecs column tables (`Ion.soaColumns`). On a 100-entity snapshot, `Ion.soaColumns` with AOT drops Zstd-L1 wire size from 1,895 B (Blink) to **746 B** in **30.0 µs** total encode + decode (`--codegen -O2`, `Ion.soa` rows in 38.1 µs, row-major AOT in **25.2 µs**) and packs **76 entities** into a 900 B unreliable UDP packet (versus 52 for Blink, Zap, ByteNet, and Packet).
- **Copy-on-Write Delta (`Ion.delta`):** Wraps `struct`, `map`, or `keyedArray` codecs (with optional AOT compilation via `Ion.bindDelta`) to encode only modified fields and changed entities. Unchanged subtrees emit zero bytes, and receivers clone only modified tables. On a 100-entity tick with 10% dirty entities, framed wire size drops to **105 B raw (84 B Zstd-L1)** in **7.1 µs** total encode + decode time (`--codegen -O2`).

## Optional wire-identical full-network AOT compiler

Zero-codegen Ion v0.2 runs in pure Luau with no build step. For peak CPU throughput on hot schemas, write a self-contained schema factory module:

```luau
-- Schema.luau (executed in Lune with no Roblox game global)
return function(Ion)
	return {
		Ready = Ion.toServer(Ion.bool),
		Move = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true }),
		Score = Ion.toClient(Ion.u32, Ion.u8),
		Lookup = Ion.rpc(Ion.u16, Ion.bool),
	}
end
```

Compile it with `tools/ion.luau` (writes `<Schema>.compiled.luau` by default, or use `-o`):

```sh
lune run tools/ion compile path/to/Schema.luau -o path/to/Compiled.luau
```

Pass the generated module to `Ion.net`:

```luau
local Compiled = require(ReplicatedStorage.Compiled)
local schema = require(ReplicatedStorage.Schema)(Ion)
local net = Ion.net("Arena", schema, { compiled = Compiled })
```

`Ion.net` delegates directly to `Compiled.create` (flat upvalue cursors, 1-slot hot peer cache, inlined writes, and binary-search event dispatch) with zero wrapper overhead. Both paths consume the exact same canonical layout planner (`src/Plan.luau`) and produce bit-for-bit identical wire bytes, so an AOT server can talk to a runtime-only client without coordination. See [docs/cli.md](docs/cli.md) for `--strict`, `--force`, and CI `check` usage.

## Performance

[![Track C: External Competitor Benchmark Suites](https://raw.githubusercontent.com/OpenLuau/Ion/assets/upstream.svg)](BENCHMARKS.md)

Track C runs all eight published Luau networking benchmark suites (51 upstream workloads from Blink/QuickNet, Satset static and moving, BlinkBlox, Relay, VirtualNet, NetRay-Compile, Courier, and Lync) across 3 isolated passes with matched semantics (`shareRepeats = false`) and strict atomic server inbound validation (`leaked = 0/600`). Under **Luau Native Codegen (`--codegen -O2`)**, **Ion v0.2 (AOT)** sweeps **all 9 of 9 suite groups** at **1.00x** (within **1.22x** of the hand-tuned `raw buffer` ceiling at **0.82x**, **2.88x** faster than Blink, and **3.55x** faster than Zap), while zero-codegen **Ion v0.2** (**1.71x**, zero build step) beats Ion v0.1 (1.92x), Blink (2.88x) by 1.68x, and Zap (3.55x) by 2.08x. Under the **`-O2` bytecode interpreter**, **Ion v0.2 (AOT)** likewise leads all 9 of 9 suites at **1.00x**.

[![Track A Summary: matched-semantics moving speed](https://raw.githubusercontent.com/OpenLuau/Ion/assets/chart-small.svg)](BENCHMARKS.md)

On Track A's 16 moving workloads under **`--codegen -O2`**, **Ion v0.2 (AOT)** leads at **1.00x** (within **1.05x** of the hand-tuned `raw buffer` ceiling at 0.95x, versus zero-codegen Ion v0.2 1.59x, Ion v0.1 1.90x, Blink 3.33x, and Zap 4.83x). On Track B's 1,000-message bulk batch (`bulk_batch_1000`), Wire v0.2 `sendMany` delivers 1,000 events in **1,004 B** and **10.4 µs** (within 1.05x of hand-written `raw buffer` `sendMany` at 9.9 µs, 26x faster than Blink at 271 µs, and 31x faster than Zap at 327 µs). In `hostile_decode`, Ion rejects a batch of six malformed frames in **1.3 µs** (AOT) and **2.0 µs** (runtime). Neither path invoked a callback in a separate **600-frame** test. In the memory benchmark, `Ion v0.2 (AOT)` holds **501 KB** live heap across 16 active 32-player networks (smallest of any networking library, `0.00 KB` steady leak, `190.8 µs` GC collect / `209.2 µs` live trace).

[![Track B 2D Pareto Frontier: Wire Bytes vs CPU](https://raw.githubusercontent.com/OpenLuau/Ion/assets/pareto.svg)](BENCHMARKS.md)

Benchmark charts and JSON artifacts are regenerated automatically by [`.github/workflows/benchmarks.yml`](.github/workflows/benchmarks.yml) and published to the orphan `assets` branch. See [BENCHMARKS.md](BENCHMARKS.md) for the full 51-case external suite breakdown, suite provenance commits, Track A and Track B tables for both `-O2` interpreter and `--codegen -O2`, GC churn and leak numbers, and reproduction instructions.

## Project status

Ion v0.2 (`src/`, `serializer/`, `tools/generator.luau`, `tools/netGenerator.luau`, `tools/ion.luau`, `bench/`) is verified in CI against Luau 0.750.0 (`-O2` and `--codegen -O2`), Luau New Solver (`0E/0W`), and Rojo (`default.project.json`, `serializer.project.json`, `tests.project.json`, `parallel.project.json`).
