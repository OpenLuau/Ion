# Working with Ion

Ion is a Roblox networking library. Start with [the runnable protocol](README.md#quick-start) and the [API reference](docs/API.md). For runtime or tooling work, jump to [Changing Ion](#changing-ion). Run commands from the repository root.

## Evaluate and install

- Check whether the game already uses a protocol, code generator or replication framework. Reuse it when it meets the requirements. Ion covers typed messages, queries, serialization and optional batching. It does not manage persistent state, player permissions or rate limits.
- Inspect [default.project.json](default.project.json) for the exact runtime hierarchy. Map its root ModuleScript to `ReplicatedStorage.Ion` and preserve its four children. Do not copy plugin, CLI, benchmark or test modules into the game. A project that only needs codecs can use [serializer.project.json](serializer.project.json).
- To verify a checkout without Studio, run `lune run tools/check`. To build the runtime, run `rojo build default.project.json -o Ion.rbxm`. Do not assume a published package name or a global CLI.
- Check a new integration in Play. Require the protocol once on each side, register the client listener before sending a ready signal, then verify the response and both sets of counters. A successful build alone does not exercise delivery.

## Using Ion in a game

1. Find the existing network with `rg -n 'Ion\.create|Ion\.toServer|Ion\.toClient|Ion\.query' -g '*.luau'`. Follow its schema, options and module paths. Search for the event name on **both peers** before changing it.
2. Decide who owns the state, who needs the update, whether loss is acceptable and the maximum payload. Send the smallest input the server needs to decide the outcome.
3. Define each channel once in a shared ModuleScript. Require it on the server at startup. Connect client listeners before requesting initial state. Early events are not replayed.

| Intent | Declaration | Sender → receiver |
|---|---|---|
| Client requests an action | `Ion.toServer(codec)` | Client `:Fire(value)` → server `:OnServer(function(player, value) … end)` |
| Server updates one client | `Ion.toClient(codec)` | Server `:FireClient(player, value)` → client `:OnClient(function(value) … end)` |
| Client needs a reply | `Ion.query(request, response)` | Client `:Invoke(value, seconds)` → server `:OnInvoke(function(player, value) … end)` |

- Use the server callback's `player`. Check ownership, permissions, current state and request frequency before applying changes. A valid codec only establishes that the value fits its schema.
- Wrap yielding queries in `pcall` and pass an explicit timeout. The network's `timeout` controls startup. Queries send immediately, so flush first if a query depends on a queued event.
- Disconnect subscriptions when their owner goes away. Only the network owner should call `net:Destroy()`. Destruction discards queued sends and invalidates bound senders.

For a first network, use the [complete client and server example](README.md#quick-start). For generated bindings, keep the **codec map** separate from the **channel declarations**.

~~~luau
-- Schema.luau • input to the CLI or Studio plugin
return function(S)
    return {
        SelectSlot = S.u8,
        Inventory = S.array(S.u16, 64),
    }
end
~~~

~~~luau
-- Protocol.luau • alongside Ion, Schema and Compiled
local Ion = require(script.Parent.Ion)
local codecs = require(script.Parent.Schema)(Ion.Serializer)

return Ion.create("Inventory", {
    SelectSlot = Ion.toServer(codecs.SelectSlot),
    Inventory = Ion.toClient(codecs.Inventory),
}, Ion.batched(require(script.Parent.Compiled)))
~~~

Generate the sibling module with `lune run tools/ion compile path/to/Schema.luau`. The compiler executes the factory. Keep it trusted, self-contained and deterministic. Omit the third argument to `Ion.create` for checked immediate delivery without generated code. See [CLI flags and CI](docs/cli.md#tuning-and-ci).

## Choosing a delivery path

| Workload | Start here | Watch for |
|---|---|---|
| Identical update for multiple players | `:FireAll(value)`, `:FireExcept(player, value)` or `:FireList(players, value)` | Use distinct recipients. Keep private state out of broadcasts. |
| Frequent small events | `batch = true` or `Ion.batched(compiled)` | Encoding happens on send. Queues flush on Heartbeat, overflow or `:Flush()`. Flushing every call defeats batching. |
| Hot client input loop | Bind `local send = net.SelectSlot:Sender()` once, then call `send(slot)` | Still one logical event per call. |
| Dense list of fixed-size events | `:FireMany(values)` or `:FireClientMany(player, values)` | Split at `net:Describe().events` → matching event's `bulkLimit`. Zero means use ordinary sends. Use an array codec for one logical message. |
| Replaceable snapshots | `{ unreliable = true }` on the event | Include a sequence number and reject stale updates. Keep purchases and state transitions reliable. |
| Repeated identical reliable values | Measure `shareRepeats = true` with batching and matching compiled bindings | Received tables can be shared and frozen. Changing data can cost more. Incompatible with `trustedSend`. |

Keep checked writes by default. Use `sync = true` only for short, non-yielding handlers. It excludes `pooled`. For fewer callbacks, use a [batch listener](docs/API.md#receive-a-list) instead of subscribing twice.

**Size before tuning.** Bound strings in bytes and arrays in elements. Use dense one-based arrays. `S.struct` rejects extra fields. Use `S.pick` for intentional projection. Check [coordinate ranges](docs/API.md#serializer) before quantizing. Ordinary frames including headers are limited to 65,536 B reliable or 960 B unreliable. IDs 1–254 cost one byte, larger IDs cost three. The 8 KiB reliable batch target is also the bulk-send limit.

**Diagnose before changing settings.** Compare `:Describe()` on both peers for IDs, direction, reliability, signature, compilation and size limits. Sample `:Stats()` or Studio **Ion → Traffic** outside hot loops. Counters measure logical payload bytes and intended recipients. Use captured buffers for actual encoded sizes.

## Changing Ion

| Change | Start in | Regression coverage |
|---|---|---|
| Public API and inference | `src/Ion.luau` | `tests/TypeContracts.luau` and [API reference](docs/API.md) |
| Validation, layout and signatures | `src/Serializer.luau` | `tests/Serializer_Test.luau`, `tests/Compiled_Test.luau` |
| IDs, queues, decoding, subscriptions and queries | `src/Network.luau` | `tests/Network_Test.luau`, `tests/Integration_Test.luau` |
| Roblox instances and scheduling | `src/Transport.luau`, `src/Dispatch.luau` | Portable transport doubles plus [Studio checks](CONTRIBUTING.md#studio-checks) |
| Generated code and tooling | `tools/generator.luau`, `tools/ion.luau`, `plugin/Compiler.luau` | CLI and plugin parity, ordinary and compiled peers |

- Keep the runtime standalone. Only the transport owns replicated instances. Preserve strict Luau inference, avoid casts and keep `any` confined to dynamic boundaries.
- Treat IDs, directions, reliability, signatures and negotiated framing as a shared contract. Adding an alphabetically earlier event can renumber unpinned IDs. Check both peers and document any coordinated rollout.
- Test exact limits, one over, truncation, trailing bytes and invalid values. A malformed final event must prevent **all** callbacks for that frame. A failed local send must leave earlier valid events intact.
- For queue changes, interleave broadcasts and private sends. Verify order, recipients, counters, disconnects, handler errors and teardown. For repeat sharing, mutate the same input table between sends.
- Compare ordinary and compiled bytes and decoded values. Regenerate fixtures with `lune run tools/ion compile tests/fixtures/Schema.luau`. Never hand-edit `Compiled.luau` or bundled CLI output.

### Verify the affected paths

| Scope | Command |
|---|---|
| Runtime or generated code | `lune run tools/check` |
| Generated fixture freshness | `lune run tools/ion check tests/fixtures/Schema.luau` |
| Plugin or shared compiler | `lune run tools/checkPlugin` |
| CLI or shared compiler | `python tools/test_cli.py lune run tools/ion.luau` |
| Luau formatting | `python tools/format.py --check` |

The portable suite deliberately triggers listener errors. Check the final pass line and exit status. Type-check public changes with the new Luau solver. See [Contributing](CONTRIBUTING.md) for formatting and builds.

For performance work, follow [the pinned benchmark procedure](BENCHMARKS.md#reproduce-the-chart). Use `--out` for experiments to preserve published results. Hold inputs, validation and delivery semantics constant when isolating a change. Report settings, slower cases and incomplete deliveries. Separate static from moving inputs and headless processing from Studio transport. Refresh the CSV, charts, tables and summary together when publishing.

## Performance changes

Use `python tools/scenarios.py --against HEAD --passes 15` for working tree changes. After committing, pass the earlier revision instead. Compare each group and the slowest regressions alongside the [upstream suite](BENCHMARKS.md). Keep identical workloads and delivery checks on both revisions. Run CPU benchmarks one at a time. The published chart requires three rounds of ten passes. Report absolute medians as well as the normalized ratios.

For changes to Actor routing, build `rojo build parallel.project.json -o IonParallel.rbxl` and run it in Studio. Check `IONPAR done` and compare small and large jobs. Keep the serial default and report [Studio and headless timings](docs/Performance.md) separately.
