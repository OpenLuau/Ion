# Ion CLI

Compile a trusted schema factory from the repository root with [Lune](https://lune-org.github.io/docs/). No plugin or Studio session is required.

```sh
lune run tools/ion preview tests/fixtures/Schema.luau
lune run tools/ion check tests/fixtures/Schema.luau
```

`preview` reports what would change. `check` compares the generated module with the file on disk. Neither command writes the output. The compiler executes the schema factory, so review it first.

The Windows examples below use a [standalone build](#portable-use-and-development) in the project root. From the Ion checkout, replace `.\ion.exe` with `lune run tools/ion` and use paths relative to that checkout.

## Start a project

Run these commands in a new folder. Skip `init` if you already have a schema.

~~~powershell
.\ion.exe init
.\ion.exe watch
~~~

`init` creates `Schema.luau` and `Compiled.luau`. Open the schema and save a change. Watch checks the input every 250 ms, keeps the last good output on errors and skips identical writes. Press Ctrl+C to stop.

For an existing Rojo project, use the path to your schema. The output defaults to `Compiled.luau` beside it. Create the parent folders first.

~~~powershell
.\ion.exe preview src/shared/Schema.luau
.\ion.exe compile src/shared/Schema.luau
.\ion.exe watch src/shared/Schema.luau
~~~

`preview` shows the output path, whether it would be created, updated or blocked, writer mode, source size and codec coverage without writing. Use `-o path/to/Bindings.luau` to choose another output relative to your working directory. The compiler refuses to replace unrelated files.

## VS Code

Merge this task into the `tasks` array in `.vscode/tasks.json`. Run **Tasks: Run Task** and choose **Ion watch**. Adjust the schema path to match your project.

~~~json
{
  "label": "Ion watch",
  "type": "process",
  "command": "${workspaceFolder}/ion.exe",
  "args": ["watch", "src/shared/Schema.luau"],
  "isBackground": true,
  "problemMatcher": []
}
~~~

## Use the generated module

Sync both files with Rojo. This example assumes the matching Ion runtime, Schema and Compiled modules are in ReplicatedStorage. Require this shared protocol from both sides.

~~~luau
local shared = game:GetService("ReplicatedStorage")
local Ion = require(shared.Ion)
local schema = require(shared.Schema)(Ion.Serializer)

return Ion.create("Example", {
    Tick = Ion.toClient(schema.Tick),
}, { compiled = require(shared.Compiled) })
~~~

Only compile trusted code. The CLI executes the schema locally. Use a self-contained module returning a function of `S` that returns an event map. Keep it deterministic because compilation can call it multiple times. Vector3 is available. Avoid Studio services and project imports. Watch tracks only the input file.

## Tuning and CI

~~~powershell
.\ion.exe compile Schema.luau --auto
.\ion.exe check Schema.luau --auto
~~~

- `--auto` uses the Studio plugin’s sender autotuner on the factory’s third return value, such as `return events, nil, {Tick = frame}`. Each frame holds 1 to 1024 representative payloads. The starter includes samples. Local timings can differ from Studio, so measure in your game before relying on a speedup.
- `--hot=Tick,Move` manually specializes named senders. Choose either this option or `--auto`.
- Default builds include checked and trusted writers. Runtime validation stays enabled by default. Use `--strict-only` to omit trusted writers.
- Commit the generated file and run `check` with the same flags and paths in CI. It exits 1 for stale, missing or invalid output. `check --auto` reuses the saved tuning choices without timing again. This also works on Auto output saved by the Studio plugin. Include `--strict-only` if that writer mode was selected. Recompile when samples change to refresh those choices.

## Portable use and development

With Lune 0.11.1, use the bundled script from your project folder.

~~~sh
lune run ion-cli.luau watch src/shared/Schema.luau
~~~

From the Ion repository root, run from source or rebuild the Windows package.

~~~sh
lune run tools/ion check tests/fixtures/Schema.luau
lune run tools/bundleCLI ../ion-cli.luau
lune build ../ion-cli.luau -o ../ion.exe
python tools/test_cli.py lune run tools/ion.luau
python tools/test_cli.py lune run ../ion-cli.luau
~~~
