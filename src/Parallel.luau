--!strict
--!optimize 2
--!native

-- Optional 3-layer Roblox Actors / Parallel Luau integration for Ion v0.2.
-- Zero overhead when unused; all cross-Actor transfers use flat buffers or sharded SharedTables.
--   Layer 1: Stateless Ion.frameCodec(schema, compiled?) + sharded SharedTable outbox (BYO Actors).
--   Layer 2: Actor pool (BYO { Actor } or template-spawned) + parallel outbound fanout/delta workers.
--   Layer 3: Symmetric Server/Client attachWorker for zero-main-thread raw-buffer decodeSafe.

local Codecs = require("./Codecs")
local Cursor = require("./Cursor")
local Network = require("./Network")
local Safety = require("./Safety")

type Writer = Cursor.Writer
type AnyCodec = Codecs.AnyCodec
type Limits = Safety.Limits
type PlannedChannel = Network.PlannedChannel
type CompiledBindings = Network.CompiledBindings

local BATCH_OPCODE = 254

export type ActorLike = {
	SendMessage: (self: any, topic: string, ...any) -> (), -- dispatch a message to this Actor
	BindToMessageParallel: ((self: any, topic: string, fn: (...any) -> ()) -> any)?, -- bind a parallel Luau message listener
	BindToMessage: ((self: any, topic: string, fn: (...any) -> ()) -> any)?, -- bind a serial message listener fallback
	GetAttribute: ((self: any, name: string) -> any)?, -- read an Actor attribute (such as Ready)
	SetAttribute: ((self: any, name: string, value: any) -> ())?, -- write an Actor attribute
	GetAttributeChangedSignal: ((self: any, name: string) -> any)?, -- observe changes to an Actor attribute
	Destroy: ((self: any) -> ())?, -- destroy this Actor during pool teardown
}

export type TemplatePoolSpec = {
	read template: Instance, -- Actor template cloned once per worker shard
	read count: number, -- number of worker Actors to spawn
	read parent: Instance, -- parent container receiving the cloned Actors
	read namePrefix: string?, -- optional name prefix for spawned Actors
	read readyTimeout: number?, -- seconds to wait for workers to set the Ready attribute
}

export type ActorPoolSpec = { ActorLike } | TemplatePoolSpec

export type ActorPool = {
	read count: number, -- total worker Actors in the pool
	read actors: { ActorLike }, -- ordered array of pool Actors
	read shardFor: (key: any) -> number, -- map a Player, UserId, or key to a deterministic 1-based shard index
	read forwardRaw: (shardKey: any, player: any?, raw: buffer, unreliable: boolean) -> (), -- forward an inbound raw buffer to the shard Actor for shardKey
	read dispatchFanout: (worldBuf: buffer, playersByShard: { { any } }?, extra: any?) -> (), -- dispatch a world snapshot buffer across all shard Actors
	read removePlayer: (key: any) -> (), -- notify the shard Actor to clean up per-player worker state
	read destroy: () -> (), -- tear down pool state and destroy template-spawned Actors
}

export type OutboxHandle = {
	read name: string, -- SharedTable registry key for this outbox
	read workerCount: number, -- number of per-worker shards in the outbox
	read push: (workerIndex: number, peerKey: any, frameBuf: buffer, unreliable: boolean?) -> (), -- enqueue a pre-framed buffer from workerIndex (pass a number/string peerKey or nil for broadcast)
	read drain: (fn: (peerKey: any, frameBuf: buffer, unreliable: boolean) -> ()) -> number, -- drain all queued frames on the main thread and return the count drained
	read clear: () -> (), -- discard all pending frames across every worker shard
	read destroy: () -> (), -- clear and unregister the SharedTable outbox
}

export type WorkerContext = {
	read workerIndex: number, -- 1-based shard index assigned to this worker Actor
	read frames: { [string]: any }, -- per-channel FrameChannelCodec table matching the schema
	read state: { [any]: any }, -- mutable per-worker state table persisted across messages
	read emit: (peerKey: any, frameBuf: buffer, unreliable: boolean?) -> (), -- push a framed outbound buffer into the attached outbox
}

export type AttachWorkerOptions = {
	read name: string?, -- pool name matching Ion.createPool (default "Default")
	read actor: ActorLike?, -- explicit Actor override (defaults to script:GetActor())
	read workerIndex: number?, -- explicit 1-based shard index override
	read isServer: boolean?, -- true for server workers (runs atomic decodeSafe), false for client workers
	read compiled: CompiledBindings?, -- optional AOT bindings matching the schema
	read validate: boolean?, -- validate outbound worker frames before encoding
	read outbox: OutboxHandle?, -- optional OutboxHandle populated by ctx.emit
	read on: { [string]: (...any) -> () }?, -- map of channel names to per-message worker callbacks
	read onBatch: { [string]: (...any) -> () }?, -- map of channel names to batch worker callbacks
	read fanout: ((ctx: WorkerContext, worldBuf: buffer, players: { any }?, extra: any?) -> ())?, -- parallel fanout callback invoked by pool.dispatchFanout
	read onRemove: ((ctx: WorkerContext, key: any) -> ())?, -- cleanup callback invoked by pool.removePlayer
}

export type FrameChannelCodec = {
	read id: number, -- assigned wire channel ID
	read headerBytes: number, -- channel header width in bytes (1 or 3)
	read unreliable: boolean, -- whether the channel targets UnreliableRemoteEvent
	read parallel: boolean, -- whether the channel targets dedicated parallel remotes
	read encode: (...any) -> buffer, -- encode one framed message buffer ready for net.sendRaw
	read encodeMany: (items: { any }) -> buffer, -- encode a single-codec Wire v0.2 batch frame (opcode 254)
	read decode: (data: buffer, offset: number?) -> ...any, -- decode a trusted framed channel payload
	read decodeSafe: (data: buffer, limits: Limits?, offset: number?) -> (any, string?), -- atomically validate and decode an untrusted framed channel payload
}

local TOPIC_INBOUND_PREFIX = "Ion:ParIn:"
local TOPIC_FANOUT_PREFIX = "Ion:ParFan:"
local TOPIC_REMOVE_PREFIX = "Ion:ParRem:"
local OUTBOX_BCAST_SENTINEL = "__ion_bcast__"

local function hashShard(key: any, count: number): number
	if count <= 1 then
		return 1
	end
	if type(key) == "number" then
		return (math.abs(math.floor(key)) % count) + 1
	end
	if type(key) == "string" then
		local h = 0
		for i = 1, #key do
			h = (h * 31 + string.byte(key, i)) % 2147483647
		end
		return (h % count) + 1
	end
	if typeof(key) == "Instance" and (key :: Instance):IsA("Player") then
		return (math.abs((key :: Player).UserId) % count) + 1
	end
	if type(key) == "table" and type((key :: any).UserId) == "number" then
		return (math.abs((key :: any).UserId) % count) + 1
	end
	local s = tostring(key)
	local h = 0
	for i = 1, #s do
		h = (h * 31 + string.byte(s, i)) % 2147483647
	end
	return (h % count) + 1
end

local function writeIdHeader(w: Writer, id: number, hdrB: number)
	local p = w.pos
	local b = if p + hdrB <= w.cap then w.buf else Cursor.ensure(w, hdrB)
	if hdrB == 1 then
		buffer.writeu8(b, p, id)
	else
		buffer.writeu8(b, p, 255)
		buffer.writeu16(b, p + 1, id)
	end
	w.pos = p + hdrB
end

local function resolveCodecFns(c: AnyCodec, compiledMap: { [string]: any }?, validate: boolean): (any, any, any, any, any, any)
	local bound = if compiledMap ~= nil then compiledMap[c.signature] else nil
	local wFn = if bound ~= nil then (if validate then bound.writeChecked else bound.write) else (if validate then c.writeChecked else c.write)
	local isSoACols = c.kind == "soa" and (c :: any)._plan ~= nil and (c :: any)._plan.colMode == true
	local rFn = if bound ~= nil then (if isSoACols and bound.readCols ~= nil then bound.readCols else bound.read) else c.read
	local rsFn = if bound ~= nil then (if isSoACols and bound.readColsSafe ~= nil then bound.readColsSafe else bound.readSafe) else c.readSafe
	local wAt = if bound ~= nil and bound.writeAt ~= nil then (if validate then bound.writeCheckedAt else bound.writeAt) elseif c.writeAt ~= nil then (if validate then c.writeCheckedAt else c.writeAt) else nil
	local rAt = if bound ~= nil and bound.readAt ~= nil then bound.readAt else c.readAt
	local rsAt = if bound ~= nil and bound.readSafeAt ~= nil then bound.readSafeAt else c.readSafeAt
	return wFn, rFn, rsFn, wAt, rAt, rsAt
end

local Parallel = {}

-- Layer 1: Stateless wire-identical frame codec usable inside any Actor without opening Transport.
function Parallel.frameCodec(schema: { [string]: any }, compiled: CompiledBindings?, validate: boolean?): { [string]: FrameChannelCodec }
	local planned = Network.planSchema(schema)
	if compiled ~= nil and type(compiled) == "table" and type((compiled :: any).signature) == "string" then
		if (compiled :: any).signature ~= planned.signature then
			error("Ion: compiled schema mismatch in frameCodec — re-run tools/ion compile", 3)
		end
	end
	local compiledMap: { [string]: any }? = if compiled ~= nil then (if type((compiled :: any).codecs) == "table" then (compiled :: any).codecs else compiled) else nil
	local doValidate = validate == true
	local out: { [string]: FrameChannelCodec } = {}
	local w = Cursor.new(512)

	for _, ch in planned.channels do
		if ch.kind ~= "event" or ch.refs then
			continue
		end
		local id = ch.id
		local hdrB = ch.headerBytes
		local arity = #ch.codecs
		local wfs = table.create(arity) :: { (Writer, any) -> () }
		local rfs = table.create(arity) :: { (buffer, number) -> (any, number) }
		local rsfs = table.create(arity) :: { (buffer, number, Safety.SafeCtx) -> (any, number) }
		local wAt1: ((buffer, number, any) -> ())? = nil
		local fsz1: number? = nil
		local minBits1 = 8
		for j = 1, arity do
			local c = ch.codecs[j]
			local wf, rf, rsf, wAt = resolveCodecFns(c, compiledMap, doValidate)
			wfs[j] = wf
			rfs[j] = rf
			rsfs[j] = rsf
			if j == 1 then
				wAt1 = wAt
				fsz1 = c.fixedSize
				minBits1 = math.max(c.minBits or 8, 8)
			end
		end

		local function encodeOne(a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any): buffer
			w.pos = 0
			writeIdHeader(w, id, hdrB)
			if arity == 1 then
				wfs[1](w, a1)
			elseif arity == 2 then
				wfs[1](w, a1)
				wfs[2](w, a2)
			elseif arity == 3 then
				wfs[1](w, a1)
				wfs[2](w, a2)
				wfs[3](w, a3)
			elseif arity == 4 then
				wfs[1](w, a1)
				wfs[2](w, a2)
				wfs[3](w, a3)
				wfs[4](w, a4)
			elseif arity >= 5 then
				local args = { a1, a2, a3, a4, a5, a6, a7, a8 }
				for j = 1, arity do
					wfs[j](w, args[j])
				end
			end
			return Cursor.finish(w, false)
		end

		local function encodeMany(items: { any }): buffer
			if arity ~= 1 then
				error(`Ion.frameCodec: "{ch.name}" encodeMany requires single-codec channel`, 3)
			end
			local n = #items
			if n == 0 then
				return buffer.create(0)
			end
			w.pos = 0
			local vSz = Cursor.varUintSize(n)
			local hdrLen = 1 + hdrB + vSz
			if fsz1 ~= nil and wAt1 ~= nil then
				local wAtFn: (buffer, number, any) -> () = wAt1
				local b = Cursor.ensure(w, hdrLen + n * fsz1)
				buffer.writeu8(b, 0, BATCH_OPCODE)
				local p = 1
				if hdrB == 1 then
					buffer.writeu8(b, p, id)
					p += 1
				else
					buffer.writeu8(b, p, 255)
					buffer.writeu16(b, p + 1, id)
					p += 3
				end
				p = Cursor.writeVarUint(b, p, n)
				for i = 1, n do
					wAtFn(b, p, items[i])
					p += fsz1
				end
				w.pos = p
				return Cursor.finish(w, false)
			end
			local b = Cursor.ensure(w, hdrLen)
			buffer.writeu8(b, 0, BATCH_OPCODE)
			local p = 1
			if hdrB == 1 then
				buffer.writeu8(b, p, id)
				p += 1
			else
				buffer.writeu8(b, p, 255)
				buffer.writeu16(b, p + 1, id)
				p += 3
			end
			w.pos = Cursor.writeVarUint(b, p, n)
			local wf1 = wfs[1]
			for i = 1, n do
				wf1(w, items[i])
			end
			return Cursor.finish(w, false)
		end

		local function decodeOne(data: buffer, offset: number?): ...any
			local p = offset or 0
			local b0 = buffer.readu8(data, p)
			p += 1
			if b0 == BATCH_OPCODE then
				local hb = buffer.readu8(data, p)
				p += 1
				local bid = if hb == 255 then buffer.readu16(data, p) else hb
				if hb == 255 then
					p += 2
				end
				if bid ~= id then
					error(`Ion.frameCodec: mismatched batch channel id {bid} (expected {id})`, 3)
				end
				local cnt: number
				cnt, p = Cursor.readVarUint(data, p)
				local arr = table.create(cnt)
				local rf1 = rfs[1]
				for i = 1, cnt do
					arr[i], p = rf1(data, p)
				end
				return arr
			end
			local rid = if b0 == 255 then buffer.readu16(data, p) else b0
			if b0 == 255 then
				p += 2
			end
			if rid ~= id then
				error(`Ion.frameCodec: mismatched channel id {rid} (expected {id})`, 3)
			end
			if arity == 0 then
				return nil
			elseif arity == 1 then
				local v = rfs[1](data, p)
				return v
			end
			local vals = table.create(arity)
			for j = 1, arity do
				vals[j], p = rfs[j](data, p)
			end
			return table.unpack(vals, 1, arity)
		end

		local function decodeSafeOne(data: buffer, limits: Limits?, offset: number?): (any, string?)
			if type(data) ~= "buffer" then
				return nil, `expected buffer, got {typeof(data)}`
			end
			local len = buffer.len(data)
			local ctx = Safety.newCtx(len, limits)
			if len > ctx.maxBytes then
				return nil, `frame length {len} exceeds maxBytes {ctx.maxBytes}`
			end
			local p = offset or 0
			if p < 0 or p >= len then
				return nil, "buffer truncated"
			end
			local ok, res = pcall(function(): any
				local b0 = buffer.readu8(data, p)
				p += 1
				if b0 == BATCH_OPCODE then
					if arity ~= 1 or p >= len then
						error("invalid batch frame", 0)
					end
					local hb = buffer.readu8(data, p)
					p += 1
					local bid: number
					if hb == 255 then
						if p + 2 > len then
							error("buffer truncated", 0)
						end
						bid = buffer.readu16(data, p)
						if bid < 254 then
							error("non-canonical event id", 0)
						end
						p += 2
					else
						bid = hb
					end
					if bid ~= id then
						error("mismatched channel id", 0)
					end
					local cnt: number
					cnt, p = Cursor.readVarUintSafe(data, p, len)
					if cnt == 0 then
						error("empty batch run", 0)
					end
					Safety.checkItems(ctx, cnt, len - p, minBits1)
					local arr = table.create(cnt)
					local rsf1 = rsfs[1]
					for i = 1, cnt do
						arr[i], p = rsf1(data, p, ctx)
					end
					if ctx.exact and p ~= len then
						error("trailing bytes", 0)
					end
					return arr
				end
				local rid: number
				if b0 == 255 then
					if p + 2 > len then
						error("buffer truncated", 0)
					end
					rid = buffer.readu16(data, p)
					if rid < 254 then
						error("non-canonical event id", 0)
					end
					p += 2
				else
					rid = b0
				end
				if rid ~= id then
					error("mismatched channel id", 0)
				end
				local outVal: any = nil
				if arity == 1 then
					outVal, p = rsfs[1](data, p, ctx)
				elseif arity > 1 then
					local vals = table.create(arity)
					for j = 1, arity do
						vals[j], p = rsfs[j](data, p, ctx)
					end
					outVal = vals
				end
				if ctx.exact and p ~= len then
					error("trailing bytes", 0)
				end
				return outVal
			end)
			if not ok then
				return nil, tostring(res)
			end
			return res, nil
		end

		out[ch.name] = table.freeze({
			id = id,
			headerBytes = hdrB,
			unreliable = ch.unreliable,
			parallel = ch.parallel,
			encode = encodeOne,
			encodeMany = encodeMany,
			decode = decodeOne,
			decodeSafe = decodeSafeOne,
		})
	end
	return table.freeze(out)
end

-- Layer 1: Contention-free per-worker-sharded SharedTable outbox (portable Luau fallback outside Roblox).
function Parallel.createOutbox(name: string, workerCount: number?): OutboxHandle
	local nWorkers = math.max(1, workerCount or 1)
	local hasSharedTable = (SharedTable :: any) ~= nil and game ~= nil
	local sharedSlots: any = nil
	local sharedRegistry: any = nil
	local regKey: string? = nil
	local localSlots = table.create(nWorkers) :: { { { peer: any, buf: buffer, unreliable: boolean } } }

	if hasSharedTable then
		local ok, registry = pcall(function()
			return (game :: any):GetService("SharedTableRegistry")
		end)
		if ok and registry ~= nil then
			local key = "IonOutbox_" .. name
			local st = registry:GetSharedTable(key)
			if st == nil or (SharedTable :: any).size(st) == 0 then
				st = (SharedTable :: any).new()
				for i = 1, nWorkers do
					st[i] = (SharedTable :: any).new()
				end
				registry:SetSharedTable(key, st)
			end
			sharedSlots = st
			sharedRegistry = registry
			regKey = key
		end
	end

	if sharedSlots == nil then
		for i = 1, nWorkers do
			localSlots[i] = {}
		end
	end

	local hasUpdate = sharedSlots ~= nil and type((SharedTable :: any).update) == "function"

	local function clearSharedSlots()
		for i = 1, nWorkers do
			if hasUpdate then
				(SharedTable :: any).update(sharedSlots, i, function(slot: any)
					if slot ~= nil then
						(SharedTable :: any).clear(slot)
					end
					return slot
				end)
			elseif sharedSlots[i] ~= nil then
				(SharedTable :: any).clear(sharedSlots[i])
			end
		end
	end

	return table.freeze({
		name = name,
		workerCount = nWorkers,
		push = function(workerIndex: number, peerKey: any, frameBuf: buffer, unreliable: boolean?)
			local idx = math.clamp(workerIndex, 1, nWorkers)
			local lossy = unreliable == true
			if sharedSlots ~= nil then
				local encodedKey: number | string
				if peerKey == nil then
					encodedKey = OUTBOX_BCAST_SENTINEL
				elseif type(peerKey) == "number" or type(peerKey) == "string" then
					encodedKey = peerKey
				else
					error(`Ion.outbox: SharedTable peerKey must be nil, number, or string (got {typeof(peerKey)}; pass Player.UserId instead of Instance)`, 3)
				end
				if hasUpdate then
					(SharedTable :: any).update(sharedSlots, idx, function(slot: any)
						local target = if slot ~= nil then slot else (SharedTable :: any).new()
						local n = (SharedTable :: any).size(target)
						target[n + 1] = encodedKey
						target[n + 2] = frameBuf
						target[n + 3] = lossy
						return target
					end)
				else
					local slot = sharedSlots[idx]
					local n = (SharedTable :: any).size(slot)
					slot[n + 1] = encodedKey
					slot[n + 2] = frameBuf
					slot[n + 3] = lossy
				end
			else
				local slot = localSlots[idx]
				table.insert(slot, { peer = peerKey, buf = frameBuf, unreliable = lossy })
			end
		end,
		drain = function(fn: (peerKey: any, frameBuf: buffer, unreliable: boolean) -> ()): number
			local total = 0
			if sharedSlots ~= nil then
				for i = 1, nWorkers do
					local batch: { any }? = nil
					local batchLen = 0
					if hasUpdate then
						(SharedTable :: any).update(sharedSlots, i, function(slot: any)
							if slot == nil then
								return slot
							end
							local n = (SharedTable :: any).size(slot)
							if n > 0 then
								local copy = table.create(n)
								for j = 1, n do
									copy[j] = slot[j]
								end
								(SharedTable :: any).clear(slot)
								batch = copy
								batchLen = n
							end
							return slot
						end)
					else
						local slot = sharedSlots[i]
						if slot ~= nil then
							local n = (SharedTable :: any).size(slot)
							if n > 0 then
								local copy = table.create(n)
								for j = 1, n do
									copy[j] = slot[j]
								end
								(SharedTable :: any).clear(slot)
								batch = copy
								batchLen = n
							end
						end
					end
					if batch ~= nil then
						local items = batch :: { any }
						for j = 1, batchLen, 3 do
							local rawKey = items[j]
							local decodedKey: any = if rawKey == OUTBOX_BCAST_SENTINEL then nil else rawKey
							fn(decodedKey, items[j + 1], items[j + 2] == true)
							total += 1
						end
					end
				end
			else
				for i = 1, nWorkers do
					local batch = localSlots[i]
					local n = #batch
					if n > 0 then
						localSlots[i] = {}
						for j = 1, n do
							local item = batch[j]
							fn(item.peer, item.buf, item.unreliable)
							total += 1
						end
					end
				end
			end
			return total
		end,
		clear = function()
			if sharedSlots ~= nil then
				clearSharedSlots()
			else
				for i = 1, nWorkers do
					table.clear(localSlots[i])
				end
			end
		end,
		destroy = function()
			if sharedSlots ~= nil then
				clearSharedSlots()
				if sharedRegistry ~= nil and regKey ~= nil then
					pcall(function()
						sharedRegistry:SetSharedTable(regKey, nil)
					end)
				end
			else
				for i = 1, nWorkers do
					table.clear(localSlots[i])
				end
			end
		end,
	})
end

-- Layer 2: Create or wrap an Actor pool (supports both BYO { Actor } and template spawning).
function Parallel.createPool(spec: ActorPoolSpec, poolName: string?): ActorPool
	local name = poolName or "Default"
	local inTopic = TOPIC_INBOUND_PREFIX .. name
	local fanTopic = TOPIC_FANOUT_PREFIX .. name
	local remTopic = TOPIC_REMOVE_PREFIX .. name

	local actors: { ActorLike } = {}
	local owned = false

	if type(spec) ~= "table" then
		error("Ion.createPool: expected Actor array or template spec table", 3)
	end

	if (spec :: any).template ~= nil then
		local tSpec = spec :: TemplatePoolSpec
		local count = tSpec.count
		if type(count) ~= "number" or count < 1 or math.floor(count) ~= count then
			error("Ion.createPool: count must be a positive integer", 3)
		end
		local prefix = tSpec.namePrefix or `IonWorker_{name}_`
		local readyTimeout = tSpec.readyTimeout or 10
		owned = true
		local function destroyOwnedActors()
			for j = 1, #actors do
				local a: any = actors[j]
				if a ~= nil and a.Destroy ~= nil then
					pcall(a.Destroy, a)
				end
			end
			table.clear(actors)
		end
		local function waitActorReady(actor: ActorLike, idx: number, deadline: number)
			local getAttr = actor.GetAttribute
			if getAttr == nil or getAttr(actor, "Ready") then
				return
			end
			local getSig = actor.GetAttributeChangedSignal
			local sig: any = if getSig ~= nil then getSig(actor, "Ready") else nil
			local hasTaskDelay = task ~= nil and type((task :: any).delay) == "function"
			local hasTaskCancel = task ~= nil and type((task :: any).cancel) == "function"
			local hasTaskWait = task ~= nil and type((task :: any).wait) == "function"
			local hasTaskSpawn = task ~= nil and type((task :: any).spawn) == "function"
			while not getAttr(actor, "Ready") do
				local remaining = deadline - os.clock()
				if remaining <= 0 then
					error(`Ion.createPool: timed out waiting for worker {idx} Ready attribute`, 0)
				end
				local connectFn: ((any, () -> ()) -> any)? = if sig ~= nil and type(sig.Connect) == "function" then sig.Connect else nil
				if connectFn ~= nil and hasTaskDelay then
					local running = coroutine.running()
					local done = false
					local conn: any = nil
					local timer: thread? = nil
					local function finish(ready: boolean)
						if done then
							return
						end
						done = true
						if conn ~= nil then
							if typeof(conn) == "RBXScriptConnection" then
								(conn :: any):Disconnect()
							elseif (type(conn) == "table" or type(conn) == "userdata") and type(conn.Disconnect) == "function" then
								local disc: (any) -> () = conn.Disconnect
								disc(conn)
							end
							conn = nil
						end
						if ready and timer ~= nil and hasTaskCancel then
							pcall(task.cancel, timer)
							timer = nil
						end
						if coroutine.status(running) == "suspended" then
							if hasTaskSpawn then
								task.spawn(running, ready)
							else
								coroutine.resume(running, ready)
							end
						end
					end
					conn = connectFn(sig, function()
						if getAttr(actor, "Ready") then
							finish(true)
						end
					end)
					if getAttr(actor, "Ready") then
						finish(true)
						return
					end
					timer = task.delay(remaining, function()
						finish(false)
					end)
					local ready = coroutine.yield()
					if not ready and not getAttr(actor, "Ready") then
						error(`Ion.createPool: timed out waiting for worker {idx} Ready attribute`, 0)
					end
				elseif hasTaskWait then
					task.wait(math.min(0.01, remaining))
				else
					error(`Ion.createPool: timed out waiting for worker {idx} Ready attribute`, 0)
				end
			end
		end
		local setupOk, setupErr = pcall(function()
			for i = 1, count do
				local actor: any = (Instance :: any).new("Actor")
				actors[i] = actor
				actor.Name = prefix .. tostring(i)
				actor:SetAttribute("WorkerIndex", i)
				actor:SetAttribute("IonPoolName", name)
				local clone: any = (tSpec.template :: any):Clone()
				clone.Enabled = true
				clone.Parent = actor
				actor.Parent = tSpec.parent
			end
			local deadline = os.clock() + readyTimeout
			for i = 1, count do
				waitActorReady(actors[i], i, deadline)
			end
		end)
		if not setupOk then
			destroyOwnedActors()
			error(setupErr, 3)
		end
	else
		local arr = spec :: { ActorLike }
		local n = #arr
		if n == 0 then
			error("Ion.createPool: Actor array must not be empty", 3)
		end
		local seen: { [any]: boolean } = {}
		for i = 1, n do
			local a = arr[i]
			if a == nil or (type(a) ~= "table" and typeof(a) ~= "Instance") then
				error(`Ion.createPool: invalid Actor at index {i}`, 3)
			end
			if seen[a] then
				error("Ion.createPool: duplicate Actor in pool", 3)
			end
			seen[a] = true
			actors[i] = a
		end
	end

	local count = #actors
	local rr = 0
	local destroyed = false

	local function shardFor(key: any): number
		if key == nil then
			rr = if rr >= count then 1 else rr + 1
			return rr
		end
		return hashShard(key, count)
	end

	return table.freeze({
		count = count,
		actors = table.freeze(actors),
		shardFor = shardFor,
		forwardRaw = function(shardKey: any, player: any?, raw: buffer, unreliable: boolean)
			if destroyed then
				return
			end
			local idx = shardFor(shardKey)
			actors[idx]:SendMessage(inTopic, player, raw, unreliable)
		end,
		dispatchFanout = function(worldBuf: buffer, playersByShard: { { any } }?, extra: any?)
			if destroyed then
				return
			end
			for i = 1, count do
				local shardPlayers = if playersByShard ~= nil then playersByShard[i] else nil
				actors[i]:SendMessage(fanTopic, worldBuf, shardPlayers, extra)
			end
		end,
		removePlayer = function(key: any)
			if destroyed then
				return
			end
			local idx = shardFor(key)
			actors[idx]:SendMessage(remTopic, key)
		end,
		destroy = function()
			if destroyed then
				return
			end
			destroyed = true
			if owned then
				for i = 1, count do
					local a = actors[i]
					if a.Destroy ~= nil then
						a:Destroy()
					end
				end
			end
		end,
	})
end

-- Layer 2 & 3: Symmetric Server/Client worker attachment (binds BindToMessageParallel for inbound decodeSafe & outbound fanout).
function Parallel.attachWorker(schema: { [string]: any }, opts: AttachWorkerOptions): { read Disconnect: () -> () }
	local actor: ActorLike? = opts.actor
	if actor == nil and script ~= nil and (script :: any).GetActor ~= nil then
		actor = (script :: any):GetActor()
	end
	if actor == nil then
		error("Ion.attachWorker: must run inside an Actor or provide opts.actor", 3)
	end
	local act = actor :: ActorLike

	local poolName = opts.name
	if poolName == nil and act.GetAttribute ~= nil then
		local attr = act:GetAttribute("IonPoolName")
		if type(attr) == "string" then
			poolName = attr
		end
	end
	local name = poolName or "Default"

	local workerIndex = opts.workerIndex
	if workerIndex == nil and act.GetAttribute ~= nil then
		local attr = act:GetAttribute("WorkerIndex")
		if type(attr) == "number" then
			workerIndex = attr
		end
	end
	local wIdx = workerIndex or 1

	local isServer = opts.isServer
	if isServer == nil then
		if game ~= nil then
			local ok, rs = pcall(function()
				return (game :: any):GetService("RunService")
			end)
			isServer = if ok and rs ~= nil then rs:IsServer() else true
		else
			isServer = true
		end
	end

	local planned = Network.planSchema(schema)
	if opts.compiled ~= nil and type(opts.compiled) == "table" and type((opts.compiled :: any).signature) == "string" then
		if (opts.compiled :: any).signature ~= planned.signature then
			error(`Ion: compiled schema mismatch on worker "{name}" — re-run tools/ion compile`, 3)
		end
	end
	local compiledMap: { [string]: any }? = if opts.compiled ~= nil then (if type((opts.compiled :: any).codecs) == "table" then (opts.compiled :: any).codecs else opts.compiled) else nil
	local validate = opts.validate == true
	local frames = Parallel.frameCodec(schema, opts.compiled, validate)
	local actorState: { [any]: any } = {}
	local outbox = opts.outbox

	local workerCtx: WorkerContext = table.freeze({
		workerIndex = wIdx,
		frames = frames,
		state = actorState,
		emit = function(peerKey: any, frameBuf: buffer, unreliable: boolean?)
			if outbox ~= nil then
				outbox.push(wIdx, peerKey, frameBuf, unreliable)
			end
		end,
	})

	-- Build fast inbound decode tables indexed by channel ID
	type DecEntry = {
		name: string,
		id: number,
		arity: number,
		headerBytes: number,
		unreliable: boolean,
		fsz1: number?,
		minBits1: number,
		r1: ((buffer, number) -> (any, number))?,
		rs1: ((buffer, number, Safety.SafeCtx) -> (any, number))?,
		rAt1: ((buffer, number) -> any)?,
		rsAt1: ((buffer, number, Safety.SafeCtx) -> any)?,
		rfs: { (buffer, number) -> (any, number) },
		rsfs: { (buffer, number, Safety.SafeCtx) -> (any, number) },
		onFn: ((...any) -> ())?,
		batchFn: ((...any) -> ())?,
	}

	local inR: { [number]: DecEntry } = {}
	local inU: { [number]: DecEntry } = {}
	local onMap = opts.on or {}
	local batchMap = opts.onBatch or {}

	for _, ch in planned.channels do
		if ch.kind ~= "event" then
			continue
		end
		if ch.refs then
			if onMap[ch.name] ~= nil or batchMap[ch.name] ~= nil then
				error(`Ion.attachWorker: "{ch.name}" uses Ion.inst, which does not support parallel workers`, 3)
			end
			continue
		end
		local valid = if isServer then ch.direction == "toServer" else ch.direction == "toClient"
		if not valid then
			continue
		end
		local arity = #ch.codecs
		local rfs = table.create(arity) :: { (buffer, number) -> (any, number) }
		local rsfs = table.create(arity) :: { (buffer, number, Safety.SafeCtx) -> (any, number) }
		local rAt1: ((buffer, number) -> any)? = nil
		local rsAt1: ((buffer, number, Safety.SafeCtx) -> any)? = nil
		local fsz1: number? = nil
		local minBits1 = 8
		for j = 1, arity do
			local c = ch.codecs[j]
			local _, rf, rsf, _, rAt, rsAt = resolveCodecFns(c, compiledMap, validate)
			rfs[j] = rf
			rsfs[j] = rsf
			if j == 1 then
				rAt1 = rAt
				rsAt1 = rsAt
				fsz1 = c.fixedSize
				minBits1 = math.max(c.minBits or 8, 8)
			end
		end
		local entry: DecEntry = {
			name = ch.name,
			id = ch.id,
			arity = arity,
			headerBytes = ch.headerBytes,
			unreliable = ch.unreliable,
			fsz1 = fsz1,
			minBits1 = minBits1,
			r1 = rfs[1],
			rs1 = rsfs[1],
			rAt1 = rAt1,
			rsAt1 = rsAt1,
			rfs = rfs,
			rsfs = rsfs,
			onFn = onMap[ch.name],
			batchFn = batchMap[ch.name],
		}
		if ch.unreliable then
			inU[ch.id] = entry
		else
			inR[ch.id] = entry
		end
	end

	local function handleRawInbound(player: any?, raw: unknown, unreliable: boolean)
		if type(raw) ~= "buffer" then
			return
		end
		local data = raw :: buffer
		local len = buffer.len(data)
		if len == 0 then
			return
		end
		local inbound = if unreliable then inU else inR

		if isServer then
			-- Atomic server-side decodeSafe inside Worker Actor (0 leaks on malformed packets!)
			local limits = if unreliable then Safety.LIMITS.UNRELIABLE else Safety.LIMITS.NET
			if len > limits.maxBytes then
				return
			end
			local ctx = Safety.newCtx(len, limits)
			local dEntries: { DecEntry } = {}
			local dVals: { any } = {}
			local dIsBatch: { boolean } = {}
			local ok, dc = pcall(function(): number
				local pos, cnt = 0, 0
				while pos < len do
					local b0 = buffer.readu8(data, pos)
					pos += 1
					if b0 == BATCH_OPCODE then
						if pos >= len then
							error("buffer truncated", 0)
						end
						local hb = buffer.readu8(data, pos)
						pos += 1
						local bid: number
						if hb == 255 then
							if pos + 2 > len then
								error("buffer truncated", 0)
							end
							bid = buffer.readu16(data, pos)
							if bid < 254 then
								error("non-canonical event id", 0)
							end
							pos += 2
						else
							bid = hb
						end
						local entry = inbound[bid]
						if entry == nil or entry.arity ~= 1 then
							error("unknown batch channel id", 0)
						end
						local n: number
						n, pos = Cursor.readVarUintSafe(data, pos, len)
						if n == 0 then
							error("empty batch", 0)
						end
						Safety.checkItems(ctx, n, len - pos, entry.minBits1)
						local arr = table.create(n)
						if entry.fsz1 ~= nil and entry.rsAt1 ~= nil then
							local fsz = entry.fsz1
							if pos + n * fsz > len then
								error("buffer truncated", 0)
							end
							local rsAt = entry.rsAt1
							for j = 1, n do
								arr[j] = rsAt(data, pos, ctx)
								pos += fsz
							end
						else
							local rs1 = entry.rs1 :: (buffer, number, Safety.SafeCtx) -> (any, number)
							for j = 1, n do
								arr[j], pos = rs1(data, pos, ctx)
							end
						end
						cnt += 1
						dEntries[cnt] = entry
						dVals[cnt] = arr
						dIsBatch[cnt] = true
						continue
					end
					local id: number
					if b0 == 255 then
						if pos + 2 > len then
							error("buffer truncated", 0)
						end
						id = buffer.readu16(data, pos)
						if id < 254 then
							error("non-canonical event id", 0)
						end
						pos += 2
					else
						id = b0
					end
					local entry = inbound[id]
					if entry == nil then
						error("unknown channel id", 0)
					end
					if ctx.itemsLeft <= 0 then
						error("item limit exceeded", 0)
					end
					ctx.itemsLeft -= 1
					local arity = entry.arity
					local val: any = nil
					if arity == 1 then
						if entry.fsz1 ~= nil and entry.rsAt1 ~= nil then
							if pos + entry.fsz1 > len then
								error("buffer truncated", 0)
							end
							val = entry.rsAt1(data, pos, ctx)
							pos += entry.fsz1
						else
							val, pos = (entry.rs1 :: any)(data, pos, ctx)
						end
					elseif arity > 1 then
						local packed = table.create(arity)
						for j = 1, arity do
							packed[j], pos = entry.rsfs[j](data, pos, ctx)
						end
						val = packed
					end
					cnt += 1
					dEntries[cnt] = entry
					dVals[cnt] = val
					dIsBatch[cnt] = false
				end
				return cnt
			end)
			if not ok then
				return
			end
			for i = 1, dc :: number do
				local entry = dEntries[i]
				local val = dVals[i]
				if dIsBatch[i] then
					local arr = val :: { any }
					if entry.batchFn ~= nil then
						local cOk, cErr = pcall(entry.batchFn, player, arr)
						if not cOk and type(warn) == "function" then
							warn(cErr)
						end
					end
					if entry.onFn ~= nil then
						for j = 1, #arr do
							local cOk, cErr = pcall(entry.onFn, player, arr[j])
							if not cOk and type(warn) == "function" then
								warn(cErr)
							end
						end
					end
				elseif entry.onFn ~= nil then
					local cOk, cErr
					if entry.arity == 0 then
						cOk, cErr = pcall(entry.onFn, player)
					elseif entry.arity == 1 then
						cOk, cErr = pcall(entry.onFn, player, val)
					else
						cOk, cErr = pcall(entry.onFn, player, table.unpack(val, 1, entry.arity))
					end
					if not cOk and type(warn) == "function" then
						warn(cErr)
					end
				end
			end
		else
			-- Client single-pass decode inside Client Worker Actor
			local pos = 0
			while pos < len do
				local b0 = buffer.readu8(data, pos)
				pos += 1
				if b0 == BATCH_OPCODE then
					if pos >= len then
						return
					end
					local hb = buffer.readu8(data, pos)
					pos += 1
					local bid = if hb == 255 then buffer.readu16(data, pos) else hb
					if hb == 255 then
						pos += 2
					end
					local entry = inbound[bid]
					if entry == nil or entry.arity ~= 1 then
						return
					end
					local n: number
					n, pos = Cursor.readVarUint(data, pos)
					local arr = table.create(n)
					local r1 = entry.r1 :: (buffer, number) -> (any, number)
					for j = 1, n do
						arr[j], pos = r1(data, pos)
					end
					if entry.batchFn ~= nil then
						entry.batchFn(arr)
					end
					if entry.onFn ~= nil then
						for j = 1, n do
							entry.onFn(arr[j])
						end
					end
					continue
				end
				local id = if b0 == 255 then buffer.readu16(data, pos) else b0
				if b0 == 255 then
					pos += 2
				end
				local entry = inbound[id]
				if entry == nil then
					return
				end
				local arity = entry.arity
				if arity == 0 then
					if entry.onFn ~= nil then
						entry.onFn()
					end
				elseif arity == 1 then
					local val
					val, pos = (entry.r1 :: any)(data, pos)
					if entry.onFn ~= nil then
						entry.onFn(val)
					end
				else
					local vals = table.create(arity)
					for j = 1, arity do
						vals[j], pos = entry.rfs[j](data, pos)
					end
					if entry.onFn ~= nil then
						entry.onFn(table.unpack(vals, 1, arity))
					end
				end
			end
		end
	end

	local rawBind: any = act.BindToMessageParallel or act.BindToMessage
	if type(rawBind) ~= "function" then
		error("Ion.attachWorker: actor missing BindToMessageParallel", 3)
	end
	local bindFn: (any, string, (...any) -> ()) -> any = rawBind

	local conns: { any } = {}
	table.insert(conns, bindFn(act, TOPIC_INBOUND_PREFIX .. name, handleRawInbound))

	if opts.fanout ~= nil then
		local fanFn = opts.fanout
		table.insert(
			conns,
			bindFn(act, TOPIC_FANOUT_PREFIX .. name, function(worldBuf: buffer, players: { any }?, extra: any?)
				fanFn(workerCtx, worldBuf, players, extra)
			end)
		)
	end

	table.insert(
		conns,
		bindFn(act, TOPIC_REMOVE_PREFIX .. name, function(key: any)
			if opts.onRemove ~= nil then
				opts.onRemove(workerCtx, key)
			end
			actorState[key] = nil
		end)
	)

	if act.SetAttribute ~= nil then
		act:SetAttribute("Ready", true)
	end

	return table.freeze({
		Disconnect = function()
			for i = 1, #conns do
				local c: any = conns[i]
				if typeof(c) == "RBXScriptConnection" then
					(c :: any):Disconnect()
				elseif (type(c) == "table" or type(c) == "userdata") and type(c.Disconnect) == "function" then
					local disc: (any) -> () = c.Disconnect
					disc(c)
				end
			end
			table.clear(conns)
		end,
	})
end

return table.freeze(Parallel)
