---
title: Getting Started
description: Install Ion in Roblox or standalone Luau, define a shared protocol, and send typed events and RPCs.
sidebar_position: 1
---

# Getting Started

Ion packs typed Luau schemas into binary buffers over two shared remotes per network: one `RemoteEvent` for reliable traffic and one `UnreliableRemoteEvent` for lossy updates. Requiring `Ion` creates no remotes and starts no Heartbeat loops until you call [Ion.net](/api/Ion#net).

## Installation

Download `Ion.rbxm` from [GitHub Releases](https://github.com/OpenLuau/Ion/releases) and place it in `ReplicatedStorage`, map `src/` directly to `ReplicatedStorage.Ion` in Rojo, or build either target locally:

::: code-group

```sh [Rojo (full runtime)]
rojo build default.project.json -o Ion.rbxm
```

```sh [Rojo (standalone codecs only)]
rojo build serializer.project.json -o IonCodecs.rbxm
```

:::

The `serializer.project.json` build bundles `serializer/init.luau` and the six codec submodules with no remote instances or Heartbeat loops.

## Define a shared protocol

Create a shared `ModuleScript` beside `Ion` in `ReplicatedStorage`:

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

Luau's New Solver infers `"Dash" | "Shield"` directly from `Ion.enum` and propagates exact argument types to both client and server channels.

## Handle events on the server

Put a `Script` in `ServerScriptService`. Server handlers receive `player` as their first argument. Use `on` for short, non-yielding handlers and `onAsync` for handlers that yield (runs on pooled coroutines):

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

::: tip Server authority
Ion validates every inbound client buffer against the schema before any listener runs, so malformed payloads never reach your callbacks. Your server handlers still enforce permissions, cooldowns, and game rules.
:::

## Subscribe and send from the client

Put a `LocalScript` in `StarterPlayerScripts`. Register client listeners before sending initial ready signals:

```luau [StarterPlayerScripts/Cast.client.luau]
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Net = require(ReplicatedStorage.Net)

Net.Cooldown.on(function(skill, seconds)
	print(skill, seconds)
end)

Net.Cast.send("Dash")
```

## Request/response RPCs

When a client needs a typed reply from the server, declare a channel with [Ion.rpc](/api/Ion#rpc):

::: code-group

```luau [ReplicatedStorage/Shop.luau]
--!strict
local Ion = require(script.Parent.Ion)

local Offer = Ion.struct({
	available = Ion.bool,
	price = Ion.u32,
})

return Ion.net("Shop", {
	GetOffer = Ion.rpc(Ion.u16, Offer),
})
```

```luau [ServerScriptService/Offers.server.luau]
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shop = require(ReplicatedStorage.Shop)

local prices = { [42] = 75, [73] = 120 }

Shop.GetOffer.handle(function(_player, itemId)
	local price = prices[itemId]
	return {
		available = price ~= nil,
		price = price or 0,
	}
end)
```

```luau [StarterPlayerScripts/Price.client.luau]
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shop = require(ReplicatedStorage.Shop)

local ok, offer = pcall(Shop.GetOffer.call, 42, 5)
if ok and offer.available then
	print(offer.price) -- 75
end
```

:::

Always pass an explicit timeout (seconds) to `ch.call(req, timeout)` and wrap calls in `pcall`, since a timeout raises an error.

## Schema handshake

When a client connects, Ion validates the schema handshake (`ion/0.2|...`) automatically and rejects mismatched channel definitions immediately instead of silently misinterpreting wire bytes.

## Verify a local checkout

From a clone of [OpenLuau/Ion](https://github.com/OpenLuau/Ion), verify the runtime, AOT parity, and Luau New Solver type contracts locally without Roblox Studio:

```sh
lune run tools/check -- --require-types
```
