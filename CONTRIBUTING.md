# Contributing to Ion

Start with a failing test that shows what a developer would observe. A change to a codec, a queue or generated code can affect both ends of a connection.

## Set up

Run commands from the repository root. Install [Lune](https://lune-org.github.io/docs/), Python 3.10+, [StyLua](https://github.com/JohnnyMorganz/StyLua) and [Luau](https://github.com/luau-lang/luau) with `luau-ast` on PATH. [Rojo](https://rojo.space/) builds the Studio artifacts. Only the [five-library comparison](BENCHMARKS.md#reproduce-the-chart) needs external networking packages.

## Check your changes

```sh
lune run tools/check
lune run tools/checkPlugin
lune run tools/ion check tests/fixtures/Schema.luau
python tools/test_cli.py lune run tools/ion.luau
python tools/format.py --check
```

The runtime tests deliberately trigger listener failures. Look for the final pass count and a zero exit code. Run `python tools/format.py` to fix formatting. Set `STYLUA` or `LUAU_AST` to override the executable paths. Keep arguments and arrays inline, dictionary fields on separate lines and callback bodies readable.

| If you change | Check before opening a PR |
|---|---|
| [Codecs](src/Serializer.luau) | Compare ordinary and compiled bytes. Test the limit, one over, truncated prefixes and trailing bytes. |
| [Delivery](src/Network.luau) | Put an invalid send between two valid sends. Check ordering, recipients, counters and cleanup after disconnect or destroy. |
| [Public types](src/Ion.luau) | Extend [TypeContracts](tests/TypeContracts.luau). Check inference with the new Luau solver and update the [API](docs/API.md). |
| [Generator](tools/generator.luau) | Regenerate with `lune run tools/ion compile tests/fixtures/Schema.luau`. Review the generated diff and verify both CLI and plugin output. |
| [Plugin](plugin) | Check narrow and wide docks, Preview → Write → Undo, pending editor changes and traffic across two Play sessions. |
| Performance | Run the [same workloads](BENCHMARKS.md) on both revisions. Include raw results, writer settings, byte changes and any slower cases. |

## Build the models

```sh
rojo build default.project.json -o Ion.rbxm
rojo build serializer.project.json -o Serializer.rbxm
rojo build plugin.project.json -o IonCompiler.rbxm
```

Only the first model is required for networking. The standalone serializer and Studio plugin are separate artifacts.

## Studio checks

```sh
rojo build tests.project.json -o IonTests.rbxl
```

Open **IonTests.rbxl**, start Play and run the following in the **server** Command Bar to cover Roblox-only codecs.

```luau
print(require(game.ServerStorage.UnitTest.RunUnitTest)())
```

For UI changes, follow the [local plugin setup](plugin/README.md#try-it-locally). The portable harness uses mock controls. Include a screenshot of the affected state in your PR.

## Gameplay workloads

Use `python tools/scenarios.py --against HEAD --passes 15` for working tree changes. After committing, pass the earlier revision instead. Compare each group and the slowest regressions alongside the [upstream suite](BENCHMARKS.md). Keep identical workloads and delivery checks on both revisions. Run CPU benchmarks one at a time.

For changes to Actor routing, build `rojo build parallel.project.json -o IonParallel.rbxl` and run it in Studio. Check `IONPAR done` and compare small and large jobs. Keep the serial default and report [Studio and headless timings](docs/Performance.md) separately.

## Submit

Explain the behavior that changed, how to reproduce it and which checks you ran. Call out changes to wire compatibility, generated bindings or deployment order. Keep unrelated benchmark history and built models out of the diff.
