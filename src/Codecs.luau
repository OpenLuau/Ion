--!strict
--!optimize 2
--!native

-- Ion v0.2 Core Codec Library.
-- Zero external build tools required: builds canonical layout plans (Plan.luau) and
-- runtime-specialized closures (32-bit bit-header register, arity-unrolled fixed structs,
-- auto-bitpacked bool arrays, table.clone hash-shape templates, single-pass cursor writes).

local Cursor = require("./Cursor")
local Plan = require("./Plan")
local Safety = require("./Safety")

type Writer = Cursor.Writer
type SafeCtx = Safety.SafeCtx
type Limits = Safety.Limits
type PrefixKind = Plan.PrefixKind
type StructPlan = Plan.StructPlan

local ensure = Cursor.ensure
local writeVarUint, readVarUint, readVarUintSafeS = Cursor.writeVarUint, Cursor.readVarUint, Cursor.readVarUintSafeS
local zigzagEncode, zigzagDecode = Cursor.zigzagEncode, Cursor.zigzagDecode
local packF16, unpackF16 = Cursor.packF16, Cursor.unpackF16
local checkBounds, checkItems = Safety.checkBounds, Safety.checkItems
local enterDepth, leaveDepth = Safety.enterDepth, Safety.leaveDepth
local makeVec3 = Cursor.makeVec3
local NATIVE_VEC3 = Cursor.NATIVE_VEC3
local HAS_VEC3_OPS = Cursor.HAS_VEC3_OPS
local HAS_VEC2_OPS = Cursor.HAS_VEC2_OPS
-- Untyped alias of the global `buffer` library so Luau O2 emits native FASTCALL2/3 for
-- readvectorf32x2/x3 & writevectorf32x2/x3 while staying 0E/0W under strict New Solver.
local bufferExt: any = buffer
local NATIVE_VEC2 = (Vector2 :: any) == nil or type((Vector2 :: any).zero) == "vector"
local F32_MAX = 3.4028234663852886e38

local Codecs = {}

export type AnyCodec = {
	kind: string,
	signature: string,
	fixedSize: number?,
	minBits: number,
	bitWidth: number?,
	write: (w: Writer, v: any) -> (),
	writeChecked: (w: Writer, v: any) -> (),
	read: (b: buffer, pos: number) -> (any, number),
	readSafe: (b: buffer, pos: number, ctx: SafeCtx) -> (any, number),
	-- Optional direct buffer hooks for fixed-size primitives (avoid per-field ensure overhead)
	writeAt: ((b: buffer, pos: number, v: any) -> ())?,
	writeCheckedAt: ((b: buffer, pos: number, v: any) -> ())?,
	readAt: ((b: buffer, pos: number) -> any)?,
	readSafeAt: ((b: buffer, pos: number, ctx: SafeCtx) -> any)?,
	readInto: ((b: buffer, pos: number, dst: any, ctx: SafeCtx?) -> number)?,
	readEach: ((b: buffer, pos: number, fn: (number, any) -> (), ctx: SafeCtx?) -> (number, number))?,
	_template: { [string]: any }?,
	-- Optional bit-header hooks for sub-byte / small-bitwidth fields
	writeBits: ((v: any) -> number)?,
	writeBitsChecked: ((v: any) -> number)?,
	readBits: ((bits: number) -> any)?,
	readBitsSafe: ((bits: number, ctx: SafeCtx?) -> any)?,
	-- Optional metadata for Plan / SoA / Delta / AOT generator
	_plan: any?,
	_fixedTape: any?,
	inner: AnyCodec?,
	elem: AnyCodec?,
	keyCodec: AnyCodec?,
	valCodec: AnyCodec?,
	keyField: string?,
	prefix: PrefixKind?,
	maxCount: number?,
	count: number?,
	discBits: number?,
	tagKey: string?,
	idxToTag: { string }?,
	idxToCodec: { AnyCodec }?,
	tagToIdx: { [string]: number }?,
	enumValues: { string }?,
	enumMap: { [string]: number }?,
	rangeMin: number?,
	rangeMax: number?,
	rangeStep: number?,
	step: number?,
	posCodec: AnyCodec?,
	rotCodec: AnyCodec?,
	boundsSafeOnly: boolean?, -- true if readSafe needs no value check beyond fixedSize bounds
	noThrowSafe: boolean?, -- true if readSafe/readSafeAt honor ctx.noThrow sentinel (-1 / nil)
}

local function sfail(ctx: SafeCtx, msg: string): (any, number)
	if ctx.noThrow then
		ctx.err = msg
		return nil, -1
	end
	error(msg, 0)
end

local function sfailAt(ctx: SafeCtx, msg: string): any
	if ctx.noThrow then
		ctx.err = msg
		return nil
	end
	error(msg, 0)
end

local function checkItemsS(ctx: SafeCtx, count: number, remBytes: number, minBitsPerItem: number): boolean
	if count > ctx.itemsLeft then
		if ctx.noThrow then
			ctx.err = "item budget exceeded"
			return false
		end
		error("item budget exceeded", 0)
	end
	if minBitsPerItem > 0 and count * minBitsPerItem > remBytes * 8 then
		if ctx.noThrow then
			ctx.err = "collection count exceeds remaining buffer"
			return false
		end
		error("collection count exceeds remaining buffer", 0)
	end
	ctx.itemsLeft -= count
	return true
end

local function checkInt(v: any, lo: number, hi: number, label: string): number
	if type(v) ~= "number" or v < lo or v > hi or v ~= math.floor(v) then
		error(`Ion: expected {label} in [{lo}, {hi}], got {tostring(v)}`, 0)
	end
	return v
end

local function checkFinite(v: any, label: string): number
	if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
		error(`Ion: expected finite {label}, got {tostring(v)}`, 0)
	end
	return v
end

local function checkBool(v: any): boolean
	if type(v) ~= "boolean" then
		error(`Ion: expected boolean, got {typeof(v)}`, 0)
	end
	return v
end

local function assertWireCodec(c: any, caller: string)
	if type(c) ~= "table" or type(c.signature) ~= "string" or c.kind == "delta" or type(c.write) ~= "function" or type(c.writeChecked) ~= "function" or type(c.read) ~= "function" or type(c.readSafe) ~= "function" then
		error(`{caller}: expected wire codec`, 3)
	end
end

local writePrefix, readPrefix = Cursor.writePrefix, Cursor.readPrefix
local writeHdrReg, readHdrReg = Cursor.writeHdrReg, Cursor.readHdrReg

local function readPrefixSafe(b: buffer, pos: number, kind: PrefixKind, ctx: SafeCtx, maxVal: number): (number, number)
	local n: number, nextPos: number
	if kind == "u8" then
		if pos + 1 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		n, nextPos = buffer.readu8(b, pos), pos + 1
	elseif kind == "u16" then
		if pos + 2 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		n, nextPos = buffer.readu16(b, pos), pos + 2
	else
		n, nextPos = readVarUintSafeS(b, pos, ctx.len)
		if nextPos < 0 then
			return sfail(ctx, "truncated varint")
		end
	end
	if n > maxVal then
		return sfail(ctx, `Ion: length {n} exceeds max {maxVal}`)
	end
	return n, nextPos
end

-- Helper to construct a fixed-width primitive codec.
local function makeFixed(kind: string, sig: string, size: number, writeAt: (buffer, number, any) -> (), writeCheckedAt: (buffer, number, any) -> (), readAt: (buffer, number) -> any, readSafeAt: ((buffer, number, SafeCtx) -> any)?, extra: { [string]: any }?): AnyCodec
	local rSafeAt: (buffer, number, SafeCtx) -> any = if readSafeAt ~= nil then readSafeAt else readAt :: any
	local codec: any = {
		kind = kind,
		signature = sig,
		fixedSize = size,
		minBits = size * 8,
		boundsSafeOnly = readSafeAt == nil,
		noThrowSafe = readSafeAt == nil,
		writeAt = writeAt,
		writeCheckedAt = writeCheckedAt,
		readAt = readAt,
		readSafeAt = rSafeAt,
		write = function(w: Writer, v: any)
			local p = w.pos
			local b = if p + size <= w.cap then w.buf else ensure(w, size)
			writeAt(b, p, v)
			w.pos = p + size
		end,
		writeChecked = function(w: Writer, v: any)
			local p = w.pos
			local b = if p + size <= w.cap then w.buf else ensure(w, size)
			writeCheckedAt(b, p, v)
			w.pos = p + size
		end,
		read = function(b: buffer, pos: number): (any, number)
			return readAt(b, pos), pos + size
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
			if pos + size > ctx.len then
				return sfail(ctx, "buffer truncated")
			end
			local val = rSafeAt(b, pos, ctx)
			if val == nil then
				return nil, -1
			end
			return val, pos + size
		end,
	}
	if extra then
		for k, v in extra do
			codec[k] = v
		end
	end
	return table.freeze(codec)
end

-- =========================================================================
-- Primitives (direct buffer.* fastcalls at every call site for -O2 & codegen)
-- =========================================================================

Codecs.u8 = table.freeze({
	kind = "u8",
	signature = "u8",
	fixedSize = 1,
	minBits = 8,
	boundsSafeOnly = true,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writeu8(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or bit32.band(v, 0xFF) ~= v then
			error(`Ion: expected u8 in [0, 255], got {tostring(v)}`, 0)
		end
		buffer.writeu8(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readu8(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, _ctx: SafeCtx): any
		return buffer.readu8(b, p)
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
		buffer.writeu8(b, p, v)
		w.pos = p + 1
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or bit32.band(v, 0xFF) ~= v then
			error(`Ion: expected u8 in [0, 255], got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
		buffer.writeu8(b, p, v)
		w.pos = p + 1
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readu8(b, pos), pos + 1
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 1 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		return buffer.readu8(b, pos), pos + 1
	end,
}) :: AnyCodec

Codecs.u16 = table.freeze({
	kind = "u16",
	signature = "u16",
	fixedSize = 2,
	minBits = 16,
	boundsSafeOnly = true,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writeu16(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or bit32.band(v, 0xFFFF) ~= v then
			error(`Ion: expected u16 in [0, 65535], got {tostring(v)}`, 0)
		end
		buffer.writeu16(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readu16(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, _ctx: SafeCtx): any
		return buffer.readu16(b, p)
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 2 <= w.cap then w.buf else ensure(w, 2)
		buffer.writeu16(b, p, v)
		w.pos = p + 2
	end,
	-- direct buffer.writeu16 required for Luau O2 FASTCALL3
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or bit32.band(v, 0xFFFF) ~= v then
			error(`Ion: expected u16 in [0, 65535], got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 2 <= w.cap then w.buf else ensure(w, 2)
		buffer.writeu16(b, p, v)
		w.pos = p + 2
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readu16(b, pos), pos + 2
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 2 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		return buffer.readu16(b, pos), pos + 2
	end,
}) :: AnyCodec

Codecs.u32 = table.freeze({
	kind = "u32",
	signature = "u32",
	fixedSize = 4,
	minBits = 32,
	boundsSafeOnly = true,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writeu32(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or bit32.bor(v, 0) ~= v then
			error(`Ion: expected u32 in [0, 4294967295], got {tostring(v)}`, 0)
		end
		buffer.writeu32(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readu32(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, _ctx: SafeCtx): any
		return buffer.readu32(b, p)
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 4 <= w.cap then w.buf else ensure(w, 4)
		buffer.writeu32(b, p, v)
		w.pos = p + 4
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or bit32.bor(v, 0) ~= v then
			error(`Ion: expected u32 in [0, 4294967295], got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 4 <= w.cap then w.buf else ensure(w, 4)
		buffer.writeu32(b, p, v)
		w.pos = p + 4
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readu32(b, pos), pos + 4
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 4 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		return buffer.readu32(b, pos), pos + 4
	end,
}) :: AnyCodec

Codecs.i8 = table.freeze({
	kind = "i8",
	signature = "i8",
	fixedSize = 1,
	minBits = 8,
	boundsSafeOnly = true,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writei8(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or bit32.band(v + 128, 0xFF) ~= v + 128 then
			error(`Ion: expected i8 in [-128, 127], got {tostring(v)}`, 0)
		end
		buffer.writei8(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readi8(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, _ctx: SafeCtx): any
		return buffer.readi8(b, p)
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
		buffer.writei8(b, p, v)
		w.pos = p + 1
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or bit32.band(v + 128, 0xFF) ~= v + 128 then
			error(`Ion: expected i8 in [-128, 127], got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
		buffer.writei8(b, p, v)
		w.pos = p + 1
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readi8(b, pos), pos + 1
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 1 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		return buffer.readi8(b, pos), pos + 1
	end,
}) :: AnyCodec

Codecs.i16 = table.freeze({
	kind = "i16",
	signature = "i16",
	fixedSize = 2,
	minBits = 16,
	boundsSafeOnly = true,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writei16(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or bit32.band(v + 32768, 0xFFFF) ~= v + 32768 then
			error(`Ion: expected i16 in [-32768, 32767], got {tostring(v)}`, 0)
		end
		buffer.writei16(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readi16(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, _ctx: SafeCtx): any
		return buffer.readi16(b, p)
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 2 <= w.cap then w.buf else ensure(w, 2)
		buffer.writei16(b, p, v)
		w.pos = p + 2
	end,
	-- direct buffer.writei16 required for Luau O2 FASTCALL3
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or bit32.band(v + 32768, 0xFFFF) ~= v + 32768 then
			error(`Ion: expected i16 in [-32768, 32767], got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 2 <= w.cap then w.buf else ensure(w, 2)
		buffer.writei16(b, p, v)
		w.pos = p + 2
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readi16(b, pos), pos + 2
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 2 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		return buffer.readi16(b, pos), pos + 2
	end,
}) :: AnyCodec

Codecs.i32 = table.freeze({
	kind = "i32",
	signature = "i32",
	fixedSize = 4,
	minBits = 32,
	boundsSafeOnly = true,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writei32(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or bit32.bor(v + 2147483648, 0) ~= v + 2147483648 then
			error(`Ion: expected i32 in [-2147483648, 2147483647], got {tostring(v)}`, 0)
		end
		buffer.writei32(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readi32(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, _ctx: SafeCtx): any
		return buffer.readi32(b, p)
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 4 <= w.cap then w.buf else ensure(w, 4)
		buffer.writei32(b, p, v)
		w.pos = p + 4
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or bit32.bor(v + 2147483648, 0) ~= v + 2147483648 then
			error(`Ion: expected i32 in [-2147483648, 2147483647], got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 4 <= w.cap then w.buf else ensure(w, 4)
		buffer.writei32(b, p, v)
		w.pos = p + 4
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readi32(b, pos), pos + 4
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 4 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		return buffer.readi32(b, pos), pos + 4
	end,
}) :: AnyCodec

Codecs.f16 = table.freeze({
	kind = "f16",
	signature = "f16",
	fixedSize = 2,
	minBits = 16,
	boundsSafeOnly = false,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writeu16(b, p, packF16(v))
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or v - v ~= 0 or v < -65504 or v > 65504 then
			error(`Ion: expected finite f16 in [-65504, 65504], got {tostring(v)}`, 0)
		end
		buffer.writeu16(b, p, packF16(v))
	end,
	readAt = function(b: buffer, p: number): any
		return unpackF16(buffer.readu16(b, p))
	end,
	readSafeAt = function(b: buffer, p: number, ctx: SafeCtx): any
		local bits = buffer.readu16(b, p)
		if bit32.extract(bits, 10, 5) == 31 then
			return sfailAt(ctx, "Ion: non-finite f16 rejected")
		end
		return unpackF16(bits)
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 2 <= w.cap then w.buf else ensure(w, 2)
		buffer.writeu16(b, p, packF16(v))
		w.pos = p + 2
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or v - v ~= 0 or v < -65504 or v > 65504 then
			error(`Ion: expected finite f16 in [-65504, 65504], got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 2 <= w.cap then w.buf else ensure(w, 2)
		buffer.writeu16(b, p, packF16(v))
		w.pos = p + 2
	end,
	read = function(b: buffer, pos: number): (any, number)
		return unpackF16(buffer.readu16(b, pos)), pos + 2
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 2 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		local bits = buffer.readu16(b, pos)
		if bit32.extract(bits, 10, 5) == 31 then
			return sfail(ctx, "Ion: non-finite f16 rejected")
		end
		return unpackF16(bits), pos + 2
	end,
}) :: AnyCodec

Codecs.f32 = table.freeze({
	kind = "f32",
	signature = "f32",
	fixedSize = 4,
	minBits = 32,
	boundsSafeOnly = false,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writef32(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or v - v ~= 0 or math.abs(v) > F32_MAX then
			error(`Ion: expected finite f32, got {tostring(v)}`, 0)
		end
		buffer.writef32(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readf32(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, ctx: SafeCtx): any
		local n = buffer.readf32(b, p)
		if n - n ~= 0 then
			return sfailAt(ctx, "Ion: non-finite f32 rejected")
		end
		return n
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 4 <= w.cap then w.buf else ensure(w, 4)
		buffer.writef32(b, p, v)
		w.pos = p + 4
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or v - v ~= 0 or math.abs(v) > F32_MAX then
			error(`Ion: expected finite f32, got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 4 <= w.cap then w.buf else ensure(w, 4)
		buffer.writef32(b, p, v)
		w.pos = p + 4
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readf32(b, pos), pos + 4
	end,
	-- direct buffer.readf32 required for Luau O2 FASTCALL2
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 4 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		local n = buffer.readf32(b, pos)
		if n - n ~= 0 then
			return sfail(ctx, "Ion: non-finite f32 rejected")
		end
		return n, pos + 4
	end,
}) :: AnyCodec

Codecs.f64 = table.freeze({
	kind = "f64",
	signature = "f64",
	fixedSize = 8,
	minBits = 64,
	boundsSafeOnly = false,
	noThrowSafe = true,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writef64(b, p, v)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "number" or v - v ~= 0 then
			error(`Ion: expected finite f64, got {tostring(v)}`, 0)
		end
		buffer.writef64(b, p, v)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readf64(b, p)
	end,
	readSafeAt = function(b: buffer, p: number, ctx: SafeCtx): any
		local n = buffer.readf64(b, p)
		if n - n ~= 0 then
			return sfailAt(ctx, "Ion: non-finite f64 rejected")
		end
		return n
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 8 <= w.cap then w.buf else ensure(w, 8)
		buffer.writef64(b, p, v)
		w.pos = p + 8
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "number" or v - v ~= 0 then
			error(`Ion: expected finite f64, got {tostring(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 8 <= w.cap then w.buf else ensure(w, 8)
		buffer.writef64(b, p, v)
		w.pos = p + 8
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readf64(b, pos), pos + 8
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 8 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		local n = buffer.readf64(b, pos)
		if n - n ~= 0 then
			return sfail(ctx, "Ion: non-finite f64 rejected")
		end
		return n, pos + 8
	end,
}) :: AnyCodec

Codecs.bool = table.freeze({
	kind = "bool",
	signature = "bool",
	fixedSize = 1,
	minBits = 8,
	boundsSafeOnly = false,
	noThrowSafe = true,
	bitWidth = 1,
	writeAt = function(b: buffer, p: number, v: any)
		buffer.writeu8(b, p, if v then 1 else 0)
	end,
	writeCheckedAt = function(b: buffer, p: number, v: any)
		if type(v) ~= "boolean" then
			error(`Ion: expected boolean, got {typeof(v)}`, 0)
		end
		buffer.writeu8(b, p, if v then 1 else 0)
	end,
	readAt = function(b: buffer, p: number): any
		return buffer.readu8(b, p) == 1
	end,
	readSafeAt = function(b: buffer, p: number, ctx: SafeCtx): any
		local x = buffer.readu8(b, p)
		if x > 1 then
			return sfailAt(ctx, `Ion: invalid bool byte {x}`)
		end
		return x == 1
	end,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
		buffer.writeu8(b, p, if v then 1 else 0)
		w.pos = p + 1
	end,
	writeChecked = function(w: Writer, v: any)
		if type(v) ~= "boolean" then
			error(`Ion: expected boolean, got {typeof(v)}`, 0)
		end
		local p = w.pos
		local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
		buffer.writeu8(b, p, if v then 1 else 0)
		w.pos = p + 1
	end,
	read = function(b: buffer, pos: number): (any, number)
		return buffer.readu8(b, pos) == 1, pos + 1
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 1 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		local x = buffer.readu8(b, pos)
		if x > 1 then
			return sfail(ctx, `Ion: invalid bool byte {x}`)
		end
		return x == 1, pos + 1
	end,
	writeBits = function(v: any): number
		return if v then 1 else 0
	end,
	writeBitsChecked = function(v: any): number
		if type(v) ~= "boolean" then
			error(`Ion: expected boolean, got {typeof(v)}`, 0)
		end
		return if v then 1 else 0
	end,
	readBits = function(bits: number): boolean
		return bits == 1
	end,
	readBitsSafe = function(bits: number): boolean
		return bits == 1
	end,
}) :: AnyCodec

Codecs.varint = table.freeze({
	kind = "varint",
	signature = "varint",
	fixedSize = nil,
	minBits = 8,
	write = function(w: Writer, v: any)
		local b = ensure(w, 8)
		w.pos = writeVarUint(b, w.pos, v)
	end,
	writeChecked = function(w: Writer, v: any)
		local n = checkInt(v, 0, Cursor.MAX_SAFE_INT, "varint")
		local b = ensure(w, 8)
		w.pos = writeVarUint(b, w.pos, n)
	end,
	read = readVarUint,
	noThrowSafe = true,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (number, number)
		local u, np = readVarUintSafeS(b, pos, ctx.len)
		if np < 0 then
			return sfail(ctx, "truncated varint")
		end
		return u, np
	end,
}) :: AnyCodec

Codecs.zigzag = table.freeze({
	kind = "zigzag",
	signature = "zigzag",
	fixedSize = nil,
	minBits = 8,
	noThrowSafe = true,
	write = function(w: Writer, v: any)
		local b = ensure(w, 8)
		w.pos = writeVarUint(b, w.pos, zigzagEncode(v))
	end,
	writeChecked = function(w: Writer, v: any)
		local n = checkInt(v, -4503599627370495, 4503599627370495, "zigzag")
		local b = ensure(w, 8)
		w.pos = writeVarUint(b, w.pos, zigzagEncode(n))
	end,
	read = function(b: buffer, pos: number): (number, number)
		local u, np = readVarUint(b, pos)
		return zigzagDecode(u), np
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (number, number)
		local u, np = readVarUintSafeS(b, pos, ctx.len)
		if np < 0 then
			return sfail(ctx, "truncated varint")
		end
		return zigzagDecode(u), np
	end,
}) :: AnyCodec

-- Bit-level unsigned integer (1..16 bits; hoisted into struct headers automatically).
function Codecs.bits(n: number): AnyCodec
	if type(n) ~= "number" or n < 1 or n > 16 or math.floor(n) ~= n then
		error(`Ion.bits: width must be integer in 1..16, got {tostring(n)}`, 3)
	end
	local maxVal = bit32.lshift(1, n) - 1
	local byteW = if n <= 8 then 1 else 2
	return makeFixed(
		"bits",
		`bits({n})`,
		byteW,
		if byteW == 1 then buffer.writeu8 else buffer.writeu16,
		function(b, p, v)
			local x = checkInt(v, 0, maxVal, `bits({n})`)
			if byteW == 1 then
				buffer.writeu8(b, p, x)
			else
				buffer.writeu16(b, p, x)
			end
		end,
		if byteW == 1 then buffer.readu8 else buffer.readu16,
		function(b, p, ctx)
			local x = if byteW == 1 then buffer.readu8(b, p) else buffer.readu16(b, p)
			if x > maxVal then
				return sfailAt(ctx, `Ion: bits({n}) value {x} out of range`)
			end
			return x
		end,
		{
			bitWidth = n,
			noThrowSafe = true,
			writeBits = function(v: any): number
				return v
			end,
			writeBitsChecked = function(v: any): number
				return checkInt(v, 0, maxVal, `bits({n})`)
			end,
			readBits = function(bits: number): number
				return bits
			end,
			readBitsSafe = function(bits: number, _ctx: SafeCtx?): number
				return bits
			end,
		}
	)
end

-- Bounded integer or quantized range [lo, hi] with optional step; hoisted into struct bit headers when <= 16 bits.
function Codecs.range(lo: number, hi: number, step: number?): AnyCodec
	local st = step or 1
	if type(lo) ~= "number" or type(hi) ~= "number" or lo >= hi or st <= 0 then
		error("Ion.range: expected lo < hi and step > 0", 3)
	end
	local steps = math.round((hi - lo) / st)
	local bw = Plan.bitsForCount(steps + 1)
	if bw < 1 or bw > 16 then
		error(`Ion.range: span requires {bw} bits (supported: 1..16)`, 3)
	end
	local byteW = if bw <= 8 then 1 else 2
	local invSt = 1 / st
	local function pack(v: number): number
		return math.clamp(math.round((v - lo) * invSt), 0, steps)
	end
	local function packChecked(v: any): number
		local n = checkFinite(v, "range")
		if n < lo - st * 0.5 or n > hi + st * 0.5 then
			error(`Ion.range: value {n} outside [{lo}, {hi}]`, 0)
		end
		return math.clamp(math.round((n - lo) * invSt), 0, steps)
	end
	local function unpack(q: number): number
		return lo + q * st
	end
	return makeFixed("range", `range({lo},{hi},{st})`, byteW, function(b, p, v)
		local q = pack(v)
		if byteW == 1 then
			buffer.writeu8(b, p, q)
		else
			buffer.writeu16(b, p, q)
		end
	end, function(b, p, v)
		local q = packChecked(v)
		if byteW == 1 then
			buffer.writeu8(b, p, q)
		else
			buffer.writeu16(b, p, q)
		end
	end, function(b, p)
		return unpack(if byteW == 1 then buffer.readu8(b, p) else buffer.readu16(b, p))
	end, function(b, p, ctx)
		local q = if byteW == 1 then buffer.readu8(b, p) else buffer.readu16(b, p)
		if q > steps then
			return sfailAt(ctx, `Ion.range: quantized value {q} > {steps}`)
		end
		return unpack(q)
	end, {
		bitWidth = bw,
		noThrowSafe = true,
		rangeMin = lo,
		rangeMax = hi,
		rangeStep = st,
		writeBits = pack,
		writeBitsChecked = packChecked,
		readBits = unpack,
		readBitsSafe = function(q: number, ctx: SafeCtx?): any
			if q > steps then
				if ctx ~= nil then
					return sfailAt(ctx, `Ion.range: quantized value {q} > {steps}`)
				end
				error(`Ion.range: quantized value {q} > {steps}`, 0)
			end
			return unpack(q)
		end,
	})
end

-- Enum accepting either Z-style set `{ Idle = true, Run = true }` (for literal type inference!)
-- or ordered array `{ "Idle", "Run" }`. Always produces canonical length-prefixed signature.
function Codecs.enum(spec: any): AnyCodec
	if type(spec) ~= "table" then
		error("Ion.enum: expected table of enum names", 3)
	end
	local values: { string } = {}
	if #spec > 0 and type(spec[1]) == "string" then
		for i = 1, #spec do
			local v = spec[i]
			if type(v) ~= "string" then
				error("Ion.enum: array elements must be strings", 3)
			end
			values[i] = v
		end
	else
		for k, v in spec do
			if type(k) ~= "string" or v ~= true then
				error("Ion.enum: set form expects { Name = true, ... }", 3)
			end
			table.insert(values, k)
		end
		table.sort(values)
	end
	local count = #values
	if count == 0 or count > 65535 then
		error(`Ion.enum: count {count} must be in 1..65535`, 3)
	end
	local toIdx: { [string]: number } = {}
	local sigParts = table.create(count) :: { string }
	for i, name in values do
		if toIdx[name] ~= nil then
			error(`Ion.enum: duplicate variant "{name}"`, 3)
		end
		toIdx[name] = i - 1
		sigParts[i] = Plan.encodeToken(name)
	end
	local bw = Plan.bitsForCount(count)
	local byteW = if count <= 256 then 1 else 2
	local sig = `enum({count}:{table.concat(sigParts, ",")})`
	return makeFixed("enum", sig, byteW, function(b, p, v)
		local idx = toIdx[v]
		if idx == nil then
			error(`Ion.enum: unknown value "{tostring(v)}"`, 0)
		end
		if byteW == 1 then
			buffer.writeu8(b, p, idx)
		else
			buffer.writeu16(b, p, idx)
		end
	end, function(b, p, v)
		local idx = toIdx[v]
		if idx == nil then
			error(`Ion.enum: unknown value "{tostring(v)}"`, 0)
		end
		if byteW == 1 then
			buffer.writeu8(b, p, idx)
		else
			buffer.writeu16(b, p, idx)
		end
	end, function(b, p)
		local idx = if byteW == 1 then buffer.readu8(b, p) else buffer.readu16(b, p)
		return values[idx + 1]
	end, function(b, p, ctx)
		local idx = if byteW == 1 then buffer.readu8(b, p) else buffer.readu16(b, p)
		local res = values[idx + 1]
		if res == nil then
			return sfailAt(ctx, `Ion.enum: ordinal {idx} out of range`)
		end
		return res
	end, {
		bitWidth = if bw > 0 and bw <= 16 then bw else nil,
		noThrowSafe = true,
		enumValues = table.freeze(values),
		enumMap = table.freeze(toIdx),
		writeBits = function(v: any): number
			local idx = toIdx[v]
			if idx == nil then
				error(`Ion.enum: unknown value "{tostring(v)}"`, 0)
			end
			return idx
		end,
		writeBitsChecked = function(v: any): number
			local idx = toIdx[v]
			if idx == nil then
				error(`Ion.enum: unknown value "{tostring(v)}"`, 0)
			end
			return idx
		end,
		readBits = function(idx: number): string
			return values[idx + 1]
		end,
		readBitsSafe = function(idx: number, ctx: SafeCtx?): any
			local res = values[idx + 1]
			if res == nil then
				if ctx ~= nil then
					return sfailAt(ctx, `Ion.enum: ordinal {idx} out of range`)
				end
				error(`Ion.enum: ordinal {idx} out of range`, 0)
			end
			return res
		end,
	})
end

-- String codec with auto-inferred length prefix (u8 for <=255, u16 for <=65535, varint if omitted).
-- Prefix-specialized with fused single-ensure capacity checks for -O2 speed.
function Codecs.str(maxBytes: number?): AnyCodec
	local prefix, maxB = Plan.prefixForMax(maxBytes)
	local sig = `str({prefix}:{maxB})`
	if prefix == "u8" then
		return table.freeze({
			kind = "str",
			signature = sig,
			fixedSize = nil,
			minBits = 8,
			noThrowSafe = true,
			prefix = prefix,
			maxCount = maxB,
			write = function(w: Writer, v: any)
				local s = v :: string
				local n = #s
				local p = w.pos
				local need = 1 + n
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				buffer.writeu8(b, p, n)
				if n > 0 then
					buffer.writestring(b, p + 1, s, n)
				end
				w.pos = p + need
			end,
			writeChecked = function(w: Writer, v: any)
				if type(v) ~= "string" then
					error(`Ion.str: expected string, got {typeof(v)}`, 0)
				end
				local n = #v
				if n > maxB then
					error(`Ion.str: length {n} > {maxB}`, 0)
				end
				local p = w.pos
				local need = 1 + n
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				buffer.writeu8(b, p, n)
				if n > 0 then
					buffer.writestring(b, p + 1, v, n)
				end
				w.pos = p + need
			end,
			read = function(b: buffer, pos: number): (string, number)
				local n = buffer.readu8(b, pos)
				local p = pos + 1
				if n == 0 then
					return "", p
				end
				return buffer.readstring(b, p, n), p + n
			end,
			readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (string, number)
				local len = ctx.len
				if pos + 1 > len then
					return sfail(ctx, "buffer truncated")
				end
				local n = buffer.readu8(b, pos)
				local p = pos + 1
				if n > maxB or n > ctx.maxStringBytes or p + n > len then
					return sfail(ctx, "buffer truncated")
				end
				if n == 0 then
					return "", p
				end
				return buffer.readstring(b, p, n), p + n
			end,
		}) :: AnyCodec
	elseif prefix == "u16" then
		return table.freeze({
			kind = "str",
			signature = sig,
			fixedSize = nil,
			minBits = 8,
			noThrowSafe = true,
			prefix = prefix,
			maxCount = maxB,
			write = function(w: Writer, v: any)
				local s = v :: string
				local n = #s
				local p = w.pos
				local need = 2 + n
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				buffer.writeu16(b, p, n)
				if n > 0 then
					buffer.writestring(b, p + 2, s, n)
				end
				w.pos = p + need
			end,
			writeChecked = function(w: Writer, v: any)
				if type(v) ~= "string" then
					error(`Ion.str: expected string, got {typeof(v)}`, 0)
				end
				local n = #v
				if n > maxB then
					error(`Ion.str: length {n} > {maxB}`, 0)
				end
				local p = w.pos
				local need = 2 + n
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				buffer.writeu16(b, p, n)
				if n > 0 then
					buffer.writestring(b, p + 2, v, n)
				end
				w.pos = p + need
			end,
			read = function(b: buffer, pos: number): (string, number)
				local n = buffer.readu16(b, pos)
				local p = pos + 2
				if n == 0 then
					return "", p
				end
				return buffer.readstring(b, p, n), p + n
			end,
			readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (string, number)
				local len = ctx.len
				if pos + 2 > len then
					return sfail(ctx, "buffer truncated")
				end
				local n = buffer.readu16(b, pos)
				local p = pos + 2
				if n > maxB or n > ctx.maxStringBytes or p + n > len then
					return sfail(ctx, "buffer truncated")
				end
				if n == 0 then
					return "", p
				end
				return buffer.readstring(b, p, n), p + n
			end,
		}) :: AnyCodec
	end
	return table.freeze({
		kind = "str",
		signature = sig,
		fixedSize = nil,
		minBits = 8,
		noThrowSafe = true,
		prefix = prefix,
		maxCount = maxB,
		write = function(w: Writer, v: any)
			local s = v :: string
			local n = #s
			local p = w.pos
			local need = n + 8
			local b = if p + need <= w.cap then w.buf else ensure(w, need)
			if n < 128 then
				buffer.writeu8(b, p, n)
				p += 1
			else
				p = writeVarUint(b, p, n)
			end
			if n > 0 then
				buffer.writestring(b, p, s, n)
				p += n
			end
			w.pos = p
		end,
		writeChecked = function(w: Writer, v: any)
			if type(v) ~= "string" then
				error(`Ion.str: expected string, got {typeof(v)}`, 0)
			end
			local n = #v
			if n > maxB then
				error(`Ion.str: length {n} > {maxB}`, 0)
			end
			local p = w.pos
			local need = n + 8
			local b = if p + need <= w.cap then w.buf else ensure(w, need)
			if n < 128 then
				buffer.writeu8(b, p, n)
				p += 1
			else
				p = writeVarUint(b, p, n)
			end
			if n > 0 then
				buffer.writestring(b, p, v, n)
				p += n
			end
			w.pos = p
		end,
		read = function(b: buffer, pos: number): (string, number)
			local n, p = readVarUint(b, pos)
			if n == 0 then
				return "", p
			end
			return buffer.readstring(b, p, n), p + n
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (string, number)
			local len = ctx.len
			local n, p = readVarUintSafeS(b, pos, len)
			if p < 0 or n > maxB or n > ctx.maxStringBytes or p + n > len then
				return sfail(ctx, "buffer truncated")
			end
			if n == 0 then
				return "", p
			end
			return buffer.readstring(b, p, n), p + n
		end,
	}) :: AnyCodec
end

function Codecs.bytes(maxBytes: number?): AnyCodec
	local prefix, maxB = Plan.prefixForMax(maxBytes)
	local sig = `bytes({prefix}:{maxB})`
	local prefBytes = if prefix == "u8" then 1 elseif prefix == "u16" then 2 else 8
	return table.freeze({
		kind = "bytes",
		signature = sig,
		fixedSize = nil,
		minBits = 8,
		noThrowSafe = true,
		prefix = prefix,
		maxCount = maxB,
		write = function(w: Writer, v: any)
			local src = v :: buffer
			local n = buffer.len(src)
			local p = w.pos
			local need = prefBytes + n
			local b = if p + need <= w.cap then w.buf else ensure(w, need)
			if prefix == "u8" then
				buffer.writeu8(b, p, n)
				p += 1
			elseif prefix == "u16" then
				buffer.writeu16(b, p, n)
				p += 2
			else
				p = writeVarUint(b, p, n)
			end
			if n > 0 then
				buffer.copy(b, p, src, 0, n)
				p += n
			end
			w.pos = p
		end,
		writeChecked = function(w: Writer, v: any)
			if type(v) ~= "buffer" then
				error(`Ion.bytes: expected buffer, got {typeof(v)}`, 0)
			end
			local n = buffer.len(v)
			if n > maxB then
				error(`Ion.bytes: length {n} > {maxB}`, 0)
			end
			local p = w.pos
			local need = prefBytes + n
			local b = if p + need <= w.cap then w.buf else ensure(w, need)
			if prefix == "u8" then
				buffer.writeu8(b, p, n)
				p += 1
			elseif prefix == "u16" then
				buffer.writeu16(b, p, n)
				p += 2
			else
				p = writeVarUint(b, p, n)
			end
			if n > 0 then
				buffer.copy(b, p, v, 0, n)
				p += n
			end
			w.pos = p
		end,
		read = function(b: buffer, pos: number): (buffer, number)
			local n, p = readPrefix(b, pos, prefix)
			local out = buffer.create(n)
			if n > 0 then
				buffer.copy(out, 0, b, p, n)
			end
			return out, p + n
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (buffer, number)
			local cap = math.min(maxB, ctx.maxBytes)
			local n, p = readPrefixSafe(b, pos, prefix, ctx, cap)
			if p < 0 then
				return nil :: any, -1
			end
			if p + n > ctx.len then
				return sfail(ctx, "buffer truncated")
			end
			local out = buffer.create(n)
			if n > 0 then
				buffer.copy(out, 0, b, p, n)
			end
			return out, p + n
		end,
	}) :: AnyCodec
end

-- =========================================================================
-- Roblox & Domain Compression Codecs
-- =========================================================================

local function readVec3Raw(b: buffer, p: number): any
	if HAS_VEC3_OPS and NATIVE_VEC3 then
		return bufferExt.readvectorf32x3(b, p) :: any
	elseif NATIVE_VEC3 then
		return vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
	end
	return makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
end

local function writeVec3Raw(b: buffer, p: number, v: any)
	if HAS_VEC3_OPS and NATIVE_VEC3 then
		bufferExt.writevectorf32x3(b, p, v)
		return
	end
	buffer.writef32(b, p, v.X)
	buffer.writef32(b, p + 4, v.Y)
	buffer.writef32(b, p + 8, v.Z)
end

local function writeVec3Checked(b: buffer, p: number, v: any)
	if type(v) == "vector" then
		local x, y, z = (v :: any).x, (v :: any).y, (v :: any).z
		if (x - x) + (y - y) + (z - z) ~= 0 then
			error("Ion.vec3: non-finite component", 0)
		end
		if HAS_VEC3_OPS then
			bufferExt.writevectorf32x3(b, p, v)
		else
			buffer.writef32(b, p, x)
			buffer.writef32(b, p + 4, y)
			buffer.writef32(b, p + 8, z)
		end
		return
	elseif not NATIVE_VEC3 and typeof(v) == "Vector3" then
		local x, y, z = v.X, v.Y, v.Z
		if (x - x) + (y - y) + (z - z) ~= 0 then
			error("Ion.vec3: non-finite component", 0)
		end
		buffer.writef32(b, p, x)
		buffer.writef32(b, p + 4, y)
		buffer.writef32(b, p + 8, z)
		return
	end
	error(`Ion.vec3: expected Vector3, got {typeof(v)}`, 0)
end

local function readVec3Safe(b: buffer, p: number, ctx: SafeCtx?): any
	if HAS_VEC3_OPS and NATIVE_VEC3 then
		local v = bufferExt.readvectorf32x3(b, p)
		if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
			if ctx ~= nil then
				return sfailAt(ctx, "Ion.vec3: non-finite component rejected")
			end
			error("Ion.vec3: non-finite component rejected", 0)
		end
		return v :: any
	end
	local x, y, z = buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)
	if (x - x) + (y - y) + (z - z) ~= 0 then
		if ctx ~= nil then
			return sfailAt(ctx, "Ion.vec3: non-finite component rejected")
		end
		error("Ion.vec3: non-finite component rejected", 0)
	end
	if NATIVE_VEC3 then
		return vector.create(x, y, z) :: any
	end
	return makeVec3(x, y, z)
end

Codecs.vec3 = table.freeze({
	kind = "vec3",
	signature = "vec3",
	fixedSize = 12,
	minBits = 96,
	boundsSafeOnly = false,
	noThrowSafe = true,
	writeAt = writeVec3Raw,
	writeCheckedAt = writeVec3Checked,
	readAt = readVec3Raw,
	readSafeAt = readVec3Safe :: any,
	write = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 12 <= w.cap then w.buf else ensure(w, 12)
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			bufferExt.writevectorf32x3(b, p, v)
		else
			buffer.writef32(b, p, v.X)
			buffer.writef32(b, p + 4, v.Y)
			buffer.writef32(b, p + 8, v.Z)
		end
		w.pos = p + 12
	end,
	writeChecked = function(w: Writer, v: any)
		local p = w.pos
		local b = if p + 12 <= w.cap then w.buf else ensure(w, 12)
		writeVec3Checked(b, p, v)
		w.pos = p + 12
	end,
	read = function(b: buffer, pos: number): (any, number)
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			return bufferExt.readvectorf32x3(b, pos) :: any, pos + 12
		elseif NATIVE_VEC3 then
			return vector.create(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)) :: any, pos + 12
		end
		return makeVec3(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)), pos + 12
	end,
	readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
		if pos + 12 > ctx.len then
			return sfail(ctx, "buffer truncated")
		end
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			local v = bufferExt.readvectorf32x3(b, pos)
			if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
				return sfail(ctx, "Ion.vec3: non-finite component rejected")
			end
			return v :: any, pos + 12
		end
		local x, y, z = buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)
		if (x - x) + (y - y) + (z - z) ~= 0 then
			return sfail(ctx, "Ion.vec3: non-finite component rejected")
		end
		if NATIVE_VEC3 then
			return vector.create(x, y, z) :: any, pos + 12
		end
		return makeVec3(x, y, z), pos + 12
	end,
}) :: AnyCodec

Codecs.vec3f16 = makeFixed("vec3f16", "vec3f16", 6, function(b, p, v)
	if type(v) == "vector" then
		buffer.writeu16(b, p, packF16((v :: any).x))
		buffer.writeu16(b, p + 2, packF16((v :: any).y))
		buffer.writeu16(b, p + 4, packF16((v :: any).z))
	else
		buffer.writeu16(b, p, packF16(v.X or v.x))
		buffer.writeu16(b, p + 2, packF16(v.Y or v.y))
		buffer.writeu16(b, p + 4, packF16(v.Z or v.z))
	end
end, function(b, p, v)
	local tv = type(v)
	if tv ~= "vector" and tv ~= "table" and typeof(v) ~= "Vector3" then
		error(`Ion.vec3f16: expected Vector3 or table, got {typeof(v)}`, 0)
	end
	local rx: any, ry: any, rz: any
	if tv == "vector" then
		rx, ry, rz = (v :: any).x, (v :: any).y, (v :: any).z
	else
		rx, ry, rz = v.X or v.x, v.Y or v.y, v.Z or v.z
	end
	local x, y, z = checkFinite(rx, "vec3f16.x"), checkFinite(ry, "vec3f16.y"), checkFinite(rz, "vec3f16.z")
	if x < -65504 or x > 65504 or y < -65504 or y > 65504 or z < -65504 or z > 65504 then
		error(`Ion.vec3f16: component out of f16 range [-65504, 65504]`, 0)
	end
	buffer.writeu16(b, p, packF16(x))
	buffer.writeu16(b, p + 2, packF16(y))
	buffer.writeu16(b, p + 4, packF16(z))
end, function(b, p)
	return makeVec3(unpackF16(buffer.readu16(b, p)), unpackF16(buffer.readu16(b, p + 2)), unpackF16(buffer.readu16(b, p + 4)))
end, function(b, p, ctx)
	local x = unpackF16(buffer.readu16(b, p))
	local y = unpackF16(buffer.readu16(b, p + 2))
	local z = unpackF16(buffer.readu16(b, p + 4))
	if x ~= x or y ~= y or z ~= z or math.abs(x) == math.huge or math.abs(y) == math.huge or math.abs(z) == math.huge then
		return sfailAt(ctx, "Ion.vec3f16: non-finite rejected")
	end
	return makeVec3(x, y, z)
end, { noThrowSafe = true })

-- Quantized Vector3: 6 bytes (i16 x 3) by default, or 4 bytes packed (11+10+11 bits) when packed = true.
function Codecs.vec3Q(step: number, packed: boolean?): AnyCodec
	if type(step) ~= "number" or step <= 0 or step ~= step or step == math.huge then
		error("Ion.vec3Q: step must be positive finite number", 3)
	end
	local inv = 1 / step
	if packed then
		return makeFixed("vec3Q_packed", `vec3Qp({step})`, 4, function(b, p, v)
			local qx = math.clamp(math.round((v.X or v.x) * inv), -1024, 1023) + 1024
			local qy = math.clamp(math.round((v.Y or v.y) * inv), -512, 511) + 512
			local qz = math.clamp(math.round((v.Z or v.z) * inv), -1024, 1023) + 1024
			buffer.writeu32(b, p, bit32.bor(qx, bit32.lshift(qy, 11), bit32.lshift(qz, 21)))
		end, function(b, p, v)
			local x, y, z = checkFinite(v.X or v.x, "x"), checkFinite(v.Y or v.y, "y"), checkFinite(v.Z or v.z, "z")
			local qx, qy, qz = math.round(x * inv), math.round(y * inv), math.round(z * inv)
			if qx < -1024 or qx > 1023 or qy < -512 or qy > 511 or qz < -1024 or qz > 1023 then
				error("Ion.vec3Q(packed): coordinate out of bounds", 0)
			end
			buffer.writeu32(b, p, bit32.bor(qx + 1024, bit32.lshift(qy + 512, 11), bit32.lshift(qz + 1024, 21)))
		end, function(b, p)
			local w = buffer.readu32(b, p)
			return makeVec3((bit32.band(w, 2047) - 1024) * step, (bit32.extract(w, 11, 10) - 512) * step, (bit32.extract(w, 21, 11) - 1024) * step)
		end, nil, { step = step })
	end
	return makeFixed("vec3Q", `vec3Q({step})`, 6, function(b, p, v)
		buffer.writei16(b, p, math.clamp(math.round((v.X or v.x) * inv), -32768, 32767))
		buffer.writei16(b, p + 2, math.clamp(math.round((v.Y or v.y) * inv), -32768, 32767))
		buffer.writei16(b, p + 4, math.clamp(math.round((v.Z or v.z) * inv), -32768, 32767))
	end, function(b, p, v)
		local x, y, z = checkFinite(v.X or v.x, "x"), checkFinite(v.Y or v.y, "y"), checkFinite(v.Z or v.z, "z")
		local qx, qy, qz = math.round(x * inv), math.round(y * inv), math.round(z * inv)
		if qx < -32768 or qx > 32767 or qy < -32768 or qy > 32767 or qz < -32768 or qz > 32767 then
			error("Ion.vec3Q: coordinate out of i16 bounds", 0)
		end
		buffer.writei16(b, p, qx)
		buffer.writei16(b, p + 2, qy)
		buffer.writei16(b, p + 4, qz)
	end, function(b, p)
		return makeVec3(buffer.readi16(b, p) * step, buffer.readi16(b, p + 2) * step, buffer.readi16(b, p + 4) * step)
	end, nil, { step = step })
end

local makeVec2: (number, number) -> any = if (Vector2 :: any) ~= nil
	then (Vector2 :: any).new
	else function(x: number, y: number)
		return vector.create(x, y, 0)
	end

Codecs.vec2 = makeFixed("vec2", "vec2", 8, function(b, p, v)
	if HAS_VEC2_OPS and type(v) == "vector" then
		bufferExt.writevectorf32x2(b, p, v)
		return
	end
	buffer.writef32(b, p, v.X or v.x)
	buffer.writef32(b, p + 4, v.Y or v.y)
end, function(b, p, v)
	local tv = type(v)
	if tv ~= "vector" and tv ~= "table" and typeof(v) ~= "Vector2" then
		error(`Ion.vec2: expected Vector2, got {typeof(v)}`, 0)
	end
	local rx: any, ry: any
	if tv == "vector" then
		rx, ry = (v :: any).x, (v :: any).y
	else
		rx, ry = v.X or v.x, v.Y or v.y
	end
	local x, y = checkFinite(rx, "vec2.x"), checkFinite(ry, "vec2.y")
	if math.abs(x) > F32_MAX or math.abs(y) > F32_MAX then
		error(`Ion.vec2: component exceeds f32 range`, 0)
	end
	if HAS_VEC2_OPS and tv == "vector" then
		bufferExt.writevectorf32x2(b, p, v)
	else
		buffer.writef32(b, p, x)
		buffer.writef32(b, p + 4, y)
	end
end, function(b, p)
	if HAS_VEC2_OPS and NATIVE_VEC2 then
		return bufferExt.readvectorf32x2(b, p)
	end
	return makeVec2(buffer.readf32(b, p), buffer.readf32(b, p + 4))
end, function(b, p, ctx)
	if HAS_VEC2_OPS and NATIVE_VEC2 then
		local v = bufferExt.readvectorf32x2(b, p)
		if (v.x - v.x) + (v.y - v.y) ~= 0 then
			return sfailAt(ctx, "Ion.vec2: non-finite rejected")
		end
		return v
	end
	local x, y = buffer.readf32(b, p), buffer.readf32(b, p + 4)
	if (x - x) + (y - y) ~= 0 then
		return sfailAt(ctx, "Ion.vec2: non-finite rejected")
	end
	return makeVec2(x, y)
end, { noThrowSafe = true })

Codecs.color3 = makeFixed("color3", "color3", 3, function(b, p, v)
	buffer.writeu8(b, p, math.clamp(math.round(v.R * 255), 0, 255))
	buffer.writeu8(b, p + 1, math.clamp(math.round(v.G * 255), 0, 255))
	buffer.writeu8(b, p + 2, math.clamp(math.round(v.B * 255), 0, 255))
end, function(b, p, v)
	if typeof(v) ~= "Color3" then
		error(`Ion.color3: expected Color3, got {typeof(v)}`, 0)
	end
	buffer.writeu8(b, p, math.clamp(math.round(v.R * 255), 0, 255))
	buffer.writeu8(b, p + 1, math.clamp(math.round(v.G * 255), 0, 255))
	buffer.writeu8(b, p + 2, math.clamp(math.round(v.B * 255), 0, 255))
end, function(b, p)
	return (Color3 :: any).fromRGB(buffer.readu8(b, p), buffer.readu8(b, p + 1), buffer.readu8(b, p + 2))
end, nil)

-- Smallest-three quaternion rotation codecs (rot32 = 4B, rot48 = 6B) and CFrameQ composite.
local function checkCFrameQuat(cf: any, label: string): (number, number, number, number)
	if typeof(cf) ~= "CFrame" then
		error(`Ion.{label}: expected CFrame, got {typeof(cf)}`, 0)
	end
	local px, py, pz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = (cf :: CFrame):GetComponents()
	if (px - px) + (py - py) + (pz - pz) + (r00 - r00) + (r01 - r01) + (r02 - r02) + (r10 - r10) + (r11 - r11) + (r12 - r12) + (r20 - r20) + (r21 - r21) + (r22 - r22) ~= 0 then
		error(`Ion.{label}: non-finite CFrame component`, 0)
	end
	local x, y, z, w = Cursor.cframeToQuat(cf)
	if (x - x) + (y - y) + (z - z) + (w - w) ~= 0 then
		error(`Ion.{label}: non-finite rotation quaternion`, 0)
	end
	return x, y, z, w
end

Codecs.rot32 = makeFixed("rot32", "rot32", 4, function(b, p, v)
	local x, y, z, w = Cursor.cframeToQuat(v)
	buffer.writeu32(b, p, Cursor.packRot32(x, y, z, w))
end, function(b, p, v)
	local x, y, z, w = checkCFrameQuat(v, "rot32")
	buffer.writeu32(b, p, Cursor.packRot32(x, y, z, w))
end, function(b, p)
	local x, y, z, w = Cursor.unpackRot32(buffer.readu32(b, p))
	return (CFrame :: any).new(0, 0, 0, x, y, z, w)
end, nil)

Codecs.rot48 = makeFixed("rot48", "rot48", 6, function(b, p, v)
	local x, y, z, w = Cursor.cframeToQuat(v)
	Cursor.writeRot48(b, p, x, y, z, w)
end, function(b, p, v)
	local x, y, z, w = checkCFrameQuat(v, "rot48")
	Cursor.writeRot48(b, p, x, y, z, w)
end, function(b, p)
	local x, y, z, w = Cursor.readRot48(b, p)
	return (CFrame :: any).new(0, 0, 0, x, y, z, w)
end, function(b, p, ctx)
	if bit32.btest(buffer.readu16(b, p + 4), 0x8000) then
		return sfailAt(ctx, "Ion.rot48: non-zero padding bit")
	end
	local x, y, z, w = Cursor.readRot48(b, p)
	return (CFrame :: any).new(0, 0, 0, x, y, z, w)
end, { noThrowSafe = true })

function Codecs.cframeQ(posCodec: AnyCodec, rotCodec: AnyCodec?): AnyCodec
	assertWireCodec(posCodec, "Ion.cframeQ")
	local rc = rotCodec or Codecs.rot32
	if type(rc) ~= "table" or (rc.kind ~= "rot32" and rc.kind ~= "rot48") then
		error("Ion.cframeQ: rotCodec must be Ion.rot32 or Ion.rot48", 3)
	end
	local ps = posCodec.fixedSize
	local rs = rc.fixedSize
	if ps == nil or rs == nil or posCodec.writeAt == nil or posCodec.readAt == nil then
		error("Ion.cframeQ: requires fixed-size posCodec and rotCodec", 3)
	end
	local pWriteAt = posCodec.writeAt :: (buffer, number, any) -> ()
	local pWriteChk = posCodec.writeCheckedAt :: (buffer, number, any) -> ()
	local pReadAt = posCodec.readAt :: (buffer, number) -> any
	local pReadSafe = posCodec.readSafeAt :: (buffer, number, SafeCtx) -> any
	local isRot32 = rc.kind == "rot32"
	local size = ps + rs
	return makeFixed("cframeQ", `cframeQ({posCodec.signature},{rc.signature})`, size, function(b, p, cf)
		pWriteAt(b, p, cf.Position)
		local x, y, z, w = Cursor.cframeToQuat(cf)
		if isRot32 then
			buffer.writeu32(b, p + ps, Cursor.packRot32(x, y, z, w))
		else
			Cursor.writeRot48(b, p + ps, x, y, z, w)
		end
	end, function(b, p, cf)
		local x, y, z, w = checkCFrameQuat(cf, "cframeQ")
		pWriteChk(b, p, cf.Position)
		if isRot32 then
			buffer.writeu32(b, p + ps, Cursor.packRot32(x, y, z, w))
		else
			Cursor.writeRot48(b, p + ps, x, y, z, w)
		end
	end, function(b, p)
		local pos = pReadAt(b, p)
		local x, y, z, w
		if isRot32 then
			x, y, z, w = Cursor.unpackRot32(buffer.readu32(b, p + ps))
		else
			x, y, z, w = Cursor.readRot48(b, p + ps)
		end
		local px: number, py: number, pz: number
		if type(pos) == "vector" then
			px, py, pz = (pos :: any).x, (pos :: any).y, (pos :: any).z
		else
			px, py, pz = pos.X or pos.x, pos.Y or pos.y, pos.Z or pos.z
		end
		return (CFrame :: any).new(px, py, pz, x, y, z, w)
	end, function(b, p, ctx)
		local pos = pReadSafe(b, p, ctx)
		if pos == nil then
			return nil
		end
		local x, y, z, w
		if isRot32 then
			x, y, z, w = Cursor.unpackRot32(buffer.readu32(b, p + ps))
		else
			if bit32.btest(buffer.readu16(b, p + ps + 4), 0x8000) then
				return sfailAt(ctx, "Ion.cframeQ: non-zero rot48 padding bit")
			end
			x, y, z, w = Cursor.readRot48(b, p + ps)
		end
		local px: number, py: number, pz: number
		if type(pos) == "vector" then
			px, py, pz = (pos :: any).x, (pos :: any).y, (pos :: any).z
		else
			px, py, pz = pos.X or pos.x, pos.Y or pos.y, pos.Z or pos.z
		end
		return (CFrame :: any).new(px, py, pz, x, y, z, w)
	end, { posCodec = posCodec, rotCodec = rc, noThrowSafe = posCodec.noThrowSafe == true })
end

Codecs.cframe = Codecs.cframeQ(Codecs.vec3, Codecs.rot48)

-- =========================================================================
-- Combinators: opt, tagged, array, fixedArray, map, keyedArray, struct
-- =========================================================================

function Codecs.opt(inner: AnyCodec): AnyCodec
	assertWireCodec(inner, "Ion.opt")
	local iWrite, iWriteChk, iRead, iReadSafe = inner.write, inner.writeChecked, inner.read, inner.readSafe
	return table.freeze({
		kind = "opt",
		signature = `opt({inner.signature})`,
		fixedSize = nil,
		minBits = 8,
		noThrowSafe = inner.noThrowSafe == true,
		inner = inner,
		write = function(w: Writer, v: any)
			local b = ensure(w, 1)
			if v == nil then
				buffer.writeu8(b, w.pos, 0)
				w.pos += 1
				return
			end
			buffer.writeu8(b, w.pos, 1)
			w.pos += 1
			iWrite(w, v)
		end,
		writeChecked = function(w: Writer, v: any)
			local b = ensure(w, 1)
			if v == nil then
				buffer.writeu8(b, w.pos, 0)
				w.pos += 1
				return
			end
			buffer.writeu8(b, w.pos, 1)
			w.pos += 1
			iWriteChk(w, v)
		end,
		read = function(b: buffer, pos: number): (any, number)
			if buffer.readu8(b, pos) == 0 then
				return nil, pos + 1
			end
			return iRead(b, pos + 1)
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
			if pos + 1 > ctx.len then
				return sfail(ctx, "buffer truncated")
			end
			local tag = buffer.readu8(b, pos)
			if tag == 0 then
				return nil, pos + 1
			elseif tag ~= 1 then
				return sfail(ctx, `Ion.opt: invalid presence tag {tag}`)
			end
			return iReadSafe(b, pos + 1, ctx)
		end,
	}) :: AnyCodec
end

function Codecs.tagged(variants: { [string]: AnyCodec }, tagKeyOpt: string?): AnyCodec
	if type(variants) ~= "table" then
		error("Ion.tagged: expected variants table", 3)
	end
	local tagKey = tagKeyOpt or "tag"
	local tags: { string } = {}
	for k in variants do
		if type(k) ~= "string" then
			error("Ion.tagged: variant keys must be strings", 3)
		end
		table.insert(tags, k)
	end
	table.sort(tags)
	local count = #tags
	if count == 0 or count > 256 then
		error(`Ion.tagged: variant count {count} must be in 1..256`, 3)
	end
	local idxToCodec = table.create(count) :: { AnyCodec }
	local idxToWrite = table.create(count) :: { (Writer, any) -> () }
	local idxToWriteChk = table.create(count) :: { (Writer, any) -> () }
	local idxToWriteAt = table.create(count) :: { ((buffer, number, any) -> ())? }
	local idxToWriteChkAt = table.create(count) :: { ((buffer, number, any) -> ())? }
	local idxToRead = table.create(count) :: { (buffer, number) -> (any, number) }
	local idxToReadAt = table.create(count) :: { ((buffer, number) -> any)? }
	local idxToReadSafe = table.create(count) :: { (buffer, number, SafeCtx) -> (any, number) }
	local idxToReadSafeAt = table.create(count) :: { ((buffer, number, SafeCtx) -> any)? }
	local idxToFixedSz = table.create(count) :: { number? }
	local tagToIdx: { [string]: number } = {}
	local sigParts = table.create(count) :: { string }
	local allVarNoThrow = true
	for i, t in tags do
		local c = variants[t]
		assertWireCodec(c, "Ion.tagged")
		idxToCodec[i] = c
		idxToWrite[i] = c.write
		idxToWriteChk[i] = c.writeChecked
		idxToWriteAt[i] = c.writeAt
		idxToWriteChkAt[i] = c.writeCheckedAt
		idxToRead[i] = c.read
		idxToReadAt[i] = c.readAt
		idxToReadSafe[i] = c.readSafe
		idxToReadSafeAt[i] = c.readSafeAt
		idxToFixedSz[i] = c.fixedSize
		tagToIdx[t] = i - 1
		sigParts[i] = Plan.encodeToken(t) .. "=" .. c.signature
		if not c.noThrowSafe then
			allVarNoThrow = false
		end
	end
	local discBits = Plan.bitsForCount(count)
	local sig = `tagged({Plan.encodeToken(tagKey)}:{table.concat(sigParts, ",")})`
	return table.freeze({
		kind = "tagged",
		signature = sig,
		fixedSize = nil,
		minBits = 8,
		noThrowSafe = allVarNoThrow,
		discBits = discBits,
		tagKey = tagKey,
		idxToTag = table.freeze(tags),
		idxToCodec = table.freeze(idxToCodec),
		tagToIdx = table.freeze(tagToIdx),
		write = function(w: Writer, v: any)
			local idx = tagToIdx[v[tagKey]]
			if idx == nil then
				error(`Ion.tagged: unknown variant "{tostring(v[tagKey])}"`, 0)
			end
			local slot = idx + 1
			local fsz = idxToFixedSz[slot]
			local wAt = idxToWriteAt[slot]
			local p = w.pos
			if fsz ~= nil and wAt ~= nil then
				local need = 1 + fsz
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				buffer.writeu8(b, p, idx)
				wAt(b, p + 1, v)
				w.pos = p + need
				return
			end
			local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
			buffer.writeu8(b, p, idx)
			w.pos = p + 1
			idxToWrite[slot](w, v)
		end,
		writeChecked = function(w: Writer, v: any)
			if type(v) ~= "table" then
				error("Ion.tagged: expected table", 0)
			end
			local idx = tagToIdx[v[tagKey]]
			if idx == nil then
				error(`Ion.tagged: unknown variant "{tostring(v[tagKey])}"`, 0)
			end
			local slot = idx + 1
			local fsz = idxToFixedSz[slot]
			local wAt = idxToWriteChkAt[slot]
			local p = w.pos
			if fsz ~= nil and wAt ~= nil then
				local need = 1 + fsz
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				buffer.writeu8(b, p, idx)
				wAt(b, p + 1, v)
				w.pos = p + need
				return
			end
			local b = if p + 1 <= w.cap then w.buf else ensure(w, 1)
			buffer.writeu8(b, p, idx)
			w.pos = p + 1
			idxToWriteChk[slot](w, v)
		end,
		read = function(b: buffer, pos: number): (any, number)
			local slot = buffer.readu8(b, pos) + 1
			local fsz = idxToFixedSz[slot]
			local rAt = idxToReadAt[slot]
			if fsz ~= nil and rAt ~= nil then
				local val = rAt(b, pos + 1)
				val[tagKey] = tags[slot]
				return val, pos + 1 + fsz
			end
			local val, np = idxToRead[slot](b, pos + 1)
			val[tagKey] = tags[slot]
			return val, np
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
			local d = ctx.depth + 1
			if d > ctx.maxDepth then
				return sfail(ctx, "nesting depth exceeded")
			end
			ctx.depth = d
			if pos + 1 > ctx.len then
				ctx.depth -= 1
				return sfail(ctx, "buffer truncated")
			end
			local idx = buffer.readu8(b, pos)
			local slot = idx + 1
			local rsFn = idxToReadSafe[slot]
			if rsFn == nil then
				ctx.depth -= 1
				return sfail(ctx, `Ion.tagged: discriminant {idx} out of range`)
			end
			local fsz = idxToFixedSz[slot]
			local rsAt = idxToReadSafeAt[slot]
			if fsz ~= nil and rsAt ~= nil then
				local np = pos + 1 + fsz
				if np > ctx.len then
					ctx.depth -= 1
					return sfail(ctx, "buffer truncated")
				end
				local val = rsAt(b, pos + 1, ctx)
				ctx.depth -= 1
				if val == nil then
					return nil, -1
				end
				val[tagKey] = tags[slot]
				return val, np
			end
			local val, np = rsFn(b, pos + 1, ctx)
			ctx.depth -= 1
			if np < 0 then
				return nil, -1
			end
			val[tagKey] = tags[slot]
			return val, np
		end,
	}) :: AnyCodec
end

-- Integer opcodes for direct-fastcall fixed-field struct, array, and Network primitive dispatch.
local FIXED_OP: { [string]: number } = {
	u8 = 1,
	u16 = 2,
	u32 = 3,
	i8 = 4,
	i16 = 5,
	i32 = 6,
	f32 = 7,
	f64 = 8,
	f16 = 9,
	vec3 = 10,
}

local PRIM_OPS: { [string]: number } = {
	u8 = 1,
	u16 = 2,
	u32 = 3,
	i8 = 4,
	i16 = 5,
	i32 = 6,
	f32 = 7,
	f64 = 8,
	f16 = 9,
	vec3 = 10,
	bool = 11,
}
Codecs.PRIM_OPS = PRIM_OPS

-- General homogeneous primitive-struct loop helpers (any field count fc >= 1, any primitive op 1..8, 10).
local function writeHomoFixed(op: number, b: buffer, base: number, v: any, fc: number, ks: { string }, offs: { number })
	if op == 1 then
		for i = 1, fc do
			buffer.writeu8(b, base + offs[i], v[ks[i]])
		end
	elseif op == 2 then
		for i = 1, fc do
			buffer.writeu16(b, base + offs[i], v[ks[i]])
		end
	elseif op == 3 then
		for i = 1, fc do
			buffer.writeu32(b, base + offs[i], v[ks[i]])
		end
	elseif op == 4 then
		for i = 1, fc do
			buffer.writei8(b, base + offs[i], v[ks[i]])
		end
	elseif op == 5 then
		for i = 1, fc do
			buffer.writei16(b, base + offs[i], v[ks[i]])
		end
	elseif op == 6 then
		for i = 1, fc do
			buffer.writei32(b, base + offs[i], v[ks[i]])
		end
	elseif op == 7 then
		for i = 1, fc do
			buffer.writef32(b, base + offs[i], v[ks[i]])
		end
	elseif op == 8 then
		for i = 1, fc do
			buffer.writef64(b, base + offs[i], v[ks[i]])
		end
	elseif op == 10 then
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			for i = 1, fc do
				bufferExt.writevectorf32x3(b, base + offs[i], v[ks[i]])
			end
		else
			for i = 1, fc do
				local fv = v[ks[i]]
				local p = base + offs[i]
				buffer.writef32(b, p, fv.X)
				buffer.writef32(b, p + 4, fv.Y)
				buffer.writef32(b, p + 8, fv.Z)
			end
		end
	end
end

local function readHomoFixed(op: number, b: buffer, base: number, res: any, fc: number, ks: { string }, offs: { number })
	if op == 1 then
		for i = 1, fc do
			res[ks[i]] = buffer.readu8(b, base + offs[i])
		end
	elseif op == 2 then
		for i = 1, fc do
			res[ks[i]] = buffer.readu16(b, base + offs[i])
		end
	elseif op == 3 then
		for i = 1, fc do
			res[ks[i]] = buffer.readu32(b, base + offs[i])
		end
	elseif op == 4 then
		for i = 1, fc do
			res[ks[i]] = buffer.readi8(b, base + offs[i])
		end
	elseif op == 5 then
		for i = 1, fc do
			res[ks[i]] = buffer.readi16(b, base + offs[i])
		end
	elseif op == 6 then
		for i = 1, fc do
			res[ks[i]] = buffer.readi32(b, base + offs[i])
		end
	elseif op == 7 then
		for i = 1, fc do
			res[ks[i]] = buffer.readf32(b, base + offs[i])
		end
	elseif op == 8 then
		for i = 1, fc do
			res[ks[i]] = buffer.readf64(b, base + offs[i])
		end
	elseif op == 10 then
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			for i = 1, fc do
				res[ks[i]] = bufferExt.readvectorf32x3(b, base + offs[i]) :: any
			end
		elseif NATIVE_VEC3 then
			for i = 1, fc do
				local p = base + offs[i]
				res[ks[i]] = vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
			end
		else
			for i = 1, fc do
				local p = base + offs[i]
				res[ks[i]] = makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
			end
		end
	end
end

local function writeFixedTape(b: buffer, base: number, v: any, fc: number, fOps: { number }, fKeys: { string }, fOffs: { number }, fW: { any })
	for i = 1, fc do
		local op = fOps[i]
		local p = base + fOffs[i]
		local fv = v[fKeys[i]]
		if op == 1 then
			buffer.writeu8(b, p, fv)
		elseif op == 2 then
			buffer.writeu16(b, p, fv)
		elseif op == 3 then
			buffer.writeu32(b, p, fv)
		elseif op == 4 then
			buffer.writei8(b, p, fv)
		elseif op == 5 then
			buffer.writei16(b, p, fv)
		elseif op == 6 then
			buffer.writei32(b, p, fv)
		elseif op == 7 then
			buffer.writef32(b, p, fv)
		elseif op == 8 then
			buffer.writef64(b, p, fv)
		elseif op == 9 then
			buffer.writeu16(b, p, packF16(fv))
		elseif op == 10 then
			if HAS_VEC3_OPS and NATIVE_VEC3 then
				bufferExt.writevectorf32x3(b, p, fv)
			else
				buffer.writef32(b, p, fv.X)
				buffer.writef32(b, p + 4, fv.Y)
				buffer.writef32(b, p + 8, fv.Z)
			end
		else
			fW[i](b, p, fv)
		end
	end
end

local function writeFixedTapeChecked(b: buffer, base: number, v: any, fc: number, fOps: { number }, fKeys: { string }, fOffs: { number }, fWC: { any })
	for i = 1, fc do
		local op = fOps[i]
		local p = base + fOffs[i]
		local fv = v[fKeys[i]]
		if op == 1 then
			if type(fv) ~= "number" or bit32.band(fv, 0xFF) ~= fv then
				error(`Ion: expected u8 in [0, 255], got {tostring(fv)}`, 0)
			end
			buffer.writeu8(b, p, fv)
		elseif op == 2 then
			if type(fv) ~= "number" or bit32.band(fv, 0xFFFF) ~= fv then
				error(`Ion: expected u16 in [0, 65535], got {tostring(fv)}`, 0)
			end
			buffer.writeu16(b, p, fv)
		elseif op == 3 then
			if type(fv) ~= "number" or bit32.bor(fv, 0) ~= fv then
				error(`Ion: expected u32 in [0, 4294967295], got {tostring(fv)}`, 0)
			end
			buffer.writeu32(b, p, fv)
		elseif op == 4 then
			if type(fv) ~= "number" or bit32.band(fv + 128, 0xFF) ~= fv + 128 then
				error(`Ion: expected i8 in [-128, 127], got {tostring(fv)}`, 0)
			end
			buffer.writei8(b, p, fv)
		elseif op == 5 then
			if type(fv) ~= "number" or bit32.band(fv + 32768, 0xFFFF) ~= fv + 32768 then
				error(`Ion: expected i16 in [-32768, 32767], got {tostring(fv)}`, 0)
			end
			buffer.writei16(b, p, fv)
		elseif op == 6 then
			if type(fv) ~= "number" or bit32.bor(fv + 2147483648, 0) ~= fv + 2147483648 then
				error(`Ion: expected i32 in [-2147483648, 2147483647], got {tostring(fv)}`, 0)
			end
			buffer.writei32(b, p, fv)
		elseif op == 7 then
			if type(fv) ~= "number" or fv - fv ~= 0 or math.abs(fv) > F32_MAX then
				error(`Ion: expected finite f32, got {tostring(fv)}`, 0)
			end
			buffer.writef32(b, p, fv)
		elseif op == 8 then
			if type(fv) ~= "number" or fv - fv ~= 0 then
				error(`Ion: expected finite f64, got {tostring(fv)}`, 0)
			end
			buffer.writef64(b, p, fv)
		elseif op == 9 then
			if type(fv) ~= "number" or fv - fv ~= 0 or fv < -65504 or fv > 65504 then
				error(`Ion: expected finite f16, got {tostring(fv)}`, 0)
			end
			buffer.writeu16(b, p, packF16(fv))
		elseif op == 10 then
			if type(fv) == "vector" then
				local x, y, z = (fv :: any).x, (fv :: any).y, (fv :: any).z
				if (x - x) + (y - y) + (z - z) ~= 0 then
					error("Ion.vec3: non-finite component", 0)
				end
				if HAS_VEC3_OPS then
					bufferExt.writevectorf32x3(b, p, fv)
				else
					buffer.writef32(b, p, x)
					buffer.writef32(b, p + 4, y)
					buffer.writef32(b, p + 8, z)
				end
			else
				writeVec3Checked(b, p, fv)
			end
		else
			fWC[i](b, p, fv)
		end
	end
end

local function readFixedTape(b: buffer, base: number, res: any, fc: number, fOps: { number }, fKeys: { string }, fOffs: { number }, fR: { any })
	for i = 1, fc do
		local op = fOps[i]
		local p = base + fOffs[i]
		if op == 1 then
			res[fKeys[i]] = buffer.readu8(b, p)
		elseif op == 2 then
			res[fKeys[i]] = buffer.readu16(b, p)
		elseif op == 3 then
			res[fKeys[i]] = buffer.readu32(b, p)
		elseif op == 4 then
			res[fKeys[i]] = buffer.readi8(b, p)
		elseif op == 5 then
			res[fKeys[i]] = buffer.readi16(b, p)
		elseif op == 6 then
			res[fKeys[i]] = buffer.readi32(b, p)
		elseif op == 7 then
			res[fKeys[i]] = buffer.readf32(b, p)
		elseif op == 8 then
			res[fKeys[i]] = buffer.readf64(b, p)
		elseif op == 9 then
			res[fKeys[i]] = unpackF16(buffer.readu16(b, p))
		elseif op == 10 then
			if HAS_VEC3_OPS and NATIVE_VEC3 then
				res[fKeys[i]] = bufferExt.readvectorf32x3(b, p) :: any
			elseif NATIVE_VEC3 then
				res[fKeys[i]] = vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
			else
				res[fKeys[i]] = makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
			end
		else
			res[fKeys[i]] = fR[i](b, p)
		end
	end
end

local function readFixedTapeSafe(b: buffer, base: number, res: any, ctx: SafeCtx, fc: number, fOps: { number }, fKeys: { string }, fOffs: { number }, fRS: { any }): boolean
	for i = 1, fc do
		local op = fOps[i]
		local p = base + fOffs[i]
		if op == 1 then
			res[fKeys[i]] = buffer.readu8(b, p)
		elseif op == 2 then
			res[fKeys[i]] = buffer.readu16(b, p)
		elseif op == 3 then
			res[fKeys[i]] = buffer.readu32(b, p)
		elseif op == 4 then
			res[fKeys[i]] = buffer.readi8(b, p)
		elseif op == 5 then
			res[fKeys[i]] = buffer.readi16(b, p)
		elseif op == 6 then
			res[fKeys[i]] = buffer.readi32(b, p)
		elseif op == 7 then
			local n = buffer.readf32(b, p)
			if n - n ~= 0 then
				if ctx.noThrow then
					ctx.err = "Ion: non-finite f32 rejected"
					return false
				end
				error("Ion: non-finite f32 rejected", 0)
			end
			res[fKeys[i]] = n
		elseif op == 8 then
			local n = buffer.readf64(b, p)
			if n - n ~= 0 then
				if ctx.noThrow then
					ctx.err = "Ion: non-finite f64 rejected"
					return false
				end
				error("Ion: non-finite f64 rejected", 0)
			end
			res[fKeys[i]] = n
		elseif op == 9 then
			local bits = buffer.readu16(b, p)
			if bit32.extract(bits, 10, 5) == 31 then
				if ctx.noThrow then
					ctx.err = "Ion: non-finite f16 rejected"
					return false
				end
				error("Ion: non-finite f16 rejected", 0)
			end
			res[fKeys[i]] = unpackF16(bits)
		elseif op == 10 then
			if HAS_VEC3_OPS and NATIVE_VEC3 then
				local v = bufferExt.readvectorf32x3(b, p)
				if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
					if ctx.noThrow then
						ctx.err = "Ion.vec3: non-finite component rejected"
						return false
					end
					error("Ion.vec3: non-finite component rejected", 0)
				end
				res[fKeys[i]] = v :: any
			else
				local x, y, z = buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)
				if (x - x) + (y - y) + (z - z) ~= 0 then
					if ctx.noThrow then
						ctx.err = "Ion.vec3: non-finite component rejected"
						return false
					end
					error("Ion.vec3: non-finite component rejected", 0)
				end
				if NATIVE_VEC3 then
					res[fKeys[i]] = vector.create(x, y, z) :: any
				else
					res[fKeys[i]] = makeVec3(x, y, z)
				end
			end
		else
			local sv = fRS[i](b, p, ctx)
			if sv == nil then
				return false
			end
			res[fKeys[i]] = sv
		end
	end
	return true
end

-- Runtime-specialized bit-header hoisted struct codec.
function Codecs.struct(fields: { [string]: AnyCodec }): AnyCodec
	local plan: StructPlan = Plan.struct(fields)
	local headerBits = plan.headerBits
	local headerBytes = plan.headerBytes
	local useHdrReg = plan.useHdrReg
	local fixedPrefixBytes = plan.fixedPrefixBytes
	local fixedSize = plan.fixedSize
	local bitFields = plan.bitFields
	local fixedFields = plan.fixedFields
	local dynFields = plan.dynFields

	-- Pre-build hash-shape template for single-memcpy table.clone on decode!
	local template: { [string]: any } = {}
	for _, k in plan.keys do
		local c = fields[k]
		if c.kind ~= "opt" then
			template[k] = false
		end
	end
	table.freeze(template)

	local fc = #fixedFields
	local dc = #dynFields
	local bc = #bitFields

	-- Dense parallel fixed-field opcode tape (zero per-field closure calls on hot primitives!)
	local fOps = table.create(fc) :: { number }
	local fKeys = table.create(fc) :: { string }
	local fOffs = table.create(fc) :: { number }
	local fW = table.create(fc) :: { any }
	local fWC = table.create(fc) :: { any }
	local fR = table.create(fc) :: { any }
	local fRS = table.create(fc) :: { any }
	local allFixedBoundsOnly = true
	local maxChildDepth = 0
	local firstOp = if fc > 0 then (FIXED_OP[fixedFields[1].codec.kind] or 0) else 0
	local sameOp = if firstOp >= 1 and firstOp ~= 9 then firstOp else 0
	for i = 1, fc do
		local s = fixedFields[i]
		local op = FIXED_OP[s.codec.kind] or 0
		fOps[i] = op
		if op ~= sameOp then
			sameOp = 0
		end
		fKeys[i], fOffs[i] = s.key, s.byteOffset
		fW[i], fWC[i] = s.codec.writeAt, s.codec.writeCheckedAt
		fR[i], fRS[i] = s.codec.readAt, s.codec.readSafeAt
		local cd = if s.codec.kind == "struct" or s.codec.kind == "fixedArray" then ((s.codec :: any)._structDepth or 1) else 0
		if cd > maxChildDepth then
			maxChildDepth = cd
		end
		if not s.codec.boundsSafeOnly then
			allFixedBoundsOnly = false
		end
	end
	local structDepth = 1 + maxChildDepth
	if structDepth > 1 then
		allFixedBoundsOnly = false
	end

	local fixedTape = {
		template = template,
		fc = fc,
		sameOp = sameOp,
		allBoundsOnly = allFixedBoundsOnly,
		headerBytes = headerBytes,
		ops = fOps,
		keys = fKeys,
		offs = fOffs,
		w = fW,
		wc = fWC,
		r = fR,
		rs = fRS,
	}

	-- FAST PATH 1: Pure fixed-width struct with NO bit header (general homogeneous or fixed-tape fastcall paths)
	if headerBytes == 0 and dc == 0 and fc >= 1 then
		local fSize = fixedSize :: number
		local writeAt: (buffer, number, any) -> ()
		local writeCheckedAt: (buffer, number, any) -> ()
		local readAt: (buffer, number) -> any
		local readSafeAt: ((buffer, number, SafeCtx) -> any)?

		if sameOp > 0 then
			local op = sameOp
			writeAt = function(b: buffer, p: number, v: any)
				writeHomoFixed(op, b, p, v, fc, fKeys, fOffs)
			end
			writeCheckedAt = function(b: buffer, p: number, v: any)
				if type(v) ~= "table" then
					error("Ion.struct: expected table", 0)
				end
				writeFixedTapeChecked(b, p, v, fc, fOps, fKeys, fOffs, fWC)
			end
			readAt = function(b: buffer, p: number): any
				local res = table.clone(template)
				readHomoFixed(op, b, p, res, fc, fKeys, fOffs)
				return res
			end
			readSafeAt = if allFixedBoundsOnly
				then nil
				else function(b: buffer, p: number, ctx: SafeCtx): any
					local res = table.clone(template)
					if not readFixedTapeSafe(b, p, res, ctx, fc, fOps, fKeys, fOffs, fRS) then
						return nil
					end
					return res
				end
		else
			writeAt = function(b: buffer, p: number, v: any)
				writeFixedTape(b, p, v, fc, fOps, fKeys, fOffs, fW)
			end
			writeCheckedAt = function(b: buffer, p: number, v: any)
				if type(v) ~= "table" then
					error("Ion.struct: expected table", 0)
				end
				writeFixedTapeChecked(b, p, v, fc, fOps, fKeys, fOffs, fWC)
			end
			readAt = function(b: buffer, p: number): any
				local res = table.clone(template)
				readFixedTape(b, p, res, fc, fOps, fKeys, fOffs, fR)
				return res
			end
			readSafeAt = if allFixedBoundsOnly
				then nil
				elseif structDepth > 1 then function(b: buffer, p: number, ctx: SafeCtx): any
					local d = ctx.depth + 1
					if d > ctx.maxDepth then
						return sfailAt(ctx, "nesting depth exceeded")
					end
					ctx.depth = d
					local res = table.clone(template)
					local okT = readFixedTapeSafe(b, p, res, ctx, fc, fOps, fKeys, fOffs, fRS)
					ctx.depth -= 1
					if not okT then
						return nil
					end
					return res
				end
				else function(b: buffer, p: number, ctx: SafeCtx): any
					local res = table.clone(template)
					if not readFixedTapeSafe(b, p, res, ctx, fc, fOps, fKeys, fOffs, fRS) then
						return nil
					end
					return res
				end
		end

		local structNoThrow = true
		for i = 1, fc do
			if not fixedFields[i].codec.noThrowSafe then
				structNoThrow = false
				break
			end
		end
		return makeFixed("struct", plan.signature, fSize, writeAt, writeCheckedAt, readAt, readSafeAt, {
			_plan = plan,
			_fixedTape = fixedTape,
			_structDepth = structDepth,
			noThrowSafe = structNoThrow,
		})
	end

	-- GENERAL SPECIALIZED PATH: Bit-header hoisted + fixed-offset opcode tape + dynamic tail.

	-- Split header bit slots into fast bools vs other bit fields (opt_bool / enum / bits / range).
	local boolKeys, boolMasks = {} :: { string }, {} :: { number }
	local obKeys, obPos, obW, obWB, obWBC, obRB, obRBS = {} :: { string }, {} :: { number }, {} :: { number }, {} :: { any }, {} :: { any }, {} :: { any }, {} :: { any }
	local optBools: { any } = {}
	local nBools, nOB, nOptBools = 0, 0, 0
	if useHdrReg then
		for i = 1, bc do
			local s = bitFields[i]
			if s.kind == "bit" and s.codec.kind == "bool" then
				nBools += 1
				boolKeys[nBools], boolMasks[nBools] = s.key, s.bitMask
			elseif s.kind == "bit" then
				nOB += 1
				obKeys[nOB], obPos[nOB], obW[nOB] = s.key, s.bitPos, s.bitWidth
				obWB[nOB], obWBC[nOB] = s.codec.writeBits, s.codec.writeBitsChecked
				obRB[nOB], obRBS[nOB] = s.codec.readBits, s.codec.readBitsSafe
			elseif s.kind == "opt_bool" then
				nOptBools += 1
				optBools[nOptBools] = s
			end
		end
	end

	local tailUsedBits = headerBits % 8

	local function writeStruct(w: Writer, v: any, checked: boolean)
		if checked and type(v) ~= "table" then
			error("Ion.struct: expected table", 0)
		end
		local basePos = w.pos
		local b = ensure(w, fixedPrefixBytes)
		w.pos = basePos + fixedPrefixBytes

		local hdr = 0
		if headerBytes > 0 and not useHdrReg then
			buffer.fill(b, basePos, 0, headerBytes)
		end

		if useHdrReg then
			if checked then
				for i = 1, nBools do
					if checkBool(v[boolKeys[i]]) then
						hdr += boolMasks[i]
					end
				end
				for i = 1, nOptBools do
					local s = optBools[i]
					local bv = v[s.key]
					if bv ~= nil then
						hdr += s.bitMask + if checkBool(bv) then s.bitMask * 2 else 0
					end
				end
				for i = 1, nOB do
					hdr += bit32.lshift(obWBC[i](v[obKeys[i]]), obPos[i])
				end
			else
				for i = 1, nBools do
					if v[boolKeys[i]] then
						hdr += boolMasks[i]
					end
				end
				for i = 1, nOptBools do
					local s = optBools[i]
					local bv = v[s.key]
					if bv ~= nil then
						hdr += s.bitMask + if bv then s.bitMask * 2 else 0
					end
				end
				for i = 1, nOB do
					hdr += bit32.lshift(obWB[i](v[obKeys[i]]), obPos[i])
				end
			end
		elseif headerBytes > 0 then
			local bitBase = basePos * 8
			for i = 1, bc do
				local s = bitFields[i]
				if s.kind == "bit" then
					local bits = (if checked then s.codec.writeBitsChecked else s.codec.writeBits)(v[s.key])
					buffer.writebits(b, bitBase + s.bitPos, s.bitWidth, bits)
				elseif s.kind == "opt_bool" then
					local bv = v[s.key]
					if bv ~= nil then
						local bitVal = if checked then (if checkBool(bv) then 3 else 1) else (if bv then 3 else 1)
						buffer.writebits(b, bitBase + s.bitPos, 2, bitVal)
					end
				end
			end
		end

		-- Fixed-offset fields written directly at basePos + fOffs[i] via direct-fastcall tape
		if fc > 0 then
			if checked then
				writeFixedTapeChecked(b, basePos, v, fc, fOps, fKeys, fOffs, fWC)
			else
				writeFixedTape(b, basePos, v, fc, fOps, fKeys, fOffs, fW)
			end
		end

		-- Dynamic tail fields (may grow w.buf, so write header AFTER or update w.buf!)
		if dc > 0 then
			for i = 1, dc do
				local s = dynFields[i]
				local fv = v[s.key]
				if s.kind == "opt" then
					if fv ~= nil then
						if useHdrReg then
							hdr += s.bitMask
						else
							buffer.writebits(w.buf, basePos * 8 + s.bitPos, 1, 1)
						end
						local inner: any = s.inner
						local isz: number? = inner.fixedSize
						local wAt: ((buffer, number, any) -> ())? = inner.writeAt
						if not checked and isz ~= nil and wAt ~= nil then
							local p = w.pos
							local wb = if p + isz <= w.cap then w.buf else ensure(w, isz)
							wAt(wb, p, fv)
							w.pos = p + isz
						elseif checked then
							inner.writeChecked(w, fv)
						else
							inner.write(w, fv)
						end
					end
				elseif s.kind == "tagged" then
					local c = s.codec
					if checked and type(fv) ~= "table" then
						error(`Ion.struct: tagged field "{s.key}" expected table`, 0)
					end
					local idx = c.tagToIdx[fv[c.tagKey]]
					if idx == nil then
						error(`Ion.struct: unknown tagged variant for "{s.key}"`, 0)
					end
					if s.bitWidth > 0 then
						if useHdrReg then
							hdr += bit32.lshift(idx, s.bitPos)
						else
							buffer.writebits(w.buf, basePos * 8 + s.bitPos, s.bitWidth, idx)
						end
					end
					local subC = c.idxToCodec[idx + 1]
					if checked then
						subC.writeChecked(w, fv)
					else
						subC.write(w, fv)
					end
				else
					local dcCodec = s.codec
					if not checked and dcCodec.kind == "str" then
						local sv = fv :: string
						local sn = #sv
						local pref = dcCodec.prefix
						local p = w.pos
						local pBytes = if pref == "u8" then 1 elseif pref == "u16" then 2 else 8
						local need = pBytes + sn
						local wb = if p + need <= w.cap then w.buf else ensure(w, need)
						if pref == "u8" then
							buffer.writeu8(wb, p, sn)
							p += 1
						elseif pref == "u16" then
							buffer.writeu16(wb, p, sn)
							p += 2
						else
							p = writeVarUint(wb, p, sn)
						end
						if sn > 0 then
							buffer.writestring(wb, p, sv, sn)
							p += sn
						end
						w.pos = p
					elseif checked then
						dcCodec.writeChecked(w, fv)
					else
						dcCodec.write(w, fv)
					end
				end
			end
		end

		if useHdrReg then
			writeHdrReg(w.buf, basePos, headerBytes, hdr)
		end
	end

	local function readStruct(b: buffer, pos: number, ctx: SafeCtx?, dst: any?): (any, number)
		local safe = ctx ~= nil
		if safe then
			local c = ctx :: SafeCtx
			if pos + fixedPrefixBytes > c.len then
				return sfail(c, "buffer truncated")
			end
			local d = c.depth + 1
			if d > c.maxDepth then
				return sfail(c, "nesting depth exceeded")
			end
			c.depth = d
		end
		local hdr = if useHdrReg then readHdrReg(b, pos, headerBytes) else 0
		if safe and headerBytes > 0 and tailUsedBits ~= 0 then
			local c = ctx :: SafeCtx
			if useHdrReg then
				if headerBits < 32 and bit32.rshift(hdr, headerBits) ~= 0 then
					c.depth -= 1
					return sfail(c, "non-zero padding bits")
				end
			else
				if bit32.rshift(buffer.readu8(b, pos + headerBytes - 1), tailUsedBits) ~= 0 then
					c.depth -= 1
					return sfail(c, "non-zero padding bits")
				end
			end
		end

		local res = if dst ~= nil then dst else table.clone(template)
		if useHdrReg then
			for i = 1, nBools do
				res[boolKeys[i]] = bit32.btest(hdr, boolMasks[i])
			end
			for i = 1, nOptBools do
				local s = optBools[i]
				local presM, valM = s.bitMask, s.bitMask * 2
				if bit32.btest(hdr, presM) then
					res[s.key] = bit32.btest(hdr, valM)
				elseif safe and bit32.btest(hdr, valM) then
					(ctx :: SafeCtx).depth -= 1
					return sfail(ctx :: SafeCtx, "Ion.struct: non-canonical opt(bool)")
				elseif dst ~= nil then
					res[s.key] = nil
				end
			end
			if safe then
				for i = 1, nOB do
					local ov = obRBS[i](bit32.extract(hdr, obPos[i], obW[i]), ctx)
					if ov == nil then
						(ctx :: SafeCtx).depth -= 1
						return nil, -1
					end
					res[obKeys[i]] = ov
				end
			else
				for i = 1, nOB do
					res[obKeys[i]] = obRB[i](bit32.extract(hdr, obPos[i], obW[i]))
				end
			end
		elseif headerBytes > 0 then
			local bitBase = pos * 8
			for i = 1, bc do
				local s = bitFields[i]
				if s.kind == "bit" then
					local bits = buffer.readbits(b, bitBase + s.bitPos, s.bitWidth)
					if safe then
						local ov = s.codec.readBitsSafe(bits, ctx)
						if ov == nil then
							(ctx :: SafeCtx).depth -= 1
							return nil, -1
						end
						res[s.key] = ov
					else
						res[s.key] = s.codec.readBits(bits)
					end
				elseif s.kind == "opt_bool" then
					local pres = buffer.readbits(b, bitBase + s.bitPos, 1)
					local vbit = buffer.readbits(b, bitBase + s.bitPos + 1, 1)
					if pres == 1 then
						res[s.key] = vbit == 1
					elseif safe and vbit == 1 then
						(ctx :: SafeCtx).depth -= 1
						return sfail(ctx :: SafeCtx, "Ion.struct: non-canonical opt(bool)")
					elseif dst ~= nil then
						res[s.key] = nil
					end
				end
			end
		end

		if fc > 0 then
			if safe and not allFixedBoundsOnly then
				if not readFixedTapeSafe(b, pos, res, ctx :: SafeCtx, fc, fOps, fKeys, fOffs, fRS) then
					(ctx :: SafeCtx).depth -= 1
					return nil, -1
				end
			else
				readFixedTape(b, pos, res, fc, fOps, fKeys, fOffs, fR)
			end
		end

		local cur = pos + fixedPrefixBytes
		if dc > 0 then
			local bitBase = pos * 8
			for i = 1, dc do
				local s = dynFields[i]
				if s.kind == "opt" then
					local present = if useHdrReg then bit32.btest(hdr, s.bitMask) else buffer.readbits(b, bitBase + s.bitPos, 1) == 1
					if present then
						local inner: any = s.inner
						local isz: number? = inner.fixedSize
						local rAt: ((buffer, number) -> any)? = inner.readAt
						if not safe and isz ~= nil and rAt ~= nil then
							res[s.key] = rAt(b, cur)
							cur += isz
						elseif safe then
							res[s.key], cur = inner.readSafe(b, cur, ctx)
							if cur < 0 then
								(ctx :: SafeCtx).depth -= 1
								return nil, -1
							end
						else
							res[s.key], cur = inner.read(b, cur)
						end
					elseif dst ~= nil then
						res[s.key] = nil
					end
				elseif s.kind == "tagged" then
					local c = s.codec
					local disc = if s.bitWidth == 0 then 0 elseif useHdrReg then bit32.extract(hdr, s.bitPos, s.bitWidth) else buffer.readbits(b, bitBase + s.bitPos, s.bitWidth)
					local subC = c.idxToCodec[disc + 1]
					if safe and subC == nil then
						(ctx :: SafeCtx).depth -= 1
						return sfail(ctx :: SafeCtx, `Ion.struct: tagged discriminant {disc} out of range`)
					end
					local subVal: any
					if safe then
						subVal, cur = subC.readSafe(b, cur, ctx)
						if cur < 0 then
							(ctx :: SafeCtx).depth -= 1
							return nil, -1
						end
					else
						subVal, cur = subC.read(b, cur)
					end
					subVal[c.tagKey] = c.idxToTag[disc + 1]
					res[s.key] = subVal
				else
					local dcCodec = s.codec
					if not safe and dcCodec.kind == "str" then
						local pref = dcCodec.prefix
						local sn: number
						if pref == "u8" then
							sn = buffer.readu8(b, cur)
							cur += 1
						elseif pref == "u16" then
							sn = buffer.readu16(b, cur)
							cur += 2
						else
							sn, cur = readVarUint(b, cur)
						end
						res[s.key] = if sn == 0 then "" else buffer.readstring(b, cur, sn)
						cur += sn
					elseif safe then
						res[s.key], cur = dcCodec.readSafe(b, cur, ctx)
						if cur < 0 then
							(ctx :: SafeCtx).depth -= 1
							return nil, -1
						end
					else
						res[s.key], cur = dcCodec.read(b, cur)
					end
				end
			end
		end

		if safe then
			(ctx :: SafeCtx).depth -= 1
		end
		return res, cur
	end

	local writeAtOpt: ((buffer, number, any) -> ())? = nil
	local writeChkAtOpt: ((buffer, number, any) -> ())? = nil
	local readAtOpt: ((buffer, number) -> any)? = nil
	local readSafeAtOpt: ((buffer, number, SafeCtx) -> any)? = nil

	local generalNoThrow = true
	for i = 1, fc do
		if not fixedFields[i].codec.noThrowSafe then
			generalNoThrow = false
			break
		end
	end
	if generalNoThrow then
		for i = 1, dc do
			local s = dynFields[i]
			local sub = if s.kind == "opt" then s.inner else s.codec
			if not sub.noThrowSafe then
				generalNoThrow = false
				break
			end
		end
	end

	if fixedSize ~= nil then
		local fSz = fixedSize
		writeAtOpt = function(b, p, v)
			local hdr = 0
			if useHdrReg then
				for i = 1, nBools do
					if v[boolKeys[i]] then
						hdr += boolMasks[i]
					end
				end
				for i = 1, nOptBools do
					local s = optBools[i]
					local bv = v[s.key]
					if bv ~= nil then
						hdr += s.bitMask + if bv then s.bitMask * 2 else 0
					end
				end
				for i = 1, nOB do
					hdr += bit32.lshift(obWB[i](v[obKeys[i]]), obPos[i])
				end
				writeHdrReg(b, p, headerBytes, hdr)
			elseif headerBytes > 0 then
				buffer.fill(b, p, 0, headerBytes)
				local bitBase = p * 8
				for i = 1, bc do
					local s = bitFields[i]
					if s.kind == "bit" then
						buffer.writebits(b, bitBase + s.bitPos, s.bitWidth, s.codec.writeBits(v[s.key]))
					elseif s.kind == "opt_bool" then
						local bv = v[s.key]
						if bv ~= nil then
							buffer.writebits(b, bitBase + s.bitPos, 2, if bv then 3 else 1)
						end
					end
				end
			end
			if fc > 0 then
				writeFixedTape(b, p, v, fc, fOps, fKeys, fOffs, fW)
			end
		end
		writeChkAtOpt = function(b, p, v)
			if type(v) ~= "table" then
				error("Ion.struct: expected table", 0)
			end
			local hdr = 0
			if useHdrReg then
				for i = 1, nBools do
					local bv = v[boolKeys[i]]
					if type(bv) ~= "boolean" then
						error(`Ion: expected boolean, got {typeof(bv)}`, 0)
					end
					if bv then
						hdr += boolMasks[i]
					end
				end
				for i = 1, nOptBools do
					local s = optBools[i]
					local bv = v[s.key]
					if bv ~= nil then
						if type(bv) ~= "boolean" then
							error(`Ion: expected boolean, got {typeof(bv)}`, 0)
						end
						hdr += s.bitMask + if bv then s.bitMask * 2 else 0
					end
				end
				for i = 1, nOB do
					hdr += bit32.lshift(obWBC[i](v[obKeys[i]]), obPos[i])
				end
				writeHdrReg(b, p, headerBytes, hdr)
			elseif headerBytes > 0 then
				buffer.fill(b, p, 0, headerBytes)
				local bitBase = p * 8
				for i = 1, bc do
					local s = bitFields[i]
					if s.kind == "bit" then
						buffer.writebits(b, bitBase + s.bitPos, s.bitWidth, s.codec.writeBitsChecked(v[s.key]))
					elseif s.kind == "opt_bool" then
						local bv = v[s.key]
						if bv ~= nil then
							buffer.writebits(b, bitBase + s.bitPos, 2, if checkBool(bv) then 3 else 1)
						end
					end
				end
			end
			if fc > 0 then
				writeFixedTapeChecked(b, p, v, fc, fOps, fKeys, fOffs, fWC)
			end
		end
		readAtOpt = function(b, p)
			local res, _ = readStruct(b, p, nil)
			return res
		end
		readSafeAtOpt = function(b, p, ctx)
			local res, _ = readStruct(b, p, ctx)
			return res
		end
		return table.freeze({
			kind = "struct",
			signature = plan.signature,
			fixedSize = fSz,
			minBits = fSz * 8,
			boundsSafeOnly = false,
			noThrowSafe = generalNoThrow,
			_plan = plan,
			writeAt = writeAtOpt,
			writeCheckedAt = writeChkAtOpt,
			readAt = readAtOpt,
			readSafeAt = readSafeAtOpt,
			_template = template,
			readInto = function(b: buffer, p: number, dst: any, ctx: SafeCtx?): number
				local _, nextP = readStruct(b, p, ctx, dst)
				return nextP
			end,
			write = function(w: Writer, v: any)
				local b = ensure(w, fSz);
				(writeAtOpt :: any)(b, w.pos, v)
				w.pos += fSz
			end,
			writeChecked = function(w: Writer, v: any)
				local b = ensure(w, fSz);
				(writeChkAtOpt :: any)(b, w.pos, v)
				w.pos += fSz
			end,
			read = function(b: buffer, p: number): (any, number)
				return readStruct(b, p, nil)
			end,
			readSafe = function(b: buffer, p: number, ctx: SafeCtx): (any, number)
				return readStruct(b, p, ctx)
			end,
		}) :: AnyCodec
	end

	return table.freeze({
		kind = "struct",
		signature = plan.signature,
		fixedSize = nil,
		minBits = fixedPrefixBytes * 8,
		noThrowSafe = generalNoThrow,
		_plan = plan,
		_template = template,
		readInto = function(b: buffer, p: number, dst: any, ctx: SafeCtx?): number
			local _, nextP = readStruct(b, p, ctx, dst)
			return nextP
		end,
		write = function(w: Writer, v: any)
			writeStruct(w, v, false)
		end,
		writeChecked = function(w: Writer, v: any)
			writeStruct(w, v, true)
		end,
		read = function(b: buffer, p: number): (any, number)
			return readStruct(b, p, nil)
		end,
		readSafe = function(b: buffer, p: number, ctx: SafeCtx): (any, number)
			return readStruct(b, p, ctx)
		end,
	}) :: AnyCodec
end

-- Bit-packed boolean array helper (8 booleans per byte!).
local function writeBoolsPacked(b: buffer, pos: number, arr: { boolean }, n: number, checked: boolean): number
	local fullBytes = n // 8
	local i = 1
	if checked then
		for _ = 1, fullBytes do
			local v0, v1, v2, v3, v4, v5, v6, v7 = arr[i], arr[i + 1], arr[i + 2], arr[i + 3], arr[i + 4], arr[i + 5], arr[i + 6], arr[i + 7]
			if type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then
				error("Ion: expected boolean", 0)
			end
			buffer.writeu8(b, pos, (if v0 then 1 else 0) + (if v1 then 2 else 0) + (if v2 then 4 else 0) + (if v3 then 8 else 0) + (if v4 then 16 else 0) + (if v5 then 32 else 0) + (if v6 then 64 else 0) + (if v7 then 128 else 0))
			pos += 1
			i += 8
		end
		local rem = n - (i - 1)
		if rem > 0 then
			local byte, bit = 0, 1
			for j = i, n do
				local bv = arr[j]
				if type(bv) ~= "boolean" then
					error("Ion: expected boolean", 0)
				end
				if bv then
					byte += bit
				end
				bit *= 2
			end
			buffer.writeu8(b, pos, byte)
			pos += 1
		end
	else
		for _ = 1, fullBytes do
			local v0, v1, v2, v3, v4, v5, v6, v7 = arr[i], arr[i + 1], arr[i + 2], arr[i + 3], arr[i + 4], arr[i + 5], arr[i + 6], arr[i + 7]
			buffer.writeu8(b, pos, (if v0 then 1 else 0) + (if v1 then 2 else 0) + (if v2 then 4 else 0) + (if v3 then 8 else 0) + (if v4 then 16 else 0) + (if v5 then 32 else 0) + (if v6 then 64 else 0) + (if v7 then 128 else 0))
			pos += 1
			i += 8
		end
		local rem = n - (i - 1)
		if rem > 0 then
			local byte, bit = 0, 1
			for j = i, n do
				if arr[j] then
					byte += bit
				end
				bit *= 2
			end
			buffer.writeu8(b, pos, byte)
			pos += 1
		end
	end
	return pos
end

local function readBoolsPacked(b: buffer, pos: number, n: number, safe: boolean): ({ boolean }, number)
	local out = table.create(n) :: { boolean }
	local fullBytes = n // 8
	local i = 1
	for _ = 1, fullBytes do
		local byte = buffer.readu8(b, pos)
		pos += 1
		out[i] = bit32.btest(byte, 1)
		out[i + 1] = bit32.btest(byte, 2)
		out[i + 2] = bit32.btest(byte, 4)
		out[i + 3] = bit32.btest(byte, 8)
		out[i + 4] = bit32.btest(byte, 16)
		out[i + 5] = bit32.btest(byte, 32)
		out[i + 6] = bit32.btest(byte, 64)
		out[i + 7] = bit32.btest(byte, 128)
		i += 8
	end
	local rem = n - (i - 1)
	if rem > 0 then
		local byte = buffer.readu8(b, pos)
		pos += 1
		if safe and bit32.rshift(byte, rem) ~= 0 then
			return nil :: any, -1
		end
		local bit = 1
		for j = i, n do
			out[j] = bit32.btest(byte, bit)
			bit *= 2
		end
	end
	return out, pos
end

Codecs._writeBoolsPacked = writeBoolsPacked
Codecs._readBoolsPacked = function(b: buffer, pos: number, n: number, safe: boolean): ({ boolean }, number)
	local out, np = readBoolsPacked(b, pos, n, safe)
	if np < 0 then
		error("non-zero padding bits", 0)
	end
	return out, np
end

-- Array codec: auto-inferred prefix width from maxCount + auto 8-bools/byte packing for array(bool)!
function Codecs.array(elem: AnyCodec, maxCount: number?): AnyCodec
	assertWireCodec(elem, "Ion.array")
	local prefix, maxN = Plan.prefixForMax(maxCount)
	local sig = `array({prefix}:{maxN}:{elem.signature})`

	-- SPECIALIZATION 1: Auto bit-packed boolean array (8x smaller & faster!)
	if elem.kind == "bool" then
		return table.freeze({
			kind = "array",
			signature = sig,
			fixedSize = nil,
			minBits = 8,
			noThrowSafe = true,
			elem = elem,
			prefix = prefix,
			maxCount = maxN,
			write = function(w: Writer, v: any)
				local arr = v :: { boolean }
				local n = #arr
				writePrefix(w, prefix, n)
				local byteLen = math.ceil(n / 8)
				local b = ensure(w, byteLen)
				w.pos = writeBoolsPacked(b, w.pos, arr, n, false)
			end,
			writeChecked = function(w: Writer, v: any)
				if type(v) ~= "table" then
					error("Ion.array: expected table", 0)
				end
				local arr = v :: { boolean }
				local n = #arr
				if n > maxN then
					error(`Ion.array: length {n} > {maxN}`, 0)
				end
				writePrefix(w, prefix, n)
				local byteLen = math.ceil(n / 8)
				local b = ensure(w, byteLen)
				w.pos = writeBoolsPacked(b, w.pos, arr, n, true)
			end,
			read = function(b: buffer, pos: number): ({ boolean }, number)
				local n, p = readPrefix(b, pos, prefix)
				return readBoolsPacked(b, p, n, false)
			end,
			readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ boolean }, number)
				local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
				if p < 0 then
					return nil :: any, -1
				end
				if not checkItemsS(ctx, n, ctx.len - p, 1) then
					return nil :: any, -1
				end
				local byteLen = math.ceil(n / 8)
				if p + byteLen > ctx.len then
					return sfail(ctx, "buffer truncated")
				end
				local out, np = readBoolsPacked(b, p, n, true)
				if np < 0 then
					return sfail(ctx, "non-zero padding bits")
				end
				return out, np
			end,
		}) :: AnyCodec
	end

	-- SPECIALIZATION 2: Native vec3 array (zero per-element closure calls, hoisted NATIVE_VEC3 fastcall, fused prefix ensure!)
	if elem.kind == "vec3" then
		local prefBytes = if prefix == "u8" then 1 elseif prefix == "u16" then 2 else 8
		return table.freeze({
			kind = "array",
			signature = sig,
			fixedSize = nil,
			minBits = 8,
			noThrowSafe = true,
			elem = elem,
			prefix = prefix,
			maxCount = maxN,
			write = function(w: Writer, v: any)
				local arr = v :: { any }
				local n = #arr
				local p = w.pos
				local need = prefBytes + n * 12
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				if prefix == "u8" then
					buffer.writeu8(b, p, n)
					p += 1
				elseif prefix == "u16" then
					buffer.writeu16(b, p, n)
					p += 2
				else
					p = writeVarUint(b, p, n)
				end
				if HAS_VEC3_OPS and NATIVE_VEC3 then
					for i = 1, n do
						bufferExt.writevectorf32x3(b, p, arr[i])
						p += 12
					end
				else
					for i = 1, n do
						local vec = arr[i]
						buffer.writef32(b, p, vec.X)
						buffer.writef32(b, p + 4, vec.Y)
						buffer.writef32(b, p + 8, vec.Z)
						p += 12
					end
				end
				w.pos = p
			end,
			writeChecked = function(w: Writer, v: any)
				if type(v) ~= "table" then
					error("Ion.array: expected table", 0)
				end
				local arr = v :: { any }
				local n = #arr
				if n > maxN then
					error(`Ion.array: length {n} > {maxN}`, 0)
				end
				local p = w.pos
				local need = prefBytes + n * 12
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				if prefix == "u8" then
					buffer.writeu8(b, p, n)
					p += 1
				elseif prefix == "u16" then
					buffer.writeu16(b, p, n)
					p += 2
				else
					p = writeVarUint(b, p, n)
				end
				if HAS_VEC3_OPS and NATIVE_VEC3 then
					for i = 1, n do
						local vec = arr[i]
						if type(vec) ~= "vector" then
							error(`Ion.vec3: expected Vector3, got {typeof(vec)}`, 0)
						end
						if (vec.x - vec.x) + (vec.y - vec.y) + (vec.z - vec.z) ~= 0 then
							error("Ion.vec3: non-finite component", 0)
						end
						bufferExt.writevectorf32x3(b, p, vec)
						p += 12
					end
				elseif NATIVE_VEC3 then
					for i = 1, n do
						local vec = arr[i]
						if type(vec) ~= "vector" then
							error(`Ion.vec3: expected Vector3, got {typeof(vec)}`, 0)
						end
						local x, y, z = vec.x, vec.y, vec.z
						if (x - x) + (y - y) + (z - z) ~= 0 then
							error("Ion.vec3: non-finite component", 0)
						end
						buffer.writef32(b, p, x)
						buffer.writef32(b, p + 4, y)
						buffer.writef32(b, p + 8, z)
						p += 12
					end
				else
					for i = 1, n do
						writeVec3Checked(b, p, arr[i])
						p += 12
					end
				end
				w.pos = p
			end,
			read = function(b: buffer, pos: number): ({ any }, number)
				local n, p = readPrefix(b, pos, prefix)
				local out = table.create(n)
				if HAS_VEC3_OPS and NATIVE_VEC3 then
					for i = 1, n do
						out[i] = bufferExt.readvectorf32x3(b, p) :: any
						p += 12
					end
				elseif NATIVE_VEC3 then
					for i = 1, n do
						out[i] = vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
						p += 12
					end
				else
					for i = 1, n do
						out[i] = makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
						p += 12
					end
				end
				return out, p
			end,
			readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ any }, number)
				local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
				if p < 0 then
					return nil :: any, -1
				end
				if not checkItemsS(ctx, n, ctx.len - p, 96) then
					return nil :: any, -1
				end
				if p + n * 12 > ctx.len then
					return sfail(ctx, "buffer truncated")
				end
				local out = table.create(n)
				if HAS_VEC3_OPS and NATIVE_VEC3 then
					for i = 1, n do
						local v = bufferExt.readvectorf32x3(b, p)
						if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
							return sfail(ctx, "non-finite vec3")
						end
						out[i] = v :: any
						p += 12
					end
				elseif NATIVE_VEC3 then
					for i = 1, n do
						local x = buffer.readf32(b, p)
						local y = buffer.readf32(b, p + 4)
						local z = buffer.readf32(b, p + 8)
						if (x - x) + (y - y) + (z - z) ~= 0 then
							return sfail(ctx, "non-finite vec3")
						end
						out[i] = vector.create(x, y, z) :: any
						p += 12
					end
				else
					for i = 1, n do
						local x = buffer.readf32(b, p)
						local y = buffer.readf32(b, p + 4)
						local z = buffer.readf32(b, p + 8)
						if (x - x) + (y - y) + (z - z) ~= 0 then
							return sfail(ctx, "non-finite vec3")
						end
						out[i] = makeVec3(x, y, z)
						p += 12
					end
				end
				return out, p
			end,
		}) :: AnyCodec
	end

	-- SPECIALIZATION 3: String array (register-resident cursor loop, zero per-string ensure calls!)
	if elem.kind == "str" then
		local sPrefix = (elem.prefix or "u16") :: PrefixKind
		local sMax = elem.maxCount or 65535
		local sPrefBytes = if sPrefix == "u8" then 1 elseif sPrefix == "u16" then 2 else 8
		return table.freeze({
			kind = "array",
			signature = sig,
			fixedSize = nil,
			minBits = 8,
			noThrowSafe = true,
			elem = elem,
			prefix = prefix,
			maxCount = maxN,
			write = function(w: Writer, v: any)
				local arr = v :: { string }
				local n = #arr
				writePrefix(w, prefix, n)
				local b = w.buf
				local cap = w.cap
				local p = w.pos
				for i = 1, n do
					local s = arr[i]
					local sn = #s
					local need = sn + sPrefBytes
					if p + need > cap then
						w.pos = p
						b = ensure(w, need)
						cap = w.cap
					end
					if sPrefix == "u8" then
						buffer.writeu8(b, p, sn)
						p += 1
					elseif sPrefix == "u16" then
						buffer.writeu16(b, p, sn)
						p += 2
					else
						p = writeVarUint(b, p, sn)
					end
					if sn > 0 then
						buffer.writestring(b, p, s, sn)
						p += sn
					end
				end
				w.pos = p
			end,
			writeChecked = function(w: Writer, v: any)
				if type(v) ~= "table" then
					error("Ion.array: expected table", 0)
				end
				local arr = v :: { string }
				local n = #arr
				if n > maxN then
					error(`Ion.array: length {n} > {maxN}`, 0)
				end
				writePrefix(w, prefix, n)
				local b = w.buf
				local cap = w.cap
				local p = w.pos
				for i = 1, n do
					local s = arr[i]
					if type(s) ~= "string" then
						error("Ion.str: expected string", 0)
					end
					local sn = #s
					if sn > sMax then
						error(`Ion.str: length {sn} > {sMax}`, 0)
					end
					local need = sn + sPrefBytes
					if p + need > cap then
						w.pos = p
						b = ensure(w, need)
						cap = w.cap
					end
					if sPrefix == "u8" then
						buffer.writeu8(b, p, sn)
						p += 1
					elseif sPrefix == "u16" then
						buffer.writeu16(b, p, sn)
						p += 2
					else
						p = writeVarUint(b, p, sn)
					end
					if sn > 0 then
						buffer.writestring(b, p, s, sn)
						p += sn
					end
				end
				w.pos = p
			end,
			read = function(b: buffer, pos: number): ({ string }, number)
				local n, p = readPrefix(b, pos, prefix)
				local out = table.create(n) :: { string }
				for i = 1, n do
					local sn: number
					if sPrefix == "u8" then
						sn = buffer.readu8(b, p)
						p += 1
					elseif sPrefix == "u16" then
						sn = buffer.readu16(b, p)
						p += 2
					else
						sn, p = readVarUint(b, p)
					end
					out[i] = if sn == 0 then "" else buffer.readstring(b, p, sn)
					p += sn
				end
				return out, p
			end,
			readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ string }, number)
				local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
				if p < 0 then
					return nil :: any, -1
				end
				local len = ctx.len
				local maxStr = if sMax < ctx.maxStringBytes then sMax else ctx.maxStringBytes
				if not checkItemsS(ctx, n, len - p, 8) then
					return nil :: any, -1
				end
				local out = table.create(n) :: { string }
				for i = 1, n do
					local sn: number
					if sPrefix == "u8" then
						if p + 1 > len then
							return sfail(ctx, "buffer truncated")
						end
						sn = buffer.readu8(b, p)
						p += 1
					elseif sPrefix == "u16" then
						if p + 2 > len then
							return sfail(ctx, "buffer truncated")
						end
						sn = buffer.readu16(b, p)
						p += 2
					else
						sn, p = readVarUintSafeS(b, p, len)
						if p < 0 then
							return sfail(ctx, "truncated varint")
						end
					end
					if sn > maxStr or p + sn > len then
						return sfail(ctx, "buffer truncated")
					end
					out[i] = if sn == 0 then "" else buffer.readstring(b, p, sn)
					p += sn
				end
				return out, p
			end,
		}) :: AnyCodec
	end

	-- SPECIALIZATION 3.5: Primitive numeric arrays (direct buffer.* fastcalls, single fused ensure!)
	local numOp = FIXED_OP[elem.kind]
	if numOp ~= nil and numOp >= 1 and numOp <= 8 then
		local eSize = elem.fixedSize :: number
		local prefBytes = if prefix == "u8" then 1 elseif prefix == "u16" then 2 else 8
		return table.freeze({
			kind = "array",
			signature = sig,
			fixedSize = nil,
			minBits = 8,
			noThrowSafe = true,
			elem = elem,
			prefix = prefix,
			maxCount = maxN,
			write = function(w: Writer, v: any)
				local arr = v :: { number }
				local n = #arr
				local p = w.pos
				local need = prefBytes + n * eSize
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				if prefix == "u8" then
					buffer.writeu8(b, p, n)
					p += 1
				elseif prefix == "u16" then
					buffer.writeu16(b, p, n)
					p += 2
				else
					p = writeVarUint(b, p, n)
				end
				if numOp == 1 then
					for i = 1, n do
						buffer.writeu8(b, p, arr[i])
						p += 1
					end
				elseif numOp == 2 then
					for i = 1, n do
						buffer.writeu16(b, p, arr[i])
						p += 2
					end
				elseif numOp == 3 then
					for i = 1, n do
						buffer.writeu32(b, p, arr[i])
						p += 4
					end
				elseif numOp == 4 then
					for i = 1, n do
						buffer.writei8(b, p, arr[i])
						p += 1
					end
				elseif numOp == 5 then
					for i = 1, n do
						buffer.writei16(b, p, arr[i])
						p += 2
					end
				elseif numOp == 6 then
					for i = 1, n do
						buffer.writei32(b, p, arr[i])
						p += 4
					end
				elseif numOp == 7 then
					for i = 1, n do
						buffer.writef32(b, p, arr[i])
						p += 4
					end
				else
					for i = 1, n do
						buffer.writef64(b, p, arr[i])
						p += 8
					end
				end
				w.pos = p
			end,
			writeChecked = function(w: Writer, v: any)
				if type(v) ~= "table" then
					error("Ion.array: expected table", 0)
				end
				local arr = v :: { any }
				local n = #arr
				if n > maxN then
					error(`Ion.array: length {n} > {maxN}`, 0)
				end
				local p = w.pos
				local need = prefBytes + n * eSize
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				if prefix == "u8" then
					buffer.writeu8(b, p, n)
					p += 1
				elseif prefix == "u16" then
					buffer.writeu16(b, p, n)
					p += 2
				else
					p = writeVarUint(b, p, n)
				end
				if numOp == 1 then
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or bit32.band(x, 0xFF) ~= x then
							error("Ion: invalid u8", 0)
						end
						buffer.writeu8(b, p, x)
						p += 1
					end
				elseif numOp == 2 then
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or bit32.band(x, 0xFFFF) ~= x then
							error("Ion: invalid u16", 0)
						end
						buffer.writeu16(b, p, x)
						p += 2
					end
				elseif numOp == 3 then
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or bit32.bor(x, 0) ~= x then
							error("Ion: invalid u32", 0)
						end
						buffer.writeu32(b, p, x)
						p += 4
					end
				elseif numOp == 4 then
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or bit32.band(x + 128, 0xFF) ~= x + 128 then
							error("Ion: invalid i8", 0)
						end
						buffer.writei8(b, p, x)
						p += 1
					end
				elseif numOp == 5 then
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or bit32.band(x + 32768, 0xFFFF) ~= x + 32768 then
							error("Ion: invalid i16", 0)
						end
						buffer.writei16(b, p, x)
						p += 2
					end
				elseif numOp == 6 then
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or bit32.bor(x + 2147483648, 0) ~= x + 2147483648 then
							error("Ion: invalid i32", 0)
						end
						buffer.writei32(b, p, x)
						p += 4
					end
				elseif numOp == 7 then
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or x - x ~= 0 or math.abs(x) > F32_MAX then
							error("Ion: invalid f32", 0)
						end
						buffer.writef32(b, p, x)
						p += 4
					end
				else
					for i = 1, n do
						local x = arr[i]
						if type(x) ~= "number" or x - x ~= 0 then
							error("Ion: invalid f64", 0)
						end
						buffer.writef64(b, p, x)
						p += 8
					end
				end
				w.pos = p
			end,
			read = function(b: buffer, pos: number): ({ number }, number)
				local n, p = readPrefix(b, pos, prefix)
				local out = table.create(n) :: { number }
				if numOp == 1 then
					for i = 1, n do
						out[i] = buffer.readu8(b, p)
						p += 1
					end
				elseif numOp == 2 then
					for i = 1, n do
						out[i] = buffer.readu16(b, p)
						p += 2
					end
				elseif numOp == 3 then
					for i = 1, n do
						out[i] = buffer.readu32(b, p)
						p += 4
					end
				elseif numOp == 4 then
					for i = 1, n do
						out[i] = buffer.readi8(b, p)
						p += 1
					end
				elseif numOp == 5 then
					for i = 1, n do
						out[i] = buffer.readi16(b, p)
						p += 2
					end
				elseif numOp == 6 then
					for i = 1, n do
						out[i] = buffer.readi32(b, p)
						p += 4
					end
				elseif numOp == 7 then
					for i = 1, n do
						out[i] = buffer.readf32(b, p)
						p += 4
					end
				else
					for i = 1, n do
						out[i] = buffer.readf64(b, p)
						p += 8
					end
				end
				return out, p
			end,
			readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ number }, number)
				local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
				if p < 0 then
					return nil :: any, -1
				end
				if not checkItemsS(ctx, n, ctx.len - p, eSize * 8) then
					return nil :: any, -1
				end
				if p + n * eSize > ctx.len then
					return sfail(ctx, "buffer truncated")
				end
				local out = table.create(n) :: { number }
				if numOp == 1 then
					for i = 1, n do
						out[i] = buffer.readu8(b, p)
						p += 1
					end
				elseif numOp == 2 then
					for i = 1, n do
						out[i] = buffer.readu16(b, p)
						p += 2
					end
				elseif numOp == 3 then
					for i = 1, n do
						out[i] = buffer.readu32(b, p)
						p += 4
					end
				elseif numOp == 4 then
					for i = 1, n do
						out[i] = buffer.readi8(b, p)
						p += 1
					end
				elseif numOp == 5 then
					for i = 1, n do
						out[i] = buffer.readi16(b, p)
						p += 2
					end
				elseif numOp == 6 then
					for i = 1, n do
						out[i] = buffer.readi32(b, p)
						p += 4
					end
				elseif numOp == 7 then
					for i = 1, n do
						local x = buffer.readf32(b, p)
						if x - x ~= 0 then
							return sfail(ctx, "Ion: non-finite f32 rejected")
						end
						out[i] = x
						p += 4
					end
				else
					for i = 1, n do
						local x = buffer.readf64(b, p)
						if x - x ~= 0 then
							return sfail(ctx, "Ion: non-finite f64 rejected")
						end
						out[i] = x
						p += 8
					end
				end
				return out, p
			end,
		}) :: AnyCodec
	end

	-- SPECIALIZATION 4: Fixed-width element array (fused prefix ensure + fused fixed-struct fastcall loop!)
	local elemSize = elem.fixedSize
	if elemSize ~= nil and elem.writeAt ~= nil and elem.readAt ~= nil then
		local eSize = elemSize
		local prefBytes = if prefix == "u8" then 1 elseif prefix == "u16" then 2 else 8
		local tape = if elem.kind == "struct" then elem._fixedTape else nil
		if tape ~= nil and tape.headerBytes == 0 and tape.fc >= 1 then
			local tpl = tape.template
			local fc = tape.fc :: number
			local sameOp = tape.sameOp :: number
			local boundsOnly = tape.allBoundsOnly == true
			local fOps = tape.ops :: { number }
			local ks = tape.keys :: { string }
			local offs = tape.offs :: { number }
			local fW = tape.w :: { any }
			local fWC = tape.wc :: { any }
			local fR = tape.r :: { any }
			local fRS = tape.rs :: { any }
			local k1, k2, k3, k4, k5, k6, k7, k8 = ks[1], ks[2], ks[3], ks[4], ks[5], ks[6], ks[7], ks[8]
			return table.freeze({
				kind = "array",
				signature = sig,
				fixedSize = nil,
				minBits = 8,
				noThrowSafe = elem.noThrowSafe == true,
				elem = elem,
				prefix = prefix,
				maxCount = maxN,
				write = function(w: Writer, v: any)
					local arr = v :: { any }
					local n = #arr
					local p = w.pos
					local need = prefBytes + n * eSize
					local b = if p + need <= w.cap then w.buf else ensure(w, need)
					if prefix == "u8" then
						buffer.writeu8(b, p, n)
						p += 1
					elseif prefix == "u16" then
						buffer.writeu16(b, p, n)
						p += 2
					else
						p = writeVarUint(b, p, n)
					end
					if sameOp == 1 then
						if fc == 6 then
							for i = 1, n do
								local e = arr[i]
								buffer.writeu8(b, p, e[k1])
								buffer.writeu8(b, p + 1, e[k2])
								buffer.writeu8(b, p + 2, e[k3])
								buffer.writeu8(b, p + 3, e[k4])
								buffer.writeu8(b, p + 4, e[k5])
								buffer.writeu8(b, p + 5, e[k6])
								p += 6
							end
						elseif fc == 2 then
							for i = 1, n do
								local e = arr[i]
								buffer.writeu8(b, p, e[k1])
								buffer.writeu8(b, p + 1, e[k2])
								p += 2
							end
						elseif fc == 3 then
							for i = 1, n do
								local e = arr[i]
								buffer.writeu8(b, p, e[k1])
								buffer.writeu8(b, p + 1, e[k2])
								buffer.writeu8(b, p + 2, e[k3])
								p += 3
							end
						elseif fc == 4 then
							for i = 1, n do
								local e = arr[i]
								buffer.writeu8(b, p, e[k1])
								buffer.writeu8(b, p + 1, e[k2])
								buffer.writeu8(b, p + 2, e[k3])
								buffer.writeu8(b, p + 3, e[k4])
								p += 4
							end
						elseif fc == 5 then
							for i = 1, n do
								local e = arr[i]
								buffer.writeu8(b, p, e[k1])
								buffer.writeu8(b, p + 1, e[k2])
								buffer.writeu8(b, p + 2, e[k3])
								buffer.writeu8(b, p + 3, e[k4])
								buffer.writeu8(b, p + 4, e[k5])
								p += 5
							end
						elseif fc == 7 then
							for i = 1, n do
								local e = arr[i]
								buffer.writeu8(b, p, e[k1])
								buffer.writeu8(b, p + 1, e[k2])
								buffer.writeu8(b, p + 2, e[k3])
								buffer.writeu8(b, p + 3, e[k4])
								buffer.writeu8(b, p + 4, e[k5])
								buffer.writeu8(b, p + 5, e[k6])
								buffer.writeu8(b, p + 6, e[k7])
								p += 7
							end
						elseif fc == 8 then
							for i = 1, n do
								local e = arr[i]
								buffer.writeu8(b, p, e[k1])
								buffer.writeu8(b, p + 1, e[k2])
								buffer.writeu8(b, p + 2, e[k3])
								buffer.writeu8(b, p + 3, e[k4])
								buffer.writeu8(b, p + 4, e[k5])
								buffer.writeu8(b, p + 5, e[k6])
								buffer.writeu8(b, p + 6, e[k7])
								buffer.writeu8(b, p + 7, e[k8])
								p += 8
							end
						else
							for i = 1, n do
								local e = arr[i]
								for j = 1, fc do
									buffer.writeu8(b, p + offs[j], e[ks[j]])
								end
								p += eSize
							end
						end
					elseif sameOp == 2 then
						for i = 1, n do
							local e = arr[i]
							for j = 1, fc do
								buffer.writeu16(b, p + offs[j], e[ks[j]])
							end
							p += eSize
						end
					elseif sameOp == 3 then
						for i = 1, n do
							local e = arr[i]
							for j = 1, fc do
								buffer.writeu32(b, p + offs[j], e[ks[j]])
							end
							p += eSize
						end
					elseif sameOp == 7 then
						for i = 1, n do
							local e = arr[i]
							for j = 1, fc do
								buffer.writef32(b, p + offs[j], e[ks[j]])
							end
							p += eSize
						end
					elseif sameOp > 0 then
						for i = 1, n do
							writeHomoFixed(sameOp, b, p, arr[i], fc, ks, offs)
							p += eSize
						end
					else
						for i = 1, n do
							writeFixedTape(b, p, arr[i], fc, fOps, ks, offs, fW)
							p += eSize
						end
					end
					w.pos = p
				end,
				writeChecked = function(w: Writer, v: any)
					if type(v) ~= "table" then
						error("Ion.array: expected table", 0)
					end
					local arr = v :: { any }
					local n = #arr
					if n > maxN then
						error(`Ion.array: length {n} > {maxN}`, 0)
					end
					local p = w.pos
					local need = prefBytes + n * eSize
					local b = if p + need <= w.cap then w.buf else ensure(w, need)
					if prefix == "u8" then
						buffer.writeu8(b, p, n)
						p += 1
					elseif prefix == "u16" then
						buffer.writeu16(b, p, n)
						p += 2
					else
						p = writeVarUint(b, p, n)
					end
					for i = 1, n do
						local e = arr[i]
						if type(e) ~= "table" then
							error("Ion.struct: expected table", 0)
						end
						writeFixedTapeChecked(b, p, e, fc, fOps, ks, offs, fWC)
						p += eSize
					end
					w.pos = p
				end,
				read = function(b: buffer, pos: number): ({ any }, number)
					local n, p = readPrefix(b, pos, prefix)
					local out = table.create(n)
					if sameOp == 1 then
						if fc == 6 then
							for i = 1, n do
								local res = table.clone(tpl)
								res[k1] = buffer.readu8(b, p)
								res[k2] = buffer.readu8(b, p + 1)
								res[k3] = buffer.readu8(b, p + 2)
								res[k4] = buffer.readu8(b, p + 3)
								res[k5] = buffer.readu8(b, p + 4)
								res[k6] = buffer.readu8(b, p + 5)
								out[i] = res
								p += 6
							end
						elseif fc == 2 then
							for i = 1, n do
								local res = table.clone(tpl)
								res[k1] = buffer.readu8(b, p)
								res[k2] = buffer.readu8(b, p + 1)
								out[i] = res
								p += 2
							end
						elseif fc == 3 then
							for i = 1, n do
								local res = table.clone(tpl)
								res[k1] = buffer.readu8(b, p)
								res[k2] = buffer.readu8(b, p + 1)
								res[k3] = buffer.readu8(b, p + 2)
								out[i] = res
								p += 3
							end
						elseif fc == 4 then
							for i = 1, n do
								local res = table.clone(tpl)
								res[k1] = buffer.readu8(b, p)
								res[k2] = buffer.readu8(b, p + 1)
								res[k3] = buffer.readu8(b, p + 2)
								res[k4] = buffer.readu8(b, p + 3)
								out[i] = res
								p += 4
							end
						elseif fc == 5 then
							for i = 1, n do
								local res = table.clone(tpl)
								res[k1] = buffer.readu8(b, p)
								res[k2] = buffer.readu8(b, p + 1)
								res[k3] = buffer.readu8(b, p + 2)
								res[k4] = buffer.readu8(b, p + 3)
								res[k5] = buffer.readu8(b, p + 4)
								out[i] = res
								p += 5
							end
						elseif fc == 7 then
							-- arity-unrolled u8 struct read loop avoids inner loop overhead
							for i = 1, n do
								local res = table.clone(tpl)
								res[k1] = buffer.readu8(b, p)
								res[k2] = buffer.readu8(b, p + 1)
								res[k3] = buffer.readu8(b, p + 2)
								res[k4] = buffer.readu8(b, p + 3)
								res[k5] = buffer.readu8(b, p + 4)
								res[k6] = buffer.readu8(b, p + 5)
								res[k7] = buffer.readu8(b, p + 6)
								out[i] = res
								p += 7
							end
						elseif fc == 8 then
							for i = 1, n do
								local res = table.clone(tpl)
								res[k1] = buffer.readu8(b, p)
								res[k2] = buffer.readu8(b, p + 1)
								res[k3] = buffer.readu8(b, p + 2)
								res[k4] = buffer.readu8(b, p + 3)
								res[k5] = buffer.readu8(b, p + 4)
								res[k6] = buffer.readu8(b, p + 5)
								res[k7] = buffer.readu8(b, p + 6)
								res[k8] = buffer.readu8(b, p + 7)
								out[i] = res
								p += 8
							end
						else
							for i = 1, n do
								local res = table.clone(tpl)
								for j = 1, fc do
									res[ks[j]] = buffer.readu8(b, p + offs[j])
								end
								out[i] = res
								p += eSize
							end
						end
					elseif sameOp == 2 then
						for i = 1, n do
							local res = table.clone(tpl)
							for j = 1, fc do
								res[ks[j]] = buffer.readu16(b, p + offs[j])
							end
							out[i] = res
							p += eSize
						end
					elseif sameOp == 3 then
						for i = 1, n do
							local res = table.clone(tpl)
							for j = 1, fc do
								res[ks[j]] = buffer.readu32(b, p + offs[j])
							end
							out[i] = res
							p += eSize
						end
					elseif sameOp == 7 then
						for i = 1, n do
							local res = table.clone(tpl)
							for j = 1, fc do
								res[ks[j]] = buffer.readf32(b, p + offs[j])
							end
							out[i] = res
							p += eSize
						end
					elseif sameOp > 0 then
						for i = 1, n do
							local res = table.clone(tpl)
							readHomoFixed(sameOp, b, p, res, fc, ks, offs)
							out[i] = res
							p += eSize
						end
					else
						for i = 1, n do
							local res = table.clone(tpl)
							readFixedTape(b, p, res, fc, fOps, ks, offs, fR)
							out[i] = res
							p += eSize
						end
					end
					return out, p
				end,
				readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ any }, number)
					local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
					if p < 0 then
						return nil :: any, -1
					end
					if not checkItemsS(ctx, n, ctx.len - p, eSize * 8) then
						return nil :: any, -1
					end
					if p + n * eSize > ctx.len then
						return sfail(ctx, "buffer truncated")
					end
					local out = table.create(n)
					if boundsOnly then
						if sameOp == 1 then
							if fc == 6 then
								for i = 1, n do
									local res = table.clone(tpl)
									res[k1] = buffer.readu8(b, p)
									res[k2] = buffer.readu8(b, p + 1)
									res[k3] = buffer.readu8(b, p + 2)
									res[k4] = buffer.readu8(b, p + 3)
									res[k5] = buffer.readu8(b, p + 4)
									res[k6] = buffer.readu8(b, p + 5)
									out[i] = res
									p += 6
								end
							elseif fc == 2 then
								for i = 1, n do
									local res = table.clone(tpl)
									res[k1] = buffer.readu8(b, p)
									res[k2] = buffer.readu8(b, p + 1)
									out[i] = res
									p += 2
								end
							elseif fc == 3 then
								for i = 1, n do
									local res = table.clone(tpl)
									res[k1] = buffer.readu8(b, p)
									res[k2] = buffer.readu8(b, p + 1)
									res[k3] = buffer.readu8(b, p + 2)
									out[i] = res
									p += 3
								end
							elseif fc == 4 then
								for i = 1, n do
									local res = table.clone(tpl)
									res[k1] = buffer.readu8(b, p)
									res[k2] = buffer.readu8(b, p + 1)
									res[k3] = buffer.readu8(b, p + 2)
									res[k4] = buffer.readu8(b, p + 3)
									out[i] = res
									p += 4
								end
							elseif fc == 5 then
								for i = 1, n do
									local res = table.clone(tpl)
									res[k1] = buffer.readu8(b, p)
									res[k2] = buffer.readu8(b, p + 1)
									res[k3] = buffer.readu8(b, p + 2)
									res[k4] = buffer.readu8(b, p + 3)
									res[k5] = buffer.readu8(b, p + 4)
									out[i] = res
									p += 5
								end
							elseif fc == 7 then
								-- arity-unrolled u8 struct readSafe loop avoids inner loop overhead
								for i = 1, n do
									local res = table.clone(tpl)
									res[k1] = buffer.readu8(b, p)
									res[k2] = buffer.readu8(b, p + 1)
									res[k3] = buffer.readu8(b, p + 2)
									res[k4] = buffer.readu8(b, p + 3)
									res[k5] = buffer.readu8(b, p + 4)
									res[k6] = buffer.readu8(b, p + 5)
									res[k7] = buffer.readu8(b, p + 6)
									out[i] = res
									p += 7
								end
							elseif fc == 8 then
								for i = 1, n do
									local res = table.clone(tpl)
									res[k1] = buffer.readu8(b, p)
									res[k2] = buffer.readu8(b, p + 1)
									res[k3] = buffer.readu8(b, p + 2)
									res[k4] = buffer.readu8(b, p + 3)
									res[k5] = buffer.readu8(b, p + 4)
									res[k6] = buffer.readu8(b, p + 5)
									res[k7] = buffer.readu8(b, p + 6)
									res[k8] = buffer.readu8(b, p + 7)
									out[i] = res
									p += 8
								end
							else
								for i = 1, n do
									local res = table.clone(tpl)
									for j = 1, fc do
										res[ks[j]] = buffer.readu8(b, p + offs[j])
									end
									out[i] = res
									p += eSize
								end
							end
						elseif sameOp == 2 then
							for i = 1, n do
								local res = table.clone(tpl)
								for j = 1, fc do
									res[ks[j]] = buffer.readu16(b, p + offs[j])
								end
								out[i] = res
								p += eSize
							end
						elseif sameOp == 3 then
							for i = 1, n do
								local res = table.clone(tpl)
								for j = 1, fc do
									res[ks[j]] = buffer.readu32(b, p + offs[j])
								end
								out[i] = res
								p += eSize
							end
						elseif sameOp > 0 then
							for i = 1, n do
								local res = table.clone(tpl)
								readHomoFixed(sameOp, b, p, res, fc, ks, offs)
								out[i] = res
								p += eSize
							end
						else
							for i = 1, n do
								local res = table.clone(tpl)
								readFixedTape(b, p, res, fc, fOps, ks, offs, fR)
								out[i] = res
								p += eSize
							end
						end
					else
						for i = 1, n do
							local res = table.clone(tpl)
							if not readFixedTapeSafe(b, p, res, ctx, fc, fOps, ks, offs, fRS) then
								return nil :: any, -1
							end
							out[i] = res
							p += eSize
						end
					end
					return out, p
				end,
				readEach = function(b: buffer, pos: number, fn: (number, any) -> (), ctx: SafeCtx?): (number, number)
					if ctx ~= nil then
						local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
						if p < 0 then
							error(ctx.err or "malformed prefix", 0)
						end
						checkItems(ctx, n, ctx.len - p, eSize * 8)
						checkBounds(ctx, p, n * eSize)
						local scratch = table.clone(tpl)
						if not boundsOnly then
							local vp = p
							for _ = 1, n do
								if not readFixedTapeSafe(b, vp, scratch, ctx, fc, fOps, ks, offs, fRS) then
									error(ctx.err or "malformed element", 0)
								end
								vp += eSize
							end
						end
						local nextPos = p + n * eSize
						if ctx.exact and nextPos ~= ctx.len then
							error(`trailing bytes: read {nextPos} of {ctx.len}`, 0)
						end
						if sameOp > 0 then
							for i = 1, n do
								readHomoFixed(sameOp, b, p, scratch, fc, ks, offs)
								p += eSize
								fn(i, scratch)
							end
						else
							for i = 1, n do
								readFixedTape(b, p, scratch, fc, fOps, ks, offs, fR)
								p += eSize
								fn(i, scratch)
							end
						end
						return n, p
					end
					local n, p = readPrefix(b, pos, prefix)
					local scratch = table.clone(tpl)
					if sameOp > 0 then
						for i = 1, n do
							readHomoFixed(sameOp, b, p, scratch, fc, ks, offs)
							p += eSize
							fn(i, scratch)
						end
					else
						for i = 1, n do
							readFixedTape(b, p, scratch, fc, fOps, ks, offs, fR)
							p += eSize
							fn(i, scratch)
						end
					end
					return n, p
				end,
			}) :: AnyCodec
		end

		local eW = elem.writeAt :: (buffer, number, any) -> ()
		local eWC = elem.writeCheckedAt :: (buffer, number, any) -> ()
		local eR = elem.readAt :: (buffer, number) -> any
		local eRS = elem.readSafeAt :: (buffer, number, SafeCtx) -> any
		local boundsOnly = elem.boundsSafeOnly == true
		return table.freeze({
			kind = "array",
			signature = sig,
			fixedSize = nil,
			minBits = 8,
			noThrowSafe = elem.noThrowSafe == true,
			elem = elem,
			prefix = prefix,
			maxCount = maxN,
			write = function(w: Writer, v: any)
				local arr = v :: { any }
				local n = #arr
				local p = w.pos
				local need = prefBytes + n * eSize
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				if prefix == "u8" then
					buffer.writeu8(b, p, n)
					p += 1
				elseif prefix == "u16" then
					buffer.writeu16(b, p, n)
					p += 2
				else
					p = writeVarUint(b, p, n)
				end
				for i = 1, n do
					eW(b, p, arr[i])
					p += eSize
				end
				w.pos = p
			end,
			writeChecked = function(w: Writer, v: any)
				if type(v) ~= "table" then
					error("Ion.array: expected table", 0)
				end
				local arr = v :: { any }
				local n = #arr
				if n > maxN then
					error(`Ion.array: length {n} > {maxN}`, 0)
				end
				local p = w.pos
				local need = prefBytes + n * eSize
				local b = if p + need <= w.cap then w.buf else ensure(w, need)
				if prefix == "u8" then
					buffer.writeu8(b, p, n)
					p += 1
				elseif prefix == "u16" then
					buffer.writeu16(b, p, n)
					p += 2
				else
					p = writeVarUint(b, p, n)
				end
				for i = 1, n do
					eWC(b, p, arr[i])
					p += eSize
				end
				w.pos = p
			end,
			read = function(b: buffer, pos: number): ({ any }, number)
				local n, p = readPrefix(b, pos, prefix)
				local out = table.create(n)
				for i = 1, n do
					out[i] = eR(b, p)
					p += eSize
				end
				return out, p
			end,
			readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ any }, number)
				local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
				if p < 0 then
					return nil :: any, -1
				end
				if not checkItemsS(ctx, n, ctx.len - p, eSize * 8) then
					return nil :: any, -1
				end
				if p + n * eSize > ctx.len then
					return sfail(ctx, "buffer truncated")
				end
				local out = table.create(n)
				if boundsOnly then
					for i = 1, n do
						out[i] = eR(b, p)
						p += eSize
					end
				else
					for i = 1, n do
						local v = eRS(b, p, ctx)
						if v == nil then
							return nil :: any, -1
						end
						out[i] = v
						p += eSize
					end
				end
				return out, p
			end,
			readEach = function(b: buffer, pos: number, fn: (number, any) -> (), ctx: SafeCtx?): (number, number)
				local eInto = elem.readInto
				local tpl = elem._template
				if ctx ~= nil then
					local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
					if p < 0 then
						error(ctx.err or "malformed prefix", 0)
					end
					checkItems(ctx, n, ctx.len - p, eSize * 8)
					checkBounds(ctx, p, n * eSize)
					if not boundsOnly then
						local vp = p
						for _ = 1, n do
							if eRS(b, vp, ctx) == nil then
								error(ctx.err or "malformed element", 0)
							end
							vp += eSize
						end
					end
					local nextPos = p + n * eSize
					if ctx.exact and nextPos ~= ctx.len then
						error(`trailing bytes: read {nextPos} of {ctx.len}`, 0)
					end
					if eInto ~= nil and tpl ~= nil then
						local scratch = table.clone(tpl)
						for i = 1, n do
							eInto(b, p, scratch, nil)
							p += eSize
							fn(i, scratch)
						end
					else
						for i = 1, n do
							local v = eR(b, p)
							p += eSize
							fn(i, v)
						end
					end
					return n, p
				end
				local n, p = readPrefix(b, pos, prefix)
				if eInto ~= nil and tpl ~= nil then
					local scratch = table.clone(tpl)
					for i = 1, n do
						eInto(b, p, scratch, nil)
						p += eSize
						fn(i, scratch)
					end
				else
					for i = 1, n do
						local v = eR(b, p)
						p += eSize
						fn(i, v)
					end
				end
				return n, p
			end,
		}) :: AnyCodec
	end

	-- GENERAL VARIABLE-WIDTH ELEMENT ARRAY
	local eWrite, eWriteChk, eRead, eReadSafe, eMinBits = elem.write, elem.writeChecked, elem.read, elem.readSafe, elem.minBits
	return table.freeze({
		kind = "array",
		signature = sig,
		fixedSize = nil,
		minBits = 8,
		noThrowSafe = elem.noThrowSafe == true,
		elem = elem,
		prefix = prefix,
		maxCount = maxN,
		write = function(w: Writer, v: any)
			local arr = v :: { any }
			local n = #arr
			writePrefix(w, prefix, n)
			for i = 1, n do
				eWrite(w, arr[i])
			end
		end,
		writeChecked = function(w: Writer, v: any)
			if type(v) ~= "table" then
				error("Ion.array: expected table", 0)
			end
			local arr = v :: { any }
			local n = #arr
			if n > maxN then
				error(`Ion.array: length {n} > {maxN}`, 0)
			end
			writePrefix(w, prefix, n)
			for i = 1, n do
				eWriteChk(w, arr[i])
			end
		end,
		read = function(b: buffer, pos: number): ({ any }, number)
			local n, p = readPrefix(b, pos, prefix)
			local out = table.create(n)
			for i = 1, n do
				out[i], p = eRead(b, p)
			end
			return out, p
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ any }, number)
			local d = ctx.depth + 1
			if d > ctx.maxDepth then
				return sfail(ctx, "nesting depth exceeded")
			end
			ctx.depth = d
			local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
			if p < 0 then
				ctx.depth -= 1
				return nil :: any, -1
			end
			if not checkItemsS(ctx, n, ctx.len - p, eMinBits) then
				ctx.depth -= 1
				return nil :: any, -1
			end
			local out = table.create(n)
			for i = 1, n do
				out[i], p = eReadSafe(b, p, ctx)
				if p < 0 then
					ctx.depth -= 1
					return nil :: any, -1
				end
			end
			ctx.depth -= 1
			return out, p
		end,
		readEach = function(b: buffer, pos: number, fn: (number, any) -> (), ctx: SafeCtx?): (number, number)
			local eInto = elem.readInto
			local tpl = elem._template
			if ctx ~= nil then
				enterDepth(ctx)
				local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
				if p < 0 then
					leaveDepth(ctx)
					error(ctx.err or "malformed prefix", 0)
				end
				checkItems(ctx, n, ctx.len - p, eMinBits)
				local vals = table.create(n)
				for i = 1, n do
					vals[i], p = eReadSafe(b, p, ctx)
					if p < 0 then
						leaveDepth(ctx)
						error(ctx.err or "malformed element", 0)
					end
				end
				leaveDepth(ctx)
				if ctx.exact and p ~= ctx.len then
					error(`trailing bytes: read {p} of {ctx.len}`, 0)
				end
				for i = 1, n do
					fn(i, vals[i])
				end
				return n, p
			end
			local n, p = readPrefix(b, pos, prefix)
			if eInto ~= nil and tpl ~= nil then
				local scratch = table.clone(tpl)
				for i = 1, n do
					p = eInto(b, p, scratch, nil)
					fn(i, scratch)
				end
			else
				for i = 1, n do
					local v
					v, p = eRead(b, p)
					fn(i, v)
				end
			end
			return n, p
		end,
	}) :: AnyCodec
end

function Codecs.fixedArray(elem: AnyCodec, count: number): AnyCodec
	if type(count) ~= "number" or count < 1 or count > 65535 or math.floor(count) ~= count then
		error("Ion.fixedArray: count must be integer in 1..65535", 3)
	end
	assertWireCodec(elem, "Ion.fixedArray")
	if elem.fixedSize == nil or elem.writeAt == nil or elem.readAt == nil then
		error("Ion.fixedArray: element must have fixed width", 3)
	end
	local eSize = elem.fixedSize :: number
	local totalSize = count * eSize
	local eW, eWC, eR, eRS = elem.writeAt :: (buffer, number, any) -> (), elem.writeCheckedAt :: (buffer, number, any) -> (), elem.readAt :: (buffer, number) -> any, elem.readSafeAt :: (buffer, number, SafeCtx) -> any
	local boundsOnly = elem.boundsSafeOnly == true
	return makeFixed(
		"fixedArray",
		`fixedArray({count}:{elem.signature})`,
		totalSize,
		function(b, p, arr)
			for i = 1, count do
				eW(b, p, arr[i])
				p += eSize
			end
		end,
		function(b, p, arr)
			if type(arr) ~= "table" or #arr ~= count then
				error(`Ion.fixedArray: expected length {count}`, 0)
			end
			for i = 1, count do
				eWC(b, p, arr[i])
				p += eSize
			end
		end,
		function(b, p)
			local out = table.create(count)
			for i = 1, count do
				out[i] = eR(b, p)
				p += eSize
			end
			return out
		end,
		if boundsOnly
			then nil
			else function(b, p, ctx): any
				local out = table.create(count)
				for i = 1, count do
					local val = eRS(b, p, ctx)
					if val == nil then
						return nil
					end
					out[i] = val
					p += eSize
				end
				return out
			end,
		{ elem = elem, count = count, noThrowSafe = elem.noThrowSafe == true }
	)
end

local function isInstKey(c: AnyCodec): boolean
	if c.kind == "inst" then
		return true
	end
	if c.kind == "opt" and c.inner ~= nil then
		return isInstKey(c.inner)
	end
	return false
end

function Codecs.map(keyCodec: AnyCodec, valCodec: AnyCodec, maxEntries: number?): AnyCodec
	assertWireCodec(keyCodec, "Ion.map")
	assertWireCodec(valCodec, "Ion.map")
	if isInstKey(keyCodec) then
		error("Ion.map: Ion.inst cannot be used as a map key (use Ion.array(Ion.struct(...)))", 2)
	end
	local prefix, maxN = Plan.prefixForMax(maxEntries)
	local kW, kWC, kR, kRS = keyCodec.write, keyCodec.writeChecked, keyCodec.read, keyCodec.readSafe
	local vW, vWC, vR, vRS = valCodec.write, valCodec.writeChecked, valCodec.read, valCodec.readSafe
	local minPairBits = keyCodec.minBits + valCodec.minBits
	return table.freeze({
		kind = "map",
		signature = `map({prefix}:{maxN}:{keyCodec.signature},{valCodec.signature})`,
		fixedSize = nil,
		minBits = 8,
		noThrowSafe = keyCodec.noThrowSafe == true and valCodec.noThrowSafe == true,
		keyCodec = keyCodec,
		valCodec = valCodec,
		prefix = prefix,
		maxCount = maxN,
		write = function(w: Writer, tbl: any)
			local n = 0
			for _ in tbl do
				n += 1
			end
			writePrefix(w, prefix, n)
			for k, v in tbl do
				kW(w, k)
				vW(w, v)
			end
		end,
		writeChecked = function(w: Writer, tbl: any)
			if type(tbl) ~= "table" then
				error("Ion.map: expected table", 0)
			end
			local n = 0
			for _ in tbl do
				n += 1
			end
			if n > maxN then
				error(`Ion.map: entry count {n} > {maxN}`, 0)
			end
			writePrefix(w, prefix, n)
			for k, v in tbl do
				kWC(w, k)
				vWC(w, v)
			end
		end,
		read = function(b: buffer, pos: number): ({ [any]: any }, number)
			local n, p = readPrefix(b, pos, prefix)
			local out: { [any]: any } = {}
			for _ = 1, n do
				local k, v
				k, p = kR(b, p)
				v, p = vR(b, p)
				out[k] = v
			end
			return out, p
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): ({ [any]: any }, number)
			local d = ctx.depth + 1
			if d > ctx.maxDepth then
				return sfail(ctx, "nesting depth exceeded")
			end
			ctx.depth = d
			local n, p = readPrefixSafe(b, pos, prefix, ctx, maxN)
			if p < 0 then
				ctx.depth -= 1
				return nil :: any, -1
			end
			if not checkItemsS(ctx, n, ctx.len - p, minPairBits) then
				ctx.depth -= 1
				return nil :: any, -1
			end
			local out: { [any]: any } = {}
			for _ = 1, n do
				local k, v
				k, p = kRS(b, p, ctx)
				if p < 0 then
					ctx.depth -= 1
					return nil :: any, -1
				end
				if k == nil or k ~= k then
					ctx.depth -= 1
					return sfail(ctx, "Ion.map: invalid key")
				end
				v, p = vRS(b, p, ctx)
				if p < 0 then
					ctx.depth -= 1
					return nil :: any, -1
				end
				out[k] = v
			end
			ctx.depth -= 1
			return out, p
		end,
	}) :: AnyCodec
end

-- Keyed array (identical wire format to array, carrying `keyField` metadata for Ion.delta!).
function Codecs.keyedArray(keyField: string, elem: AnyCodec, maxCount: number?): AnyCodec
	if type(keyField) ~= "string" or #keyField == 0 then
		error("Ion.keyedArray: keyField must be non-empty string", 3)
	end
	if elem.kind ~= "struct" or elem._plan == nil then
		error("Ion.keyedArray: elem must be an Ion.struct codec", 3)
	end
	local base = Codecs.array(elem, maxCount)
	local clone: any = table.clone(base :: any)
	clone.kind = "keyedArray"
	clone.keyField = keyField
	return table.freeze(clone) :: AnyCodec
end

-- Standalone encode / decode / decodeSafe helpers.
local standaloneCursor = Cursor.new(1024)
local DEFAULT_NET_LIMITS = Safety.LIMITS.NET
local standaloneCtx: SafeCtx = Safety.newCtx(0, DEFAULT_NET_LIMITS)
local standaloneCtxInUse = false

function Codecs.encode(codec: AnyCodec, value: any, trusted: boolean?): buffer
	standaloneCursor.pos = 0
	if trusted then
		codec.write(standaloneCursor, value)
	else
		codec.writeChecked(standaloneCursor, value)
	end
	return Cursor.finish(standaloneCursor)
end

function Codecs.decode(codec: AnyCodec, data: buffer, offset: number?): (any, number)
	return codec.read(data, offset or 0)
end

function Codecs.decodeSafe(codec: AnyCodec, data: buffer, limits: Limits?, offset: number?): (any, string?, number?)
	if type(data) ~= "buffer" then
		return nil, `expected buffer, got {typeof(data)}`, nil
	end
	local len = buffer.len(data)
	local lim = limits or DEFAULT_NET_LIMITS
	if len > lim.maxBytes then
		return nil, `buffer length {len} exceeds maxBytes {lim.maxBytes}`, nil
	end
	local pos = offset or 0
	if type(pos) ~= "number" or pos < 0 or pos > len or pos ~= math.floor(pos) then
		return nil, `invalid offset {tostring(pos)}`, nil
	end
	if codec.noThrowSafe == true then
		local ctx: SafeCtx
		local pooled = not standaloneCtxInUse
		if pooled then
			standaloneCtxInUse = true
			ctx = standaloneCtx
			ctx.len = len
			ctx.maxBytes = lim.maxBytes
			ctx.maxItems = lim.maxItems
			ctx.itemsLeft = lim.maxItems
			ctx.maxStringBytes = lim.maxStringBytes
			ctx.maxDepth = lim.maxDepth
			ctx.depth = 0
			ctx.exact = lim.exact
			ctx.noThrow = true
			ctx.err = nil
		else
			ctx = Safety.newCtx(len, lim)
			ctx.noThrow = true
		end
		local val, nextPos = codec.readSafe(data, pos, ctx)
		local err = ctx.err
		if pooled then
			ctx.noThrow = nil
			ctx.err = nil
			standaloneCtxInUse = false
		end
		if nextPos < 0 then
			return nil, err or "decode failed", nil
		end
		if lim.exact and nextPos ~= len then
			return nil, `trailing bytes: read {nextPos} of {len}`, nil
		end
		return val, nil, nextPos
	end
	local ctx = Safety.newCtx(len, lim)
	local ok, val, nextPos = pcall(codec.readSafe, data, pos, ctx)
	if not ok then
		return nil, tostring(val), nil
	end
	if nextPos < 0 then
		return nil, ctx.err or "decode failed", nil
	end
	if ctx.exact and nextPos ~= len then
		return nil, `trailing bytes: read {nextPos} of {len}`, nil
	end
	return val, nil, nextPos
end

-- Zero-allocation streaming view decode for array(struct) and soa(struct) codecs.
-- Reuses one scratch row table across all elements; never retain the row reference past the callback.
function Codecs.decodeEach(codec: AnyCodec, data: buffer, fn: (number, any) -> (), offset: number?): (number, number)
	local pos = offset or 0
	local re = codec.readEach
	if re ~= nil then
		return re(data, pos, fn, nil)
	end
	local arr, nextPos = codec.read(data, pos)
	if type(arr) == "table" then
		local n = #arr
		for i = 1, n do
			fn(i, arr[i])
		end
		return n, nextPos
	end
	fn(1, arr)
	return 1, nextPos
end

function Codecs.decodeEachSafe(codec: AnyCodec, data: buffer, fn: (number, any) -> (), limits: Limits?, offset: number?): (number?, string?, number?)
	if type(data) ~= "buffer" then
		return nil, `expected buffer, got {typeof(data)}`, nil
	end
	local len = buffer.len(data)
	local ctx = Safety.newCtx(len, limits)
	if len > ctx.maxBytes then
		return nil, `buffer length {len} exceeds maxBytes {ctx.maxBytes}`, nil
	end
	local pos = offset or 0
	if type(pos) ~= "number" or pos < 0 or pos > len or pos ~= math.floor(pos) then
		return nil, `invalid offset {tostring(pos)}`, nil
	end
	local re = codec.readEach
	if re ~= nil then
		local ok, countOrErr, nextPos = pcall(re, data, pos, fn, ctx)
		if not ok then
			return nil, tostring(countOrErr), nil
		end
		if countOrErr == nil or nextPos == nil or (nextPos :: number) < 0 then
			return nil, ctx.err or "decode failed", nil
		end
		if ctx.exact and nextPos ~= len then
			return nil, `trailing bytes: read {nextPos} of {len}`, nil
		end
		return countOrErr :: number, nil, nextPos :: number
	end
	local val, err, nextPos = Codecs.decodeSafe(codec, data, limits, pos)
	if err ~= nil then
		return nil, err, nil
	end
	if type(val) == "table" then
		local n = #val
		for i = 1, n do
			fn(i, val[i])
		end
		return n, nil, nextPos
	end
	fn(1, val)
	return 1, nil, nextPos
end

return table.freeze(Codecs)
