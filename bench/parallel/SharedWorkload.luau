--!strict
--!optimize 2
--!native

-- Shared schema, flat world-buffer layout, and workload helpers for the Roblox Studio Parallel Luau lab.
-- Both the main coordinator and Actor worker scripts require this module directly so every VM shares
-- identical codecs, frame IDs, and deterministic PRNG seeds with zero table serialization across Actors.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ion: any = (require :: any)(ReplicatedStorage:WaitForChild("Ion"))

local EntityCodec = Ion.struct({
	id = Ion.u16,
	px = Ion.f32,
	py = Ion.f32,
	pz = Ion.f32,
	vx = Ion.f16,
	vy = Ion.f16,
	vz = Ion.f16,
	hp = Ion.u8,
	flags = Ion.u8,
})

local SnapshotSoA = Ion.soa(EntityCodec, { max = 2048, delta = { "id" } })
local KeyedEntities = Ion.keyedArray("id", EntityCodec, 2048)
local SnapshotDelta = Ion.delta(KeyedEntities)

local InboundAction = Ion.struct({
	seq = Ion.u32,
	aim = Ion.vec3,
	vel = Ion.vec3,
	slot = Ion.u8,
	flags = Ion.u8,
	targetId = Ion.opt(Ion.u16),
})

local Schema = {
	WorldSnapshot = Ion.toClient(SnapshotSoA, { unreliable = true, parallel = true }),
	ClientAction = Ion.toServer(InboundAction, { unreliable = true, parallel = true }),
}

-- Flat world buffer format:
--   [0..1]   u16 entityCount
--   [2..3]   u16 playerCount
--   [4..]    entityCount * 28B records: u16 id, f32 px, f32 py, f32 pz, f32 vx, f32 vy, f32 vz, u8 hp, u8 flags
--   [tail]   playerCount * 12B records: f32 x, f32 y, f32 z
local ENTITY_STRIDE = 28
local PLAYER_STRIDE = 12
local CULL_RADIUS_SQ = 180 * 180

local function buildWorldBuffer(entityCount: number, playerCount: number, tick: number): buffer
	local totalBytes = 4 + entityCount * ENTITY_STRIDE + playerCount * PLAYER_STRIDE
	local b = buffer.create(totalBytes)
	buffer.writeu16(b, 0, entityCount)
	buffer.writeu16(b, 2, playerCount)

	local phase = tick * 0.05
	local off = 4
	for i = 1, entityCount do
		local ang = i * 0.37 + phase
		local rad = ((i * 73) % 400) + 10
		local px = math.cos(ang) * rad
		local py = ((i * 19) % 40) - 20
		local pz = math.sin(ang) * rad
		buffer.writeu16(b, off, i)
		buffer.writef32(b, off + 2, px)
		buffer.writef32(b, off + 6, py)
		buffer.writef32(b, off + 10, pz)
		buffer.writef32(b, off + 14, -math.sin(ang) * 8)
		buffer.writef32(b, off + 18, 0)
		buffer.writef32(b, off + 22, math.cos(ang) * 8)
		buffer.writeu8(b, off + 26, (i + tick) % 101)
		buffer.writeu8(b, off + 27, (i + tick) % 16)
		off += ENTITY_STRIDE
	end

	for p = 1, playerCount do
		local ang = p * 1.13 + phase * 0.25
		local rad = ((p * 47) % 240)
		buffer.writef32(b, off, math.cos(ang) * rad)
		buffer.writef32(b, off + 4, 0)
		buffer.writef32(b, off + 8, math.sin(ang) * rad)
		off += PLAYER_STRIDE
	end

	return b
end

-- Per-player interest culling + Ion.soa frame encoding (identical work for serial and Actor workers).
local function buildPlayerSnapshotFrame(worldBuf: buffer, playerIndex: number, frameCh: any): (buffer, number)
	local entityCount = buffer.readu16(worldBuf, 0)
	local playerBase = 4 + entityCount * ENTITY_STRIDE + (playerIndex - 1) * PLAYER_STRIDE
	local camX = buffer.readf32(worldBuf, playerBase)
	local camY = buffer.readf32(worldBuf, playerBase + 4)
	local camZ = buffer.readf32(worldBuf, playerBase + 8)

	local visible: { any } = {}
	local nVis = 0
	local off = 4
	for _ = 1, entityCount do
		local px = buffer.readf32(worldBuf, off + 2)
		local py = buffer.readf32(worldBuf, off + 6)
		local pz = buffer.readf32(worldBuf, off + 10)
		local dx = px - camX
		local dy = py - camY
		local dz = pz - camZ
		if dx * dx + dy * dy + dz * dz <= CULL_RADIUS_SQ then
			nVis += 1
			visible[nVis] = {
				id = buffer.readu16(worldBuf, off),
				px = px,
				py = py,
				pz = pz,
				vx = buffer.readf32(worldBuf, off + 14),
				vy = buffer.readf32(worldBuf, off + 18),
				vz = buffer.readf32(worldBuf, off + 22),
				hp = buffer.readu8(worldBuf, off + 26),
				flags = buffer.readu8(worldBuf, off + 27),
			}
		end
		off += ENTITY_STRIDE
	end

	return frameCh.encode(visible), nVis
end

-- Pre-encoded burst of inbound client action frames for measuring server parallel decodeSafe throughput.
local function buildInboundBurst(frameCh: any, msgsPerPacket: number): buffer
	local items = table.create(msgsPerPacket)
	for i = 1, msgsPerPacket do
		items[i] = {
			seq = i,
			aim = Vector3.new(0.5, 0.25, -0.75),
			vel = Vector3.new(4, 0, -3),
			slot = i % 8,
			flags = i % 16,
			targetId = if i % 3 == 0 then (i % 500) else nil,
		}
	end
	return frameCh.encodeMany(items)
end

return table.freeze({
	Ion = Ion,
	EntityCodec = EntityCodec,
	SnapshotSoA = SnapshotSoA,
	SnapshotDelta = SnapshotDelta,
	InboundAction = InboundAction,
	Schema = Schema,
	buildWorldBuffer = buildWorldBuffer,
	buildPlayerSnapshotFrame = buildPlayerSnapshotFrame,
	buildInboundBurst = buildInboundBurst,
})
