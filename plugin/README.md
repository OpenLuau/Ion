# Ion for Studio

The **Traffic** tab shows live Ion payload rates during Play. The **Compile** tab previews your schema and generates ordinary Luau in Edit mode. Both are optional. Players only need the runtime and any generated ModuleScript you use.

## Try it locally

Build the plugin from the repository root with `rojo build plugin.project.json -o IonCompiler.rbxm`.

1. In Studio, insert **IonCompiler.rbxm** into **ServerStorage**. Select the root **IonCompiler** script and choose **Plugins → Save as Local Plugin**. Keep the installed plugin and remove the temporary script from ServerStorage. See [Roblox’s local plugin guide](https://create.roblox.com/docs/studio/plugins#save-plugin-script).
2. Select a trusted schema ModuleScript in Explorer. Open **Plugins → Ion → Compile** and click **Preview**. The factory runs with plugin permissions.
3. Choose **Write Compiled** to create or update the sibling ModuleScript. Review the output before saving. After any schema change, preview again.
4. Use **Traffic** during Play with inspection enabled on your network.

If a Rojo project owns the generated file, use [the command-line generator](../docs/cli.md) or copy the Studio output back into source control before the next sync.

## Choose which events to optimize

**Writers · All** includes the normal strict writer and optional faster server policies. Click it to choose **Writers · Strict only** if your game always validates outgoing records. The smaller output keeps generated readers and strict writes. This choice overrides type-only and trusted requests on the updated runtime. The preview shows source bytes, which differ from payload bytes. Changing modes clears the preview. The selector starts on All each plugin session, so check it before regenerating.

Leave **Hot events** blank for the default writers. Enter names such as `Tick,Move` or paste a Traffic report containing a `--hot=` line. Review the extracted names before previewing. Reports can include names from multiple networks. Remove any that do not belong to the selected schema.

**Auto** times the sample frames in the third value returned by your factory, for example `return events, nil, { Tick = frame }`. Click **Preview** to run it. Click **Auto** again to restore the manual list. Auto saves the winning choices in the generated module so the CLI can run `check --auto` without timing them again. Use the same writer mode on both sides.

The line above the scroll area shows compiled layouts, total layouts, generated source size and writer mode. The report lists payload sizes separately. If a layout stays standard, Ion uses its regular codec for that event.

## Read live traffic

For repeat-sharing channels, **% reused** shows the fraction of sends served by exact snapshot comparisons during this sample. Frozen identity hits are excluded. This percentage measures avoided serialization, not bandwidth savings. Regenerate codecs and update the runtime to enable the comparison.

Ion enables Studio inspection by default for each network. To exclude a network, pass `inspect = false` in that network’s options. The inspector reads local counters on the current simulation side. It does not collect payload contents, send diagnostic traffic to another player or run this bridge on a live server.

- **Sent**, **Received** and **Events / s** show the latest interval. Rates use the elapsed time between readings. A server broadcast counts each intended recipient. A send is counted at enqueue time, so it is not proof of delivery.
- The graph shows combined sent and received payload for the last 60 active samples. Its peak sets the scale. A kB is 1,000 bytes. The numbers exclude event headers, engine overhead and transport compression.
- **Events** ranks active events by total payload. Each bar shows that event’s share. **Show more** displays the next 12 events.
- **Fields** shows bytes per second for each reported field. Layouts with known field sizes can report their costs without extra encoding. For other layouts, enable `profile = true` briefly in the network options. Field profiling adds runtime work even when the panel is hidden. Turn it off again after diagnosing the issue.
- Suggestions are estimates. Confirm position range and acceptable rounding before changing a vector format. Batching trades delivery timing for fewer remote calls.
- The percentage beside **B/event** shows the event’s share of total sent and received payload bytes for that sample.
- **Report** freezes one text snapshot while monitoring continues. Click the text, select all and copy. It includes event names, codec signatures, delivery settings, totals, visible fields and suggestions. Check names before sharing it. **Back** restores live rows.
- **Duplicates** means two receivers with the same network name were detected. The first is counted. Reuse a single shared protocol on each side.
- **Pause** freezes the view and stops requests. **Resume** starts a fresh interval. **Reset** clears panel history without changing the game’s own counters. Hiding the widget or switching to Compile also stops requests.

If the panel is waiting for a network, confirm you are playing with the updated Ion model, the protocol has been required on this side and inspection is enabled. An event appears only when it sends or receives during the sampled interval.

## Use your own schema

Create a **Schema** ModuleScript in ReplicatedStorage. Keep it self-contained. Preview reads the current editor text and runs a temporary, detached copy each time. It has no parent or child modules.

```luau
return function(S)
    return {
        Move = S.struct({ id = S.u16, position = S.vector3 }),
    }
end
```

Generate **Compiled**, then reference it in your shared protocol.

```luau
local storage = game:GetService("ReplicatedStorage")
local Ion = require(storage.Ion)
local schema = require(storage.Schema)(Ion.Serializer)

return Ion.create("Movement", {
    Move = Ion.toClient(schema.Move, { unreliable = true }),
}, { compiled = require(storage.Compiled) })
```

## Read the compiler preview

For frequent bursts of small messages, pass `Ion.batched(require(ReplicatedStorage.Compiled))` as the third argument to `Ion.create` on both sides. This sets `batch = true` and supplies the compiled bindings. Strict checks stay on. Messages can wait until the next Heartbeat. Use `{ compiled = require(ReplicatedStorage.Compiled) }` for immediate sends.

- **Compiled** means a specialized implementation exists for that exact schema. **Standard** keeps the original codec. If nothing is eligible, writing stays disabled.
- Sizes are maximum payload estimates for the declared shapes. They exclude framing and compression. A variable size means the estimator cannot calculate a bound. For actual field traffic, enable `profile = true` briefly and read `net:Stats()`.
- A vector suggestion estimates six bytes saved per full-precision position. Quantization changes precision and range. The plugin leaves your schema untouched.
- Output is reserved for generated code. Editing the schema is the durable way to make changes. The plugin blocks duplicate destinations, unmarked outputs, pending output drafts and changes since preview. A saved manual edit that retains the generated header can still be replaced. [ScriptEditorService](https://create.roblox.com/docs/reference/engine/classes/ScriptEditorService#UpdateSourceAsync) lets the plugin recheck the editor's latest version before replacing text.
