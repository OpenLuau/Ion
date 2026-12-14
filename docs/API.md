# Ion and Serializer API

Use a single shared ModuleScript in ReplicatedStorage. The server requires it to create the remotes. Each client requires it to connect to the same network. Register listeners before announcing readiness. There is no replay for late subscribers.

```luau
-- ReplicatedStorage/Protocol
--!strict
local RS = game:GetService("ReplicatedStorage")
local Ion = require(RS.Ion)
local S = Ion.Serializer

return Ion.create("Arena", {
    Select = Ion.toServer(S.u16),
    Score = Ion.toClient(S.struct({id = S.u16, points = S.i16})),
    Positions = Ion.toClient(S.struct({
        seq = S.u32,
        positions = S.fixedArray(S.packedVector3(1/16), 40),
    }), {unreliable = true}),
})
```

This example returns the network directly.

## Send and receive

Each event carries **one typed value**. Use a struct for named fields. Call channel methods with `:`.

| Declaration | Sender | Listener |
| --- | --- | --- |
| `Ion.toServer(codec, settings?)` | Client calls `:Fire(value)` or `:FireMany(values)` | Server calls `:OnServer(function(player, value) … end)` |
| `Ion.toClient(codec, settings?)` | Server calls `:FireClient(player, value)` or `:FireClientMany(player, values)` | Client calls `:OnClient(function(value) … end)` |

For a callback or a tight client loop, bind once with `local selectItem = net.Select:Sender()` and call `selectItem(7)`. This has the same validation, queue and lifetime as `net.Select:Fire(7)`. A sender fails if called after `net:Destroy()`.

The server can also send one value to many recipients with `:FireAll(value)`, `:FireExcept(player, value)` or `:FireList(players, value)`. These encode once. Supply a dense array of distinct current players to `FireList`. For one player, use `FireClient`.

```luau
-- Client
local net = require(game:GetService("ReplicatedStorage").Protocol)
local connection = net.Score:OnClient(function(change)
    print(change.id, change.points)
end)
net.Select:Fire(7)
-- On teardown, call connection:Disconnect()
```

```luau
-- Server, inside a function with a current player
net.Score:FireClientMany(player, {
    {id = 7, points = 10},
    {id = 9, points = -2},
})
```

`:Connect(handler)` infers the receiving side at runtime. Prefer the named listener methods for typed arguments. All return a connection with `:Disconnect()`. Ion parses the entire incoming buffer before dispatch. An invalid frame delivers nothing. Valid messages start separate callbacks via `task.spawn`. A yielding handler can finish after a later one. Check game permissions, frequencies and gameplay bounds on the server.

### Request a response

Define a query in the shared schema with `Lookup = Ion.query(S.u16, S.bool)`. Register `net.Lookup:OnInvoke(function(player, id) ... end)` on the server and return a boolean. On the client, `net.Lookup:Invoke(42, 5)` yields for a reply with a five-second timeout. Use `pcall` to handle timeouts and failed requests. The timeout must be a positive, finite number of seconds. Omitting it leaves the request pending until completion or shutdown, including when no server handler is registered.

Queries use reliable frames of at most 65,536 bytes. Allow for the event header plus two bytes for the request ID and one more byte on a successful response. An invalid or oversized request fails before sending. An invalid server return value completes the call with an error. Error replies count in `Stats()`. A server handler’s error text can reach the caller, so keep private diagnostics on the server.

### Many values for one recipient

`FireMany` and `FireClientMany` reserve one contiguous run and preserve a separate ID and logical event count per value. Use them when you already have a plain dense list. They work with or without compilation or automatic batching.

- The event needs a **fixed payload size** and ID 1–254. Empty lists on eligible channels send nothing. No holes, extra keys or metatables.
- The whole list must fit in 8,192 bytes reliable or 960 bytes unreliable, including one ID byte per value. For the four-byte `Score` above, at most 1,638 values fit. Ion rejects oversized lists. Split them at the event's `bulkLimit` before sending.
- A checked write error leaves that run uncommitted. Existing queued traffic can flush before reservation. Without batching, the completed run is sent immediately.
- To deliver an array in **one** callback, declare an array codec and use the ordinary send method.

### Receive a list

Use `:OnClientBatch(function(values) ... end)` on the client or `:OnServerBatch(function(player, values) ... end)` on the server. Both return a disconnectable connection. A batch callback gets a nonempty list for each consecutive run of that channel in a received frame. A lone event gives a one-item list. Treat values as shared read-only data.

For a frame ordered A, A, B, A, the A observer receives two lists of sizes two and one. Adjacent bulk sends can merge when queued. Ordinary listeners still receive each value individually. Subscribe to just the batch version when reducing task scheduling is the goal. The fastest path uses compiled fixed records with a one-byte event ID.

### Receiving compiled data without row tables

`OnClientFields` passes fields of flat integer and boolean records in sorted key order. A payload with `flag` and `seq` invokes `function(flag, seq)`. Short IDs with the same layout can share one validation pass even when interleaved.

`OnClientColumns` accepts a compiled client event whose entire payload is one array of records containing 1–12 integer or boolean fields. Use an ID below 255. The original array name stays the same. Each field becomes an independent, one-based array. The server keeps sending ordinary rows with the same wire format.

~~~luau
-- Schema entry
Entities = S.struct({
    rows = S.shortArray(S.struct({id = S.u16, active = S.bool}), 100)
})
~~~

~~~luau
-- Client
local connection = net.Entities:OnClientColumns(function(value)
    local rows = value.rows
    for i, id in rows.id do
        updateEntity(id, rows.active[i])
    end
end)
~~~

For direct column decoding, use one column listener and one event per frame. Mixed frames, batch observers and additional listeners use ordinary row decoding followed by conversion. Choose ordinary `OnClient` if the game needs whole row tables. Column delivery requires the updated generator and runtime, and is unavailable for repeat sharing or per-value profiling that requires a field visit. Unsupported layouts raise a subscription error.

### Read a snapshot through a view

Use `OnClientView` when you only need a few fields from a large snapshot. The [Full fixture](../tests/fixtures/Schema.luau) has a `seq` field and a `mobs` array with `id` and `position`. Generate current bindings and declare `Full` with `Ion.toClient`.

```luau
net.Full:OnClientView(function(view)
    if view.mobs_len() > 0 then
        local id, position = view.mobs_get(1)
        print(view.seq(), id, position)
    end
end)
```

The array getter takes a one-based index and returns fields in alphabetical order. Use a record with one array of flat, fixed-width primitive records and primitive sibling fields. Keep the ID below 255 and disable repeat sharing. Recompile older bindings before using this method. A single view listener can read a validated frame directly. Mixed frames or additional listeners use decoded values with the same getters. Synchronous callbacks reuse the view after return, so copy out values you need later.

## Create and configure

For frequent bursts of small messages, pass `Ion.batched(require(ReplicatedStorage.Compiled))` as the third argument to `Ion.create` on both sides. This sets `batch = true` and supplies the compiled bindings. Strict checks stay on. Messages can wait until the next Heartbeat. Use `{ compiled = require(ReplicatedStorage.Compiled) }` for immediate sends.

`Ion.create(name, events, options?)` returns a controller with a channel per event. Use 1–64 letters, digits or underscores for the network name. Each network needs a unique name on the server. Event names start with a letter, use the same character set and cannot shadow controller methods.

Both peers must agree on names, event IDs, directions, reliability and codec signatures. The client checks this at startup. In the optional second argument to `toServer` or `toClient`, use `id` to pin a unique integer from 1 to 65,535. By default, remaining IDs follow sorted event names and skip pinned numbers. Set `unreliable = true` only for updates that can be lost or reordered. Use a sequence number to reject stale snapshots.

The optional network setting `idWeights` maps event names to finite, nonnegative counts. For example, pass `{idWeights={Movement=500, Ready=1}}` as the third argument to `Ion.create`. Ion assigns unpinned IDs in descending weight order, with alphabetical ties and zero weight for missing names. IDs 1–254 use a one-byte header. Higher IDs use three bytes. Supply the same frozen profile to both peers and rebuild the protocol together. Ion never changes IDs during a session. Use a representative event count from a previous run, since sent counts include recipients.

| IDs | Header | Max reliable payload | Max unreliable payload |
| --- | ---: | ---: | ---: |
| 1–254 | 1 B | 65,535 B | 959 B |
| 255–65,535 | 3 B | 65,533 B | 957 B |

These are Ion limits for ordinary sends. Fixed oversized events fail at creation. Variable payloads are checked when sent.

| `Ion.create` option | Default | Behavior |
| --- | --- | --- |
| `batch` | `false` | Encode immediately, queue by recipient and reliability, flush on Heartbeat, overflow or `:Flush()`. Reliable queues target 8 KiB. A larger ordinary reliable message can occupy its own frame. |
| `parallel` | `nil` | Map incoming event names to ready Actor arrays for [parallel batch processing](#parallel-batch-processing). |
| `compiled` | `nil` | Pass the table from `require(RS.Compiled)`. Matching codec signatures use generated readers and writers. |
| `sync` | `false` | Run listeners inline. Use only with short callbacks that never yield. |
| `pooled` | `false` | Reuse an idle coroutine for scheduled callbacks. Incompatible with `sync`. |
| `shareRepeats` | `false` | [Share repeated reliable payloads](#repeated-reliable-values). Requires batching and matching compiled bindings. |
| `adaptive` | `false` | Size new batch buffers using the previous flush for that recipient. Measure with your traffic. |
| `fusion` | `nil` | Use `"dense"` or `"predict"` for eligible compiled, immediate server bulk sends. Both peers must agree. Prediction needs a supported layout and trusted writes. |
| `idWeights` | `nil` | Prefer short IDs for frequently sent channels, as described above. |
| `profile` | `false` | Include field bytes in `:Stats()`. Complex variable layouts can require additional traversal. Forces checked sends. |
| `inspect` | `true` | Expose local Studio counter and layout snapshots on request. |
| `timeout` | `10` | Positive finite seconds for the client to find the network folder and both remotes combined. |
| `trustedSend` | `false` | Skip field checks on compiled server sends without an explicit event policy when profiling is off. Client sends, ordinary codecs and inbound validation remain checked. |

Leave `trustedSend` off unless the server has already validated every outgoing value. Bad inputs can silently wrap, truncate or corrupt a packed coordinate. Compilation alone retains validation.

For one `Ion.toClient` event, set `serverChecks = "strict"` to force validation or `serverChecks = "types"` to check primitive field types only. Either overrides `trustedSend`. Type checks assume plain dense arrays, finite numbers in range and trusted record shapes. Missing entries beyond the array length and extra keys can be ignored. Numeric values may wrap or truncate. The writer retains frame and count limits. This setting has no wire effect. Unsupported codecs, older compiled modules, quantized or packed vectors, profiling and repeat-sharing channels fall back to checked sends.

### Repeated reliable values

`shareRepeats = true` is a network-wide opt-in for compiled reliable records and arrays with one-byte IDs. Both sides need compatible compiled bindings and `batch = true`. It is incompatible with `trustedSend`. Leave it off if most data changes, callbacks need writable tables or you open multiple independent senders on the same client network.

```luau
local net = Ion.create("Shared", declarations, {
    compiled = require(ReplicatedStorage.Compiled),
    batch = true,
    shareRepeats = true,
    sync = true, -- independent option for short non-yielding handlers
})
```

- A queue containing a single repeated unicast payload can send that value once with a repeat count. Consecutive matches use byte equality. A change ends the run. Mixed queues, broadcasts and explicit bulk calls can still use normal framing.
- Mutable values are checked every time. Newly generated top-level string arrays and records containing integer or boolean arrays up to 4,096 payload bytes can reuse an encoding after an exact comparison with a private snapshot. Changed values go through the checked writer. Older compiled modules keep encoding each time. A deeply frozen record containing only plain frozen tables and primitive fields can reuse its last checked encoding. A shallow freeze with mutable children gets no identity shortcut.
- `net:Stats()[name].predictionHits` counts mutable comparisons that reused bytes. `predictionMisses` counts failed comparisons, including those followed by a validation error. Frozen identity hits and sends without a prediction are excluded. Resetting stats leaves the predictor warm.
- Receivers get one logical event per send. Repeated tables are shared, recursively frozen and may be reused across frames. Treat all received values as read-only when enabled. Copy any fields you need to modify. For one callback per run, use a batch listener.
- A run contains 2–1,024 values with at most 1 MiB of expanded framing. Unreliable updates never depend on earlier frames. On the ordered client-to-server stream a repeated run up to 4 KiB can refer to the previous full run. The client refreshes it after 63 references. Each server keeps one reference per active peer on this network, cleared on departure. Deploy both sides together and subscribe before sending.
- `Stats` and the inspector continue to count logical payload bytes before sharing. Actual wire usage can be much lower. Keep gameplay rate limits in place. One transport call can still invoke many callbacks.

`sync = true` dispatches inline with protected error reporting. Handlers should return quickly and never yield. A slow handler delays subsequent deliveries. The default uses independent scheduled callbacks.

`pooled = true` keeps at most one idle worker for scheduled callbacks. Yielding or reentrant handlers get separate workers when needed. Do not keep or cancel a callback's coroutine after it returns because it may be reused. `pooled` and `sync` are mutually exclusive. Omit both for independent `task.spawn` calls.

### Parallel batch processing

Use Actors when **several independent batches** need expensive computation, such as finding visible entities for many observers. Keep short callbacks, ordered state changes and queries serial. [Studio measurements](Performance.md#parallel-luau-in-studio) show where this paid off.

On the receiving side, pass a dense list of distinct, ready Actors for each event. Here `workers` contains Actors on the server. The client uses the same name and schema without the pool.

```luau
local net = Ion.create("Lab", {
    Requests = Ion.toServer(Ion.Serializer.u16),
}, {
    parallel = {
        Requests = workers,
    },
})
```

Run a Script under each Actor **before** creating the receiver. For example, put a pure `Compute` module under that Script and bind the topic once.

```luau
local actor = assert(script:GetActor())
local compute = require(script.Compute)

actor:BindToMessageParallel("Ion:Lab:Requests", function(values, player)
    local result = compute(values)
    task.synchronize()
    -- Check that the player and result are still current before applying changes.
end)

actor:SetAttribute("Ready", true)
```

- Wait for every worker to signal readiness. Keep the Actors alive while the controller is active. Ion copies the pool at creation. Omit `parallel` to disable routing and register an ordinary batch listener instead.
- Ion receives and validates serially. Each consecutive run goes to **one** worker in round-robin order on `Ion:<network>:<event>`. A single large run stays together. On the server the arguments are `(values, player)`. Clients get `(values)`. The local option does not change the wire format.
- Workers may finish out of order. Messages copy ordinary tables and buffers. There is no replay or cancellation of queued work on destroy. Local listeners still run, so avoid doing the job twice.
- Bound the work per sender and verify game permissions before acting on inputs. Use a normal batch listener with your own scheduling if you need admission control before dispatch. Load modules in serial and follow [Roblox thread safety rules](https://create.roblox.com/docs/scripting/multithreading).
- Check `parallelWorkers` on each event returned by `net:Describe().events`. See the [runnable server example](../bench/parallel/InterestTest.server.luau) and [worker](../bench/parallel/InterestWorker.server.luau).

### Controller methods

| Method | Result |
| --- | --- |
| `net:Describe()` | Detached table with `network`, `side`, `batch`, `profile` and an array of `events` sorted by ID. |
| `net:Stats()` | Copy keyed by event name. Each entry has `sent`, `received`, `sentBytes`, `receivedBytes` and `fields`. Sends count intended recipients at enqueue time. Byte totals cover encoded payload only. |
| `net:ResetStats()` | Reset counters while keeping listeners and queued messages. |
| `net:Flush()` | Send pending batches now. |
| `net:Destroy()` | Close the network, disconnect listeners and discard pending batches. Flush first if needed. |

```luau
for _, event in net:Describe().events do
    print(event.name, event.id, event.direction, event.unreliable, event.signature)
    print(event.compiled, event.validation, event.fixedBytes, event.headerBytes,
        event.maxPayloadBytes, event.bulkLimit)
end
```

`direction` is `clientToServer` or `serverToClient`. `validation` reports `checked`, `types`, `unchecked` or `receive` from the local side. `fixedBytes` is absent for variable layouts. A zero `bulkLimit` means use ordinary sends. Call `Describe` during setup and sample `Stats` periodically. Both build new tables.

## Serializer

Use `Ion.Serializer` or require the standalone Serializer module. Define codecs once and reuse them. Numeric fields use little-endian storage without alignment gaps.

| Codec | Bytes | Accepted values |
| --- | ---: | --- |
| `S.u8`, `S.u16`, `S.u32` | 1, 2, 4 | Integers from zero through 255, 65,535 or 4,294,967,295 respectively |
| `S.i8` | 1 | Integer from −128 through 127 |
| `S.varint`, `S.zigzag` | 1–5 | Unsigned and signed 32-bit integers respectively. Small magnitudes use fewer bytes. |
| `S.f16` | 2 | Finite numbers from −65,504 to 65,504, rounded to half precision |
| `S.i16`, `S.i32` | 2, 4 | Integers from −32,768 through 32,767 or −2,147,483,648 through 2,147,483,647 |
| `S.f32`, `S.f64` | 4, 8 | Finite numbers in range. Single precision rounds to f32. |
| `S.bool` | 1 | Boolean, encoded as 0 or 1 |
| `S.vector2` | 8 | Finite Vector2, two f32 components |
| `S.color3` | 3 | Color3 with each channel rounded and clamped to a byte |
| `S.cframe` | 18 | CFrame with a float position and compressed rotation |
| `S.vector3` | 12 | Finite Vector3, three f32 components |
| `S.quantizedVector3(step)` | 6 | Rounded units per axis from −32,768 through 32,767 |
| `S.packedVector3(step)` | 4 | Rounded X/Z units from −1,024 through 1,023 and Y from −512 through 511 |
| `S.string(maxBytes)` | 2 + bytes | Raw string with a u16 byte count |
| `S.bytes(maxBytes)` | 2 + bytes | Buffer with a u16 byte count |
| `S.bitarray(maxCount)` | 2 + ceil(count / 8) | Dense array of booleans |
| `S.bitflags(names)` | 1, 2 or 4 | Up to 32 distinct named flags, sorted by name. Missing flags are false. |
| `S.enum(values)` | 1 or 2 | One of 1–65,535 distinct values in the declared order |
| `S.optional(codec)` | 1 + value if present | A presence byte followed by the value when present |
| `S.union(tag, variants)` | 1 + variant | Record selected by a string tag. Include the tag in each variant. |
| `S.map(keys, values, max)` | 2 + entries | A bounded dictionary. Use keys that stay distinct after encoding. |
| `S.columns(fields, max)` | 1 or 2 + columns | One dense array per fixed-width field. All arrays must have the same length. |
| `S.native(maxBytes)` | 2 + bytes | Non-nil value supported by Roblox SerializationService with a u16 byte count |
| `S.array(codec, maxCount)` | 2 + items | Dense one-based array with a u16 count |
| `S.shortArray(codec, maxCount)` | 1 + items | Dense one-based array with a u8 count. Set maxCount to 0–255. |
| `S.fixedArray(codec, count)` | count × width | Exactly that many fixed-width items, no count prefix |
| `S.struct(fields)` | Sum of fields | All and only declared fields. Nonempty string keys sort lexicographically. |
| `S.pick(fields)` | Sum of fields | Requires and validates the selected fields. Ignores extra keys. |

Limits for strings, native bytes and `S.array` are integers in 0–65,535. Fixed counts start at 1 and end at 65,535. Array elements must occupy at least one byte. A legal codec limit can still exceed an event's payload cap.

Both compressed vector codecs round `component / step` to the nearest integer, with ties away from zero. Checked writes reject overflow. Choose a positive step at most the largest finite f32 divided by 32,768 for quantized or 1,024 for packed. At `1/16`, packed centers span −64 to 63.9375 studs horizontally and −32 to 31.9375 vertically, with up to 1/32 stud rounding per axis. Subtract a shared origin before sending and add it back on receipt if using local offsets.

The example's 40 positions occupy 160 bytes plus four for `seq`. Use fixed indexing only when both sides agree on the roster and order. If entities can enter or leave, carry IDs in a bounded array. For full precision with the same stable roster, replace `S.packedVector3(1/16)` with `S.vector3` on both sides.

For a fixed roster you can also write the fields into one flat array. The [column snapshot example](../examples/ColumnSnapshot.luau) sends six bytes per slot plus one byte for the tick, or 601 payload bytes for 100 entities.

### Standalone encoding and compilation

```luau
local RS = game:GetService("ReplicatedStorage")
local S = require(RS.Ion.Serializer)
local schema = require(RS.Schema)(S)
local Packed = S.bind(schema.Packed, require(RS.Compiled))
type Frame = S.Infer<typeof(Packed)>
local frame: Frame = {seq = 1, positions = table.create(40, Vector3.zero)}
local data = S.encode(Packed, frame)
local result = S.decode(Packed, data)
print(result.seq, buffer.len(data)) -- 1, 164
```

- `S.bind(codec, compiled)` resolves one signature and returns a specialized codec or the original if absent. Bind once at setup. Ion already does this when given the `compiled` option.
- `S.encode(codec, value, path?, visit?)` validates and returns an exact buffer. An optional visitor receives `(path, byteCount)` for each contribution. Sum repeated array paths. `S.decode(codec, data)` consumes exactly one value and rejects trailing bytes.
- For custom buffers, `codec.measure(value, path?, visit?)` validates and returns size. Then `codec.write(buffer, offset, value)` returns the next offset. Low-level writes assume the same already validated value. `codec.read(buffer, offset)` returns the value and next offset. Offsets are zero-based. `codec.size` is nil for variable widths. `codec.signature` identifies the layout.

To generate a module from a trusted factory like [Schema.luau](../tests/fixtures/Schema.luau), run `lune run tools/ion compile MySchema.luau -o MyCompiled.luau` from the repository root. Regenerate after schema edits. The [generator](../tools/generator.luau) supports records, columns, fixed-width integers and top-level arrays of primitives, strings or flat primitive records. Unsupported layouts keep the ordinary codec. Compiled codecs preserve the ordinary payload format. If you use `shareRepeats`, regenerate and deploy both endpoints together because eligible arrays now use repeat framing.
