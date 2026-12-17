--!strict
--!optimize 2

-- ByteNet 0.4.3 adapter.

local Types = require("./types")
local harness = require("../harness")
local workloads = require("../suites/workloads")

local factories = require("../.cache/libs/bytenet")

local ACTION_TO_ID = workloads.ACTION_TO_ID

local function customTypeof(v: any): string
	if type(v) == "vector" then
		return "Vector3"
	end
	return typeof(v)
end

local function buildTree(game: any, env: any)
	local root: any = {
		WaitForChild = function(self: any, name: string)
			return self[name]
		end,
	}
	for key, factory in factories do
		local node = root
		for part in string.gmatch(key, "[^/]+") do
			if not node[part] then
				node[part] = { Parent = node }
			end
			node = node[part]
		end
		node.factory = factory
	end
	local function load(node: any): any
		if not node.loaded then
			node.loaded = true
			node.value = node.factory(game, env.Instance, env.task, node, load, {}, env.Vector3, nil, nil, nil, customTypeof)
		end
		return node.value
	end
	return root, load
end

local function makeCodecs(root: any, load: (any) -> any)
	local dt = root.dataTypes
	local u8 = load(dt.uint8)()
	local u16 = load(dt.uint16)()
	local u32 = load(dt.uint32)()
	local i8 = load(dt.int8)()
	local i16 = load(dt.int16)()
	local f32 = load(dt.float32)()
	local f64 = load(dt.float64)()
	local vec3 = load(dt.vec3)()
	local bool = load(dt.bool)()
	local str = load(dt.string)()
	local struct = load(dt.struct)
	local array = load(dt.array)
	local optional = load(dt.optional)
	local map = load(dt.map)
	local nothing = load(dt.nothing)()

	local entity = struct({
		id = u8,
		x = u8,
		y = u8,
		z = u8,
		orientation = u8,
		animation = u8,
	})
	local snapshotEntity = struct({
		id = u16,
		px = f32,
		py = f32,
		pz = f32,
		qx = i16,
		qy = i16,
		qz = i16,
		vx = f32,
		vy = f32,
		vz = f32,
		hp = u8,
		grounded = bool,
		sprinting = bool,
		blocking = bool,
		stunned = bool,
		inCombat = bool,
		visible = bool,
		targetId = optional(u16),
		action = u8,
	})
	local mtuEntity = struct({
		id = u16,
		px = i16,
		py = i16,
		pz = i16,
		vx = i8,
		vy = i8,
		vz = i8,
		hp = u8,
		grounded = bool,
		sprinting = bool,
		blocking = bool,
		visible = bool,
		action = u8,
	})
	local bbUnit = struct({
		id = u16,
		x = f32,
		y = f32,
		z = f32,
		health = u8,
		moving = bool,
		crouched = bool,
	})
	local courierItem = struct({
		id = u16,
		kind = u8,
		rarity = u8,
		count = u16,
		durability = optional(f32),
	})
	return {
		SingleU8 = u8,
		Mixed = struct({
			id = u8,
			health = u8,
			position = vec3,
			velocity = vec3,
			name = str,
			isRunning = bool,
			animation = u8,
			team = u8,
		}),
		EntitiesFrame = array(entity),
		EntitiesBurst = array(entity),
		Booleans = array(bool),
		Strings = array(str),
		Vectors = array(vec3),
		Snapshot = array(snapshotEntity),
		MtuBatch = array(mtuEntity),
		BBUnit = bbUnit,
		BBInput = struct({ move = u8, turn = i16, jump = bool, sprint = bool }),
		BBWorld = array(bbUnit),
		BBSelf = bbUnit,
		RelayTiny = struct({ sequence = u32, enabled = bool }),
		RelayState = struct({ sequence = u32, entityId = u16, position = vec3, yaw = f32, health = u8 }),
		VNetTiny = u32,
		VNetSmall = struct({ id = u32, flag = bool, code = str }),
		VNetMedium = struct({
			id = u32,
			position = vec3,
			look = vec3,
			stats = struct({ hp = u16, mana = u16, speed = u8 }),
			tags = array(str),
		}),
		VNetLarge = struct({
			id = u32,
			position = vec3,
			look = vec3,
			samples = array(u32),
			text = str,
			nested = struct({
				a = array(u32),
				b = array(u32),
				c = struct({ ok = bool, label = str }),
			}),
		}),
		VNetFrameEntity = struct({ active = bool, health = u16, id = u32, position = vec3, velocity = vec3 }),
		NetRayCar = struct({ brand = str, carName = str, carId = u16, available = bool, dealers = u8, price = f64 }),
		NetRayState = struct({ a = u32, b = u32, c = u32 }),
		CourierMove = struct({ dir = vec3, sprint = bool, seq = u16 }),
		CourierUnit = struct({
			id = u16,
			at = vec3,
			facing = vec3,
			team = u8,
			vitals = struct({ health = u16, shield = u16, stamina = f32 }),
			stance = u8,
		}),
		CourierHits = array(struct({ target = u16, amount = u16, kind = u8, critical = bool, at = vec3 })),
		CourierSlot = struct({ index = u8, item = optional(courierItem) }),
		CourierQuest = struct({ id = u16, step = u8, progress = array(u16), done = bool }),
		CourierTokens = map(str, u32),
		LyncEmpty = nothing,
		LyncMotion = struct({ id = u16, x = f32, y = f32, z = f32, vx = f32, vy = f32, vz = f32, yaw = f32, grounded = bool }),
	}
end

local EVENT_ORDER = {
	"SingleU8",
	"Mixed",
	"EntitiesFrame",
	"EntitiesBurst",
	"Booleans",
	"Strings",
	"Vectors",
	"Snapshot",
	"MtuBatch",
	"BBUnit",
	"BBInput",
	"BBWorld",
	"BBSelf",
	"RelayTiny",
	"RelayState",
	"VNetTiny",
	"VNetSmall",
	"VNetMedium",
	"VNetLarge",
	"VNetFrameEntity",
	"NetRayCar",
	"NetRayState",
	"CourierMove",
	"CourierUnit",
	"CourierHits",
	"CourierSlot",
	"CourierQuest",
	"CourierTokens",
	"LyncEmpty",
	"LyncMotion",
}

local UNRELIABLE_EVENTS: { [string]: boolean } = {
	MtuBatch = true,
	BBInput = true,
	BBWorld = true,
	BBSelf = true,
	CourierMove = true,
}

local function setupByteNet(direction: Types.Direction, playerCount: number?, suite: string?)
	local env = harness.createMockEnv(playerCount)
	local upload = direction == "upload"
	local root, load = buildTree(env.serverGame, env)
	root.replicated = {
		values = {
			loaded = true,
			value = {},
		},
	}
	local codecs = makeCodecs(root, load)
	local clientProcess = root.process.client.factory(env.clientGame, env.Instance, env.task, root.process.client, load, {}, env.Vector3, nil, nil, nil, customTypeof)
	root.process.client.loaded = true
	root.process.client.value = clientProcess

	local ctorGame = if upload then env.clientGame else env.serverGame
	local ctor = root.packets.packet.factory(ctorGame, env.Instance, env.task, root.packets.packet, load, {}, env.Vector3, nil, nil, nil, customTypeof)
	local packetIDs = load(root.namespaces.packetIDs)
	local packetsByName: { [string]: any } = {}
	if suite == "many128" then
		for id = 1, 128 do
			local name = string.format("Many%03d", id)
			local pkt = ctor({ value = codecs.SingleU8, reliabilityType = "reliable" }, id)
			packetIDs.set(id, pkt)
			packetsByName[name] = pkt
		end
	else
		for id, name in EVENT_ORDER do
			local pkt = ctor({
				value = codecs[name],
				reliabilityType = if UNRELIABLE_EVENTS[name] then "unreliable" else "reliable",
			}, id)
			packetIDs.set(id, pkt)
			packetsByName[name] = pkt
		end
	end
	load(root.process.server).start()
	clientProcess.start()
	return env, packetsByName, upload
end

local function createPair(direction: Types.Direction, playerCount: number?, suite: string?): Types.Pair
	local env, packetsByName, upload = setupByteNet(direction, playerCount, suite)
	local playerToIdx: { [any]: number } = {}
	for i, p in env.players do
		playerToIdx[p] = i
	end
	local activeMap: { [any]: boolean } = {}

	local function getPacket(event: string): any
		if event == "CourierAbility" then
			harness.fail("unsupported", "ByteNet 0.4.3 has no tagged union combinator")
		end
		return packetsByName[event]
	end

	return {
		send = function(event: string, value: any, playerIndex: number?)
			local pkt = getPacket(event)
			if upload then
				pkt.send(value)
			else
				pkt.sendTo(value, env.players[playerIndex or 1])
			end
		end,
		broadcast = if not upload
			then function(event: string, value: any)
				getPacket(event).sendToAll(value)
			end
			else nil,
		on = function(event: string, fn: (any, number?) -> ()): () -> ()
			local pkt = getPacket(event)
			local token = {}
			activeMap[token] = true
			pkt.listen(function(v: any, p: any)
				if not activeMap[token] then
					return
				end
				fn(v, if p then (playerToIdx[p] or 1) else 1)
			end)
			return function()
				activeMap[token] = nil
			end
		end,
		flush = function()
			env.clearPackets()
			if upload then
				env.stepClient()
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
		destroy = function()
			table.clear(activeMap)
			env.destroy()
		end,
	}
end

local function toByteNetAction(rows: { any }): { any }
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
		name = "bytenet",
		version = "0.4.3",
		trackA = true,
		trackB = true,
		compiled = false,
		validation = "runtime-codec",
		ownership = "independent",
		capabilities = {
			unreliable = true,
			rpc = false,
			broadcast = true,
			soa = false,
			delta = false,
			quantized = false,
			maxFrameBytes = 65536,
		},
	},
	createPair = createPair,
	paretoVariants = {
		{
			id = "bytenet",
			label = "ByteNet 0.4.3",
			setup = function(workload: string)
				if workload ~= "entity_snapshot_100" and workload ~= "mtu_900_unreliable" then
					return nil
				end
				local eventName = if workload == "entity_snapshot_100" then "Snapshot" else "MtuBatch"
				local env, packetsByName = setupByteNet("download", 1)
				local decoded: any = nil
				packetsByName[eventName].listen(function(v: any)
					decoded = v
				end)
				local rem = if workload == "entity_snapshot_100" then env.getReliable() else env.getUnreliable()
				return {
					prepare = toByteNetAction,
					encode = function(input: any): buffer
						env.clearPackets()
						packetsByName[eventName].sendTo(input, env.players[1])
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
