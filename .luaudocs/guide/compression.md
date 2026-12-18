---
title: Compression (SoA & Delta)
description: Automatic bit-header hoisting, byte-packed arrays, columnar Structure-of-Arrays snapshots, and copy-on-write deltas.
sidebar_position: 3
---

# Compression (SoA & Delta)

Ion includes four layers for shrinking packet size without writing custom bitpackers by hand.

## Bit-header hoisting

Every [Ion.struct](/api/Ion#struct) sorts its fields canonically and packs `bool`, `opt` presence flags, `bits(n)`, and small `enum` fields (`<= 16` bits) into a leading bit-header before fixed and dynamic payloads. `Ion.array(Ion.bool)` packs booleans to 1 bit per element automatically.

## Byte-packed arrays and quantized codecs

Picking exact-width codecs avoids 8-byte Lua number overhead on every element. In a Studio test sending 1,024 integer heights (`0..255`) at 20 Hz, switching from a number table to `Ion.array(Ion.u8, 1024)` dropped median client receive from **189.2 KB/s** to **21.7 KB/s** (**88.5% less**). A hand-packed buffer control on the same schedule measured **21.65 KB/s** versus **21.69 KB/s** through Ion.

<figure class="ion-media-frame">
  <video controls muted loop playsinline preload="metadata" :poster="'/media/ion/ion-wave-poster.jpg'">
    <source :src="'/media/ion/ion-wave.webm'" type="video/webm" />
  </video>
  <figcaption class="ion-media-caption">Captured Studio replay of 1,024 moving tiles at 20 Hz: 189.2 KB/s with a number table vs 21.7 KB/s with <code>Ion.array(Ion.u8, 1024)</code>.</figcaption>
</figure>

For spatial state where full `f32` precision is unnecessary, use [Ion.vec3f16](/api/Ion#vec3f16), [Ion.vec3Q](/api/Ion#vec3q), [Ion.rot32](/api/Ion#rot32), [Ion.rot48](/api/Ion#rot48), or [Ion.cframeQ](/api/Ion#cframeq).

## Columnar SoA (`Ion.soa` and `Ion.soaColumns`)

[Ion.soa](/api/Ion#soa) transposes homogeneous struct arrays into contiguous per-field byte columns so Roblox's Zstd transport compresses repeated values more effectively. Optional zigzag-delta coding on integer fields shrinks monotonic IDs to 1 byte per entity.

```luau
--!strict
local Ion = require(ReplicatedStorage.Ion)

local Entity = Ion.struct({
	id = Ion.u16,
	hp = Ion.u8,
	pos = Ion.vec3Q(1 / 16),
	grounded = Ion.bool,
})

-- Decodes to { Entity } (accepts either row arrays or column tables on encode)
local SnapshotRows = Ion.soa(Entity, {
	max = 1000,
	delta = { "id" },
})

-- Wire-identical bytes; types both encode and decode as { id: { number }, hp: { number }, ... }
local SnapshotCols = Ion.soaColumns(Entity, {
	max = 1000,
	delta = { "id" },
})
export type SnapshotCols = Ion.Infer<typeof(SnapshotCols)>
```

On a 100-entity snapshot under `--codegen -O2`, `Ion.soaColumns` with AOT drops Zstd-L1 wire size from 1,895 B (Blink) to **746 B** in **30.0 µs** total encode + decode. It fits **76 entities** into a 900 B unreliable UDP packet, compared to 52 for row-major libraries.

## Copy-on-Write Delta (`Ion.delta`)

[Ion.delta](/api/Ion#delta) wraps `struct`, `map`, or [Ion.keyedArray](/api/Ion#keyedarray) codecs to encode only modified fields and changed records. Unchanged subtrees emit zero bytes, and receivers share unchanged subtables with the baseline while cloning only modified records.

In this 100-NPC example, a full snapshot takes **301 bytes**, while updating one NPC's health emits a **6-byte** patch:

```luau
--!strict
local Ion = require(ReplicatedStorage.Ion)

local NPC = Ion.struct({
	id = Ion.u16,
	hp = Ion.u8,
})

local Team = Ion.keyedArray("id", NPC, 100)
local TeamDelta = Ion.delta(Team)

local before = {}
for id = 1, 100 do
	before[id] = { id = id, hp = 100 }
end

local after = table.clone(before)
after[42] = { id = 42, hp = 75 }

local full = Ion.encode(Team, after)
local patch = TeamDelta:encode(before, after)
print(buffer.len(full))  -- 301
print(buffer.len(patch)) -- 6

local nextState, err = TeamDelta:decodeSafe(before, patch)
assert(nextState, err)
print(nextState[42].hp)  -- 75
```

For `Ion.keyedArray(keyField, elem, maxCount?)`, diffing matches records by `keyField` rather than array index, so reordering emits zero field updates. Pass `{ epsilon = 0.01 }` in [DeltaOptions](/api/Ion#deltaoptions) to ignore tiny floating-point or vector jitter, and call [Ion.bindDelta](/api/Ion#binddelta) to attach wire-identical AOT compiled diff and patch methods.

::: warning Baseline synchronization
Both sender and receiver need the same baseline state before applying a delta patch. If a receiver misses an unreliable patch or joins mid-session, send a full snapshot before resuming delta updates.
:::
