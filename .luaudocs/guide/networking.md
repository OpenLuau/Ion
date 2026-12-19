---
title: Networking & Safety
description: Networks, channel declarations, Wire v0.2 batching, controller methods, and atomic server trust boundaries.
sidebar_position: 4
---

# Networking & Safety

Create a shared network in `ReplicatedStorage` with [Ion.net](/api/Ion#net). Each network shares two remotes (`RemoteEvent` for reliable traffic and `UnreliableRemoteEvent` for lossy snapshots) and returns a single flat table combining channel handles with [Controller](/api/Ion#controller) functions.

```luau
--!strict
local Ion = require(ReplicatedStorage.Ion)

local net = Ion.net("Game", {
	Ping = Ion.toServer(Ion.u32),
	Input = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true }),
	Damage = Ion.toClient(Ion.u16, Ion.u8),
	BuyItem = Ion.rpc(Ion.u16, Ion.bool),
}, {
	compiled = nil,    -- optional wire-identical AOT module from tools/ion.luau
	parallel = nil,    -- optional Ion.createPool(...) handle for { parallel = true } channels
	immediate = false, -- false = batch per Heartbeat (default); true = send immediately
	validate = false,  -- false = trust Luau types on outbound send; true = runtime send checks
	stats = false,     -- false = zero counter overhead; true = track sent/received counts & bytes
	timeout = 10,      -- client schema handshake timeout in seconds
})
```

## Channel declarations

- [Ion.toServer](/api/Ion#toserver)`(c1?, ..., c8?, settings?)`: Client-to-server event accepting 0 to 8 variadic codec arguments plus an optional trailing [ChannelSettings](/api/Ion#channelsettings) table (`{ unreliable, immediate, parallel, id }`). Use `Ion.struct` when a payload needs more than 8 fields.
- [Ion.toClient](/api/Ion#toclient)`(c1?, ..., c8?, settings?)`: Server-to-client event accepting 0 to 8 variadic codec arguments plus the same optional trailing settings table.
- [Ion.rpc](/api/Ion#rpc)`(reqCodec, resCodec, settings?)`: Reliable client-to-server request/response channel (`settings` accepts `{ id: number? }`).

## Channel functions

All channel and controller functions use dot-call syntax (no `self` parameter) so local hoisting (`local sendInput = net.Input.send`) works directly without wrapper closures.

| Channel type | Sending | Receiving |
| :--- | :--- | :--- |
| `toServer` (client to server) | `ch.send(...args)`, `ch.sendMany(items)` | `ch.on(fn)` (inline sync), `ch.onAsync(fn)` (pooled coroutine), `ch.onBatch(fn)` |
| `toClient` (server to client) | `ch.send(player, ...args)`, `ch.sendMany(player, items)`, `ch.broadcast(...args)`, `ch.broadcastMany(items)`, `ch.sendList(players, ...args)`, `ch.sendExcept(excluded, ...args)` | `ch.on(fn)`, `ch.onAsync(fn)`, `ch.onBatch(fn)`, `ch.onView(fn)` (zero-row-alloc view for `array` / `soa`) |
| `rpc` (client and server) | `ch.call(req, timeout?) -> res` (yields on client) | `ch.handle(function(player, req) return res end)` (server) |

All listener registrations return a [Connection](/api/Ion#connection) object with `conn.Disconnect()`.

### Wire v0.2 batching & `sendMany`

Messages append into recycled, bounded peer cursors and flush each Heartbeat, on overflow, or when you call `net.flush()`. Pass `{ immediate = true }` on a channel or network only when a message cannot wait for the next Heartbeat.

Single-codec channels also expose `sendMany` / `broadcastMany` / `onBatch`, using the Wire v0.2 batch opcode (`254`, `[254][channelId][varint count][payload_1..payload_count]`) so `N` same-channel events share one header and split cleanly across 64 KiB packets. When a receiver has no `onBatch` listener registered, Ion delivers batch items transparently to `on` or `onAsync` listeners.

Explore live Wire v0.2 batch frames and truncation behavior in the interactive <a href="/ion/tools/inspector/" target="_self"><strong>Wire Frame Inspector</strong></a>.

### Instance references {#instance-references}

```luau
Open = Ion.toServer(Ion.inst("BasePart"), Ion.u8),

net.Open.on(function(player, door, speed)
	if door == nil then
		return -- deleted, streamed out, or never visible to the server
	end
end)
```

[Ion.inst](/api/Ion#inst) works inside structs, arrays, and other combinators on reliable `toServer` and `toClient` channels (except as an `Ion.map` key, where `Ion.array(Ion.struct(...))` should be used instead). Values are always `Instance?`: a reference arrives as `nil` when the receiver cannot see that Instance, so check before using it. If a client sends a value of the wrong class, the server drops the whole frame, as with any other malformed data. Use `{ validate = true }` to check the class when sending.

These messages join the normal batch and keep their order. All Instances in a batch share one reference list, and an Instance used several times in a row is listed once. Roblox still has to resolve every reference, so numeric IDs remain cheaper for constant updates. Limits: 4096 Instances per message, and no support for unreliable or parallel channels, [Ion.frameCodec](/api/Ion#framecodec), RPCs, `sendMany`, `broadcastMany`, `onBatch`, `onView`, `Ion.encode`, or AOT compilation. Networks that do not use `Ion.inst` are unaffected.

## Controller functions

- `net.flush()`: Immediately flushes all queued reliable and unreliable buffers.
- `net.sendRaw(player, rawBuf, unreliable?, parallel?)`: Sends a pre-framed buffer (such as from [Ion.frameCodec](/api/Ion#framecodec) on a worker Actor).
- `net.broadcastRaw(rawBuf, unreliable?, parallel?)`: Server-only raw-frame broadcast.
- `net.stats()`: Returns `{ [string]: EventStats }` (`sent`, `received`, `sentBytes`, `receivedBytes`) when `{ stats = true }` is set.
- `net.destroy()`: Disconnects remotes, cancels pending RPC timers, and rejects further sends.

## Safety and trust boundaries {#safety-and-trust-boundaries}

Every client-to-server buffer is validated from byte `0` to `buffer.len(data)` before any listener runs. One corrupt, truncated, or over-budget message drops the entire frame with zero leaked callbacks (`0/600` on the hostile-decode benchmark) and zero stat updates.

Server-to-client frames decode and dispatch in a single bounds-safe pass without two-pass scratch buffering. Outbound sends trust Luau `--!strict` types by default while enforcing frame size caps; pass `{ validate = true }` on `Ion.net` to run outbound type and range checks with atomic cursor rollback on error.

Peer cursors recycle across frames, hold capacity during 64 KiB burst splits, and shrink back to 4 KiB on quiet flushes after spikes above 16 KiB. Disconnected peer buffers release on `PlayerRemoving`.

| Preset | Max frame | Max items | Max string | Max depth | Exact tail |
| :--- | ---: | ---: | ---: | ---: | :--- |
| `Ion.LIMITS.NET` | 65,536 B | 524,288 | 65,535 B | 16 | `true` |
| `Ion.LIMITS.UNRELIABLE` | 960 B | 7,680 | 950 B | 12 | `true` |
