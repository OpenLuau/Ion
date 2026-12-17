# Ion AOT CLI

Ion v0.2 runs in pure Luau with no required build step. When you want peak CPU throughput on hot schemas, `tools/ion.luau` compiles a schema factory into a self-contained `--!native --!optimize 2` Luau module with [Lune](https://lune-org.github.io/docs/). No Studio session is required.

```sh
lune run tools/ion compile path/to/Schema.luau
lune run tools/ion check path/to/Schema.luau
```

## Schema factory contract

Write a standalone Luau module that returns a function accepting `Ion` and returning a table of channel specs (`Ion.toServer`, `Ion.toClient`, `Ion.rpc`) or standalone codecs:

```luau
-- Schema.luau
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

- `compile`: Generates the AOT bindings module and writes it to the target path.
- `check`: Generates the module in memory and compares it byte-for-byte with the file on disk. Exits with code 1 if the file is missing or out of date.
- `-o <Output.luau>`: Sets a custom output path. When omitted, the CLI writes to `<Schema>.compiled.luau` beside the input file (replacing the trailing `.luau` suffix).
- `--strict`: Fails with exit code 1 if any codec in the schema cannot be AOT-compiled (partial compilation), so full-network `Compiled.create` is always emitted. Pass `{ validate = true }` to `Ion.net` for runtime-checked outbound writers.
- `--force`: Allows `compile` to overwrite an existing file that does not carry Ion's generated file header.

### File safety guards

To prevent accidental data loss, `compile` enforces two overwrite guards:

1. **Self-overwrite protection:** Writing to the input schema path itself is always refused, even when `--force` is passed.
2. **Non-generated file protection:** If the target path already exists and does not start with the Ion generated header, `compile` refuses to overwrite it unless `--force` is explicitly provided.

## Using the generated module

Sync the Ion runtime, your schema module, and the generated compiled module into `ReplicatedStorage` with Rojo, then pass `compiled` to `Ion.net`:

```luau
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ion = require(ReplicatedStorage.Ion)
local schema = require(ReplicatedStorage.Schema)(Ion)
local compiled = require(ReplicatedStorage.Compiled)

return Ion.net("Game", schema, {
	compiled = compiled,
})
```

`Ion.net` delegates directly to `compiled.create` while keeping full Luau New Solver type inference from `schema`. Runtime-only peers and compiled peers consume the same layout planner (`src/Plan.luau`) and produce bit-for-bit identical wire bytes, so both sides interoperate freely.

If your schema factory returns standalone codecs instead of network channels, the generated module exports their compiled bindings on `compiled.codecs`.

## CI and testing

Commit the generated module alongside your schema and run `check` in CI with the same path and flags used to compile it:

```sh
lune run tools/ion check tests/fixtures/Schema.luau -o tests/fixtures/Compiled.luau
```

To run the CLI regression suite from the repository root:

```sh
python3 tools/test_cli.py
```
