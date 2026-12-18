---
layout: home
title: Ion
titleTemplate: Type-safe binary networking for Luau
description: Type-safe binary networking for Roblox and Luau. One module, automatic batching, and optional wire-identical AOT compilation.

hero:
  name: Ion
  text: One schema for both sides.
  tagline: Type-safe binary networking for Roblox and Luau. Define channels once in Luau with automatic batching, compact buffers, and no required build step.
  image:
    src: /mark.svg
    alt: OpenLuau Ion
  actions:
    - theme: brand
      text: Get Started
      link: /guide/getting-started
    - theme: alt
      text: API Reference
      link: /api/Ion
    - theme: alt
      text: Benchmarks
      link: /guide/benchmarks

features:
  - title: Typed on both sides
    details: Define codecs and channels once in plain Luau. Luau New Solver infers exact unions, structs, and callback arguments for client and server without external codegen.
    link: /guide/getting-started
    linkText: Quick start
  - title: Compact wire format
    details: Automatic struct bit-headers, byte-packed arrays, quantized spatial codecs, columnar SoA snapshots, and copy-on-write deltas keep packets small.
    link: /guide/compression
    linkText: Compression
  - title: Atomic server validation
    details: Client-to-server buffers pass bounds, canonical varint, finite-float, padding, and budget checks before any listener runs (0/600 leaked callbacks on malformed frames).
    link: /guide/networking#safety-and-trust-boundaries
    linkText: Trust boundaries
  - title: Optional AOT compiler
    details: Run in pure Luau with no build step, or compile hot schemas with tools/ion.luau into wire-identical Luau modules for lower CPU overhead.
    link: /guide/aot-cli
    linkText: AOT CLI
---

## Define once, call with full inference

Put `Ion` in `ReplicatedStorage` and declare a shared protocol module beside it:

::: code-group

```luau [ReplicatedStorage/Net.luau]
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

```luau [StarterPlayerScripts/Cast.client.luau]
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Net = require(ReplicatedStorage.Net)

Net.Cooldown.on(function(skill, seconds)
	print(skill, seconds)
end)

-- Misspelling "Dash" as "Dahs" fails typechecking before Play.
Net.Cast.send("Dash")
```

```luau [ServerScriptService/Cooldown.server.luau]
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

:::

Your code sends `"Dash"`, and Ion transmits its numeric ID in **2 bytes** before transport overhead (1 byte for the channel header, 1 byte for the ability). Channel and controller functions use dot-call syntax so local hoisting (`local sendCast = Net.Cast.send`) works without closures.

## Interactive tools

- <a href="/ion/tools/benchmarks/" target="_self"><strong>Benchmarks Explorer</strong></a>: Compare native (`--codegen -O2`) and interpreter (`-O2`) runs against other libraries, inspect Studio client-receive samples, and export per-case numbers.
- <a href="/ion/tools/inspector/" target="_self"><strong>Wire Frame Inspector</strong></a>: Step through batched Wire v0.2 frames byte by byte and test how atomic validation drops truncated or malformed batches.
