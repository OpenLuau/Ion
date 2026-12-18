# Contributing to Ion

Start with a failing test that reproduces the behavior you want to fix or add. Changes to codecs, layout planning, framing, or AOT codegen affect both peers on a connection, so verify runtime and compiled parity on every change.

## Prerequisites

Run commands from the repository root. Install the pinned toolchain in [rokit.toml](rokit.toml) (`luau`, `lune`, `rojo`, `stylua`, `luau-lsp`) plus Python 3.10+. Only the multi-library benchmark suite in [BENCHMARKS.md](BENCHMARKS.md) downloads external competitor repositories into `bench/.cache/`.

## Verify your changes

Run the full portable verification suite before opening a PR:

```sh
lune run tools/check -- --require-types
lune run tools/ion check tests/fixtures/Schema.luau -o tests/fixtures/Compiled.luau
python3 tools/test_cli.py
python3 -m unittest discover -s tests
python3 bench/benchmark.py --verify
stylua --check .
```

Pass `LUAU_LSP_DEFS=/path/to/globalTypes.d.luau` if `luau-lsp` type definitions are not in `~/.cache/sert/luau-lsp/`. GitHub Actions runs this full matrix in [`.github/workflows/ci.yml`](.github/workflows/ci.yml).

Run `stylua .` to format Luau files according to [stylua.toml](stylua.toml).

| Area changed | What to check |
| --- | --- |
| Codecs (`src/Codecs.luau`, `src/Cursor.luau`, `src/Plan.luau`, `src/Safety.luau`, `src/SoA.luau`, `src/Delta.luau`) | Verify exact limits, one-over limits, truncation, trailing bytes, non-zero padding bits, non-finite floats, and runtime vs AOT byte parity. |
| Network runtime (`src/Network.luau`, `src/Transport.luau`, `src/Dispatch.luau`, `src/Parallel.luau`) | Verify atomic server frame rejection, rollback on outbound validation errors, recipient isolation (`send`, `broadcast`, `sendList`, `sendExcept`), stats counters, RPC timeouts, and `destroy()` cleanup. |
| Public types (`src/init.luau`, `serializer/init.luau`) | Update [tests/TypeContracts.luau](tests/TypeContracts.luau), check New Solver inference, keep doc comments and `.luaudocs/` guides in sync, and run `npx --yes luaudocs@latest build --emit-only --strict`. |
| AOT generator and CLI (`tools/generator.luau`, `tools/netGenerator.luau`, `tools/soaDeltaGen.luau`, `tools/ion.luau`) | Regenerate fixtures with `lune run tools/ion compile tests/fixtures/Schema.luau -o tests/fixtures/Compiled.luau`, inspect the diff, and run `lune run tools/check -- --require-types` plus `python3 tools/test_cli.py`. |
| Benchmarks (`bench/`) | Run `python3 -m unittest discover -s tests` and `python3 bench/benchmark.py --verify`. |

## Build Rojo models

Verify all four Rojo project files build cleanly after structural or module-path changes:

```sh
rojo build default.project.json -o Ion.rbxm
rojo build serializer.project.json -o IonCodecs.rbxm
rojo build tests.project.json -o IonTests.rbxl
rojo build parallel.project.json -o IonParallel.rbxl
```

- `default.project.json` packages the full Ion v0.2 runtime (`src/`).
- `serializer.project.json` packages the standalone codec bundle (`serializer/init.luau` plus `Codecs`, `Cursor`, `Plan`, `Safety`, `SoA`, and `Delta`) with no remotes or Heartbeat loops.
- `tests.project.json` builds the Studio test place.
- `parallel.project.json` builds the Studio Parallel Luau crossover benchmark place.

## Studio checks

Build the test place and open it in Roblox Studio to exercise Roblox-native types (`CFrame`, `Color3`, `Vector2`, `Vector3`) and real `RemoteEvent` instances:

```sh
rojo build tests.project.json -o IonTests.rbxl
```

Open `IonTests.rbxl`, press Play, and run the following in the server Command Bar:

```luau
print(require(game.ServerStorage.UnitTest.RunUnitTest)())
```

## Submitting a pull request

Describe the behavior that changed, how you verified it, and any impact on wire format, schema handshakes, or generated AOT output. Keep temporary `.rbxm`/`.rbxl` builds and unrelated benchmark artifacts out of the diff.
