--!strict
--!optimize 2

--[[
Compressed, type-safe networking and binary serialization for Roblox and Luau.

All codecs, combinators, compression layers, and network constructors live on
this flat root module with dot-call functions. Requiring `Ion` creates no
remotes and starts no Heartbeat loops until you call [Ion.net].
]]

local Codecs = require("@self/Codecs")
local Delta = require("@self/Delta")
local Instances = require("@self/Instances")
local Network = require("@self/Network")
local Parallel = require("@self/Parallel")
local Safety = require("@self/Safety")
local SoA = require("@self/SoA")

--- Hostile-input validation budgets passed to [Ion.decodeSafe] and [Ion.decodeEachSafe].
export type Limits = Safety.Limits
--- Per-channel delivery overrides passed as the trailing argument to [Ion.toServer] or [Ion.toClient].
export type ChannelSettings = Network.ChannelSettings
--- Network configuration table passed to [Ion.net].
export type NetOptions = Network.NetOptions
--- Wire-identical AOT compiled bindings module produced by `lune run tools/ion compile`.
export type CompiledBindings = Network.CompiledBindings
--- Per-channel traffic counters returned by `net.stats()` on a [Controller] when `{ stats = true }` is enabled.
export type EventStats = Network.EventStats
--- Full Structure-of-Arrays configuration options (including explicit row or column output mode).
export type SoAOptions = SoA.SoAOptions
--- Configuration options accepted by [Ion.soa] and [Ion.soaColumns].
export type SoARowOptions = SoA.SoARowOptions
--- Configuration options accepted by [Ion.delta].
export type DeltaOptions = Delta.DeltaOptions
--- Copy-on-write diff and patch codec returned by [Ion.delta] and [Ion.bindDelta].
export type DeltaCodec<T> = Delta.DeltaCodec<T>
--- Actor interface accepted by [Ion.createPool] and [Ion.attachWorker].
export type ActorLike = Parallel.ActorLike
--- Worker pool specification passed to [Ion.createPool]: either an existing array of Actors or a template descriptor.
export type ActorPoolSpec = Parallel.ActorPoolSpec
--- Managed parallel Actor shard pool returned by [Ion.createPool].
export type ActorPool = Parallel.ActorPool
--- Per-worker sharded `SharedTable` frame outbox returned by [Ion.createOutbox].
export type OutboxHandle = Parallel.OutboxHandle
--- Context object passed into parallel worker callbacks registered with [Ion.attachWorker].
export type WorkerContext = Parallel.WorkerContext
--- Configuration table passed to [Ion.attachWorker].
export type AttachWorkerOptions = Parallel.AttachWorkerOptions
--- Stateless per-channel wire encoder and decoder returned by [Ion.frameCodec].
export type FrameChannelCodec = Parallel.FrameChannelCodec

--- Listener handle returned by channel registration functions (`on`, `onAsync`, `onBatch`, `onView`, `handle`).
export type Connection = {
	Disconnect: () -> (), -- disconnects the listener from its channel
}

--- Typed binary wire codec describing values of Luau type `T`.
export type Codec<T> = {
	read _type: T, -- phantom Luau type marker used by Ion.Infer
	read kind: string, -- codec kind identifier (such as "u16", "struct", "soa")
	read signature: string, -- canonical wire-compatibility signature used in schema handshakes
	read fixedSize: number?, -- fixed wire width in bytes, or nil for variable-length codecs
}

--- Typed binary wire codec carrying opt-in [Instance] references (see [Ion.inst]).
export type RefCodec<T> = {
	read _type: T, -- phantom Luau type marker used by Ion.Infer
	read _refs: true, -- phantom marker omitting unsupported batch/view channel methods
	read kind: string, -- codec kind identifier (such as "inst", "struct", "array")
	read signature: string, -- canonical wire-compatibility signature used in schema handshakes
	read fixedSize: number?, -- fixed wire width in bytes, or nil for variable-length codecs
}

--- Typed client-to-server event channel created by [Ion.toServer].
export type ServerChannel<T...> = {
	send: (T...) -> (), -- queue a payload from the client to the server
	on: (fn: (player: Player, T...) -> ()) -> Connection, -- subscribe an inline non-yielding server handler
	onAsync: (fn: (player: Player, T...) -> ()) -> Connection, -- subscribe a yielding server handler on a pooled coroutine
}

--- Typed server-to-client event channel created by [Ion.toClient].
export type ClientChannel<T...> = {
	send: (player: Player, T...) -> (), -- queue a payload to one player
	broadcast: (T...) -> (), -- queue a payload to every connected player
	sendList: (players: { Player }, T...) -> (), -- queue a payload to an explicit list of players
	sendExcept: (excluded: Player, T...) -> (), -- queue a payload to every connected player except excluded
	on: (fn: (T...) -> ()) -> Connection, -- subscribe an inline non-yielding client handler
	onAsync: (fn: (T...) -> ()) -> Connection, -- subscribe a yielding client handler on a pooled coroutine
}

--- Typed reliable client-to-server request/response channel created by [Ion.rpc].
export type RpcChannel<Req, Res> = {
	call: (request: Req, timeout: number?) -> Res, -- yield on the client until the server responds or timeout expires
	handle: (fn: (player: Player, request: Req) -> Res) -> Connection, -- register the server handler returning a response
}

--- Schema descriptor returned by [Ion.toServer] and consumed by [Ion.net].
export type ServerSpec<T...> = {
	read _kind: "event", -- descriptor kind
	read _channel: ServerChannel<T...>, -- inferred channel interface
}

--- Schema descriptor returned by [Ion.toClient] and consumed by [Ion.net].
export type ClientSpec<T...> = {
	read _kind: "event", -- descriptor kind
	read _channel: ClientChannel<T...>, -- inferred channel interface
}

--- Schema descriptor returned by [Ion.rpc] and consumed by [Ion.net].
export type RpcSpec<Req, Res> = {
	read _kind: "rpc", -- descriptor kind
	read _channel: RpcChannel<Req, Res>, -- inferred RPC interface
}

--- Network lifecycle and low-level frame controller mixed into the table returned by [Ion.net].
export type Controller = {
	flush: () -> (), -- immediately flush all queued reliable and unreliable peer buffers
	sendRaw: (player: Player?, raw: buffer, unreliable: boolean?, parallel: boolean?) -> (), -- send a pre-framed buffer produced by Ion.frameCodec
	broadcastRaw: (raw: buffer, unreliable: boolean?, parallel: boolean?) -> (), -- broadcast a pre-framed buffer to all connected players
	stats: () -> { [string]: EventStats }, -- return per-channel message and byte counters when stats = true
	destroy: () -> (), -- disconnect remotes, cancel pending RPCs, and reject further sends
}

--- Luau New Solver type function that extracts the Luau value type `T` from any `Codec<T>`.
export type function Infer(codec: type): type
	if codec:is("table") then
		local t = codec:readproperty(types.singleton("_type"))
		if t then
			return t
		end
	end
	return types.any
end

--- Luau New Solver type function that maps a table of field codecs into its inferred struct table type.
export type function InferStruct(fields: type): type
	if not fields:is("table") then
		error("Ion.struct expects a table of field codecs")
	end
	local out = types.newtable()
	for name, entry in fields:properties() do
		local c = entry.read
		local t = if c and c:is("table") then c:readproperty(types.singleton("_type")) else nil
		out:setproperty(name, t or types.any)
	end
	return out
end

--- Luau New Solver type function that extracts the strict string-literal union type from an [Ion.enum] descriptor.
export type function InferEnum(spec: type): type
	if spec:is("table") then
		local acc: type? = nil
		for key in spec:properties() do
			acc = if acc then types.unionof(acc, key) else key
		end
		if acc then
			return acc
		end
	end
	return types.string
end

--- Luau New Solver type function that maps a struct codec into its column-major table type `{ field: { T } }` for [Ion.soaColumns].
export type function InferSoAColumns(codec: type): type
	if codec:is("table") then
		local row = codec:readproperty(types.singleton("_type"))
		if row and row:is("table") then
			local out = types.newtable()
			for name, entry in row:properties() do
				local ft = entry.read or types.any
				out:setproperty(name, types.newtable(nil, { index = types.number, readresult = ft, writeresult = ft }))
			end
			return out
		end
	end
	return types.any
end

--- Luau New Solver type function that maps a channel schema table passed to [Ion.net] into typed channel handles.
export type function Channels(schema: type): type
	if not schema:is("table") then
		error("Ion.net expects a channel schema table")
	end
	local out = types.newtable()
	for name, entry in schema:properties() do
		local keyName = name:value()
		if keyName == "flush" or keyName == "sendRaw" or keyName == "broadcastRaw" or keyName == "stats" or keyName == "destroy" then
			error(`Ion.net: channel name "{tostring(keyName)}" shadows controller method`)
		end
		local desc = entry.read
		local ch = if desc and desc:is("table") then desc:readproperty(types.singleton("_channel")) else nil
		if not ch then
			error("Ion.net expected Ion.toServer, Ion.toClient, or Ion.rpc at " .. tostring(keyName))
		end
		out:setproperty(name, ch)
	end
	return out
end

local function isWireCodec(c: any): boolean
	return type(c) == "table" and type(c.signature) == "string" and type(c.write) == "function" and type(c.writeChecked) == "function" and type(c.read) == "function" and type(c.readSafe) == "function"
end

-- Extract optional trailing ChannelSettings table from variadic codec args:
-- Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true })
local function splitArgsAndSettings(...: any): ({ any }, ChannelSettings?)
	local n = select("#", ...)
	local last = if n > 0 then select(n, ...) else nil
	local settings: ChannelSettings? = nil
	local codecCount = n
	if type(last) == "table" and type((last :: any).signature) ~= "string" then
		for k, v in last :: any do
			if k == "unreliable" or k == "immediate" or k == "parallel" then
				if type(v) ~= "boolean" then
					error(`Ion: channel setting "{k}" must be a boolean`, 3)
				end
			elseif k == "id" then
				if type(v) ~= "number" then
					error(`Ion: channel setting "id" must be a number`, 3)
				end
			else
				error(`Ion: unknown channel setting "{tostring(k)}" (did you forget Ion.struct({...})?)`, 3)
			end
		end
		settings = last :: ChannelSettings
		codecCount = n - 1
	end
	if codecCount > 8 then
		error("Ion: at most 8 variadic arguments per event (use Ion.struct for larger records)", 3)
	end
	local codecs = table.create(codecCount)
	for i = 1, codecCount do
		local c = select(i, ...)
		if not isWireCodec(c) then
			error(`Ion: argument {i} must be a valid Ion codec (wire codec required)`, 3)
		end
		codecs[i] = c
	end
	return codecs, settings
end

local function makeEventSpec(direction: "toServer" | "toClient", ...: any): any
	local codecs, settings = splitArgsAndSettings(...)
	return table.freeze({
		_kind = "event",
		direction = direction,
		codecs = table.freeze(codecs),
		unreliable = if settings then settings.unreliable == true else false,
		immediate = if settings then settings.immediate else nil,
		id = if settings then settings.id else nil,
		parallel = if settings then settings.parallel == true else false,
	})
end

type function WrapCodec(valTy: type, src1: type, src2: type): type
	local hasRefs = false
	if src1:is("table") and src1:readproperty(types.singleton("_refs")) ~= nil then
		hasRefs = true
	elseif src2:is("table") and src2:readproperty(types.singleton("_refs")) ~= nil then
		hasRefs = true
	end
	local out = types.newtable()
	out:setreadproperty(types.singleton("_type"), valTy)
	if hasRefs then
		out:setreadproperty(types.singleton("_refs"), types.singleton(true))
	end
	out:setreadproperty(types.singleton("kind"), types.string)
	out:setreadproperty(types.singleton("signature"), types.string)
	out:setreadproperty(types.singleton("fixedSize"), types.optional(types.number))
	return out
end

type function StructCodec(fields: type): type
	if not fields:is("table") then
		error("Ion.struct expects a table of field codecs")
	end
	local val = types.newtable()
	local hasRefs = false
	for name, entry in fields:properties() do
		local c = entry.read
		local t = if c and c:is("table") then c:readproperty(types.singleton("_type")) else nil
		if c and c:is("table") and c:readproperty(types.singleton("_refs")) ~= nil then
			hasRefs = true
		end
		val:setproperty(name, t or types.any)
	end
	local out = types.newtable()
	out:setreadproperty(types.singleton("_type"), val)
	if hasRefs then
		out:setreadproperty(types.singleton("_refs"), types.singleton(true))
	end
	out:setreadproperty(types.singleton("kind"), types.string)
	out:setreadproperty(types.singleton("signature"), types.string)
	out:setreadproperty(types.singleton("fixedSize"), types.optional(types.number))
	return out
end

type function BuildServerSpec(playerTy: type, connTy: type, a1: type, a2: type, a3: type, a4: type, a5: type, a6: type, a7: type, a8: type, a9: type): type
	local payload = {}
	local hasRefs = false
	local raw = { a1, a2, a3, a4, a5, a6, a7, a8, a9 }
	local lastIdx = 0
	for i = 1, 9 do
		if not raw[i]:is("nil") then
			lastIdx = i
		end
	end
	for i = 1, lastIdx do
		local c = raw[i]
		local t = if c:is("table") then c:readproperty(types.singleton("_type")) else nil
		if t ~= nil then
			if #payload >= 8 then
				error("Ion: at most 8 variadic arguments per event (use Ion.struct for larger records)")
			end
			if c:readproperty(types.singleton("_refs")) ~= nil then
				hasRefs = true
			end
			table.insert(payload, t)
		elseif i < lastIdx then
			error(`Ion: argument {i} must be an Ion codec`)
		else
			local settingsTy: type? = nil
			if c:is("table") then
				settingsTy = c
			elseif c:is("union") then
				for _, part in c:components() do
					if part:is("nil") then
						continue
					elseif part:is("table") then
						if settingsTy ~= nil then
							error("Ion: trailing argument must be an Ion codec or ChannelSettings table")
						end
						settingsTy = part
					else
						error("Ion: trailing argument must be an Ion codec or ChannelSettings table")
					end
				end
			else
				error("Ion: trailing argument must be an Ion codec or ChannelSettings table")
			end
			if settingsTy ~= nil then
				for k, _ in settingsTy:properties() do
					local kv = k:value()
					if kv ~= "unreliable" and kv ~= "immediate" and kv ~= "id" and kv ~= "parallel" then
						error(`Ion: unknown channel setting "{tostring(kv)}" (expected unreliable, immediate, id, or parallel)`)
					end
				end
			end
		end
	end
	local ch = types.newtable()
	local sendParams = {}
	local cbParams = { playerTy }
	for _, t in payload do
		table.insert(sendParams, t)
		table.insert(cbParams, t)
	end
	local cbFn = types.newfunction({ head = cbParams }, { head = {} })
	local regFn = types.newfunction({ head = { cbFn } }, { head = { connTy } })
	ch:setproperty(types.singleton("send"), types.newfunction({ head = sendParams }, { head = {} }))
	ch:setproperty(types.singleton("on"), regFn)
	ch:setproperty(types.singleton("onAsync"), regFn)
	if #payload == 1 and not hasRefs then
		local arrTy = types.newtable()
		arrTy:setindexer(types.number, payload[1])
		ch:setproperty(types.singleton("sendMany"), types.newfunction({ head = { arrTy } }, { head = {} }))
		local batchCb = types.newfunction({ head = { playerTy, arrTy } }, { head = {} })
		ch:setproperty(types.singleton("onBatch"), types.newfunction({ head = { batchCb } }, { head = { connTy } }))
	end
	local spec = types.newtable()
	spec:setreadproperty(types.singleton("_kind"), types.singleton("event"))
	spec:setreadproperty(types.singleton("_channel"), ch)
	return spec
end

type function BuildClientSpec(playerTy: type, playerArrTy: type, connTy: type, a1: type, a2: type, a3: type, a4: type, a5: type, a6: type, a7: type, a8: type, a9: type): type
	local payload = {}
	local hasRefs = false
	local raw = { a1, a2, a3, a4, a5, a6, a7, a8, a9 }
	local lastIdx = 0
	for i = 1, 9 do
		if not raw[i]:is("nil") then
			lastIdx = i
		end
	end
	for i = 1, lastIdx do
		local c = raw[i]
		local t = if c:is("table") then c:readproperty(types.singleton("_type")) else nil
		if t ~= nil then
			if #payload >= 8 then
				error("Ion: at most 8 variadic arguments per event (use Ion.struct for larger records)")
			end
			if c:readproperty(types.singleton("_refs")) ~= nil then
				hasRefs = true
			end
			table.insert(payload, t)
		elseif i < lastIdx then
			error(`Ion: argument {i} must be an Ion codec`)
		else
			local settingsTy: type? = nil
			if c:is("table") then
				settingsTy = c
			elseif c:is("union") then
				for _, part in c:components() do
					if part:is("nil") then
						continue
					elseif part:is("table") then
						if settingsTy ~= nil then
							error("Ion: trailing argument must be an Ion codec or ChannelSettings table")
						end
						settingsTy = part
					else
						error("Ion: trailing argument must be an Ion codec or ChannelSettings table")
					end
				end
			else
				error("Ion: trailing argument must be an Ion codec or ChannelSettings table")
			end
			if settingsTy ~= nil then
				for k, _ in settingsTy:properties() do
					local kv = k:value()
					if kv ~= "unreliable" and kv ~= "immediate" and kv ~= "id" and kv ~= "parallel" then
						error(`Ion: unknown channel setting "{tostring(kv)}" (expected unreliable, immediate, id, or parallel)`)
					end
				end
			end
		end
	end
	local ch = types.newtable()
	local sendParams = { playerTy }
	local bcastParams = {}
	local listParams = { playerArrTy }
	local exceptParams = { playerTy }
	local cbParams = {}
	for _, t in payload do
		table.insert(sendParams, t)
		table.insert(bcastParams, t)
		table.insert(listParams, t)
		table.insert(exceptParams, t)
		table.insert(cbParams, t)
	end
	local cbFn = types.newfunction({ head = cbParams }, { head = {} })
	local regFn = types.newfunction({ head = { cbFn } }, { head = { connTy } })
	ch:setproperty(types.singleton("send"), types.newfunction({ head = sendParams }, { head = {} }))
	ch:setproperty(types.singleton("broadcast"), types.newfunction({ head = bcastParams }, { head = {} }))
	ch:setproperty(types.singleton("sendList"), types.newfunction({ head = listParams }, { head = {} }))
	ch:setproperty(types.singleton("sendExcept"), types.newfunction({ head = exceptParams }, { head = {} }))
	ch:setproperty(types.singleton("on"), regFn)
	ch:setproperty(types.singleton("onAsync"), regFn)
	if #payload == 1 and not hasRefs then
		local arrTy = types.newtable()
		arrTy:setindexer(types.number, payload[1])
		ch:setproperty(types.singleton("sendMany"), types.newfunction({ head = { playerTy, arrTy } }, { head = {} }))
		ch:setproperty(types.singleton("broadcastMany"), types.newfunction({ head = { arrTy } }, { head = {} }))
		local batchCb = types.newfunction({ head = { arrTy } }, { head = {} })
		ch:setproperty(types.singleton("onBatch"), types.newfunction({ head = { batchCb } }, { head = { connTy } }))
		local viewCb = types.newfunction({ head = { types.number, types.any } }, { head = {} })
		ch:setproperty(types.singleton("onView"), types.newfunction({ head = { viewCb } }, { head = { connTy } }))
	end
	local spec = types.newtable()
	spec:setreadproperty(types.singleton("_kind"), types.singleton("event"))
	spec:setreadproperty(types.singleton("_channel"), ch)
	return spec
end

-- Exact-arity disjoint overloads (0..8 codecs + optional trailing ChannelSettings, up to 9 total args).
type ToServerFn =
	(() -> ServerSpec<>)
	& (<A>(a1: A) -> BuildServerSpec<Player, Connection, A, nil, nil, nil, nil, nil, nil, nil, nil>)
	& (<A, B>(a1: A, a2: B) -> BuildServerSpec<Player, Connection, A, B, nil, nil, nil, nil, nil, nil, nil>)
	& (<A, B, C>(a1: A, a2: B, a3: C) -> BuildServerSpec<Player, Connection, A, B, C, nil, nil, nil, nil, nil, nil>)
	& (<A, B, C, D>(a1: A, a2: B, a3: C, a4: D) -> BuildServerSpec<Player, Connection, A, B, C, D, nil, nil, nil, nil, nil>)
	& (<A, B, C, D, E>(a1: A, a2: B, a3: C, a4: D, a5: E) -> BuildServerSpec<Player, Connection, A, B, C, D, E, nil, nil, nil, nil>)
	& (<A, B, C, D, E, F>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F) -> BuildServerSpec<Player, Connection, A, B, C, D, E, F, nil, nil, nil>)
	& (<A, B, C, D, E, F, G>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F, a7: G) -> BuildServerSpec<Player, Connection, A, B, C, D, E, F, G, nil, nil>)
	& (<A, B, C, D, E, F, G, H>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F, a7: G, a8: H) -> BuildServerSpec<Player, Connection, A, B, C, D, E, F, G, H, nil>)
	& (<A, B, C, D, E, F, G, H>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F, a7: G, a8: H, a9: ChannelSettings) -> BuildServerSpec<Player, Connection, A, B, C, D, E, F, G, H, ChannelSettings>)

type ToClientFn =
	(() -> ClientSpec<>)
	& (<A>(a1: A) -> BuildClientSpec<Player, { Player }, Connection, A, nil, nil, nil, nil, nil, nil, nil, nil>)
	& (<A, B>(a1: A, a2: B) -> BuildClientSpec<Player, { Player }, Connection, A, B, nil, nil, nil, nil, nil, nil, nil>)
	& (<A, B, C>(a1: A, a2: B, a3: C) -> BuildClientSpec<Player, { Player }, Connection, A, B, C, nil, nil, nil, nil, nil, nil>)
	& (<A, B, C, D>(a1: A, a2: B, a3: C, a4: D) -> BuildClientSpec<Player, { Player }, Connection, A, B, C, D, nil, nil, nil, nil, nil>)
	& (<A, B, C, D, E>(a1: A, a2: B, a3: C, a4: D, a5: E) -> BuildClientSpec<Player, { Player }, Connection, A, B, C, D, E, nil, nil, nil, nil>)
	& (<A, B, C, D, E, F>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F) -> BuildClientSpec<Player, { Player }, Connection, A, B, C, D, E, F, nil, nil, nil>)
	& (<A, B, C, D, E, F, G>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F, a7: G) -> BuildClientSpec<Player, { Player }, Connection, A, B, C, D, E, F, G, nil, nil>)
	& (<A, B, C, D, E, F, G, H>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F, a7: G, a8: H) -> BuildClientSpec<Player, { Player }, Connection, A, B, C, D, E, F, G, H, nil>)
	& (<A, B, C, D, E, F, G, H>(a1: A, a2: B, a3: C, a4: D, a5: E, a6: F, a7: G, a8: H, a9: ChannelSettings) -> BuildClientSpec<Player, { Player }, Connection, A, B, C, D, E, F, G, H, ChannelSettings>)

local toServer: ToServerFn = function(...: any)
	return makeEventSpec("toServer", ...)
end :: any

local toClient: ToClientFn = function(...: any)
	return makeEventSpec("toClient", ...)
end :: any

local function rpc<ReqC, ResC>(req: ReqC, res: ResC, settings: { id: number? }?): RpcSpec<Infer<ReqC>, Infer<ResC>>
	if not isWireCodec(req) then
		error("Ion.rpc: request argument must be a valid Ion wire codec", 2)
	end
	if not isWireCodec(res) then
		error("Ion.rpc: response argument must be a valid Ion wire codec", 2)
	end
	if settings ~= nil then
		if type(settings) ~= "table" then
			error("Ion.rpc: settings must be a table", 2)
		end
		for k, v in settings :: any do
			if k ~= "id" then
				error(`Ion.rpc: unknown setting "{tostring(k)}" (only "id" is supported)`, 2)
			end
			if type(v) ~= "number" then
				error('Ion.rpc: setting "id" must be a number', 2)
			end
		end
	end
	return table.freeze({
		_kind = "rpc",
		req = req,
		res = res,
		id = if settings then settings.id else nil,
	}) :: any
end

local function net<Schema>(name: string, schema: Schema, options: NetOptions?, customTransport: any?): Controller & Channels<Schema>
	if type(schema) ~= "table" then
		error("Ion.net: schema must be a table of channel descriptors", 2)
	end
	local hasPar = false
	for _, spec in schema :: any do
		if type(spec) == "table" and spec.parallel == true then
			hasPar = true
			break
		end
	end
	local compiled = if options ~= nil then options.compiled else nil
	if compiled ~= nil then
		if type(compiled) ~= "table" then
			error("Ion.net: options.compiled must be a table", 2)
		end
		local compSig = (compiled :: any).signature
		if type(compSig) == "string" or type((compiled :: any).create) == "function" then
			local expectedSig = Network.planSchema(schema :: any).signature
			if compSig ~= expectedSig then
				error(`Ion.net: compiled bindings do not match schema for "{name}" (regenerate compiled module)`, 2)
			end
		end
	end
	local hasParOpt = options ~= nil and options.parallel ~= nil and options.parallel ~= false
	if not hasPar and not hasParOpt and compiled ~= nil and type((compiled :: any).create) == "function" then
		return (compiled :: any).create(name, options, customTransport, Network.DEPS) :: any
	end
	return Network.create(name, schema :: any, options, customTransport) :: any
end

local Ion = {
	-- Limits & standalone codec API

	--[[
	Default validation limit presets (`NET` for 64 KiB reliable frames and
	`UNRELIABLE` for 960 B unreliable packets). Pass either preset or a custom
	[Limits] table to [Ion.decodeSafe] and [Ion.decodeEachSafe].
	]]
	LIMITS = Safety.LIMITS,

	--[[
	Encodes `value` using `codec` into an exact-sized `buffer`.

	Validates types and bounds by default; pass `trusted = true` to skip
	outbound validation on trusted hot paths.
	]]
	encode = Codecs.encode :: <C>(codec: C, value: Infer<C>, trusted: boolean?) -> buffer,

	--[[
	Fast trusted decoder starting at byte `offset` (default `0`).

	Returns the decoded value and the next unread byte offset. Use
	[Ion.decodeSafe] for untrusted input.
	]]
	decode = Codecs.decode :: <C>(codec: C, data: buffer, offset: number?) -> (Infer<C>, number),

	--[[
	Hostile-input decoder enforcing bounds, canonical varints, zero padding
	bits, finite floats, and `limits` (`Ion.LIMITS.NET` by default).

	Returns `(value, nil, nextOffset)` on success or `(nil, err)` on failure
	without throwing.
	]]
	decodeSafe = Codecs.decodeSafe :: <C>(codec: C, data: buffer, limits: Limits?, offset: number?) -> (Infer<C>?, string?, number?),

	--[[
	Zero-row-allocation streaming decoder for [Ion.array], [Ion.keyedArray],
	and [Ion.soa] codecs. Invokes `fn(index, view)` with a reused view table
	and returns `(count, nextOffset)`.
	]]
	decodeEach = Codecs.decodeEach :: <C>(codec: C, data: buffer, fn: (number, any) -> (), offset: number?) -> (number, number),

	--[[
	Atomic hostile-input streaming decoder. Validates the entire payload
	(including `exact` trailing-byte checks) before invoking `fn` so malformed
	input leaks zero callbacks. Returns `(count, nil, nextOffset)` or `(nil, err)`.
	]]
	decodeEachSafe = Codecs.decodeEachSafe :: <C>(codec: C, data: buffer, fn: (number, any) -> (), limits: Limits?, offset: number?) -> (number?, string?, number?),

	--[[
	Binds a runtime [DeltaCodec] from [Ion.delta] to its wire-identical AOT
	compiled diff/patch entry in `compiled` when present, falling back cleanly
	to the runtime codec otherwise.
	]]
	bindDelta = Delta.bind,

	-- Primitives

	--- Unsigned 8-bit integer codec (1 byte, `0..255`).
	u8 = Codecs.u8 :: Codec<number>,
	--- Unsigned 16-bit little-endian integer codec (2 bytes, `0..65535`).
	u16 = Codecs.u16 :: Codec<number>,
	--- Unsigned 32-bit little-endian integer codec (4 bytes, `0..4294967295`).
	u32 = Codecs.u32 :: Codec<number>,
	--- Signed 8-bit integer codec (1 byte, `-128..127`).
	i8 = Codecs.i8 :: Codec<number>,
	--- Signed 16-bit little-endian integer codec (2 bytes, `-32768..32767`).
	i16 = Codecs.i16 :: Codec<number>,
	--- Signed 32-bit little-endian integer codec (4 bytes, `-2147483648..2147483647`).
	i32 = Codecs.i32 :: Codec<number>,
	--- IEEE-754 binary16 half-precision float codec (2 bytes). [Ion.decodeSafe] rejects `NaN` and `Inf`.
	f16 = Codecs.f16 :: Codec<number>,
	--- IEEE-754 binary32 single-precision float codec (4 bytes). [Ion.decodeSafe] rejects `NaN` and `Inf`.
	f32 = Codecs.f32 :: Codec<number>,
	--- IEEE-754 binary64 double-precision float codec (8 bytes). [Ion.decodeSafe] rejects `NaN` and `Inf`.
	f64 = Codecs.f64 :: Codec<number>,
	--- Boolean codec (1 bit when hoisted inside [Ion.struct] or bitpacked in `Ion.array(Ion.bool)`; 1 byte standalone).
	bool = Codecs.bool :: Codec<boolean>,
	--- Canonical unsigned LEB128 varint codec (1 to 8 bytes, up to 53-bit safe integers).
	varint = Codecs.varint :: Codec<number>,
	--- Canonical zigzag-encoded signed varint codec (1 to 8 bytes, efficient for small signed deltas).
	zigzag = Codecs.zigzag :: Codec<number>,
	--- Unsigned bitfield codec (`width` in `1..16` bits), automatically hoisted into struct bit-headers.
	bits = Codecs.bits :: (width: number) -> Codec<number>,
	--- Bounded quantized numeric range codec packing `[lo, hi]` with optional `step` into the minimum bit width.
	range = Codecs.range :: (lo: number, hi: number, step: number?) -> Codec<number>,
	--- Strict string-literal enum codec (`{ Key = true, ... }`) inferred by [InferEnum] and hoisted into struct headers when `<= 16` bits.
	enum = Codecs.enum :: <E>(spec: E) -> Codec<InferEnum<E>>,
	--- Length-prefixed UTF-8/byte string codec. Length prefix scales from `maxBytes` (`<= 255` uses `u8`, `<= 65535` uses `u16`, else `varint`).
	str = Codecs.str :: (maxBytes: number?) -> Codec<string>,
	--- Length-prefixed raw `buffer` codec with inferred length prefix from `maxBytes`.
	bytes = Codecs.bytes :: (maxBytes: number?) -> Codec<buffer>,
	--- Opt-in [Instance] reference codec checked with `IsA(className)` on the server (reliable event channels only).
	inst = Instances.codec :: (className: string?) -> RefCodec<Instance?>,

	-- Roblox & domain compression codecs

	--- Full-precision [Vector2] codec (8 bytes, 2x `f32`).
	vec2 = Codecs.vec2 :: Codec<Vector2>,
	--- Full-precision [Vector3] codec (12 bytes, 3x `f32`). Uses native vector buffer operations when available.
	vec3 = Codecs.vec3 :: Codec<Vector3>,
	--- Half-precision [Vector3] codec (6 bytes, 3x `f16`) suited for velocities and local offsets.
	vec3f16 = Codecs.vec3f16 :: Codec<Vector3>,
	--[[
	Fixed-point quantized [Vector3] codec.

	Packs 3x `i16` into 6 bytes by default (`[-32768, 32767] * step` per axis),
	or 11-bit X, 10-bit Y, and 11-bit Z signed offsets into 4 bytes when
	`packed = true`.
	]]
	vec3Q = Codecs.vec3Q :: (step: number, packed: boolean?) -> Codec<Vector3>,
	--- 8-bit sRGB [Color3] codec (3 bytes).
	color3 = Codecs.color3 :: Codec<Color3>,
	--- 32-bit smallest-three unit quaternion rotation codec (4 bytes, decoded as a rotation-only [CFrame]).
	rot32 = Codecs.rot32 :: Codec<CFrame>,
	--- 48-bit smallest-three unit quaternion rotation codec (6 bytes, decoded as a rotation-only [CFrame]).
	rot48 = Codecs.rot48 :: Codec<CFrame>,
	--- Full-precision [CFrame] codec (18 bytes: 12-byte [Ion.vec3] position plus 6-byte [Ion.rot48] orientation).
	cframe = Codecs.cframe :: Codec<CFrame>,
	--- Composable quantized [CFrame] codec combining a position codec with an optional rotation codec (defaults to [Ion.rot32]).
	cframeQ = Codecs.cframeQ :: (posCodec: Codec<Vector3>, rotCodec: Codec<CFrame>?) -> Codec<CFrame>,

	-- Compositional combinators & high-level compression
	--- Optional value combinator. Inside [Ion.struct], its 1-bit presence flag is hoisted into the leading bit-header.
	opt = Codecs.opt :: <C>(inner: C) -> WrapCodec<Infer<C>?, C, nil>,
	--- Discriminated union combinator keyed by `tagKey` (default `"tag"`).
	tagged = Codecs.tagged :: (variants: { [string]: any }, tagKey: string?) -> Codec<any>,
	--[[
	Canonical bit-hoisted struct codec.

	Deterministically orders fields into a leading bit-header (`bool`, `opt`
	presence flags, `bits`, small `enum`), fixed-width fields, and dynamic
	fields so runtime and AOT peers produce bit-identical wire bytes.
	]]
	struct = Codecs.struct :: <F>(fields: F) -> StructCodec<F>,
	--- Variable-length array codec with inferred length prefix (`maxCount`). Auto-bitpacks [Ion.bool] to 1 bit per element.
	array = Codecs.array :: <C>(elem: C, maxCount: number?) -> WrapCodec<{ Infer<C> }, C, nil>,
	--- Fixed-length array codec with zero length-prefix overhead (`count` elements exact).
	fixedArray = Codecs.fixedArray :: <C>(elem: C, count: number) -> Codec<{ Infer<C> }>,
	--- Key-value map codec with inferred entry-count prefix (`maxEntries`).
	map = Codecs.map :: <K, V>(keyCodec: K, valCodec: V, maxEntries: number?) -> WrapCodec<{ [Infer<K>]: Infer<V> }, K, V>,
	--- Struct array codec indexed by a unique `keyField` for order-insensitive [Ion.delta] diffing.
	keyedArray = Codecs.keyedArray :: <C>(keyField: string, elem: C, maxCount: number?) -> WrapCodec<{ Infer<C> }, C, nil>,
	--[[
	Columnar Structure-of-Arrays (SoA) codec returning an array of row structs.

	Transposes struct fields into contiguous byte columns (with optional
	zigzag-delta coding on monotonic integer columns) so Roblox Zstd
	compression shrinks snapshots dramatically. Accepts either row arrays or
	column tables on encode.
	]]
	soa = SoA.soa :: <C>(structCodec: C, opts: SoARowOptions?) -> WrapCodec<{ Infer<C> }, C, nil>,
	--[[
	Columnar SoA codec producing wire-identical bytes to [Ion.soa] while typing
	both encode and decode as column-major tables (`{ field: { T } }`) suited
	for ECS / Jecs storage.
	]]
	soaColumns = SoA.soaColumns :: <C>(structCodec: C, opts: SoARowOptions?) -> WrapCodec<InferSoAColumns<C>, C, nil>,
	--[[
	Copy-on-write delta codec wrapping [Ion.struct], [Ion.map], or
	[Ion.keyedArray].

	Unchanged fields and entries emit zero bytes, and receivers share unchanged
	subtables with the baseline table while cloning only modified records.
	]]
	delta = Delta.delta :: <C>(codec: C, opts: DeltaOptions?) -> DeltaCodec<Infer<C>>,

	-- Networking & optional Parallel Luau (Actors / SharedTable)

	--[[
	Declares a client-to-server event channel in an [Ion.net] schema.

	Accepts 0 to 8 variadic codec arguments plus an optional trailing
	[ChannelSettings] table (`unreliable`, `immediate`, `parallel`, `id`).
	Single-codec channels also expose `sendMany` and `onBatch`.
	]]
	toServer = toServer,

	--[[
	Declares a server-to-client event channel in an [Ion.net] schema.

	Accepts 0 to 8 variadic codec arguments plus an optional trailing
	[ChannelSettings] table. Single-codec channels also expose `sendMany`,
	`broadcastMany`, `onBatch`, and zero-row-alloc `onView`.
	]]
	toClient = toClient,

	--[[
	Declares a reliable client-to-server request/response RPC channel in an
	[Ion.net] schema.
	]]
	rpc = rpc,

	--[[
	Creates or binds a shared network over two remotes (`RemoteEvent` plus
	`UnreliableRemoteEvent`) from `schema`.

	Returns a table combining [Controller] methods (`flush`, `sendRaw`,
	`broadcastRaw`, `stats`, `destroy`) with typed channel handles inferred
	from `schema`. Pass `{ compiled = Compiled }` in `options` to delegate to a
	wire-identical AOT compiled module.
	]]
	net = net,

	--[[
	Builds stateless per-channel wire encoders and decoders ([FrameChannelCodec])
	matching `schema` for off-main-thread encoding on worker Actors.
	]]
	frameCodec = Parallel.frameCodec,

	--[[
	Creates a per-worker sharded `SharedTable` outbox ([OutboxHandle]) so worker
	Actors can push pre-framed buffers and the main thread can drain them into
	`net.sendRaw()` on a [Controller].
	]]
	createOutbox = Parallel.createOutbox,

	--[[
	Wraps an existing `{ Actor }` array or spawns a template-based Actor pool
	([ActorPool]) with deterministic sharding for optional Parallel Luau
	fanout and `{ parallel = true }` channels.
	]]
	createPool = Parallel.createPool,

	--[[
	Binds a worker Actor script to inbound parallel channel messages and fanout
	dispatches via `BindToMessageParallel`, running atomic `decodeSafe` on
	server workers. Returns a [Connection] handle.
	]]
	attachWorker = Parallel.attachWorker,
}

return table.freeze(Ion)
