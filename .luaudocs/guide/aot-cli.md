---
title: AOT Compiler CLI
description: Optional wire-identical AOT code generator using Lune for lower CPU overhead on hot schemas.
sidebar_position: 6
---

# AOT Compiler CLI

Ion v0.2 runs in pure Luau with no build step. When a hot schema needs lower CPU overhead, `tools/ion.luau` compiles a schema factory into a `--!native --!optimize 2` Luau module with [Lune](https://lune-org.github.io/docs/). No Roblox Studio session is needed.

```sh
lune run tools/ion compile path/to/Schema.luau
lune run tools/ion check path/to/Schema.luau
```

## Schema factory contract

Write a standalone Luau module that returns a function accepting `Ion` and returning a table of channel specs (`Ion.toServer`, `Ion.toClient`, `Ion.rpc`) or standalone codecs:

```luau [ReplicatedStorage/Schema.luau]
return function(Ion)
	local Entity = Ion.struct({
		id = Ion.u16,
		hp = Ion.u8,
		pos = Ion.vec3Q(1 / 16),
		grounded = Ion.bool,
	})

	return {
		Move = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true }),
		Snapshot = Ion.toClient(Ion.soa(Entity, { max = 256, delta = { "id" } }), { unreliable = true }),
		BuyItem = Ion.rpc(Ion.u16, Ion.bool),
	}
end
```

The CLI executes the schema module locally in Lune without Roblox `game` globals or services. Only compile trusted schema files, avoid `game:GetService(...)` calls inside the factory, and keep the returned table deterministic.

## Commands and options

```sh
lune run tools/ion compile <Schema.luau> [-o <Output.luau>] [--strict] [--force]
lune run tools/ion check   <Schema.luau> [-o <Output.luau>] [--strict]
```

| Flag / Command | Behavior |
| :--- | :--- |
| `compile` | Generates the AOT bindings module and writes it to the target path. |
| `check` | Generates the module in memory and compares it byte-for-byte with disk. Exits with code `1` if missing or stale. |
| `-o <Output.luau>` | Custom output path. When omitted, writes `<Schema>.compiled.luau` beside the input schema. |
| `--strict` | Exits with code `1` if any codec in the schema cannot be AOT-compiled, so `Compiled.create` is always emitted. |
| `--force` | Allows `compile` to overwrite an existing file that does not carry Ion's generated file header. |

### File safety guards

`compile` always refuses to overwrite the input schema file, even with `--force`. If a different output file already exists without Ion's generated header, `compile` stops unless you pass `--force`.

## Using the generated module

Sync the Ion runtime, your schema module, and the generated module into `ReplicatedStorage`. Pass `compiled` to [Ion.net](/api/Ion#net):

```luau [ReplicatedStorage/Protocol.luau]
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ion = require(ReplicatedStorage.Ion)
local schema = require(ReplicatedStorage.Schema)(Ion)
local compiled = require(ReplicatedStorage.Compiled)

return Ion.net("Game", schema, {
	compiled = compiled,
})
```

`Ion.net` delegates directly to `compiled.create` (flat upvalue cursors, 1-slot hot peer cache, inlined payload writes, and balanced binary-search event dispatch) while preserving full Luau New Solver type inference from `schema`.

Both paths consume the exact same canonical layout planner (`src/Plan.luau`) and produce bit-for-bit identical wire bytes, so an AOT server can talk to a runtime-only client without coordination. Standalone codecs are also exported on `compiled.codecs` and can be attached to delta codecs with [Ion.bindDelta](/api/Ion#binddelta).

## CI and regression checks

Commit the generated module beside your schema and verify freshness in CI using the same path and flags:

```sh
lune run tools/ion check tests/fixtures/Schema.luau -o tests/fixtures/Compiled.luau
```

To run the CLI regression suite from the Ion repository root:

```sh
python3 tools/test_cli.py
```
