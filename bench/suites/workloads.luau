--!strict
--!optimize 2

-- Deterministic seeded payload generators for Track A (Matched-Semantics Speed),
-- Track B (Compressed Networking Pareto), Contract Verification, and GC/Memory suites.

local Types = require("../adapters/types")
local harness = require("../harness")

local M = {}

local ACTION_LIST = { "Idle", "Move", "Attack", "Cast" }
local ACTION_TO_ID: { [string]: number } = { Idle = 0, Move = 1, Attack = 2, Cast = 3 }
local NAMES = {
	"Knight",
	"Archer",
	"Mage",
	"Rogue",
	"Paladin",
	"Ranger",
	"Cleric",
	"Warrior",
	"ShadowBlade_99",
	"FrostWeaver",
}
local CHAT_LINES = {
	"gg wp",
	"push mid now!",
	"need healing at point B",
	"boss spawning in 10s",
	"nice shot",
	"watch the flank",
	"ready for next round",
	"dropping medkit here",
}

M.ACTION_LIST = ACTION_LIST
M.ACTION_TO_ID = ACTION_TO_ID

local function rInt(rng: () -> number, lo: number, hi: number): number
	return lo + math.floor(rng() * (hi - lo + 1))
end

-- Generate `count` distinct moving u8 inputs.
function M.singleU8(count: number, seed: string?): { number }
	local rng = harness.rng(seed or "single_u8")
	local out = table.create(count) :: { number }
	for i = 1, count do
		out[i] = rInt(rng, 0, 255)
	end
	return out
end

-- Generate `count` distinct moving Mixed player structs.
function M.mixed(count: number, seed: string?): { any }
	local rng = harness.rng(seed or "mixed")
	local out = table.create(count) :: { any }
	for i = 1, count do
		out[i] = {
			id = (i - 1) % 256,
			health = rInt(rng, 0, 100),
			position = harness.vec3(math.floor((rng() * 512 - 256) * 16) / 16, math.floor((rng() * 128 - 16) * 16) / 16, math.floor((rng() * 512 - 256) * 16) / 16),
			velocity = harness.vec3(math.floor((rng() * 40 - 20) * 8) / 8, math.floor((rng() * 20 - 10) * 8) / 8, math.floor((rng() * 40 - 20) * 8) / 8),
			name = NAMES[rInt(rng, 1, #NAMES)] .. "_" .. tostring(i % 97),
			isRunning = rng() >= 0.5,
			animation = rInt(rng, 0, 31),
			team = rInt(rng, 0, 3),
		}
	end
	return out
end

-- Generate `sends` moving arrays of `entitiesPerSend` compact u8 entities.
function M.entities(sends: number, entitiesPerSend: number, seed: string?): { { any } }
	local rng = harness.rng(seed or `entities_{sends}_{entitiesPerSend}`)
	local out = table.create(sends) :: { { any } }
	for s = 1, sends do
		local arr = table.create(entitiesPerSend) :: { any }
		for i = 1, entitiesPerSend do
			arr[i] = {
				id = (i - 1) % 256,
				x = rInt(rng, 0, 255),
				y = rInt(rng, 0, 255),
				z = rInt(rng, 0, 255),
				orientation = rInt(rng, 0, 255),
				animation = rInt(rng, 0, 63),
			}
		end
		out[s] = arr
	end
	return out
end

-- Generate `sends` moving arrays of `len` randomized booleans.
function M.booleans(sends: number, len: number, seed: string?): { { boolean } }
	local rng = harness.rng(seed or `booleans_{sends}_{len}`)
	local out = table.create(sends) :: { { boolean } }
	for s = 1, sends do
		local arr = table.create(len) :: { boolean }
		for i = 1, len do
			arr[i] = rng() >= 0.5
		end
		out[s] = arr
	end
	return out
end

-- Generate `sends` moving arrays of `len` short strings.
function M.strings(sends: number, len: number, seed: string?): { { string } }
	local rng = harness.rng(seed or `strings_{sends}_{len}`)
	local out = table.create(sends) :: { { string } }
	for s = 1, sends do
		local arr = table.create(len) :: { string }
		for i = 1, len do
			arr[i] = CHAT_LINES[rInt(rng, 1, #CHAT_LINES)] .. "#" .. tostring((s * 31 + i) % 999)
		end
		out[s] = arr
	end
	return out
end

-- Generate `sends` moving arrays of `len` Vector3s.
function M.vectors(sends: number, len: number, seed: string?): { { any } }
	local rng = harness.rng(seed or `vectors_{sends}_{len}`)
	local out = table.create(sends) :: { { any } }
	for s = 1, sends do
		local arr = table.create(len) :: { any }
		for i = 1, len do
			arr[i] = harness.vec3(math.floor((rng() * 200 - 100) * 16) / 16, math.floor((rng() * 100 - 50) * 16) / 16, math.floor((rng() * 200 - 100) * 16) / 16)
		end
		out[s] = arr
	end
	return out
end

-- Track B: 100-entity full snapshot + 10%-dirty next frame (pure-Luau portable fields matching Z's Pareto).
function M.snapshotEntities(count: number, dirtyFraction: number?): ({ any }, { any })
	local base = table.create(count) :: { any }
	local dirty = table.create(count) :: { any }
	local dirtyCount = math.max(1, math.floor(count * (dirtyFraction or 0.1)))
	for i = 1, count do
		local e = {
			id = i,
			px = i * 2.5 - 120,
			py = 10 + (i % 7) * 0.5,
			pz = -i * 1.75,
			qx = math.round(0.02 * (i % 5) * 32000),
			qy = math.round(0.05 * (i % 7) * 32000),
			qz = math.round(-0.01 * (i % 3) * 32000),
			vx = (i % 9) - 4,
			vy = 0.25 * (i % 4),
			vz = -(i % 7),
			hp = 50 + (i % 50),
			grounded = i % 2 == 0,
			sprinting = i % 3 == 0,
			blocking = i % 5 == 0,
			stunned = i % 11 == 0,
			inCombat = i % 4 == 0,
			visible = true,
			targetId = if i % 4 == 0 then 1000 + i else nil,
			action = ACTION_LIST[(i % 4) + 1],
		}
		base[i] = e
		if i <= dirtyCount then
			local d = table.clone(e)
			d.px += 0.5
			d.hp = math.max(0, e.hp - 5)
			dirty[i] = d
		else
			dirty[i] = e
		end
	end
	return base, dirty
end

-- Track B: Compact unreliable MTU entities (quantized i16 pos, i8 vel, u8 hp, 4 bools, 4-state action).
function M.mtuEntities(count: number): { any }
	local out = table.create(count) :: { any }
	for i = 1, count do
		out[i] = {
			id = i,
			px = (i * 37) % 4096 - 2048,
			py = (i * 13) % 512 - 256,
			pz = -((i * 29) % 4096 - 2048),
			vx = (i % 19) - 9,
			vy = (i % 7) - 3,
			vz = -((i % 15) - 7),
			hp = 40 + (i % 61),
			grounded = i % 2 == 0,
			sprinting = i % 3 == 0,
			blocking = i % 5 == 0,
			visible = i % 7 ~= 0,
			action = ACTION_LIST[(i % 4) + 1],
		}
	end
	return out
end

-- Static fallback hostile malformed buffers for server decode safety tests.
function M.hostileBuffers(): { { name: string, data: buffer } }
	local bEmpty = buffer.create(0)

	local bTrunc = buffer.create(1)
	buffer.writeu8(bTrunc, 0, 2) -- valid event id with missing payload

	local bCountBomb = buffer.create(6)
	buffer.writeu8(bCountBomb, 0, 3) -- array event id
	buffer.writeu16(bCountBomb, 1, 65535) -- claims 65535 items in 3 remaining bytes
	buffer.writeu8(bCountBomb, 3, 1)

	local bInvalidId = buffer.create(4)
	buffer.writeu8(bInvalidId, 0, 250)
	buffer.writeu8(bInvalidId, 1, 255)
	buffer.writeu16(bInvalidId, 2, 65535)

	local bNaN = buffer.create(32)
	buffer.writeu8(bNaN, 0, 2)
	buffer.writeu8(bNaN, 1, 1)
	buffer.writeu8(bNaN, 2, 100)
	buffer.writef32(bNaN, 3, 0 / 0) -- NaN float

	local bTrailing = buffer.create(16)
	buffer.writeu8(bTrailing, 0, 1)
	buffer.writeu8(bTrailing, 1, 42)
	buffer.writeu8(bTrailing, 2, 0xFF) -- trailing garbage / invalid id
	buffer.writeu8(bTrailing, 3, 0xFF)

	return {
		{ name = "empty", data = bEmpty },
		{ name = "truncated", data = bTrunc },
		{ name = "count_bomb", data = bCountBomb },
		{ name = "invalid_id", data = bInvalidId },
		{ name = "nan_payload", data = bNaN },
		{ name = "trailing_garbage", data = bTrailing },
	}
end

local function captureWirePacket(pair: Types.Pair, event: string, value: any): buffer?
	pair.send(event, value, 1)
	pair.flush()
	local pkts = pair.lastPackets()
	local out: buffer? = nil
	if pkts and #pkts > 0 and type(pkts[1]) == "buffer" and buffer.len(pkts[1]) > 0 then
		local src = pkts[1]
		local n = buffer.len(src)
		local cp = buffer.create(n)
		buffer.copy(cp, 0, src, 0, n)
		out = cp
	end
	pair.deliver()
	return out
end

-- Build 6 adapter-accurate hostile buffers synthesized from real wire packets captured from `pair`.
-- Call before attaching hostile-leak listeners so the capture drains cleanly.
function M.buildHostileBuffers(pair: Types.Pair): { { name: string, data: buffer } }
	local mixedSample = M.mixed(1, "hostile_mix")[1]
	local entSample = M.entities(1, 8, "hostile_ent")[1]

	local u8Pkt = captureWirePacket(pair, "SingleU8", 42)
	local mixedPkt = captureWirePacket(pair, "Mixed", mixedSample)
	local entPkt = captureWirePacket(pair, "EntitiesFrame", entSample)

	-- 1) Valid SingleU8 packet + trailing 0xFF 0xFF (tests frame atomicity)
	local bTrailing: buffer
	if u8Pkt then
		local n = buffer.len(u8Pkt)
		bTrailing = buffer.create(n + 2)
		buffer.copy(bTrailing, 0, u8Pkt, 0, n)
		buffer.writeu8(bTrailing, n, 0xFF)
		buffer.writeu8(bTrailing, n + 1, 0xFF)
	else
		bTrailing = buffer.create(4)
		buffer.writeu8(bTrailing, 0, 1)
		buffer.writeu8(bTrailing, 1, 42)
		buffer.writeu8(bTrailing, 2, 0xFF)
		buffer.writeu8(bTrailing, 3, 0xFF)
	end

	-- 2) Truncated Mixed packet (cut in half)
	local bTruncMixed: buffer
	if mixedPkt and buffer.len(mixedPkt) >= 2 then
		local half = math.max(1, buffer.len(mixedPkt) // 2)
		bTruncMixed = buffer.create(half)
		buffer.copy(bTruncMixed, 0, mixedPkt, 0, half)
	else
		bTruncMixed = buffer.create(1)
		buffer.writeu8(bTruncMixed, 0, 2)
	end

	-- 3) Mixed packet with f32 NaN injected at position.x (or mutated tail if pattern not found)
	local bNaNMixed: buffer
	if mixedPkt and buffer.len(mixedPkt) >= 8 then
		local n = buffer.len(mixedPkt)
		bNaNMixed = buffer.create(n)
		buffer.copy(bNaNMixed, 0, mixedPkt, 0, n)
		local probe = buffer.create(4)
		buffer.writef32(probe, 0, mixedSample.position.x)
		local targetBits = buffer.readu32(probe, 0)
		local injected = false
		for off = 0, n - 4 do
			if buffer.readu32(bNaNMixed, off) == targetBits then
				buffer.writef32(bNaNMixed, off, 0 / 0)
				injected = true
				break
			end
		end
		if not injected then
			-- Fallback: truncate and append corrupt trailing bytes
			local cut = math.max(1, n - 2)
			local fallback = buffer.create(cut + 2)
			buffer.copy(fallback, 0, mixedPkt, 0, cut)
			buffer.writeu8(fallback, cut, 0xFF)
			buffer.writeu8(fallback, cut + 1, 0xFF)
			bNaNMixed = fallback
		end
	else
		bNaNMixed = buffer.create(16)
		buffer.writeu8(bNaNMixed, 0, 2)
		buffer.writef32(bNaNMixed, 3, 0 / 0)
	end

	-- 4) Truncated EntitiesFrame packet (header + partial body)
	local bTruncEnt: buffer
	if entPkt and buffer.len(entPkt) >= 4 then
		local cut = math.min(buffer.len(entPkt) - 1, math.max(3, buffer.len(entPkt) // 3))
		bTruncEnt = buffer.create(cut)
		buffer.copy(bTruncEnt, 0, entPkt, 0, cut)
	else
		bTruncEnt = buffer.create(3)
		buffer.writeu8(bTruncEnt, 0, 3)
		buffer.writeu16(bTruncEnt, 1, 8)
	end

	-- 5) Unknown high event ID (0xFE, 0x01, 0x02)
	local bInvalidId = buffer.create(3)
	buffer.writeu8(bInvalidId, 0, 0xFE)
	buffer.writeu8(bInvalidId, 1, 0x01)
	buffer.writeu8(bInvalidId, 2, 0x02)

	-- 6) Oversized / corrupt varint & length burst reusing real EntitiesFrame header byte
	local bOversized = buffer.create(8)
	local entHeader = if entPkt and buffer.len(entPkt) >= 1 then buffer.readu8(entPkt, 0) else 3
	buffer.writeu8(bOversized, 0, entHeader)
	buffer.writeu8(bOversized, 1, 0xFF)
	buffer.writeu8(bOversized, 2, 0xFF)
	buffer.writeu8(bOversized, 3, 0xFF)
	buffer.writeu8(bOversized, 4, 0xFF)
	buffer.writeu8(bOversized, 5, 0x0F)
	buffer.writeu8(bOversized, 6, 0xFF)
	buffer.writeu8(bOversized, 7, 0xFF)

	return {
		{ name = "trailing_garbage", data = bTrailing },
		{ name = "truncated_mixed", data = bTruncMixed },
		{ name = "nan_mixed", data = bNaNMixed },
		{ name = "truncated_entities", data = bTruncEnt },
		{ name = "invalid_id", data = bInvalidId },
		{ name = "oversized_varint", data = bOversized },
	}
end

-- Verify SnapshotEntity array equality within tolerance.
function M.verifySnapshots(expected: { any }, actual: any, posEps: number?, velEps: number?): (boolean, string?)
	if type(actual) ~= "table" or #actual ~= #expected then
		return false, `length mismatch: expected {#expected}, got {if type(actual) == "table" then #actual else -1}`
	end
	local pe = posEps or 1e-3
	local ve = velEps or 0.05
	for i = 1, #expected do
		local e, a = expected[i], actual[i]
		if type(a) ~= "table" then
			return false, `row {i} not a table`
		end
		if e.id ~= a.id or e.hp ~= a.hp or e.grounded ~= a.grounded or e.sprinting ~= a.sprinting or e.blocking ~= a.blocking or e.stunned ~= a.stunned or e.inCombat ~= a.inCombat or e.visible ~= a.visible or e.targetId ~= a.targetId then
			return false, `scalar/flag mismatch at row {i}`
		end
		local ea = if type(e.action) == "string" then e.action else ACTION_LIST[(e.action :: number) + 1]
		local aa = if type(a.action) == "string" then a.action else ACTION_LIST[(a.action :: number) + 1]
		if ea ~= aa then
			return false, `action mismatch at row {i}: {tostring(ea)} vs {tostring(aa)}`
		end
		if math.abs(e.px - a.px) > pe or math.abs(e.py - a.py) > pe or math.abs(e.pz - a.pz) > pe then
			return false, `pos mismatch at row {i}`
		end
		if math.abs(e.vx - a.vx) > ve or math.abs(e.vy - a.vy) > ve or math.abs(e.vz - a.vz) > ve then
			return false, `vel mismatch at row {i}`
		end
	end
	return true, nil
end

function M.verifyMtuEntities(expected: { any }, actual: any): (boolean, string?)
	if type(actual) ~= "table" or #actual ~= #expected then
		return false, `mtu length mismatch: expected {#expected}, got {if type(actual) == "table" then #actual else -1}`
	end
	for i = 1, #expected do
		local e, a = expected[i], actual[i]
		if e.id ~= a.id or e.px ~= a.px or e.py ~= a.py or e.pz ~= a.pz or e.vx ~= a.vx or e.vy ~= a.vy or e.vz ~= a.vz or e.hp ~= a.hp or e.grounded ~= a.grounded or e.sprinting ~= a.sprinting or e.blocking ~= a.blocking or e.visible ~= a.visible then
			return false, `mtu mismatch at row {i}`
		end
		local ea = if type(e.action) == "string" then e.action else ACTION_LIST[(e.action :: number) + 1]
		local aa = if type(a.action) == "string" then a.action else ACTION_LIST[(a.action :: number) + 1]
		if ea ~= aa then
			return false, `mtu action mismatch at row {i}`
		end
	end
	return true, nil
end

return M
