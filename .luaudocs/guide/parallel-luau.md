---
title: Parallel Luau
description: Optional 3-layer Actor pools, SharedTable outboxes, frameCodec, and off-main-thread inbound decode.
sidebar_position: 5
---

# Parallel Luau

Single-threaded Ion networks pay zero Parallel Luau overhead. For workloads like per-player spatial culling, delta encoding across 32 to 100+ peers, or large inbound decode bursts, Ion exposes three opt-in layers.

::: warning Studio Actor fanout notice
During Roblox Studio testing of Ion v0.2.0, the default single-threaded path delivered every checked value cleanly, while the optional Actor fanout benchmark drained duplicate entries in stock Studio runs. Use the default single-threaded path in production unless you verify your Actor fanout workload in Studio.
:::

## Layer 1: BYO Actors (`frameCodec` & `createOutbox`)

[Ion.frameCodec](/api/Ion#framecodec)`(schema, compiled?)` builds stateless per-channel encoders and decoders ([FrameChannelCodec](/api/Ion#framechannelcodec): `encode`, `encodeMany`, `decode`, `decodeSafe`) that emit the exact Wire v0.2 bytes expected by [Ion.net](/api/Ion#net).

[Ion.createOutbox](/api/Ion#createoutbox)`(name, workerCount?)` creates a per-worker sharded `SharedTable` outbox ([OutboxHandle](/api/Ion#outboxhandle)):
- Worker scripts call `outbox.push(workerIdx, peerKey, frameBuf, unreliable?)`.
- Pass a `number` or `string` `peerKey` such as `player.UserId` (or `nil` for broadcast), because Roblox `SharedTable` rejects `Instance` values.
- The main thread drains queued frames into `net.sendRaw` via `outbox.drain(fn)` and calls `outbox.destroy()` during teardown.

## Layer 2: Managed Actor pool (`createPool`)

[Ion.createPool](/api/Ion#createpool)`(spec, poolName?)` wraps either an existing `{ Actor }` array or a template descriptor `{ template = actorTemplate, count = 4, parent = folder }` (waiting for workers to set their `Ready` attribute).

The returned [ActorPool](/api/Ion#actorpool) exposes deterministic `shardFor(key)` (hashing `Player.UserId` or key), `dispatchFanout(worldBuf, playersByShard?, extra?)`, `forwardRaw`, `removePlayer`, and `destroy`.

## Layer 3: Zero-main-thread inbound decode (`attachWorker`)

Mark any channel `{ parallel = true }` to open dedicated companion remotes (`ParallelReliable` / `ParallelUnreliable`) only when needed. Passing `{ parallel = pool }` to `Ion.net` forwards inbound raw buffers directly to the player's shard Actor via `SendMessage` with zero main-thread decoding.

Inside each worker script (server or client), call [Ion.attachWorker](/api/Ion#attachworker)`(schema, opts)` to bind `BindToMessageParallel` and run atomic `decodeSafe` on server workers (or single-pass decode on client workers).

## Measuring crossover points in Studio

Build the included parallel benchmark place and test 0 vs 2, 4, and 8 Actors on your target hardware:

```sh
rojo build parallel.project.json -o IonParallel.rbxl
```
