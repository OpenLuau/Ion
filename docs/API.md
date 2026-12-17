# Ion v0.2 API Reference

All codecs, combinators, compression wrappers, and network constructors live on the single root `Ion` module (`src/init.luau`). Requiring `Ion` creates no remotes and starts no Heartbeat loops until you call `Ion.net`.

## Codecs

Standalone encoding and decoding work without a network:

```luau
--!strict
local Ion = require(ReplicatedStorage.Ion)

local PlayerState = Ion.struct({
	id = Ion.u16,
	hp = Ion.u8,
	pos = Ion.vec3Q(1 / 16),
	grounded = Ion.bool,
	targetId = Ion.opt(Ion.u16),
	action = Ion.enum({ Idle = true, Move = true, Attack = true, Cast = true }),
})
type PlayerState = Ion.Infer<typeof(PlayerState)>

local buf = Ion.encode(PlayerState, {
	id = 7,
	hp = 100,
	pos = Vector3.new(12.5, 4, -8.25),
	grounded = true,
	targetId = nil,
	action = "Move",
})

local state, err = Ion.decodeSafe(PlayerState, buf)
assert(err == nil and state ~= nil)
```

### Standalone functions

| Function | Description |
| --- | --- |
| `Ion.encode(codec, value, trusted?) -> buffer` | Encodes `value` into an exact-sized `buffer`. Validates types and bounds unless `trusted == true`. |
| `Ion.decode(codec, data, offset?) -> (value, nextOffset)` | Fast trusted decode starting at `offset` (default `0`). |
| `Ion.decodeSafe(codec, data, limits?, offset?) -> (value?, err?, nextOffset?)` | Hostile-input decoder. Enforces bounds, canonical varints, zero padding bits, finite floats, and `limits` (`Ion.LIMITS.NET` by default). |
| `Ion.decodeEach(codec, data, fn, offset?) -> (count, nextOffset)` | Zero-row-allocation streaming decode for `array`, `keyedArray`, and `soa` codecs. Invokes `fn(index, view)` with a single reused view table. |
| `Ion.decodeEachSafe(codec, data, fn, limits?, offset?) -> (count?, err?, nextOffset?)` | Atomic hostile-input streaming decode. Validates the full payload (including `ctx.exact` trailing-byte checks) before invoking `fn` (`leaked = 0` on malformed input), returning the decoded item count on success. |
| `Ion.bindDelta(deltaCodec, compiled) -> DeltaCodec` | Binds an `Ion.delta` codec to its wire-identical AOT compiled diff/patch methods when available in `compiled`. |
| `Ion.Infer<typeof(codec)>` | Luau New Solver type function that extracts the Luau value type from any `Codec<T>`. |

### Primitives and domain codecs

| Codec | Wire size | Notes |
| --- | --- | --- |
| `Ion.u8`, `Ion.u16`, `Ion.u32` | 1, 2, 4 B | Unsigned little-endian integers. |
| `Ion.i8`, `Ion.i16`, `Ion.i32` | 1, 2, 4 B | Signed little-endian integers. |
| `Ion.f16`, `Ion.f32`, `Ion.f64` | 2, 4, 8 B | IEEE-754 floats (`f16` rounds to binary16). `decodeSafe` rejects NaN and Inf. |
| `Ion.bool` | 1 bit (in struct / bool array) or 1 B | Auto-hoisted in structs and bitpacked in `Ion.array(Ion.bool)`. |
| `Ion.varint`, `Ion.zigzag` | 1 to 8 B | Canonical LEB128 unsigned / zigzag-signed up to 53-bit safe integers. |
| `Ion.bits(width)` | `width` bits (1..16) | Unsigned bitfield hoisted into struct bit-headers. |
| `Ion.range(lo, hi, step?)` | Minimal bits | Quantizes a bounded numeric range into the fewest bits needed. |
| `Ion.enum({ Key = true, ... })` | Minimal bits | Strict string-literal union inferred by New Solver; hoisted into struct headers when `<= 16` bits. |
| `Ion.str(maxBytes?)` | Prefix + N B | Length prefix inferred from `maxBytes` (`<= 255` -> `u8`, `<= 65535` -> `u16`, else `varint`). |
| `Ion.bytes(maxBytes?)` | Prefix + N B | Raw `buffer` payload with inferred length prefix. |
| `Ion.vec2`, `Ion.vec3` | 8 B, 12 B | Native `f32` vectors. Uses native `buffer.readvectorf32x3`/`writevectorf32x3` when available. |
| `Ion.vec3f16` | 6 B | Half-precision `Vector3` for velocities and local offsets. |
| `Ion.vec3Q(step, packed?)` | 4 B (`packed`) or 6 B | Fixed-point quantized `Vector3`. Default packs 3x `i16` (`[-32768, 32767]` per axis) into 6 B; `packed = true` packs 11-bit X, 10-bit Y, and 11-bit Z signed offsets (`[-1024, 1023]` X/Z, `[-512, 511]` Y) into 4 B. |
| `Ion.color3` | 3 B | 8-bit sRGB `Color3`. |
| `Ion.rot32`, `Ion.rot48` | 4 B, 6 B | Smallest-three unit quaternion rotation (`CFrame`). |
| `Ion.cframe` | 18 B | Full `vec3` position (12 B) + `rot48` orientation (6 B). |
| `Ion.cframeQ(posCodec, rotCodec?)` | Variable | Composable quantized `CFrame` (default `rotCodec` is `Ion.rot32`). |

### Combinators

| Combinator | Description |
| --- | --- |
| `Ion.opt(inner)` | Optional value. Inside a struct, its 1-bit presence flag is hoisted into the struct bit-header. |
| `Ion.struct(fields)` | Canonical bit-hoisted record. Sorts fields deterministically: bit-header -> fixed fields -> dynamic fields. |
| `Ion.tagged(variants, tagKey?)` | Discriminated union keyed by `tagKey` (default `"tag"`). |
| `Ion.array(elem, maxCount?)` | Variable-length array with inferred prefix (`u8` / `u16` / `varint`). Auto-bitpacks `Ion.bool` and specializes `vec3`, `str`, and fixed-width elements. |
| `Ion.fixedArray(elem, count)` | Fixed-count array with zero length prefix. |
| `Ion.map(keyCodec, valCodec, maxEntries?)` | Key-value dictionary with inferred entry count prefix. |
| `Ion.keyedArray(keyField, elem, maxCount?)` | Array of structs indexed by unique `keyField` for `Ion.delta` diffing. |

### Columnar SoA (`Ion.soa` and `Ion.soaColumns`)

```luau
local SnapshotSoA = Ion.soa(Entity, {
	max = 1000,
	delta = { "id" }, -- zigzag-delta encode monotonic integer columns
})

local SnapshotCols = Ion.soaColumns(Entity, {
	max = 1000,
	delta = { "id" },
})
```

`Ion.soa` transposes struct fields into contiguous byte columns so Zstd compresses repeated field patterns tightly and monotonic IDs shrink to 1 byte per entity. On encode, it accepts either an array of row tables or a column-major table (matching ECS/Jecs storage).

`Ion.soaColumns(structCodec, opts?)` is the column-mode constructor (`mode = "columns"`). It produces identical wire bytes to `Ion.soa` and gives Luau's New Solver the column-table type `{ id: { number }, hp: { number }, ... }` directly on encode and decode.

### Copy-on-Write Delta (`Ion.delta`)

```luau
local EntityDelta = Ion.delta(Ion.keyedArray("id", Entity, 1000), {
	epsilon = 0.01, -- optional float/vector change threshold
})

local patchBuf = EntityDelta:encode(previousEntities, currentEntities)
local nextEntities, err = EntityDelta:decodeSafe(previousEntities, patchBuf)
```

`Ion.delta` wraps `struct`, `map`, or `keyedArray` codecs. Unchanged entries emit zero bytes, and `decode`/`decodeSafe` returns a copy-on-write table that shares unchanged subtables with `base` and clones only modified records.

For `Ion.keyedArray(keyField, elem, maxCount?)`, diffing is key-addressed and order-insensitive: entries match by their unique `keyField` instead of array index, so reordering alone emits no field updates. Both `decode` and `decodeSafe` enforce `maxCount` on the resulting array length.

## Networks and channels

Create a shared network in `ReplicatedStorage` with `Ion.net(name, schema, options?)`:

```luau
local net = Ion.net("Game", {
	Ping = Ion.toServer(Ion.u32),
	Input = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true }),
	Damage = Ion.toClient(Ion.u16, Ion.u8),
	Snapshot = Ion.toClient(SnapshotSoA, { unreliable = true }),
	BuyItem = Ion.rpc(Ion.u16, Ion.bool),
}, {
	compiled = nil,    -- optional full-network AOT module from tools/ion.luau
	parallel = nil,    -- optional Ion.createPool(...) handle for { parallel = true } channels
	immediate = false, -- false = batch per Heartbeat (default); true = send immediately
	validate = false,  -- false = trust Luau types on outbound send; true = runtime send checks
	stats = false,     -- false = zero counter overhead; true = track sent/received counts and bytes
	timeout = 10,      -- client handshake timeout in seconds
})
```

### Channel declarations

- `Ion.toServer(c1?, ..., c8?, settings?)`: Client-to-server event accepting 0 to 8 variadic codec arguments plus an optional trailing `ChannelSettings` table `{ unreliable: boolean?, immediate: boolean?, parallel: boolean?, id: number? }`. Use `Ion.struct` when a payload needs more than 8 fields.
- `Ion.toClient(c1?, ..., c8?, settings?)`: Server-to-client event accepting 0 to 8 variadic codec arguments plus the same optional trailing `ChannelSettings` table.
- `Ion.rpc(reqCodec, resCodec, settings?)`: Reliable client-to-server request/response channel (`settings` accepts `{ id: number? }`).

### Channel functions

All channel and controller functions use dot-call syntax (no `self` argument) so local hoisting (`local sendMove = net.Move.send`) works directly without wrappers.

| Channel type | Sending | Receiving |
| --- | --- | --- |
| `toServer` (client -> server) | `ch.send(...args)`, `ch.sendMany(items)` (single-codec batch opcode `254`) | `ch.on(function(player, ...args) ... end)` (inline sync), `ch.onAsync(...)` (pooled coroutine), `ch.onBatch(function(player, items) ... end)` |
| `toClient` (server -> client) | `ch.send(player, ...args)`, `ch.sendMany(player, items)`, `ch.broadcast(...args)`, `ch.broadcastMany(items)`, `ch.sendList(players, ...args)`, `ch.sendExcept(excluded, ...args)` | `ch.on(function(...args) ... end)`, `ch.onAsync(...)`, `ch.onBatch(function(items) ... end)`, `ch.onView(function(i, row) ... end)` (zero-row-alloc view for `array`/`soa`) |
| `rpc` (client <-> server) | `ch.call(req, timeout?) -> res` (yields on client) | `ch.handle(function(player, req) return res end)` (server) |

`sendMany` and `broadcastMany` emit the Wire v0.2 batch opcode (`254`, `[254][channelId][varint count][payload_1..payload_count]`) so N same-channel messages share one header and split cleanly across 64 KiB packets. When a receiver has no `onBatch` listener registered, Ion delivers batch items transparently to any `on` or `onAsync` listeners.

All listener registrations return a `Connection` object with `conn.Disconnect()`.

### Controller functions

- `net.flush()`: Immediately flushes all queued reliable and unreliable buffers.
- `net.sendRaw(player, rawBuf, unreliable?, parallel?)`: Sends a pre-framed buffer (for example from `Ion.frameCodec` on a worker Actor). When `parallel == true`, routes over the dedicated parallel remote immediately; otherwise appends to the peer flush cursor.
- `net.broadcastRaw(rawBuf, unreliable?, parallel?)`: Server-only raw-frame broadcast (supports the same `unreliable` and `parallel` flags).
- `net.stats() -> { [string]: EventStats }`: Returns `{ sent, received, sentBytes, receivedBytes }` per channel (populated when `{ stats = true }`).
- `net.destroy()`: Disconnects remotes, cancels pending RPC timers, and rejects further sends.

## Optional Parallel Luau (3 Layers)

Ion keeps single-threaded networking at zero overhead when you do not opt into Actors. When you have heavy per-player spatial culling, delta encoding across 32 to 100+ players, or large inbound decode bursts, Ion provides three composable layers:

1. **Layer 1 (BYO Actors): `Ion.frameCodec(schema, compiled?)` and `Ion.createOutbox(name, workerCount?)`**
   `frameCodec` builds stateless per-channel encoders and decoders (`encode`, `encodeMany`, `decode`, `decodeSafe`) that produce the exact Wire v0.2 bytes expected by `Ion.net`. Workers encode buffers in parallel and push them into per-worker `SharedTable` outbox shards via `outbox.push(workerIdx, peerKey, frameBuf, unreliable?)`. Pass `number` or `string` peer keys such as `player.UserId` (or `nil` for broadcast), because Roblox `SharedTable` rejects `Instance` values. The main thread drains queued frames into `net.sendRaw` via `outbox.drain(fn)`, and `outbox.destroy()` unregisters the `SharedTable` during teardown.
2. **Layer 2 (Actor pool and parallel fanout): `Ion.createPool(spec, poolName?)`**
   Wraps either an existing `{ Actor }` array or a template descriptor `{ template = actorTemplate, count = 4, parent = folder }` (waiting for workers to set the `Ready` attribute). Exposes deterministic `shardFor(key)` (hashing `Player.UserId` or key), `dispatchFanout(worldBuf, playersByShard?, extra?)`, `forwardRaw`, `removePlayer`, and `destroy`.
3. **Layer 3 (Zero-main-thread inbound decode): `{ parallel = true }` + `Ion.attachWorker(schema, opts)`**
   Marking any channel `{ parallel = true }` opens dedicated companion remotes (`ParallelReliable` / `ParallelUnreliable`) only when needed. Passing `{ parallel = pool }` to `Ion.net` forwards inbound raw buffers directly to the player's shard Actor via `SendMessage` with zero main-thread decoding. Inside each worker script (server or client), `Ion.attachWorker(schema, { name, isServer, compiled?, outbox?, on?, onBatch?, fanout?, onRemove? })` binds `BindToMessageParallel` and runs atomic `decodeSafe` on server workers (or single-pass decode on client workers).

Run `rojo build parallel.project.json -o parallel.rbxl` and open the generated place in Roblox Studio to measure real 0 vs 2, 4, and 8 Actor crossover points on your target hardware.

## Safety guarantees and limits

- **Atomic server inbound validation:** Every client-to-server buffer is validated from byte 0 to `buffer.len(data)` before any callback runs. A single corrupt, truncated, or over-budget message drops the entire frame with zero leaked callbacks and zero stat pollution.
- **Fast client inbound decode:** Server-to-client frames decode and dispatch in a single bounds-safe pass without two-pass scratch buffering.
- **Typed outbound sends with opt-in runtime checks:** Outbound writes trust Luau `--!strict` types by default (matching Blink and Zap) while always enforcing frame size caps. Pass `{ validate = true }` to enable runtime type and range checks with atomic cursor rollback on error.
- **Bounded memory and active peer tracking:** Peer cursors recycle across frames, hold capacity during 64 KiB burst splits, and shrink back to 4 KiB on quiet flushes after spikes above 16 KiB. `PlayerAdded` and `PlayerRemoving` maintain an O(1) active-peer map and release disconnected peer buffers immediately.
- **Default limits (`Ion.LIMITS`):** Reliable frames cap at 65,536 bytes, 524,288 items (matching the 1-bit bitpacked capacity of a 64 KiB frame), 65,535 string bytes, and nesting depth 16. Unreliable frames cap at 960 bytes, 7,680 items, 950 string bytes, and depth 12.

## Optional full-network AOT CLI

Write a standalone schema factory module that accepts `Ion` and returns a table of channel specs (or standalone codecs):

```luau
-- Schema.luau
return function(Ion)
	return {
		Ping = Ion.toServer(Ion.u32),
		Input = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true }),
		Damage = Ion.toClient(Ion.u16, Ion.u8),
		BuyItem = Ion.rpc(Ion.u16, Ion.bool),
	}
end
```

`tools/ion.luau` executes the factory in Lune with no Roblox `game` global, so keep schema modules self-contained and deterministic. Compile or verify them from the repository root:

```sh
lune run tools/ion compile path/to/Schema.luau
lune run tools/ion check path/to/Schema.luau
```

By default, output writes to `<Schema>.compiled.luau` beside the input file. Pass `-o path/to/Compiled.luau` to pick a custom target, `--strict` to exit with code 1 if any codec cannot be AOT-compiled, and `--force` to overwrite an existing non-generated file (self-overwrite of the input schema is always refused). See [the CLI guide](cli.md) for full details.

When passed to `Ion.net("Game", Schema, { compiled = Compiled })`, Ion delegates directly to `Compiled.create` with flat upvalue cursors, a 1-slot hot peer cache, inlined payload writes, and balanced binary-search event dispatch. It preserves full Luau type inference from `Schema` and 100% bit-for-bit wire compatibility with zero-codegen peers. Standalone codecs are also exported on `Compiled.codecs`.
