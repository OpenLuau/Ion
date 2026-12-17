# Working with Ion

Ion is a Roblox and Luau networking library. Start with the [getting started guide](https://openluau.org/ion/guide/getting-started) and the [API reference](https://openluau.org/ion/api/Ion) (authored in `luaudocs.toml` and `.luaudocs/`). For runtime or tooling work, jump to [Changing Ion](#changing-ion). Run all commands from the repository root.

## Evaluate and install

Check whether the project already uses a networking or serialization layer before adding Ion. Ion handles typed schemas, binary codecs, columnar SoA, copy-on-write deltas, batched channel delivery, and RPCs over two remotes per network. It does not manage persistent storage, player permissions, or rate limits.

Inspect [default.project.json](default.project.json) for the standalone `Ion.rbxm` root model packaging `src/`. Projects that only need standalone codecs without remotes or Heartbeat scheduling can build [serializer.project.json](serializer.project.json), which exposes `serializer/init.luau` and the six codec submodules (`Codecs`, `Cursor`, `Plan`, `Safety`, `SoA`, `Delta`). Do not copy CLI, benchmark, or test scripts into a game.

To verify a checkout locally without Studio, run `lune run tools/check`. To build the Roblox models, run `rojo build default.project.json -o Ion.rbxm` or `rojo build serializer.project.json -o IonCodecs.rbxm`.

## Using Ion in a game

1. Search for an existing network definition with `Ion.net`, `Ion.toServer`, `Ion.toClient`, or `Ion.rpc` before adding channels. Check both peers before renaming a channel or changing its payload types.
2. Define each protocol once in a shared ModuleScript in `ReplicatedStorage`. Require it on the server at startup, and register client listeners before sending initial ready signals.
3. All channel and controller functions use dot-call syntax (no `self` parameter), so local hoisting like `local sendMove = net.Move.send` works directly.

| Intent | Declaration | Sender and receiver |
| --- | --- | --- |
| Client sends to server | `Ion.toServer(c1?, ..., c8?, settings?)` | Client `ch.send(...)` -> server `ch.on(fn)` or `ch.onAsync(fn)` |
| Server sends to clients | `Ion.toClient(c1?, ..., c8?, settings?)` | Server `ch.send(p, ...)`, `ch.broadcast(...)`, `ch.sendList(list, ...)`, `ch.sendExcept(p, ...)` -> client `ch.on(fn)` or `ch.onAsync(fn)` |
| Client calls server RPC | `Ion.rpc(reqCodec, resCodec, settings?)` | Client `ch.call(req, timeout?) -> res` -> server `ch.handle(function(player, req) return res end)` |

Validate game authority in every server handler. Ion validates every inbound client frame atomically before invoking any callback, but a valid wire buffer only proves the payload matches its schema, not that the player is allowed to act.

Use `ch.on` for short, non-yielding listeners and `ch.onAsync` for listeners that yield (runs on pooled coroutines). Always pass an explicit timeout to `ch.call(req, timeout)` and wrap calls in `pcall`. Only the network owner should call `net.destroy()`, which disconnects remotes, cancels pending RPCs, and blocks further sends.

For optional full-network AOT codegen, separate the schema factory into a self-contained module:

```luau
-- Schema.luau (executed in Lune without Roblox game globals)
return function(Ion)
	return {
		SelectSlot = Ion.toServer(Ion.u8),
		Inventory = Ion.toClient(Ion.array(Ion.u16, 64)),
		Lookup = Ion.rpc(Ion.u16, Ion.bool),
	}
end
```

```luau
-- Protocol.luau
local Ion = require(script.Parent.Ion)
local schema = require(script.Parent.Schema)(Ion)

return Ion.net("Inventory", schema, {
	compiled = require(script.Parent.Compiled),
})
```

Compile with `lune run tools/ion compile path/to/Schema.luau`. Omit `{ compiled = ... }` to run pure-Luau Ion v0.2 with zero build step. Both paths produce bit-for-bit identical wire bytes. See `.luaudocs/guide/aot-cli.md` (published at `https://openluau.org/ion/guide/aot-cli`) for CLI flags and CI checks.

## Choosing a delivery and compression path

Messages batch into recycled peer cursors by default and flush each Heartbeat, on overflow, or when you call `net.flush()`. Pass `{ immediate = true }` on a channel or network only when a message cannot wait for the next Heartbeat.

Outbound writes trust Luau `--!strict` types by default while enforcing frame size limits. Pass `{ validate = true }` on `Ion.net` to enable runtime outbound type and bounds checks with atomic cursor rollback on error. Pass `{ stats = true }` to populate `net.stats()` counters (disabled by default for zero overhead).

For bandwidth-heavy state, combine the built-in compression layers before inventing custom packing:

- **Bit-header hoisting:** `Ion.struct` automatically packs `bool`, `opt` flags, `bits(n)`, and small `enum` fields into a leading bit-header.
- **Quantized spatial codecs:** Use `Ion.vec3f16`, `Ion.vec3Q(step, packed?)`, `Ion.rot32`, `Ion.rot48`, and `Ion.cframeQ(posCodec, rotCodec?)` when full `f32` precision is unnecessary.
- **Columnar snapshots:** Use `Ion.soa(Entity, { max = ..., delta = { "id" } })` (row output) or `Ion.soaColumns(Entity, ...)` (column-table output) to group identical fields contiguously for Zstd compression.
- **Copy-on-write deltas:** Wrap `struct`, `map`, or `keyedArray` codecs with `Ion.delta(codec, { epsilon = ... })` so unchanged records emit zero bytes and receivers clone only modified subtables.

Bound all strings in bytes and all arrays in elements. Reliable frames cap at 65,536 B and unreliable frames cap at 960 B (use `{ unreliable = true }` with a sequence number for replaceable snapshots).

## Changing Ion

### Module map

| Module | Responsibility |
| --- | --- |
| `src/init.luau` | Root public API, Luau New Solver type functions (`Infer`, `InferStruct`, `InferEnum`, `Channels`), `Ion.net`, `toServer`, `toClient`, `rpc` |
| `src/Codecs.luau` | Primitives, quantized spatial codecs, combinators (`struct`, `opt`, `tagged`, `array`, `fixedArray`, `map`, `keyedArray`), `encode`, `decode`, `decodeSafe` |
| `src/Cursor.luau` | Recycled growing write cursors, LEB128 varint/zigzag, `f16`, `rot32`/`rot48` quaternion packing |
| `src/Instances.luau` | Opt-in `Ion.inst` codec; references travel in one list beside the batched frame |
| `src/Plan.luau` | Deterministic canonical struct layout planner shared by runtime codecs and AOT codegen |
| `src/Safety.luau` | `LIMITS` presets (`NET`, `UNRELIABLE`, `STANDALONE`), bounds, item, string, depth, and padding checks |
| `src/SoA.luau` | Columnar Structure-of-Arrays transposition (`Ion.soa`, `Ion.soaColumns`) and delta-coded integer columns |
| `src/Delta.luau` | Copy-on-write diff and patch codecs (`Ion.delta`) for `struct`, `map`, and key-addressed `keyedArray` |
| `src/Network.luau` | Channel registry, handshake (`ion/0.2|...`), batched per-peer queues, atomic server validation, single-pass client decode, RPCs, stats, teardown |
| `src/Transport.luau` | Roblox `RemoteEvent`, `UnreliableRemoteEvent`, `RunService.Heartbeat`, and `Players` lifecycle bridge |
| `src/Parallel.luau` | Optional 3-layer Parallel Luau Actor pools, `SharedTable` outboxes, `frameCodec`, and worker message bridges (with portable fallbacks) |
| `src/Dispatch.luau` | Pooled coroutine runner used by `ch.onAsync` |
| `serializer/init.luau` | Standalone codec entrypoint packaged by `serializer.project.json` |
| `tools/generator.luau` | Codec and layout AOT code emitter |
| `tools/soaDeltaGen.luau` | AOT code emitter for `Ion.soa`, `Ion.soaColumns`, and `Ion.delta` |
| `tools/netGenerator.luau` | Full-network AOT emitter (`Compiled.create`) |
| `tools/ion.luau` | Lune CLI (`compile`, `check`, `-o`, `--force`, `--strict`) |

### Engineering invariants

- Keep `src/` standalone with zero external runtime dependencies. Only `src/Transport.luau` and `src/Parallel.luau` (guarded with portable fallbacks) touch Roblox services and instances.
- Preserve strict Luau New Solver inference across `src/init.luau`, `serializer/init.luau`, and `tests/TypeContracts.luau`. Keep `any` confined to dynamic codec boundaries.
- Treat wire bytes, canonical struct field order, channel IDs, handshake strings, and limits as a shared protocol contract. Any change to `src/Plan.luau`, `src/Codecs.luau`, `src/SoA.luau`, `src/Delta.luau`, or `src/Network.luau` must maintain 100% bit-for-bit parity between runtime and AOT output (`tests/aot_parity.luau`).
- Test exact limits, one-over limits, truncation, trailing bytes, non-canonical varints, non-zero padding bits, and NaN/Inf floats. A malformed final event in a frame must drop the entire frame with zero leaked callbacks.
- Never hand-edit generated AOT fixtures. Regenerate them with `lune run tools/ion compile tests/fixtures/Schema.luau -o tests/fixtures/Compiled.luau`.

### Verification table

Run every applicable check from the repository root before opening a PR or committing (mirrored in `.github/workflows/ci.yml`):

| Scope | Command |
| --- | --- |
| Runtime, codecs, New Solver types, and AOT wire parity (`-O2` and `--codegen -O2`) | `lune run tools/check -- --require-types` |
| Generated fixture freshness | `lune run tools/ion check tests/fixtures/Schema.luau -o tests/fixtures/Compiled.luau` |
| CLI behavior and safety checks | `python3 tools/test_cli.py` |
| Python benchmark and pipeline unit tests | `python3 -m unittest discover -s tests` |
| 64-check multi-adapter benchmark contract gate | `python3 bench/benchmark.py --verify` |
| Luau formatting | `stylua --check .` |

For Roblox-only types (`CFrame`, `Color3`, `Vector2`, `Vector3`) and Rojo builds, see [CONTRIBUTING.md](CONTRIBUTING.md#studio-checks).

## Performance changes

Follow the benchmark workflow in [BENCHMARKS.md](BENCHMARKS.md#reproducing-the-benchmarks). Run CPU benchmarks one at a time on a quiet machine, verify both `-O2` interpreter and `--codegen -O2` native codegen, and report both absolute medians and normalized ratios. Do not commit experimental benchmark artifacts or built `.rbxm`/`.rbxl` files.
