--!strict
--!optimize 2

-- Ion v0.2: Minimalistic, ultra-fast compressed networking for Roblox & Luau.
-- One flat module, zero external build tools required, strict direction-typed channels,
-- automatic bit-header hoisting, columnar SoA, CoW delta, and optional wire-identical AOT.

local Codecs = require("@self/Codecs")
local Delta = require("@self/Delta")
local Network = require("@self/Network")
local Parallel = require("@self/Parallel")
local Safety = require("@self/Safety")
local SoA = require("@self/SoA")

export type Limits = Safety.Limits
export type ChannelSettings = Network.ChannelSettings
export type NetOptions = Network.NetOptions
export type CompiledBindings = Network.CompiledBindings
export type EventStats = Network.EventStats
export type SoAOptions = SoA.SoAOptions
export type SoARowOptions = SoA.SoARowOptions
export type DeltaOptions = Delta.DeltaOptions
export type DeltaCodec<T> = Delta.DeltaCodec<T>
export type ActorLike = Parallel.ActorLike
export type ActorPoolSpec = Parallel.ActorPoolSpec
export type ActorPool = Parallel.ActorPool
export type OutboxHandle = Parallel.OutboxHandle
export type WorkerContext = Parallel.WorkerContext
export type AttachWorkerOptions = Parallel.AttachWorkerOptions
export type FrameChannelCodec = Parallel.FrameChannelCodec

export type Connection = {
	Disconnect: () -> (),
}

export type Codec<T> = {
	read _type: T,
	read kind: string,
	read signature: string,
	read fixedSize: number?,
}

export type ServerChannel<T...> = {
	send: (T...) -> (),
	on: (fn: (player: Player, T...) -> ()) -> Connection,
	onAsync: (fn: (player: Player, T...) -> ()) -> Connection,
}

export type ClientChannel<T...> = {
	send: (player: Player, T...) -> (),
	broadcast: (T...) -> (),
	sendList: (players: { Player }, T...) -> (),
	sendExcept: (excluded: Player, T...) -> (),
	on: (fn: (T...) -> ()) -> Connection,
	onAsync: (fn: (T...) -> ()) -> Connection,
}

export type RpcChannel<Req, Res> = {
	call: (request: Req, timeout: number?) -> Res,
	handle: (fn: (player: Player, request: Req) -> Res) -> Connection,
}

export type ServerSpec<T...> = {
	read _kind: "event",
	read _channel: ServerChannel<T...>,
}

export type ClientSpec<T...> = {
	read _kind: "event",
	read _channel: ClientChannel<T...>,
}

export type RpcSpec<Req, Res> = {
	read _kind: "rpc",
	read _channel: RpcChannel<Req, Res>,
}

export type Controller = {
	flush: () -> (),
	sendRaw: (player: Player?, raw: buffer, unreliable: boolean?, parallel: boolean?) -> (),
	broadcastRaw: (raw: buffer, unreliable: boolean?, parallel: boolean?) -> (),
	stats: () -> { [string]: EventStats },
	destroy: () -> (),
}

-- Luau New Solver type functions: extract value types from Codec<T> and map channel specs.
export type function Infer(codec: type): type
	if codec:is("table") then
		local t = codec:readproperty(types.singleton("_type"))
		if t then
			return t
		end
	end
	return types.any
end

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

type function BuildServerSpec(playerTy: type, connTy: type, a1: type, a2: type, a3: type, a4: type, a5: type, a6: type, a7: type, a8: type, a9: type): type
	local payload = {}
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
	if #payload == 1 then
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
	if #payload == 1 then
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
	LIMITS = Safety.LIMITS,
	encode = Codecs.encode :: <C>(codec: C, value: Infer<C>, trusted: boolean?) -> buffer,
	decode = Codecs.decode :: <C>(codec: C, data: buffer, offset: number?) -> (Infer<C>, number),
	decodeSafe = Codecs.decodeSafe :: <C>(codec: C, data: buffer, limits: Limits?, offset: number?) -> (Infer<C>?, string?, number?),
	decodeEach = Codecs.decodeEach :: <C>(codec: C, data: buffer, fn: (number, any) -> (), offset: number?) -> (number, number),
	decodeEachSafe = Codecs.decodeEachSafe :: <C>(codec: C, data: buffer, fn: (number, any) -> (), limits: Limits?, offset: number?) -> (number?, string?, number?),
	bindDelta = Delta.bind,

	-- Primitives
	u8 = Codecs.u8 :: Codec<number>,
	u16 = Codecs.u16 :: Codec<number>,
	u32 = Codecs.u32 :: Codec<number>,
	i8 = Codecs.i8 :: Codec<number>,
	i16 = Codecs.i16 :: Codec<number>,
	i32 = Codecs.i32 :: Codec<number>,
	f16 = Codecs.f16 :: Codec<number>,
	f32 = Codecs.f32 :: Codec<number>,
	f64 = Codecs.f64 :: Codec<number>,
	bool = Codecs.bool :: Codec<boolean>,
	varint = Codecs.varint :: Codec<number>,
	zigzag = Codecs.zigzag :: Codec<number>,
	bits = Codecs.bits :: (width: number) -> Codec<number>,
	range = Codecs.range :: (lo: number, hi: number, step: number?) -> Codec<number>,
	enum = Codecs.enum :: <E>(spec: E) -> Codec<InferEnum<E>>,
	str = Codecs.str :: (maxBytes: number?) -> Codec<string>,
	bytes = Codecs.bytes :: (maxBytes: number?) -> Codec<buffer>,

	-- Roblox & domain compression codecs
	vec2 = Codecs.vec2 :: Codec<Vector2>,
	vec3 = Codecs.vec3 :: Codec<Vector3>,
	vec3f16 = Codecs.vec3f16 :: Codec<Vector3>,
	vec3Q = Codecs.vec3Q :: (step: number, packed: boolean?) -> Codec<Vector3>,
	color3 = Codecs.color3 :: Codec<Color3>,
	rot32 = Codecs.rot32 :: Codec<CFrame>,
	rot48 = Codecs.rot48 :: Codec<CFrame>,
	cframe = Codecs.cframe :: Codec<CFrame>,
	cframeQ = Codecs.cframeQ :: (posCodec: Codec<Vector3>, rotCodec: Codec<CFrame>?) -> Codec<CFrame>,

	-- Compositional combinators & high-level compression
	opt = Codecs.opt :: <C>(inner: C) -> Codec<Infer<C>?>,
	tagged = Codecs.tagged :: (variants: { [string]: any }, tagKey: string?) -> Codec<any>,
	struct = Codecs.struct :: <F>(fields: F) -> Codec<InferStruct<F>>,
	array = Codecs.array :: <C>(elem: C, maxCount: number?) -> Codec<{ Infer<C> }>,
	fixedArray = Codecs.fixedArray :: <C>(elem: C, count: number) -> Codec<{ Infer<C> }>,
	map = Codecs.map :: <K, V>(keyCodec: K, valCodec: V, maxEntries: number?) -> Codec<{ [Infer<K>]: Infer<V> }>,
	keyedArray = Codecs.keyedArray :: <C>(keyField: string, elem: C, maxCount: number?) -> Codec<{ Infer<C> }>,
	soa = SoA.soa :: <C>(structCodec: C, opts: SoARowOptions?) -> Codec<{ Infer<C> }>,
	soaColumns = SoA.soaColumns :: <C>(structCodec: C, opts: SoARowOptions?) -> Codec<InferSoAColumns<C>>,
	delta = Delta.delta :: <C>(codec: C, opts: DeltaOptions?) -> DeltaCodec<Infer<C>>,

	-- Networking & optional Parallel Luau (Actors / SharedTable)
	toServer = toServer,
	toClient = toClient,
	rpc = rpc,
	net = net,
	frameCodec = Parallel.frameCodec,
	createOutbox = Parallel.createOutbox,
	createPool = Parallel.createPool,
	attachWorker = Parallel.attachWorker,
}

return table.freeze(Ion)
