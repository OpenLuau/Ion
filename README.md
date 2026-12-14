<p align="center">
  <img src="docs/assets/icon.svg" width="96" height="96" alt="">
</p>
<h1 align="center">Ion</h1>
<p align="center"><strong>Typed networking for Roblox.</strong> One Luau schema for both sides of the connection.</p>
<p align="center">
  <a href="https://github.com/OpenLuau/Ion/tree/v0.1.0"><img alt="Version · v0.1.0" src="https://img.shields.io/badge/Version-v0.1.0-E56A28?style=for-the-badge"></a>
  <a href="docs/API.md#create-and-configure"><img alt="Remotes · 2 per network" src="https://img.shields.io/badge/Remotes-2_per_network-0078D4?style=for-the-badge"></a>
  <a href="plugin/README.md#read-live-traffic"><img alt="Studio · Traffic inspector" src="https://img.shields.io/badge/Studio-Traffic_inspector-7254C7?style=for-the-badge"></a>
  <a href="LICENSE"><img alt="License · MIT" src="https://img.shields.io/badge/License-MIT-68A600?style=for-the-badge"></a>
</p>
<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="docs/API.md">API</a> ·
  <a href="plugin/README.md">Studio plugin</a> ·
  <a href="docs/cli.md">CLI</a> ·
  <a href="BENCHMARKS.md">Benchmarks</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

Define an event once and Studio knows what `:Fire` accepts and what the listener receives. Ion checks each payload and packs it into a buffer. All channels in a network share two remotes, one for reliable messages and one for updates that can be dropped. The [Studio traffic inspector](plugin/README.md#read-live-traffic) shows which events and fields use the most bytes.

Use Ion when you have a shared protocol, frequent updates or a payload budget. For a few infrequent messages, a plain `RemoteEvent` may be all you need. Ion handles delivery and serialization. Your game owns state, permissions and rate limits.

You can use the runtime on its own. The [Studio plugin](plugin/README.md) and [CLI](docs/cli.md) are optional.

## Quick start

Build `Ion.rbxm` with [Rojo](https://rojo.space/) from the repository root, then insert **Ion** into **ReplicatedStorage**.

```sh
rojo build default.project.json -o Ion.rbxm
```

Already using Rojo? Copy the Ion tree from [default.project.json](default.project.json) under `ReplicatedStorage.Ion` and adjust its paths. Keep the four child modules under Ion. Requiring Ion alone creates no remotes.

**Define** the protocol in a ModuleScript named `Protocol` next to Ion in `ReplicatedStorage`. This example sends a player's score when their UI is ready.

```luau
--!strict
local storage = game:GetService("ReplicatedStorage")
local Ion = require(storage.Ion)
local S = Ion.Serializer

return Ion.create("Arena", {
	Ready = Ion.toServer(S.bool),
	Score = Ion.toClient(S.struct({
		points = S.u32,
	})),
})
```

**Send** the score from a Script in `ServerScriptService`. Requiring the protocol creates the remotes at startup.

```luau
local net = require(game:GetService("ReplicatedStorage").Protocol)

net.Ready:OnServer(function(player, ready)
	if ready then
		net.Score:FireClient(player, {
			points = player:GetAttribute("Points") or 0,
		})
	end
end)
```

**Listen** for the score in a LocalScript in `StarterPlayerScripts`. Subscribe before sending the ready signal. Ion doesn't replay earlier events.

```luau
local net = require(game:GetService("ReplicatedStorage").Protocol)

net.Score:OnClient(function(score)
	print(score.points)
end)

net.Ready:Fire(true)
```

Run Play. With no `Points` attribute set, the client prints `0`. The codec checks that `points` is an unsigned 32-bit integer. Your server remains responsible for permissions and request frequency.

If the score never arrives, check Output on both sides. The server should create `ReplicatedStorage.Ion_Arena`. A missing folder usually means the server never required the protocol. A schema mismatch means the two sides loaded different channel definitions or framing options.

## Choose how to send

| In your game | Start here |
|---|---|
| One player opens a menu | `:FireClient(player, value)` sends immediately by default. |
| Everyone receives the same round result | `:FireAll(value)` encodes the value once. Use `:FireList(players, value)` for a team. |
| A player earns many rewards in one frame | Pass `{ batch = true }` to `Ion.create`. For a dense list of fixed-size values, see [bulk sends](docs/API.md#many-values-for-one-recipient). |
| A newer movement snapshot replaces an older one | Set `{ unreliable = true }` on the event. Include a sequence number and discard stale snapshots. |
| The client needs a reply | Define an [Ion.query](docs/API.md#request-a-response) and give `:Invoke` a timeout. |
| You only need buffer encoding | Use `S.encode(codec, value)` and `S.decode(codec, data)` or build [Serializer alone](serializer.project.json). |

### What does a smaller update cost?

![Three layouts for 40 positions, from 566 to 165 bytes](docs/assets/layouts.svg)

A fixed roster works when both peers agree on the slot for each NPC. Keep IDs when entities enter or leave view. For a stable roster, `S.fixedArray(S.packedVector3(1 / 16), 40)` stores 40 positions in 160 bytes. Use positions relative to a nearby origin and check the [coordinate limits](docs/API.md#serializer) before packing.

For larger worlds, [SpatialInterest](examples/SpatialInterest.luau) finds nearby entities and [PortalZones](examples/PortalZones.luau) filters rooms. [Interest](examples/Interest.luau) updates distant rows less often. [ActiveRows](examples/ActiveRows.luau) sends changes between full refreshes. These are optional server-side examples for public state.

### Find the busy events

Install the [Studio plugin](plugin/README.md#try-it-locally), then open **Ion → Traffic** during Play. Look for high events per second and large bytes per event. The plugin and CLI compile the same [schema factory](tests/fixtures/Schema.luau).

To try batching alone, pass `{ batch = true }` to `Ion.create`. After [generating a Compiled module](docs/API.md#standalone-encoding-and-compilation), use `Ion.batched(require(storage.Compiled))` on both peers. Strict validation stays on. Queues flush on Heartbeat, on overflow or when you call `net:Flush()`. For immediate delivery, pass `{ compiled = require(storage.Compiled) }` instead.

## Performance

[![Headless Luau geometric means for uploads and downloads](docs/assets/summary.svg)](BENCHMARKS.md)

Ion had the lowest median in **26 of 28 cases**. Across all 28, Blink took **3.03×** as long by geometric mean (2.98× for uploads and 3.08× for downloads). Packet exceeded its default limit on 12 uploads.

These native Luau runs measure encoding, flushing, decoding and callbacks in memory. Each case uses 30 samples over three rounds. The same [Ion configuration](BENCHMARKS.md#ion-settings) ran throughout with checked compiled bindings, batching, synchronous callbacks and [repeat sharing](docs/API.md#repeated-reliable-values).

**For frequent changes**, start with the moving rows. Blink took 1.67× as long there versus 4.73× on repeated inputs. Sharing can reuse frozen tables, so treat received data as read-only.

[Timing variation](BENCHMARKS.md#timing-variation) · [Settings and revision comparison](docs/Performance.md#headless-revision-check)

For heavy per-batch work, [route incoming events to Actors](docs/API.md#parallel-batch-processing). Eight workers cut a large visibility and encoding job from 30.22 to 7.13 ms in Studio. Serial callbacks won the two smallest trials. See the [Studio results and 30 gameplay scenarios](docs/Performance.md).

[Full results and settings](BENCHMARKS.md) · [Raw samples](bench/results.csv) · [Reproduce the chart](BENCHMARKS.md#reproduce-the-chart)
