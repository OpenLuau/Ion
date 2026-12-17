--!strict
--!optimize 2

-- Proves 100% bit-for-bit wire parity between Ion v0.2 zero-codegen runtime and
-- Ion v0.2 optional AOT generated bindings across all codec methods (write/read,
-- writeChecked/readSafe, writeAt/readAt, writeCheckedAt/readSafeAt), rejection parity,
-- and full-network AOT <-> runtime interoperability!

local Ion = require("../src")
local Cursor = require("../src/Cursor")
local Safety = require("../src/Safety")
local generate = require("../tools/generator")

local function vec(x: number, y: number, z: number): Vector3
	return vector.create(x, y, z) :: any
end

local Entity = Ion.struct({
	id = Ion.u8,
	x = Ion.u8,
	y = Ion.u8,
	z = Ion.u8,
	orientation = Ion.u8,
	animation = Ion.u8,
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

local NestedLarge = Ion.struct({
	id = Ion.u32,
	position = Ion.vec3,
	samples = Ion.array(Ion.u32, 128),
	text = Ion.str(1024),
	nested = Ion.struct({
		a = Ion.array(Ion.u32, 64),
		b = Ion.array(Ion.u32, 64),
		c = Ion.struct({
			ok = Ion.bool,
			label = Ion.str(64),
		}),
	}),
})

local CourierItem = Ion.struct({
	id = Ion.u16,
	kind = Ion.u8,
	rarity = Ion.u8,
	count = Ion.u16,
	durability = Ion.opt(Ion.f32),
})

local CourierSlot = Ion.struct({
	index = Ion.u8,
	item = Ion.opt(CourierItem),
})

local TokenMap = Ion.map(Ion.str(16), Ion.u32, 32)

local Ability = Ion.tagged({
	Dash = Ion.struct({ direction = Ion.vec3 }),
	Blink = Ion.struct({ to = Ion.vec3 }),
	Shield = Ion.struct({ seconds = Ion.f32 }),
	Heal = Ion.struct({ target = Ion.u16, amount = Ion.u16 }),
	Summon = Ion.struct({ creature = Ion.u8, at = Ion.vec3, count = Ion.u8 }),
}, "Kind")

local SmallBitStruct = Ion.struct({ a = Ion.bool })
local OptBoolStruct = Ion.struct({ id = Ion.u8, flag = Ion.opt(Ion.bool) })
local OptBoolArray = Ion.array(Ion.struct({ id = Ion.u16, flag = Ion.opt(Ion.bool) }), 16)
local BigOptBoolStruct = Ion.struct({
	b1 = Ion.bool,
	b2 = Ion.bool,
	b3 = Ion.bool,
	b4 = Ion.bool,
	b5 = Ion.bool,
	b6 = Ion.bool,
	b7 = Ion.bool,
	b8 = Ion.bool,
	b9 = Ion.bool,
	flag = Ion.opt(Ion.bool),
	tag = Ion.u8,
})
local OptU16 = Ion.opt(Ion.u16)
local OptBoolStandalone = Ion.opt(Ion.bool)
local KeyedEntities = Ion.keyedArray("id", Entity, 32)
local EntitySoA = Ion.soa(Entity, { max = 64, delta = { "id" } })
local EntitySoACols = Ion.soaColumns(Entity, { max = 64, delta = { "id" } })
local SnapshotSoA = Ion.soa(SnapshotEntity, { max = 64, delta = { "id" } })
local EntityDelta = Ion.delta(KeyedEntities)
local BigKeyedDelta = Ion.delta(Ion.keyedArray("id", Entity, 255))
local StructDelta = Ion.delta(Entity)
local MapDelta = Ion.delta(TokenMap)
local U32Arr = Ion.array(Ion.u32, 65535)
local Bits1 = Ion.bits(1)
local Bits3 = Ion.bits(3)
local BBUnit = Ion.struct({
	id = Ion.u16,
	x = Ion.f32,
	moving = Ion.bool,
	crouched = Ion.bool,
})
local ActionTag = Ion.tagged({
	Move = Ion.struct({ id = Ion.u16, x = Ion.f32, sprint = Ion.bool }),
	Chat = Ion.struct({ text = Ion.str(32), whisper = Ion.opt(Ion.u16) }),
}, "kind")
local HostileFloatSoA = Ion.soa(Ion.struct({ id = Ion.u8, d = Ion.f64, v = Ion.vec3f16, f = Ion.f32 }), { max = 16 })
local OptFirstSoA = Ion.soa(Ion.struct({ a = Ion.opt(Ion.str(8)), z = Ion.u8 }), { max = 16 })
local NestedSoACols = Ion.array(Ion.soaColumns(Ion.struct({ x = Ion.u8 }), { max = 16 }), 8)

-- Standalone delta schemas (Ion.toClient/toServer intentionally reject DeltaCodec!)
local DualKeyRow = Ion.struct({ id = Ion.u8, slot = Ion.u8, hp = Ion.u8 })
local IdKeyedDelta = Ion.delta(Ion.keyedArray("id", DualKeyRow, 16))
local SlotKeyedDelta = Ion.delta(Ion.keyedArray("slot", DualKeyRow, 16))
local PosRow = Ion.struct({ x = Ion.f32, y = Ion.f32 })
local Eps1Delta = Ion.delta(PosRow, { epsilon = 1 })
local Eps0Delta = Ion.delta(PosRow, { epsilon = 0 })
local OptBoolDelta = Ion.delta(OptBoolStruct)
local NestedStruct = Ion.struct({
	id = Ion.u8,
	inner = Ion.struct({ x = Ion.u16, flag = Ion.bool }),
})
local NestedStructDelta = Ion.delta(NestedStruct)
local wide36Fields: { [string]: any } = {}
for i = 1, 36 do
	wide36Fields[string.format("f%02d", i)] = Ion.u8
end
local Wide36Struct = Ion.struct(wide36Fields)
local Wide36Delta = Ion.delta(Wide36Struct)

local deltaSchema = {
	EntityDelta = EntityDelta,
	BigKeyedDelta = BigKeyedDelta,
	StructDelta = StructDelta,
	MapDelta = MapDelta,
	IdKeyedDelta = IdKeyedDelta,
	SlotKeyedDelta = SlotKeyedDelta,
	Eps1Delta = Eps1Delta,
	OptBoolDelta = OptBoolDelta,
	NestedStructDelta = NestedStructDelta,
	Wide36Delta = Wide36Delta,
}

-- >32-channel network schema (35 channels) exercising large dispatch trees, soaColumns, onView, 0-arg flood, RPC, destroy
local bigNetSchema: { [string]: any } = {
	Cols = Ion.toClient(EntitySoACols),
	ViewSoA = Ion.toClient(EntitySoA),
	Ping0 = Ion.toServer(),
	PrimU8 = Ion.toServer(Ion.u8),
	Echo = Ion.rpc(Ion.u16, Ion.u16),
}
for i = 1, 30 do
	local chName = string.format("Ch%02d", i)
	if i % 2 == 1 then
		bigNetSchema[chName] = Ion.toClient(Ion.u8)
	else
		bigNetSchema[chName] = Ion.toServer(Ion.u8)
	end
end

-- 18-level nested struct to verify runtime & AOT maxDepth (16) rejection parity
local Deep18: any = Ion.struct({ v = Ion.u8 })
local deepVal: any = { v = 7 }
for _ = 1, 17 do
	Deep18 = Ion.struct({ inner = Deep18 })
	deepVal = { inner = deepVal }
end

local netSchema = {
	U8 = Ion.toServer(Ion.u8),
	I8 = Ion.toClient(Ion.i8),
	I32 = Ion.toClient(Ion.i32),
	F32 = Ion.toClient(Ion.f32),
	F64 = Ion.toClient(Ion.f64),
	Vec3F16 = Ion.toClient(Ion.vec3f16),
	Bits1 = Ion.toClient(Bits1),
	Bits3 = Ion.toClient(Bits3),
	SmallBit = Ion.toClient(SmallBitStruct),
	OptBool = Ion.toClient(OptBoolStruct),
	OptBoolArr = Ion.toClient(OptBoolArray),
	BigOptBool = Ion.toClient(BigOptBoolStruct),
	OptU16 = Ion.toClient(OptU16),
	OptBoolStandalone = Ion.toClient(OptBoolStandalone),
	KeyedEntities = Ion.toClient(KeyedEntities),
	EntitySoA = Ion.toClient(EntitySoA),
	EntitySoACols = Ion.toClient(EntitySoACols),
	SnapshotSoA = Ion.toClient(SnapshotSoA),
	BBUnit = Ion.toServer(BBUnit),
	ActionTag = Ion.toClient(ActionTag),
	HostileFloatSoA = Ion.toServer(HostileFloatSoA),
	OptFirstSoA = Ion.toClient(OptFirstSoA),
	NestedSoACols = Ion.toClient(NestedSoACols),
	U32s = Ion.toServer(U32Arr),
	Deep18 = Ion.toClient(Deep18),
	Mixed = Ion.toClient(Mixed),
	Entities = Ion.toClient(Ion.array(Entity, 1000)),
	Booleans = Ion.toServer(Ion.array(Ion.bool, 65535)),
	Strings = Ion.toClient(Ion.array(Ion.str(65535), 65535)),
	Vectors = Ion.toServer(Ion.array(Ion.vec3, 65535)),
	Snapshots = Ion.toClient(Ion.array(SnapshotEntity, 1000)),
	NestedLarge = Ion.toClient(NestedLarge),
	CourierSlot = Ion.toClient(CourierSlot),
	TokenMap = Ion.toClient(TokenMap),
	Ability = Ion.toServer(Ability),
	Ping = Ion.toServer(),
	Lossy = Ion.toServer(Ion.u16, { unreliable = true }),
	Fast = Ion.toClient(Ion.u8, { immediate = true }),
	Score = Ion.toClient(Ion.u16, Ion.i16),
	Lookup = Ion.rpc(Ion.u16, Ion.bool),
}

local compiledPath, deltaCompiledPath, bigCompiledPath = ...
if compiledPath == "--emit-delta" then
	local deltaSource, deltaCompN, deltaTotalN = generate(deltaSchema)
	-- NestedStructDelta intentionally falls back to runtime; all other deltas compile
	assert(deltaCompN == deltaTotalN - 1, `expected {deltaTotalN - 1}/{deltaTotalN} delta codecs compiled, got {deltaCompN}`)
	print(deltaSource)
	return
elseif compiledPath == "--emit-big" then
	local bigSource, bigCompN, bigTotalN = generate(bigNetSchema)
	assert(bigCompN == bigTotalN, `expected all {bigTotalN} big-network codecs compiled, got {bigCompN}`)
	print(bigSource)
	return
end

local source, compN, totalN = generate(netSchema)
assert(compN == totalN, `expected all {totalN} codecs compiled, got {compN}`)

if type(compiledPath) == "string" and compiledPath ~= "" and compiledPath ~= "--emit-net" then
	-- Used by test runner to verify generated module via require
	local compiled = (require :: any)(compiledPath)
	assert(type(compiled.create) == "function", "expected full-network compiled.create")
	local deltaCompiled = if type(deltaCompiledPath) == "string" and deltaCompiledPath ~= "" then (require :: any)(deltaCompiledPath) else nil
	local bigCompiled = if type(bigCompiledPath) == "string" and bigCompiledPath ~= "" then (require :: any)(bigCompiledPath) else nil

	-- Ion.toClient / Ion.toServer must reject DeltaCodec (non-wire codec)
	assert(not pcall(function()
		Ion.toClient(EntityDelta :: any)
	end), "Ion.toClient must reject DeltaCodec")
	assert(not pcall(function()
		Ion.toServer(StructDelta :: any)
	end), "Ion.toServer must reject DeltaCodec")

	local function assertParity(name: string, codec: any, value: any): any
		local bRt = Ion.encode(codec, value)
		local rtStr = buffer.tostring(bRt)
		local rtLen = buffer.len(bRt)
		local bound = compiled[codec.signature]
		assert(bound ~= nil, `missing compiled binding for {name}`)

		-- 1) write + read (unchecked fast paths)
		local wRaw = Cursor.new(256)
		bound.write(wRaw, value)
		local bRaw = Cursor.finish(wRaw)
		assert(rtStr == buffer.tostring(bRaw), `write wire mismatch on {name}: runtime {rtLen}B vs AOT {buffer.len(bRaw)}B`)
		local decRaw, posRaw = bound.read(bRt, 0)
		assert(posRaw == rtLen, `AOT read did not consume exact bytes on {name}`)
		assert(rtStr == buffer.tostring(Ion.encode(codec, decRaw)), `AOT read roundtrip mismatch on {name}`)

		-- 2) writeChecked + readSafe
		local wChk = Cursor.new(256)
		bound.writeChecked(wChk, value)
		local bChk = Cursor.finish(wChk)
		assert(rtStr == buffer.tostring(bChk), `writeChecked wire mismatch on {name}: runtime {rtLen}B vs AOT {buffer.len(bChk)}B`)
		local ctx = Safety.newCtx(rtLen, Safety.LIMITS.NET)
		local decSafe, posSafe = bound.readSafe(bRt, 0, ctx)
		assert(posSafe == rtLen, `AOT readSafe did not consume exact bytes on {name}`)
		assert(rtStr == buffer.tostring(Ion.encode(codec, decSafe)), `AOT readSafe roundtrip mismatch on {name}`)

		-- 3) Fixed-size direct-offset bindings: writeAt/readAt + writeCheckedAt/readSafeAt
		local sz = codec.fixedSize
		if sz ~= nil then
			assert(bound.writeAt ~= nil and bound.writeCheckedAt ~= nil and bound.readAt ~= nil and bound.readSafeAt ~= nil, `fixed-size codec {name} missing *At bindings`)
			assert(rtLen == sz, `fixedSize mismatch on {name}: expected {sz}B, got {rtLen}B`)
			local padOff = 3
			local bufA = buffer.create(padOff + sz + 2)
			buffer.fill(bufA, 0, 0xAA)
			bound.writeAt(bufA, padOff, value)
			assert(buffer.readu8(bufA, padOff - 1) == 0xAA and buffer.readu8(bufA, padOff + sz) == 0xAA, `writeAt clobbered sentinel on {name}`)
			assert(buffer.readstring(bufA, padOff, sz) == rtStr, `writeAt wire mismatch on {name}`)
			local decAt = bound.readAt(bufA, padOff)
			assert(buffer.tostring(Ion.encode(codec, decAt)) == rtStr, `readAt roundtrip mismatch on {name}`)

			local bufB = buffer.create(padOff + sz + 2)
			buffer.fill(bufB, 0, 0xAA)
			bound.writeCheckedAt(bufB, padOff, value)
			assert(buffer.readu8(bufB, padOff - 1) == 0xAA and buffer.readu8(bufB, padOff + sz) == 0xAA, `writeCheckedAt clobbered sentinel on {name}`)
			assert(buffer.readstring(bufB, padOff, sz) == rtStr, `writeCheckedAt wire mismatch on {name}`)
			local ctxAt = Safety.newCtx(buffer.len(bufB), Safety.LIMITS.NET)
			local decSafeAt = bound.readSafeAt(bufB, padOff, ctxAt)
			assert(buffer.tostring(Ion.encode(codec, decSafeAt)) == rtStr, `readSafeAt roundtrip mismatch on {name}`)
		end

		return decSafe
	end

	local function assertWriteRejects(name: string, codec: any, badValue: any)
		local okRt = pcall(Ion.encode, codec, badValue)
		assert(not okRt, `runtime encode should reject {name}`)
		local bound = compiled[codec.signature]
		assert(bound ~= nil, `missing compiled binding for {name}`)
		local okAot = pcall(bound.writeChecked, Cursor.new(64), badValue)
		assert(not okAot, `AOT writeChecked should reject {name}`)
		if codec.fixedSize ~= nil and bound.writeCheckedAt ~= nil then
			local okAt = pcall(bound.writeCheckedAt, buffer.create(codec.fixedSize + 4), 2, badValue)
			assert(not okAt, `AOT writeCheckedAt should reject {name}`)
		end
	end

	local function assertReadRejects(name: string, codec: any, badBuf: buffer)
		local _, errRt = Ion.decodeSafe(codec, badBuf)
		assert(errRt ~= nil, `runtime decodeSafe should reject {name}`)
		local bound = compiled[codec.signature]
		assert(bound ~= nil, `missing compiled binding for {name}`)
		local ctx = Safety.newCtx(buffer.len(badBuf), Safety.LIMITS.NET)
		local okAot, _, nextPos = pcall(bound.readSafe, badBuf, 0, ctx)
		local aotRejected = (not okAot) or (nextPos ~= buffer.len(badBuf))
		assert(aotRejected, `AOT readSafe should reject {name}`)
		if codec.fixedSize ~= nil and bound.readSafeAt ~= nil and buffer.len(badBuf) >= codec.fixedSize then
			local ctxAt = Safety.newCtx(buffer.len(badBuf), Safety.LIMITS.NET)
			local okAt = pcall(bound.readSafeAt, badBuf, 0, ctxAt)
			assert(not okAt, `AOT readSafeAt should reject {name}`)
		end
	end

	-- Core & expanded codec parity corpus
	assertParity("U8", Ion.u8, 42)
	assertParity("I8(-128)", Ion.i8, -128)
	assertParity("I8(127)", Ion.i8, 127)
	assertParity("I32(min)", Ion.i32, -2147483648)
	assertParity("I32(max)", Ion.i32, 2147483647)
	assertParity("F32", Ion.f32, -42.125)
	assertParity("F64", Ion.f64, 1 + 2 ^ -40)
	assertParity("Vec3F16", Ion.vec3f16, vec(10.5, -2.25, 0.5))
	assertParity("Bits1(0)", Bits1, 0)
	assertParity("Bits1(1)", Bits1, 1)
	assertParity("Bits3(0)", Bits3, 0)
	assertParity("Bits3(5)", Bits3, 5)
	assertParity("Bits3(7)", Bits3, 7)

	-- opt(bool) inside struct, inside array(struct), in >8-field struct, and standalone
	local dObNil = assertParity("OptBoolStruct(nil)", OptBoolStruct, { id = 1, flag = nil })
	assert(dObNil.flag == nil, "OptBoolStruct(nil) must decode flag as nil")
	local dObFalse = assertParity("OptBoolStruct(false)", OptBoolStruct, { id = 2, flag = false })
	assert(dObFalse.flag == false, "OptBoolStruct(false) must decode flag as false")
	local dObTrue = assertParity("OptBoolStruct(true)", OptBoolStruct, { id = 3, flag = true })
	assert(dObTrue.flag == true, "OptBoolStruct(true) must decode flag as true")

	local dObArr = assertParity("OptBoolArray", OptBoolArray, {
		{ id = 10, flag = true },
		{ id = 20, flag = false },
		{ id = 30, flag = nil },
		{ id = 40, flag = true },
	})
	assert(dObArr[1].flag == true and dObArr[2].flag == false and dObArr[3].flag == nil, "OptBoolArray nil/false/true mismatch")

	local dBigNil = assertParity("BigOptBoolStruct(nil)", BigOptBoolStruct, {
		b1 = true,
		b2 = false,
		b3 = true,
		b4 = false,
		b5 = true,
		b6 = false,
		b7 = true,
		b8 = false,
		b9 = true,
		flag = nil,
		tag = 99,
	})
	assert(dBigNil.flag == nil, ">8-field struct opt(bool)=nil must decode as nil, not false")
	local dBigFalse = assertParity("BigOptBoolStruct(false)", BigOptBoolStruct, {
		b1 = false,
		b2 = true,
		b3 = false,
		b4 = true,
		b5 = false,
		b6 = true,
		b7 = false,
		b8 = true,
		b9 = false,
		flag = false,
		tag = 77,
	})
	assert(dBigFalse.flag == false, ">8-field struct opt(bool)=false must decode as false")
	local dBigTrue = assertParity("BigOptBoolStruct(true)", BigOptBoolStruct, {
		b1 = true,
		b2 = true,
		b3 = true,
		b4 = true,
		b5 = true,
		b6 = true,
		b7 = true,
		b8 = true,
		b9 = true,
		flag = true,
		tag = 55,
	})
	assert(dBigTrue.flag == true, ">8-field struct opt(bool)=true must decode as true")

	assertParity("OptU16(some)", OptU16, 12345)
	assertParity("OptU16(none)", OptU16, nil)
	assertParity("OptBoolStandalone(true)", OptBoolStandalone, true)
	assertParity("OptBoolStandalone(false)", OptBoolStandalone, false)
	assertParity("OptBoolStandalone(nil)", OptBoolStandalone, nil)

	assertParity("KeyedEntities", KeyedEntities, {
		{ id = 10, x = 1, y = 2, z = 3, orientation = 4, animation = 5 },
		{ id = 20, x = 6, y = 7, z = 8, orientation = 9, animation = 10 },
	})

	-- AOT SoA rows, columns, and zero-alloc readEach parity
	local soaSample = {
		{ id = 10, x = 1, y = 2, z = 3, orientation = 4, animation = 5 },
		{ id = 15, x = 6, y = 7, z = 8, orientation = 9, animation = 10 },
		{ id = 40, x = 11, y = 12, z = 13, orientation = 14, animation = 15 },
	}
	assertParity("EntitySoA", EntitySoA, soaSample)
	local bSoa = Ion.encode(EntitySoA, soaSample)
	local boundSoA = compiled[EntitySoA.signature]
	assert(boundSoA ~= nil and boundSoA.readEach ~= nil, "AOT EntitySoA missing readEach")
	local viewHits = 0
	local _, viewEnd = boundSoA.readEach(bSoa, 0, function(i: number, row: any)
		viewHits += 1
		assert(row.id == soaSample[i].id and row.animation == soaSample[i].animation, `AOT SoA readEach mismatch at {i}`)
	end, nil)
	assert(viewHits == 3 and viewEnd == buffer.len(bSoa), "AOT SoA readEach did not consume exact bytes")

	local colsSample = {
		id = { 10, 15, 40 },
		x = { 1, 6, 11 },
		y = { 2, 7, 12 },
		z = { 3, 8, 13 },
		orientation = { 4, 9, 14 },
		animation = { 5, 10, 15 },
	}
	local bColsRt = Ion.encode(EntitySoACols, colsSample)
	local boundCols = compiled[EntitySoACols.signature]
	assert(boundCols ~= nil and boundCols.readCols ~= nil and boundCols.readColsSafe ~= nil, "AOT EntitySoACols missing readCols/readColsSafe")
	local wCols = Cursor.new(128)
	boundCols.write(wCols, colsSample)
	assert(buffer.tostring(Cursor.finish(wCols)) == buffer.tostring(bColsRt), "AOT EntitySoACols write mismatch")
	local decCols, posCols = boundCols.readCols(bColsRt, 0)
	assert(posCols == buffer.len(bColsRt) and decCols.id[3] == 40 and decCols.animation[2] == 10, "AOT EntitySoACols readCols mismatch")
	local decColsSafe, posColsSafe = boundCols.readColsSafe(bColsRt, 0, Safety.newCtx(buffer.len(bColsRt), Safety.LIMITS.NET))
	assert(posColsSafe == buffer.len(bColsRt) and decColsSafe.id[1] == 10, "AOT EntitySoACols readColsSafe mismatch")

	-- 1-byte bool-header flat fixed struct (BBUnit) parity + hostile non-zero padding rejection
	assertParity("BBUnit(tf)", BBUnit, { id = 42, x = -12.5, moving = true, crouched = false })
	assertParity("BBUnit(ft)", BBUnit, { id = 65535, x = 0.25, moving = false, crouched = true })
	do
		local badBB = Ion.encode(BBUnit, { id = 1, x = 0, moving = true, crouched = false })
		buffer.writeu8(badBB, 0, bit32.bor(buffer.readu8(badBB, 0), 0x80))
		assertReadRejects("BBUnit non-zero header padding", BBUnit, badBB)
	end

	-- Tagged union single-DUPTABLE inline struct variants parity + hostile checks
	assertParity("ActionTag(Move)", ActionTag, { kind = "Move", id = 7, x = 3.5, sprint = true })
	assertParity("ActionTag(Chat some)", ActionTag, { kind = "Chat", text = "hello", whisper = 99 })
	assertParity("ActionTag(Chat none)", ActionTag, { kind = "Chat", text = "world", whisper = nil })
	do
		local badTagDisc = buffer.create(1)
		buffer.writeu8(badTagDisc, 0, 9)
		assertReadRejects("ActionTag out-of-range discriminant", ActionTag, badTagDisc)
		local badTagPad = Ion.encode(ActionTag, { kind = "Move", id = 1, x = 1.0, sprint = true })
		buffer.writeu8(badTagPad, 1, bit32.bor(buffer.readu8(badTagPad, 1), 0x80))
		assertReadRejects("ActionTag Move non-zero padding", ActionTag, badTagPad)
	end

	-- SoA readEach / decodeEachSafe with optional first column + trailing garbage byte -> 0 leaks!
	do
		local optFirstRows = { { z = 1 }, { z = 2 } }
		assertParity("OptFirstSoA(nils)", OptFirstSoA, optFirstRows)
		assertParity("OptFirstSoA(mixed)", OptFirstSoA, { { a = "hi", z = 1 }, { z = 2 } })
		local optBuf = Ion.encode(OptFirstSoA, optFirstRows)
		local boundOptFirst = compiled[OptFirstSoA.signature]
		assert(boundOptFirst ~= nil and boundOptFirst.readEach ~= nil, "missing AOT OptFirstSoA.readEach")

		local rtSum, aotSum, aotSafeSum = 0, 0, 0
		local rtCnt, rtErr = Ion.decodeEachSafe(OptFirstSoA, optBuf, function(i, r)
			assert(r.a == nil and r.z == i, "runtime OptFirstSoA decodeEachSafe row mismatch")
			rtSum += r.z
		end)
		assert(rtErr == nil and rtCnt == 2 and rtSum == 3, "runtime OptFirstSoA decodeEachSafe failed")

		local nAot, pAot = boundOptFirst.readEach(optBuf, 0, function(i, r)
			assert(r.a == nil and r.z == i, "AOT OptFirstSoA readEach row mismatch")
			aotSum += r.z
		end, nil)
		assert(nAot == 2 and pAot == buffer.len(optBuf) and aotSum == 3, "AOT OptFirstSoA readEach failed")

		local nAotS, pAotS = boundOptFirst.readEach(optBuf, 0, function(i, r)
			assert(r.a == nil and r.z == i, "AOT OptFirstSoA readEach safe row mismatch")
			aotSafeSum += r.z
		end, Safety.newCtx(buffer.len(optBuf), Safety.LIMITS.NET))
		assert(nAotS == 2 and pAotS == buffer.len(optBuf) and aotSafeSum == 3, "AOT OptFirstSoA readEach safe failed")

		-- Trailing garbage byte must reject atomically with leaked == 0!
		local badOptBuf = buffer.create(buffer.len(optBuf) + 1)
		buffer.copy(badOptBuf, 0, optBuf, 0, buffer.len(optBuf))
		buffer.writeu8(badOptBuf, buffer.len(optBuf), 0xAB)
		local rtLeaked = 0
		local badRtCnt, badRtErr = Ion.decodeEachSafe(OptFirstSoA, badOptBuf, function()
			rtLeaked += 1
		end)
		assert(badRtCnt == nil and badRtErr ~= nil and rtLeaked == 0, `runtime OptFirstSoA trailing byte leaked {rtLeaked}`)

		local aotLeaked = 0
		local badAotCtx = Safety.newCtx(buffer.len(badOptBuf), Safety.LIMITS.NET)
		local okTrail, trailN, trailP = pcall(boundOptFirst.readEach, badOptBuf, 0, function()
			aotLeaked += 1
		end, badAotCtx)
		assert((not okTrail or trailN < 0 or trailP < 0) and aotLeaked == 0, `AOT OptFirstSoA trailing byte leaked {aotLeaked}`)
	end

	-- Nested soaColumns (array of soaColumns) AOT vs Runtime output shape parity!
	do
		local nestedColsVal = {
			{ x = { 1, 2, 3 } },
			{ x = { 9, 10 } },
		}
		local bRt = Ion.encode(NestedSoACols, nestedColsVal)
		local boundNested = compiled[NestedSoACols.signature]
		assert(boundNested ~= nil, "missing AOT NestedSoACols binding")
		local w = Cursor.new(64)
		boundNested.write(w, nestedColsVal)
		assert(buffer.tostring(Cursor.finish(w)) == buffer.tostring(bRt), "AOT NestedSoACols write wire mismatch")
		local wChk = Cursor.new(64)
		boundNested.writeChecked(wChk, nestedColsVal)
		assert(buffer.tostring(Cursor.finish(wChk)) == buffer.tostring(bRt), "AOT NestedSoACols writeChecked wire mismatch")

		local rtDec = Ion.decode(NestedSoACols, bRt)
		local aotDec, aotPos = boundNested.read(bRt, 0)
		local aotSafeDec, aotSafePos = boundNested.readSafe(bRt, 0, Safety.newCtx(buffer.len(bRt), Safety.LIMITS.NET))
		assert(aotPos == buffer.len(bRt) and aotSafePos == buffer.len(bRt), "AOT NestedSoACols read pos mismatch")
		assert(type(rtDec[1].x) == "table" and type(aotDec[1].x) == "table" and type(aotSafeDec[1].x) == "table", "NestedSoACols must decode columnar tables")
		assert(#aotDec == 2 and aotDec[1].x[1] == 1 and aotDec[1].x[3] == 3 and aotDec[2].x[2] == 10 and aotSafeDec[1].x[2] == 2 and aotSafeDec[2].x[1] == 9, "AOT NestedSoACols output shape mismatch vs runtime")
	end

	-- AOT Delta (keyedArray, struct, map, isolation, opt(bool), nested fallback, >32 fields, hostile) via standalone deltaCompiled
	if deltaCompiled ~= nil then
		assert(deltaCompiled[EntityDelta.signature] ~= nil, "missing EntityDelta in deltaCompiled")
		assert(deltaCompiled[StructDelta.signature] ~= nil, "missing StructDelta in deltaCompiled")
		assert(deltaCompiled[MapDelta.signature] ~= nil, "missing MapDelta in deltaCompiled")
		assert(deltaCompiled[OptBoolDelta.signature] ~= nil, "missing OptBoolDelta in deltaCompiled")
		assert(deltaCompiled[Wide36Delta.signature] ~= nil, "missing Wide36Delta in deltaCompiled")
		assert(deltaCompiled[NestedStructDelta.signature] == nil, "NestedStructDelta must gracefully fall back to runtime")

		local boundEntDelta = Ion.bindDelta(EntityDelta, deltaCompiled)
		local prevEnts = {
			{ id = 10, x = 1, y = 2, z = 3, orientation = 4, animation = 5 },
			{ id = 20, x = 6, y = 7, z = 8, orientation = 9, animation = 10 },
		}
		local nextEntsAligned = {
			{ id = 10, x = 1, y = 2, z = 3, orientation = 4, animation = 5 },
			{ id = 20, x = 9, y = 7, z = 8, orientation = 9, animation = 12 },
		}
		local rtD1 = EntityDelta:encode(prevEnts, nextEntsAligned)
		local aotD1 = boundEntDelta:encode(prevEnts, nextEntsAligned)
		assert(buffer.tostring(rtD1) == buffer.tostring(aotD1), "AOT keyedArray delta aligned wire mismatch")
		local patchedD1 = boundEntDelta:decode(prevEnts, aotD1)
		assert(#patchedD1 == 2 and patchedD1[2].x == 9 and patchedD1[2].animation == 12, "AOT keyedArray delta decode mismatch")

		-- Aligned multi-byte varint count (nc = 150 >= 128) + unchanged-clone skip parity
		do
			local boundBigDelta = Ion.bindDelta(BigKeyedDelta, deltaCompiled)
			local bigBase = table.create(160)
			local bigNext = table.create(160)
			for i = 1, 160 do
				bigBase[i] = { id = i, x = i % 256, y = 2, z = 3, orientation = 4, animation = 5 }
				if i <= 150 then
					bigNext[i] = { id = i, x = (i + 7) % 256, y = 2, z = 3, orientation = 4, animation = 5 }
				elseif i <= 155 then
					-- Distinct table with identical field values (must emit zero bytes & rewind)
					bigNext[i] = { id = i, x = i % 256, y = 2, z = 3, orientation = 4, animation = 5 }
				else
					bigNext[i] = bigBase[i]
				end
			end
			local rtBig = BigKeyedDelta:encode(bigBase, bigNext)
			local aotBig = boundBigDelta:encode(bigBase, bigNext)
			assert(buffer.tostring(rtBig) == buffer.tostring(aotBig), "AOT keyedArray delta nc=150 wire mismatch")
			local decBig, decBigErr = boundBigDelta:decodeSafe(bigBase, aotBig)
			assert(decBigErr == nil and decBig ~= nil and #decBig == 160 and decBig[150].x == (150 + 7) % 256 and decBig[155].x == 155, "AOT keyedArray delta nc=150 decodeSafe mismatch")
		end

		local nextEntsReord = {
			{ id = 20, x = 9, y = 7, z = 8, orientation = 9, animation = 12 },
			{ id = 30, x = 1, y = 1, z = 1, orientation = 1, animation = 1 },
		}
		local rtD2 = EntityDelta:encode(prevEnts, nextEntsReord)
		local aotD2 = boundEntDelta:encode(prevEnts, nextEntsReord)
		assert(buffer.tostring(rtD2) == buffer.tostring(aotD2), "AOT keyedArray delta reorder+add/remove wire mismatch")
		local patchedD2, d2Err = boundEntDelta:decodeSafe(prevEnts, aotD2)
		assert(d2Err == nil and patchedD2 ~= nil and #patchedD2 == 2 and patchedD2[2].id == 30, "AOT keyedArray delta decodeSafe mismatch")

		local boundStructDelta = Ion.bindDelta(StructDelta, deltaCompiled)
		local rtSD = StructDelta:encode(prevEnts[1], { id = 10, x = 99, y = 2, z = 3, orientation = 4, animation = 5 })
		local aotSD = boundStructDelta:encode(prevEnts[1], { id = 10, x = 99, y = 2, z = 3, orientation = 4, animation = 5 })
		assert(buffer.tostring(rtSD) == buffer.tostring(aotSD), "AOT struct delta wire mismatch")
		local patchedSD = boundStructDelta:decode(prevEnts[1], aotSD)
		assert(patchedSD.x == 99 and patchedSD.animation == 5, "AOT struct delta decode mismatch")

		local boundMapDelta = Ion.bindDelta(MapDelta, deltaCompiled)
		local prevMap = { alpha = 1, beta = 2 }
		local nextMap = { beta = 20, gamma = 30 }
		local rtMD = MapDelta:encode(prevMap, nextMap)
		local aotMD = boundMapDelta:encode(prevMap, nextMap)
		assert(buffer.tostring(rtMD) == buffer.tostring(aotMD), "AOT map delta wire mismatch")
		local patchedMD = boundMapDelta:decode(prevMap, aotMD)
		assert(patchedMD.alpha == nil and patchedMD.beta == 20 and patchedMD.gamma == 30, "AOT map delta decode mismatch")

		-- Cross-keyField binding isolation (id-keyed vs slot-keyed on { id = u8, slot = u8, hp = u8 })
		do
			local boundIdD = Ion.bindDelta(IdKeyedDelta, deltaCompiled)
			local boundSlotD = Ion.bindDelta(SlotKeyedDelta, deltaCompiled)
			-- Also explicitly test spoofed compiled table mapping SlotKeyedDelta's signature to IdKeyedDelta's AOT entry!
			local spoofedCompiled = { [SlotKeyedDelta.signature] = deltaCompiled[IdKeyedDelta.signature] }
			local safeSlotFallback = Ion.bindDelta(SlotKeyedDelta, spoofedCompiled)
			assert(safeSlotFallback == SlotKeyedDelta, "Delta.bind must refuse mismatched keyField entry and fall back to runtime")

			local baseDual = { { id = 1, slot = 10, hp = 100 }, { id = 2, slot = 20, hp = 100 } }
			local nextDual = { { id = 1, slot = 10, hp = 80 }, { id = 2, slot = 20, hp = 100 } }
			local idBuf = boundIdD:encode(baseDual, nextDual)
			local slotBuf = boundSlotD:encode(baseDual, nextDual)
			assert(buffer.tostring(idBuf) == buffer.tostring(IdKeyedDelta:encode(baseDual, nextDual)), "IdKeyedDelta AOT wire mismatch")
			assert(buffer.tostring(slotBuf) == buffer.tostring(SlotKeyedDelta:encode(baseDual, nextDual)), "SlotKeyedDelta AOT wire mismatch")
			assert(buffer.tostring(idBuf) ~= buffer.tostring(slotBuf), "IdKeyedDelta and SlotKeyedDelta must encode distinct keys")
			local decSlot, sErr = boundSlotD:decodeSafe(baseDual, slotBuf)
			assert(sErr == nil and decSlot ~= nil and decSlot[1].hp == 80 and decSlot[1].slot == 10, "SlotKeyedDelta decodeSafe mismatch")
		end

		-- Cross-epsilon binding isolation (epsilon = 1 compiled vs epsilon = 0 runtime fallback)
		do
			assert(Eps1Delta.signature ~= Eps0Delta.signature, "expected distinct signatures across epsilon values")
			local boundEps1 = Ion.bindDelta(Eps1Delta, deltaCompiled)
			local boundEps0 = Ion.bindDelta(Eps0Delta, deltaCompiled)
			assert(boundEps0 == Eps0Delta, "Delta.bind must not bind mismatched epsilon entry")
			-- Also explicitly test spoofed compiled map mapping Eps0Delta's signature to Eps1Delta's AOT entry!
			local spoofedEps = { [Eps0Delta.signature] = deltaCompiled[Eps1Delta.signature] }
			assert(Ion.bindDelta(Eps0Delta, spoofedEps) == Eps0Delta, "Delta.bind must refuse mismatched epsilon metadata and fall back to runtime")
			local pBase = { x = 10.0, y = 20.0 }
			local pSmall = { x = 10.5, y = 20.0 }
			local e1Buf = boundEps1:encode(pBase, pSmall)
			local e0Buf = boundEps0:encode(pBase, pSmall)
			assert(buffer.tostring(e1Buf) == buffer.tostring(Eps1Delta:encode(pBase, pSmall)), "Eps1Delta AOT wire mismatch")
			assert(buffer.len(e1Buf) == 1 and buffer.readu8(e1Buf, 0) == 0, "Eps1Delta should suppress 0.5 delta")
			local e0Dec, e0Err = boundEps0:decodeSafe(pBase, e0Buf)
			assert(e0Err == nil and e0Dec ~= nil and e0Dec.x == 10.5, "Eps0Delta must preserve 0.5 delta without binding Eps1 AOT")
		end

		-- opt(bool) field in Delta struct parity across all nil/false/true transitions
		do
			local boundOB = Ion.bindDelta(OptBoolDelta, deltaCompiled)
			local states = {
				{ id = 1, flag = nil },
				{ id = 1, flag = true },
				{ id = 1, flag = false },
				{ id = 1, flag = nil },
				{ id = 1, flag = false },
				{ id = 1, flag = true },
			}
			for i = 1, #states - 1 do
				local a, b = states[i], states[i + 1]
				local rtB = OptBoolDelta:encode(a, b)
				local aotB = boundOB:encode(a, b)
				assert(buffer.tostring(rtB) == buffer.tostring(aotB), `OptBoolDelta transition {i} wire mismatch`)
				local dec, dErr = boundOB:decodeSafe(a, aotB)
				assert(dErr == nil and dec ~= nil and dec.flag == b.flag and dec.id == b.id, `OptBoolDelta transition {i} decodeSafe mismatch`)
			end
		end

		-- Nested struct Delta graceful runtime fallback + parity
		do
			local boundNestedD = Ion.bindDelta(NestedStructDelta, deltaCompiled)
			assert(boundNestedD == NestedStructDelta, "NestedStructDelta must fall back to runtime cleanly")
			local nBase = { id = 1, inner = { x = 10, flag = false } }
			local nNext = { id = 1, inner = { x = 25, flag = true } }
			local nBuf = boundNestedD:encode(nBase, nNext)
			local nDec, nErr = boundNestedD:decodeSafe(nBase, nBuf)
			assert(nErr == nil and nDec ~= nil and nDec.id == 1 and nDec.inner.x == 25 and nDec.inner.flag == true, "NestedStructDelta decodeSafe failed")
		end

		-- >32-field unchanged struct zero-clone parity (36 fields -> multi-word delta mask)
		do
			local boundWide = Ion.bindDelta(Wide36Delta, deltaCompiled)
			local wBase: { [string]: number } = {}
			local wSame: { [string]: number } = {}
			local wMod: { [string]: number } = {}
			for i = 1, 36 do
				local k = string.format("f%02d", i)
				wBase[k] = i
				wSame[k] = i
				wMod[k] = i
			end
			wMod.f35 = 200
			local rtZero = Wide36Delta:encode(wBase, wSame)
			local aotZero = boundWide:encode(wBase, wSame)
			assert(buffer.tostring(rtZero) == buffer.tostring(aotZero), "Wide36Delta zero-change wire mismatch")
			local aotSameRes, aotSameErr = boundWide:decodeSafe(wBase, aotZero)
			assert(aotSameErr == nil and aotSameRes == wBase, "Wide36Delta unchanged decodeSafe must return exact base reference (zero-clone)")
			local aotSameFast = boundWide:decode(wBase, aotZero)
			assert(aotSameFast == wBase, "Wide36Delta unchanged decode must return exact base reference (zero-clone)")

			local rtMod = Wide36Delta:encode(wBase, wMod)
			local aotMod = boundWide:encode(wBase, wMod)
			assert(buffer.tostring(rtMod) == buffer.tostring(aotMod), "Wide36Delta f35 mutation wire mismatch")
			local modRes, modErr = boundWide:decodeSafe(wBase, aotMod)
			assert(modErr == nil and modRes ~= nil and modRes ~= wBase and modRes.f35 == 200 and modRes.f01 == 1 and modRes.f36 == 36, "Wide36Delta f35 decodeSafe mismatch")
		end

		-- keyedArray Delta hostile keyField mutation & duplicate patch/add key rejection (both runtime & AOT!)
		do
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

			local mutateStructBuf = StructDelta:encode(prevEnts[1], { id = 99, x = 1, y = 2, z = 3, orientation = 4, animation = 5 })
			local wMut = Cursor.new(32)
			pushU8(wMut, 1) -- flags = patches only
			pushU8(wMut, 1) -- nc = 1
			pushU8(wMut, 10) -- target key = 10
			pushBuf(wMut, mutateStructBuf)
			local mutBuf = Cursor.finish(wMut)
			local rMut, rMutErr = EntityDelta:decodeSafe(prevEnts, mutBuf)
			local aMut, aMutErr = boundEntDelta:decodeSafe(prevEnts, mutBuf)
			assert(rMut == nil and rMutErr ~= nil, "Runtime EntityDelta must reject keyField mutation in patch")
			assert(aMut == nil and aMutErr ~= nil, "AOT EntityDelta must reject keyField mutation in patch")

			local okPatch = StructDelta:encode(prevEnts[1], { id = 10, x = 55, y = 2, z = 3, orientation = 4, animation = 5 })
			local wDupPatch = Cursor.new(64)
			pushU8(wDupPatch, 1) -- patches
			pushU8(wDupPatch, 2) -- nc = 2
			for _ = 1, 2 do
				pushU8(wDupPatch, 10)
				pushBuf(wDupPatch, okPatch)
			end
			local dupPatchBuf = Cursor.finish(wDupPatch)
			local rDupP, rDupPErr = EntityDelta:decodeSafe(prevEnts, dupPatchBuf)
			local aDupP, aDupPErr = boundEntDelta:decodeSafe(prevEnts, dupPatchBuf)
			assert(rDupP == nil and rDupPErr ~= nil, "Runtime EntityDelta must reject duplicate patch key")
			assert(aDupP == nil and aDupPErr ~= nil, "AOT EntityDelta must reject duplicate patch key")

			local dupAddRow = Ion.encode(Entity, prevEnts[1]) -- id=10 already in prevEnts!
			local wDupAdd1 = Cursor.new(32)
			pushU8(wDupAdd1, 2) -- additions
			pushU8(wDupAdd1, 1) -- na = 1
			pushBuf(wDupAdd1, dupAddRow)
			local dupAddBuf1 = Cursor.finish(wDupAdd1)
			local rDupA1, rDupA1Err = EntityDelta:decodeSafe(prevEnts, dupAddBuf1)
			local aDupA1, aDupA1Err = boundEntDelta:decodeSafe(prevEnts, dupAddBuf1)
			assert(rDupA1 == nil and rDupA1Err ~= nil, "Runtime EntityDelta must reject duplicate add key (existing)")
			assert(aDupA1 == nil and aDupA1Err ~= nil, "AOT EntityDelta must reject duplicate add key (existing)")

			local freshAddRow = Ion.encode(Entity, { id = 50, x = 1, y = 2, z = 3, orientation = 4, animation = 5 })
			local wDupAdd2 = Cursor.new(32)
			pushU8(wDupAdd2, 2) -- additions
			pushU8(wDupAdd2, 2) -- na = 2 (same new id=50 twice!)
			for _ = 1, 2 do
				pushBuf(wDupAdd2, freshAddRow)
			end
			local dupAddBuf2 = Cursor.finish(wDupAdd2)
			local rDupA2, rDupA2Err = EntityDelta:decodeSafe(prevEnts, dupAddBuf2)
			local aDupA2, aDupA2Err = boundEntDelta:decodeSafe(prevEnts, dupAddBuf2)
			assert(rDupA2 == nil and rDupA2Err ~= nil, "Runtime EntityDelta must reject duplicate add key (in-batch)")
			assert(aDupA2 == nil and aDupA2Err ~= nil, "AOT EntityDelta must reject duplicate add key (in-batch)")
		end
	end

	assertParity("Mixed", Mixed, {
		id = 7,
		health = 95,
		position = vec(10, 2, -5),
		velocity = vec(1, 0, -2),
		name = "Knight_1",
		isRunning = true,
		animation = 4,
		team = 2,
	})
	assertParity("Entities", Ion.array(Entity, 1000), {
		{ id = 1, x = 10, y = 20, z = 30, orientation = 40, animation = 2 },
		{ id = 2, x = 50, y = 60, z = 70, orientation = 80, animation = 5 },
	})
	assertParity("Booleans", Ion.array(Ion.bool, 65535), { true, false, true, true, false, false, true, false, true, true })
	assertParity("Strings", Ion.array(Ion.str(65535), 65535), { "hello", "", "openluau ion v0.2!" })
	assertParity("Vectors", Ion.array(Ion.vec3, 65535), { vec(1, 2, 3), vec(-4.5, 0.25, 9.5) })
	assertParity("Snapshots", Ion.array(SnapshotEntity, 1000), {
		{
			id = 1,
			px = 10.5,
			py = 2.0,
			pz = -3.5,
			qx = 100,
			qy = -200,
			qz = 300,
			vx = 1.5,
			vy = 0,
			vz = -2.25,
			hp = 88,
			grounded = true,
			sprinting = false,
			blocking = true,
			stunned = false,
			inCombat = true,
			visible = true,
			targetId = 999,
			action = "Attack",
		},
		{
			id = 2,
			px = -4.0,
			py = 12.0,
			pz = 8.25,
			qx = 0,
			qy = 0,
			qz = 0,
			vx = 0,
			vy = 0,
			vz = 0,
			hp = 100,
			grounded = false,
			sprinting = true,
			blocking = false,
			stunned = true,
			inCombat = false,
			visible = true,
			targetId = nil,
			action = "Idle",
		},
	})
	assertParity("NestedLarge", NestedLarge, {
		id = 1234,
		position = vec(10, 20, 30),
		samples = { 1, 2, 3, 4 },
		text = string.rep("x", 256),
		nested = {
			a = { 10, 20 },
			b = { 30, 40 },
			c = { ok = true, label = "large_1" },
		},
	})
	assertParity("CourierSlot(some)", CourierSlot, {
		index = 3,
		item = { id = 50, kind = 2, rarity = 4, count = 7, durability = 88.5 },
	})
	assertParity("CourierSlot(none)", CourierSlot, {
		index = 4,
		item = nil,
	})
	assertParity("TokenMap", TokenMap, { gold = 1500, gems = 42, xp = 99999 })
	assertParity("Ability(Dash)", Ability, { Kind = "Dash", direction = vec(1, 0, -1) })
	assertParity("Ability(Summon)", Ability, { Kind = "Summon", creature = 5, at = vec(4, 2, 8), count = 3 })

	-- Rejection parity checks
	assertWriteRejects("bits(1)=2", Bits1, 2)
	local badBits1 = buffer.create(1)
	buffer.writeu8(badBits1, 0, 2)
	assertReadRejects("bits(1)=2 wire", Bits1, badBits1)

	assertWriteRejects("opt(bool)=1 standalone", OptBoolStandalone, 1)
	assertWriteRejects("opt(bool)=1 struct", OptBoolStruct, { id = 1, flag = 1 })
	local badOptStruct = Ion.encode(OptBoolStruct, { id = 1, flag = true })
	buffer.writeu8(badOptStruct, 0, 2) -- present=0, value=1 (non-canonical!)
	assertReadRejects("OptBoolStruct non-canonical 2", OptBoolStruct, badOptStruct)

	assertWriteRejects("vec3f16 NaN", Ion.vec3f16, vec(0 / 0, 0, 0))
	assertWriteRejects("vec3f16 +Inf", Ion.vec3f16, vec(0, math.huge, 0))
	local f16NanBuf = buffer.create(6)
	buffer.writeu16(f16NanBuf, 0, 0x7E00) -- f16 NaN
	assertReadRejects("vec3f16 wire NaN", Ion.vec3f16, f16NanBuf)
	local f16InfBuf = buffer.create(6)
	buffer.writeu16(f16InfBuf, 2, 0x7C00) -- f16 +Inf
	assertReadRejects("vec3f16 wire Inf", Ion.vec3f16, f16InfBuf)

	assertWriteRejects("f32 +1e100", Ion.f32, 1e100)
	assertWriteRejects("f32 -1e100", Ion.f32, -1e100)

	local badPad = buffer.create(1)
	buffer.writeu8(badPad, 0, 0x81) -- non-zero bit-header padding
	assertReadRejects("SmallBitStruct non-zero padding", SmallBitStruct, badPad)

	-- Deeply nested struct (18 levels > maxDepth 16): BOTH runtime and AOT reject with depth error!
	local deepBuf = Ion.encode(Deep18, deepVal)
	assertReadRejects("Deep18 nesting depth exceeded", Deep18, deepBuf)

	-- Truncated packets & 65k count-bomb rejection (zero prealloc OOM/panic!)
	local bomb65k = buffer.create(2)
	buffer.writeu16(bomb65k, 0, 65535)
	assertReadRejects("U32Arr 65535 count bomb", U32Arr, bomb65k)
	assertReadRejects("Strings 65535 count bomb", Ion.array(Ion.str(65535), 65535), bomb65k)
	local validMixedBytes = buffer.tostring(Ion.encode(Mixed, {
		id = 1,
		health = 50,
		position = vec(1, 2, 3),
		velocity = vec(4, 5, 6),
		name = "trunc",
		isRunning = false,
		animation = 1,
		team = 1,
	}))
	for cut = 0, #validMixedBytes - 1 do
		assertReadRejects(`Mixed truncated at {cut}`, Mixed, buffer.fromstring(string.sub(validMixedBytes, 1, cut)))
	end

	-- Full-network AOT <-> zero-codegen Runtime interoperability & lifecycle regression suite!
	local p1 = { Name = "P1" } :: any
	local p2 = { Name = "P2" } :: any
	local roster = { p1, p2 }
	local activePeers: { [any]: boolean } = { [p1] = true, [p2] = true }
	local sRecv: any, cRecv1: any, cRecv2: any
	local sSig: string?, cSig: string?
	local pkts: { { to: any?, from: any?, data: buffer, fromServer: boolean, lossy: boolean } } = {}

	local function makeT(isServer: boolean, cIdx: number?)
		return function(_name: string, sig: string, _timeout: number, receive: any)
			if isServer then
				sSig = sig
				sRecv = receive
			elseif cIdx == 1 then
				cSig = sig
				cRecv1 = receive
			else
				cRecv2 = receive
			end
			local senderPeer = if cIdx == 2 then p2 else p1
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
					table.insert(pkts, { to = player, from = senderPeer, data = data, fromServer = isServer, lossy = lossy })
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

	-- Part A: AOT Server ({ validate = true, stats = true }) <-> Runtime Client1 & AOT Client2
	local srv = Ion.net("ParityNet", netSchema, { compiled = compiled, validate = true, stats = true }, makeT(true))
	local cli1 = Ion.net("ParityNet", netSchema, { validate = true, stats = true }, makeT(false, 1))
	local cli2 = Ion.net("ParityNet", netSchema, { compiled = compiled, validate = true, stats = true }, makeT(false, 2))
	assert(sSig == cSig, `AOT vs Runtime handshake signature mismatch: {tostring(sSig)} vs {tostring(cSig)}`)

	local function pump()
		local i = 1
		while i <= #pkts do
			local pkt = pkts[i]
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
		table.clear(pkts)
	end

	local gotU8: { number } = {}
	local gotPing = 0
	local u8Conn = srv.U8.on(function(_p, v)
		table.insert(gotU8, v)
	end)
	local pingConn = srv.Ping.on(function(_p)
		gotPing += 1
	end)
	cli1.U8.send(11)
	cli1.Ping.send()
	cli1.U8.send(22)
	cli1.flush()
	pump()
	assert(#gotU8 == 2 and gotU8[1] == 11 and gotU8[2] == 22 and gotPing == 1, "Runtime client -> AOT server interop failed")

	-- AOT validate=true rollback: invalid outbound send fails without dropping prior queued message!
	cli2.U8.send(33)
	local okBadSend = pcall(function()
		cli2.U8.send(999)
	end)
	assert(not okBadSend, "AOT validate=true should reject U8=999")
	cli2.flush()
	pump()
	assert(#gotU8 == 3 and gotU8[3] == 33, "AOT validate=true rollback lost prior queued message")

	-- REAL AOT server frame-atomicity test: capture REAL U8 wire event + invalid trailing byte -> 0 callbacks!
	cli1.U8.send(99)
	cli1.flush()
	assert(#pkts == 1, "expected captured U8 packet")
	local validU8 = pkts[1].data
	table.clear(pkts)
	local bad = buffer.create(buffer.len(validU8) + 1)
	buffer.copy(bad, 0, validU8, 0, buffer.len(validU8))
	buffer.writeu8(bad, buffer.len(validU8), 240) -- invalid trailing event ID!
	sRecv(p1, bad, false)
	assert(#gotU8 == 3 and gotPing == 1, "AOT server leaked callbacks on hostile frame with valid U8 prefix")

	-- Also test truncated trailing valid U8 event -> 0 callbacks!
	local badTrunc = buffer.create(buffer.len(validU8) + 1)
	buffer.copy(badTrunc, 0, validU8, 0, buffer.len(validU8))
	buffer.writeu8(badTrunc, buffer.len(validU8), buffer.readu8(validU8, 0))
	sRecv(p1, badTrunc, false)
	assert(#gotU8 == 3 and gotPing == 1, "AOT server leaked callbacks on truncated trailing event")
	u8Conn.Disconnect()
	pingConn.Disconnect()

	-- Re-entrant Disconnect() of listener #1 inside callback while listener #2 is registered (AOT SERVER)
	local srvL1, srvL2 = 0, 0
	local srvC1: Ion.Connection
	srvC1 = srv.U8.on(function(_p, _v)
		srvL1 += 1
		srvC1.Disconnect()
	end)
	local srvC2 = srv.U8.on(function(_p, _v)
		srvL2 += 1
	end)
	cli2.U8.send(5)
	cli2.flush()
	pump()
	assert(srvL1 == 1 and srvL2 == 1, `AOT server re-entrant Disconnect failed ({srvL1}/{srvL2})`)
	cli2.U8.send(6)
	cli2.flush()
	pump()
	assert(srvL1 == 1 and srvL2 == 2, `AOT server disconnected listener #1 fired again ({srvL1}/{srvL2})`)
	srvC2.Disconnect()

	-- Throwing sync AOT server listener recovery
	local afterThrow = 0
	local throwConn = srv.U8.on(function(_p, v)
		if v == 13 then
			error("aot sync listener boom")
		end
		afterThrow += v
	end)
	cli2.U8.send(13)
	cli2.flush()
	pcall(pump)
	table.clear(pkts)
	cli2.U8.send(42)
	cli2.flush()
	pump()
	assert(afterThrow == 42, `AOT throwing sync server listener broke subsequent frame ({afterThrow})`)
	throwConn.Disconnect()

	-- Broadcast + private + sendList + sendExcept ordering from AOT server to Runtime cli1 & AOT cli2
	local log1: { string }, log2: { string } = {}, {}
	local sc1 = cli1.Score.on(function(a, b)
		table.insert(log1, `{a}:{b}`)
	end)
	local sc2 = cli2.Score.on(function(a, b)
		table.insert(log2, `{a}:{b}`)
	end)
	srv.Score.broadcast(1, 10)
	srv.Score.send(p1, 2, -5)
	srv.Score.broadcast(3, 20)
	srv.Score.sendList({ p1 }, 4, 40)
	srv.Score.sendExcept(p1, 5, 50)
	srv.flush()
	pump()
	assert(table.concat(log1, ",") == "1:10,2:-5,3:20,4:40", `cli1 ordering mismatch: {table.concat(log1, ",")}`)
	assert(table.concat(log2, ",") == "1:10,3:20,5:50", `cli2 ordering mismatch: {table.concat(log2, ",")}`)
	sc1.Disconnect()
	sc2.Disconnect()

	-- Re-entrant Disconnect() on AOT CLIENT
	local cliL1, cliL2 = 0, 0
	local cliC1: Ion.Connection
	cliC1 = cli2.Score.on(function(_a, _b)
		cliL1 += 1
		cliC1.Disconnect()
	end)
	local cliC2 = cli2.Score.on(function(_a, _b)
		cliL2 += 1
	end)
	srv.Score.send(p2, 1, 2)
	srv.flush()
	pump()
	assert(cliL1 == 1 and cliL2 == 1, `AOT client re-entrant Disconnect failed ({cliL1}/{cliL2})`)
	srv.Score.send(p2, 3, 4)
	srv.flush()
	pump()
	assert(cliL1 == 1 and cliL2 == 2, `AOT client disconnected listener #1 fired again ({cliL1}/{cliL2})`)
	cliC2.Disconnect()

	-- AOT client mid-batch Disconnect() on message #1 of a 3-message same-ID batch
	local aotBatchHits = 0
	local aotOneShot: Ion.Connection
	aotOneShot = cli2.Score.on(function(_a, _b)
		aotBatchHits += 1
		aotOneShot.Disconnect()
	end)
	srv.Score.send(p2, 1, 1)
	srv.Score.send(p2, 2, 2)
	srv.Score.send(p2, 3, 3)
	srv.flush()
	pump()
	assert(aotBatchHits == 1, `AOT client mid-batch Disconnect expected 1 hit, got {aotBatchHits}`)

	-- Unreliable, immediate, and onAsync on AOT
	local gotLossy, gotFast, asyncSrv, asyncCli = 0, 0, 0, 0
	local lConn = srv.Lossy.on(function(_p, v)
		gotLossy = v
	end)
	local fConn = cli2.Fast.on(function(v)
		gotFast = v
	end)
	local asConn = srv.Lossy.onAsync(function(_p, v)
		asyncSrv += v
	end)
	local acConn = cli2.Fast.onAsync(function(v)
		asyncCli += v
	end)
	cli2.Lossy.send(515)
	cli2.flush()
	assert(#pkts == 1 and pkts[1].lossy == true, "AOT unreliable channel must set lossy=true")
	srv.Fast.send(p2, 88)
	assert(#pkts == 2, "AOT immediate channel must send without flush")
	pump()
	assert(gotLossy == 515 and asyncSrv == 515 and gotFast == 88 and asyncCli == 88, "AOT unreliable/immediate/onAsync failed")
	lConn.Disconnect()
	fConn.Disconnect()
	asConn.Disconnect()
	acConn.Disconnect()

	-- RPC over AOT server <-> AOT client2
	srv.Lookup.handle(function(_p, id)
		return id == 42
	end)
	local rpcOut: boolean? = nil
	local co = coroutine.create(function()
		rpcOut = cli2.Lookup.call(42, 0)
	end)
	assert(coroutine.resume(co))
	pump()
	assert(rpcOut == true, "AOT RPC roundtrip failed")

	-- AOT stats=true accuracy
	local stSrv = srv.stats()
	local stCli = cli2.stats()
	assert(stSrv.U8.received >= 5 and stSrv.Score.sent >= 9 and stSrv.Fast.sent == 1 and stCli.Fast.received == 1, "AOT stats inaccurate")

	-- AOT client mid-batch destroy() on message #1 of a 3-message same-ID batch
	local aotDestroyHits = 0
	cli2.Score.on(function(_a, _b)
		aotDestroyHits += 1
		cli2.destroy()
	end)
	srv.Score.send(p2, 10, 10)
	srv.Score.send(p2, 20, 20)
	srv.Score.send(p2, 30, 30)
	srv.flush()
	pump()
	assert(aotDestroyHits == 1, `AOT client mid-batch destroy expected 1 hit, got {aotDestroyHits}`)

	cli1.destroy()
	cli2.destroy()
	srv.destroy()

	-- AOT server sendExcept after destroy() with 1 excluded player MUST error!
	roster = { p1 }
	local okDeadExcept = pcall(function()
		srv.Score.sendExcept(p1, 1, 2)
	end)
	assert(not okDeadExcept, "AOT server sendExcept after destroy must error")
	roster = { p1, p2 }

	-- Part B: AOT-client -> Runtime-server interop!
	table.clear(pkts)
	local rtSrv = Ion.net("ParityInterop", netSchema, { validate = true, stats = true }, makeT(true))
	local aotCli = Ion.net("ParityInterop", netSchema, { compiled = compiled, validate = true, stats = true }, makeT(false, 1))
	assert(sSig == cSig, "Runtime server vs AOT client handshake signature mismatch")

	local rtGotU8, rtGotLossy, aotGotScore, aotGotFast = 0, 0, "", 0
	rtSrv.U8.on(function(_p, v)
		rtGotU8 = v
	end)
	rtSrv.Lossy.on(function(_p, v)
		rtGotLossy = v
	end)
	rtSrv.Lookup.handle(function(_p, id)
		return id == 7
	end)
	aotCli.Score.on(function(a, b)
		aotGotScore = `{a}:{b}`
	end)
	aotCli.Fast.on(function(v)
		aotGotFast = v
	end)

	aotCli.U8.send(73)
	aotCli.Lossy.send(909)
	aotCli.flush()
	rtSrv.Score.send(p1, 9, -3)
	rtSrv.Fast.send(p1, 64)
	rtSrv.flush()
	pump()
	assert(rtGotU8 == 73 and rtGotLossy == 909 and aotGotScore == "9:-3" and aotGotFast == 64, "AOT-client <-> Runtime-server interop failed")

	local interopRpc: boolean? = nil
	local co2 = coroutine.create(function()
		interopRpc = aotCli.Lookup.call(7, 0)
	end)
	assert(coroutine.resume(co2))
	pump()
	assert(interopRpc == true, "AOT-client -> Runtime-server RPC failed")

	-- Part C: Wire v0.2 sendMany / broadcastMany / onBatch / onView / sendRaw AOT <-> Runtime interop!
	local rtBatchGot: { number } = {}
	local aotBatchGot: { number } = {}
	local aotViewSum = 0
	rtSrv.U8.onBatch(function(_p, items)
		for _, v in items do
			table.insert(rtBatchGot, v)
		end
	end)
	aotCli.I8.onBatch(function(items)
		for _, v in items do
			table.insert(aotBatchGot, v)
		end
	end)
	aotCli.EntitySoA.onView(function(_i, row)
		aotViewSum += row.id
	end)
	aotCli.U8.sendMany({ 1, 2, 3, 4 })
	aotCli.flush()
	rtSrv.I8.broadcastMany({ -10, 0, 10 })
	rtSrv.EntitySoA.send(p1, soaSample)
	rtSrv.flush()
	pump()
	assert(#rtBatchGot == 4 and rtBatchGot[4] == 4, "AOT-client sendMany -> Runtime-server onBatch failed")
	assert(#aotBatchGot == 3 and aotBatchGot[1] == -10 and aotBatchGot[3] == 10, "Runtime-server broadcastMany -> AOT-client onBatch failed")
	assert(aotViewSum == 65, `Runtime-server SoA -> AOT-client onView mismatch ({aotViewSum})`)

	aotCli.destroy()
	rtSrv.destroy()

	local function schemaIds(schema: { [string]: any }): { [string]: number }
		local names = {}
		for k in schema do
			table.insert(names, k)
		end
		table.sort(names)
		local ids: { [string]: number } = {}
		for i, k in names do
			ids[k] = i - 1
		end
		return ids
	end

	-- Part D: Hostile NaN/Inf in SoA fixed columns (f64, vec3f16, f32) + BBUnit padding over AOT server receiveServer -> leaked == 0!
	do
		table.clear(pkts)
		local secSrv = Ion.net("SecParityNet", netSchema, { compiled = compiled, validate = true }, makeT(true))
		local secIds = schemaIds(netSchema)
		local leaked = 0
		secSrv.U8.on(function()
			leaked += 1
		end)
		secSrv.HostileFloatSoA.on(function()
			leaked += 1
		end)
		secSrv.BBUnit.on(function()
			leaked += 1
		end)

		local validPrefix = buffer.create(2)
		buffer.writeu8(validPrefix, 0, secIds.U8)
		buffer.writeu8(validPrefix, 1, 7)
		local baseSoABuf = Ion.encode(HostileFloatSoA, { { id = 1, d = 1.5, v = vec(1, 2, 3), f = 0.5 } })
		-- Layout of HostileFloatSoA(n=1): count(u8=1B @0) + fixedFields in alphabetical key order:
		-- d(f64=8B @1), f(f32=4B @9), id(u8=1B @13), v(vec3f16=6B @14)
		assert(buffer.len(baseSoABuf) == 1 + 8 + 4 + 1 + 6 and buffer.readf64(baseSoABuf, 1) == 1.5 and buffer.readf32(baseSoABuf, 9) == 0.5 and buffer.readu8(baseSoABuf, 13) == 1, `unexpected HostileFloatSoA layout ({buffer.len(baseSoABuf)}B)`)
		local function concatFrame(prefixBuf: buffer, chId: number, payloadBuf: buffer): buffer
			local pLen = buffer.len(prefixBuf)
			local payLen = buffer.len(payloadBuf)
			local out = buffer.create(pLen + 1 + payLen)
			buffer.copy(out, 0, prefixBuf, 0, pLen)
			buffer.writeu8(out, pLen, chId)
			buffer.copy(out, pLen + 1, payloadBuf, 0, payLen)
			return out
		end

		local hostilePayloads: { { string | buffer } } = {}
		do
			local b = buffer.create(buffer.len(baseSoABuf))
			buffer.copy(b, 0, baseSoABuf, 0, buffer.len(baseSoABuf))
			buffer.writef64(b, 1, 0 / 0) -- f64 NaN
			table.insert(hostilePayloads, { "f64 NaN", b })
		end
		do
			local b = buffer.create(buffer.len(baseSoABuf))
			buffer.copy(b, 0, baseSoABuf, 0, buffer.len(baseSoABuf))
			buffer.writef64(b, 1, math.huge) -- f64 +Inf
			table.insert(hostilePayloads, { "f64 +Inf", b })
		end
		do
			local b = buffer.create(buffer.len(baseSoABuf))
			buffer.copy(b, 0, baseSoABuf, 0, buffer.len(baseSoABuf))
			buffer.writef32(b, 9, 0 / 0) -- f32 NaN
			table.insert(hostilePayloads, { "f32 NaN", b })
		end
		do
			local b = buffer.create(buffer.len(baseSoABuf))
			buffer.copy(b, 0, baseSoABuf, 0, buffer.len(baseSoABuf))
			buffer.writeu16(b, 14, 0x7E00) -- vec3f16 NaN
			table.insert(hostilePayloads, { "vec3f16 NaN", b })
		end
		do
			local b = buffer.create(buffer.len(baseSoABuf))
			buffer.copy(b, 0, baseSoABuf, 0, buffer.len(baseSoABuf))
			buffer.writeu16(b, 16, 0x7C00) -- vec3f16 +Inf
			table.insert(hostilePayloads, { "vec3f16 +Inf", b })
		end
		for _, entry in hostilePayloads do
			local label = entry[1] :: string
			local badPayload = entry[2] :: buffer
			sRecv(p1, concatFrame(validPrefix, secIds.HostileFloatSoA, badPayload), false)
			assert(leaked == 0, `AOT server receiveServer leaked {leaked} callbacks on HostileFloatSoA {label}`)
		end

		-- Hostile BBUnit with non-zero padding bit over AOT server receiveServer -> leaked == 0!
		local badBBPay = Ion.encode(BBUnit, { id = 1, x = 2.0, moving = true, crouched = false })
		buffer.writeu8(badBBPay, 0, bit32.bor(buffer.readu8(badBBPay, 0), 0x80))
		sRecv(p1, concatFrame(validPrefix, secIds.BBUnit, badBBPay), false)
		assert(leaked == 0, `AOT server receiveServer leaked {leaked} callbacks on hostile BBUnit padding`)

		secSrv.destroy()

		-- Also verify SoA vec2 NaN/Inf & rot48 non-zero padding bit over runtime server receive -> leaked == 0!
		local Vec2RotSoASchema = {
			Ping = Ion.toServer(Ion.u8),
			V2SoA = Ion.toServer(Ion.soa(Ion.struct({ v = Ion.vec2 }), { max = 8 })),
			RotSoA = Ion.toServer(Ion.soa(Ion.struct({ r = Ion.rot48 }), { max = 8 })),
		}
		local vrSrv = Ion.net("Vec2RotSoANet", Vec2RotSoASchema, { validate = true }, makeT(true))
		local vrIds = schemaIds(Vec2RotSoASchema)
		local vrLeaked = 0
		vrSrv.Ping.on(function()
			vrLeaked += 1
		end)
		vrSrv.V2SoA.on(function()
			vrLeaked += 1
		end)
		vrSrv.RotSoA.on(function()
			vrLeaked += 1
		end)
		local vrPref = buffer.create(2)
		buffer.writeu8(vrPref, 0, vrIds.Ping)
		buffer.writeu8(vrPref, 1, 1)

		local badV2Nan = buffer.create(9)
		buffer.writeu8(badV2Nan, 0, 1)
		buffer.writef32(badV2Nan, 1, 0 / 0)
		buffer.writef32(badV2Nan, 5, 1.0)
		sRecv(p1, concatFrame(vrPref, vrIds.V2SoA, badV2Nan), false)
		assert(vrLeaked == 0, `SoA vec2 NaN leaked {vrLeaked}`)

		local badV2Inf = buffer.create(9)
		buffer.writeu8(badV2Inf, 0, 1)
		buffer.writef32(badV2Inf, 1, 1.0)
		buffer.writef32(badV2Inf, 5, math.huge)
		sRecv(p1, concatFrame(vrPref, vrIds.V2SoA, badV2Inf), false)
		assert(vrLeaked == 0, `SoA vec2 Inf leaked {vrLeaked}`)

		local badRot48 = buffer.create(7)
		buffer.writeu8(badRot48, 0, 1)
		buffer.writeu16(badRot48, 5, 0x8000) -- non-zero padding bit at offset +4 of rot48
		sRecv(p1, concatFrame(vrPref, vrIds.RotSoA, badRot48), false)
		assert(vrLeaked == 0, `SoA rot48 padding bit leaked {vrLeaked}`)

		vrSrv.destroy()
	end

	-- Part E: >32-channel AOT network (35 channels): soaColumns, onView, u8 primitives, itemsLeft DoS 0-arg flood, stale RPC Disconnect, destroy safety!
	if bigCompiled ~= nil then
		assert(type(bigCompiled.create) == "function", "expected bigCompiled.create for 35-channel network")
		table.clear(pkts)
		local bigSrv = Ion.net("Big35Net", bigNetSchema, { compiled = bigCompiled, validate = true, stats = true }, makeT(true))
		local bigCli = Ion.net("Big35Net", bigNetSchema, { compiled = bigCompiled, validate = true, stats = true }, makeT(false, 1))
		local bigIds = schemaIds(bigNetSchema)

		local gotCh01, gotCh30, gotPrimU8, gotColsCount, gotViewSum, gotPing0 = 0, 0, 0, 0, 0, 0
		bigCli.Ch01.on(function(v)
			gotCh01 = v
		end)
		bigSrv.Ch30.on(function(_p, v)
			gotCh30 = v
		end)
		bigSrv.PrimU8.on(function(_p, v)
			gotPrimU8 = v
		end)
		bigCli.Cols.on(function(cols)
			gotColsCount = #cols.id
		end)
		bigCli.ViewSoA.onView(function(_i, row)
			gotViewSum += row.id
		end)
		bigSrv.Ping0.on(function()
			gotPing0 += 1
		end)

		bigSrv.Ch01.send(p1, 11)
		bigSrv.Cols.send(p1, { id = { 1, 2, 3 }, x = { 4, 5, 6 }, y = { 7, 8, 9 }, z = { 1, 2, 3 }, orientation = { 0, 0, 0 }, animation = { 1, 1, 1 } })
		bigSrv.ViewSoA.send(p1, soaSample)
		bigSrv.flush()
		bigCli.Ch30.send(30)
		bigCli.PrimU8.send(77)
		bigCli.Ping0.send()
		bigCli.flush()
		pump()
		assert(gotCh01 == 11 and gotCh30 == 30 and gotPrimU8 == 77 and gotColsCount == 3 and gotViewSum == 65 and gotPing0 == 1, `35-channel AOT interop mismatch (ch01={gotCh01} ch30={gotCh30} prim={gotPrimU8} cols={gotColsCount} view={gotViewSum} ping0={gotPing0})`)

		-- itemsLeft DoS coalesced 0-arg flood rejection on AOT server receiveServer!
		local pingBefore = gotPing0
		local floodCount = Safety.LIMITS.NET.maxItems + 16
		local wFlood = Cursor.new(16)
		do
			local b = Cursor.ensure(wFlood, 10)
			buffer.writeu8(b, 0, 254) -- BATCH_OPCODE
			buffer.writeu8(b, 1, bigIds.Ping0)
			wFlood.pos = Cursor.writeVarUint(b, 2, floodCount)
		end
		sRecv(p1, Cursor.finish(wFlood), false)
		assert(gotPing0 == pingBefore, `AOT server failed to reject coalesced 0-arg flood (got {gotPing0 - pingBefore} leaks)`)

		-- Also repeated individual 0-arg frames exceeding maxItems in one packet -> 0 leaks!
		local repFlood = buffer.create(Safety.LIMITS.NET.maxItems + 5)
		buffer.fill(repFlood, 0, bigIds.Ping0)
		sRecv(p1, repFlood, false)
		assert(gotPing0 == pingBefore, `AOT server failed to reject repeated 0-arg flood (got {gotPing0 - pingBefore} leaks)`)

		-- Stale RPC Disconnect() handle must NOT unregister a newer registration of the same function fn!
		local function echoFn(_p: any, v: number): number
			return v + 100
		end
		local h1 = bigSrv.Echo.handle(echoFn)
		local h2 = bigSrv.Echo.handle(echoFn)
		h1.Disconnect() -- stale handle!
		local rpcRes: number? = nil
		local coEcho = coroutine.create(function()
			rpcRes = bigCli.Echo.call(23, 0)
		end)
		assert(coroutine.resume(coEcho))
		pump()
		assert(rpcRes == 123, `AOT stale RPC Disconnect unregistered active handler (got {tostring(rpcRes)})`)
		h2.Disconnect()
		local rpcAfterErr = false
		local coEcho2 = coroutine.create(function()
			local okCall = pcall(function()
				bigCli.Echo.call(23, 0)
			end)
			rpcAfterErr = not okCall
		end)
		assert(coroutine.resume(coEcho2))
		pump()
		assert(rpcAfterErr, "active RPC handle Disconnect must unregister handler")

		-- destroy() idempotency & post-destroy send safety on >32-channel AOT network
		bigCli.destroy()
		bigCli.destroy()
		bigSrv.destroy()
		bigSrv.destroy()
		assert(not pcall(function()
			bigSrv.Ch01.send(p1, 1)
		end), "35-channel AOT server send after destroy must error")
		assert(not pcall(function()
			bigCli.PrimU8.send(1)
		end), "35-channel AOT client send after destroy must error")
	end

	print(`PASSED 100% bit-for-bit AOT vs runtime codec + full-network parity ({compN}/{totalN} codecs)`)
else
	print(source)
end
