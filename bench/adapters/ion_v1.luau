--!strict
--!optimize 2

-- Ion v0.1 baseline adapter.
-- Track A uses honest matched-semantics settings: compiled + batch + sync, shareRepeats = FALSE.
-- Track B uses v0.1's best built-in compact codecs (bitflags, enum, f16, shortArray).

local Types = require("./types")
local harness = require("../harness")

local factories = require("../.cache/libs/ion_v1")

local function customTypeof(v: any): string
	if type(v) == "vector" then
		return "Vector3"
	end
	return typeof(v)
end

local EMPTY_OBJ = table.freeze({})

local function createPair(direction: Types.Direction, playerCount: number?, suite: string?): Types.Pair
	local env = harness.createMockEnv(playerCount)
	local upload = direction == "upload"
	local Serializer = factories.Serializer(nil, nil, env.task, nil, nil, nil, env.Vector3, env.CFrame, nil, env.Enum, customTypeof)
	local Network = factories.Network(nil, nil, env.task, nil, nil, nil, env.Vector3, env.CFrame, nil, env.Enum, customTypeof)
	local schema = factories.Schema(nil, nil, nil, nil, nil, nil, env.Vector3, nil, nil, nil, customTypeof)(Serializer)
	local compiled = factories.Compiled(nil, nil, nil, nil, nil, nil, env.Vector3, nil, nil, nil, customTypeof)

	local dir = if upload then "clientToServer" else "serverToClient"
	local events: { [string]: any }
	if suite == "many128" then
		events = {}
		for i = 1, 128 do
			events[string.format("Many%03d", i)] = Network.event(i, schema.SingleU8, { direction = dir })
		end
	else
		events = {
			SingleU8 = Network.event(1, schema.SingleU8, { direction = dir }),
			Mixed = Network.event(2, schema.Mixed, { direction = dir }),
			EntitiesFrame = Network.event(3, schema.EntitiesFrame, { direction = dir }),
			EntitiesBurst = Network.event(4, schema.EntitiesBurst, { direction = dir }),
			Booleans = Network.event(5, schema.Booleans, { direction = dir }),
			Strings = Network.event(6, schema.Strings, { direction = dir }),
			Vectors = Network.event(7, schema.Vectors, { direction = dir }),
			Lookup = Network.query(8, schema.LookupReq, schema.LookupRes),
			BBUnit = Network.event(9, schema.BBUnit, { direction = dir }),
			BBInput = Network.event(10, schema.BBInput, { direction = dir, unreliable = true }),
			BBWorld = Network.event(11, schema.BBWorld, { direction = dir, unreliable = true }),
			BBSelf = Network.event(12, schema.BBSelf, { direction = dir, unreliable = true }),
			RelayTiny = Network.event(13, schema.RelayTiny, { direction = dir }),
			RelayState = Network.event(14, schema.RelayState, { direction = dir }),
			VNetTiny = Network.event(15, schema.VNetTiny, { direction = dir }),
			VNetSmall = Network.event(16, schema.VNetSmall, { direction = dir }),
			VNetMedium = Network.event(17, schema.VNetMedium, { direction = dir }),
			VNetLarge = Network.event(18, schema.VNetLarge, { direction = dir }),
			VNetFrameEntity = Network.event(19, schema.VNetFrameEntity, { direction = dir }),
			NetRayCar = Network.event(20, schema.NetRayCar, { direction = dir }),
			NetRayState = Network.event(21, schema.NetRayState, { direction = dir }),
			CourierMove = Network.event(22, schema.CourierMove, { direction = dir, unreliable = true }),
			CourierUnit = Network.event(23, schema.CourierUnit, { direction = dir }),
			CourierHits = Network.event(24, schema.CourierHits, { direction = dir }),
			CourierSlot = Network.event(25, schema.CourierSlot, { direction = dir }),
			CourierQuest = Network.event(26, schema.CourierQuest, { direction = dir }),
			CourierTokens = Network.event(27, schema.CourierTokens, { direction = dir }),
			CourierAbility = Network.event(28, schema.CourierAbility, { direction = dir }),
			LyncEmpty = Network.event(29, schema.LyncEmpty, { direction = dir }),
			LyncMotion = Network.event(30, schema.LyncMotion, { direction = dir }),
		}
	end

	-- Honest matched-semantics Track A configuration: shareRepeats = false!
	local options = {
		batch = true,
		sync = true,
		shareRepeats = false,
		compiled = compiled,
	}

	local serverReceive: ((any, any, boolean) -> ())? = nil
	local clientReceive: ((any, any, boolean) -> ())? = nil
	local packets: { { playerIdx: number, data: buffer, lossy: boolean, isServerSend: boolean } } = {}
	local rawPackets: { buffer } = {}
	local playerToIdx: { [any]: number } = {}
	for i, p in env.players do
		playerToIdx[p] = i
	end

	local function makeTransport(isServer: boolean)
		return function(_name: string, _sig: string, _timeout: number, receive: (any, any, boolean) -> ())
			if isServer then
				serverReceive = receive
			else
				clientReceive = receive
			end
			return {
				server = isServer,
				broadcastAtFlush = isServer,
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
							table.insert(packets, { playerIdx = i, data = data, lossy = lossy, isServerSend = true })
						end
					else
						local idx = if player ~= nil then (playerToIdx[player] or 1) else 1
						table.insert(packets, { playerIdx = idx, data = data, lossy = lossy, isServerSend = isServer })
					end
				end,
				close = function() end,
				dispatch = env.task.spawn,
			}
		end
	end

	local serverNet = Network.create("Bench", events, options, makeTransport(true))
	local clientNet = Network.create("Bench", events, options, makeTransport(false))
	local senderNet = if upload then clientNet else serverNet
	local receiverNet = if upload then serverNet else clientNet

	local senderFns: { [string]: (any) -> () } = {}
	if upload then
		for name in events do
			if name ~= "Lookup" then
				senderFns[name] = senderNet[name]:Sender()
			end
		end
	end

	local function deliverPending(): (number, number)
		local totalBytes = 0
		local n = #packets
		local i = 1
		while i <= #packets do
			local pkt = packets[i]
			totalBytes += buffer.len(pkt.data)
			if pkt.isServerSend then
				if clientReceive then
					clientReceive(nil, pkt.data, pkt.lossy)
				end
			else
				if serverReceive then
					serverReceive(env.players[pkt.playerIdx], pkt.data, pkt.lossy)
				end
			end
			i += 1
		end
		table.clear(packets)
		return n, totalBytes
	end

	return {
		send = function(event: string, value: any, playerIndex: number?)
			local v = if event == "LyncEmpty" and value == nil then EMPTY_OBJ else value
			if upload then
				senderFns[event](v)
			else
				senderNet[event]:FireClient(env.players[playerIndex or 1], v)
			end
		end,
		broadcast = if not upload
			then function(event: string, value: any)
				local v = if event == "LyncEmpty" and value == nil then EMPTY_OBJ else value
				senderNet[event]:FireAll(v)
			end
			else nil,
		on = function(event: string, fn: (any, number?) -> ()): () -> ()
			local conn: any
			if upload then
				conn = receiverNet[event]:OnServer(function(p: any, v: any)
					fn(if event == "LyncEmpty" then nil else v, playerToIdx[p] or 1)
				end)
			else
				conn = receiverNet[event]:OnClient(function(v: any)
					fn(if event == "LyncEmpty" then nil else v, 1)
				end)
			end
			return function()
				conn:Disconnect()
			end
		end,
		flush = function()
			table.clear(rawPackets)
			senderNet:Flush()
		end,
		deliver = deliverPending,
		deliverRaw = function(data: buffer)
			if serverReceive then
				pcall(serverReceive, env.players[1], data, false)
			end
		end,
		lastPackets = function(): { buffer }
			return rawPackets
		end,
		rpcHandle = function(fn: (number, number?) -> boolean)
			local conn = serverNet.Lookup:OnInvoke(function(p: any, req: number)
				return fn(req, playerToIdx[p] or 1)
			end)
			return function()
				conn:Disconnect()
			end
		end,
		rpcCall = function(req: number): boolean
			table.clear(packets)
			table.clear(rawPackets)
			local res: boolean = false
			local co = coroutine.create(function()
				res = clientNet.Lookup:Invoke(req, 5)
			end)
			local ok, err = coroutine.resume(co)
			if not ok then
				error(err, 0)
			end
			-- Queries send immediately (and deliverPending pumps both request and server reply)
			clientNet:Flush()
			deliverPending()
			serverNet:Flush()
			deliverPending()
			return res
		end,
		destroy = function()
			serverNet:Destroy()
			clientNet:Destroy()
			env.destroy()
		end,
	}
end

-- Helper to pack/unpack flat bools <-> v0.1 bitflags table for Track B Snapshot / MTU.
local function toV1Snapshot(entities: { any }): { any }
	local out = table.create(#entities)
	for i, e in entities do
		out[i] = {
			id = e.id,
			px = e.px,
			py = e.py,
			pz = e.pz,
			qx = e.qx,
			qy = e.qy,
			qz = e.qz,
			vx = e.vx,
			vy = e.vy,
			vz = e.vz,
			hp = e.hp,
			flags = {
				grounded = e.grounded,
				sprinting = e.sprinting,
				blocking = e.blocking,
				stunned = e.stunned,
				inCombat = e.inCombat,
				visible = e.visible,
			},
			targetId = e.targetId,
			action = e.action,
		}
	end
	return out
end

local function fromV1Snapshot(rows: { any }): { any }
	local out = table.create(#rows)
	for i, r in rows do
		local f = r.flags
		out[i] = {
			id = r.id,
			px = r.px,
			py = r.py,
			pz = r.pz,
			qx = r.qx,
			qy = r.qy,
			qz = r.qz,
			vx = r.vx,
			vy = r.vy,
			vz = r.vz,
			hp = r.hp,
			grounded = f.grounded == true,
			sprinting = f.sprinting == true,
			blocking = f.blocking == true,
			stunned = f.stunned == true,
			inCombat = f.inCombat == true,
			visible = f.visible == true,
			targetId = r.targetId,
			action = r.action,
		}
	end
	return out
end

local function toV1Mtu(entities: { any }): { any }
	local out = table.create(#entities)
	for i, e in entities do
		out[i] = {
			id = e.id,
			px = e.px,
			py = e.py,
			pz = e.pz,
			vx = e.vx,
			vy = e.vy,
			vz = e.vz,
			hp = e.hp,
			flags = {
				grounded = e.grounded,
				sprinting = e.sprinting,
				blocking = e.blocking,
				visible = e.visible,
			},
			action = e.action,
		}
	end
	return out
end

local function fromV1Mtu(rows: { any }): { any }
	local out = table.create(#rows)
	for i, r in rows do
		local f = r.flags
		out[i] = {
			id = r.id,
			px = r.px,
			py = r.py,
			pz = r.pz,
			vx = r.vx,
			vy = r.vy,
			vz = r.vz,
			hp = r.hp,
			grounded = f.grounded == true,
			sprinting = f.sprinting == true,
			blocking = f.blocking == true,
			visible = f.visible == true,
			action = r.action,
		}
	end
	return out
end

local adapter: Types.Adapter = {
	manifest = {
		name = "ion_v1",
		version = "0.1.0",
		trackA = true,
		trackB = true,
		compiled = true,
		validation = "checked",
		ownership = "independent",
		capabilities = {
			unreliable = true,
			rpc = true,
			broadcast = true,
			soa = false,
			delta = false,
			quantized = true,
			maxFrameBytes = 65536,
		},
	},
	createPair = createPair,
	paretoVariants = {
		{
			id = "ion_v1_compact",
			label = "Ion v0.1 (bitflags+f16)",
			setup = function(workload: string)
				local Serializer = factories.Serializer(nil, nil, nil, nil, nil, nil, harness.Vector3, nil, nil, nil, customTypeof)
				local schema = factories.Schema(nil, nil, nil, nil, nil, nil, harness.Vector3, nil, nil, nil, customTypeof)(Serializer)
				local compiled = factories.Compiled(nil, nil, nil, nil, nil, nil, harness.Vector3, nil, nil, nil, customTypeof)
				if workload == "entity_snapshot_100" then
					local codec = Serializer.bind(schema.Snapshot, compiled)
					return {
						prepare = toV1Snapshot,
						normalizeDecoded = fromV1Snapshot,
						encode = function(input: any): buffer
							return Serializer.encode(codec, input)
						end,
						decode = function(b: buffer): any
							return Serializer.decode(codec, b)
						end,
					}
				elseif workload == "mtu_900_unreliable" then
					local codec = Serializer.bind(schema.MtuBatch, compiled)
					-- Ion v0.1 MtuEntity = u16(2)+3*i16(6)+3*i8(3)+u8(1)+bitflags(1)+enum(1) = 14B; 1 + 64*14 = 897B
					return {
						prepare = toV1Mtu,
						normalizeDecoded = fromV1Mtu,
						encode = function(input: any): buffer
							return Serializer.encode(codec, input)
						end,
						decode = function(b: buffer): any
							return Serializer.decode(codec, b)
						end,
						meta = { entitiesIn900B = 64 },
					}
				end
				return nil
			end,
		},
	},
}

return adapter
