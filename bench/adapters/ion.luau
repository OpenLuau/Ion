--!strict
--!optimize 2

-- Ion v0.2 (Zero-Codegen Pure-Luau Runtime) adapter.
-- Zero build step, bit-header hoisted structs, auto-bitpacked bool arrays, SoA, and CoW Delta.

local Ion = require("../../src")
local Types = require("./types")
local harness = require("../harness")

local Entity = Ion.struct({
	id = Ion.u8,
	x = Ion.u8,
	y = Ion.u8,
	z = Ion.u8,
	orientation = Ion.u8,
	animation = Ion.u8,
})

local Mixed = Ion.struct({
	id = Ion.u8,
	health = Ion.u8,
	position = Ion.vec3,
	velocity = Ion.vec3,
	name = Ion.str(65535),
	isRunning = Ion.bool,
	animation = Ion.u8,
	team = Ion.u8,
})

local SnapshotEntity = Ion.struct({
	id = Ion.u16,
	px = Ion.f32,
	py = Ion.f32,
	pz = Ion.f32,
	qx = Ion.i16,
	qy = Ion.i16,
	qz = Ion.i16,
	vx = Ion.f16,
	vy = Ion.f16,
	vz = Ion.f16,
	hp = Ion.u8,
	grounded = Ion.bool,
	sprinting = Ion.bool,
	blocking = Ion.bool,
	stunned = Ion.bool,
	inCombat = Ion.bool,
	visible = Ion.bool,
	targetId = Ion.opt(Ion.u16),
	action = Ion.enum({ Idle = true, Move = true, Attack = true, Cast = true }),
})

local MtuEntity = Ion.struct({
	id = Ion.u16,
	px = Ion.i16,
	py = Ion.i16,
	pz = Ion.i16,
	vx = Ion.i8,
	vy = Ion.i8,
	vz = Ion.i8,
	hp = Ion.u8,
	grounded = Ion.bool,
	sprinting = Ion.bool,
	blocking = Ion.bool,
	visible = Ion.bool,
	action = Ion.enum({ Idle = true, Move = true, Attack = true, Cast = true }),
})

local EntitiesFrame = Ion.array(Entity, 1000)
local EntitiesBurst = Ion.array(Entity, 65535)
local Booleans = Ion.array(Ion.bool, 65535)
local Strings = Ion.array(Ion.str(65535), 65535)
local Vectors = Ion.array(Ion.vec3, 65535)

local SnapshotArr = Ion.array(SnapshotEntity, 1000)
local SnapshotSoA = Ion.soa(SnapshotEntity, { max = 1000, delta = { "id" } })
local SnapshotSoACols = Ion.soaColumns(SnapshotEntity, { max = 1000, delta = { "id" } })
local SnapshotDelta = Ion.delta(Ion.keyedArray("id", SnapshotEntity, 1000))
local MtuArr = Ion.array(MtuEntity, 255)
local MtuSoA = Ion.soa(MtuEntity, { max = 255, delta = { "id" } })

local SNAP_KEYS = {
	"id",
	"px",
	"py",
	"pz",
	"qx",
	"qy",
	"qz",
	"vx",
	"vy",
	"vz",
	"hp",
	"grounded",
	"sprinting",
	"blocking",
	"stunned",
	"inCombat",
	"visible",
	"targetId",
	"action",
}

local function snapRowsToCols(rows: { any }): { [string]: { any } }
	local n = #rows
	local cols: { [string]: { any } } = {}
	for _, k in SNAP_KEYS do
		local arr = table.create(n)
		for i = 1, n do
			arr[i] = rows[i][k]
		end
		cols[k] = arr
	end
	return cols
end

local function snapColsToRows(cols: { [string]: { any } }): { any }
	local ids = cols.id
	local n = if ids ~= nil then #ids else 0
	local rows = table.create(n)
	for i = 1, n do
		local r: { [string]: any } = {}
		for _, k in SNAP_KEYS do
			r[k] = cols[k][i]
		end
		rows[i] = r
	end
	return rows
end

-- Upstream suite codecs (Track C)
local BBUnit = Ion.struct({
	id = Ion.u16,
	x = Ion.f32,
	y = Ion.f32,
	z = Ion.f32,
	health = Ion.u8,
	moving = Ion.bool,
	crouched = Ion.bool,
})
local BBInput = Ion.struct({ move = Ion.u8, turn = Ion.i16, jump = Ion.bool, sprint = Ion.bool })
local BBWorld = Ion.array(BBUnit, 255)
local RelayTiny = Ion.struct({ sequence = Ion.u32, enabled = Ion.bool })
local RelayState = Ion.struct({ sequence = Ion.u32, entityId = Ion.u16, position = Ion.vec3, yaw = Ion.f32, health = Ion.u8 })
local VNetSmall = Ion.struct({ id = Ion.u32, flag = Ion.bool, code = Ion.str(65535) })
local VNetMedium = Ion.struct({
	id = Ion.u32,
	position = Ion.vec3,
	look = Ion.vec3,
	stats = Ion.struct({ hp = Ion.u16, mana = Ion.u16, speed = Ion.u8 }),
	tags = Ion.array(Ion.str(65535), 255),
})
local VNetLarge = Ion.struct({
	id = Ion.u32,
	position = Ion.vec3,
	look = Ion.vec3,
	samples = Ion.array(Ion.u32, 255),
	text = Ion.str(65535),
	nested = Ion.struct({
		a = Ion.array(Ion.u32, 255),
		b = Ion.array(Ion.u32, 255),
		c = Ion.struct({ ok = Ion.bool, label = Ion.str(65535) }),
	}),
})
local VNetFrameEntity = Ion.struct({ active = Ion.bool, health = Ion.u16, id = Ion.u32, position = Ion.vec3, velocity = Ion.vec3 })
local NetRayCar = Ion.struct({ brand = Ion.str(65535), carName = Ion.str(65535), carId = Ion.u16, available = Ion.bool, dealers = Ion.u8, price = Ion.f64 })
local NetRayState = Ion.struct({ a = Ion.u32, b = Ion.u32, c = Ion.u32 })
local CourierMove = Ion.struct({ dir = Ion.vec3, sprint = Ion.bool, seq = Ion.u16 })
local CourierUnit = Ion.struct({
	id = Ion.u16,
	at = Ion.vec3,
	facing = Ion.vec3,
	team = Ion.u8,
	vitals = Ion.struct({ health = Ion.u16, shield = Ion.u16, stamina = Ion.f32 }),
	stance = Ion.u8,
})
local CourierHits = Ion.array(Ion.struct({ target = Ion.u16, amount = Ion.u16, kind = Ion.u8, critical = Ion.bool, at = Ion.vec3 }), 255)
local CourierItem = Ion.struct({
	id = Ion.u16,
	kind = Ion.u8,
	rarity = Ion.u8,
	count = Ion.u16,
	durability = Ion.opt(Ion.f32),
})
local CourierSlot = Ion.struct({ index = Ion.u8, item = Ion.opt(CourierItem) })
local CourierQuest = Ion.struct({ id = Ion.u16, step = Ion.u8, progress = Ion.array(Ion.u16, 255), done = Ion.bool })
local CourierTokens = Ion.map(Ion.str(65535), Ion.u32, 255)
local CourierAbility = Ion.tagged({
	Dash = Ion.struct({ direction = Ion.vec3 }),
	Blink = Ion.struct({ to = Ion.vec3 }),
	Shield = Ion.struct({ seconds = Ion.f32 }),
	Heal = Ion.struct({ target = Ion.u16, amount = Ion.u16 }),
	Summon = Ion.struct({ creature = Ion.u8, at = Ion.vec3, count = Ion.u8 }),
}, "Kind")
local LyncMotion = Ion.struct({ id = Ion.u16, x = Ion.f32, y = Ion.f32, z = Ion.f32, vx = Ion.f32, vy = Ion.f32, vz = Ion.f32, yaw = Ion.f32, grounded = Ion.bool })

local function buildPair(direction: Types.Direction, playerCount: number?, compiled: any?, suite: string?): Types.Pair
	local env = harness.createMockEnv(playerCount)
	local upload = direction == "upload"
	local decl: any = if upload then Ion.toServer else Ion.toClient
	local schema: { [string]: any }
	if suite == "many128" then
		schema = {}
		for i = 1, 128 do
			schema[string.format("Many%03d", i)] = decl(Ion.u8)
		end
	else
		schema = {
			SingleU8 = decl(Ion.u8),
			Mixed = decl(Mixed),
			EntitiesFrame = decl(EntitiesFrame),
			EntitiesBurst = decl(EntitiesBurst),
			Booleans = decl(Booleans),
			Strings = decl(Strings),
			Vectors = decl(Vectors),
			Lookup = Ion.rpc(Ion.u16, Ion.bool),
			BBUnit = decl(BBUnit),
			BBInput = decl(BBInput, { unreliable = true }),
			BBWorld = decl(BBWorld, { unreliable = true }),
			BBSelf = decl(BBUnit, { unreliable = true }),
			RelayTiny = decl(RelayTiny),
			RelayState = decl(RelayState),
			VNetTiny = decl(Ion.u32),
			VNetSmall = decl(VNetSmall),
			VNetMedium = decl(VNetMedium),
			VNetLarge = decl(VNetLarge),
			VNetFrameEntity = decl(VNetFrameEntity),
			NetRayCar = decl(NetRayCar),
			NetRayState = decl(NetRayState),
			CourierMove = decl(CourierMove, { unreliable = true }),
			CourierUnit = decl(CourierUnit),
			CourierHits = decl(CourierHits),
			CourierSlot = decl(CourierSlot),
			CourierQuest = decl(CourierQuest),
			CourierTokens = decl(CourierTokens),
			CourierAbility = decl(CourierAbility),
			LyncEmpty = decl(),
			LyncMotion = decl(LyncMotion),
		}
	end

	local serverRecv: any = nil
	local clientRecv: any = nil
	local packets: { { playerIdx: number, data: buffer, lossy: boolean, fromServer: boolean } } = {}
	local rawPackets: { buffer } = {}
	local playerToIdx: { [any]: number } = {}
	local activePeers: { [any]: boolean } = {}
	for i, p in env.players do
		playerToIdx[p] = i
		activePeers[p] = true
	end

	local function makeTransport(isServer: boolean)
		return function(_name: string, _sig: string, _timeout: number, receive: any)
			if isServer then
				serverRecv = receive
			else
				clientRecv = receive
			end
			return {
				server = isServer,
				activePeers = if isServer then activePeers else nil,
				players = function()
					return env.players
				end,
				isPlayer = function(p: any)
					return playerToIdx[p] ~= nil
				end,
				send = function(player: any, data: buffer, lossy: boolean)
					table.insert(rawPackets, data)
					if isServer and player == nil then
						for i = 1, #env.players do
							table.insert(packets, { playerIdx = i, data = data, lossy = lossy, fromServer = true })
						end
					else
						local idx = if player ~= nil then (playerToIdx[player] or 1) else 1
						table.insert(packets, { playerIdx = idx, data = data, lossy = lossy, fromServer = isServer })
					end
				end,
				dispatch = env.task.spawn,
				onLeave = function() end,
				close = function() end,
			}
		end
	end

	local netOpts = if compiled ~= nil then { compiled = compiled } else nil
	local serverNet: any = Ion.net("BenchV2", schema, netOpts, makeTransport(true))
	local clientNet: any = Ion.net("BenchV2", schema, netOpts, makeTransport(false))
	local senderNet = if upload then clientNet else serverNet
	local receiverNet = if upload then serverNet else clientNet

	local function deliverPending(): (number, number)
		local totalBytes = 0
		local n = #packets
		local i = 1
		while i <= #packets do
			local pkt = packets[i]
			i += 1
			totalBytes += buffer.len(pkt.data)
			if pkt.fromServer then
				if clientRecv then
					clientRecv(nil, pkt.data, pkt.lossy)
				end
			else
				if serverRecv then
					serverRecv(env.players[pkt.playerIdx], pkt.data, pkt.lossy)
				end
			end
		end
		table.clear(packets)
		return n, totalBytes
	end

	return {
		send = function(event: string, value: any, playerIndex: number?)
			if upload then
				senderNet[event].send(value)
			else
				senderNet[event].send(env.players[playerIndex or 1], value)
			end
		end,
		sendMany = function(event: string, values: { any }, playerIndex: number?)
			if upload then
				senderNet[event].sendMany(values)
			else
				senderNet[event].sendMany(env.players[playerIndex or 1], values)
			end
		end,
		broadcast = if not upload
			then function(event: string, value: any)
				senderNet[event].broadcast(value)
			end
			else nil,
		on = function(event: string, fn: (any, number?) -> ()): () -> ()
			local conn: any
			if upload then
				conn = receiverNet[event].on(function(p: any, v: any)
					fn(v, playerToIdx[p] or 1)
				end)
			else
				conn = receiverNet[event].on(function(v: any)
					fn(v, 1)
				end)
			end
			return function()
				conn.Disconnect()
			end
		end,
		onBatch = function(event: string, fn: ({ any }, number?) -> ()): () -> ()
			local conn: any
			if upload then
				conn = receiverNet[event].onBatch(function(p: any, items: { any })
					fn(items, playerToIdx[p] or 1)
				end)
			else
				conn = receiverNet[event].onBatch(function(items: { any })
					fn(items, 1)
				end)
			end
			return function()
				conn.Disconnect()
			end
		end,
		flush = function()
			table.clear(rawPackets)
			senderNet.flush()
		end,
		deliver = deliverPending,
		deliverRaw = function(data: buffer)
			if serverRecv then
				serverRecv(env.players[1], data, false)
			end
		end,
		lastPackets = function(): { buffer }
			return rawPackets
		end,
		rpcHandle = function(fn: (number, number?) -> boolean)
			local conn = serverNet.Lookup.handle(function(p: any, req: number)
				return fn(req, playerToIdx[p] or 1)
			end)
			return function()
				conn.Disconnect()
			end
		end,
		rpcCall = function(req: number): boolean
			table.clear(packets)
			table.clear(rawPackets)
			local res: boolean = false
			local co = coroutine.create(function()
				res = clientNet.Lookup.call(req, 0)
			end)
			local ok, err = coroutine.resume(co)
			if not ok then
				error(err, 0)
			end
			deliverPending()
			return res
		end,
		destroy = function()
			serverNet.destroy()
			clientNet.destroy()
			env.destroy()
		end,
	}
end

local function buildParetoNet(codec: any, unreliable: boolean, compiled: any?)
	local env = harness.createMockEnv(1)
	local schema = {
		Payload = if unreliable then Ion.toClient(codec, { unreliable = true }) else Ion.toClient(codec),
		Delta = Ion.toClient(Ion.bytes(65535)),
	}
	local clientRecv: any = nil
	local rawPackets: { buffer } = {}
	local playerToIdx: { [any]: number } = { [env.players[1]] = 1 }
	local activePeers: { [any]: boolean } = { [env.players[1]] = true }
	local function makeTransport(isServer: boolean)
		return function(_name: string, _sig: string, _timeout: number, receive: any)
			if not isServer then
				clientRecv = receive
			end
			return {
				server = isServer,
				activePeers = if isServer then activePeers else nil,
				players = function()
					return env.players
				end,
				isPlayer = function(p: any)
					return playerToIdx[p] ~= nil
				end,
				send = function(_player: any, data: buffer, _lossy: boolean)
					rawPackets[1] = data
				end,
				dispatch = env.task.spawn,
				onLeave = function() end,
				close = function() end,
			}
		end
	end
	local netOpts = if compiled ~= nil then { compiled = compiled } else nil
	local serverNet: any = Ion.net("TrackB", schema, netOpts, makeTransport(true))
	local clientNet: any = Ion.net("TrackB", schema, netOpts, makeTransport(false))
	local decoded: any = nil
	local decodedDelta: any = nil
	local viewSum = 0
	local payloadConn = clientNet.Payload.on(function(v: any)
		decoded = v
	end)
	clientNet.Delta.on(function(v: any)
		decodedDelta = v
	end)
	local viewActive = false
	local viewConn: any = nil
	local function setViewMode(on: boolean)
		if on == viewActive then
			return
		end
		viewActive = on
		if on then
			payloadConn.Disconnect()
			viewConn = clientNet.Payload.onView(function(_i: number, row: any)
				viewSum += row.id + row.hp
			end)
		else
			if viewConn ~= nil then
				viewConn.Disconnect()
				viewConn = nil
			end
			payloadConn = clientNet.Payload.on(function(v: any)
				decoded = v
			end)
		end
	end
	return {
		encode = function(input: any): buffer
			rawPackets[1] = nil :: any
			serverNet.Payload.send(env.players[1], input)
			serverNet.flush()
			return rawPackets[1]
		end,
		decode = function(b: buffer): any
			setViewMode(false)
			decoded = nil
			clientRecv(nil, b, unreliable)
			return decoded
		end,
		decodeView = function(b: buffer): number
			setViewMode(true)
			viewSum = 0
			clientRecv(nil, b, unreliable)
			return viewSum
		end,
		encodeDeltaBuf = function(deltaBuf: buffer): buffer
			rawPackets[1] = nil :: any
			serverNet.Delta.send(env.players[1], deltaBuf)
			serverNet.flush()
			return rawPackets[1]
		end,
		decodeDeltaBuf = function(b: buffer): buffer
			decodedDelta = nil
			clientRecv(nil, b, false)
			return decodedDelta
		end,
		destroy = function()
			serverNet.destroy()
			clientNet.destroy()
			env.destroy()
		end,
	}
end

local adapter: Types.Adapter = {
	manifest = {
		name = "ion",
		version = "0.2.0-runtime",
		trackA = true,
		trackB = true,
		compiled = false,
		validation = "server-inbound-atomic",
		ownership = "independent",
		capabilities = {
			unreliable = true,
			rpc = true,
			broadcast = true,
			soa = true,
			delta = true,
			quantized = true,
			maxFrameBytes = 65536,
		},
	},
	createPair = function(direction: Types.Direction, playerCount: number?, suite: string?)
		return buildPair(direction, playerCount, nil, suite)
	end,
	paretoVariants = {
		{
			id = "ion_v02_compact",
			label = "Ion v0.2 (bit-hoisted)",
			setup = function(workload: string)
				if workload == "entity_snapshot_100" then
					local net = buildParetoNet(SnapshotArr, false, nil)
					return {
						encode = net.encode,
						decode = net.decode,
						encodeDelta = function(base: any, cur: any): buffer
							return net.encodeDeltaBuf(SnapshotDelta:encode(base, cur))
						end,
						decodeDelta = function(base: any, b: buffer): any
							local val, err = SnapshotDelta:decodeSafe(base, net.decodeDeltaBuf(b))
							if err ~= nil then
								error(err, 0)
							end
							return val
						end,
						destroy = net.destroy,
					}
				elseif workload == "mtu_900_unreliable" then
					-- Framed Ion.net unreliable packet: 1B channel id + 1B count + 69 * 13B = 899B <= 900B
					local net = buildParetoNet(MtuArr, true, nil)
					return {
						encode = net.encode,
						decode = net.decode,
						meta = { entitiesIn900B = 69 },
						destroy = net.destroy,
					}
				end
				return nil
			end,
		},
		{
			id = "ion_v02_soa",
			label = "Ion v0.2 (SoA+deltaID)",
			setup = function(workload: string)
				if workload == "entity_snapshot_100" then
					local net = buildParetoNet(SnapshotSoA, false, nil)
					return {
						encode = net.encode,
						decode = net.decode,
						encodeDelta = function(base: any, cur: any): buffer
							return net.encodeDeltaBuf(SnapshotDelta:encode(base, cur))
						end,
						decodeDelta = function(base: any, b: buffer): any
							local val, err = SnapshotDelta:decodeSafe(base, net.decodeDeltaBuf(b))
							if err ~= nil then
								error(err, 0)
							end
							return val
						end,
						destroy = net.destroy,
					}
				elseif workload == "mtu_900_unreliable" then
					-- Framed Ion.net unreliable packet + Delta-ID + bitpacked bool/enum columns -> 76 entities in <= 900B
					local net = buildParetoNet(MtuSoA, true, nil)
					return {
						encode = net.encode,
						decode = net.decode,
						meta = { entitiesIn900B = 76 },
						destroy = net.destroy,
					}
				end
				return nil
			end,
		},
	},
} -- Share buildPair & buildParetoNet helpers with ion_compiled adapter cleanly via module export
(adapter :: any)._buildPair = buildPair;
(adapter :: any)._buildParetoNet = buildParetoNet;
(adapter :: any)._codecs = {
	Ion = Ion,
	SnapshotArr = SnapshotArr,
	SnapshotSoA = SnapshotSoA,
	SnapshotSoACols = SnapshotSoACols,
	MtuArr = MtuArr,
	MtuSoA = MtuSoA,
	SnapshotDelta = SnapshotDelta,
	snapRowsToCols = snapRowsToCols,
	snapColsToRows = snapColsToRows,
}

return adapter
