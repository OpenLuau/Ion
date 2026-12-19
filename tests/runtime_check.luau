--!strict
--!optimize 2

-- Comprehensive portable unit, invariant, hostile-input, SoA, Delta, and Network test suite for Ion v0.2.

local Ion = require("../src")
local Cursor = require("../src/Cursor")

local passed = 0
local function check(cond: boolean, msg: string)
	if not cond then
		error("FAIL: " .. msg, 2)
	end
	passed += 1
end

local function expectErr(fn: () -> (), label: string)
	local ok = pcall(fn)
	check(not ok, `expected error for {label}`)
end

local function vec(x: number, y: number, z: number): Vector3
	return vector.create(x, y, z) :: any
end

-- 1. Primitives & round-trip exactness
do
	for _, pair in
		{
			{ Ion.u8, 0 },
			{ Ion.u8, 255 },
			{ Ion.u16, 65535 },
			{ Ion.u32, 0xDEADBEEF },
			{ Ion.i8, -128 },
			{ Ion.i8, 127 },
			{ Ion.i16, -32768 },
			{ Ion.i16, 32767 },
			{ Ion.i32, -2147483648 },
			{ Ion.i32, 2147483647 },
			{ Ion.bool, true },
			{ Ion.bool, false },
			{ Ion.varint, 0 },
			{ Ion.varint, 127 },
			{ Ion.varint, 128 },
			{ Ion.varint, 16384 },
			{ Ion.varint, 4294967295 },
			{ Ion.varint, 9007199254740991 },
			{ Ion.zigzag, 0 },
			{ Ion.zigzag, -1 },
			{ Ion.zigzag, 1 },
			{ Ion.zigzag, -1000000 },
			{ Ion.zigzag, 1000000 },
			{ Ion.zigzag, -2147483648 },
		} :: { { any } }
	do
		local c, v = pair[1], pair[2]
		local b = Ion.encode(c, v)
		local dec, err = Ion.decodeSafe(c, b)
		check(err == nil and dec == v, `primitive roundtrip failed for {c.signature} = {tostring(v)} (err={tostring(err)})`)
	end

	-- Integer bounds and fractional rejection
	for _, spec in
		{
			{ Ion.u8, 1, 0, 255 },
			{ Ion.u16, 2, 0, 65535 },
			{ Ion.u32, 4, 0, 4294967295 },
			{ Ion.i8, 1, -128, 127 },
			{ Ion.i16, 2, -32768, 32767 },
			{ Ion.i32, 4, -2147483648, 2147483647 },
		} :: { { any } }
	do
		local codec, width, lo, hi = spec[1], spec[2] :: number, spec[3] :: number, spec[4] :: number
		check(buffer.len(Ion.encode(codec, lo)) == width, `{codec.signature} width`)
		check(buffer.len(Ion.encode(codec, hi)) == width, `{codec.signature} max width`)
		expectErr(function()
			Ion.encode(codec, lo - 1)
		end, `{codec.signature} below min`)
		expectErr(function()
			Ion.encode(codec, hi + 1)
		end, `{codec.signature} above max`)
		expectErr(function()
			Ion.encode(codec, 0.5)
		end, `{codec.signature} fractional`)
	end

	-- f16, f32, and f64 precision & overflow rejection
	for _, f in { 0, -0.5, 1.25, 123.5, -1024 } do
		local b = Ion.encode(Ion.f16, f)
		check(buffer.len(b) == 2, "f16 size == 2")
		local dec, err = Ion.decodeSafe(Ion.f16, b)
		check(err == nil and dec ~= nil and math.abs(dec - f) < 0.05, `f16 roundtrip {f}`)
	end

	local f32Buf = Ion.encode(Ion.f32, -42.125)
	check(buffer.len(f32Buf) == 4, "f32 size == 4")
	local decF32, errF32 = Ion.decodeSafe(Ion.f32, f32Buf)
	check(errF32 == nil and decF32 == -42.125, "f32 exact roundtrip")
	expectErr(function()
		Ion.encode(Ion.f32, 1e100)
	end, "f32 +1e100 overflow rejected")
	expectErr(function()
		Ion.encode(Ion.f32, -1e100)
	end, "f32 -1e100 overflow rejected")
	expectErr(function()
		Ion.encode(Ion.f32, 0 / 0)
	end, "f32 NaN rejected")
	expectErr(function()
		Ion.encode(Ion.f32, math.huge)
	end, "f32 +Inf rejected")

	local precise = 1 + 2 ^ -40
	local f64Buf = Ion.encode(Ion.f64, precise)
	check(buffer.len(f64Buf) == 8, "f64 size == 8")
	local decF64, errF64 = Ion.decodeSafe(Ion.f64, f64Buf)
	check(errF64 == nil and decF64 == precise, "f64 double precision preserved")

	-- Strings (UTF-8, embedded NUL, empty, max limit) & raw bytes
	local Str8 = Ion.str(8)
	for _, s in { "", "a\0b", "héllo" } do
		local sb = Ion.encode(Str8, s)
		local ds, es = Ion.decodeSafe(Str8, sb)
		check(es == nil and ds == s, `str roundtrip for {#s}B`)
	end
	expectErr(function()
		Ion.encode(Str8, "123456789")
	end, "str(8) overflow")

	local Bytes4 = Ion.bytes(4)
	local rawIn = buffer.fromstring("\0\1\255")
	local decRaw, errRaw = Ion.decodeSafe(Bytes4, Ion.encode(Bytes4, rawIn))
	check(errRaw == nil and decRaw ~= nil and buffer.tostring(decRaw) == "\0\1\255", "bytes roundtrip")
	expectErr(function()
		Ion.encode(Bytes4, buffer.create(5))
	end, "bytes(4) overflow")

	-- bits & range
	local B5 = Ion.bits(5)
	local decB5, errB5 = Ion.decodeSafe(B5, Ion.encode(B5, 31))
	check(errB5 == nil and decB5 == 31, "bits(5) roundtrip")
	expectErr(function()
		Ion.encode(B5, 32)
	end, "bits(5) overflow")

	local R = Ion.range(-10, 10, 0.5)
	local decR, errR = Ion.decodeSafe(R, Ion.encode(R, -3.5))
	check(errR == nil and decR ~= nil and math.abs(decR - -3.5) < 1e-6, "range roundtrip")

	-- Enum signature collision regression test (fixes v0.1 bug!)
	local E1 = Ion.enum({ "a,b", "c" })
	local E2 = Ion.enum({ "a", "b,c" })
	check(E1.signature ~= E2.signature, "enum signatures must not collide on comma")
	local ESet = Ion.enum({ Idle = true, Run = true, Attack = true })
	local decE, errE = Ion.decodeSafe(ESet, Ion.encode(ESet, "Run" :: "Run"))
	check(errE == nil and decE == "Run", "enum set roundtrip")
	expectErr(function()
		Ion.encode(ESet, "Jump" :: any)
	end, "invalid enum rejected")
end

-- 2. Automatic bit-header hoisting byte-size proof!
do
	local Compact = Ion.struct({
		b1 = Ion.bool,
		b2 = Ion.bool,
		b3 = Ion.bool,
		b4 = Ion.bool,
		b5 = Ion.bool,
		b6 = Ion.bool,
		state = Ion.enum({ Idle = true, Run = true, Attack = true, Cast = true }), -- 2 bits
		target = Ion.opt(Ion.u16), -- 1 presence bit
	})
	-- 6 + 2 + 1 = 9 bits -> 2-byte bit header!
	local bAbsent = Ion.encode(Compact, {
		b1 = true,
		b2 = false,
		b3 = true,
		b4 = false,
		b5 = true,
		b6 = true,
		state = "Attack" :: "Attack",
		target = nil,
	})
	check(buffer.len(bAbsent) == 2, `hoisted struct absent expected 2B, got {buffer.len(bAbsent)}B`)
	local dAbsent, err1 = Ion.decodeSafe(Compact, bAbsent)
	check(err1 == nil and dAbsent ~= nil and dAbsent.b1 == true and dAbsent.b2 == false and dAbsent.state == "Attack" and dAbsent.target == nil, "hoisted absent decode")

	local bPresent = Ion.encode(Compact, {
		b1 = false,
		b2 = true,
		b3 = false,
		b4 = true,
		b5 = false,
		b6 = true,
		state = "Cast" :: "Cast",
		target = 1337,
	})
	check(buffer.len(bPresent) == 4, `hoisted struct present expected 4B, got {buffer.len(bPresent)}B`)
	local dPresent, err2 = Ion.decodeSafe(Compact, bPresent)
	check(err2 == nil and dPresent ~= nil and dPresent.target == 1337 and dPresent.state == "Cast", "hoisted present decode")

	-- Empty struct encodes to 0 bytes
	local Empty = Ion.struct({})
	local bEmpty = Ion.encode(Empty, {})
	check(buffer.len(bEmpty) == 0, "empty struct is 0 bytes")
	local dEmpty, errEmpty = Ion.decodeSafe(Empty, bEmpty)
	check(errEmpty == nil and dEmpty ~= nil and next(dEmpty :: any) == nil, "empty struct decode")
end

-- 3. Auto-bitpacked array(bool) & inferred length prefix widths
do
	local Bools = Ion.array(Ion.bool, 1000)
	local arr = table.create(1000) :: { boolean }
	for i = 1, 1000 do
		arr[i] = (i % 3 == 0)
	end
	local b = Ion.encode(Bools, arr)
	-- u16 count (2B) + ceil(1000/8)=125B = 127B (vs 1002B in v0.1!)
	check(buffer.len(b) == 127, `array(bool, 1000) expected 127B, got {buffer.len(b)}B`)
	local dec, err = Ion.decodeSafe(Bools, b)
	check(err == nil and dec ~= nil and #dec == 1000 and dec[3] == true and dec[4] == false, "bitpacked array(bool) decode")

	local ShortArr = Ion.array(Ion.u8, 255)
	local emptyArr, errEmptyArr = Ion.decodeSafe(ShortArr, Ion.encode(ShortArr, {}))
	check(errEmptyArr == nil and emptyArr ~= nil and #emptyArr == 0, "empty array roundtrip")
	check(buffer.len(Ion.encode(ShortArr, { 1, 2, 3 })) == 4, "array(u8, 255) uses 1-byte u8 count prefix")
	local full255 = table.create(255, 37) :: { number }
	local b255 = Ion.encode(ShortArr, full255)
	check(buffer.len(b255) == 256, "array(u8, 255) max boundary size")
	local d255, e255 = Ion.decodeSafe(ShortArr, b255)
	check(e255 == nil and d255 ~= nil and d255[255] == 37, "array(u8, 255) max boundary decode")
	local over256 = table.clone(full255)
	over256[256] = 1
	expectErr(function()
		Ion.encode(ShortArr, over256)
	end, "array(u8, 255) overflow rejected")

	local LongArr = Ion.array(Ion.u8, 500)
	check(buffer.len(Ion.encode(LongArr, { 1, 2, 3 })) == 5, "array(u8, 500) uses 2-byte u16 count prefix")

	local ShortStr = Ion.str(100)
	check(buffer.len(Ion.encode(ShortStr, "hi")) == 3, "str(100) uses 1-byte u8 prefix")
end

-- 4. Tagged unions hoisted in structs & standalone
do
	local Ev = Ion.tagged({
		Hit = Ion.struct({ dmg = Ion.u16 }),
		Heal = Ion.struct({ amt = Ion.u8 }),
	})
	local b = Ion.encode(Ev, { tag = "Hit", dmg = 450 })
	local dec, err = Ion.decodeSafe(Ev, b)
	check(err == nil and dec ~= nil and dec.tag == "Hit" and dec.dmg == 450, "tagged union roundtrip")

	local Wrap = Ion.struct({ flag = Ion.bool, ev = Ev })
	local bw = Ion.encode(Wrap, { flag = true, ev = { tag = "Heal", amt = 25 } })
	-- 1B bitHeader (1b flag + 1b tagged disc) + 1B amt = 2 bytes total!
	check(buffer.len(bw) == 2, `hoisted tagged inside struct expected 2B, got {buffer.len(bw)}B`)
	local dw, errw = Ion.decodeSafe(Wrap, bw)
	check(errw == nil and dw ~= nil and dw.flag == true and dw.ev.tag == "Heal" and dw.ev.amt == 25, "hoisted tagged decode")
end

-- 5. Quantized Vector3 & Quaternion math
do
	local VQ = Ion.vec3Q(1 / 16)
	local VP = Ion.vec3Q(1 / 16, true)
	local v = vec(12.25, -4.5, 31.75)
	local bq = Ion.encode(VQ, v)
	local bp = Ion.encode(VP, v)
	check(buffer.len(bq) == 6 and buffer.len(bp) == 4, "vec3Q 6B / packed 4B")
	local dq, eq = Ion.decodeSafe(VQ, bq)
	local dp, ep = Ion.decodeSafe(VP, bp)
	check(eq == nil and dq ~= nil and math.abs((dq :: any).x - 12.25) < 0.01, "vec3Q decode")
	check(ep == nil and dp ~= nil and math.abs((dp :: any).z - 31.75) < 0.01, "vec3Q packed decode")

	-- Quantized half-step boundaries & non-finite rejection
	local VQ1 = Ion.vec3Q(1)
	local boundary = vec(-32768.25, 32767.25, -0.5)
	local dbnd, ebnd = Ion.decodeSafe(VQ1, Ion.encode(VQ1, boundary))
	check(ebnd == nil and dbnd ~= nil and (dbnd :: any).x == -32768 and (dbnd :: any).y == 32767, "vec3Q boundary roundtrip")
	for _, bad in { -32768.6, 32767.6, 0 / 0, math.huge, -math.huge } do
		expectErr(function()
			Ion.encode(VQ1, vec(bad, 0, 0))
		end, `vec3Q rejects {bad}`)
	end

	local w32 = Cursor.packRot32(0, 0.70710678, 0, 0.70710678)
	local qx, qy, qz, qw = Cursor.unpackRot32(w32)
	check(math.abs(qy - 0.7071) < 0.003 and math.abs(qw - 0.7071) < 0.003 and math.abs(qx) < 0.003 and math.abs(qz) < 0.003, "rot32 quat accuracy")
end

-- 6. SoA (row input, typed Ion.soaColumns, opt(bool), bool-only, delta bounds, depth limit)
do
	type EntState = "Idle" | "Run" | "Attack" | "Cast"
	local Ent = Ion.struct({
		id = Ion.u16,
		hp = Ion.u8,
		alive = Ion.bool,
		state = Ion.enum({ Idle = true, Run = true, Attack = true, Cast = true }),
		target = Ion.opt(Ion.u16),
	})
	type EntRow = Ion.Infer<typeof(Ent)>
	local SoARows = Ion.soa(Ent, { max = 255, delta = { "id" } })
	local SoACols = Ion.soaColumns(Ent, { max = 255, delta = { "id" } })

	local rows: { EntRow } = {}
	local cols = {
		id = {} :: { number },
		hp = {} :: { number },
		alive = {} :: { boolean },
		state = {} :: { EntState },
		target = {} :: { number? },
	}
	local states: { EntState } = { "Idle", "Run", "Attack", "Cast" }
	for i = 1, 20 do
		local st = states[(i % 4) + 1]
		local tgt: number? = if i % 3 == 0 then 500 + i else nil
		rows[i] = { id = i * 2, hp = 50 + i, alive = i % 2 == 0, state = st, target = tgt }
		cols.id[i], cols.hp[i], cols.alive[i], cols.state[i], cols.target[i] = i * 2, 50 + i, i % 2 == 0, st, tgt
	end

	-- Row input and column input must produce BIT-FOR-BIT identical wire buffers!
	local bFromRows = Ion.encode(SoARows, rows)
	local bFromCols = Ion.encode(SoACols, cols)
	check(buffer.tostring(bFromRows) == buffer.tostring(bFromCols), "SoA row input and column input must be byte-identical")

	local decRows, errR = Ion.decodeSafe(SoARows, bFromRows)
	check(errR == nil and decRows ~= nil and #decRows == 20 and decRows[6].id == 12 and decRows[6].target == 506 and decRows[5].target == nil, "SoA row decode")
	local decCols, errC = Ion.decodeSafe(SoACols, bFromCols)
	check(errC == nil and decCols ~= nil and decCols.id[20] == 40 and decCols.state[2] == "Attack", "SoA column decode")

	-- SoA with opt(bool): nil, false, true roundtrip + non-canonical 2 rejected in decodeSafe
	local OptBoolRow = Ion.struct({ id = Ion.u8, flag = Ion.opt(Ion.bool) })
	local OptBoolSoA = Ion.soa(OptBoolRow, { max = 16 })
	local OptBoolSoACols = Ion.soaColumns(OptBoolRow, { max = 16 })
	local obRows = {
		{ id = 1, flag = nil :: boolean? },
		{ id = 2, flag = false :: boolean? },
		{ id = 3, flag = true :: boolean? },
		{ id = 4, flag = nil :: boolean? },
	}
	local obCols = {
		id = { 1, 2, 3, 4 },
		flag = { [2] = false, [3] = true } :: { boolean? },
	}
	local obBufR = Ion.encode(OptBoolSoA, obRows)
	local obBufC = Ion.encode(OptBoolSoACols, obCols)
	check(buffer.tostring(obBufR) == buffer.tostring(obBufC), "SoA opt(bool) rows vs columns byte-identical")
	local obDec, obErr = Ion.decodeSafe(OptBoolSoA, obBufR)
	check(obErr == nil and obDec ~= nil and #obDec == 4 and obDec[1].flag == nil and obDec[2].flag == false and obDec[3].flag == true and obDec[4].flag == nil, `SoA opt(bool) roundtrip failed: {tostring(obErr)}`)
	local SingleOptBoolSoA = Ion.soa(Ion.struct({ flag = Ion.opt(Ion.bool) }), { max = 16 })
	local badSoaOptBool = Ion.encode(SingleOptBoolSoA, { { flag = true } })
	buffer.writeu8(badSoaOptBool, 1, 2) -- 0b10: present=0, value=1 (non-canonical!)
	local _, badObErr = Ion.decodeSafe(SingleOptBoolSoA, badSoaOptBool)
	check(badObErr ~= nil, "SoA opt(bool) non-canonical 2 rejected in decodeSafe")

	-- Bool-only 1000-row SoA: 2B u16 count + 125B packed bits = 127B MUST pass decodeSafe!
	local BoolOnly = Ion.soa(Ion.struct({ flag = Ion.bool }), { max = 1000 })
	local bOnlyRows = table.create(1000) :: { { flag: boolean } }
	for i = 1, 1000 do
		bOnlyRows[i] = { flag = (i % 5 == 0) }
	end
	local bOnlyBuf = Ion.encode(BoolOnly, bOnlyRows)
	check(buffer.len(bOnlyBuf) == 127, `bool-only 1000-row SoA expected 127B, got {buffer.len(bOnlyBuf)}B`)
	local bOnlyDec, bOnlyErr = Ion.decodeSafe(BoolOnly, bOnlyBuf)
	check(bOnlyErr == nil and bOnlyDec ~= nil and #bOnlyDec == 1000 and bOnlyDec[5].flag == true and bOnlyDec[4].flag == false, `bool-only 1000-row SoA decodeSafe failed: {tostring(bOnlyErr)}`)

	-- Delta integer column out-of-range rejection in BOTH checked encode AND decodeSafe!
	local DeltaU8SoA = Ion.soa(Ion.struct({ id = Ion.u8 }), { max = 16, delta = { "id" } })
	expectErr(function()
		Ion.encode(DeltaU8SoA, { { id = 256 } })
	end, "SoA delta u8 encode overflow rejected")
	expectErr(function()
		Ion.encode(DeltaU8SoA, { { id = -1 } })
	end, "SoA delta u8 encode negative rejected")
	-- Crafted wire buffer: count=2, v1=10 (zz=20), delta2=-15 (zz=29) -> v2 = -5 (out of u8 range!)
	local underW = Cursor.new(16)
	local ub = Cursor.ensure(underW, 16)
	buffer.writeu8(ub, 0, 2)
	local upos = Cursor.writeVarUint(ub, 1, Cursor.zigzagEncode(10))
	upos = Cursor.writeVarUint(ub, upos, Cursor.zigzagEncode(-15))
	underW.pos = upos
	local _, underErr = Ion.decodeSafe(DeltaU8SoA, Cursor.finish(underW))
	check(underErr ~= nil, "SoA delta u8 decodeSafe underflow rejected")
	-- Crafted wire buffer: count=2, v1=250, delta2=+10 -> v2 = 260 (out of u8 range!)
	local overW = Cursor.new(16)
	local ob2 = Cursor.ensure(overW, 16)
	buffer.writeu8(ob2, 0, 2)
	local opos = Cursor.writeVarUint(ob2, 1, Cursor.zigzagEncode(250))
	opos = Cursor.writeVarUint(ob2, opos, Cursor.zigzagEncode(10))
	overW.pos = opos
	local _, overErr = Ion.decodeSafe(DeltaU8SoA, Cursor.finish(overW))
	check(overErr ~= nil, "SoA delta u8 decodeSafe overflow rejected")

	-- SoA depth limit enforced in decodeSafe
	local DeepLeaf: any = Ion.struct({ v = Ion.u8 })
	local deepLeafVal: any = { v = 1 }
	for _ = 1, 17 do
		DeepLeaf = Ion.struct({ inner = DeepLeaf })
		deepLeafVal = { inner = deepLeafVal }
	end
	local DeepSoA: any = Ion.soa(Ion.struct({ payload = DeepLeaf }), { max = 4 })
	local deepSoaBuf = Ion.encode(DeepSoA, { { payload = deepLeafVal } })
	local _, deepSoaErr = Ion.decodeSafe(DeepSoA, deepSoaBuf)
	check(deepSoaErr ~= nil, "SoA depth limit rejected nested struct > maxDepth")
end

-- 7. Copy-on-Write Delta compression (keyedArray, bitFields key, empty struct, nested fixed struct, maxCount)
do
	local Ent = Ion.struct({
		id = Ion.u16,
		px = Ion.f32,
		hp = Ion.u8,
		alive = Ion.bool,
	})
	type EntRow = Ion.Infer<typeof(Ent)>
	local Keyed = Ion.keyedArray("id", Ent, 255)
	local Delta = Ion.delta(Keyed)

	local base: { EntRow } = {}
	local cur: { EntRow } = {}
	for i = 1, 100 do
		local r: EntRow = { id = i, px = i * 1.5, hp = 100, alive = true }
		base[i] = r
		if i <= 10 then
			cur[i] = { id = i, px = i * 1.5 + 0.5, hp = 95, alive = true }
		else
			cur[i] = r
		end
	end
	local db = Delta:encode(base, cur)
	-- 10 changed rows x (2B id + 1B mask + 4B px + 1B hp) + 2B header = ~82 bytes!
	check(buffer.len(db) < 100, `10% dirty delta expected <100B, got {buffer.len(db)}B`)
	local applied, err = Delta:decodeSafe(base, db)
	check(err == nil and applied ~= nil and #applied == 100, "delta decodeSafe")
	if applied ~= nil then
		check(applied[1].hp == 95 and applied[1].px == 2.0, "delta patched row 1")
		check(applied[50] == base[50], "delta CoW preserves unchanged table reference")
	end
	check(base[1].hp == 100, "delta CoW never mutates baseline")

	-- Delta with bitFields key (Ion.bits(6))
	local BitEnt = Ion.struct({ id = Ion.bits(6), hp = Ion.u8 })
	local BitDelta = Ion.delta(Ion.keyedArray("id", BitEnt, 64))
	local bitBase = { { id = 1, hp = 100 }, { id = 5, hp = 80 } }
	local bitCur = { { id = 1, hp = 90 }, { id = 12, hp = 50 } }
	local bitBuf = BitDelta:encode(bitBase, bitCur)
	local bitApplied, bitErr = BitDelta:decodeSafe(bitBase, bitBuf)
	check(bitErr == nil and bitApplied ~= nil and #bitApplied == 2 and bitApplied[1].id == 1 and bitApplied[1].hp == 90 and bitApplied[2].id == 12 and bitApplied[2].hp == 50, `delta bitFields key failed: {tostring(bitErr)}`)

	-- Empty struct delta
	local EmptyDelta = Ion.delta(Ion.struct({}))
	local emptyDeltaBuf = EmptyDelta:encode({}, {})
	local emptyApplied, emptyDeltaErr = EmptyDelta:decodeSafe({}, emptyDeltaBuf)
	check(emptyDeltaErr == nil and emptyApplied ~= nil, `empty struct delta failed: {tostring(emptyDeltaErr)}`)

	-- Nested fixed struct mutation detection
	local NestedFixed = Ion.struct({
		id = Ion.u16,
		pos = Ion.struct({ x = Ion.i16, y = Ion.i16 }),
	})
	local NestedDelta = Ion.delta(NestedFixed)
	local nfBase = { id = 7, pos = { x = 10, y = 20 } }
	local nfCur = { id = 7, pos = { x = 10, y = 99 } }
	local nfBuf = NestedDelta:encode(nfBase, nfCur)
	local nfApplied, nfErr = NestedDelta:decodeSafe(nfBase, nfBuf)
	check(nfErr == nil and nfApplied ~= nil and nfApplied.id == 7 and nfApplied.pos.x == 10 and nfApplied.pos.y == 99 and nfBase.pos.y == 20, `nested fixed struct delta failed: {tostring(nfErr)}`)

	-- maxCount enforcement on map & keyedArray deltas (checked write + decodeSafe)
	local Map4 = Ion.delta(Ion.map(Ion.u8, Ion.u8, 4))
	local Map8 = Ion.delta(Ion.map(Ion.u8, Ion.u8, 8))
	local mapBase3 = { [1] = 10, [2] = 20, [3] = 30 }
	local mapOver5 = { [1] = 10, [2] = 20, [3] = 30, [4] = 40, [5] = 50 }
	expectErr(function()
		Map4:encode(mapBase3, mapOver5)
	end, "map delta checked encode > maxCount rejected")
	local mapOverBuf = Map8:encode(mapBase3, mapOver5)
	local _, mapOverErr = Map4:decodeSafe(mapBase3, mapOverBuf)
	check(mapOverErr ~= nil, "map delta decodeSafe > maxCount rejected")

	local Keyed4 = Ion.delta(Ion.keyedArray("id", Ent, 4))
	local Keyed8 = Ion.delta(Ion.keyedArray("id", Ent, 8))
	local kBase3: { EntRow } = {
		{ id = 1, px = 1, hp = 10, alive = true },
		{ id = 2, px = 2, hp = 20, alive = true },
		{ id = 3, px = 3, hp = 30, alive = true },
	}
	local kOver5: { EntRow } = {
		kBase3[1],
		kBase3[2],
		kBase3[3],
		{ id = 4, px = 4, hp = 40, alive = true },
		{ id = 5, px = 5, hp = 50, alive = true },
	}
	expectErr(function()
		Keyed4:encode(kBase3, kOver5)
	end, "keyedArray delta checked encode > maxCount rejected")
	local kOverBuf = Keyed8:encode(kBase3, kOver5)
	local _, kOverErr = Keyed4:decodeSafe(kBase3, kOverBuf)
	check(kOverErr ~= nil, "keyedArray delta decodeSafe > maxCount rejected")
end

-- 8. Hostile-input rejection tests
do
	-- Non-canonical varint: 0x80 0x00 (overlong zero)
	local badVar = buffer.create(2)
	buffer.writeu8(badVar, 0, 0x80)
	buffer.writeu8(badVar, 1, 0x00)
	local _, errV = Ion.decodeSafe(Ion.varint, badVar)
	check(errV ~= nil, "non-canonical varint rejected")

	-- Non-zero bit-header padding bits
	local S1 = Ion.struct({ a = Ion.bool })
	local badPad = buffer.create(1)
	buffer.writeu8(badPad, 0, 0x81) -- bit 7 set in unused padding!
	local _, errP = Ion.decodeSafe(S1, badPad)
	check(errP ~= nil, "non-zero bit-header padding rejected")

	-- Non-canonical opt(bool): present=0, value=1
	local S2 = Ion.struct({ a = Ion.opt(Ion.bool) })
	local badOptB = buffer.create(1)
	buffer.writeu8(badOptB, 0, 2)
	local _, errOB = Ion.decodeSafe(S2, badOptB)
	check(errOB ~= nil, "non-canonical opt(bool) rejected")

	-- Array count bomb: claims 65535 items in 4 bytes
	local A = Ion.array(Ion.u32, 65535)
	local bomb = buffer.create(6)
	buffer.writeu16(bomb, 0, 65535)
	local _, errBomb = Ion.decodeSafe(A, bomb)
	check(errBomb ~= nil, "array count bomb rejected")

	-- NaN f32 rejected
	local nanBuf = buffer.create(4)
	buffer.writef32(nanBuf, 0, 0 / 0)
	local _, errNan = Ion.decodeSafe(Ion.f32, nanBuf)
	check(errNan ~= nil, "NaN f32 rejected")

	-- Every truncated prefix & trailing byte rejected on nested variable struct
	local NestedVar = Ion.struct({
		id = Ion.u16,
		items = Ion.array(Ion.str(8), 4),
	})
	local fullBytes = buffer.tostring(Ion.encode(NestedVar, { id = 7, items = { "", "a\0b", "last" } }))
	for cut = 0, #fullBytes - 1 do
		local _, cutErr = Ion.decodeSafe(NestedVar, buffer.fromstring(string.sub(fullBytes, 1, cut)))
		check(cutErr ~= nil, `truncated prefix {cut}/{#fullBytes} rejected`)
	end
	local _, trailErr = Ion.decodeSafe(NestedVar, buffer.fromstring(fullBytes .. "\0"))
	check(trailErr ~= nil, "trailing byte rejected when exact=true")
end

-- 9. Full Ion.net protocol: variadic args, batching, rollback, broadcast/private ordering,
--    re-entrant Disconnect, mid-batch Disconnect/destroy, throwing listeners, RPC edge cases,
--    frame limits, pinned IDs, non-canonical headers, and compiled signature checks.
do
	local schema = {
		Ping = Ion.toServer(), -- 0-arg!
		U8 = Ion.toServer(Ion.u8),
		Move = Ion.toServer(Ion.u16, Ion.opt(Ion.str(32))), -- variadic with trailing optional nil!
		LossyBlob = Ion.toServer(Ion.bytes(1000), { unreliable = true }),
		BigBlob = Ion.toServer(Ion.bytes(65535)),
		Score = Ion.toClient(Ion.u16, Ion.i16),
		Tick = Ion.toClient(), -- 0-arg toClient!
		Fast = Ion.toClient(Ion.u8, { immediate = true }),
		Lookup = Ion.rpc(Ion.u16, Ion.bool),
		NoHandler = Ion.rpc(Ion.u8, Ion.u8),
		HugeRpc = Ion.rpc(Ion.u8, Ion.bytes(65535)),
	}

	local p1 = { Name = "P1" } :: any
	local p2 = { Name = "P2" } :: any
	local roster = { p1, p2 }
	local sRecv: any, cRecv1: any, cRecv2: any
	local sSig: string?, cSig: string?
	local wirePackets: { { to: any?, from: any?, data: buffer, fromServer: boolean, lossy: boolean } } = {}

	local activePeers: { [any]: boolean } = { [p1] = true, [p2] = true }
	local function makeTransport(isServer: boolean, clientIdx: number?)
		return function(_name: string, sig: string, _timeout: number, receive: any)
			if isServer then
				sSig = sig
				sRecv = receive
			elseif clientIdx == 1 then
				cSig = sig
				cRecv1 = receive
			else
				cRecv2 = receive
			end
			local fromPeer = if clientIdx == 2 then p2 else p1
			return {
				server = isServer,
				activePeers = if isServer then activePeers else nil,
				players = function()
					return roster
				end,
				isPlayer = function(p: any)
					return activePeers[p] == true
				end,
				send = function(player: any, data: buffer, lossy: boolean)
					table.insert(wirePackets, { to = player, from = fromPeer, data = data, fromServer = isServer, lossy = lossy })
				end,
				dispatch = function(fn: any, ...: any)
					local co = coroutine.create(fn)
					local ok, err = coroutine.resume(co, ...)
					if not ok then
						error(err, 0)
					end
				end,
				close = function() end,
			}
		end
	end

	-- Stale compiled signature mismatch MUST be rejected by Ion.net!
	expectErr(function()
		Ion.net("BadCompiled", schema, {
			compiled = {
				signature = "ion/0.2|stale-mismatch",
				create = function()
					error("stale compiled.create must not be invoked")
				end,
			},
		}, makeTransport(true))
	end, "stale compiled signature mismatch rejected")

	local server = Ion.net("Arena", schema, { validate = true, stats = true }, makeTransport(true))
	local client1 = Ion.net("Arena", schema, { validate = true, stats = true }, makeTransport(false, 1))
	local client2 = Ion.net("Arena", schema, { validate = true, stats = true }, makeTransport(false, 2))

	check(sSig == cSig and string.sub(sSig :: string, 1, 8) == "ion/0.2|", `distinct ion/0.2| handshake (got {tostring(sSig)})`)

	local function pump()
		local i = 1
		while i <= #wirePackets do
			local pkt = wirePackets[i]
			i += 1
			if pkt.fromServer then
				if pkt.to == nil then
					cRecv1(nil, pkt.data, pkt.lossy)
					cRecv2(nil, pkt.data, pkt.lossy)
				elseif pkt.to == p1 then
					cRecv1(nil, pkt.data, pkt.lossy)
				elseif pkt.to == p2 then
					cRecv2(nil, pkt.data, pkt.lossy)
				end
			else
				sRecv(pkt.from, pkt.data, pkt.lossy)
			end
		end
		table.clear(wirePackets)
	end

	-- Variadic 0-arg + 2-arg (with nil) + error rollback preserving earlier queued messages!
	local pings = 0
	local moves: { { id: number, label: string? } } = {}
	server.Ping.on(function(p)
		check(p == p1, "Ping sender")
		pings += 1
	end)
	server.Move.on(function(p, id, label)
		check(p == p1, "Move sender")
		table.insert(moves, { id = id, label = label })
	end)

	client1.Ping.send()
	client1.Move.send(7, nil)
	expectErr(function()
		client1.Move.send(999999, "bad u16") -- must fail & roll back without losing Ping + Move(7, nil)!
	end, "u16 overflow rollback")
	client1.Move.send(8, "dash")
	client1.flush()
	pump()

	check(pings == 1 and #moves == 2, `rollback preserved prior queued events (pings={pings}, moves={#moves})`)
	check(moves[1].id == 7 and moves[1].label == nil and moves[2].id == 8 and moves[2].label == "dash", "variadic optional nil preserved")

	-- Broadcast + private interleaving ordering!
	local log1: { string }, log2: { string } = {}, {}
	local scoreConn1 = client1.Score.on(function(id, pts)
		table.insert(log1, `{id}:{pts}`)
	end)
	local scoreConn2 = client2.Score.on(function(id, pts)
		table.insert(log2, `{id}:{pts}`)
	end)
	server.Score.broadcast(1, 10)
	server.Score.send(p1, 2, -5)
	server.Score.broadcast(3, 20)
	server.flush()
	pump()
	check(table.concat(log1, ",") == "1:10,2:-5,3:20", `p1 ordering mismatch: {table.concat(log1, ",")}`)
	check(table.concat(log2, ",") == "1:10,3:20", `p2 ordering mismatch: {table.concat(log2, ",")}`)

	-- sendList and sendExcept
	table.clear(log1)
	table.clear(log2)
	server.Score.sendList({ p1 }, 10, 1)
	server.Score.sendExcept(p1, 20, 2)
	server.flush()
	pump()
	check(table.concat(log1, ",") == "10:1", `sendList mismatch: {table.concat(log1, ",")}`)
	check(table.concat(log2, ",") == "20:2", `sendExcept mismatch: {table.concat(log2, ",")}`)
	scoreConn1.Disconnect()
	scoreConn2.Disconnect()

	-- 0-arg toClient send & broadcast fast paths
	local tick1, tick2 = 0, 0
	local tickConn1 = client1.Tick.on(function()
		tick1 += 1
	end)
	local tickConn2 = client2.Tick.on(function()
		tick2 += 1
	end)
	server.Tick.send(p1)
	server.Tick.broadcast()
	server.flush()
	pump()
	check(tick1 == 2 and tick2 == 1, `0-arg toClient send/broadcast mismatch ({tick1}/{tick2})`)
	tickConn1.Disconnect()
	tickConn2.Disconnect()

	-- Immediate channel sends without flush!
	local fastVal = 0
	local fastConn = client1.Fast.on(function(v)
		fastVal = v
	end)
	server.Fast.send(p1, 77)
	check(#wirePackets == 1, "immediate channel flushed right away")
	pump()
	check(fastVal == 77, "immediate value received")
	fastConn.Disconnect()

	-- onAsync on both server and client
	local asyncSrvGot = 0
	local asyncCliGot = 0
	local asyncSrvConn = server.U8.onAsync(function(_p, v)
		asyncSrvGot += v
	end)
	local asyncCliConn = client1.Fast.onAsync(function(v)
		asyncCliGot += v
	end)
	client1.U8.send(19)
	client1.flush()
	server.Fast.send(p1, 23)
	pump()
	check(asyncSrvGot == 19 and asyncCliGot == 23, `onAsync mismatch ({asyncSrvGot}/{asyncCliGot})`)
	asyncSrvConn.Disconnect()
	asyncCliConn.Disconnect()

	-- Real frame-atomicity test: valid serialized U8 prefix + invalid/truncated trailing event -> 0 callbacks!
	local u8Count = 0
	local u8Conn = server.U8.on(function(_p, _v)
		u8Count += 1
	end)
	client1.U8.send(99)
	client1.flush()
	check(#wirePackets == 1, "captured valid U8 frame")
	local validU8 = wirePackets[1].data
	table.clear(wirePackets)

	-- Append invalid event ID byte 240 after valid U8 event
	local badTrailId = buffer.create(buffer.len(validU8) + 1)
	buffer.copy(badTrailId, 0, validU8, 0, buffer.len(validU8))
	buffer.writeu8(badTrailId, buffer.len(validU8), 240)
	sRecv(p1, badTrailId, false)
	check(u8Count == 0, "valid U8 prefix + invalid trailing ID must invoke 0 callbacks")

	-- Append truncated valid U8 event (ID byte only, missing u8 payload)
	local badTrunc = buffer.create(buffer.len(validU8) + 1)
	buffer.copy(badTrunc, 0, validU8, 0, buffer.len(validU8))
	buffer.writeu8(badTrunc, buffer.len(validU8), buffer.readu8(validU8, 0))
	sRecv(p1, badTrunc, false)
	check(u8Count == 0, "valid U8 prefix + truncated trailing event must invoke 0 callbacks")

	-- Non-canonical 3-byte ID (255, 1, 0) rejected by server
	local nonCanonId = buffer.create(4)
	buffer.writeu8(nonCanonId, 0, 255)
	buffer.writeu16(nonCanonId, 1, 1)
	buffer.writeu8(nonCanonId, 3, 42)
	sRecv(p1, nonCanonId, false)
	check(u8Count == 0, "non-canonical 3-byte ID (255, 1, 0) rejected by server")
	u8Conn.Disconnect()

	-- Re-entrant Disconnect() of listener #1 inside its callback while listener #2 is registered (SERVER)
	local srvL1, srvL2 = 0, 0
	local srvC1: Ion.Connection
	srvC1 = server.U8.on(function(_p, _v)
		srvL1 += 1
		srvC1.Disconnect()
	end)
	local srvC2 = server.U8.on(function(_p, _v)
		srvL2 += 1
	end)
	client1.U8.send(5)
	client1.flush()
	pump()
	check(srvL1 == 1 and srvL2 == 1, `server re-entrant Disconnect must still fire listener #2 ({srvL1}/{srvL2})`)
	client1.U8.send(6)
	client1.flush()
	pump()
	check(srvL1 == 1 and srvL2 == 2, `server disconnected listener #1 must not fire again ({srvL1}/{srvL2})`)
	srvC2.Disconnect()

	-- Re-entrant Disconnect() of listener #1 inside its callback while listener #2 is registered (CLIENT)
	local cliL1, cliL2 = 0, 0
	local cliC1: Ion.Connection
	cliC1 = client1.Score.on(function(_a, _b)
		cliL1 += 1
		cliC1.Disconnect()
	end)
	local cliC2 = client1.Score.on(function(_a, _b)
		cliL2 += 1
	end)
	server.Score.send(p1, 1, 2)
	server.flush()
	pump()
	check(cliL1 == 1 and cliL2 == 1, `client re-entrant Disconnect must still fire listener #2 ({cliL1}/{cliL2})`)
	server.Score.send(p1, 3, 4)
	server.flush()
	pump()
	check(cliL1 == 1 and cliL2 == 2, `client disconnected listener #1 must not fire again ({cliL1}/{cliL2})`)
	cliC2.Disconnect()

	-- Client one-shot Disconnect() on message #1 of a 3-message same-ID batch: #2 and #3 MUST NOT fire!
	local batchHits = 0
	local oneShot: Ion.Connection
	oneShot = client1.Score.on(function(_a, _b)
		batchHits += 1
		oneShot.Disconnect()
	end)
	server.Score.send(p1, 1, 10)
	server.Score.send(p1, 2, 20)
	server.Score.send(p1, 3, 30)
	server.flush()
	pump()
	check(batchHits == 1, `client one-shot Disconnect mid-batch expected 1 hit, got {batchHits}`)

	-- Throwing sync server listener must NOT break subsequent valid frames or leak scratch state!
	local afterThrow = 0
	local throwConn = server.U8.on(function(_p, v)
		if v == 13 then
			error("sync listener boom")
		end
		afterThrow += v
	end)
	client1.U8.send(13)
	client1.flush()
	pcall(pump)
	table.clear(wirePackets)
	client1.U8.send(42)
	client1.flush()
	pump()
	check(afterThrow == 42, `throwing sync server listener broke subsequent frame (afterThrow={afterThrow})`)
	throwConn.Disconnect()

	-- Unreliable 900 B exact limit & 901 B one-over rejection + Reliable 65536 B exact limit & 65537 B rejection
	local lastLossyLen = 0
	local lossyConn = server.LossyBlob.on(function(_p, buf)
		lastLossyLen = buffer.len(buf)
	end)
	-- 1B event ID + 2B u16 len + 897B payload = 900B exact!
	client1.LossyBlob.send(buffer.create(897))
	client1.flush()
	check(#wirePackets == 1 and wirePackets[1].lossy == true and buffer.len(wirePackets[1].data) == 900, "unreliable exact 900B packet")
	pump()
	check(lastLossyLen == 897, "unreliable exact 900B delivered")
	expectErr(function()
		client1.LossyBlob.send(buffer.create(898)) -- 901B > 900B!
	end, "unreliable 901B rejected")
	lossyConn.Disconnect()

	local lastBigLen = 0
	local bigConn = server.BigBlob.on(function(_p, buf)
		lastBigLen = buffer.len(buf)
	end)
	-- 1B event ID + 2B u16 len + 65533B payload = 65536B exact!
	client1.BigBlob.send(buffer.create(65533))
	client1.flush()
	check(#wirePackets == 1 and buffer.len(wirePackets[1].data) == 65536, "reliable exact 65536B packet")
	pump()
	check(lastBigLen == 65533, "reliable exact 65536B delivered")
	expectErr(function()
		client1.BigBlob.send(buffer.create(65534)) -- 65537B > 65536B!
	end, "reliable 65537B rejected")
	bigConn.Disconnect()

	-- RPC success, error propagation, oversized error string (>1024 B clamped), unhandled RPC,
	-- oversized reply (>65536 B rejected), and cancelled coroutine safety!
	server.Lookup.handle(function(_p, id)
		if id == 99 then
			error("boom")
		elseif id == 101 then
			error(string.rep("E", 2048))
		end
		return id % 2 == 0
	end)
	server.HugeRpc.handle(function(_p, mode)
		if mode == 0 then
			return buffer.create(65530) -- 1B id + 2B qid + 1B status + 2B u16 len + 65530B = 65536B exact!
		end
		return buffer.create(65531) -- 65537B > 65536B!
	end)

	local function runRpc(fn: () -> any): (boolean, any)
		local done, okRes, valRes = false, false, nil :: any
		local co = coroutine.create(function()
			okRes, valRes = pcall(fn)
			done = true
		end)
		local started, startErr = coroutine.resume(co)
		check(started, `rpc coroutine start failed: {tostring(startErr)}`)
		pump()
		check(done, "rpc coroutine completed after pump")
		return okRes, valRes
	end

	local ok1, res1 = runRpc(function()
		return client1.Lookup.call(42, 0)
	end)
	check(ok1 and res1 == true, `rpc success mismatch: {tostring(res1)}`)

	local ok2, err2 = runRpc(function()
		return client1.Lookup.call(99, 0)
	end)
	check(not ok2 and string.find(tostring(err2), "boom", 1, true) ~= nil, `rpc error propagation failed: {tostring(err2)}`)

	local ok3, err3 = runRpc(function()
		return client1.Lookup.call(101, 0)
	end)
	local err3Str = tostring(err3)
	check(not ok3 and string.find(err3Str, "EEEE", 1, true) ~= nil and #err3Str < 1200, `oversized rpc error not clamped cleanly (len={#err3Str})`)

	local ok4, err4 = runRpc(function()
		return client1.NoHandler.call(1, 0)
	end)
	check(not ok4 and err4 ~= nil, "unhandled rpc returned clean error")

	local ok5, res5 = runRpc(function()
		return client1.HugeRpc.call(0, 0)
	end)
	check(ok5 and type(res5) == "buffer" and buffer.len(res5) == 65530, `exact 65536B rpc reply failed: {tostring(res5)}`)

	local ok6, err6 = runRpc(function()
		return client1.HugeRpc.call(1, 0)
	end)
	check(not ok6 and err6 ~= nil, "oversized >65536B rpc reply rejected cleanly")

	-- Cancelled coroutine awaiting rpc.call() must NOT crash client receive or destroy()!
	local cancelledCo = coroutine.create(function()
		client1.Lookup.call(42, 0)
	end)
	local cOk, cErr = coroutine.resume(cancelledCo)
	check(cOk, `cancelled rpc start: {tostring(cErr)}`)
	coroutine.close(cancelledCo)
	pump() -- reply arrives for closed coroutine -> must not crash!
	check(true, "reply for cancelled rpc coroutine did not crash client receive")

	-- Client net.destroy() on message #1 of a 3-message same-ID batch: #2 and #3 MUST NOT fire!
	local destroyHits = 0
	client2.Score.on(function(_a, _b)
		destroyHits += 1
		client2.destroy()
	end)
	server.Score.send(p2, 1, 1)
	server.Score.send(p2, 2, 2)
	server.Score.send(p2, 3, 3)
	server.flush()
	pump()
	check(destroyHits == 1, `client destroy mid-batch expected 1 hit, got {destroyHits}`)

	-- Stats check
	local st = server.stats()
	check(st.Ping.received == 1 and st.Move.received == 2 and st.Score.sent >= 5, "stats counters accurate")

	-- Pending cancelled rpc coroutine during client1.destroy() must NOT crash!
	local cancelledOnDestroy = coroutine.create(function()
		client1.Lookup.call(42, 0)
	end)
	local cdOk = coroutine.resume(cancelledOnDestroy)
	check(cdOk, "started second rpc before destroy")
	coroutine.close(cancelledOnDestroy)
	table.clear(wirePackets)
	client1.destroy()
	client2.destroy()
	server.destroy()

	-- Calling sendExcept after destroy() with 1 excluded player MUST error (even when roster == { excluded })!
	roster = { p1 }
	expectErr(function()
		server.Score.sendExcept(p1, 1, 2)
	end, "sendExcept after destroy with 1 excluded player must error")
end

-- 10. Default {} Ion.net options (trust-on-send) & Pinned IDs (1-byte & 3-byte extended IDs)
do
	local p1 = { Name = "P1" } :: any
	local sRecv: any, cRecv: any
	local pkts: { { data: buffer, fromServer: boolean } } = {}
	local function mkT(isServer: boolean)
		return function(_name: string, _sig: string, _timeout: number, receive: any)
			if isServer then
				sRecv = receive
			else
				cRecv = receive
			end
			return {
				server = isServer,
				activePeers = if isServer then { [p1] = true } else nil,
				players = function()
					return { p1 }
				end,
				isPlayer = function(p: any)
					return p == p1
				end,
				send = function(_player: any, data: buffer, _lossy: boolean)
					table.insert(pkts, { data = data, fromServer = isServer })
				end,
				close = function() end,
			}
		end
	end

	local pinSchema = {
		PinnedHigh = Ion.toServer(Ion.u8, { id = 300 }), -- 3-byte extended ID!
		PinnedLow = Ion.toServer(Ion.u8, { id = 5 }),
		Auto = Ion.toClient(Ion.u16),
	}
	local srv = Ion.net("PinnedDefault", pinSchema, {}, mkT(true))
	local cli = Ion.net("PinnedDefault", pinSchema, {}, mkT(false))

	local gotHigh, gotLow, gotAuto = 0, 0, 0
	srv.PinnedHigh.on(function(_p, v)
		gotHigh = v
	end)
	srv.PinnedLow.on(function(_p, v)
		gotLow = v
	end)
	cli.Auto.on(function(v)
		gotAuto = v
	end)

	cli.PinnedHigh.send(111)
	cli.PinnedLow.send(22)
	cli.flush()
	srv.Auto.send(p1, 4321)
	srv.flush()
	for _, pkt in pkts do
		if pkt.fromServer then
			cRecv(nil, pkt.data, false)
		else
			sRecv(p1, pkt.data, false)
		end
	end
	check(gotHigh == 111 and gotLow == 22 and gotAuto == 4321, `default opts + pinned IDs mismatch ({gotHigh}/{gotLow}/{gotAuto})`)
	cli.destroy()
	srv.destroy()

	-- Duplicate pinned IDs must fail before opening
	expectErr(function()
		Ion.net("DupPin", {
			A = Ion.toServer(Ion.u8, { id = 7 }),
			B = Ion.toServer(Ion.u8, { id = 7 }),
		}, {}, mkT(true))
	end, "duplicate pinned ID rejected")
end

-- 11. Wire v0.2 254 batch opcode, onBatch/fallback, onView, decodeEach/decodeEachSafe, resumable pcall, bindDelta
do
	local p1 = { Name = "P1", UserId = 101 } :: any
	local p2 = { Name = "P2", UserId = 202 } :: any
	local roster = { p1, p2 }
	local sRecv: any, c1Recv: any, c2Recv: any
	local pkts: { { to: any, data: buffer, lossy: boolean, fromServer: boolean } } = {}
	local function mkT(isServer: boolean, clientIdx: number?)
		return function(_name: string, _sig: string, _timeout: number, receive: any)
			if isServer then
				sRecv = receive
			elseif clientIdx == 1 then
				c1Recv = receive
			else
				c2Recv = receive
			end
			return {
				server = isServer,
				activePeers = if isServer then { [p1] = true, [p2] = true } else nil,
				players = function()
					return roster
				end,
				isPlayer = function(p: any)
					return p == p1 or p == p2
				end,
				send = function(player: any, data: buffer, lossy: boolean)
					table.insert(pkts, { to = player, data = data, lossy = lossy, fromServer = isServer })
				end,
				close = function() end,
			}
		end
	end
	local function pump()
		local snap = table.clone(pkts)
		table.clear(pkts)
		for _, pkt in snap do
			if pkt.fromServer then
				if pkt.to == p1 then
					c1Recv(nil, pkt.data, pkt.lossy)
				elseif pkt.to == p2 then
					c2Recv(nil, pkt.data, pkt.lossy)
				else
					c1Recv(nil, pkt.data, pkt.lossy)
					c2Recv(nil, pkt.data, pkt.lossy)
				end
			else
				sRecv(pkt.to or p1, pkt.data, pkt.lossy)
			end
		end
	end

	local Unit = Ion.struct({ id = Ion.u16, x = Ion.f32, hp = Ion.u8 })
	local UnitArr = Ion.array(Unit, 128)
	local UnitSoA = Ion.soa(Unit, { max = 128, delta = { "id" } })
	local UnitKeyed = Ion.keyedArray("id", Unit, 128)
	local UnitDelta = Ion.delta(UnitKeyed)

	-- decodeEach & atomic decodeEachSafe on array(struct) and soa(struct)
	local rows = {
		{ id = 10, x = 1.5, hp = 90 },
		{ id = 20, x = -2.25, hp = 75 },
		{ id = 30, x = 4.0, hp = 50 },
	}
	local arrBuf = Ion.encode(UnitArr, rows)
	local seenArr = 0
	local firstViewRef: any = nil
	local sameViewRef = true
	Ion.decodeEach(UnitArr, arrBuf, function(i: number, view: any)
		seenArr += 1
		if firstViewRef == nil then
			firstViewRef = view
		elseif view ~= firstViewRef then
			sameViewRef = false
		end
		check(view.id == rows[i].id and view.hp == rows[i].hp, `decodeEach(array) mismatch at {i}`)
	end)
	check(seenArr == 3 and sameViewRef, "decodeEach(array) must reuse single view table across all 3 items")

	local soaBuf = Ion.encode(UnitSoA, rows)
	local seenSoA = 0
	firstViewRef = nil
	sameViewRef = true
	Ion.decodeEach(UnitSoA, soaBuf, function(i: number, view: any)
		seenSoA += 1
		if firstViewRef == nil then
			firstViewRef = view
		elseif view ~= firstViewRef then
			sameViewRef = false
		end
		check(view.id == rows[i].id and view.hp == rows[i].hp, `decodeEach(soa) mismatch at {i}`)
	end)
	check(seenSoA == 3 and sameViewRef, "decodeEach(soa) must reuse single view table across all 3 items")

	-- Atomic decodeEachSafe: truncated array/SoA must invoke 0 callbacks!
	local leakedView = 0
	local okArrSafe, errArrSafe = Ion.decodeEachSafe(UnitArr, buffer.create(buffer.len(arrBuf) - 1), function()
		leakedView += 1
	end)
	check(not okArrSafe and errArrSafe ~= nil and leakedView == 0, "decodeEachSafe(array) must be atomic with 0 leaks")

	local truncSoA = buffer.create(buffer.len(soaBuf) - 2)
	buffer.copy(truncSoA, 0, soaBuf, 0, buffer.len(truncSoA))
	local okSoaSafe, errSoaSafe = Ion.decodeEachSafe(UnitSoA, truncSoA, function()
		leakedView += 1
	end)
	check(not okSoaSafe and errSoaSafe ~= nil and leakedView == 0, "decodeEachSafe(soa) must be atomic with 0 leaks")

	-- Delta aligned-order fast path (identical, partial diff, out-of-order add/remove)
	local rowsSame = {
		{ id = 10, x = 1.5, hp = 90 },
		{ id = 20, x = -2.25, hp = 75 },
		{ id = 30, x = 4.0, hp = 50 },
	}
	local dNoop = UnitDelta:encode(rows, rowsSame)
	local patchedNoop = UnitDelta:decode(rows, dNoop)
	check(#patchedNoop == 3 and patchedNoop[2].hp == 75, "delta aligned noop mismatch")

	local rowsMod = {
		{ id = 10, x = 1.5, hp = 90 },
		{ id = 20, x = -2.25, hp = 60 },
		{ id = 30, x = 8.0, hp = 50 },
	}
	local dMod = UnitDelta:encode(rows, rowsMod)
	local patchedMod = UnitDelta:decode(rows, dMod)
	check(#patchedMod == 3 and patchedMod[2].hp == 60 and patchedMod[3].x == 8.0, "delta aligned partial diff mismatch")

	local rowsReord = {
		{ id = 30, x = 8.0, hp = 50 },
		{ id = 40, x = 9.0, hp = 100 },
	}
	local dReord = UnitDelta:encode(rowsMod, rowsReord)
	local patchedReord = UnitDelta:decode(rowsMod, dReord)
	check(#patchedReord == 2 and patchedReord[1].id == 30 and patchedReord[2].id == 40, "delta reorder+add/remove mismatch")

	-- Network v0.2: sendMany/broadcastMany/onBatch + fallback + onView + resumable pcall + hostile 254 frames
	local v21Schema = {
		Nums = Ion.toServer(Ion.u16),
		BigStr = Ion.toServer(Ion.str(1024)),
		Hit = Ion.toClient(Ion.u16),
		FrameArr = Ion.toClient(UnitArr),
		FrameSoA = Ion.toClient(UnitSoA),
		Ping = Ion.toServer(Ion.u8),
	}
	local srv = Ion.net("V21Test", v21Schema, { validate = true, stats = true }, mkT(true))
	local cli1 = Ion.net("V21Test", v21Schema, { validate = true, stats = true }, mkT(false, 1))
	local cli2 = Ion.net("V21Test", v21Schema, { validate = true, stats = true }, mkT(false, 2))

	-- Server onBatch receives exact array via 254 batch opcode
	local gotSrvBatch: { number } = {}
	local bConn = srv.Nums.onBatch(function(_p, items)
		for _, v in items do
			table.insert(gotSrvBatch, v)
		end
	end)
	cli1.Nums.sendMany({ 11, 22, 33, 44 })
	cli1.flush()
	check(#pkts == 1 and buffer.readu8(pkts[1].data, 0) == 254, "sendMany must emit 254 batch opcode")
	pump()
	check(#gotSrvBatch == 4 and gotSrvBatch[1] == 11 and gotSrvBatch[4] == 44, "server onBatch delivery mismatch")
	bConn.Disconnect()

	-- Fallback: when no onBatch is registered, 254 batch transparently invokes on() listeners per item!
	local gotFallback: { number } = {}
	local fbConn = srv.Nums.on(function(_p, v)
		table.insert(gotFallback, v)
	end)
	cli1.Nums.sendMany({ 5, 6, 7 })
	cli1.flush()
	pump()
	check(#gotFallback == 3 and gotFallback[1] == 5 and gotFallback[3] == 7, "254 batch fallback to on() mismatch")

	-- Variable-payload sendMany spanning multiple 64 KiB packets!
	local bigBatchCount = 0
	local bigConn = srv.BigStr.onBatch(function(_p, items)
		bigBatchCount += #items
	end)
	local bigList = table.create(140)
	local chunkStr = string.rep("x", 600)
	for i = 1, 140 do
		bigList[i] = chunkStr
	end
	cli1.BigStr.sendMany(bigList)
	cli1.flush()
	check(#pkts >= 2, `large sendMany must split cleanly across packets (got {#pkts})`)
	pump()
	check(bigBatchCount == 140, `multi-packet sendMany lost items ({bigBatchCount}/140)`)
	bigConn.Disconnect()

	-- Client broadcastMany + onBatch + on() fallback
	local c1Batch, c2Items = 0, 0
	cli1.Hit.onBatch(function(items)
		c1Batch += #items
	end)
	cli2.Hit.on(function(_v)
		c2Items += 1
	end)
	srv.Hit.broadcastMany({ 100, 200, 300 })
	srv.flush()
	pump()
	check(c1Batch == 3 and c2Items == 3, `broadcastMany client delivery mismatch ({c1Batch}/{c2Items})`)

	-- Client onView zero-alloc delivery on array(struct) and soa(struct)
	local viewArrSum, viewSoaSum = 0, 0
	cli1.FrameArr.onView(function(_i, row)
		viewArrSum += row.id
	end)
	cli1.FrameSoA.onView(function(_i, row)
		viewSoaSum += row.id
	end)
	srv.FrameArr.send(p1, rows)
	srv.FrameSoA.send(p1, rows)
	srv.flush()
	pump()
	check(viewArrSum == 60 and viewSoaSum == 60, `client onView mismatch ({viewArrSum}/{viewSoaSum})`)

	-- Hostile 254 batch packets on server must reject atomically with 0 leaks!
	local beforeFb = #gotFallback
	-- (a) empty batch count=0: [254][Nums.id][0]
	cli1.Nums.send(1)
	cli1.flush()
	local numsId = buffer.readu8(pkts[1].data, 0)
	table.clear(pkts)
	local badEmpty = buffer.create(3)
	buffer.writeu8(badEmpty, 0, 254)
	buffer.writeu8(badEmpty, 1, numsId)
	buffer.writeu8(badEmpty, 2, 0)
	sRecv(p1, badEmpty, false)
	-- (b) nested 254: [254][254][1]
	local badNest = buffer.create(3)
	buffer.writeu8(badNest, 0, 254)
	buffer.writeu8(badNest, 1, 254)
	buffer.writeu8(badNest, 2, 1)
	sRecv(p1, badNest, false)
	-- (c) non-canonical 255 + id < 254 inside 254: [254][255][1][0][1][0][0]
	local badNonCanon = buffer.create(7)
	buffer.writeu8(badNonCanon, 0, 254)
	buffer.writeu8(badNonCanon, 1, 255)
	buffer.writeu16(badNonCanon, 2, 1)
	buffer.writeu8(badNonCanon, 4, 1)
	sRecv(p1, badNonCanon, false)
	-- (d) valid prefix + truncated 254 count bomb -> 0 callbacks!
	local badBomb = buffer.create(7)
	buffer.writeu8(badBomb, 0, numsId)
	buffer.writeu16(badBomb, 1, 777)
	buffer.writeu8(badBomb, 3, 254)
	buffer.writeu8(badBomb, 4, numsId)
	buffer.writeu8(badBomb, 5, 50) -- claims 50 u16s, only 1 byte follows
	buffer.writeu8(badBomb, 6, 0)
	sRecv(p1, badBomb, false)
	check(#gotFallback == beforeFb, `hostile 254 packets leaked {#gotFallback - beforeFb} callbacks`)
	fbConn.Disconnect()

	-- Outer resumable pcall server dispatch: throwing on message #1 of 5 must still deliver #2..#5 and release scratch!
	local pingDelivered: { number } = {}
	local pingConn = srv.Ping.on(function(_p, v)
		if v == 1 then
			error("intentional listener fault")
		end
		table.insert(pingDelivered, v)
	end)
	for i = 1, 5 do
		cli1.Ping.send(i)
	end
	cli1.flush()
	pump()
	check(#pingDelivered == 4 and pingDelivered[1] == 2 and pingDelivered[4] == 5, "resumable pcall must deliver remaining messages after throw")
	-- Subsequent packet proves scratchInUse was cleanly released
	cli1.Ping.send(9)
	cli1.flush()
	pump()
	check(#pingDelivered == 5 and pingDelivered[5] == 9, "resumable pcall must release scratch for subsequent packets")
	pingConn.Disconnect()

	cli1.destroy()
	cli2.destroy()
	srv.destroy()
end

-- 12. Optional 3-Layer Parallel Luau (portable mock-Actor verification)
do
	local function makeMockActor()
		local topics: { [string]: { (...any) -> () } } = {}
		local attrs: { [string]: any } = {}
		local act: any = {}
		function act:BindToMessageParallel(topic: string, fn: (...any) -> ())
			local list = topics[topic]
			if list == nil then
				list = {}
				topics[topic] = list
			end
			table.insert(list, fn)
			return {
				Disconnect = function()
					local idx = table.find(list, fn)
					if idx ~= nil then
						table.remove(list, idx)
					end
				end,
			}
		end
		function act:SendMessage(topic: string, ...: any)
			local list = topics[topic]
			if list ~= nil then
				for i = 1, #list do
					list[i](...)
				end
			end
		end
		function act:SetAttribute(k: string, v: any)
			attrs[k] = v
		end
		function act:GetAttribute(k: string)
			return attrs[k]
		end
		return act
	end

	local parSchema = {
		Move = Ion.toServer(Ion.u16, Ion.f32, { unreliable = true, parallel = true }),
		Input = Ion.toServer(Ion.u8, { parallel = true }),
		State = Ion.toClient(Ion.u16, { parallel = true }),
		Chat = Ion.toServer(Ion.str(64)),
	}

	-- Layer 1: frameCodec encode/encodeMany/decode/decodeSafe + sharded outbox
	local fc = Ion.frameCodec(parSchema)
	local moveFrame = fc.Move.encode(42, 3.5)
	local mId, mVal = fc.Move.decode(moveFrame)
	check(mId == 42 and mVal == 3.5, "frameCodec multi-arg encode/decode mismatch")
	local batchFrame = fc.State.encodeMany({ 10, 20, 30 })
	check(buffer.readu8(batchFrame, 0) == 254, "frameCodec.encodeMany must emit 254 batch opcode")
	local decBatch, decErr = fc.State.decodeSafe(batchFrame)
	check(decErr == nil and type(decBatch) == "table" and #decBatch == 3 and decBatch[3] == 30, "frameCodec.decodeSafe batch mismatch")

	local outbox = Ion.createOutbox("UnitTestOutbox", 2)
	outbox.push(1, "p1", fc.State.encode(77), false)
	outbox.push(2, "p2", fc.State.encode(88), true)
	local drained = 0
	outbox.drain(function(_peer, buf, _lossy)
		drained += 1
		check(buffer.len(buf) > 0, "outbox drained non-empty frame")
	end)
	check(drained == 2, `outbox drain expected 2, got {drained}`)
	outbox.destroy()

	-- Layer 2 + 3: Actor pool + attachWorker (Server & Client) + parallel Transport routing + sendRaw/broadcastRaw
	local srvActors = { makeMockActor(), makeMockActor() }
	local cliActor = makeMockActor()
	local srvPool = Ion.createPool(srvActors, "SrvPar")
	local cliPool = Ion.createPool({ cliActor }, "CliPar")

	local p1 = { Name = "P1", UserId = 10 } :: any
	local p2 = { Name = "P2", UserId = 11 } :: any
	check(srvPool.shardFor(p1) ~= srvPool.shardFor(p2), "deterministic UserId sharding must spread adjacent IDs across 2 shards")

	local srvWorkerMoves = 0
	local srvWorkerInputs: { number } = {}
	local srvWorkerRemoved: { any } = {}
	local workerOutbox = Ion.createOutbox("FanoutTest", 2)
	local srvWorkerConns = {}
	for i = 1, 2 do
		srvWorkerConns[i] = Ion.attachWorker(parSchema, {
			name = "SrvPar",
			actor = srvActors[i],
			workerIndex = i,
			isServer = true,
			outbox = workerOutbox,
			on = {
				Move = function(_player, id, speed)
					if id == 7 and speed == 2.5 then
						srvWorkerMoves += 1
					end
				end,
				Input = function(_player, b)
					table.insert(srvWorkerInputs, b)
				end,
			},
			fanout = function(ctx, worldBuf, players)
				if players ~= nil then
					local tick = buffer.readu16(worldBuf, 0)
					for _, pl in players do
						ctx.emit(pl, ctx.frames.State.encode(tick), false)
					end
				end
			end,
			onRemove = function(_ctx, key)
				table.insert(srvWorkerRemoved, key)
			end,
		})
	end

	local cliWorkerStates: { number } = {}
	local cliWorkerConn = Ion.attachWorker(parSchema, {
		name = "CliPar",
		actor = cliActor,
		workerIndex = 1,
		isServer = false,
		on = {
			State = function(v)
				table.insert(cliWorkerStates, v)
			end,
		},
	})

	-- Custom mock transport supporting parallelOpts (6th arg to Transport.open)
	local sRecv: any, cRecv: any, sParRecv: any, cParRecv: any
	local pkts: { { to: any, data: buffer, lossy: boolean, fromServer: boolean, par: boolean } } = {}
	local leaveCb: ((any) -> ())? = nil
	local function mkParT(isServer: boolean)
		return function(_name: string, _sig: string, _timeout: number, receive: any, _onFlush: any, parallelOpts: any)
			if isServer then
				sRecv = receive
				if parallelOpts ~= nil then
					sParRecv = parallelOpts.onParallelReceive
				end
			else
				cRecv = receive
				if parallelOpts ~= nil then
					cParRecv = parallelOpts.onParallelReceive
				end
			end
			return {
				server = isServer,
				activePeers = if isServer then { [p1] = true, [p2] = true } else nil,
				players = function()
					return { p1, p2 }
				end,
				isPlayer = function(p: any)
					return p == p1 or p == p2
				end,
				onLeave = if isServer
					then function(cb: (any) -> ())
						leaveCb = cb
					end
					else nil,
				send = function(player: any, data: buffer, lossy: boolean)
					table.insert(pkts, { to = player, data = data, lossy = lossy, fromServer = isServer, par = false })
				end,
				sendParallel = function(player: any, data: buffer, lossy: boolean)
					table.insert(pkts, { to = player, data = data, lossy = lossy, fromServer = isServer, par = true })
				end,
				close = function() end,
			}
		end
	end
	local function pumpPar()
		local snap = table.clone(pkts)
		table.clear(pkts)
		for _, pkt in snap do
			if pkt.fromServer then
				if pkt.par then
					cParRecv(nil, pkt.data, pkt.lossy)
				else
					cRecv(nil, pkt.data, pkt.lossy)
				end
			else
				if pkt.par then
					sParRecv(p1, pkt.data, pkt.lossy)
				else
					sRecv(p1, pkt.data, pkt.lossy)
				end
			end
		end
	end

	local srv = Ion.net("ParNet", parSchema, { validate = true, parallel = srvPool }, mkParT(true))
	local cli = Ion.net("ParNet", parSchema, { validate = true, parallel = cliPool }, mkParT(false))
	check(sParRecv ~= nil and cParRecv ~= nil, "parallel channels must register parallel remote receivers")

	-- Client sends parallel unreliable Move & parallel reliable Input -> routes via sendParallel -> worker Actor!
	cli.Move.send(7, 2.5)
	cli.Input.send(99)
	cli.flush()
	check(#pkts == 2 and pkts[1].par and pkts[2].par, "parallel channels must route over sendParallel")
	pumpPar()
	check(srvWorkerMoves == 1 and #srvWorkerInputs == 1 and srvWorkerInputs[1] == 99, "server parallel worker did not decode inbound frames")

	-- Hostile truncated packet on server parallel worker must be atomic (0 leaks)!
	local badPar = buffer.create(3)
	buffer.writeu8(badPar, 0, fc.Input.id)
	buffer.writeu8(badPar, 1, 55)
	buffer.writeu8(badPar, 2, fc.Input.id) -- missing trailing u8 payload!
	sParRecv(p1, badPar, false)
	check(#srvWorkerInputs == 1, "server parallel worker must reject malformed frames atomically with 0 leaks")

	-- Fanout worker -> outbox -> sendRaw (with parallel=true) -> client parallel worker!
	local worldBuf = buffer.create(2)
	buffer.writeu16(worldBuf, 0, 1234)
	srvPool.dispatchFanout(worldBuf, { { p1 }, { p2 } })
	workerOutbox.drain(function(peer, frameBuf, lossy)
		srv.sendRaw(peer, frameBuf, lossy, true)
	end)
	pumpPar()
	check(#cliWorkerStates == 2 and cliWorkerStates[1] == 1234, `client parallel worker fanout mismatch ({#cliWorkerStates})`)

	-- broadcastRaw reaches client parallel worker
	srv.broadcastRaw(fc.State.encode(5678), false, true)
	pumpPar()
	check(#cliWorkerStates == 3 and cliWorkerStates[3] == 5678, "broadcastRaw parallel delivery mismatch")

	-- onLeave forwards to parallel pool removePlayer
	if leaveCb ~= nil then
		leaveCb(p1)
	end
	check(#srvWorkerRemoved == 1 and srvWorkerRemoved[1] == p1, "onLeave must forward removePlayer to worker pool")

	for i = 1, 2 do
		srvWorkerConns[i].Disconnect()
	end
	cliWorkerConn.Disconnect()
	workerOutbox.destroy()
	cli.destroy()
	srv.destroy()
	srvPool.destroy()
	cliPool.destroy()
end

-- 15. Runtime regression suite (decodeEachSafe, SoA NaN/Inf & colMode, >32-bit opt_bool, Delta safety, Network/Parallel contracts, checked encode)
do
	local Safety = require("../src/Safety")

	-- Helper in-memory server/client transport factory
	local function makeTestNet(isServer: boolean, recvOut: { fn: any })
		local p1 = { Name = "RegP1" } :: any
		local active: { [any]: boolean } = { [p1] = true }
		return function(_name: string, _sig: string, _timeout: number, receive: any)
			recvOut.fn = receive
			return {
				server = isServer,
				activePeers = if isServer then active else nil,
				players = function()
					return { p1 }
				end,
				isPlayer = function(p: any)
					return active[p] == true
				end,
				send = function() end,
				sendParallel = function() end,
				dispatch = function(fn: any, ...: any)
					local co = coroutine.create(fn)
					local ok, err = coroutine.resume(co, ...)
					if not ok then
						error(err, 0)
					end
				end,
				close = function() end,
			}
		end, p1
	end

	-- 15.1 Ion.decodeEachSafe success path (count == N, err == nil, nextPos == len) + trailing garbage byte -> leaked == 0 on array & soa
	do
		local Item = Ion.struct({ id = Ion.u16, flag = Ion.bool })
		local Arr = Ion.array(Item, 16)
		local SoAItem = Ion.soa(Item, { max = 16 })
		local rows = { { id = 10, flag = true }, { id = 20, flag = false }, { id = 30, flag = true } }

		for _, pair in { { "array", Arr }, { "soa", SoAItem } } :: { { any } } do
			local label = pair[1] :: string
			local codec = pair[2]
			local buf = Ion.encode(codec, rows)
			local sum = 0
			local cnt, err, nextPos = Ion.decodeEachSafe(codec, buf, function(_i, r)
				sum += r.id
			end)
			check(cnt == 3 and err == nil and nextPos == buffer.len(buf) and sum == 60, `decodeEachSafe success path failed on {label}`)

			local badBuf = buffer.create(buffer.len(buf) + 1)
			buffer.copy(badBuf, 0, buf, 0, buffer.len(buf))
			buffer.writeu8(badBuf, buffer.len(buf), 0xEE)
			local leaked = 0
			local badCnt, badErr = Ion.decodeEachSafe(codec, badBuf, function()
				leaked += 1
			end)
			check(badCnt == nil and badErr ~= nil and leaked == 0, `decodeEachSafe trailing garbage leaked {leaked} on {label}`)
		end
	end

	-- 15.2 Ion.soa hostile NaN/Inf in f64 & vec2 fixed columns on server receive -> leaked == 0
	do
		local FloatSoA = Ion.soa(Ion.struct({ d = Ion.f64, v = Ion.vec2 }), { max = 8 })
		local sSchema = {
			Ping = Ion.toServer(Ion.u8),
			FSoA = Ion.toServer(FloatSoA),
		}
		local recvBox = { fn = nil :: any }
		local tFn, p1 = makeTestNet(true, recvBox)
		local srv = Ion.net("SoANaNNet", sSchema, { validate = true }, tFn)
		local fc = Ion.frameCodec(sSchema)
		local leaked = 0
		srv.Ping.on(function()
			leaked += 1
		end)
		srv.FSoA.on(function()
			leaked += 1
		end)

		local validPing = fc.Ping.encode(1)
		-- Fixed column order: size desc then key -> d(f64=8B) @1, v(vec2=8B) @9
		local baseSoA = buffer.create(1 + 8 + 8)
		buffer.writeu8(baseSoA, 0, 1)
		buffer.writef64(baseSoA, 1, 1.5)
		buffer.writef32(baseSoA, 9, 2.0)
		buffer.writef32(baseSoA, 13, 3.0)

		local function sendMutated(mutate: (buffer) -> (), label: string)
			local payload = buffer.create(buffer.len(baseSoA))
			buffer.copy(payload, 0, baseSoA, 0, buffer.len(baseSoA))
			mutate(payload)
			local pLen = buffer.len(validPing)
			local pkt = buffer.create(pLen + 1 + buffer.len(payload))
			buffer.copy(pkt, 0, validPing, 0, pLen)
			buffer.writeu8(pkt, pLen, fc.FSoA.id)
			buffer.copy(pkt, pLen + 1, payload, 0, buffer.len(payload))
			recvBox.fn(p1, pkt, false)
			check(leaked == 0, `SoA server receive leaked {leaked} on {label}`)
		end

		sendMutated(function(b)
			buffer.writef64(b, 1, 0 / 0)
		end, "f64 NaN")
		sendMutated(function(b)
			buffer.writef64(b, 1, math.huge)
		end, "f64 +Inf")
		sendMutated(function(b)
			buffer.writef32(b, 9, 0 / 0)
		end, "vec2 NaN")
		sendMutated(function(b)
			buffer.writef32(b, 13, -math.huge)
		end, "vec2 -Inf")
		srv.destroy()
	end

	-- 15.3 Ion.soa decodeEach/decodeEachSafe with keys[1] = opt(str(8)) and row 1 nil, plus error in decodeEach NOT flipping colMode
	do
		local OptFirstSoA = Ion.soa(Ion.struct({ a = Ion.opt(Ion.str(8)), z = Ion.u8 }), { max = 16 })
		local rows = { { z = 1 }, { a = "ok", z = 2 } }
		local buf = Ion.encode(OptFirstSoA, rows)

		local seenA: { any } = {}
		local seenZ: { number } = {}
		local nFast = Ion.decodeEach(OptFirstSoA, buf, function(i, r)
			seenA[i] = r.a
			seenZ[i] = r.z
		end)
		check(nFast == 2 and seenA[1] == nil and seenA[2] == "ok" and seenZ[1] == 1 and seenZ[2] == 2, "SoA decodeEach opt-first-col mismatch")

		local safeZ = 0
		local nSafe, errSafe = Ion.decodeEachSafe(OptFirstSoA, buf, function(i, r)
			check(if i == 1 then r.a == nil else r.a == "ok", "SoA decodeEachSafe opt-first-col value mismatch")
			safeZ += r.z
		end)
		check(errSafe == nil and nSafe == 2 and safeZ == 3, "SoA decodeEachSafe opt-first-col failed")

		-- Error inside decodeEach callback must NOT permanently flip colMode!
		local okThrow = pcall(function()
			Ion.decodeEach(OptFirstSoA, buf, function()
				error("callback boom", 0)
			end)
		end)
		check(not okThrow, "decodeEach callback error should propagate")
		local afterRows = Ion.decode(OptFirstSoA, buf)
		check(type(afterRows) == "table" and #afterRows == 2 and type(afterRows[1]) == "table" and afterRows[1].z == 1 and afterRows[2].a == "ok", "SoA colMode must remain row-mode after decodeEach error")
	end

	-- 15.4 Codecs.struct >32-bit header (headerBytes > 4) opt_bool decodeEach scratch reuse (row 1 true, row 2 nil -> row 2 gets nil!)
	do
		local bigHdrFields: { [string]: any } = {
			id = Ion.u8,
			zflag = Ion.opt(Ion.bool),
		}
		for i = 1, 33 do
			bigHdrFields[string.format("b%02d", i)] = Ion.bool
		end
		local BigHdrStruct = Ion.struct(bigHdrFields)
		check((BigHdrStruct :: any)._plan.headerBytes > 4, "expected BigHdrStruct headerBytes > 4")
		local BigHdrArr = Ion.array(BigHdrStruct, 8)
		local function makeRow(id: number, flag: boolean?): any
			local r: { [string]: any } = { id = id, zflag = flag }
			for i = 1, 33 do
				r[string.format("b%02d", i)] = (i % 2 == 0)
			end
			return r
		end
		local bigBuf = Ion.encode(BigHdrArr, { makeRow(1, true), makeRow(2, nil), makeRow(3, false) })

		local gotFast: { [number]: any } = {}
		Ion.decodeEach(BigHdrArr, bigBuf, function(i, r)
			gotFast[i] = if r.zflag == nil then "NIL" else r.zflag
		end)
		check(gotFast[1] == true and gotFast[2] == "NIL" and gotFast[3] == false, `>32-bit header decodeEach opt_bool leaked scratch: {tostring(gotFast[2])}`)

		local gotSafe: { [number]: any } = {}
		local nS, errS = Ion.decodeEachSafe(BigHdrArr, bigBuf, function(i, r)
			gotSafe[i] = if r.zflag == nil then "NIL" else r.zflag
		end)
		check(errS == nil and nS == 3 and gotSafe[1] == true and gotSafe[2] == "NIL" and gotSafe[3] == false, `>32-bit header decodeEachSafe opt_bool leaked scratch: {tostring(gotSafe[2])}`)
	end

	-- 15.5 Ion.delta keyedArray keyField mutation rejection, duplicate patch/add rejection, >32-field unchanged struct returns exact base ref
	do
		local Row = Ion.struct({ id = Ion.u8, v = Ion.u8 })
		local RowDelta = Ion.delta(Row)
		local KeyedDelta = Ion.delta(Ion.keyedArray("id", Row, 16))
		local base = { { id = 1, v = 10 }, { id = 2, v = 20 } }

		local function pushU8(w: any, v: number)
			local b = Cursor.ensure(w, 1)
			buffer.writeu8(b, w.pos, v)
			w.pos += 1
		end
		local function pushBuf(w: any, src: buffer)
			local n = buffer.len(src)
			local b = Cursor.ensure(w, n)
			buffer.copy(b, w.pos, src, 0, n)
			w.pos += n
		end

		-- keyField mutation inside patch
		local mutRow = RowDelta:encode(base[1], { id = 99, v = 10 })
		local wMut = Cursor.new(16)
		pushU8(wMut, 1)
		pushU8(wMut, 1)
		pushU8(wMut, 1)
		pushBuf(wMut, mutRow)
		local r1, e1 = KeyedDelta:decodeSafe(base, Cursor.finish(wMut))
		check(r1 == nil and e1 ~= nil, "Ion.delta keyedArray must reject keyField mutation in patch")

		-- Duplicate patch key
		local okPatch = RowDelta:encode(base[1], { id = 1, v = 77 })
		local wDupP = Cursor.new(32)
		pushU8(wDupP, 1)
		pushU8(wDupP, 2)
		for _ = 1, 2 do
			pushU8(wDupP, 1)
			pushBuf(wDupP, okPatch)
		end
		local r2, e2 = KeyedDelta:decodeSafe(base, Cursor.finish(wDupP))
		check(r2 == nil and e2 ~= nil, "Ion.delta keyedArray must reject duplicate patch key")

		-- Duplicate add key (existing + in-batch)
		local dupExisting = Ion.encode(Row, base[1])
		local wDupA1 = Cursor.new(16)
		pushU8(wDupA1, 2)
		pushU8(wDupA1, 1)
		pushBuf(wDupA1, dupExisting)
		local r3, e3 = KeyedDelta:decodeSafe(base, Cursor.finish(wDupA1))
		check(r3 == nil and e3 ~= nil, "Ion.delta keyedArray must reject duplicate add key (existing)")

		local freshRow = Ion.encode(Row, { id = 9, v = 5 })
		local wDupA2 = Cursor.new(16)
		pushU8(wDupA2, 2)
		pushU8(wDupA2, 2)
		for _ = 1, 2 do
			pushBuf(wDupA2, freshRow)
		end
		local r4, e4 = KeyedDelta:decodeSafe(base, Cursor.finish(wDupA2))
		check(r4 == nil and e4 ~= nil, "Ion.delta keyedArray must reject duplicate add key (in-batch)")

		-- >32-field unchanged struct returns exact base reference (zero-clone)
		local wFields: { [string]: any } = {}
		local wBase: { [string]: number } = {}
		local wSame: { [string]: number } = {}
		for i = 1, 36 do
			local k = string.format("f%02d", i)
			wFields[k] = Ion.u8
			wBase[k] = i
			wSame[k] = i
		end
		local WideD = Ion.delta(Ion.struct(wFields))
		local zeroBuf = WideD:encode(wBase, wSame)
		local decFast = WideD:decode(wBase, zeroBuf)
		local decSafe, decErr = WideD:decodeSafe(wBase, zeroBuf)
		check(decFast == wBase and decErr == nil and decSafe == wBase, ">32-field unchanged struct delta must return exact base reference")
	end

	-- 15.6 Ion.net stale compiled.signature, parallel=false, DeltaCodec & typo'd settings rejection, Plan.struct DeltaCodec, reserved sendRaw/broadcastRaw
	do
		local Simple = Ion.struct({ id = Ion.u8 })
		local SimpleDelta = Ion.delta(Simple)

		-- splitArgsAndSettings & Ion.rpc rejecting DeltaCodec and typo'd settings
		expectErr(function()
			Ion.toServer(SimpleDelta :: any)
		end, "toServer must reject DeltaCodec")
		expectErr(function()
			Ion.toClient(SimpleDelta :: any)
		end, "toClient must reject DeltaCodec")
		expectErr(function()
			Ion.toServer(Ion.u8, { unrelaible = true } :: any)
		end, "toServer must reject typo'd setting unrelaible")
		expectErr(function()
			Ion.rpc(SimpleDelta :: any, Ion.u8)
		end, "rpc must reject DeltaCodec request")
		expectErr(function()
			Ion.rpc(Ion.u8, SimpleDelta :: any)
		end, "rpc must reject DeltaCodec response")
		expectErr(function()
			Ion.rpc(Ion.u8, Ion.u8, { unrelaible = true } :: any)
		end, "rpc must reject typo'd setting")
		expectErr(function()
			Ion.struct({ d = SimpleDelta :: any })
		end, "Ion.struct must reject DeltaCodec field")

		-- Reserved sendRaw / broadcastRaw channel names rejected
		local dummyRecv = { fn = nil :: any }
		local dummyT = makeTestNet(true, dummyRecv)
		expectErr(function()
			Ion.net("BadName1", { sendRaw = Ion.toServer(Ion.u8) }, nil, dummyT)
		end, "channel name sendRaw must be rejected")
		expectErr(function()
			Ion.net("BadName2", { broadcastRaw = Ion.toServer(Ion.u8) }, nil, dummyT)
		end, "channel name broadcastRaw must be rejected")

		-- Stale compiled.signature rejected on BOTH parallel networks AND partial-compiled modules
		local parSchema = { Move = Ion.toServer(Ion.u8, { parallel = true }) }
		local plainSchema = { Ping = Ion.toServer(Ion.u8) }
		expectErr(function()
			Ion.net("StalePar", parSchema, { compiled = { signature = "ion:v2:stale" } :: any }, dummyT)
		end, "stale compiled.signature must fail on parallel network")
		expectErr(function()
			Ion.net("StalePartial", plainSchema, { compiled = { signature = "ion:v2:stale" } :: any }, dummyT)
		end, "stale compiled.signature must fail on partial-compiled module")

		-- parallel = false explicitly allowed
		local okParFalse = Ion.net("ParFalseNet", plainSchema, { parallel = false :: any }, dummyT)
		okParFalse.destroy()
		check(true, "Ion.net with parallel = false succeeded")
	end

	-- 15.7 itemsLeft DoS enforcement on coalesced 0-arg events in BOTH Network and Parallel.attachWorker
	do
		local zeroSchema = {
			Ping0 = Ion.toServer(),
			ParPing0 = Ion.toServer({ parallel = true }),
		}
		local recvBox = { fn = nil :: any }
		local tFn, p1 = makeTestNet(true, recvBox)
		local srv = Ion.net("ZeroFloodNet", zeroSchema, { validate = true }, tFn)
		local fc = Ion.frameCodec(zeroSchema)
		local netHits = 0
		srv.Ping0.on(function()
			netHits += 1
		end)

		local floodN = Safety.LIMITS.NET.maxItems + 16
		local wBatch = Cursor.new(16)
		do
			local b = Cursor.ensure(wBatch, 10)
			buffer.writeu8(b, 0, 254)
			buffer.writeu8(b, 1, fc.Ping0.id)
			wBatch.pos = Cursor.writeVarUint(b, 2, floodN)
		end
		recvBox.fn(p1, Cursor.finish(wBatch), false)
		check(netHits == 0, `Network coalesced 0-arg flood leaked {netHits}`)

		local repBuf = buffer.create(Safety.LIMITS.NET.maxItems + 5)
		buffer.fill(repBuf, 0, fc.Ping0.id)
		recvBox.fn(p1, repBuf, false)
		check(netHits == 0, `Network repeated 0-arg flood leaked {netHits}`)
		srv.destroy()

		-- Same on Parallel.attachWorker
		local topics: { [string]: (...any) -> () } = {}
		local fakeActor: any = {
			SendMessage = function(_self: any, topic: string, ...: any)
				local fn = topics[topic]
				if fn then
					fn(...)
				end
			end,
			BindToMessageParallel = function(_self: any, topic: string, fn: (...any) -> ())
				topics[topic] = fn
				return {
					Disconnect = function()
						topics[topic] = nil
					end,
				}
			end,
		}
		local workerHits = 0
		local wConn = Ion.attachWorker(zeroSchema, {
			name = "FloodWorker",
			actor = fakeActor,
			isServer = true,
			validate = true,
			on = {
				ParPing0 = function()
					workerHits += 1
				end,
			},
		})
		local wPool = Ion.createPool({ fakeActor }, "FloodWorker")
		local parRepBuf = buffer.create(Safety.LIMITS.NET.maxItems + 5)
		buffer.fill(parRepBuf, 0, fc.ParPing0.id)
		wPool.forwardRaw(p1, p1, parRepBuf, false)
		check(workerHits == 0, `Parallel.attachWorker 0-arg flood leaked {workerHits}`)
		-- Confirm normal single 0-arg frame still delivers
		local oneBuf = buffer.create(1)
		buffer.writeu8(oneBuf, 0, fc.ParPing0.id)
		wPool.forwardRaw(p1, p1, oneBuf, false)
		check(workerHits == 1, `Parallel.attachWorker valid 0-arg frame expected 1, got {workerHits}`)
		wConn.Disconnect()
		wPool.destroy()
	end

	-- 15.8 Stale RPC Disconnect() handle NOT unregistering a newer registration of the same function fn
	do
		local rpcSchema = { Echo = Ion.rpc(Ion.u16, Ion.u16) }
		local p1 = { Name = "RpcP1" } :: any
		local active = { [p1] = true }
		local pkts: { { fromServer: boolean, data: buffer, lossy: boolean } } = {}
		local sRecv: any, cRecv: any
		local function mkRpcT(isServer: boolean)
			return function(_n: string, _s: string, _t: number, receive: any)
				if isServer then
					sRecv = receive
				else
					cRecv = receive
				end
				return {
					server = isServer,
					activePeers = if isServer then active else nil,
					players = function()
						return { p1 }
					end,
					isPlayer = function(p: any)
						return active[p] == true
					end,
					send = function(_p: any, data: buffer, lossy: boolean)
						table.insert(pkts, { fromServer = isServer, data = data, lossy = lossy })
					end,
					dispatch = function(fn: any, ...: any)
						local co = coroutine.create(fn)
						local ok, err = coroutine.resume(co, ...)
						if not ok then
							error(err, 0)
						end
					end,
					close = function() end,
				}
			end
		end
		local function pumpRpc()
			local i = 1
			while i <= #pkts do
				local pkt = pkts[i]
				i += 1
				if pkt.fromServer then
					cRecv(nil, pkt.data, pkt.lossy)
				else
					sRecv(p1, pkt.data, pkt.lossy)
				end
			end
			table.clear(pkts)
		end
		local srv = Ion.net("StaleRpcNet", rpcSchema, { validate = true }, mkRpcT(true))
		local cli = Ion.net("StaleRpcNet", rpcSchema, { validate = true }, mkRpcT(false))
		local function handler(_p: any, x: number): number
			return x * 2
		end
		local h1 = srv.Echo.handle(handler)
		local h2 = srv.Echo.handle(handler)
		h1.Disconnect() -- stale handle!
		local out: number? = nil
		local co = coroutine.create(function()
			out = cli.Echo.call(21, 0)
		end)
		check(coroutine.resume(co), "RPC coroutine failed")
		pumpRpc()
		check(out == 42, `stale RPC Disconnect unregistered newer handler (got {tostring(out)})`)
		h2.Disconnect()
		cli.destroy()
		srv.destroy()
	end

	-- 15.9 Parallel.attachWorker().Disconnect() with userdata proxy (newproxy(true)) actually disconnects!
	do
		local discCount = 0
		local udActor: any = {
			SendMessage = function() end,
			BindToMessageParallel = function(_self: any, _topic: string, _fn: (...any) -> ())
				local proxy = newproxy(true)
				local mt = getmetatable(proxy)
				mt.__index = {
					Disconnect = function()
						discCount += 1
					end,
				}
				return proxy
			end,
		}
		local uConn = Ion.attachWorker({ Ping = Ion.toServer(Ion.u8) }, {
			name = "UdProxyWorker",
			actor = udActor,
			isServer = true,
			fanout = function() end,
		})
		uConn.Disconnect()
		check(discCount == 3, `Parallel.attachWorker().Disconnect() must disconnect userdata proxies (got {discCount}/3)`)
	end

	-- 15.10 Parallel.createOutbox: re-entrant push during drain preserved on next drain, nil broadcast key round-trips, destroy() works
	do
		local ob = Ion.createOutbox("ReEntrantBox", 1)
		local b1 = buffer.fromstring("one")
		local b2 = buffer.fromstring("two")
		ob.push(1, nil, b1, true)
		local firstKeys: { any } = {}
		local firstCount = ob.drain(function(peer, buf, lossy)
			table.insert(firstKeys, if peer == nil then "NIL" else peer)
			check(buffer.tostring(buf) == "one" and lossy == true, "outbox nil broadcast payload mismatch")
			ob.push(1, 42, b2, false) -- re-entrant push during drain!
		end)
		check(firstCount == 1 and firstKeys[1] == "NIL", "outbox first drain nil broadcast failed")

		local secondPeer: any = nil
		local secondPayload = ""
		local secondCount = ob.drain(function(peer, buf, lossy)
			secondPeer = peer
			secondPayload = buffer.tostring(buf)
			check(lossy == false, "outbox re-entrant lossy flag mismatch")
		end)
		check(secondCount == 1 and secondPeer == 42 and secondPayload == "two", "outbox re-entrant push during drain was lost")

		ob.push(1, 7, b1, false)
		ob.destroy()
		local afterDestroy = ob.drain(function() end)
		check(afterDestroy == 0, "outbox.destroy() must clear buffered items")
	end

	-- 15.11 Checked encode validation: vec2 1e40 overflow, vec3f16 70000, cframeQ invalid rotCodec, SoA non-boolean in required bool column
	do
		expectErr(function()
			Ion.encode(Ion.vec2, { X = 1e40, Y = 0 } :: any)
		end, "vec2 1e40 overflow must be rejected")
		expectErr(function()
			Ion.encode(Ion.vec3f16, vec(70000, 0, 0))
		end, "vec3f16 70000 overflow must be rejected")
		expectErr(function()
			Ion.cframeQ(Ion.vec3, Ion.u32 :: any)
		end, "cframeQ invalid rotCodec must be rejected")
		local BoolSoA = Ion.soa(Ion.struct({ id = Ion.u8, active = Ion.bool }), { max = 8 })
		expectErr(function()
			Ion.encode(BoolSoA, { { id = 1, active = "yes" :: any } })
		end, "SoA non-boolean in required bool column must be rejected")
		expectErr(function()
			Ion.encode(BoolSoA, { { id = 1, active = nil :: any } })
		end, "SoA nil in required bool column must be rejected")
	end
end

-- 16. Opt-in Instance references (Ion.inst)
do
	local generate = require("../tools/generator")

	-- 16.1 Codec arg validation, signatures, and disallowed combinator/channel shapes
	check(Ion.inst().signature == "inst(8:Instance)", "default Ion.inst signature")
	check(Ion.inst("BasePart").signature == "inst(8:BasePart)", "class-scoped Ion.inst signature")
	expectErr(function()
		Ion.inst("")
	end, "empty className")
	expectErr(function()
		Ion.inst(123 :: any)
	end, "non-string className")
	expectErr(function()
		Ion.encode(Ion.inst(), nil)
	end, "standalone encode with Ion.inst")
	expectErr(function()
		Ion.map(Ion.inst(), Ion.u8)
	end, "Ion.map with Ion.inst key")
	expectErr(function()
		Ion.map(Ion.opt(Ion.inst()), Ion.u8)
	end, "Ion.map with Ion.opt(Ion.inst) key")
	local mapValInst = Ion.map(Ion.u8, Ion.inst("BasePart"))
	check(mapValInst.kind == "map", "Ion.map with Ion.inst value must be allowed")

	local function makeInstBridge(isServer: boolean, frames: { any }, peerList: { any }?, hooks: { onRecv: ((any, any) -> ())?, onSendRefs: ((any, buffer, { any }) -> ())? }?)
		return function(_n: any, _s: any, _t: any, recv: any, _f: any, _p: any, onRefs: any)
			if hooks and hooks.onRecv then
				hooks.onRecv(recv, onRefs)
			end
			return {
				server = isServer,
				players = function()
					return peerList or {}
				end,
				isPlayer = function()
					return true
				end,
				send = function(to: any, data: buffer)
					table.insert(frames, { to = to, data = data })
				end,
				sendRefs = function(to: any, data: buffer, refs: { any })
					if hooks and hooks.onSendRefs then
						hooks.onSendRefs(to, data, refs)
						return
					end
					table.insert(frames, { to = to, data = data, refs = table.clone(refs) })
				end,
				close = function() end,
			}
		end
	end

	expectErr(function()
		Ion.net("InstBadU", { A = Ion.toServer(Ion.inst(), { unreliable = true }) }, nil, makeInstBridge(true, {}))
	end, "unreliable Ion.inst channel")
	expectErr(function()
		Ion.net("InstBadP", { A = Ion.toServer(Ion.inst(), { parallel = true }) }, nil, makeInstBridge(true, {}))
	end, "parallel Ion.inst channel")
	expectErr(function()
		Ion.net("InstBadRpcReq", { A = Ion.rpc(Ion.inst(), Ion.u8) }, nil, makeInstBridge(true, {}))
	end, "RPC request Ion.inst")
	expectErr(function()
		Ion.net("InstBadRpcRes", { A = Ion.rpc(Ion.u8, Ion.inst()) }, nil, makeInstBridge(true, {}))
	end, "RPC response Ion.inst")

	local closedNoRefs = false
	expectErr(function()
		Ion.net("InstNoBridgeRefs", { A = Ion.toServer(Ion.inst()) }, nil, function()
			return {
				server = true,
				players = function()
					return {}
				end,
				isPlayer = function()
					return true
				end,
				send = function() end,
				close = function()
					closedNoRefs = true
				end,
			}
		end)
	end, "transport without sendRefs")
	check(closedNoRefs, "bridge.close must run when transport lacks sendRefs")

	-- 16.2 Hostile readSafe bounds, non-canonical refs, atomicity, and BATCH_OPCODE rejection
	do
		local p1: any = { name = "P1" }
		local p2: any = { name = "P2" }
		local sFrames: { any } = {}
		local cFrames: { any } = {}
		local srvRecv: any, srvRecvRefs: any
		local cliRecv: any, cliRecvRefs: any
		local schema = {
			Pick = Ion.toServer(Ion.inst("BasePart")),
			Grab = Ion.toServer(Ion.u8, Ion.inst("BasePart")),
			Plain = Ion.toServer(Ion.u8),
			Show = Ion.toClient(Ion.u8, Ion.inst("BasePart")),
			ShowOne = Ion.toClient(Ion.inst("BasePart")),
		}
		local server: any = Ion.net(
			"InstHostile",
			schema,
			{ stats = true },
			makeInstBridge(true, sFrames, { p1, p2 }, {
				onRecv = function(r, rr)
					srvRecv, srvRecvRefs = r, rr
				end,
			})
		)
		local client: any = Ion.net(
			"InstHostile",
			schema,
			{ validate = true, stats = true },
			makeInstBridge(false, cFrames, nil, {
				onRecv = function(r, rr)
					cliRecv, cliRecvRefs = r, rr
				end,
			})
		)

		-- Unsupported batch/view methods throw at runtime
		expectErr(function()
			client.Pick.sendMany({ nil })
		end, "toServer Ion.inst sendMany")
		expectErr(function()
			server.Pick.onBatch(function() end)
		end, "toServer Ion.inst onBatch")
		expectErr(function()
			server.ShowOne.sendMany(p1, { nil })
		end, "toClient Ion.inst sendMany")
		expectErr(function()
			server.ShowOne.broadcastMany({ nil })
		end, "toClient Ion.inst broadcastMany")
		expectErr(function()
			client.ShowOne.onBatch(function() end)
		end, "toClient Ion.inst onBatch")
		expectErr(function()
			client.ShowOne.onView(function() end)
		end, "toClient Ion.inst onView")

		local srvLog: { any } = {}
		server.Pick.on(function(_p: any, v: any)
			table.insert(srvLog, { "Pick", v })
		end)
		server.Grab.on(function(_p: any, n: number, v: any)
			table.insert(srvLog, { "Grab", n, v })
		end)
		server.Plain.on(function(_p: any, n: number)
			table.insert(srvLog, { "Plain", n })
		end)

		-- Channel IDs sorted alphabetically: Grab=1, Pick=2, Plain=3, Show=4, ShowOne=5
		-- Nil ref roundtrip (no refs table sent when all refs are nil)
		client.Plain.send(10)
		client.Grab.send(20, nil)
		client.Pick.send(nil)
		client.flush()
		check(#cFrames == 1 and cFrames[1].refs == nil, "all-nil Ion.inst batch should omit refs table")
		srvRecv(p1, cFrames[1].data, false)
		table.clear(cFrames)
		check(#srvLog == 3 and srvLog[1][1] == "Plain" and srvLog[2][1] == "Grab" and srvLog[2][3] == nil and srvLog[3][1] == "Pick", "nil ref batch delivery")

		-- Exact MAX_REFS (4096) accepted when unseen ({})
		table.clear(srvLog)
		local b4096 = buffer.create(4)
		buffer.writeu8(b4096, 0, 2) -- Pick
		buffer.writeu8(b4096, 1, 255)
		buffer.writeu16(b4096, 2, 4096)
		srvRecvRefs(p1, b4096, {})
		check(#srvLog == 1 and srvLog[1][1] == "Pick" and srvLog[1][2] == nil, "exact 4096 ref index must be accepted")

		-- Hostile frames: none may leak callbacks
		table.clear(srvLog)
		-- Truncated 1-byte and 3-byte extended
		local bTrunc1 = buffer.create(1)
		buffer.writeu8(bTrunc1, 0, 2)
		srvRecvRefs(p1, bTrunc1, {})
		local bTrunc3 = buffer.create(3)
		buffer.writeu8(bTrunc3, 0, 2)
		buffer.writeu8(bTrunc3, 1, 255)
		buffer.writeu8(bTrunc3, 2, 1)
		srvRecvRefs(p1, bTrunc3, {})
		-- Non-canonical extended indices: 0 and 254
		for _, badIdx in { 0, 254, 4097, 65535 } do
			local bBad = buffer.create(4)
			buffer.writeu8(bBad, 0, 2)
			buffer.writeu8(bBad, 1, 255)
			buffer.writeu16(bBad, 2, badIdx)
			srvRecvRefs(p1, bBad, {})
		end
		-- Non-Instance value in refs
		local bRef1 = buffer.create(2)
		buffer.writeu8(bRef1, 0, 2)
		buffer.writeu8(bRef1, 1, 1)
		srvRecvRefs(p1, bRef1, { "Part" })
		srvRecvRefs(p1, bRef1, { 123 })
		srvRecvRefs(p1, bRef1, { {} })
		srvRecvRefs(p1, bRef1, "not_table")
		-- Missing refs table on non-zero index
		srvRecv(p1, bRef1, false)
		-- Multi-event frame with valid leading Plain(99) + malformed final Pick(non-Instance) must leak 0 Plain callbacks
		local bAtom = buffer.create(4)
		buffer.writeu8(bAtom, 0, 3) -- Plain
		buffer.writeu8(bAtom, 1, 99)
		buffer.writeu8(bAtom, 2, 2) -- Pick
		buffer.writeu8(bAtom, 3, 1)
		srvRecvRefs(p1, bAtom, { "not_an_instance" })
		-- Forged BATCH_OPCODE (254) on toServer Ion.inst channel must be dropped before stats or dispatch
		local pickStatsBefore = server.stats().Pick
		local bBatchSrv = buffer.create(6)
		buffer.writeu8(bBatchSrv, 0, 254)
		buffer.writeu8(bBatchSrv, 1, 2) -- Pick
		buffer.writeu8(bBatchSrv, 2, 3) -- count = 3
		srvRecvRefs(p1, bBatchSrv, {})
		local pickStatsAfter = server.stats().Pick
		check(#srvLog == 0, `hostile Ion.inst frames leaked {#srvLog} callbacks`)
		check(pickStatsAfter.received == pickStatsBefore.received and pickStatsAfter.receivedBytes == pickStatsBefore.receivedBytes, "forged BATCH_OPCODE on Ion.inst must not record stats")

		-- toClient send, broadcast, sendList, sendExcept, and client BATCH_OPCODE rejection
		local cliLog: { any } = {}
		client.Show.on(function(n: number, inst: any)
			table.insert(cliLog, { "Show", n, inst })
		end)
		client.ShowOne.on(function(inst: any)
			table.insert(cliLog, { "ShowOne", inst })
		end)
		local fakeA: any = { tag = "A" }
		local fakeB: any = { tag = "B" }
		server.Show.broadcast(1, fakeA)
		server.Show.send(p1, 2, fakeB)
		server.Show.sendList({ p1, p2 }, 3, fakeA)
		server.Show.sendExcept(p1, 4, fakeB)
		server.flush()
		check(#sFrames == 3, `expected 3 server frames (broadcast + p1 + p2), got {#sFrames}`)
		check(sFrames[1].to == nil and ((sFrames[2].to == p1 and sFrames[3].to == p2) or (sFrames[2].to == p2 and sFrames[3].to == p1)), "toClient broadcast/private ordering")
		for _, f in sFrames do
			if f.to == nil or f.to == p1 then
				cliRecvRefs(nil, f.data, f.refs)
			end
		end
		check(#cliLog == 3 and cliLog[1][2] == 1 and cliLog[1][3] == fakeA and cliLog[2][2] == 2 and cliLog[2][3] == fakeB and cliLog[3][2] == 3 and cliLog[3][3] == fakeA, "toClient fanout values")
		-- Unseen Instance arrives as nil on client
		table.clear(cliLog)
		cliRecvRefs(nil, sFrames[1].data, {})
		check(#cliLog == 1 and cliLog[1][2] == 1 and cliLog[1][3] == nil, "toClient unseen Instance arrives as nil")
		-- Forged BATCH_OPCODE on toClient Ion.inst channel ignored
		table.clear(cliLog)
		local bBatchCli = buffer.create(5)
		buffer.writeu8(bBatchCli, 0, 254)
		buffer.writeu8(bBatchCli, 1, 5) -- ShowOne
		buffer.writeu8(bBatchCli, 2, 2) -- count = 2
		cliRecvRefs(nil, bBatchCli, {})
		check(#cliLog == 0, "toClient BATCH_OPCODE on Ion.inst must be ignored")

		server.destroy()
		client.destroy()
	end

	-- 16.3 flushCursor throw recovery and synchronous re-entrancy
	do
		local throwOnce = true
		local sent: { any } = {}
		local net: any = Ion.net(
			"InstFlushThrow",
			{ Grab = Ion.toServer(Ion.u8, Ion.inst()) },
			nil,
			makeInstBridge(false, sent, nil, {
				onSendRefs = function(_to, data, refs)
					if throwOnce then
						throwOnce = false
						error("simulated sendRefs failure")
					end
					table.insert(sent, { data = data, refs = table.clone(refs) })
				end,
			})
		)
		net.Grab.send(1, { name = "A" } :: any)
		net.Grab.send(2, { name = "B" } :: any)
		net.Grab.send(3, { name = "C" } :: any)
		expectErr(function()
			net.flush()
		end, "first sendRefs error")
		local d: any = { name = "D" }
		net.Grab.send(4, d)
		net.flush()
		check(#sent == 1 and #sent[1].refs == 1 and sent[1].refs[1] == d, "failed sendRefs must not leak stale refs into next frame")
		net.destroy()

		local reentered = false
		local snap: { any } = {}
		local net2: any
		local secondRef: any = { name = "SECOND" }
		net2 = Ion.net(
			"InstFlushReent",
			{ Grab = Ion.toServer(Ion.u8, Ion.inst()) },
			nil,
			makeInstBridge(false, {}, nil, {
				onSendRefs = function(_to, _data, refs)
					table.insert(snap, table.clone(refs))
					if not reentered then
						reentered = true
						net2.Grab.send(2, secondRef)
					end
				end,
			})
		)
		net2.Grab.send(1, { name = "FIRST" } :: any)
		net2.flush()
		net2.flush()
		check(#snap == 2 and #snap[2] == 1 and snap[2][1] == secondRef, "re-entrant send during sendRefs must keep its queued ref")
		net2.destroy()
	end

	-- 16.4 enqueueRefs atomic rollback on validation/size/4097 errors (no premature flush) and exact 4096 split
	do
		local frames: { any } = {}
		local net: any = Ion.net("InstRollback", {
			Plain = Ion.toServer(Ion.u8),
			Grab = Ion.toServer(Ion.u8, Ion.inst()),
			Big = Ion.toServer(Ion.str(), Ion.inst()),
			Bag = Ion.toServer(Ion.array(Ion.inst())),
		}, { validate = true }, makeInstBridge(false, frames))
		net.Plain.send(42)
		expectErr(function()
			net.Grab.send(999, nil)
		end, "out-of-range u8 on ref channel")
		check(#frames == 0, "validation error must not prematurely flush earlier queued messages")
		expectErr(function()
			net.Big.send(string.rep("x", 65535), nil)
		end, "oversize payload on ref channel")
		check(#frames == 0, "oversize error must not prematurely flush earlier queued messages")
		local tooMany = table.create(4097)
		for i = 1, 4097 do
			tooMany[i] = { id = i }
		end
		-- Disable validate only for table-mocked 4096/4097 checks on a separate unchecked net
		net.flush()
		check(#frames == 1, "Plain(42) must still flush cleanly after rolled-back errors")
		net.destroy()

		local splitFrames: { any } = {}
		local netSplit: any = Ion.net("InstSplit4096", {
			Plain = Ion.toServer(Ion.u8),
			Bag = Ion.toServer(Ion.array(Ion.inst())),
		}, nil, makeInstBridge(false, splitFrames))
		netSplit.Plain.send(1)
		expectErr(function()
			netSplit.Bag.send(tooMany)
		end, "4097 refs in one message must fail")
		check(#splitFrames == 0, "4097-ref error must not flush earlier queued message")
		local a1024 = table.create(1024)
		for i = 1, 1024 do
			a1024[i] = { id = i }
		end
		local a4096 = table.create(4096)
		for i = 1, 4096 do
			a4096[i] = { id = 10000 + i }
		end
		netSplit.Bag.send(a1024)
		netSplit.Bag.send(a4096)
		netSplit.flush()
		check(#splitFrames == 2 and #splitFrames[1].refs == 1024 and #splitFrames[2].refs == 4096, "1024 + exact 4096 split into 2 valid frames")
		netSplit.destroy()
	end

	-- 16.5 onRefs detach on client error and destroy() clearing queued w.refs
	do
		local frames: { any } = {}
		local cliRecvRefs: any
		local schema = { Plain = Ion.toClient(Ion.u8), Show = Ion.toClient(Ion.inst()) }
		local srv: any = Ion.net("InstCleanup", schema, nil, makeInstBridge(true, frames))
		local cli: any = Ion.net(
			"InstCleanup",
			schema,
			nil,
			makeInstBridge(false, {}, nil, {
				onRecv = function(_r, rr)
					cliRecvRefs = rr
				end,
			})
		)
		cli.Show.on(function()
			error("client listener failure")
		end)
		local sentinel: any = { tag = "DETACH_ME" }
		srv.Show.broadcast(sentinel)
		srv.flush()
		expectErr(function()
			cliRecvRefs(nil, frames[1].data, frames[1].refs)
		end, "client listener error propagates")
		local leaked = Ion.decode(Ion.inst(), frames[1].data, 1)
		check(leaked == nil, "onRefs must detach frame even when client listener throws")

		-- destroy() must clear queued w.refs even when a hoisted send closure retains the cursor
		local hoistedPlainSend = srv.Plain.send
		local weakBox: { [string]: any } = setmetatable({}, { __mode = "v" }) :: any
		do
			local queuedSentinel: any = { tag = "DESTROY_GC" }
			weakBox.s = queuedSentinel
			srv.Show.broadcast(queuedSentinel)
		end
		srv.destroy()
		cli.destroy()
		collectgarbage("collect")
		collectgarbage("collect")
		check(weakBox.s == nil and type(hoistedPlainSend) == "function", "net.destroy() must clear queued w.refs so hoisted closures do not leak Instances")
	end

	-- 16.6 Parallel.frameCodec, Parallel.attachWorker, and AOT fallback with mixed Ion.inst schemas
	do
		local mixed = {
			Move = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true, parallel = true }),
			Plain = Ion.toServer(Ion.u16),
			Grab = Ion.toServer(Ion.u16, Ion.inst("BasePart")),
		}
		local fc = Ion.frameCodec(mixed)
		check(fc.Move ~= nil and fc.Plain ~= nil and fc.Grab == nil, "frameCodec must omit Ion.inst channels in mixed schemas")

		local mockActor: any = {
			SendMessage = function() end,
			BindToMessageParallel = function()
				return { Disconnect = function() end }
			end,
		}
		local okConn = Ion.attachWorker(mixed, {
			name = "InstWorkerOk",
			actor = mockActor,
			isServer = true,
			on = {
				Move = function() end,
			},
		})
		okConn.Disconnect()
		expectErr(function()
			Ion.attachWorker(mixed, {
				name = "InstWorkerBad",
				actor = mockActor,
				isServer = true,
				on = {
					Grab = function() end,
				},
			})
		end, "attachWorker must reject Ion.inst channel handler")

		-- AOT generator omits compiled.create on schemas containing Ion.inst; Ion.net falls back cleanly to runtime
		local aotSrc, compiledCount, totalCount = generate(mixed)
		check(compiledCount < totalCount and string.find(aotSrc, "compiled.create", 1, true) == nil, "AOT must omit compiled.create when schema uses Ion.inst")
		local fallbackNet = Ion.net("InstAotFallback", {
			Plain = Ion.toServer(Ion.u16),
			Grab = Ion.toServer(Ion.u16, Ion.inst("BasePart")),
		}, { compiled = { codecs = {} } :: any }, makeInstBridge(false, {}))
		fallbackNet.Grab.send(1, nil)
		fallbackNet.destroy()
	end
end

print(`PASSED {passed} Ion v0.2 checks`)
