--!strict
--!optimize 2

-- Suphi's Packet 1.0.0 adapter.

local Types = require("./types")
local harness = require("../harness")
local workloads = require("../suites/workloads")

local factories = require("../.cache/libs/packet")

local ACTION_LIST = workloads.ACTION_LIST
local ACTION_TO_ID = workloads.ACTION_TO_ID

local function customTypeof(v: any): string
	if type(v) == "vector" then
		return "Vector3"
	end
	return typeof(v)
end

local function loadPacket(game: any, env: any)
	local root: any = {
		WaitForChild = function(self: any, name: string)
			if self[name] ~= nil then
				return self[name]
			end
			if string.find(string.lower(name), "unreliable", 1, true) then
				return env.getUnreliable()
			end
			return env.getReliable()
		end,
		FindFirstChild = function(self: any, name: string)
			return self[name]
		end,
	}
	for key, factory in factories do
		if key == "." then
			root.factory = factory
		else
			local node = root
			for part in string.gmatch(key, "[^/]+") do
				if not node[part] then
					node[part] = { Parent = node }
				end
				node = node[part]
			end
			node.factory = factory
		end
	end
	local function load(node: any): any
		if not node.loaded then
			node.loaded = true
			node.value = node.factory(game, env.Instance, env.task, node, load, {}, env.Vector3, env.CFrame, nil, env.Enum, customTypeof)
		end
		return node.value
	end
	return load(root)
end

local function defineChannels(P: any, suite: string?)
	if suite == "many128" then
		local ch: { [string]: any } = {}
		for i = 1, 128 do
			local name = string.format("Many%03d", i)
			ch[name] = P.new(name, P.NumberU8)
		end
		return ch
	end
	local entity = {
		id = P.NumberU8,
		x = P.NumberU8,
		y = P.NumberU8,
		z = P.NumberU8,
		orientation = P.NumberU8,
		animation = P.NumberU8,
	}
	local snapshotEntity = {
		id = P.NumberU16,
		px = P.NumberF32,
		py = P.NumberF32,
		pz = P.NumberF32,
		qx = P.NumberS16,
		qy = P.NumberS16,
		qz = P.NumberS16,
		vx = P.NumberF32,
		vy = P.NumberF32,
		vz = P.NumberF32,
		hp = P.NumberU8,
		grounded = P.Boolean8,
		sprinting = P.Boolean8,
		blocking = P.Boolean8,
		stunned = P.Boolean8,
		inCombat = P.Boolean8,
		visible = P.Boolean8,
		targetId = P.NumberU16, -- Packet doesn't support nil struct field directly; use 0 sentinel in Track B
		action = P.NumberU8,
	}
	local mtuEntity = {
		id = P.NumberU16,
		px = P.NumberS16,
		py = P.NumberS16,
		pz = P.NumberS16,
		vx = P.NumberS8,
		vy = P.NumberS8,
		vz = P.NumberS8,
		hp = P.NumberU8,
		grounded = P.Boolean8,
		sprinting = P.Boolean8,
		blocking = P.Boolean8,
		visible = P.Boolean8,
		action = P.NumberU8,
	}
	local bbUnit = {
		id = P.NumberU16,
		x = P.NumberF32,
		y = P.NumberF32,
		z = P.NumberF32,
		health = P.NumberU8,
		moving = P.Boolean8,
		crouched = P.Boolean8,
	}
	return {
		SingleU8 = P.new("SingleU8", P.NumberU8),
		Mixed = P.new("Mixed", {
			id = P.NumberU8,
			health = P.NumberU8,
			position = P.Vector3F32,
			velocity = P.Vector3F32,
			name = P.String,
			isRunning = P.Boolean8,
			animation = P.NumberU8,
			team = P.NumberU8,
		}),
		EntitiesFrame = P.new("EntitiesFrame", { entity }),
		EntitiesBurst = P.new("EntitiesBurst", { entity }),
		Booleans = P.new("Booleans", { P.Boolean8 }),
		Strings = P.new("Strings", { P.String }),
		Vectors = P.new("Vectors", { P.Vector3F32 }),
		Snapshot = P.new("Snapshot", { snapshotEntity }),
		MtuBatch = P.new("MtuBatch", { mtuEntity }),
		Lookup = P.new("Lookup", P.NumberU16):Response(P.Boolean8),
		BBUnit = P.new("BBUnit", bbUnit),
		BBInput = P.new("BBInput", { move = P.NumberU8, turn = P.NumberS16, jump = P.Boolean8, sprint = P.Boolean8 }),
		BBWorld = P.new("BBWorld", { bbUnit }),
		BBSelf = P.new("BBSelf", bbUnit),
		RelayTiny = P.new("RelayTiny", { sequence = P.NumberU32, enabled = P.Boolean8 }),
		RelayState = P.new("RelayState", { sequence = P.NumberU32, entityId = P.NumberU16, position = P.Vector3F32, yaw = P.NumberF32, health = P.NumberU8 }),
		VNetTiny = P.new("VNetTiny", P.NumberU32),
		VNetSmall = P.new("VNetSmall", { id = P.NumberU32, flag = P.Boolean8, code = P.String }),
		VNetMedium = P.new("VNetMedium", {
			id = P.NumberU32,
			position = P.Vector3F32,
			look = P.Vector3F32,
			stats = { hp = P.NumberU16, mana = P.NumberU16, speed = P.NumberU8 },
			tags = { P.String },
		}),
		VNetLarge = P.new("VNetLarge", {
			id = P.NumberU32,
			position = P.Vector3F32,
			look = P.Vector3F32,
			samples = { P.NumberU32 },
			text = P.StringLong,
			nested = {
				a = { P.NumberU32 },
				b = { P.NumberU32 },
				c = { ok = P.Boolean8, label = P.String },
			},
		}),
		VNetFrameEntity = P.new("VNetFrameEntity", { active = P.Boolean8, health = P.NumberU16, id = P.NumberU32, position = P.Vector3F32, velocity = P.Vector3F32 }),
		NetRayCar = P.new("NetRayCar", { brand = P.String, carName = P.String, carId = P.NumberU16, available = P.Boolean8, dealers = P.NumberU8, price = P.NumberF64 }),
		NetRayState = P.new("NetRayState", { a = P.NumberU32, b = P.NumberU32, c = P.NumberU32 }),
		CourierMove = P.new("CourierMove", { dir = P.Vector3F32, sprint = P.Boolean8, seq = P.NumberU16 }),
		CourierUnit = P.new("CourierUnit", {
			id = P.NumberU16,
			at = P.Vector3F32,
			facing = P.Vector3F32,
			team = P.NumberU8,
			vitals = { health = P.NumberU16, shield = P.NumberU16, stamina = P.NumberF32 },
			stance = P.NumberU8,
		}),
		CourierHits = P.new("CourierHits", { { target = P.NumberU16, amount = P.NumberU16, kind = P.NumberU8, critical = P.Boolean8, at = P.Vector3F32 } }),
		CourierSlot = P.new("CourierSlot", P.Any),
		CourierQuest = P.new("CourierQuest", { id = P.NumberU16, step = P.NumberU8, progress = { P.NumberU16 }, done = P.Boolean8 }),
		CourierTokens = P.new("CourierTokens", P.Any),
		CourierAbility = P.new("CourierAbility", P.Any),
		LyncEmpty = P.new("LyncEmpty"),
		LyncMotion = P.new("LyncMotion", { id = P.NumberU16, x = P.NumberF32, y = P.NumberF32, z = P.NumberF32, vx = P.NumberF32, vy = P.NumberF32, vz = P.NumberF32, yaw = P.NumberF32, grounded = P.Boolean8 }),
	}
end

local function createPair(direction: Types.Direction, playerCount: number?, suite: string?): Types.Pair
	local env = harness.createMockEnv(playerCount)
	local upload = direction == "upload"
	local serverP = loadPacket(env.serverGame, env)
	local clientP = loadPacket(env.clientGame, env)
	local serverCh = defineChannels(serverP, suite)
	local clientCh = defineChannels(clientP, suite)
	local senderCh = if upload then clientCh else serverCh
	local receiverCh = if upload then serverCh else clientCh
	local playerToIdx: { [any]: number } = {}
	for i, p in env.players do
		playerToIdx[p] = i
	end

	return {
		send = function(event: string, value: any, playerIndex: number?)
			local ch = senderCh[event]
			if event == "LyncEmpty" then
				if upload then
					ch:Fire()
				else
					ch:FireClient(env.players[playerIndex or 1])
				end
				return
			end
			if upload then
				ch:Fire(value)
			else
				ch:FireClient(env.players[playerIndex or 1], value)
			end
		end,
		broadcast = if not upload
			then function(event: string, value: any)
				if event == "LyncEmpty" then
					senderCh[event]:Fire()
				else
					senderCh[event]:Fire(value)
				end
			end
			else nil,
		on = function(event: string, fn: (any, number?) -> ()): () -> ()
			local ch = receiverCh[event]
			local conn: any
			if upload then
				conn = ch.OnServerEvent:Connect(function(p: any, v: any)
					fn(v, playerToIdx[p] or 1)
				end)
			else
				conn = ch.OnClientEvent:Connect(function(v: any)
					fn(v, 1)
				end)
			end
			return function()
				if conn and type(conn.Disconnect) == "function" then
					conn:Disconnect()
				end
			end
		end,
		flush = function()
			env.clearPackets()
			if upload then
				env.stepClient()
				-- Refresh Packet's per-player server rate-limit budget each frame (1s window in Packet)
				env.stepServer(1)
			else
				env.stepServer()
			end
		end,
		deliver = function(): (number, number)
			return env.deliverAll(upload)
		end,
		deliverRaw = function(data: buffer)
			local rem = env.getReliable()
			pcall(function()
				rem.OnServerEvent:Fire(env.players[1], data, {})
			end)
		end,
		lastPackets = function(): { buffer }
			return env.rawPackets
		end,
		rpcHandle = function(fn: (number, number?) -> boolean)
			serverCh.Lookup.OnServerInvoke = function(p: any, req: number)
				return fn(req, playerToIdx[p] or 1)
			end
			return function()
				serverCh.Lookup.OnServerInvoke = nil
			end
		end,
		rpcCall = function(req: number): boolean
			local res: boolean = false
			local co = coroutine.create(function()
				res = clientCh.Lookup:Fire(req)
			end)
			local ok, err = coroutine.resume(co)
			if not ok then
				error(err, 0)
			end
			env.clearPackets()
			env.stepClient()
			env.deliverAll(true)
			env.clearPackets()
			env.stepServer()
			env.deliverAll(false)
			return res
		end,
		destroy = function()
			env.destroy()
		end,
	}
end

local function toPacketSnap(rows: { any }): { any }
	local out = table.create(#rows)
	for i, e in rows do
		local c = table.clone(e)
		c.targetId = e.targetId or 0
		c.action = ACTION_TO_ID[e.action] or 0
		out[i] = c
	end
	return out
end

local function fromPacketSnap(rows: { any }): { any }
	local out = table.create(#rows)
	for i, e in rows do
		local c = table.clone(e)
		c.targetId = if e.targetId == 0 then nil else e.targetId
		c.action = ACTION_LIST[(e.action :: number) + 1] or "Idle"
		out[i] = c
	end
	return out
end

local function toPacketMtu(rows: { any }): { any }
	local out = table.create(#rows)
	for i, e in rows do
		local c = table.clone(e)
		c.action = ACTION_TO_ID[e.action] or 0
		out[i] = c
	end
	return out
end

local adapter: Types.Adapter = {
	manifest = {
		name = "packet",
		version = "1.0.0",
		trackA = true,
		trackB = true,
		compiled = false,
		validation = "runtime-codec+8KB-cap",
		ownership = "independent",
		capabilities = {
			unreliable = false,
			rpc = true,
			broadcast = true,
			soa = false,
			delta = false,
			quantized = false,
			maxFrameBytes = 8000,
		},
	},
	createPair = createPair,
	paretoVariants = {
		{
			id = "packet",
			label = "Packet 1.0.0",
			setup = function(workload: string)
				if workload ~= "entity_snapshot_100" and workload ~= "mtu_900_unreliable" then
					return nil
				end
				local eventName = if workload == "entity_snapshot_100" then "Snapshot" else "MtuBatch"
				local env = harness.createMockEnv(1)
				local serverP = loadPacket(env.serverGame, env)
				local clientP = loadPacket(env.clientGame, env)
				local serverCh = defineChannels(serverP)
				local clientCh = defineChannels(clientP)
				local decoded: any = nil
				clientCh[eventName].OnClientEvent:Connect(function(v: any)
					decoded = v
				end)
				local rem = env.getReliable()
				return {
					prepare = if workload == "entity_snapshot_100" then toPacketSnap else toPacketMtu,
					normalizeDecoded = if workload == "entity_snapshot_100" then fromPacketSnap else nil,
					encode = function(input: any): buffer
						env.clearPackets()
						serverCh[eventName]:FireClient(env.players[1], input)
						env.stepServer()
						return env.rawPackets[1]
					end,
					decode = function(b: buffer): any
						decoded = nil
						rem.OnClientEvent:Fire(b, {})
						return decoded
					end,
					meta = if workload == "mtu_900_unreliable" then { entitiesIn900B = 52 } else nil,
					destroy = function()
						env.destroy()
					end,
				}
			end,
		},
	},
}

return adapter
