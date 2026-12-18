<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/ion-logo-dark.svg">
    <img src="docs/assets/ion-logo-light.svg" width="240" alt="OpenLuau Ion">
  </picture>
</p>
<p align="center">Type-safe binary networking for Roblox and Luau. One module, no required build step.</p>
<p align="center">
  <a href="https://github.com/OpenLuau/Ion/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/OpenLuau/Ion/ci.yml?branch=main&label=CI"></a>
  <a href="https://github.com/OpenLuau/Ion/actions/workflows/benchmarks.yml"><img alt="Benchmarks" src="https://img.shields.io/github/actions/workflow/status/OpenLuau/Ion/benchmarks.yml?branch=main&label=Benchmarks"></a>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/github/license/OpenLuau/Ion"></a>
</p>
<p align="center">
  <a href="https://openluau.org/ion/">Docs</a> ·
  <a href="https://openluau.org/ion/api/Ion">API</a> ·
  <a href="https://openluau.org/ion/guide/aot-cli">AOT CLI</a> ·
  <a href="https://openluau.org/ion/guide/benchmarks">Benchmarks</a> ·
  <a href="https://openluau.org/ion/tools/benchmarks/">Explorer</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

Ion packs typed Luau schemas into binary buffers over two shared remotes per network: one `RemoteEvent` for reliable traffic and one `UnreliableRemoteEvent` for lossy updates. Define channels once in plain Luau to get Luau New Solver type inference on both sides, automatic Heartbeat batching, and atomic server validation before any listener runs. When a hot schema needs lower CPU cost, an optional compiler generates a wire-identical Luau module from the same layout planner.

## Quick start

Download `Ion.rbxm` from [Releases](https://github.com/OpenLuau/Ion/releases) and place it in `ReplicatedStorage`, map `src/` directly with [Rojo](https://rojo.space/), or build the model locally:

```sh
rojo build default.project.json -o Ion.rbxm
```

Add a shared `ModuleScript` beside `Ion` at `ReplicatedStorage/Net`:

```luau
--!strict
local Ion = require(script.Parent.Ion)

local Ability = Ion.enum({
	Dash = true,
	Shield = true,
})

return Ion.net("Combat", {
	Cast = Ion.toServer(Ability),
	Cooldown = Ion.toClient(Ability, Ion.u8),
})
```

Send from a client `LocalScript` in `StarterPlayerScripts`:

```luau
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Net = require(ReplicatedStorage.Net)

Net.Cooldown.on(function(skill, seconds)
	print(skill, seconds)
end)

-- Misspelling "Dash" as "Dahs" fails typechecking before Play.
Net.Cast.send("Dash")
```

Handle on the server in `ServerScriptService`:

```luau
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Net = require(ReplicatedStorage.Net)

local duration = { Dash = 2, Shield = 5 }
local busy: { [Player]: boolean } = {}

Net.Cast.onAsync(function(player, skill)
	if busy[player] then
		return
	end
	busy[player] = true

	local seconds = duration[skill]
	Net.Cooldown.send(player, skill, seconds)

	task.wait(seconds)
	busy[player] = nil
end)
```

Your code sends `"Dash"`, and Ion writes its numeric ID in **2 bytes** before Roblox transport overhead (1 byte for the channel header, 1 byte for the ability). Use `onAsync` for handlers that yield and `on` for non-yielding handlers. On connect, clients check a schema handshake (`ion/0.2|...`) and reject mismatched definitions immediately.

## What is in Ion

- **[Events and RPCs](https://openluau.org/ion/guide/networking)** share two remotes per network (`RemoteEvent` and `UnreliableRemoteEvent`). Mark short-lived updates as unreliable and use `Ion.rpc` for request/response calls.
- **[Heartbeat batching](https://openluau.org/ion/guide/networking#wire-v0-2-batching-sendmany)** queues sends into recycled peer cursors until the next Heartbeat, overflow, or `net.flush()`. Single-codec channels also expose `sendMany`, `broadcastMany`, `onBatch`, and zero-row-allocation `onView`.
- **[Atomic server validation](https://openluau.org/ion/guide/networking#safety-and-trust-boundaries)** checks the full client buffer (bounds, canonical varints, zero padding, finite floats, item and depth limits) before any listener runs (`0/600` leaked callbacks on malformed frames). Pass `{ validate = true }` for runtime outbound checks or `{ stats = true }` for per-channel counters.
- **[Built-in codecs](https://openluau.org/ion/guide/codecs)** handle integers, floats, varints, bitfields, enums, structs, tagged unions, `Vector3`, `CFrame`, and `Color3`, usable inside `Ion.net` or standalone via `Ion.encode` and `Ion.decodeSafe`.
- **[Dot-call API](https://openluau.org/ion/api/Ion)** keeps channel and controller functions free of `self`, so hoisting `local sendCast = Net.Cast.send` works without closures.
- **[Optional Parallel Luau](https://openluau.org/ion/guide/parallel-luau)** adds zero overhead to single-threaded networks. Opt-in `frameCodec`, sharded `SharedTable` outboxes, and Actor pools are available when needed; stick to the default single-threaded path in Studio until Actor fanout duplicate entries are resolved.

## Compression

`Ion.struct` sorts fields deterministically and packs `bool`, `opt` presence bits, `bits(n)`, and small `enum` values into a leading bit-header automatically. `Ion.array(Ion.bool)` packs booleans to 1 bit per element.

For high-rate snapshots, `Ion.soa` and `Ion.soaColumns` transpose homogeneous struct arrays into contiguous per-field columns with optional zigzag-delta coding. In a Studio test sending 1,024 `Ion.u8` heights at 20 Hz, median client receive dropped from **189.2 KB/s** (number table) to **21.7 KB/s** with `Ion.array(Ion.u8, 1024)` (**88.5% less**, matching a 21.65 KB/s hand-packed buffer). On a 100-entity snapshot, `Ion.soaColumns` with AOT brings Zstd-L1 wire size to **746 B** in **30.0 µs** encode + decode (`--codegen -O2`) and fits **76 entities** into a 900 B unreliable packet.

`Ion.delta` wraps `struct`, `map`, or `keyedArray` codecs so unchanged subtrees write zero bytes and receivers share unchanged tables with the baseline. On a 100-entity tick with 10% changed entities, framed wire size is **105 B** raw (**84 B** Zstd-L1) in **7.1 µs**. See the [Compression guide](https://openluau.org/ion/guide/compression) for full examples.

## Optional AOT compiler

Pure-Luau Ion needs no build step. If profiling shows a hot network taking too much CPU time, move the channel table into a schema factory module:

```luau
-- ReplicatedStorage/Schema.luau (runs in Lune without Roblox globals)
return function(Ion)
	return {
		Ready = Ion.toServer(Ion.bool),
		Move = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true }),
		Score = Ion.toClient(Ion.u32, Ion.u8),
		Lookup = Ion.rpc(Ion.u16, Ion.bool),
	}
end
```

Compile it with [Lune](https://lune-org.github.io/docs/) and pass the generated module to `Ion.net`:

```sh
lune run tools/ion compile path/to/Schema.luau -o path/to/Compiled.luau
```

```luau
local Compiled = require(ReplicatedStorage.Compiled)
local schema = require(ReplicatedStorage.Schema)(Ion)
local net = Ion.net("Arena", schema, { compiled = Compiled })
```

Runtime and compiled builds share the same canonical layout planner (`src/Plan.luau`) and emit identical wire bytes, so you can compile only the server without changing clients. See the [AOT CLI guide](https://openluau.org/ion/guide/aot-cli) for `--strict`, `--force`, and CI `check` usage.

## Benchmarks

[![Track C: External Competitor Benchmark Suites](https://raw.githubusercontent.com/OpenLuau/Ion/assets/upstream.svg)](BENCHMARKS.md)

Shorter bars mean less processing time. Track C runs 51 workloads across eight published Luau networking suites (Blink/QuickNet, Satset static and moving, BlinkBlox, Relay, VirtualNet, NetRay-Compile, Courier, and Lync) over 3 isolated passes with matched semantics (`shareRepeats = false`) and strict server validation (`0/600` leaked callbacks). Under `--codegen -O2`, Ion v0.2 AOT leads all 9 suite groups at `1.00x` (`raw buffer` ceiling `0.82x`, Ion v0.2 runtime `1.71x`, Blink `2.88x`, Zap `3.55x`). It also leads all 9 groups under the `-O2` interpreter.

[![Track A Summary: matched-semantics moving speed](https://raw.githubusercontent.com/OpenLuau/Ion/assets/chart-small.svg)](BENCHMARKS.md)

On Track A's 16 moving workloads under `--codegen -O2`, Ion v0.2 AOT measures `1.00x` (`raw buffer` `0.95x`, Ion v0.2 runtime `1.59x`, Ion v0.1 `1.90x`, Blink `3.33x`, Zap `4.83x`).

| Measurement (`--codegen -O2`) | Ion v0.2 runtime | Ion v0.2 AOT | Reference |
| :--- | ---: | ---: | :--- |
| Bulk batch (`sendMany`, 1,000 events) | 1,004 B | 1,004 B / 10.4 µs | `raw buffer` 9.9 µs, Blink 271 µs, Zap 327 µs |
| Hostile malformed frames (batch of 6) | 2.0 µs | 1.3 µs | `0/600` leaked callbacks in separate 600-frame test |
| Live heap (16 networks, 32 peers) | 1,345 KB | 501 KB | `0.00 KB` steady leak (190.8 µs collect / 209.2 µs trace) |

Charts and JSON data are regenerated by [`.github/workflows/benchmarks.yml`](.github/workflows/benchmarks.yml) on the `assets` branch. See [BENCHMARKS.md](BENCHMARKS.md), the [Benchmarks guide](https://openluau.org/ion/guide/benchmarks), or the interactive [Benchmarks Explorer](https://openluau.org/ion/tools/benchmarks/) for the Track B Pareto frontier, full 51-case tables, and reproduction commands.

## Status

Ion v0.2 is tested in CI against Luau 0.750.0 (`-O2` and `--codegen -O2`), Luau New Solver (`0E/0W`), and Rojo (`default.project.json`, `serializer.project.json`, `tests.project.json`, `parallel.project.json`).
