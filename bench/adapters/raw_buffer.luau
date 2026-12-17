--!strict
--!optimize 2
--!native

-- Hand-written minimal Luau buffer baseline (true hand-tuned Luau ceiling).
-- Uses the same native primitives available to Ion v0.2 AOT:
--   - SIMD buffer.readvectorf32x3 / buffer.writevectorf32x3 fastcalls
--   - 1-bit unrolled bitpacking for Booleans
--   - Direct per-event writer dispatch + flat upvalue cursors
--   - Trust-boundary split: direct zero-wrapper streaming + same-ID lookahead on
--     trusted download (server->client), atomic bounds+finite validation via flat
--     parallel staging arrays on untrusted upload (client->server) & deliverRaw
--   - Native Track B ceilings: opcode-254 sendMany/onBatch, zero-alloc decodeView,
--     and aligned-order CoW delta encoding

local Types = require("./types")
local harness = require("../harness")
local workloads = require("../suites/workloads")

local ACTION_LIST = workloads.ACTION_LIST
local ACTION_TO_ID = workloads.ACTION_TO_ID

local HAS_VEC3_OPS = type((buffer :: any).readvectorf32x3) == "function"
local NATIVE_VEC3 = type(harness.vec3(0, 0, 0)) == "vector"
local USE_VEC3_SIMD = HAS_VEC3_OPS and NATIVE_VEC3

local BATCH_OP = 254

local EVENT_IDS: { [string]: number } = {
	SingleU8 = 1,
	Mixed = 2,
	EntitiesFrame = 3,
	EntitiesBurst = 4,
	Booleans = 5,
	Strings = 6,
	Vectors = 7,
	BBUnit = 8,
	BBInput = 9,
	BBWorld = 10,
	BBSelf = 11,
	RelayTiny = 12,
	RelayState = 13,
	VNetTiny = 14,
	VNetSmall = 15,
	VNetMedium = 16,
	VNetLarge = 17,
	VNetFrameEntity = 18,
	NetRayCar = 19,
	NetRayState = 20,
	CourierMove = 21,
	CourierUnit = 22,
	CourierHits = 23,
	CourierSlot = 24,
	CourierQuest = 25,
	CourierTokens = 26,
	CourierAbility = 27,
	LyncEmpty = 28,
	LyncMotion = 29,
}

local MANY_IDS: { [string]: number } = {}
for i = 1, 128 do
	MANY_IDS[string.format("Many%03d", i)] = i
end

local function grow(buf: buffer, cap: number, need: number): (buffer, number)
	local nextCap = cap
	while nextCap < need do
		nextCap *= 2
	end
	local nb = buffer.create(nextCap)
	buffer.copy(nb, 0, buf, 0, cap)
	return nb, nextCap
end

local function isNonFinite(x: number): boolean
	return (x - x) ~= 0
end

local function writeVec3(buf: buffer, pos: number, v: any)
	if USE_VEC3_SIMD then
		buffer.writevectorf32x3(buf, pos, v)
	else
		buffer.writef32(buf, pos, v.x)
		buffer.writef32(buf, pos + 4, v.y)
		buffer.writef32(buf, pos + 8, v.z)
	end
end

local function readVec3(data: buffer, pos: number): any
	if USE_VEC3_SIMD then
		return buffer.readvectorf32x3(data, pos)
	end
	return harness.vec3(buffer.readf32(data, pos), buffer.readf32(data, pos + 4), buffer.readf32(data, pos + 8))
end

local function readVec3Safe(data: buffer, pos: number): any
	if USE_VEC3_SIMD then
		local v = buffer.readvectorf32x3(data, pos)
		if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
			return nil
		end
		return v
	end
	local x, y, z = buffer.readf32(data, pos), buffer.readf32(data, pos + 4), buffer.readf32(data, pos + 8)
	if (x - x) + (y - y) + (z - z) ~= 0 then
		return nil
	end
	return harness.vec3(x, y, z)
end

-- Per-event stateless writers returning (buf, cap, newPos).
-- Kept small and monomorphic so Luau --codegen -O2 compiles each hot path cleanly.
type RawWriter = (buf: buffer, cap: number, pos: number, v: any) -> (buffer, number, number)

local WRITERS_BY_ID: { [number]: RawWriter } = {
	[1] = function(buf, cap, pos, v) -- SingleU8
		if pos + 2 > cap then
			buf, cap = grow(buf, cap, pos + 2)
		end
		buffer.writeu8(buf, pos, 1)
		buffer.writeu8(buf, pos + 1, v)
		return buf, cap, pos + 2
	end,
	[2] = function(buf, cap, pos, v) -- Mixed
		local name: string = v.name
		local nlen = #name
		if pos + 32 + nlen > cap then
			buf, cap = grow(buf, cap, pos + 32 + nlen)
		end
		buffer.writeu8(buf, pos, 2)
		buffer.writeu8(buf, pos + 1, v.id)
		buffer.writeu8(buf, pos + 2, v.health)
		if USE_VEC3_SIMD then
			buffer.writevectorf32x3(buf, pos + 3, v.position)
			buffer.writevectorf32x3(buf, pos + 15, v.velocity)
		else
			local p, vel = v.position, v.velocity
			buffer.writef32(buf, pos + 3, p.x)
			buffer.writef32(buf, pos + 7, p.y)
			buffer.writef32(buf, pos + 11, p.z)
			buffer.writef32(buf, pos + 15, vel.x)
			buffer.writef32(buf, pos + 19, vel.y)
			buffer.writef32(buf, pos + 23, vel.z)
		end
		buffer.writeu16(buf, pos + 27, nlen)
		buffer.writestring(buf, pos + 29, name, nlen)
		local o = pos + 29 + nlen
		buffer.writeu8(buf, o, if v.isRunning then 1 else 0)
		buffer.writeu8(buf, o + 1, v.animation)
		buffer.writeu8(buf, o + 2, v.team)
		return buf, cap, o + 3
	end,
	[3] = function(buf, cap, pos, v) -- EntitiesFrame
		local n = #v
		if pos + 3 + n * 6 > cap then
			buf, cap = grow(buf, cap, pos + 3 + n * 6)
		end
		buffer.writeu8(buf, pos, 3)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		for i = 1, n do
			local e = v[i]
			buffer.writeu8(buf, o, e.id)
			buffer.writeu8(buf, o + 1, e.x)
			buffer.writeu8(buf, o + 2, e.y)
			buffer.writeu8(buf, o + 3, e.z)
			buffer.writeu8(buf, o + 4, e.orientation)
			buffer.writeu8(buf, o + 5, e.animation)
			o += 6
		end
		return buf, cap, o
	end,
	[4] = function(buf, cap, pos, v) -- EntitiesBurst
		local n = #v
		if pos + 3 + n * 6 > cap then
			buf, cap = grow(buf, cap, pos + 3 + n * 6)
		end
		buffer.writeu8(buf, pos, 4)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		for i = 1, n do
			local e = v[i]
			buffer.writeu8(buf, o, e.id)
			buffer.writeu8(buf, o + 1, e.x)
			buffer.writeu8(buf, o + 2, e.y)
			buffer.writeu8(buf, o + 3, e.z)
			buffer.writeu8(buf, o + 4, e.orientation)
			buffer.writeu8(buf, o + 5, e.animation)
			o += 6
		end
		return buf, cap, o
	end,
	[5] = function(buf, cap, pos, v) -- Booleans (8-per-byte bitpacked, unrolled)
		local n = #v
		local nBytes = bit32.rshift(n + 7, 3)
		if pos + 3 + nBytes > cap then
			buf, cap = grow(buf, cap, pos + 3 + nBytes)
		end
		buffer.writeu8(buf, pos, 5)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		local i = 1
		local full = n // 8
		for _ = 1, full do
			local v0, v1, v2, v3, v4, v5, v6, v7 = v[i], v[i + 1], v[i + 2], v[i + 3], v[i + 4], v[i + 5], v[i + 6], v[i + 7]
			buffer.writeu8(buf, o, (if v0 then 1 else 0) + (if v1 then 2 else 0) + (if v2 then 4 else 0) + (if v3 then 8 else 0) + (if v4 then 16 else 0) + (if v5 then 32 else 0) + (if v6 then 64 else 0) + (if v7 then 128 else 0))
			o += 1
			i += 8
		end
		if i <= n then
			local byte = 0
			local bit = 1
			while i <= n do
				if v[i] then
					byte += bit
				end
				bit *= 2
				i += 1
			end
			buffer.writeu8(buf, o, byte)
			o += 1
		end
		return buf, cap, o
	end,
	[6] = function(buf, cap, pos, v) -- Strings
		local n = #v
		local total = 3 + n * 2
		for i = 1, n do
			total += #v[i]
		end
		if pos + total > cap then
			buf, cap = grow(buf, cap, pos + total)
		end
		buffer.writeu8(buf, pos, 6)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		for i = 1, n do
			local s = v[i]
			local sl = #s
			buffer.writeu16(buf, o, sl)
			buffer.writestring(buf, o + 2, s, sl)
			o += 2 + sl
		end
		return buf, cap, o
	end,
	[7] = function(buf, cap, pos, v) -- Vectors (SIMD fastcall)
		local n = #v
		if pos + 3 + n * 12 > cap then
			buf, cap = grow(buf, cap, pos + 3 + n * 12)
		end
		buffer.writeu8(buf, pos, 7)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		if USE_VEC3_SIMD then
			for i = 1, n do
				buffer.writevectorf32x3(buf, o, v[i])
				o += 12
			end
		else
			for i = 1, n do
				local vec = v[i]
				buffer.writef32(buf, o, vec.x)
				buffer.writef32(buf, o + 4, vec.y)
				buffer.writef32(buf, o + 8, vec.z)
				o += 12
			end
		end
		return buf, cap, o
	end,
	[8] = function(buf, cap, pos, v) -- BBUnit
		if pos + 17 > cap then
			buf, cap = grow(buf, cap, pos + 17)
		end
		buffer.writeu8(buf, pos, 8)
		buffer.writeu16(buf, pos + 1, v.id)
		buffer.writef32(buf, pos + 3, v.x)
		buffer.writef32(buf, pos + 7, v.y)
		buffer.writef32(buf, pos + 11, v.z)
		buffer.writeu8(buf, pos + 15, v.health)
		buffer.writeu8(buf, pos + 16, (if v.moving then 1 else 0) + (if v.crouched then 2 else 0))
		return buf, cap, pos + 17
	end,
	[9] = function(buf, cap, pos, v) -- BBInput
		if pos + 5 > cap then
			buf, cap = grow(buf, cap, pos + 5)
		end
		buffer.writeu8(buf, pos, 9)
		buffer.writeu8(buf, pos + 1, v.move)
		buffer.writei16(buf, pos + 2, v.turn)
		buffer.writeu8(buf, pos + 4, (if v.jump then 1 else 0) + (if v.sprint then 2 else 0))
		return buf, cap, pos + 5
	end,
	[10] = function(buf, cap, pos, v) -- BBWorld
		local n = #v
		if pos + 3 + n * 16 > cap then
			buf, cap = grow(buf, cap, pos + 3 + n * 16)
		end
		buffer.writeu8(buf, pos, 10)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		for i = 1, n do
			local u = v[i]
			buffer.writeu16(buf, o, u.id)
			buffer.writef32(buf, o + 2, u.x)
			buffer.writef32(buf, o + 6, u.y)
			buffer.writef32(buf, o + 10, u.z)
			buffer.writeu8(buf, o + 14, u.health)
			buffer.writeu8(buf, o + 15, (if u.moving then 1 else 0) + (if u.crouched then 2 else 0))
			o += 16
		end
		return buf, cap, o
	end,
	[11] = function(buf, cap, pos, v) -- BBSelf
		if pos + 17 > cap then
			buf, cap = grow(buf, cap, pos + 17)
		end
		buffer.writeu8(buf, pos, 11)
		buffer.writeu16(buf, pos + 1, v.id)
		buffer.writef32(buf, pos + 3, v.x)
		buffer.writef32(buf, pos + 7, v.y)
		buffer.writef32(buf, pos + 11, v.z)
		buffer.writeu8(buf, pos + 15, v.health)
		buffer.writeu8(buf, pos + 16, (if v.moving then 1 else 0) + (if v.crouched then 2 else 0))
		return buf, cap, pos + 17
	end,
	[12] = function(buf, cap, pos, v) -- RelayTiny
		if pos + 6 > cap then
			buf, cap = grow(buf, cap, pos + 6)
		end
		buffer.writeu8(buf, pos, 12)
		buffer.writeu32(buf, pos + 1, v.sequence)
		buffer.writeu8(buf, pos + 5, if v.enabled then 1 else 0)
		return buf, cap, pos + 6
	end,
	[13] = function(buf, cap, pos, v) -- RelayState
		if pos + 24 > cap then
			buf, cap = grow(buf, cap, pos + 24)
		end
		buffer.writeu8(buf, pos, 13)
		buffer.writeu32(buf, pos + 1, v.sequence)
		buffer.writeu16(buf, pos + 5, v.entityId)
		writeVec3(buf, pos + 7, v.position)
		buffer.writef32(buf, pos + 19, v.yaw)
		buffer.writeu8(buf, pos + 23, v.health)
		return buf, cap, pos + 24
	end,
	[14] = function(buf, cap, pos, v) -- VNetTiny
		if pos + 5 > cap then
			buf, cap = grow(buf, cap, pos + 5)
		end
		buffer.writeu8(buf, pos, 14)
		buffer.writeu32(buf, pos + 1, v)
		return buf, cap, pos + 5
	end,
	[15] = function(buf, cap, pos, v) -- VNetSmall
		local code = v.code
		local cl = #code
		if pos + 8 + cl > cap then
			buf, cap = grow(buf, cap, pos + 8 + cl)
		end
		buffer.writeu8(buf, pos, 15)
		buffer.writeu32(buf, pos + 1, v.id)
		buffer.writeu8(buf, pos + 5, if v.flag then 1 else 0)
		buffer.writeu16(buf, pos + 6, cl)
		buffer.writestring(buf, pos + 8, code, cl)
		return buf, cap, pos + 8 + cl
	end,
	[16] = function(buf, cap, pos, v) -- VNetMedium
		local tags = v.tags
		local nt = #tags
		local need = 36 + nt * 2
		for i = 1, nt do
			need += #tags[i]
		end
		if pos + need > cap then
			buf, cap = grow(buf, cap, pos + need)
		end
		buffer.writeu8(buf, pos, 16)
		buffer.writeu32(buf, pos + 1, v.id)
		writeVec3(buf, pos + 5, v.position)
		writeVec3(buf, pos + 17, v.look)
		local st = v.stats
		buffer.writeu16(buf, pos + 29, st.hp)
		buffer.writeu16(buf, pos + 31, st.mana)
		buffer.writeu8(buf, pos + 33, st.speed)
		buffer.writeu16(buf, pos + 34, nt)
		local o = pos + 36
		for i = 1, nt do
			local s = tags[i]
			local sl = #s
			buffer.writeu16(buf, o, sl)
			buffer.writestring(buf, o + 2, s, sl)
			o += 2 + sl
		end
		return buf, cap, o
	end,
	[17] = function(buf, cap, pos, v) -- VNetLarge
		local samples = v.samples
		local ns = #samples
		local txt = v.text
		local tl = #txt
		local nest = v.nested
		local na = #nest.a
		local nb = #nest.b
		local lbl = nest.c.label
		local ll = #lbl
		local need = 38 + ns * 4 + tl + na * 4 + nb * 4 + ll
		if pos + need > cap then
			buf, cap = grow(buf, cap, pos + need)
		end
		buffer.writeu8(buf, pos, 17)
		buffer.writeu32(buf, pos + 1, v.id)
		writeVec3(buf, pos + 5, v.position)
		writeVec3(buf, pos + 17, v.look)
		buffer.writeu16(buf, pos + 29, ns)
		local o = pos + 31
		for i = 1, ns do
			buffer.writeu32(buf, o, samples[i])
			o += 4
		end
		buffer.writeu16(buf, o, tl)
		buffer.writestring(buf, o + 2, txt, tl)
		o += 2 + tl
		buffer.writeu16(buf, o, na)
		o += 2
		for i = 1, na do
			buffer.writeu32(buf, o, nest.a[i])
			o += 4
		end
		buffer.writeu16(buf, o, nb)
		o += 2
		for i = 1, nb do
			buffer.writeu32(buf, o, nest.b[i])
			o += 4
		end
		buffer.writeu8(buf, o, if nest.c.ok then 1 else 0)
		buffer.writeu16(buf, o + 1, ll)
		buffer.writestring(buf, o + 3, lbl, ll)
		return buf, cap, o + 3 + ll
	end,
	[18] = function(buf, cap, pos, v) -- VNetFrameEntity
		if pos + 32 > cap then
			buf, cap = grow(buf, cap, pos + 32)
		end
		buffer.writeu8(buf, pos, 18)
		buffer.writeu8(buf, pos + 1, if v.active then 1 else 0)
		buffer.writeu16(buf, pos + 2, v.health)
		buffer.writeu32(buf, pos + 4, v.id)
		if USE_VEC3_SIMD then
			buffer.writevectorf32x3(buf, pos + 8, v.position)
			buffer.writevectorf32x3(buf, pos + 20, v.velocity)
		else
			local p, vel = v.position, v.velocity
			buffer.writef32(buf, pos + 8, p.x)
			buffer.writef32(buf, pos + 12, p.y)
			buffer.writef32(buf, pos + 16, p.z)
			buffer.writef32(buf, pos + 20, vel.x)
			buffer.writef32(buf, pos + 24, vel.y)
			buffer.writef32(buf, pos + 28, vel.z)
		end
		return buf, cap, pos + 32
	end,
	[19] = function(buf, cap, pos, v) -- NetRayCar
		local br, cn = v.brand, v.carName
		local bl, cl = #br, #cn
		if pos + 17 + bl + cl > cap then
			buf, cap = grow(buf, cap, pos + 17 + bl + cl)
		end
		buffer.writeu8(buf, pos, 19)
		buffer.writeu16(buf, pos + 1, bl)
		buffer.writestring(buf, pos + 3, br, bl)
		local o = pos + 3 + bl
		buffer.writeu16(buf, o, cl)
		buffer.writestring(buf, o + 2, cn, cl)
		o += 2 + cl
		buffer.writeu16(buf, o, v.carId)
		buffer.writeu8(buf, o + 2, if v.available then 1 else 0)
		buffer.writeu8(buf, o + 3, v.dealers)
		buffer.writef64(buf, o + 4, v.price)
		return buf, cap, o + 12
	end,
	[20] = function(buf, cap, pos, v) -- NetRayState
		if pos + 13 > cap then
			buf, cap = grow(buf, cap, pos + 13)
		end
		buffer.writeu8(buf, pos, 20)
		buffer.writeu32(buf, pos + 1, v.a)
		buffer.writeu32(buf, pos + 5, v.b)
		buffer.writeu32(buf, pos + 9, v.c)
		return buf, cap, pos + 13
	end,
	[21] = function(buf, cap, pos, v) -- CourierMove
		if pos + 16 > cap then
			buf, cap = grow(buf, cap, pos + 16)
		end
		buffer.writeu8(buf, pos, 21)
		writeVec3(buf, pos + 1, v.dir)
		buffer.writeu8(buf, pos + 13, if v.sprint then 1 else 0)
		buffer.writeu16(buf, pos + 14, v.seq)
		return buf, cap, pos + 16
	end,
	[22] = function(buf, cap, pos, v) -- CourierUnit
		if pos + 37 > cap then
			buf, cap = grow(buf, cap, pos + 37)
		end
		buffer.writeu8(buf, pos, 22)
		buffer.writeu16(buf, pos + 1, v.id)
		writeVec3(buf, pos + 3, v.at)
		writeVec3(buf, pos + 15, v.facing)
		local vt = v.vitals
		buffer.writeu8(buf, pos + 27, v.team)
		buffer.writeu16(buf, pos + 28, vt.health)
		buffer.writeu16(buf, pos + 30, vt.shield)
		buffer.writef32(buf, pos + 32, vt.stamina)
		buffer.writeu8(buf, pos + 36, v.stance)
		return buf, cap, pos + 37
	end,
	[23] = function(buf, cap, pos, v) -- CourierHits
		local n = #v
		if pos + 3 + n * 18 > cap then
			buf, cap = grow(buf, cap, pos + 3 + n * 18)
		end
		buffer.writeu8(buf, pos, 23)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		for i = 1, n do
			local h = v[i]
			buffer.writeu16(buf, o, h.target)
			buffer.writeu16(buf, o + 2, h.amount)
			buffer.writeu8(buf, o + 4, h.kind)
			buffer.writeu8(buf, o + 5, if h.critical then 1 else 0)
			writeVec3(buf, o + 6, h.at)
			o += 18
		end
		return buf, cap, o
	end,
	[24] = function(buf, cap, pos, v) -- CourierSlot
		local it = v.item
		if pos + 14 > cap then
			buf, cap = grow(buf, cap, pos + 14)
		end
		buffer.writeu8(buf, pos, 24)
		buffer.writeu8(buf, pos + 1, v.index)
		if it == nil then
			buffer.writeu8(buf, pos + 2, 0)
			return buf, cap, pos + 3
		end
		local hasDur = it.durability ~= nil
		buffer.writeu8(buf, pos + 2, if hasDur then 3 else 1)
		buffer.writeu16(buf, pos + 3, it.id)
		buffer.writeu8(buf, pos + 5, it.kind)
		buffer.writeu8(buf, pos + 6, it.rarity)
		buffer.writeu16(buf, pos + 7, it.count)
		if hasDur then
			buffer.writef32(buf, pos + 9, it.durability)
			return buf, cap, pos + 13
		end
		return buf, cap, pos + 9
	end,
	[25] = function(buf, cap, pos, v) -- CourierQuest
		local pr = v.progress
		local np = #pr
		if pos + 7 + np * 2 > cap then
			buf, cap = grow(buf, cap, pos + 7 + np * 2)
		end
		buffer.writeu8(buf, pos, 25)
		buffer.writeu16(buf, pos + 1, v.id)
		buffer.writeu8(buf, pos + 3, v.step)
		buffer.writeu8(buf, pos + 4, if v.done then 1 else 0)
		buffer.writeu16(buf, pos + 5, np)
		local o = pos + 7
		for i = 1, np do
			buffer.writeu16(buf, o, pr[i])
			o += 2
		end
		return buf, cap, o
	end,
	[26] = function(buf, cap, pos, v) -- CourierTokens
		local n, need = 0, 3
		for k in v do
			n += 1
			need += 6 + #k
		end
		if pos + need > cap then
			buf, cap = grow(buf, cap, pos + need)
		end
		buffer.writeu8(buf, pos, 26)
		buffer.writeu16(buf, pos + 1, n)
		local o = pos + 3
		for k, val in v do
			local kl = #k
			buffer.writeu16(buf, o, kl)
			buffer.writestring(buf, o + 2, k, kl)
			buffer.writeu32(buf, o + 2 + kl, val)
			o += 6 + kl
		end
		return buf, cap, o
	end,
	[27] = function(buf, cap, pos, v) -- CourierAbility
		if pos + 16 > cap then
			buf, cap = grow(buf, cap, pos + 16)
		end
		buffer.writeu8(buf, pos, 27)
		local kind = v.Kind
		if kind == "Dash" then
			buffer.writeu8(buf, pos + 1, 0)
			writeVec3(buf, pos + 2, v.direction)
			return buf, cap, pos + 14
		elseif kind == "Blink" then
			buffer.writeu8(buf, pos + 1, 1)
			writeVec3(buf, pos + 2, v.to)
			return buf, cap, pos + 14
		elseif kind == "Shield" then
			buffer.writeu8(buf, pos + 1, 2)
			buffer.writef32(buf, pos + 2, v.seconds)
			return buf, cap, pos + 6
		elseif kind == "Heal" then
			buffer.writeu8(buf, pos + 1, 3)
			buffer.writeu16(buf, pos + 2, v.target)
			buffer.writeu16(buf, pos + 4, v.amount)
			return buf, cap, pos + 6
		else -- Summon
			buffer.writeu8(buf, pos + 1, 4)
			buffer.writeu8(buf, pos + 2, v.creature)
			writeVec3(buf, pos + 3, v.at)
			buffer.writeu8(buf, pos + 15, v.count)
			return buf, cap, pos + 16
		end
	end,
	[28] = function(buf, cap, pos) -- LyncEmpty
		if pos + 1 > cap then
			buf, cap = grow(buf, cap, pos + 1)
		end
		buffer.writeu8(buf, pos, 28)
		return buf, cap, pos + 1
	end,
	[29] = function(buf, cap, pos, v) -- LyncMotion
		if pos + 32 > cap then
			buf, cap = grow(buf, cap, pos + 32)
		end
		buffer.writeu8(buf, pos, 29)
		buffer.writeu16(buf, pos + 1, v.id)
		buffer.writef32(buf, pos + 3, v.x)
		buffer.writef32(buf, pos + 7, v.y)
		buffer.writef32(buf, pos + 11, v.z)
		buffer.writef32(buf, pos + 15, v.vx)
		buffer.writef32(buf, pos + 19, v.vy)
		buffer.writef32(buf, pos + 23, v.vz)
		buffer.writef32(buf, pos + 27, v.yaw)
		buffer.writeu8(buf, pos + 31, if v.grounded then 1 else 0)
		return buf, cap, pos + 32
	end,
}

local WRITERS_BY_NAME: { [string]: RawWriter } = {}
for name, id in EVENT_IDS do
	WRITERS_BY_NAME[name] = WRITERS_BY_ID[id]
end

local function readBooleansPacked(data: buffer, pos: number, n: number): ({ boolean }, number)
	local arr = table.create(n) :: { boolean }
	local full = bit32.rshift(n, 3)
	local idx = 1
	for _ = 1, full do
		local b = buffer.readu8(data, pos)
		pos += 1
		arr[idx] = bit32.btest(b, 1)
		arr[idx + 1] = bit32.btest(b, 2)
		arr[idx + 2] = bit32.btest(b, 4)
		arr[idx + 3] = bit32.btest(b, 8)
		arr[idx + 4] = bit32.btest(b, 16)
		arr[idx + 5] = bit32.btest(b, 32)
		arr[idx + 6] = bit32.btest(b, 64)
		arr[idx + 7] = bit32.btest(b, 128)
		idx += 8
	end
	local rem = bit32.band(n, 7)
	if rem > 0 then
		local b = buffer.readu8(data, pos)
		pos += 1
		local bit = 1
		for _ = 1, rem do
			arr[idx] = bit32.btest(b, bit)
			bit *= 2
			idx += 1
		end
	end
	return arr, pos
end

-- Trusted client-side payload reader (no per-event staging tables or NaN guards).
local function readPayloadTrusted(id: number, data: buffer, pos: number): (any, number)
	if id == 1 then
		return buffer.readu8(data, pos), pos + 1
	elseif id == 2 then
		local eid = buffer.readu8(data, pos)
		local health = buffer.readu8(data, pos + 1)
		local p, vel
		if USE_VEC3_SIMD then
			p = buffer.readvectorf32x3(data, pos + 2)
			vel = buffer.readvectorf32x3(data, pos + 14)
		else
			p = harness.vec3(buffer.readf32(data, pos + 2), buffer.readf32(data, pos + 6), buffer.readf32(data, pos + 10))
			vel = harness.vec3(buffer.readf32(data, pos + 14), buffer.readf32(data, pos + 18), buffer.readf32(data, pos + 22))
		end
		local nlen = buffer.readu16(data, pos + 26)
		local sPos = pos + 28
		local name = buffer.readstring(data, sPos, nlen)
		local tPos = sPos + nlen
		return {
			id = eid,
			health = health,
			position = p,
			velocity = vel,
			name = name,
			isRunning = buffer.readu8(data, tPos) == 1,
			animation = buffer.readu8(data, tPos + 1),
			team = buffer.readu8(data, tPos + 2),
		}, tPos + 3
	elseif id == 3 or id == 4 then
		local n = buffer.readu16(data, pos)
		pos += 2
		local arr = table.create(n)
		for i = 1, n do
			arr[i] = {
				id = buffer.readu8(data, pos),
				x = buffer.readu8(data, pos + 1),
				y = buffer.readu8(data, pos + 2),
				z = buffer.readu8(data, pos + 3),
				orientation = buffer.readu8(data, pos + 4),
				animation = buffer.readu8(data, pos + 5),
			}
			pos += 6
		end
		return arr, pos
	elseif id == 5 then
		local n = buffer.readu16(data, pos)
		return readBooleansPacked(data, pos + 2, n)
	elseif id == 6 then
		local n = buffer.readu16(data, pos)
		pos += 2
		local arr = table.create(n)
		for i = 1, n do
			local sl = buffer.readu16(data, pos)
			arr[i] = buffer.readstring(data, pos + 2, sl)
			pos += 2 + sl
		end
		return arr, pos
	elseif id == 7 then
		local n = buffer.readu16(data, pos)
		pos += 2
		local arr = table.create(n)
		if USE_VEC3_SIMD then
			for i = 1, n do
				arr[i] = buffer.readvectorf32x3(data, pos)
				pos += 12
			end
		else
			for i = 1, n do
				arr[i] = harness.vec3(buffer.readf32(data, pos), buffer.readf32(data, pos + 4), buffer.readf32(data, pos + 8))
				pos += 12
			end
		end
		return arr, pos
	elseif id == 8 or id == 11 then
		local fl = buffer.readu8(data, pos + 15)
		return {
			id = buffer.readu16(data, pos),
			x = buffer.readf32(data, pos + 2),
			y = buffer.readf32(data, pos + 6),
			z = buffer.readf32(data, pos + 10),
			health = buffer.readu8(data, pos + 14),
			moving = bit32.btest(fl, 1),
			crouched = bit32.btest(fl, 2),
		}, pos + 16
	elseif id == 9 then
		local fl = buffer.readu8(data, pos + 3)
		return {
			move = buffer.readu8(data, pos),
			turn = buffer.readi16(data, pos + 1),
			jump = bit32.btest(fl, 1),
			sprint = bit32.btest(fl, 2),
		}, pos + 4
	elseif id == 10 then
		local n = buffer.readu16(data, pos)
		pos += 2
		local arr = table.create(n)
		for i = 1, n do
			local fl = buffer.readu8(data, pos + 15)
			arr[i] = {
				id = buffer.readu16(data, pos),
				x = buffer.readf32(data, pos + 2),
				y = buffer.readf32(data, pos + 6),
				z = buffer.readf32(data, pos + 10),
				health = buffer.readu8(data, pos + 14),
				moving = bit32.btest(fl, 1),
				crouched = bit32.btest(fl, 2),
			}
			pos += 16
		end
		return arr, pos
	elseif id == 12 then
		return {
			sequence = buffer.readu32(data, pos),
			enabled = buffer.readu8(data, pos + 4) == 1,
		}, pos + 5
	elseif id == 13 then
		return {
			sequence = buffer.readu32(data, pos),
			entityId = buffer.readu16(data, pos + 4),
			position = readVec3(data, pos + 6),
			yaw = buffer.readf32(data, pos + 18),
			health = buffer.readu8(data, pos + 22),
		}, pos + 23
	elseif id == 14 then
		return buffer.readu32(data, pos), pos + 4
	elseif id == 15 then
		local rid = buffer.readu32(data, pos)
		local fl = buffer.readu8(data, pos + 4) == 1
		local cl = buffer.readu16(data, pos + 5)
		return { id = rid, flag = fl, code = buffer.readstring(data, pos + 7, cl) }, pos + 7 + cl
	elseif id == 16 then
		local rid = buffer.readu32(data, pos)
		local p = readVec3(data, pos + 4)
		local lk = readVec3(data, pos + 16)
		local st = { hp = buffer.readu16(data, pos + 28), mana = buffer.readu16(data, pos + 30), speed = buffer.readu8(data, pos + 32) }
		local nt = buffer.readu16(data, pos + 33)
		pos += 35
		local tags = table.create(nt)
		for i = 1, nt do
			local sl = buffer.readu16(data, pos)
			tags[i] = buffer.readstring(data, pos + 2, sl)
			pos += 2 + sl
		end
		return { id = rid, position = p, look = lk, stats = st, tags = tags }, pos
	elseif id == 17 then
		local rid = buffer.readu32(data, pos)
		local p = readVec3(data, pos + 4)
		local lk = readVec3(data, pos + 16)
		local ns = buffer.readu16(data, pos + 28)
		pos += 30
		local samples = table.create(ns)
		for i = 1, ns do
			samples[i] = buffer.readu32(data, pos)
			pos += 4
		end
		local tl = buffer.readu16(data, pos)
		local txt = buffer.readstring(data, pos + 2, tl)
		pos += 2 + tl
		local na = buffer.readu16(data, pos)
		pos += 2
		local a = table.create(na)
		for i = 1, na do
			a[i] = buffer.readu32(data, pos)
			pos += 4
		end
		local nb = buffer.readu16(data, pos)
		pos += 2
		local b = table.create(nb)
		for i = 1, nb do
			b[i] = buffer.readu32(data, pos)
			pos += 4
		end
		local ok = buffer.readu8(data, pos) == 1
		local ll = buffer.readu16(data, pos + 1)
		local lbl = buffer.readstring(data, pos + 3, ll)
		pos += 3 + ll
		return { id = rid, position = p, look = lk, samples = samples, text = txt, nested = { a = a, b = b, c = { ok = ok, label = lbl } } }, pos
	elseif id == 18 then
		local p, vel
		if USE_VEC3_SIMD then
			p = buffer.readvectorf32x3(data, pos + 7)
			vel = buffer.readvectorf32x3(data, pos + 19)
		else
			p = harness.vec3(buffer.readf32(data, pos + 7), buffer.readf32(data, pos + 11), buffer.readf32(data, pos + 15))
			vel = harness.vec3(buffer.readf32(data, pos + 19), buffer.readf32(data, pos + 23), buffer.readf32(data, pos + 27))
		end
		return {
			active = buffer.readu8(data, pos) == 1,
			health = buffer.readu16(data, pos + 1),
			id = buffer.readu32(data, pos + 3),
			position = p,
			velocity = vel,
		}, pos + 31
	elseif id == 19 then
		local bl = buffer.readu16(data, pos)
		local br = buffer.readstring(data, pos + 2, bl)
		pos += 2 + bl
		local cl = buffer.readu16(data, pos)
		local cn = buffer.readstring(data, pos + 2, cl)
		pos += 2 + cl
		return {
			brand = br,
			carName = cn,
			carId = buffer.readu16(data, pos),
			available = buffer.readu8(data, pos + 2) == 1,
			dealers = buffer.readu8(data, pos + 3),
			price = buffer.readf64(data, pos + 4),
		}, pos + 12
	elseif id == 20 then
		return { a = buffer.readu32(data, pos), b = buffer.readu32(data, pos + 4), c = buffer.readu32(data, pos + 8) }, pos + 12
	elseif id == 21 then
		return {
			dir = readVec3(data, pos),
			sprint = buffer.readu8(data, pos + 12) == 1,
			seq = buffer.readu16(data, pos + 13),
		}, pos + 15
	elseif id == 22 then
		return {
			id = buffer.readu16(data, pos),
			at = readVec3(data, pos + 2),
			facing = readVec3(data, pos + 14),
			team = buffer.readu8(data, pos + 26),
			vitals = { health = buffer.readu16(data, pos + 27), shield = buffer.readu16(data, pos + 29), stamina = buffer.readf32(data, pos + 31) },
			stance = buffer.readu8(data, pos + 35),
		}, pos + 36
	elseif id == 23 then
		local n = buffer.readu16(data, pos)
		pos += 2
		local arr = table.create(n)
		for i = 1, n do
			arr[i] = {
				target = buffer.readu16(data, pos),
				amount = buffer.readu16(data, pos + 2),
				kind = buffer.readu8(data, pos + 4),
				critical = buffer.readu8(data, pos + 5) == 1,
				at = readVec3(data, pos + 6),
			}
			pos += 18
		end
		return arr, pos
	elseif id == 24 then
		local idx = buffer.readu8(data, pos)
		local fl = buffer.readu8(data, pos + 1)
		pos += 2
		if fl == 0 then
			return { index = idx, item = nil }, pos
		end
		local it: any = {
			id = buffer.readu16(data, pos),
			kind = buffer.readu8(data, pos + 2),
			rarity = buffer.readu8(data, pos + 3),
			count = buffer.readu16(data, pos + 4),
		}
		pos += 6
		if bit32.btest(fl, 2) then
			it.durability = buffer.readf32(data, pos)
			pos += 4
		end
		return { index = idx, item = it }, pos
	elseif id == 25 then
		local qid = buffer.readu16(data, pos)
		local st = buffer.readu8(data, pos + 2)
		local dn = buffer.readu8(data, pos + 3) == 1
		local np = buffer.readu16(data, pos + 4)
		pos += 6
		local pr = table.create(np)
		for i = 1, np do
			pr[i] = buffer.readu16(data, pos)
			pos += 2
		end
		return { id = qid, step = st, progress = pr, done = dn }, pos
	elseif id == 26 then
		local n = buffer.readu16(data, pos)
		pos += 2
		local mp: { [string]: number } = {}
		for _ = 1, n do
			local kl = buffer.readu16(data, pos)
			local k = buffer.readstring(data, pos + 2, kl)
			mp[k] = buffer.readu32(data, pos + 2 + kl)
			pos += 6 + kl
		end
		return mp, pos
	elseif id == 27 then
		local tag = buffer.readu8(data, pos)
		pos += 1
		if tag == 0 then
			return { Kind = "Dash", direction = readVec3(data, pos) }, pos + 12
		elseif tag == 1 then
			return { Kind = "Blink", to = readVec3(data, pos) }, pos + 12
		elseif tag == 2 then
			return { Kind = "Shield", seconds = buffer.readf32(data, pos) }, pos + 4
		elseif tag == 3 then
			return { Kind = "Heal", target = buffer.readu16(data, pos), amount = buffer.readu16(data, pos + 2) }, pos + 4
		else
			return {
				Kind = "Summon",
				creature = buffer.readu8(data, pos),
				at = readVec3(data, pos + 1),
				count = buffer.readu8(data, pos + 13),
			}, pos + 14
		end
	elseif id == 28 then
		return nil, pos
	else -- id == 29
		return {
			id = buffer.readu16(data, pos),
			x = buffer.readf32(data, pos + 2),
			y = buffer.readf32(data, pos + 6),
			z = buffer.readf32(data, pos + 10),
			vx = buffer.readf32(data, pos + 14),
			vy = buffer.readf32(data, pos + 18),
			vz = buffer.readf32(data, pos + 22),
			yaw = buffer.readf32(data, pos + 26),
			grounded = buffer.readu8(data, pos + 30) == 1,
		}, pos + 31
	end
end

-- Untrusted server-side payload reader: full bounds + finite float + tag/bool validation.
-- Returns (val, nextPos) on success, or (nil, -1) on any malformed wire input.
local function readPayloadSafe(id: number, data: buffer, pos: number, len: number): (any, number)
	if id == 1 then
		if pos + 1 > len then
			return nil, -1
		end
		return buffer.readu8(data, pos), pos + 1
	elseif id == 2 then
		if pos + 28 > len then
			return nil, -1
		end
		local eid = buffer.readu8(data, pos)
		local health = buffer.readu8(data, pos + 1)
		local p = readVec3Safe(data, pos + 2)
		if p == nil then
			return nil, -1
		end
		local vel = readVec3Safe(data, pos + 14)
		if vel == nil then
			return nil, -1
		end
		local nlen = buffer.readu16(data, pos + 26)
		local sPos = pos + 28
		if sPos + nlen + 3 > len then
			return nil, -1
		end
		local name = buffer.readstring(data, sPos, nlen)
		local tPos = sPos + nlen
		local run = buffer.readu8(data, tPos)
		if run > 1 then
			return nil, -1
		end
		return {
			id = eid,
			health = health,
			position = p,
			velocity = vel,
			name = name,
			isRunning = run == 1,
			animation = buffer.readu8(data, tPos + 1),
			team = buffer.readu8(data, tPos + 2),
		}, tPos + 3
	elseif id == 3 or id == 4 then
		if pos + 2 > len then
			return nil, -1
		end
		local n = buffer.readu16(data, pos)
		pos += 2
		if pos + n * 6 > len then
			return nil, -1
		end
		local arr = table.create(n)
		for i = 1, n do
			arr[i] = {
				id = buffer.readu8(data, pos),
				x = buffer.readu8(data, pos + 1),
				y = buffer.readu8(data, pos + 2),
				z = buffer.readu8(data, pos + 3),
				orientation = buffer.readu8(data, pos + 4),
				animation = buffer.readu8(data, pos + 5),
			}
			pos += 6
		end
		return arr, pos
	elseif id == 5 then
		if pos + 2 > len then
			return nil, -1
		end
		local n = buffer.readu16(data, pos)
		pos += 2
		local nBytes = bit32.rshift(n + 7, 3)
		if pos + nBytes > len then
			return nil, -1
		end
		return readBooleansPacked(data, pos, n)
	elseif id == 6 then
		if pos + 2 > len then
			return nil, -1
		end
		local n = buffer.readu16(data, pos)
		pos += 2
		if pos + n * 2 > len then
			return nil, -1
		end
		local arr = table.create(n)
		for i = 1, n do
			if pos + 2 > len then
				return nil, -1
			end
			local sl = buffer.readu16(data, pos)
			pos += 2
			if pos + sl > len then
				return nil, -1
			end
			arr[i] = buffer.readstring(data, pos, sl)
			pos += sl
		end
		return arr, pos
	elseif id == 7 then
		if pos + 2 > len then
			return nil, -1
		end
		local n = buffer.readu16(data, pos)
		pos += 2
		if pos + n * 12 > len then
			return nil, -1
		end
		local arr = table.create(n)
		if USE_VEC3_SIMD then
			for i = 1, n do
				local v = buffer.readvectorf32x3(data, pos)
				if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
					return nil, -1
				end
				arr[i] = v
				pos += 12
			end
		else
			for i = 1, n do
				local x, y, z = buffer.readf32(data, pos), buffer.readf32(data, pos + 4), buffer.readf32(data, pos + 8)
				if (x - x) + (y - y) + (z - z) ~= 0 then
					return nil, -1
				end
				arr[i] = harness.vec3(x, y, z)
				pos += 12
			end
		end
		return arr, pos
	elseif id == 8 or id == 11 then
		if pos + 16 > len then
			return nil, -1
		end
		local x, y, z = buffer.readf32(data, pos + 2), buffer.readf32(data, pos + 6), buffer.readf32(data, pos + 10)
		if (x - x) + (y - y) + (z - z) ~= 0 then
			return nil, -1
		end
		local fl = buffer.readu8(data, pos + 15)
		return {
			id = buffer.readu16(data, pos),
			x = x,
			y = y,
			z = z,
			health = buffer.readu8(data, pos + 14),
			moving = bit32.btest(fl, 1),
			crouched = bit32.btest(fl, 2),
		}, pos + 16
	elseif id == 9 then
		if pos + 4 > len then
			return nil, -1
		end
		local fl = buffer.readu8(data, pos + 3)
		return {
			move = buffer.readu8(data, pos),
			turn = buffer.readi16(data, pos + 1),
			jump = bit32.btest(fl, 1),
			sprint = bit32.btest(fl, 2),
		}, pos + 4
	elseif id == 10 then
		if pos + 2 > len then
			return nil, -1
		end
		local n = buffer.readu16(data, pos)
		pos += 2
		if pos + n * 16 > len then
			return nil, -1
		end
		local arr = table.create(n)
		for i = 1, n do
			local x, y, z = buffer.readf32(data, pos + 2), buffer.readf32(data, pos + 6), buffer.readf32(data, pos + 10)
			if (x - x) + (y - y) + (z - z) ~= 0 then
				return nil, -1
			end
			local fl = buffer.readu8(data, pos + 15)
			arr[i] = {
				id = buffer.readu16(data, pos),
				x = x,
				y = y,
				z = z,
				health = buffer.readu8(data, pos + 14),
				moving = bit32.btest(fl, 1),
				crouched = bit32.btest(fl, 2),
			}
			pos += 16
		end
		return arr, pos
	elseif id == 12 then
		if pos + 5 > len then
			return nil, -1
		end
		local en = buffer.readu8(data, pos + 4)
		if en > 1 then
			return nil, -1
		end
		return { sequence = buffer.readu32(data, pos), enabled = en == 1 }, pos + 5
	elseif id == 13 then
		if pos + 23 > len then
			return nil, -1
		end
		local p = readVec3Safe(data, pos + 6)
		local yaw = buffer.readf32(data, pos + 18)
		if p == nil or isNonFinite(yaw) then
			return nil, -1
		end
		return {
			sequence = buffer.readu32(data, pos),
			entityId = buffer.readu16(data, pos + 4),
			position = p,
			yaw = yaw,
			health = buffer.readu8(data, pos + 22),
		}, pos + 23
	elseif id == 14 then
		if pos + 4 > len then
			return nil, -1
		end
		return buffer.readu32(data, pos), pos + 4
	elseif id == 15 then
		if pos + 7 > len then
			return nil, -1
		end
		local rid = buffer.readu32(data, pos)
		local fl = buffer.readu8(data, pos + 4)
		if fl > 1 then
			return nil, -1
		end
		local cl = buffer.readu16(data, pos + 5)
		if pos + 7 + cl > len then
			return nil, -1
		end
		return { id = rid, flag = fl == 1, code = buffer.readstring(data, pos + 7, cl) }, pos + 7 + cl
	elseif id == 16 then
		if pos + 35 > len then
			return nil, -1
		end
		local rid = buffer.readu32(data, pos)
		local p = readVec3Safe(data, pos + 4)
		local lk = readVec3Safe(data, pos + 16)
		if p == nil or lk == nil then
			return nil, -1
		end
		local st = { hp = buffer.readu16(data, pos + 28), mana = buffer.readu16(data, pos + 30), speed = buffer.readu8(data, pos + 32) }
		local nt = buffer.readu16(data, pos + 33)
		pos += 35
		if pos + nt * 2 > len then
			return nil, -1
		end
		local tags = table.create(nt)
		for i = 1, nt do
			if pos + 2 > len then
				return nil, -1
			end
			local sl = buffer.readu16(data, pos)
			pos += 2
			if pos + sl > len then
				return nil, -1
			end
			tags[i] = buffer.readstring(data, pos, sl)
			pos += sl
		end
		return { id = rid, position = p, look = lk, stats = st, tags = tags }, pos
	elseif id == 17 then
		if pos + 30 > len then
			return nil, -1
		end
		local rid = buffer.readu32(data, pos)
		local p = readVec3Safe(data, pos + 4)
		local lk = readVec3Safe(data, pos + 16)
		if p == nil or lk == nil then
			return nil, -1
		end
		local ns = buffer.readu16(data, pos + 28)
		pos += 30
		if pos + ns * 4 + 2 > len then
			return nil, -1
		end
		local samples = table.create(ns)
		for i = 1, ns do
			samples[i] = buffer.readu32(data, pos)
			pos += 4
		end
		local tl = buffer.readu16(data, pos)
		pos += 2
		if pos + tl + 2 > len then
			return nil, -1
		end
		local txt = buffer.readstring(data, pos, tl)
		pos += tl
		local na = buffer.readu16(data, pos)
		pos += 2
		if pos + na * 4 + 2 > len then
			return nil, -1
		end
		local a = table.create(na)
		for i = 1, na do
			a[i] = buffer.readu32(data, pos)
			pos += 4
		end
		local nb = buffer.readu16(data, pos)
		pos += 2
		if pos + nb * 4 + 3 > len then
			return nil, -1
		end
		local b = table.create(nb)
		for i = 1, nb do
			b[i] = buffer.readu32(data, pos)
			pos += 4
		end
		local okb = buffer.readu8(data, pos)
		if okb > 1 then
			return nil, -1
		end
		local ll = buffer.readu16(data, pos + 1)
		pos += 3
		if pos + ll > len then
			return nil, -1
		end
		local lbl = buffer.readstring(data, pos, ll)
		pos += ll
		return { id = rid, position = p, look = lk, samples = samples, text = txt, nested = { a = a, b = b, c = { ok = okb == 1, label = lbl } } }, pos
	elseif id == 18 then
		if pos + 31 > len then
			return nil, -1
		end
		local act = buffer.readu8(data, pos)
		if act > 1 then
			return nil, -1
		end
		local p = readVec3Safe(data, pos + 7)
		local vel = readVec3Safe(data, pos + 19)
		if p == nil or vel == nil then
			return nil, -1
		end
		return {
			active = act == 1,
			health = buffer.readu16(data, pos + 1),
			id = buffer.readu32(data, pos + 3),
			position = p,
			velocity = vel,
		}, pos + 31
	elseif id == 19 then
		if pos + 2 > len then
			return nil, -1
		end
		local bl = buffer.readu16(data, pos)
		pos += 2
		if pos + bl + 2 > len then
			return nil, -1
		end
		local br = buffer.readstring(data, pos, bl)
		pos += bl
		local cl = buffer.readu16(data, pos)
		pos += 2
		if pos + cl + 12 > len then
			return nil, -1
		end
		local cn = buffer.readstring(data, pos, cl)
		pos += cl
		local av = buffer.readu8(data, pos + 2)
		local price = buffer.readf64(data, pos + 4)
		if av > 1 or isNonFinite(price) then
			return nil, -1
		end
		return {
			brand = br,
			carName = cn,
			carId = buffer.readu16(data, pos),
			available = av == 1,
			dealers = buffer.readu8(data, pos + 3),
			price = price,
		}, pos + 12
	elseif id == 20 then
		if pos + 12 > len then
			return nil, -1
		end
		return { a = buffer.readu32(data, pos), b = buffer.readu32(data, pos + 4), c = buffer.readu32(data, pos + 8) }, pos + 12
	elseif id == 21 then
		if pos + 15 > len then
			return nil, -1
		end
		local dir = readVec3Safe(data, pos)
		local sp = buffer.readu8(data, pos + 12)
		if dir == nil or sp > 1 then
			return nil, -1
		end
		return { dir = dir, sprint = sp == 1, seq = buffer.readu16(data, pos + 13) }, pos + 15
	elseif id == 22 then
		if pos + 36 > len then
			return nil, -1
		end
		local at = readVec3Safe(data, pos + 2)
		local fc = readVec3Safe(data, pos + 14)
		local st = buffer.readf32(data, pos + 31)
		if at == nil or fc == nil or isNonFinite(st) then
			return nil, -1
		end
		return {
			id = buffer.readu16(data, pos),
			at = at,
			facing = fc,
			team = buffer.readu8(data, pos + 26),
			vitals = { health = buffer.readu16(data, pos + 27), shield = buffer.readu16(data, pos + 29), stamina = st },
			stance = buffer.readu8(data, pos + 35),
		}, pos + 36
	elseif id == 23 then
		if pos + 2 > len then
			return nil, -1
		end
		local n = buffer.readu16(data, pos)
		pos += 2
		if pos + n * 18 > len then
			return nil, -1
		end
		local arr = table.create(n)
		for i = 1, n do
			local cr = buffer.readu8(data, pos + 5)
			local at = readVec3Safe(data, pos + 6)
			if cr > 1 or at == nil then
				return nil, -1
			end
			arr[i] = {
				target = buffer.readu16(data, pos),
				amount = buffer.readu16(data, pos + 2),
				kind = buffer.readu8(data, pos + 4),
				critical = cr == 1,
				at = at,
			}
			pos += 18
		end
		return arr, pos
	elseif id == 24 then
		if pos + 2 > len then
			return nil, -1
		end
		local idx = buffer.readu8(data, pos)
		local fl = buffer.readu8(data, pos + 1)
		pos += 2
		if fl == 0 then
			return { index = idx, item = nil }, pos
		elseif fl ~= 1 and fl ~= 3 then
			return nil, -1
		end
		if pos + 6 > len then
			return nil, -1
		end
		local it: any = {
			id = buffer.readu16(data, pos),
			kind = buffer.readu8(data, pos + 2),
			rarity = buffer.readu8(data, pos + 3),
			count = buffer.readu16(data, pos + 4),
		}
		pos += 6
		if fl == 3 then
			if pos + 4 > len then
				return nil, -1
			end
			local dur = buffer.readf32(data, pos)
			if isNonFinite(dur) then
				return nil, -1
			end
			it.durability = dur
			pos += 4
		end
		return { index = idx, item = it }, pos
	elseif id == 25 then
		if pos + 6 > len then
			return nil, -1
		end
		local qid = buffer.readu16(data, pos)
		local st = buffer.readu8(data, pos + 2)
		local dn = buffer.readu8(data, pos + 3)
		if dn > 1 then
			return nil, -1
		end
		local np = buffer.readu16(data, pos + 4)
		pos += 6
		if pos + np * 2 > len then
			return nil, -1
		end
		local pr = table.create(np)
		for i = 1, np do
			pr[i] = buffer.readu16(data, pos)
			pos += 2
		end
		return { id = qid, step = st, progress = pr, done = dn == 1 }, pos
	elseif id == 26 then
		if pos + 2 > len then
			return nil, -1
		end
		local n = buffer.readu16(data, pos)
		pos += 2
		if pos + n * 6 > len then
			return nil, -1
		end
		local mp: { [string]: number } = {}
		for _ = 1, n do
			if pos + 2 > len then
				return nil, -1
			end
			local kl = buffer.readu16(data, pos)
			pos += 2
			if pos + kl + 4 > len then
				return nil, -1
			end
			local k = buffer.readstring(data, pos, kl)
			pos += kl
			mp[k] = buffer.readu32(data, pos)
			pos += 4
		end
		return mp, pos
	elseif id == 27 then
		if pos + 1 > len then
			return nil, -1
		end
		local tag = buffer.readu8(data, pos)
		pos += 1
		if tag == 0 then
			if pos + 12 > len then
				return nil, -1
			end
			local d = readVec3Safe(data, pos)
			if d == nil then
				return nil, -1
			end
			return { Kind = "Dash", direction = d }, pos + 12
		elseif tag == 1 then
			if pos + 12 > len then
				return nil, -1
			end
			local t = readVec3Safe(data, pos)
			if t == nil then
				return nil, -1
			end
			return { Kind = "Blink", to = t }, pos + 12
		elseif tag == 2 then
			if pos + 4 > len then
				return nil, -1
			end
			local sec = buffer.readf32(data, pos)
			if isNonFinite(sec) then
				return nil, -1
			end
			return { Kind = "Shield", seconds = sec }, pos + 4
		elseif tag == 3 then
			if pos + 4 > len then
				return nil, -1
			end
			return { Kind = "Heal", target = buffer.readu16(data, pos), amount = buffer.readu16(data, pos + 2) }, pos + 4
		elseif tag == 4 then
			if pos + 14 > len then
				return nil, -1
			end
			local at = readVec3Safe(data, pos + 1)
			if at == nil then
				return nil, -1
			end
			return {
				Kind = "Summon",
				creature = buffer.readu8(data, pos),
				at = at,
				count = buffer.readu8(data, pos + 13),
			}, pos + 14
		end
		return nil, -1
	elseif id == 28 then
		return nil, pos
	elseif id == 29 then
		if pos + 31 > len then
			return nil, -1
		end
		local x, y, z = buffer.readf32(data, pos + 2), buffer.readf32(data, pos + 6), buffer.readf32(data, pos + 10)
		local vx, vy, vz = buffer.readf32(data, pos + 14), buffer.readf32(data, pos + 18), buffer.readf32(data, pos + 22)
		local yaw = buffer.readf32(data, pos + 26)
		local gr = buffer.readu8(data, pos + 30)
		if gr > 1 or (x - x) + (y - y) + (z - z) + (vx - vx) + (vy - vy) + (vz - vz) + (yaw - yaw) ~= 0 then
			return nil, -1
		end
		return {
			id = buffer.readu16(data, pos),
			x = x,
			y = y,
			z = z,
			vx = vx,
			vy = vy,
			vz = vz,
			yaw = yaw,
			grounded = gr == 1,
		}, pos + 31
	end
	return nil, -1
end

local function createPair(direction: Types.Direction, playerCount: number?, suite: string?): Types.Pair
	local isMany = suite == "many128"
	local isDownload = direction == "download"
	local nPlayers = playerCount or 1
	local maxId = if isMany then 128 else 29
	local idMap = if isMany then MANY_IDS else EVENT_IDS

	-- Direct numeric listener slots (zero string-hash lookups on decode).
	local singleCb: { [number]: ((any, number?) -> ())? } = table.create(maxId)
	local multiCb: { [number]: { (any, number?) -> () }? } = table.create(maxId)
	local batchSingleCb: { [number]: (({ any }, number?) -> ())? } = table.create(maxId)
	local batchMultiCb: { [number]: { ({ any }, number?) -> () }? } = table.create(maxId)

	local rpcHandler: ((number, number?) -> boolean)? = nil
	local closed = false

	-- Flat upvalue queues for player 1 & broadcast; table array only for extra players 2..N.
	local q1Buf = buffer.create(1024)
	local q1Cap = 1024
	local q1Pos = 0

	local bBuf = buffer.create(1024)
	local bCap = 1024
	local bPos = 0

	local extraQueues: { { buf: buffer, cap: number, pos: number } }? = nil
	if nPlayers > 1 then
		local eq = table.create(nPlayers)
		for i = 2, nPlayers do
			eq[i] = { buf = buffer.create(1024), cap = 1024, pos = 0 }
		end
		extraQueues = eq
	end

	-- Flat parallel capture buffers (zero per-packet wrapper table allocations).
	local capBufs: { buffer } = table.create(nPlayers)
	local capPids: { number } = table.create(nPlayers)
	local capN = 0
	local rawList: { buffer } = {}

	-- Reusable flat staging arrays for atomic server-side validation (upload / deliverRaw).
	local dIds: { number } = {}
	local dVals: { any } = {}
	local dBatch: { boolean } = {}

	local function dispatchOne(id: number, val: any, playerIdx: number)
		local cb = singleCb[id]
		if cb then
			cb(val, playerIdx)
			return
		end
		local list = multiCb[id]
		if list then
			for j = 1, #list do
				list[j](val, playerIdx)
			end
		end
	end

	local function dispatchBatch(id: number, items: { any }, playerIdx: number)
		local bcb = batchSingleCb[id]
		if bcb then
			bcb(items, playerIdx)
			return
		end
		local blist = batchMultiCb[id]
		if blist then
			for j = 1, #blist do
				blist[j](items, playerIdx)
			end
			return
		end
		-- Fallback: deliver each item to regular on() listeners if no onBatch is registered.
		local cb = singleCb[id]
		if cb then
			for i = 1, #items do
				cb(items[i], playerIdx)
			end
			return
		end
		local list = multiCb[id]
		if list then
			local nl = #list
			for i = 1, #items do
				local item = items[i]
				for j = 1, nl do
					list[j](item, playerIdx)
				end
			end
		end
	end

	local function decodeTrusted(data: buffer, playerIdx: number)
		local len = buffer.len(data)
		if len == 0 or closed then
			return
		end
		if isMany then
			local pos = 0
			while pos < len do
				local id = buffer.readu8(data, pos)
				local cb = singleCb[id]
				if cb then
					cb(buffer.readu8(data, pos + 1), playerIdx)
					pos += 2
					while pos < len and buffer.readu8(data, pos) == id do
						cb(buffer.readu8(data, pos + 1), playerIdx)
						pos += 2
					end
				else
					local val = buffer.readu8(data, pos + 1)
					pos += 2
					local list = multiCb[id]
					if list then
						for j = 1, #list do
							list[j](val, playerIdx)
						end
					end
				end
			end
			return
		end
		local pos = 0
		while pos < len do
			local id = buffer.readu8(data, pos)
			pos += 1
			if id == 1 then -- SingleU8 lookahead fast path
				local cb = singleCb[1]
				if cb then
					cb(buffer.readu8(data, pos), playerIdx)
					pos += 1
					while pos < len and buffer.readu8(data, pos) == 1 do
						cb(buffer.readu8(data, pos + 1), playerIdx)
						pos += 2
					end
				else
					local val = buffer.readu8(data, pos)
					pos += 1
					dispatchOne(1, val, playerIdx)
				end
			elseif id == 2 then -- Mixed lookahead fast path
				local cb = singleCb[2]
				if cb then
					while true do
						local val
						val, pos = readPayloadTrusted(2, data, pos)
						cb(val, playerIdx)
						if pos >= len or buffer.readu8(data, pos) ~= 2 then
							break
						end
						pos += 1
					end
				else
					local val
					val, pos = readPayloadTrusted(2, data, pos)
					dispatchOne(2, val, playerIdx)
				end
			elseif id == 18 then -- VNetFrameEntity lookahead fast path
				local cb = singleCb[18]
				if cb then
					while true do
						local p, vel
						if USE_VEC3_SIMD then
							p = buffer.readvectorf32x3(data, pos + 7)
							vel = buffer.readvectorf32x3(data, pos + 19)
						else
							p = harness.vec3(buffer.readf32(data, pos + 7), buffer.readf32(data, pos + 11), buffer.readf32(data, pos + 15))
							vel = harness.vec3(buffer.readf32(data, pos + 19), buffer.readf32(data, pos + 23), buffer.readf32(data, pos + 27))
						end
						cb({
							active = buffer.readu8(data, pos) == 1,
							health = buffer.readu16(data, pos + 1),
							id = buffer.readu32(data, pos + 3),
							position = p,
							velocity = vel,
						}, playerIdx)
						pos += 31
						if pos >= len or buffer.readu8(data, pos) ~= 18 then
							break
						end
						pos += 1
					end
				else
					local val
					val, pos = readPayloadTrusted(18, data, pos)
					dispatchOne(18, val, playerIdx)
				end
			elseif id == BATCH_OP then -- Opcode 254 batch frame: [254][subId:u8][count:u16][items...]
				local subId = buffer.readu8(data, pos)
				local n = buffer.readu16(data, pos + 1)
				pos += 3
				local items = table.create(n)
				if subId == 1 then
					for i = 1, n do
						items[i] = buffer.readu8(data, pos)
						pos += 1
					end
				else
					for i = 1, n do
						local item
						item, pos = readPayloadTrusted(subId, data, pos)
						items[i] = item
					end
				end
				dispatchBatch(subId, items, playerIdx)
			else
				local val
				val, pos = readPayloadTrusted(id, data, pos)
				dispatchOne(id, val, playerIdx)
			end
		end
	end

	local function decodeSafe(data: buffer, playerIdx: number)
		local len = buffer.len(data)
		if len == 0 then
			return
		end
		if isMany then
			local pos = 0
			local dc = 0
			while pos < len do
				if pos + 2 > len then
					return
				end
				local id = buffer.readu8(data, pos)
				if id < 1 or id > 128 then
					return
				end
				dc += 1
				dIds[dc] = id
				dVals[dc] = buffer.readu8(data, pos + 1)
				pos += 2
			end
			if closed then
				return
			end
			for i = 1, dc do
				dispatchOne(dIds[i], dVals[i], playerIdx)
			end
			return
		end
		local pos = 0
		local dc = 0
		while pos < len do
			local id = buffer.readu8(data, pos)
			pos += 1
			if id == BATCH_OP then
				if pos + 3 > len then
					return
				end
				local subId = buffer.readu8(data, pos)
				if subId < 1 or subId > 29 then
					return
				end
				local n = buffer.readu16(data, pos + 1)
				pos += 3
				local items = table.create(n)
				if subId == 1 then
					if pos + n > len then
						return
					end
					for i = 1, n do
						items[i] = buffer.readu8(data, pos)
						pos += 1
					end
				else
					for i = 1, n do
						local item
						item, pos = readPayloadSafe(subId, data, pos, len)
						if pos < 0 then
							return
						end
						items[i] = item
					end
				end
				dc += 1
				dIds[dc] = subId
				dVals[dc] = items
				dBatch[dc] = true
			else
				if id < 1 or id > 29 then
					return
				end
				local val
				val, pos = readPayloadSafe(id, data, pos, len)
				if pos < 0 then
					return
				end
				dc += 1
				dIds[dc] = id
				dVals[dc] = val
				dBatch[dc] = false
			end
		end
		if closed then
			return
		end
		for i = 1, dc do
			if dBatch[i] then
				dispatchBatch(dIds[i], dVals[i], playerIdx)
			else
				dispatchOne(dIds[i], dVals[i], playerIdx)
			end
		end
	end

	local decodeActive = if isDownload then decodeTrusted else decodeSafe

	local function writeBatchToBuf(buf: buffer, cap: number, pos: number, id: number, values: { any }): (buffer, number, number)
		local n = #values
		if id == 1 then
			if pos + 4 + n > cap then
				buf, cap = grow(buf, cap, pos + 4 + n)
			end
			buffer.writeu8(buf, pos, BATCH_OP)
			buffer.writeu8(buf, pos + 1, 1)
			buffer.writeu16(buf, pos + 2, n)
			local o = pos + 4
			for i = 1, n do
				buffer.writeu8(buf, o, values[i])
				o += 1
			end
			return buf, cap, o
		end
		-- Generic batch fallback: encode header then payload bodies using per-id writer (stripping leading id byte)
		if pos + 4 > cap then
			buf, cap = grow(buf, cap, pos + 4)
		end
		buffer.writeu8(buf, pos, BATCH_OP)
		buffer.writeu8(buf, pos + 1, id)
		buffer.writeu16(buf, pos + 2, n)
		local o = pos + 4
		local w = WRITERS_BY_ID[id]
		for i = 1, n do
			local startPos = o
			buf, cap, o = w(buf, cap, startPos, values[i])
			-- Shift payload left by 1 byte to drop the per-item id written by WRITERS_BY_ID
			local payloadLen = o - startPos - 1
			if payloadLen > 0 then
				buffer.copy(buf, startPos, buf, startPos + 1, payloadLen)
			end
			o -= 1
		end
		return buf, cap, o
	end

	return {
		send = function(event: string, value: any, playerIndex: number?)
			if closed then
				return
			end
			if isMany then
				local mid = MANY_IDS[event]
				if not mid then
					error(`raw_buffer: unknown many128 event {event}`)
				end
				if not playerIndex or playerIndex == 1 then
					if q1Pos + 2 > q1Cap then
						q1Buf, q1Cap = grow(q1Buf, q1Cap, q1Pos + 2)
					end
					buffer.writeu8(q1Buf, q1Pos, mid)
					buffer.writeu8(q1Buf, q1Pos + 1, value)
					q1Pos += 2
				else
					local q = (extraQueues :: any)[playerIndex]
					local buf, cap, pos = q.buf, q.cap, q.pos
					if pos + 2 > cap then
						buf, cap = grow(buf, cap, pos + 2)
					end
					buffer.writeu8(buf, pos, mid)
					buffer.writeu8(buf, pos + 1, value)
					q.buf, q.cap, q.pos = buf, cap, pos + 2
				end
				return
			end
			local w = WRITERS_BY_NAME[event]
			if not w then
				error(`raw_buffer: unknown event {event}`)
			end
			if not playerIndex or playerIndex == 1 then
				q1Buf, q1Cap, q1Pos = w(q1Buf, q1Cap, q1Pos, value)
			else
				local q = (extraQueues :: any)[playerIndex]
				q.buf, q.cap, q.pos = w(q.buf, q.cap, q.pos, value)
			end
		end,
		sendMany = function(event: string, values: { any }, playerIndex: number?)
			if closed then
				return
			end
			local id = idMap[event]
			if not id then
				error(`raw_buffer: unknown event {event}`)
			end
			if not playerIndex or playerIndex == 1 then
				q1Buf, q1Cap, q1Pos = writeBatchToBuf(q1Buf, q1Cap, q1Pos, id, values)
			else
				local q = (extraQueues :: any)[playerIndex]
				q.buf, q.cap, q.pos = writeBatchToBuf(q.buf, q.cap, q.pos, id, values)
			end
		end,
		broadcast = function(event: string, value: any)
			if closed then
				return
			end
			if isMany then
				local mid = MANY_IDS[event]
				if not mid then
					error(`raw_buffer: unknown many128 event {event}`)
				end
				if bPos + 2 > bCap then
					bBuf, bCap = grow(bBuf, bCap, bPos + 2)
				end
				buffer.writeu8(bBuf, bPos, mid)
				buffer.writeu8(bBuf, bPos + 1, value)
				bPos += 2
				return
			end
			local w = WRITERS_BY_NAME[event]
			if not w then
				error(`raw_buffer: unknown event {event}`)
			end
			bBuf, bCap, bPos = w(bBuf, bCap, bPos, value)
		end,
		on = function(event: string, fn: (any, number?) -> ()): () -> ()
			local id = idMap[event]
			if not id then
				error(`raw_buffer: unknown event {event}`)
			end
			local curSingle = singleCb[id]
			local curMulti = multiCb[id]
			if curMulti then
				table.insert(curMulti, fn)
			elseif curSingle then
				multiCb[id] = { curSingle, fn }
				singleCb[id] = nil
			else
				singleCb[id] = fn
			end
			local active = true
			return function()
				if not active then
					return
				end
				active = false
				if singleCb[id] == fn then
					singleCb[id] = nil
					return
				end
				local list = multiCb[id]
				if list then
					local idx = table.find(list, fn)
					if idx then
						table.remove(list, idx)
					end
					if #list == 1 then
						singleCb[id] = list[1]
						multiCb[id] = nil
					elseif #list == 0 then
						multiCb[id] = nil
					end
				end
			end
		end,
		onBatch = function(event: string, fn: ({ any }, number?) -> ()): () -> ()
			local id = idMap[event]
			if not id then
				error(`raw_buffer: unknown event {event}`)
			end
			local curSingle = batchSingleCb[id]
			local curMulti = batchMultiCb[id]
			if curMulti then
				table.insert(curMulti, fn)
			elseif curSingle then
				batchMultiCb[id] = { curSingle, fn }
				batchSingleCb[id] = nil
			else
				batchSingleCb[id] = fn
			end
			local active = true
			return function()
				if not active then
					return
				end
				active = false
				if batchSingleCb[id] == fn then
					batchSingleCb[id] = nil
					return
				end
				local list = batchMultiCb[id]
				if list then
					local idx = table.find(list, fn)
					if idx then
						table.remove(list, idx)
					end
					if #list == 1 then
						batchSingleCb[id] = list[1]
						batchMultiCb[id] = nil
					elseif #list == 0 then
						batchMultiCb[id] = nil
					end
				end
			end
		end,
		flush = function()
			capN = 0
			table.clear(rawList)
			if bPos > 0 then
				local out = buffer.create(bPos)
				buffer.copy(out, 0, bBuf, 0, bPos)
				bPos = 0
				table.insert(rawList, out)
				for p = 1, nPlayers do
					capN += 1
					capBufs[capN] = out
					capPids[capN] = p
				end
			end
			if q1Pos > 0 then
				local out = buffer.create(q1Pos)
				buffer.copy(out, 0, q1Buf, 0, q1Pos)
				q1Pos = 0
				table.insert(rawList, out)
				capN += 1
				capBufs[capN] = out
				capPids[capN] = 1
			end
			if extraQueues then
				for p = 2, nPlayers do
					local q = extraQueues[p]
					if q.pos > 0 then
						local out = buffer.create(q.pos)
						buffer.copy(out, 0, q.buf, 0, q.pos)
						q.pos = 0
						table.insert(rawList, out)
						capN += 1
						capBufs[capN] = out
						capPids[capN] = p
					end
				end
			end
		end,
		deliver = function(): (number, number)
			local bytes = 0
			for i = 1, capN do
				local data = capBufs[i]
				bytes += buffer.len(data)
				decodeActive(data, capPids[i])
			end
			return capN, bytes
		end,
		deliverRaw = function(data: buffer)
			decodeSafe(data, 1)
		end,
		lastPackets = function(): { buffer }
			return rawList
		end,
		rpcHandle = function(fn: (number, number?) -> boolean)
			rpcHandler = fn
			return function()
				if rpcHandler == fn then
					rpcHandler = nil
				end
			end
		end,
		rpcCall = function(req: number): boolean
			local reqBuf = buffer.create(4)
			buffer.writeu16(reqBuf, 0, 1)
			buffer.writeu16(reqBuf, 2, req)
			local rReq = buffer.readu16(reqBuf, 2)
			local h = assert(rpcHandler, "no rpc handler")
			local res = h(rReq, 1)
			local resBuf = buffer.create(3)
			buffer.writeu16(resBuf, 0, 1)
			buffer.writeu8(resBuf, 2, if res then 1 else 0)
			return buffer.readu8(resBuf, 2) == 1
		end,
		destroy = function()
			closed = true
			table.clear(singleCb)
			table.clear(multiCb)
			table.clear(batchSingleCb)
			table.clear(batchMultiCb)
			capN = 0
			table.clear(rawList)
			rpcHandler = nil
		end,
	}
end

-- Hand-written compact + view + delta Pareto variants (true ceiling baseline for Track B).
local snapScratch = buffer.create(4096)
local snapScratchCap = 4096

local function encodeSnapshotRaw(entities: { any }): buffer
	local n = #entities
	local need = 2 + n * 31
	if need > snapScratchCap then
		snapScratch, snapScratchCap = grow(snapScratch, snapScratchCap, need)
	end
	local out = snapScratch
	buffer.writeu16(out, 0, n)
	local o = 2
	for i = 1, n do
		local e = entities[i]
		local flags = (if e.grounded then 1 else 0) + (if e.sprinting then 2 else 0) + (if e.blocking then 4 else 0) + (if e.stunned then 8 else 0) + (if e.inCombat then 16 else 0) + (if e.visible then 32 else 0) + (if e.targetId ~= nil then 64 else 0)
		local act = ACTION_TO_ID[e.action] or 0
		buffer.writeu16(out, o, flags + act * 128)
		buffer.writeu16(out, o + 2, e.id)
		buffer.writef32(out, o + 4, e.px)
		buffer.writef32(out, o + 8, e.py)
		buffer.writef32(out, o + 12, e.pz)
		buffer.writei16(out, o + 16, e.qx)
		buffer.writei16(out, o + 18, e.qy)
		buffer.writei16(out, o + 20, e.qz)
		buffer.writei16(out, o + 22, math.round(e.vx * 16))
		buffer.writei16(out, o + 24, math.round(e.vy * 16))
		buffer.writei16(out, o + 26, math.round(e.vz * 16))
		buffer.writeu8(out, o + 28, e.hp)
		o += 29
		if e.targetId ~= nil then
			buffer.writeu16(out, o, e.targetId)
			o += 2
		end
	end
	local trimmed = buffer.create(o)
	buffer.copy(trimmed, 0, out, 0, o)
	return trimmed
end

local function decodeSnapshotRaw(b: buffer): { any }
	local n = buffer.readu16(b, 0)
	local out = table.create(n)
	local o = 2
	for i = 1, n do
		local hdr = buffer.readu16(b, o)
		local id = buffer.readu16(b, o + 2)
		local px, py, pz = buffer.readf32(b, o + 4), buffer.readf32(b, o + 8), buffer.readf32(b, o + 12)
		local qx, qy, qz = buffer.readi16(b, o + 16), buffer.readi16(b, o + 18), buffer.readi16(b, o + 20)
		local vx, vy, vz = buffer.readi16(b, o + 22) / 16, buffer.readi16(b, o + 24) / 16, buffer.readi16(b, o + 26) / 16
		local hp = buffer.readu8(b, o + 28)
		o += 29
		local tid: number? = nil
		if bit32.btest(hdr, 64) then
			tid = buffer.readu16(b, o)
			o += 2
		end
		out[i] = {
			id = id,
			px = px,
			py = py,
			pz = pz,
			qx = qx,
			qy = qy,
			qz = qz,
			vx = vx,
			vy = vy,
			vz = vz,
			hp = hp,
			grounded = bit32.btest(hdr, 1),
			sprinting = bit32.btest(hdr, 2),
			blocking = bit32.btest(hdr, 4),
			stunned = bit32.btest(hdr, 8),
			inCombat = bit32.btest(hdr, 16),
			visible = bit32.btest(hdr, 32),
			targetId = tid,
			action = ACTION_LIST[bit32.extract(hdr, 7, 2) + 1],
		}
	end
	return out
end

-- Zero-row-allocation streaming view decoder: decodes EVERY field into a single reused view table
-- (apples-to-apples with Ion's decodeEach / onView, never skipping field reads).
local snapView: any = {
	id = 0,
	px = 0,
	py = 0,
	pz = 0,
	qx = 0,
	qy = 0,
	qz = 0,
	vx = 0,
	vy = 0,
	vz = 0,
	hp = 0,
	grounded = false,
	sprinting = false,
	blocking = false,
	stunned = false,
	inCombat = false,
	visible = false,
	targetId = nil,
	action = "idle",
}

local function decodeViewSnapshotRaw(b: buffer): number
	local n = buffer.readu16(b, 0)
	local o = 2
	local view = snapView
	local sum = 0
	for _ = 1, n do
		local hdr = buffer.readu16(b, o)
		local id = buffer.readu16(b, o + 2)
		view.id = id
		view.px = buffer.readf32(b, o + 4)
		view.py = buffer.readf32(b, o + 8)
		view.pz = buffer.readf32(b, o + 12)
		view.qx = buffer.readi16(b, o + 16)
		view.qy = buffer.readi16(b, o + 18)
		view.qz = buffer.readi16(b, o + 20)
		view.vx = buffer.readi16(b, o + 22) / 16
		view.vy = buffer.readi16(b, o + 24) / 16
		view.vz = buffer.readi16(b, o + 26) / 16
		local hp = buffer.readu8(b, o + 28)
		view.hp = hp
		o += 29
		if bit32.btest(hdr, 64) then
			view.targetId = buffer.readu16(b, o)
			o += 2
		else
			view.targetId = nil
		end
		view.grounded = bit32.btest(hdr, 1)
		view.sprinting = bit32.btest(hdr, 2)
		view.blocking = bit32.btest(hdr, 4)
		view.stunned = bit32.btest(hdr, 8)
		view.inCombat = bit32.btest(hdr, 16)
		view.visible = bit32.btest(hdr, 32)
		view.action = ACTION_LIST[bit32.extract(hdr, 7, 2) + 1]
		sum += id + hp
	end
	return sum
end

-- Hand-written aligned-order CoW delta encoder/decoder for entity snapshots.
-- Mode byte 0: aligned order [0][changedCount:u16]([idx:u16][mask:u24][changed fields...])
-- Mode byte 1: general fallback full snapshot [1][encodeSnapshotRaw payload]
local deltaScratch = buffer.create(4096)
local deltaScratchCap = 4096

local function encodeDeltaSnapshotRaw(base: { any }, cur: { any }): buffer
	local n = #cur
	if #base ~= n then
		local full = encodeSnapshotRaw(cur)
		local flen = buffer.len(full)
		local out = buffer.create(1 + flen)
		buffer.writeu8(out, 0, 1)
		buffer.copy(out, 1, full, 0, flen)
		return out
	end
	local need = 3 + n * 35
	if need > deltaScratchCap then
		deltaScratch, deltaScratchCap = grow(deltaScratch, deltaScratchCap, need)
	end
	local out = deltaScratch
	buffer.writeu8(out, 0, 0)
	local o = 3
	local changed = 0
	for i = 1, n do
		local c = cur[i]
		local b = base[i]
		if c == b then
			continue
		end
		if c.id ~= b.id then
			local full = encodeSnapshotRaw(cur)
			local flen = buffer.len(full)
			local fallback = buffer.create(1 + flen)
			buffer.writeu8(fallback, 0, 1)
			buffer.copy(fallback, 1, full, 0, flen)
			return fallback
		end
		local mask = 0
		if c.px ~= b.px then
			mask += 1
		end
		if c.py ~= b.py then
			mask += 2
		end
		if c.pz ~= b.pz then
			mask += 4
		end
		if c.qx ~= b.qx then
			mask += 8
		end
		if c.qy ~= b.qy then
			mask += 16
		end
		if c.qz ~= b.qz then
			mask += 32
		end
		if c.vx ~= b.vx then
			mask += 64
		end
		if c.vy ~= b.vy then
			mask += 128
		end
		if c.vz ~= b.vz then
			mask += 256
		end
		if c.hp ~= b.hp then
			mask += 512
		end
		if c.grounded ~= b.grounded then
			mask += 1024
		end
		if c.sprinting ~= b.sprinting then
			mask += 2048
		end
		if c.blocking ~= b.blocking then
			mask += 4096
		end
		if c.stunned ~= b.stunned then
			mask += 8192
		end
		if c.inCombat ~= b.inCombat then
			mask += 16384
		end
		if c.visible ~= b.visible then
			mask += 32768
		end
		if c.targetId ~= b.targetId then
			mask += 65536
		end
		if c.action ~= b.action then
			mask += 131072
		end
		if mask == 0 then
			continue
		end
		changed += 1
		buffer.writeu16(out, o, i)
		buffer.writeu16(out, o + 2, bit32.band(mask, 0xFFFF))
		buffer.writeu8(out, o + 4, bit32.rshift(mask, 16))
		o += 5
		if bit32.btest(mask, 1) then
			buffer.writef32(out, o, c.px)
			o += 4
		end
		if bit32.btest(mask, 2) then
			buffer.writef32(out, o, c.py)
			o += 4
		end
		if bit32.btest(mask, 4) then
			buffer.writef32(out, o, c.pz)
			o += 4
		end
		if bit32.btest(mask, 8) then
			buffer.writei16(out, o, c.qx)
			o += 2
		end
		if bit32.btest(mask, 16) then
			buffer.writei16(out, o, c.qy)
			o += 2
		end
		if bit32.btest(mask, 32) then
			buffer.writei16(out, o, c.qz)
			o += 2
		end
		if bit32.btest(mask, 64) then
			buffer.writei16(out, o, math.round(c.vx * 16))
			o += 2
		end
		if bit32.btest(mask, 128) then
			buffer.writei16(out, o, math.round(c.vy * 16))
			o += 2
		end
		if bit32.btest(mask, 256) then
			buffer.writei16(out, o, math.round(c.vz * 16))
			o += 2
		end
		if bit32.btest(mask, 512) then
			buffer.writeu8(out, o, c.hp)
			o += 1
		end
		if bit32.btest(mask, 1024) then
			buffer.writeu8(out, o, if c.grounded then 1 else 0)
			o += 1
		end
		if bit32.btest(mask, 2048) then
			buffer.writeu8(out, o, if c.sprinting then 1 else 0)
			o += 1
		end
		if bit32.btest(mask, 4096) then
			buffer.writeu8(out, o, if c.blocking then 1 else 0)
			o += 1
		end
		if bit32.btest(mask, 8192) then
			buffer.writeu8(out, o, if c.stunned then 1 else 0)
			o += 1
		end
		if bit32.btest(mask, 16384) then
			buffer.writeu8(out, o, if c.inCombat then 1 else 0)
			o += 1
		end
		if bit32.btest(mask, 32768) then
			buffer.writeu8(out, o, if c.visible then 1 else 0)
			o += 1
		end
		if bit32.btest(mask, 65536) then
			if c.targetId ~= nil then
				buffer.writeu8(out, o, 1)
				buffer.writeu16(out, o + 1, c.targetId)
				o += 3
			else
				buffer.writeu8(out, o, 0)
				o += 1
			end
		end
		if bit32.btest(mask, 131072) then
			buffer.writeu8(out, o, ACTION_TO_ID[c.action] or 0)
			o += 1
		end
	end
	buffer.writeu16(out, 1, changed)
	local trimmed = buffer.create(o)
	buffer.copy(trimmed, 0, out, 0, o)
	return trimmed
end

local function decodeDeltaSnapshotRaw(base: { any }, b: buffer): { any }
	local mode = buffer.readu8(b, 0)
	if mode == 1 then
		local flen = buffer.len(b) - 1
		local sub = buffer.create(flen)
		buffer.copy(sub, 0, b, 1, flen)
		return decodeSnapshotRaw(sub)
	end
	local out = table.clone(base)
	local changed = buffer.readu16(b, 1)
	local o = 3
	for _ = 1, changed do
		local idx = buffer.readu16(b, o)
		local mask = buffer.readu16(b, o + 2) + buffer.readu8(b, o + 4) * 65536
		o += 5
		local e = table.clone(out[idx])
		if bit32.btest(mask, 1) then
			e.px = buffer.readf32(b, o)
			o += 4
		end
		if bit32.btest(mask, 2) then
			e.py = buffer.readf32(b, o)
			o += 4
		end
		if bit32.btest(mask, 4) then
			e.pz = buffer.readf32(b, o)
			o += 4
		end
		if bit32.btest(mask, 8) then
			e.qx = buffer.readi16(b, o)
			o += 2
		end
		if bit32.btest(mask, 16) then
			e.qy = buffer.readi16(b, o)
			o += 2
		end
		if bit32.btest(mask, 32) then
			e.qz = buffer.readi16(b, o)
			o += 2
		end
		if bit32.btest(mask, 64) then
			e.vx = buffer.readi16(b, o) / 16
			o += 2
		end
		if bit32.btest(mask, 128) then
			e.vy = buffer.readi16(b, o) / 16
			o += 2
		end
		if bit32.btest(mask, 256) then
			e.vz = buffer.readi16(b, o) / 16
			o += 2
		end
		if bit32.btest(mask, 512) then
			e.hp = buffer.readu8(b, o)
			o += 1
		end
		if bit32.btest(mask, 1024) then
			e.grounded = buffer.readu8(b, o) == 1
			o += 1
		end
		if bit32.btest(mask, 2048) then
			e.sprinting = buffer.readu8(b, o) == 1
			o += 1
		end
		if bit32.btest(mask, 4096) then
			e.blocking = buffer.readu8(b, o) == 1
			o += 1
		end
		if bit32.btest(mask, 8192) then
			e.stunned = buffer.readu8(b, o) == 1
			o += 1
		end
		if bit32.btest(mask, 16384) then
			e.inCombat = buffer.readu8(b, o) == 1
			o += 1
		end
		if bit32.btest(mask, 32768) then
			e.visible = buffer.readu8(b, o) == 1
			o += 1
		end
		if bit32.btest(mask, 65536) then
			if buffer.readu8(b, o) == 1 then
				e.targetId = buffer.readu16(b, o + 1)
				o += 3
			else
				e.targetId = nil
				o += 1
			end
		end
		if bit32.btest(mask, 131072) then
			e.action = ACTION_LIST[buffer.readu8(b, o) + 1]
			o += 1
		end
		out[idx] = e
	end
	return out
end

local function encodeMtuRaw(entities: { any }): buffer
	local n = #entities
	local out = buffer.create(1 + n * 13)
	buffer.writeu8(out, 0, n)
	local o = 1
	for i = 1, n do
		local e = entities[i]
		local bits = (if e.grounded then 1 else 0) + (if e.sprinting then 2 else 0) + (if e.blocking then 4 else 0) + (if e.visible then 8 else 0) + (ACTION_TO_ID[e.action] or 0) * 16
		buffer.writeu16(out, o, e.id)
		buffer.writei16(out, o + 2, e.px)
		buffer.writei16(out, o + 4, e.py)
		buffer.writei16(out, o + 6, e.pz)
		buffer.writei8(out, o + 8, e.vx)
		buffer.writei8(out, o + 9, e.vy)
		buffer.writei8(out, o + 10, e.vz)
		buffer.writeu8(out, o + 11, e.hp)
		buffer.writeu8(out, o + 12, bits)
		o += 13
	end
	return out
end

local function decodeMtuRaw(b: buffer): { any }
	local n = buffer.readu8(b, 0)
	local out = table.create(n)
	local o = 1
	for i = 1, n do
		local bits = buffer.readu8(b, o + 12)
		out[i] = {
			id = buffer.readu16(b, o),
			px = buffer.readi16(b, o + 2),
			py = buffer.readi16(b, o + 4),
			pz = buffer.readi16(b, o + 6),
			vx = buffer.readi8(b, o + 8),
			vy = buffer.readi8(b, o + 9),
			vz = buffer.readi8(b, o + 10),
			hp = buffer.readu8(b, o + 11),
			grounded = bit32.btest(bits, 1),
			sprinting = bit32.btest(bits, 2),
			blocking = bit32.btest(bits, 4),
			visible = bit32.btest(bits, 8),
			action = ACTION_LIST[bit32.extract(bits, 4, 2) + 1],
		}
		o += 13
	end
	return out
end

local adapter: Types.Adapter = {
	manifest = {
		name = "raw_buffer",
		version = "baseline",
		trackA = true,
		trackB = true,
		compiled = true,
		validation = "bounds+finite",
		ownership = "independent",
		capabilities = {
			unreliable = true,
			rpc = true,
			broadcast = true,
			soa = false,
			delta = true,
			quantized = true,
			maxFrameBytes = 65536,
		},
	},
	createPair = createPair,
	paretoVariants = {
		{
			id = "raw_buffer",
			label = "raw buffer",
			setup = function(workload: string)
				if workload == "entity_snapshot_100" then
					return {
						encode = encodeSnapshotRaw,
						decode = decodeSnapshotRaw,
						decodeView = decodeViewSnapshotRaw,
						encodeDelta = encodeDeltaSnapshotRaw,
						decodeDelta = decodeDeltaSnapshotRaw,
					}
				elseif workload == "mtu_900_unreliable" then
					-- 1 + 69 * 13 = 898 <= 900B
					return { encode = encodeMtuRaw, decode = decodeMtuRaw, meta = { entitiesIn900B = 69 } }
				end
				return nil
			end,
		},
	},
}

return adapter
