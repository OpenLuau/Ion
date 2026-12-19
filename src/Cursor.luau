--!strict
--!optimize 2
--!native

-- High-speed growing buffer cursor, bounded buffer pool, canonical varint/zigzag,
-- IEEE-754 f16, smallest-three quaternion rotations, and runtime vector fastcall detection.

local Cursor = {}

export type Writer = {
	buf: buffer,
	cap: number,
	pos: number,
	committed: number,
	limitCap: number,
	fastCap: number,
	refs: { any }?, -- Instances referenced by the committed bytes (Ion.inst)
	refCount: number?,
}

local MAX_SAFE_INT = 9007199254740991 -- 2^53 - 1
local DEFAULT_CAP = 512
local MAX_POOLED_CAP = 16384 -- cap recycled peer buffers at 16 KiB so spikes never pin RAM

Cursor.MAX_SAFE_INT = MAX_SAFE_INT
Cursor.DEFAULT_CAP = DEFAULT_CAP
Cursor.MAX_POOLED_CAP = MAX_POOLED_CAP

-- Runtime feature detection for native Luau vector buffer ops (Roblox 749+ / Luau 0.750+).
local bufAny: any = buffer
local HAS_VEC3_OPS = bufAny.readvectorf32x3 ~= nil and bufAny.writevectorf32x3 ~= nil
local HAS_VEC2_OPS = bufAny.readvectorf32x2 ~= nil and bufAny.writevectorf32x2 ~= nil
Cursor.HAS_VEC3_OPS = HAS_VEC3_OPS
Cursor.HAS_VEC2_OPS = HAS_VEC2_OPS

-- Portable Vector3 constructor & native Luau vector fastcall detection.
local NATIVE_VEC3 = (Vector3 :: any) == nil or type((Vector3 :: any).zero) == "vector"
local makeVec3: (number, number, number) -> any = if (Vector3 :: any) ~= nil then (Vector3 :: any).new else vector.create
Cursor.NATIVE_VEC3 = NATIVE_VEC3
Cursor.makeVec3 = makeVec3

function Cursor.new(initialCap: number?, limitCap: number?): Writer
	local cap = initialCap or DEFAULT_CAP
	local lcap = limitCap or math.huge
	return {
		buf = buffer.create(cap),
		cap = cap,
		pos = 0,
		committed = 0,
		limitCap = lcap,
		fastCap = if cap < lcap then cap else lcap,
	}
end

-- Ensure cursor can write `need` more bytes from `w.pos`.
function Cursor.ensure(w: Writer, need: number): buffer
	local target = w.pos + need
	if target <= w.cap then
		return w.buf
	end
	local nextCap = w.cap
	if nextCap < 64 then
		nextCap = 64
	end
	while nextCap < target do
		nextCap *= 2
	end
	local nb = buffer.create(nextCap)
	if w.pos > 0 then
		buffer.copy(nb, 0, w.buf, 0, w.pos)
	end
	w.buf = nb
	w.cap = nextCap
	w.fastCap = if nextCap < w.limitCap then nextCap else w.limitCap
	return nb
end

-- Materialize an exact-sized buffer of bytes written so far and reset cursor.
-- Pass keepCap = true during mid-burst overflow splits so active 64 KiB bursts
-- do not shrink back to 512 B and re-grow on every packet.
function Cursor.finish(w: Writer, keepCap: boolean?): buffer
	local n = w.pos
	local out = buffer.create(n)
	if n > 0 then
		buffer.copy(out, 0, w.buf, 0, n)
	end
	w.pos = 0
	w.committed = 0
	if not keepCap and w.cap > MAX_POOLED_CAP then
		w.buf = buffer.create(DEFAULT_CAP)
		w.cap = DEFAULT_CAP
		w.fastCap = if DEFAULT_CAP < w.limitCap then DEFAULT_CAP else w.limitCap
	end
	return out
end

function Cursor.shrink(w: Writer, targetCap: number?)
	local cap = targetCap or DEFAULT_CAP
	if w.pos == 0 and w.cap > cap then
		w.buf = buffer.create(cap)
		w.cap = cap
		w.fastCap = if cap < w.limitCap then cap else w.limitCap
	end
end

function Cursor.reset(w: Writer)
	w.pos = 0
	w.committed = 0
	if w.cap > MAX_POOLED_CAP then
		w.buf = buffer.create(DEFAULT_CAP)
		w.cap = DEFAULT_CAP
		w.fastCap = if DEFAULT_CAP < w.limitCap then DEFAULT_CAP else w.limitCap
	end
end

-- Canonical unsigned LEB128 varint (up to 53-bit safe integers, 1..8 bytes).
function Cursor.varUintSize(v: number): number
	if v < 128 then
		return 1
	elseif v < 16384 then
		return 2
	elseif v < 2097152 then
		return 3
	elseif v < 268435456 then
		return 4
	elseif v < 34359738368 then
		return 5
	elseif v < 4398046511104 then
		return 6
	elseif v < 562949953421312 then
		return 7
	end
	return 8
end

function Cursor.writeVarUint(b: buffer, pos: number, v: number): number
	if v < 128 then
		buffer.writeu8(b, pos, v)
		return pos + 1
	elseif v < 16384 then
		buffer.writeu8(b, pos, bit32.bor(bit32.band(v, 0x7F), 0x80))
		buffer.writeu8(b, pos + 1, bit32.rshift(v, 7))
		return pos + 2
	end
	local rem = v
	while rem >= 128 do
		local lo = rem % 128
		buffer.writeu8(b, pos, lo + 128)
		rem = (rem - lo) / 128
		pos += 1
	end
	buffer.writeu8(b, pos, rem)
	return pos + 1
end

function Cursor.readVarUint(b: buffer, pos: number): (number, number)
	local b0 = buffer.readu8(b, pos)
	if b0 < 128 then
		return b0, pos + 1
	end
	local b1 = buffer.readu8(b, pos + 1)
	if b1 < 128 then
		return (b0 - 128) + b1 * 128, pos + 2
	end
	local val = (b0 - 128) + (b1 - 128) * 128
	local mult = 16384
	local p = pos + 2
	while true do
		local byte = buffer.readu8(b, p)
		p += 1
		if byte < 128 then
			return val + byte * mult, p
		end
		val += (byte - 128) * mult
		mult *= 128
	end
end

-- Hostile-safe canonical varint reader: enforces bounds, max 8 bytes (53-bit safe), and rejects overlong encodings.
function Cursor.readVarUintSafe(b: buffer, pos: number, len: number): (number, number)
	if pos >= len then
		error("truncated varint", 0)
	end
	local b0 = buffer.readu8(b, pos)
	if b0 < 128 then
		return b0, pos + 1
	end
	if pos + 1 >= len then
		error("truncated varint", 0)
	end
	local b1 = buffer.readu8(b, pos + 1)
	if b1 < 128 then
		if b1 == 0 then
			error("non-canonical varint", 0)
		end
		return (b0 - 128) + b1 * 128, pos + 2
	end
	local val = (b0 - 128) + (b1 - 128) * 128
	local mult = 16384
	local p = pos + 2
	local count = 2
	while true do
		if p >= len then
			error("truncated varint", 0)
		end
		local byte = buffer.readu8(b, p)
		p += 1
		count += 1
		if byte < 128 then
			if byte == 0 then
				error("non-canonical varint", 0)
			end
			if count == 8 and byte > 15 then
				error("varint exceeds 53-bit safe integer", 0)
			end
			return val + byte * mult, p
		end
		if count >= 8 then
			error("varint exceeds max length", 0)
		end
		val += (byte - 128) * mult
		mult *= 128
	end
end

-- Non-throwing hostile-safe canonical varint reader: returns (0, -1) on truncation/non-canonical/overflow.
function Cursor.readVarUintSafeS(b: buffer, pos: number, len: number): (number, number)
	if pos >= len then
		return 0, -1
	end
	local b0 = buffer.readu8(b, pos)
	if b0 < 128 then
		return b0, pos + 1
	end
	if pos + 1 >= len then
		return 0, -1
	end
	local b1 = buffer.readu8(b, pos + 1)
	if b1 < 128 then
		if b1 == 0 then
			return 0, -1
		end
		return (b0 - 128) + b1 * 128, pos + 2
	end
	local val = (b0 - 128) + (b1 - 128) * 128
	local mult = 16384
	local p = pos + 2
	local count = 2
	while true do
		if p >= len then
			return 0, -1
		end
		local byte = buffer.readu8(b, p)
		p += 1
		count += 1
		if byte < 128 then
			if byte == 0 then
				return 0, -1
			end
			if count == 8 and byte > 15 then
				return 0, -1
			end
			return val + byte * mult, p
		end
		if count >= 8 then
			return 0, -1
		end
		val += (byte - 128) * mult
		mult *= 128
	end
end

-- ZigZag signed <-> unsigned mapping (supports full signed 32-bit & 52-bit safe ints).
function Cursor.zigzagEncode(v: number): number
	if v >= 0 then
		return v * 2
	end
	return -v * 2 - 1
end

function Cursor.zigzagDecode(u: number): number
	if u % 2 == 0 then
		return u / 2
	end
	return -(u + 1) / 2
end

-- IEEE-754 binary16 (f16) encode/decode (finite numbers in [-65504, 65504]).
-- Uses a 4-byte f32 bitcast scratch buffer (zero math.frexp/math.round on normal values).
local F32_SCRATCH = buffer.create(4)

function Cursor.packF16(v: number): number
	buffer.writef32(F32_SCRATCH, 0, v)
	local bits = buffer.readu32(F32_SCRATCH, 0)
	local sign = bit32.band(bit32.rshift(bits, 16), 0x8000)
	local absBits = bit32.band(bits, 0x7FFFFFFF)
	if absBits >= 0x477FE000 then
		return sign + 0x7BFF
	end
	if absBits < 0x38800000 then
		if absBits == 0 then
			return sign
		end
		local sub = math.round(math.abs(v) * 16777216) -- 2^24
		return sign + (if sub >= 1024 then 0x0400 else sub)
	end
	return sign + bit32.rshift(absBits - 0x38000000 + 0x1000, 13)
end

-- 64-entry sign+exponent buffer LUTs (1 KB total): branchless finite f16 decode (1.78x faster on codegen -O2, bit-exact for all 65536 patterns).
local F16_BSCALE = buffer.create(64 * 8)
local F16_BBIAS = buffer.create(64 * 8)
for s = 0, 1 do
	local sgn = if s == 1 then -1 else 1
	local base = s * 32
	buffer.writef64(F16_BSCALE, base * 8, sgn * (2 ^ -24))
	buffer.writef64(F16_BBIAS, base * 8, 0)
	for e = 1, 30 do
		buffer.writef64(F16_BSCALE, (base + e) * 8, sgn * (2 ^ (e - 25)))
		buffer.writef64(F16_BBIAS, (base + e) * 8, 1024)
	end
	buffer.writef64(F16_BSCALE, (base + 31) * 8, 0 / 0)
	buffer.writef64(F16_BBIAS, (base + 31) * 8, 0)
end

function Cursor.unpackF16(bits: number): number
	local se8 = bit32.rshift(bits, 10) * 8
	local sc = buffer.readf64(F16_BSCALE, se8)
	if sc == sc then
		return (buffer.readf64(F16_BBIAS, se8) + bit32.band(bits, 0x03FF)) * sc
	end
	local mant = bit32.band(bits, 0x03FF)
	return if mant == 0 then (if bits >= 32768 then -math.huge else math.huge) else 0 / 0
end

function Cursor.unpackF16Safe(bits: number): number
	local se8 = bit32.rshift(bits, 10) * 8
	local sc = buffer.readf64(F16_BSCALE, se8)
	if sc ~= sc then
		error("Ion: non-finite f16 rejected", 0)
	end
	return (buffer.readf64(F16_BBIAS, se8) + bit32.band(bits, 0x03FF)) * sc
end

-- Smallest-three canonical quaternion pack/unpack for rot32 (4B: 2-bit index + 3x10-bit) and rot48 (6B: 2-bit + 3x15-bit).
local INV_SQRT2 = 1 / math.sqrt(2)
local SCALE_Q10 = 1023 / (2 * INV_SQRT2)
local INV_Q10 = (2 * INV_SQRT2) / 1023
local SCALE_Q15 = 32767 / (2 * INV_SQRT2)
local INV_Q15 = (2 * INV_SQRT2) / 32767

function Cursor.cframeToQuat(cf: any): (number, number, number, number)
	local _, _, _, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf:GetComponents()
	local tr = r00 + r11 + r22
	local x, y, z, w
	if tr > 0 then
		local s = math.sqrt(tr + 1) * 2
		w = 0.25 * s
		x = (r21 - r12) / s
		y = (r02 - r20) / s
		z = (r10 - r01) / s
	elseif r00 > r11 and r00 > r22 then
		local s = math.sqrt(1 + r00 - r11 - r22) * 2
		w = (r21 - r12) / s
		x = 0.25 * s
		y = (r01 + r10) / s
		z = (r02 + r20) / s
	elseif r11 > r22 then
		local s = math.sqrt(1 + r11 - r00 - r22) * 2
		w = (r02 - r20) / s
		x = (r01 + r10) / s
		y = 0.25 * s
		z = (r12 + r21) / s
	else
		local s = math.sqrt(1 + r22 - r00 - r11) * 2
		w = (r10 - r01) / s
		x = (r02 + r20) / s
		y = (r12 + r21) / s
		z = 0.25 * s
	end
	return x, y, z, w
end

function Cursor.packRot32(x: number, y: number, z: number, w: number): number
	local ax, ay, az, aw = math.abs(x), math.abs(y), math.abs(z), math.abs(w)
	local idx, sgn, a, b, c
	if ax >= ay and ax >= az and ax >= aw then
		idx, sgn, a, b, c = 0, if x < 0 then -1 else 1, y, z, w
	elseif ay >= az and ay >= aw then
		idx, sgn, a, b, c = 1, if y < 0 then -1 else 1, x, z, w
	elseif az >= aw then
		idx, sgn, a, b, c = 2, if z < 0 then -1 else 1, x, y, w
	else
		idx, sgn, a, b, c = 3, if w < 0 then -1 else 1, x, y, z
	end
	local qa = math.clamp(math.round((a * sgn + INV_SQRT2) * SCALE_Q10), 0, 1023)
	local qb = math.clamp(math.round((b * sgn + INV_SQRT2) * SCALE_Q10), 0, 1023)
	local qc = math.clamp(math.round((c * sgn + INV_SQRT2) * SCALE_Q10), 0, 1023)
	return bit32.bor(idx, bit32.lshift(qa, 2), bit32.lshift(qb, 12), bit32.lshift(qc, 22))
end

function Cursor.unpackRot32(word: number): (number, number, number, number)
	local idx = bit32.band(word, 3)
	local a = bit32.extract(word, 2, 10) * INV_Q10 - INV_SQRT2
	local b = bit32.extract(word, 12, 10) * INV_Q10 - INV_SQRT2
	local c = bit32.extract(word, 22, 10) * INV_Q10 - INV_SQRT2
	local d = math.sqrt(math.max(0, 1 - a * a - b * b - c * c))
	if idx == 0 then
		return d, a, b, c
	elseif idx == 1 then
		return a, d, b, c
	elseif idx == 2 then
		return a, b, d, c
	end
	return a, b, c, d
end

function Cursor.writeRot48(buf: buffer, pos: number, x: number, y: number, z: number, w: number)
	local ax, ay, az, aw = math.abs(x), math.abs(y), math.abs(z), math.abs(w)
	local idx, sgn, a, b, c
	if ax >= ay and ax >= az and ax >= aw then
		idx, sgn, a, b, c = 0, if x < 0 then -1 else 1, y, z, w
	elseif ay >= az and ay >= aw then
		idx, sgn, a, b, c = 1, if y < 0 then -1 else 1, x, z, w
	elseif az >= aw then
		idx, sgn, a, b, c = 2, if z < 0 then -1 else 1, x, y, w
	else
		idx, sgn, a, b, c = 3, if w < 0 then -1 else 1, x, y, z
	end
	local qa = math.clamp(math.round((a * sgn + INV_SQRT2) * SCALE_Q15), 0, 32767)
	local qb = math.clamp(math.round((b * sgn + INV_SQRT2) * SCALE_Q15), 0, 32767)
	local qc = math.clamp(math.round((c * sgn + INV_SQRT2) * SCALE_Q15), 0, 32767)
	-- 2 bits idx + 15 bits qa + 15 bits qb = 32 bits; remaining 15 bits qc + 1 pad bit = 16 bits
	buffer.writeu32(buf, pos, bit32.bor(idx, bit32.lshift(qa, 2), bit32.lshift(qb, 17)))
	buffer.writeu16(buf, pos + 4, qc)
end

function Cursor.readRot48(buf: buffer, pos: number): (number, number, number, number)
	local lo = buffer.readu32(buf, pos)
	local hi = buffer.readu16(buf, pos + 4)
	local idx = bit32.band(lo, 3)
	local a = bit32.extract(lo, 2, 15) * INV_Q15 - INV_SQRT2
	local b = bit32.extract(lo, 17, 15) * INV_Q15 - INV_SQRT2
	local c = bit32.band(hi, 32767) * INV_Q15 - INV_SQRT2
	local d = math.sqrt(math.max(0, 1 - a * a - b * b - c * c))
	if idx == 0 then
		return d, a, b, c
	elseif idx == 1 then
		return a, d, b, c
	elseif idx == 2 then
		return a, b, d, c
	end
	return a, b, c, d
end

-- Shared 1..4 byte bit-header/mask register helpers.
function Cursor.writeHdrReg(b: buffer, pos: number, width: number, word: number)
	if width == 1 then
		buffer.writeu8(b, pos, word)
	elseif width == 2 then
		buffer.writeu16(b, pos, word)
	elseif width == 3 then
		buffer.writeu16(b, pos, bit32.band(word, 0xFFFF))
		buffer.writeu8(b, pos + 2, bit32.rshift(word, 16))
	else
		buffer.writeu32(b, pos, word)
	end
end

function Cursor.readHdrReg(b: buffer, pos: number, width: number): number
	if width == 1 then
		return buffer.readu8(b, pos)
	elseif width == 2 then
		return buffer.readu16(b, pos)
	elseif width == 3 then
		return buffer.readu16(b, pos) + bit32.lshift(buffer.readu8(b, pos + 2), 16)
	end
	return buffer.readu32(b, pos)
end

-- Shared auto-sized length prefix helpers (u8 | u16 | varint).
function Cursor.writePrefix(w: Writer, kind: "u8" | "u16" | "varint", n: number)
	if kind == "u8" then
		local b = Cursor.ensure(w, 1)
		buffer.writeu8(b, w.pos, n)
		w.pos += 1
	elseif kind == "u16" then
		local b = Cursor.ensure(w, 2)
		buffer.writeu16(b, w.pos, n)
		w.pos += 2
	else
		local b = Cursor.ensure(w, 8)
		w.pos = Cursor.writeVarUint(b, w.pos, n)
	end
end

function Cursor.readPrefix(b: buffer, pos: number, kind: "u8" | "u16" | "varint"): (number, number)
	if kind == "u8" then
		return buffer.readu8(b, pos), pos + 1
	elseif kind == "u16" then
		return buffer.readu16(b, pos), pos + 2
	end
	return Cursor.readVarUint(b, pos)
end

return table.freeze(Cursor)
