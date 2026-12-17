---
title: Codecs & Types
description: Standalone binary encoding, primitive and Roblox spatial codecs, combinators, and Luau New Solver type inference.
sidebar_position: 2
---

# Codecs & Types

All codecs work both inside [Ion.net](/api/Ion#net) schemas and standalone without creating any remotes or Heartbeat loops.

```luau
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ion = require(ReplicatedStorage.Ion)

local PlayerState = Ion.struct({
	id = Ion.u16,
	hp = Ion.u8,
	pos = Ion.vec3Q(1 / 16),
	grounded = Ion.bool,
	targetId = Ion.opt(Ion.u16),
	action = Ion.enum({ Idle = true, Move = true, Attack = true, Cast = true }),
})
export type PlayerState = Ion.Infer<typeof(PlayerState)>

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

## Standalone functions

| Function | Purpose |
| :--- | :--- |
| [Ion.encode](/api/Ion#encode) | Encodes a value into an exact-sized `buffer`. Validates types and bounds unless `trusted = true`. |
| [Ion.decode](/api/Ion#decode) | Fast trusted decode starting at `offset` (default `0`), returning `(value, nextOffset)`. |
| [Ion.decodeSafe](/api/Ion#decodesafe) | Hostile-input decoder enforcing bounds, canonical varints, zero padding bits, finite floats, and [Limits](/api/Ion#limits). |
| [Ion.decodeEach](/api/Ion#decodeeach) | Zero-row-allocation streaming decode for `array`, `keyedArray`, and `soa` codecs using a reused view table. |
| [Ion.decodeEachSafe](/api/Ion#decodeeachsafe) | Atomic hostile-input streaming decode validating the full payload before invoking `fn` (`leaked = 0`). |
| [Ion.bindDelta](/api/Ion#binddelta) | Attaches wire-identical AOT compiled diff/patch functions to a runtime [DeltaCodec](/api/Ion#deltacodec). |
| [Ion.Infer](/api/Ion#infer) | Luau New Solver type function extracting the Luau value type `T` from any `Codec<T>`. |

## Primitives & domain codecs

| Codec | Wire size | Notes |
| :--- | :--- | :--- |
| [Ion.u8](/api/Ion#u8), [Ion.u16](/api/Ion#u16), [Ion.u32](/api/Ion#u32) | 1, 2, 4 B | Unsigned little-endian integers. |
| [Ion.i8](/api/Ion#i8), [Ion.i16](/api/Ion#i16), [Ion.i32](/api/Ion#i32) | 1, 2, 4 B | Signed little-endian integers. |
| [Ion.f16](/api/Ion#f16), [Ion.f32](/api/Ion#f32), [Ion.f64](/api/Ion#f64) | 2, 4, 8 B | IEEE-754 floats (`f16` rounds to binary16). `decodeSafe` rejects `NaN` and `Inf`. |
| [Ion.bool](/api/Ion#bool) | 1 bit or 1 B | Auto-hoisted into struct bit-headers and bitpacked in `Ion.array(Ion.bool)`. |
| [Ion.varint](/api/Ion#varint), [Ion.zigzag](/api/Ion#zigzag) | 1 to 8 B | Canonical LEB128 unsigned and zigzag-signed integers up to 53-bit safe precision. |
| [Ion.bits](/api/Ion#bits) | `width` bits | Unsigned bitfield (`1..16` bits) hoisted into struct bit-headers. |
| [Ion.range](/api/Ion#range) | Minimal bits | Quantizes a bounded numeric range `[lo, hi]` with optional `step` into minimal bits. |
| [Ion.enum](/api/Ion#enum) | Minimal bits | Strict string-literal union inferred by [InferEnum](/api/Ion#inferenum); hoisted into struct headers when `<= 16` bits. |
| [Ion.str](/api/Ion#str) | Prefix + N B | Length prefix inferred from `maxBytes` (`<= 255` uses `u8`, `<= 65535` uses `u16`, else `varint`). |
| [Ion.bytes](/api/Ion#bytes) | Prefix + N B | Raw `buffer` payload with inferred length prefix from `maxBytes`. |
| [Ion.inst](/api/Ion#inst) | 1 B + reference | Opt-in `Instance` reference checked with `IsA(className)` on the server (3 B from the 255th reference in a frame). Reliable event channels only; see [Instance references](/guide/networking#instance-references). |
| [Ion.vec2](/api/Ion#vec2), [Ion.vec3](/api/Ion#vec3) | 8 B, 12 B | Native `f32` vectors using `buffer.readvectorf32x3`/`writevectorf32x3` when available. |
| [Ion.vec3f16](/api/Ion#vec3f16) | 6 B | Half-precision `Vector3` for velocities and local offsets. |
| [Ion.vec3Q](/api/Ion#vec3q) | 4 B or 6 B | Quantized `Vector3`: 3x `i16` (6 B) by default, or packed 11/10/11-bit signed offsets (4 B) with `packed = true`. |
| [Ion.color3](/api/Ion#color3) | 3 B | 8-bit sRGB `Color3`. |
| [Ion.rot32](/api/Ion#rot32), [Ion.rot48](/api/Ion#rot48) | 4 B, 6 B | Smallest-three unit quaternion orientation decoded as a `CFrame`. |
| [Ion.cframe](/api/Ion#cframe) | 18 B | Full `vec3` position (12 B) plus `rot48` orientation (6 B). |
| [Ion.cframeQ](/api/Ion#cframeq) | Variable | Composable quantized `CFrame` combining a position codec with an optional rotation codec (default `Ion.rot32`). |

## Combinators

| Combinator | Description |
| :--- | :--- |
| [Ion.opt](/api/Ion#opt) | Optional value. Inside `Ion.struct`, its 1-bit presence flag hoists into the leading bit-header. |
| [Ion.struct](/api/Ion#struct) | Canonical bit-hoisted record. Sorts fields deterministically: bit-header, fixed fields, then dynamic fields. |
| [Ion.tagged](/api/Ion#tagged) | Discriminated union keyed by `tagKey` (default `"tag"`). |
| [Ion.array](/api/Ion#array) | Variable-length array with inferred prefix (`u8` / `u16` / `varint`). Auto-bitpacks `Ion.bool` and specializes `vec3`, `str`, and fixed-width elements. |
| [Ion.fixedArray](/api/Ion#fixedarray) | Fixed-count array with zero length prefix. |
| [Ion.map](/api/Ion#map) | Key-value dictionary with inferred entry count prefix. |
| [Ion.keyedArray](/api/Ion#keyedarray) | Struct array indexed by a unique `keyField` for order-insensitive [Ion.delta](/api/Ion#delta) diffing. |

::: tip Always bound dynamic fields
Pass `maxBytes` to `Ion.str` and `Ion.bytes`, and pass `maxCount` / `maxEntries` to `Ion.array`, `Ion.map`, `Ion.keyedArray`, and `Ion.soa`. Bounding sizes both tightens wire length prefixes (`u8` instead of `varint`) and rejects oversized hostile payloads early.
:::
