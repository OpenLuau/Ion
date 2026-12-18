--!strict
--!optimize 2
--!native

-- Columnar Structure-of-Arrays (SoA) Codec.
-- Transposes homogeneous struct arrays into contiguous per-field byte columns:
--   - Dramatically improves Zstd-L1 compressibility (identical field streams stay contiguous).
--   - Accepts EITHER row arrays `{ Entity }` OR native ECS/Jecs column tables `{ id = {...}, hp = {...} }`.
--   - Supports optional delta+zigzag coding on integer columns (e.g. monotonic IDs -> 1 byte/entity!)
--     and writes optional presence masks + values straight into the growing cursor (zero intermediate tables!).

local Codecs = require("./Codecs")
local Cursor = require("./Cursor")
local Plan = require("./Plan")
local Safety = require("./Safety")

type AnyCodec = Codecs.AnyCodec
type Writer = Cursor.Writer
type SafeCtx = Safety.SafeCtx
type StructPlan = Plan.StructPlan

local ensure = Cursor.ensure
local writeVarUint, readVarUint, readVarUintSafe = Cursor.writeVarUint, Cursor.readVarUint, Cursor.readVarUintSafe
local zigzagEncode, zigzagDecode = Cursor.zigzagEncode, Cursor.zigzagDecode
local packF16, unpackF16, unpackF16Safe = Cursor.packF16, Cursor.unpackF16, Cursor.unpackF16Safe
local checkBounds, checkItems, checkZeroPadding = Safety.checkBounds, Safety.checkItems, Safety.checkZeroPadding
local enterDepth, leaveDepth = Safety.enterDepth, Safety.leaveDepth
local HAS_VEC3_OPS = Cursor.HAS_VEC3_OPS
local bufferExt: any = buffer
local NATIVE_VEC3 = Cursor.NATIVE_VEC3
local makeVec3 = Cursor.makeVec3
local F32_MAX = 3.4028234663852886e38

export type SoARowOptions = {
	read max: number?, -- maximum number of rows permitted (infers u8/u16/varint length prefix)
	read delta: (boolean | { string })?, -- enable zigzag-delta coding on all or selected integer columns
}

export type SoAOptions = {
	read max: number?, -- maximum number of rows permitted (infers u8/u16/varint length prefix)
	read mode: ("rows" | "columns")?, -- decode output shape: array of row structs or per-field column arrays
	read delta: (boolean | { string })?, -- enable zigzag-delta coding on all or selected integer columns
}

local function sfailSoA(ctx: SafeCtx, msg: string): (any, number, number)
	leaveDepth(ctx)
	if ctx.noThrow then
		ctx.err = msg
		return nil, -1, 0
	end
	error(msg, 0)
end

local DELTA_INT_KINDS: { [string]: boolean } = {
	u8 = true,
	u16 = true,
	u32 = true,
	i8 = true,
	i16 = true,
	i32 = true,
	varint = true,
	zigzag = true,
}

local DELTA_INT_BOUNDS: { [string]: { number } } = {
	u8 = { 0, 255 },
	u16 = { 0, 65535 },
	u32 = { 0, 4294967295 },
	i8 = { -128, 127 },
	i16 = { -32768, 32767 },
	i32 = { -2147483648, 2147483647 },
}

local function hasFieldFlag(opt: (boolean | { string })?, key: string): boolean
	if opt == true then
		return true
	end
	if type(opt) == "table" then
		return table.find(opt, key) ~= nil
	end
	return false
end

local SoA = {}

function SoA.soa(structCodec: AnyCodec, opts: SoAOptions?): AnyCodec
	if type(structCodec) ~= "table" or structCodec.kind ~= "struct" or structCodec._plan == nil then
		error("Ion.soa: expected an Ion.struct codec", 3)
	end
	local plan: StructPlan = structCodec._plan
	local o: SoAOptions = opts or {}
	local prefix, maxN = Plan.prefixForMax(o.max)
	local colMode = o.mode == "columns"

	local keys = plan.keys
	local bitFields = plan.bitFields
	local fixedFields = plan.fixedFields
	local dynFields = plan.dynFields
	local fc = #fixedFields
	local dc = #dynFields
	local bc = #bitFields

	-- Precompute template for row reconstruction
	local template: { [string]: any } = {}
	for _, k in keys do
		local isOpt = false
		for _, bf in bitFields do
			if bf.key == k and bf.kind == "opt_bool" then
				isOpt = true
				break
			end
		end
		if not isOpt then
			for _, df in dynFields do
				if df.key == k and df.kind == "opt" then
					isOpt = true
					break
				end
			end
		end
		if not isOpt then
			template[k] = false
		end
	end
	table.freeze(template)

	-- Identify bools, opt_bools, and other bit fields for contiguous bit-header columns
	local boolKeys = {} :: { string }
	local optBoolKeys = {} :: { string }
	local obKeys, obW, obWB, obWBC, obRB, obRBS = {} :: { string }, {} :: { number }, {} :: { any }, {} :: { any }, {} :: { any }, {} :: { any }
	local nBools, nOptBools, nOB = 0, 0, 0
	for i = 1, bc do
		local s = bitFields[i]
		if s.kind == "bit" and s.codec.kind == "bool" then
			nBools += 1
			boolKeys[nBools] = s.key
		elseif s.kind == "opt_bool" then
			nOptBools += 1
			optBoolKeys[nOptBools] = s.key
		elseif s.kind == "bit" then
			nOB += 1
			obKeys[nOB], obW[nOB] = s.key, s.bitWidth
			obWB[nOB], obWBC[nOB] = s.codec.writeBits, s.codec.writeBitsChecked
			obRB[nOB], obRBS[nOB] = s.codec.readBits, s.codec.readBitsSafe
		end
	end

	-- Per-fixed-field column descriptors
	local fKeys = table.create(fc) :: { string }
	local fKinds = table.create(fc) :: { string }
	local fSizes = table.create(fc) :: { number }
	local fW = table.create(fc) :: { any }
	local fWC = table.create(fc) :: { any }
	local fR = table.create(fc) :: { any }
	local fRS = table.create(fc) :: { any }
	local fDelta = table.create(fc) :: { boolean }
	local fDeltaLo = table.create(fc) :: { number? }
	local fDeltaHi = table.create(fc) :: { number? }
	local fBoundsOnly = table.create(fc) :: { boolean }
	local deltaSigParts: { string } = {}
	for i = 1, fc do
		local s = fixedFields[i]
		fKeys[i] = s.key
		fKinds[i] = s.codec.kind
		fSizes[i] = s.byteSize
		fW[i], fWC[i] = s.codec.writeAt, s.codec.writeCheckedAt
		fR[i], fRS[i] = s.codec.readAt, s.codec.readSafeAt
		fBoundsOnly[i] = s.codec.boundsSafeOnly == true
		local useD = DELTA_INT_KINDS[s.codec.kind] == true and hasFieldFlag(o.delta, s.key)
		fDelta[i] = useD
		if useD then
			local bounds = DELTA_INT_BOUNDS[s.codec.kind]
			if bounds ~= nil then
				fDeltaLo[i] = bounds[1]
				fDeltaHi[i] = bounds[2]
			end
			table.insert(deltaSigParts, Plan.encodeToken(s.key))
		end
	end

	-- Minimum encoded bits per row for accurate checkItems budget validation
	local minRowBits = nBools + nOptBools * 2
	for oi = 1, nOB do
		minRowBits += obW[oi]
	end
	for fi = 1, fc do
		minRowBits += if fDelta[fi] then 8 else fSizes[fi] * 8
	end
	for di = 1, dc do
		local s = dynFields[di]
		if s.kind == "opt" then
			minRowBits += 1
		else
			minRowBits += s.codec.minBits
		end
	end

	-- Detect whether input is a native column table `{ [fieldKey] = { ... } }` vs a row array `{ { ... } }`.
	local probeKey: string? = keys[1]
	for _, k in keys do
		if template[k] ~= nil then
			probeKey = k
			break
		end
	end
	local function isColumnInput(v: any): boolean
		return type(v) == "table" and v[1] == nil and probeKey ~= nil and type(v[probeKey]) == "table"
	end

	local function writeCount(w: Writer, n: number)
		Cursor.writePrefix(w, prefix, n)
	end

	local function readCount(b: buffer, pos: number, ctx: SafeCtx?): (number, number)
		if ctx ~= nil then
			local n: number, np: number
			if prefix == "u8" then
				checkBounds(ctx, pos, 1)
				n, np = buffer.readu8(b, pos), pos + 1
			elseif prefix == "u16" then
				checkBounds(ctx, pos, 2)
				n, np = buffer.readu16(b, pos), pos + 2
			else
				n, np = readVarUintSafe(b, pos, ctx.len)
			end
			if n > maxN then
				error(`Ion.soa: length {n} > {maxN}`, 0)
			end
			checkItems(ctx, n, ctx.len - np, minRowBits)
			return n, np
		end
		if prefix == "u8" then
			return buffer.readu8(b, pos), pos + 1
		elseif prefix == "u16" then
			return buffer.readu16(b, pos), pos + 2
		end
		return readVarUint(b, pos)
	end

	local function writeSoA(w: Writer, input: any, checked: boolean)
		if checked and type(input) ~= "table" then
			error("Ion.soa: expected row array or column table", 0)
		end
		local asCols = isColumnInput(input)
		local n = if asCols then #(input[probeKey] :: { any }) else #input
		if checked and n > maxN then
			error(`Ion.soa: length {n} > {maxN}`, 0)
		end
		writeCount(w, n)
		if n == 0 then
			return
		end

		-- 1) Bit columns: each boolean packed 8-per-byte in its own contiguous bitmask stream!
		-- Contiguous per-field bitmasks compress way better under Zstd than interleaved headers.
		local maskBytes = math.ceil(n / 8)
		for bi = 1, nBools do
			local k = boolKeys[bi]
			local b = ensure(w, maskBytes)
			local p = w.pos
			local full = n // 8
			local idx = 1
			if asCols then
				local col = input[k]
				if checked then
					if type(col) ~= "table" then
						error(`Ion.soa: missing boolean column "{k}"`, 0)
					end
					for _ = 1, full do
						local v0, v1, v2, v3, v4, v5, v6, v7 = col[idx], col[idx + 1], col[idx + 2], col[idx + 3], col[idx + 4], col[idx + 5], col[idx + 6], col[idx + 7]
						if type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then
							error(`Ion.soa: expected boolean for "{k}"`, 0)
						end
						local byte = (if v0 then 1 else 0) + (if v1 then 2 else 0) + (if v2 then 4 else 0) + (if v3 then 8 else 0) + (if v4 then 16 else 0) + (if v5 then 32 else 0) + (if v6 then 64 else 0) + (if v7 then 128 else 0)
						buffer.writeu8(b, p, byte)
						p += 1
						idx += 8
					end
					if idx <= n then
						local byte, bit = 0, 1
						for j = idx, n do
							local bv = col[j]
							if type(bv) ~= "boolean" then
								error(`Ion.soa: expected boolean for "{k}", got {typeof(bv)}`, 0)
							end
							if bv then
								byte += bit
							end
							bit *= 2
						end
						buffer.writeu8(b, p, byte)
						p += 1
					end
				else
					for _ = 1, full do
						local byte = (if col[idx] then 1 else 0) + (if col[idx + 1] then 2 else 0) + (if col[idx + 2] then 4 else 0) + (if col[idx + 3] then 8 else 0) + (if col[idx + 4] then 16 else 0) + (if col[idx + 5] then 32 else 0) + (if col[idx + 6] then 64 else 0) + (if col[idx + 7] then 128 else 0)
						buffer.writeu8(b, p, byte)
						p += 1
						idx += 8
					end
					if idx <= n then
						local byte, bit = 0, 1
						for j = idx, n do
							if col[j] then
								byte += bit
							end
							bit *= 2
						end
						buffer.writeu8(b, p, byte)
						p += 1
					end
				end
			else
				if checked then
					for _ = 1, full do
						local v0, v1, v2, v3, v4, v5, v6, v7 = input[idx][k], input[idx + 1][k], input[idx + 2][k], input[idx + 3][k], input[idx + 4][k], input[idx + 5][k], input[idx + 6][k], input[idx + 7][k]
						if type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then
							error(`Ion.soa: expected boolean for "{k}"`, 0)
						end
						local byte = (if v0 then 1 else 0) + (if v1 then 2 else 0) + (if v2 then 4 else 0) + (if v3 then 8 else 0) + (if v4 then 16 else 0) + (if v5 then 32 else 0) + (if v6 then 64 else 0) + (if v7 then 128 else 0)
						buffer.writeu8(b, p, byte)
						p += 1
						idx += 8
					end
					if idx <= n then
						local byte, bit = 0, 1
						for j = idx, n do
							local bv = input[j][k]
							if type(bv) ~= "boolean" then
								error(`Ion.soa: expected boolean for "{k}", got {typeof(bv)}`, 0)
							end
							if bv then
								byte += bit
							end
							bit *= 2
						end
						buffer.writeu8(b, p, byte)
						p += 1
					end
				else
					for _ = 1, full do
						local byte = (if input[idx][k] then 1 else 0) + (if input[idx + 1][k] then 2 else 0) + (if input[idx + 2][k] then 4 else 0) + (if input[idx + 3][k] then 8 else 0) + (if input[idx + 4][k] then 16 else 0) + (if input[idx + 5][k] then 32 else 0) + (if input[idx + 6][k] then 64 else 0) + (if input[idx + 7][k] then 128 else 0)
						buffer.writeu8(b, p, byte)
						p += 1
						idx += 8
					end
					if idx <= n then
						local byte, bit = 0, 1
						for j = idx, n do
							if input[j][k] then
								byte += bit
							end
							bit *= 2
						end
						buffer.writeu8(b, p, byte)
						p += 1
					end
				end
			end
			w.pos = p
		end

		-- 1b) Optional bool columns: 2 bits per row (0 = nil, 1 = false, 3 = true; 2 is non-canonical)
		if nOptBools > 0 then
			local optBoolBytes = math.ceil(n / 4)
			for obi = 1, nOptBools do
				local k = optBoolKeys[obi]
				local b = ensure(w, optBoolBytes)
				buffer.fill(b, w.pos, 0, optBoolBytes)
				local bitPos = w.pos * 8
				if asCols then
					local col = input[k]
					if col ~= nil then
						for i = 1, n do
							local v = col[i]
							if v ~= nil then
								if checked and type(v) ~= "boolean" then
									error(`Ion.soa: expected boolean or nil for "{k}", got {typeof(v)}`, 0)
								end
								buffer.writebits(b, bitPos, 2, if v then 3 else 1)
							end
							bitPos += 2
						end
					end
				else
					for i = 1, n do
						local v = input[i][k]
						if v ~= nil then
							if checked and type(v) ~= "boolean" then
								error(`Ion.soa: expected boolean or nil for "{k}", got {typeof(v)}`, 0)
							end
							buffer.writebits(b, bitPos, 2, if v then 3 else 1)
						end
						bitPos += 2
					end
				end
				w.pos += optBoolBytes
			end
		end

		-- 2) Non-bool bit fields (small enum, bits, range) bit-packed contiguously per column!
		for oi = 1, nOB do
			local k, bw = obKeys[oi], obW[oi]
			local wBits = if checked then obWBC[oi] else obWB[oi]
			local totalBytes = math.ceil((n * bw) / 8)
			local b = ensure(w, totalBytes)
			buffer.fill(b, w.pos, 0, totalBytes)
			local bitPos = w.pos * 8
			if asCols then
				local col = input[k]
				for i = 1, n do
					buffer.writebits(b, bitPos, bw, wBits(col[i]))
					bitPos += bw
				end
			else
				for i = 1, n do
					buffer.writebits(b, bitPos, bw, wBits(input[i][k]))
					bitPos += bw
				end
			end
			w.pos += totalBytes
		end

		-- 3) Fixed-width columns (contiguous arrays of u16, f32, f16, etc., with optional delta+zigzag!)
		for fi = 1, fc do
			local k = fKeys[fi]
			if fDelta[fi] then
				-- Delta + ZigZag varint column (1 byte per small step!)
				local b = ensure(w, n * 8)
				local p = w.pos
				local prev = 0
				if checked then
					local lo = fDeltaLo[fi] :: number
					local hi = fDeltaHi[fi] :: number
					if asCols then
						local col = input[k]
						for i = 1, n do
							local cur = col[i]
							if type(cur) ~= "number" or cur < lo or cur > hi or math.floor(cur) ~= cur then
								error(`Ion.soa: invalid {fKinds[fi]} value {tostring(cur)}`, 0)
							end
							p = writeVarUint(b, p, zigzagEncode(cur - prev))
							prev = cur
						end
					else
						for i = 1, n do
							local cur = input[i][k]
							if type(cur) ~= "number" or cur < lo or cur > hi or math.floor(cur) ~= cur then
								error(`Ion.soa: invalid {fKinds[fi]} value {tostring(cur)}`, 0)
							end
							p = writeVarUint(b, p, zigzagEncode(cur - prev))
							prev = cur
						end
					end
				elseif asCols then
					local col = input[k]
					for i = 1, n do
						local cur = col[i] :: number
						p = writeVarUint(b, p, zigzagEncode(cur - prev))
						prev = cur
					end
				else
					for i = 1, n do
						local cur = input[i][k] :: number
						p = writeVarUint(b, p, zigzagEncode(cur - prev))
						prev = cur
					end
				end
				w.pos = p
			else
				local sz = fSizes[fi]
				local kind = fKinds[fi]
				local b = ensure(w, n * sz)
				local p = w.pos
				if kind == "f16" then
					if checked then
						if asCols then
							local col = input[k]
							for i = 1, n do
								local x = col[i]
								if type(x) ~= "number" or x - x ~= 0 or x < -65504 or x > 65504 then
									error("Ion.soa: invalid f16", 0)
								end
								buffer.writeu16(b, p, packF16(x))
								p += 2
							end
						else
							for i = 1, n do
								local x = input[i][k]
								if type(x) ~= "number" or x - x ~= 0 or x < -65504 or x > 65504 then
									error("Ion.soa: invalid f16", 0)
								end
								buffer.writeu16(b, p, packF16(x))
								p += 2
							end
						end
					elseif asCols then
						local col = input[k]
						for i = 1, n do
							buffer.writeu16(b, p, packF16(col[i]))
							p += 2
						end
					else
						for i = 1, n do
							buffer.writeu16(b, p, packF16(input[i][k]))
							p += 2
						end
					end
				elseif kind == "u8" then
					if checked then
						if asCols then
							local col = input[k]
							for i = 1, n do
								local x = col[i]
								if type(x) ~= "number" or bit32.band(x, 0xFF) ~= x then
									error("Ion.soa: invalid u8", 0)
								end
								buffer.writeu8(b, p, x)
								p += 1
							end
						else
							for i = 1, n do
								local x = input[i][k]
								if type(x) ~= "number" or bit32.band(x, 0xFF) ~= x then
									error("Ion.soa: invalid u8", 0)
								end
								buffer.writeu8(b, p, x)
								p += 1
							end
						end
					elseif asCols then
						local col = input[k]
						for i = 1, n do
							buffer.writeu8(b, p, col[i])
							p += 1
						end
					else
						for i = 1, n do
							buffer.writeu8(b, p, input[i][k])
							p += 1
						end
					end
				elseif kind == "u16" then
					if checked then
						if asCols then
							local col = input[k]
							for i = 1, n do
								local x = col[i]
								if type(x) ~= "number" or bit32.band(x, 0xFFFF) ~= x then
									error("Ion.soa: invalid u16", 0)
								end
								buffer.writeu16(b, p, x)
								p += 2
							end
						else
							for i = 1, n do
								local x = input[i][k]
								if type(x) ~= "number" or bit32.band(x, 0xFFFF) ~= x then
									error("Ion.soa: invalid u16", 0)
								end
								buffer.writeu16(b, p, x)
								p += 2
							end
						end
					elseif asCols then
						local col = input[k]
						for i = 1, n do
							buffer.writeu16(b, p, col[i])
							p += 2
						end
					else
						for i = 1, n do
							buffer.writeu16(b, p, input[i][k])
							p += 2
						end
					end
				elseif kind == "f32" then
					if checked then
						if asCols then
							local col = input[k]
							for i = 1, n do
								local x = col[i]
								if type(x) ~= "number" or x - x ~= 0 or math.abs(x) > F32_MAX then
									error("Ion.soa: invalid f32", 0)
								end
								buffer.writef32(b, p, x)
								p += 4
							end
						else
							for i = 1, n do
								local x = input[i][k]
								if type(x) ~= "number" or x - x ~= 0 or math.abs(x) > F32_MAX then
									error("Ion.soa: invalid f32", 0)
								end
								buffer.writef32(b, p, x)
								p += 4
							end
						end
					elseif asCols then
						local col = input[k]
						for i = 1, n do
							buffer.writef32(b, p, col[i])
							p += 4
						end
					else
						for i = 1, n do
							buffer.writef32(b, p, input[i][k])
							p += 4
						end
					end
				elseif kind == "vec3" then
					if checked then
						if asCols then
							local col = input[k]
							if HAS_VEC3_OPS and NATIVE_VEC3 then
								for i = 1, n do
									local v = col[i]
									if type(v) ~= "vector" then
										error("Ion.soa: expected Vector3", 0)
									end
									if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
										error("Ion.soa: non-finite vec3", 0)
									end
									bufferExt.writevectorf32x3(b, p, v)
									p += 12
								end
							else
								local wf = fWC[fi]
								for i = 1, n do
									wf(b, p, col[i])
									p += 12
								end
							end
						else
							if HAS_VEC3_OPS and NATIVE_VEC3 then
								for i = 1, n do
									local v = input[i][k]
									if type(v) ~= "vector" then
										error("Ion.soa: expected Vector3", 0)
									end
									if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
										error("Ion.soa: non-finite vec3", 0)
									end
									bufferExt.writevectorf32x3(b, p, v)
									p += 12
								end
							else
								local wf = fWC[fi]
								for i = 1, n do
									wf(b, p, input[i][k])
									p += 12
								end
							end
						end
					elseif HAS_VEC3_OPS and NATIVE_VEC3 then
						if asCols then
							local col = input[k]
							for i = 1, n do
								bufferExt.writevectorf32x3(b, p, col[i])
								p += 12
							end
						else
							for i = 1, n do
								bufferExt.writevectorf32x3(b, p, input[i][k])
								p += 12
							end
						end
					elseif asCols then
						local col = input[k]
						for i = 1, n do
							local v = col[i]
							buffer.writef32(b, p, v.X)
							buffer.writef32(b, p + 4, v.Y)
							buffer.writef32(b, p + 8, v.Z)
							p += 12
						end
					else
						for i = 1, n do
							local v = input[i][k]
							buffer.writef32(b, p, v.X)
							buffer.writef32(b, p + 4, v.Y)
							buffer.writef32(b, p + 8, v.Z)
							p += 12
						end
					end
				else
					local wf = if checked then fWC[fi] else fW[fi]
					if asCols then
						local col = input[k]
						for i = 1, n do
							wf(b, p, col[i])
							p += sz
						end
					else
						for i = 1, n do
							wf(b, p, input[i][k])
							p += sz
						end
					end
				end
				w.pos = p
			end
		end

		-- 4) Dynamic / Optional columns: write bitpacked presence mask + present values directly to cursor (ZERO temp tables!)
		for di = 1, dc do
			local s = dynFields[di]
			local k = s.key
			if s.kind == "opt" then
				local maskStart = w.pos
				local b = ensure(w, maskBytes)
				buffer.fill(b, maskStart, 0, maskBytes)
				w.pos = maskStart + maskBytes
				local iw = if checked then s.inner.writeChecked else s.inner.write
				if asCols then
					local col = input[k]
					if col ~= nil then
						for i = 1, n do
							local v = col[i]
							if v ~= nil then
								local byteIdx = maskStart + (i - 1) // 8
								local bitM = bit32.lshift(1, (i - 1) % 8)
								buffer.writeu8(w.buf, byteIdx, bit32.bor(buffer.readu8(w.buf, byteIdx), bitM))
								iw(w, v)
							end
						end
					end
				else
					for i = 1, n do
						local v = input[i][k]
						if v ~= nil then
							local byteIdx = maskStart + (i - 1) // 8
							local bitM = bit32.lshift(1, (i - 1) % 8)
							buffer.writeu8(w.buf, byteIdx, bit32.bor(buffer.readu8(w.buf, byteIdx), bitM))
							iw(w, v)
						end
					end
				end
			else
				local cw = if checked then s.codec.writeChecked else s.codec.write
				if asCols then
					local col = input[k]
					for i = 1, n do
						cw(w, col[i])
					end
				else
					for i = 1, n do
						cw(w, input[i][k])
					end
				end
			end
		end
	end

	local function readSoAInternal(b: buffer, pos: number, ctx: SafeCtx?, asCols: boolean): (any, number, number)
		local safe = ctx ~= nil
		if safe then
			enterDepth(ctx :: SafeCtx)
		end
		local n, p = readCount(b, pos, ctx)
		if n == 0 then
			if safe then
				leaveDepth(ctx :: SafeCtx)
			end
			if asCols then
				local emptyCols: { [string]: { any } } = {}
				for _, k in keys do
					emptyCols[k] = {}
				end
				return emptyCols, p, 0
			end
			return {}, p, 0
		end

		local maskBytes = math.ceil(n / 8)
		local remBits = n % 8

		if not asCols then
			-- Zero-intermediate-column direct row fill: pre-allocate N rows once and stream every column straight onto rows[i][k].
			local rows = table.create(n) :: { { [string]: any } }
			for i = 1, n do
				rows[i] = table.clone(template)
			end

			-- 1) Bool bitmask columns
			for bi = 1, nBools do
				if safe then
					checkBounds(ctx :: SafeCtx, p, maskBytes)
					if remBits ~= 0 then
						checkZeroPadding(buffer.readu8(b, p + maskBytes - 1), remBits)
					end
				end
				local k = boolKeys[bi]
				local full = n // 8
				local ri = 1
				for _ = 1, full do
					local byte = buffer.readu8(b, p)
					p += 1
					rows[ri][k] = bit32.btest(byte, 1)
					rows[ri + 1][k] = bit32.btest(byte, 2)
					rows[ri + 2][k] = bit32.btest(byte, 4)
					rows[ri + 3][k] = bit32.btest(byte, 8)
					rows[ri + 4][k] = bit32.btest(byte, 16)
					rows[ri + 5][k] = bit32.btest(byte, 32)
					rows[ri + 6][k] = bit32.btest(byte, 64)
					rows[ri + 7][k] = bit32.btest(byte, 128)
					ri += 8
				end
				if ri <= n then
					local byte = buffer.readu8(b, p)
					p += 1
					local bit = 1
					for j = ri, n do
						rows[j][k] = bit32.btest(byte, bit)
						bit *= 2
					end
				end
			end

			-- 1b) Optional bool columns
			if nOptBools > 0 then
				local optBoolBytes = math.ceil(n / 4)
				local optTail = (n * 2) % 8
				for obi = 1, nOptBools do
					if safe then
						checkBounds(ctx :: SafeCtx, p, optBoolBytes)
						if optTail ~= 0 then
							checkZeroPadding(buffer.readu8(b, p + optBoolBytes - 1), optTail)
						end
					end
					local k = optBoolKeys[obi]
					local bitPos = p * 8
					if safe then
						for i = 1, n do
							local code = buffer.readbits(b, bitPos, 2)
							if code == 3 then
								rows[i][k] = true
							elseif code == 1 then
								rows[i][k] = false
							elseif code == 2 then
								error("Ion.soa: non-canonical opt_bool bits", 0)
							end
							bitPos += 2
						end
					else
						for i = 1, n do
							local code = buffer.readbits(b, bitPos, 2)
							if code == 3 then
								rows[i][k] = true
							elseif code == 1 then
								rows[i][k] = false
							end
							bitPos += 2
						end
					end
					p += optBoolBytes
				end
			end

			-- 2) Non-bool bit columns
			for oi = 1, nOB do
				local bw = obW[oi]
				local totalBytes = math.ceil((n * bw) / 8)
				if safe then
					checkBounds(ctx :: SafeCtx, p, totalBytes)
					local tail = (n * bw) % 8
					if tail ~= 0 then
						checkZeroPadding(buffer.readu8(b, p + totalBytes - 1), tail)
					end
				end
				local k = obKeys[oi]
				local bitPos = p * 8
				if safe then
					local rBits = obRBS[oi]
					local sc = ctx :: SafeCtx
					for i = 1, n do
						local v = rBits(buffer.readbits(b, bitPos, bw), sc)
						if v == nil then
							return sfailSoA(sc, sc.err or "malformed SoA bit field")
						end
						rows[i][k] = v
						bitPos += bw
					end
				else
					local rBits = obRB[oi]
					for i = 1, n do
						rows[i][k] = rBits(buffer.readbits(b, bitPos, bw))
						bitPos += bw
					end
				end
				p += totalBytes
			end

			-- 3) Fixed-width columns
			for fi = 1, fc do
				local k = fKeys[fi]
				if fDelta[fi] then
					local prev = 0
					if safe then
						local blen = (ctx :: SafeCtx).len
						local lo = fDeltaLo[fi] :: number
						local hi = fDeltaHi[fi] :: number
						for i = 1, n do
							local u: number
							u, p = readVarUintSafe(b, p, blen)
							prev += zigzagDecode(u)
							if prev < lo or prev > hi then
								error(`Ion.soa: delta {fKinds[fi]} out of range`, 0)
							end
							rows[i][k] = prev
						end
					else
						for i = 1, n do
							local u: number
							u, p = readVarUint(b, p)
							prev += zigzagDecode(u)
							rows[i][k] = prev
						end
					end
				else
					local sz = fSizes[fi]
					local kind = fKinds[fi]
					if safe then
						checkBounds(ctx :: SafeCtx, p, n * sz)
					end
					if kind == "f16" then
						if safe then
							for i = 1, n do
								rows[i][k] = unpackF16Safe(buffer.readu16(b, p))
								p += 2
							end
						else
							for i = 1, n do
								rows[i][k] = unpackF16(buffer.readu16(b, p))
								p += 2
							end
						end
					elseif kind == "u8" then
						for i = 1, n do
							rows[i][k] = buffer.readu8(b, p)
							p += 1
						end
					elseif kind == "u16" then
						for i = 1, n do
							rows[i][k] = buffer.readu16(b, p)
							p += 2
						end
					elseif kind == "u32" then
						for i = 1, n do
							rows[i][k] = buffer.readu32(b, p)
							p += 4
						end
					elseif kind == "i8" then
						for i = 1, n do
							rows[i][k] = buffer.readi8(b, p)
							p += 1
						end
					elseif kind == "i16" then
						for i = 1, n do
							rows[i][k] = buffer.readi16(b, p)
							p += 2
						end
					elseif kind == "i32" then
						for i = 1, n do
							rows[i][k] = buffer.readi32(b, p)
							p += 4
						end
					elseif kind == "f32" then
						if safe then
							for i = 1, n do
								local x = buffer.readf32(b, p)
								if x - x ~= 0 then
									error("Ion.soa: non-finite f32", 0)
								end
								rows[i][k] = x
								p += 4
							end
						else
							for i = 1, n do
								rows[i][k] = buffer.readf32(b, p)
								p += 4
							end
						end
					elseif kind == "vec3" then
						if safe then
							if HAS_VEC3_OPS and NATIVE_VEC3 then
								for i = 1, n do
									local v = bufferExt.readvectorf32x3(b, p)
									if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
										error("Ion.soa: non-finite vec3", 0)
									end
									rows[i][k] = v :: any
									p += 12
								end
							else
								for i = 1, n do
									local x, y, z = buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)
									if (x - x) + (y - y) + (z - z) ~= 0 then
										error("Ion.soa: non-finite vec3", 0)
									end
									rows[i][k] = if NATIVE_VEC3 then vector.create(x, y, z) :: any else makeVec3(x, y, z)
									p += 12
								end
							end
						elseif HAS_VEC3_OPS and NATIVE_VEC3 then
							for i = 1, n do
								rows[i][k] = bufferExt.readvectorf32x3(b, p) :: any
								p += 12
							end
						elseif NATIVE_VEC3 then
							for i = 1, n do
								rows[i][k] = vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
								p += 12
							end
						else
							for i = 1, n do
								rows[i][k] = makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
								p += 12
							end
						end
					elseif safe and not fBoundsOnly[fi] then
						local rf = fRS[fi]
						local sc = ctx :: SafeCtx
						for i = 1, n do
							local v = rf(b, p, sc)
							if v == nil then
								return sfailSoA(sc, sc.err or "malformed SoA field")
							end
							rows[i][k] = v
							p += sz
						end
					else
						local rf = fR[fi]
						for i = 1, n do
							rows[i][k] = rf(b, p)
							p += sz
						end
					end
				end
			end

			-- 4) Dynamic / optional columns
			for di = 1, dc do
				local s = dynFields[di]
				local k = s.key
				if s.kind == "opt" then
					if safe then
						checkBounds(ctx :: SafeCtx, p, maskBytes)
						if remBits ~= 0 then
							checkZeroPadding(buffer.readu8(b, p + maskBytes - 1), remBits)
						end
					end
					local maskStart = p
					p += maskBytes
					if safe then
						local ir = s.inner.readSafe
						local sc = ctx :: SafeCtx
						for i = 1, n do
							local byte = buffer.readu8(b, maskStart + (i - 1) // 8)
							if bit32.btest(byte, bit32.lshift(1, (i - 1) % 8)) then
								local v, np = ir(b, p, sc)
								if np < 0 then
									return sfailSoA(sc, sc.err or "malformed SoA field")
								end
								rows[i][k], p = v, np
							end
						end
					else
						local ir = s.inner.read
						for i = 1, n do
							local byte = buffer.readu8(b, maskStart + (i - 1) // 8)
							if bit32.btest(byte, bit32.lshift(1, (i - 1) % 8)) then
								rows[i][k], p = ir(b, p)
							end
						end
					end
				else
					if safe then
						local cr = s.codec.readSafe
						local sc = ctx :: SafeCtx
						for i = 1, n do
							local v, np = cr(b, p, sc)
							if np < 0 then
								return sfailSoA(sc, sc.err or "malformed SoA field")
							end
							rows[i][k], p = v, np
						end
					else
						local cr = s.codec.read
						for i = 1, n do
							rows[i][k], p = cr(b, p)
						end
					end
				end
			end

			if safe then
				leaveDepth(ctx :: SafeCtx)
			end
			return rows, p, n
		end

		local cols: { [string]: { any } } = {}

		-- 1) Read bool bitmask columns
		for bi = 1, nBools do
			if safe then
				checkBounds(ctx :: SafeCtx, p, maskBytes)
			end
			local arr, np = Codecs._readBoolsPacked(b, p, n, safe)
			cols[boolKeys[bi]] = arr
			p = np
		end

		-- 1b) Read optional bool columns (2 bits per row: 0 = nil, 1 = false, 3 = true; 2 is non-canonical)
		if nOptBools > 0 then
			local optBoolBytes = math.ceil(n / 4)
			local optTail = (n * 2) % 8
			for obi = 1, nOptBools do
				if safe then
					checkBounds(ctx :: SafeCtx, p, optBoolBytes)
					if optTail ~= 0 then
						checkZeroPadding(buffer.readu8(b, p + optBoolBytes - 1), optTail)
					end
				end
				local arr = table.create(n)
				local bitPos = p * 8
				if safe then
					for i = 1, n do
						local code = buffer.readbits(b, bitPos, 2)
						if code == 3 then
							arr[i] = true
						elseif code == 1 then
							arr[i] = false
						elseif code == 2 then
							error("Ion.soa: non-canonical opt_bool bits", 0)
						end
						bitPos += 2
					end
				else
					for i = 1, n do
						local code = buffer.readbits(b, bitPos, 2)
						if code == 3 then
							arr[i] = true
						elseif code == 1 then
							arr[i] = false
						end
						bitPos += 2
					end
				end
				cols[optBoolKeys[obi]] = arr
				p += optBoolBytes
			end
		end

		-- 2) Read non-bool bit columns
		for oi = 1, nOB do
			local bw = obW[oi]
			local totalBytes = math.ceil((n * bw) / 8)
			if safe then
				checkBounds(ctx :: SafeCtx, p, totalBytes)
				local tail = (n * bw) % 8
				if tail ~= 0 then
					checkZeroPadding(buffer.readu8(b, p + totalBytes - 1), tail)
				end
			end
			local arr = table.create(n)
			local bitPos = p * 8
			if safe then
				local rBits = obRBS[oi]
				local sc = ctx :: SafeCtx
				for i = 1, n do
					local v = rBits(buffer.readbits(b, bitPos, bw), sc)
					if v == nil then
						return sfailSoA(sc, sc.err or "malformed SoA bit field")
					end
					arr[i] = v
					bitPos += bw
				end
			else
				local rBits = obRB[oi]
				for i = 1, n do
					arr[i] = rBits(buffer.readbits(b, bitPos, bw))
					bitPos += bw
				end
			end
			cols[obKeys[oi]] = arr
			p += totalBytes
		end

		-- 3) Read fixed-width columns
		for fi = 1, fc do
			local arr = table.create(n)
			if fDelta[fi] then
				local prev = 0
				if safe then
					local blen = (ctx :: SafeCtx).len
					local lo = fDeltaLo[fi] :: number
					local hi = fDeltaHi[fi] :: number
					for i = 1, n do
						local u: number
						u, p = readVarUintSafe(b, p, blen)
						prev += zigzagDecode(u)
						if prev < lo or prev > hi then
							error(`Ion.soa: delta {fKinds[fi]} out of range`, 0)
						end
						arr[i] = prev
					end
				else
					for i = 1, n do
						local u: number
						u, p = readVarUint(b, p)
						prev += zigzagDecode(u)
						arr[i] = prev
					end
				end
			else
				local sz = fSizes[fi]
				local kind = fKinds[fi]
				if safe then
					checkBounds(ctx :: SafeCtx, p, n * sz)
				end
				if kind == "f16" then
					if safe then
						for i = 1, n do
							arr[i] = unpackF16Safe(buffer.readu16(b, p))
							p += 2
						end
					else
						for i = 1, n do
							arr[i] = unpackF16(buffer.readu16(b, p))
							p += 2
						end
					end
				elseif kind == "u8" then
					for i = 1, n do
						arr[i] = buffer.readu8(b, p)
						p += 1
					end
				elseif kind == "u16" then
					for i = 1, n do
						arr[i] = buffer.readu16(b, p)
						p += 2
					end
				elseif kind == "u32" then
					for i = 1, n do
						arr[i] = buffer.readu32(b, p)
						p += 4
					end
				elseif kind == "i16" then
					for i = 1, n do
						arr[i] = buffer.readi16(b, p)
						p += 2
					end
				elseif kind == "i32" then
					for i = 1, n do
						arr[i] = buffer.readi32(b, p)
						p += 4
					end
				elseif kind == "f32" then
					if safe then
						for i = 1, n do
							local x = buffer.readf32(b, p)
							if x - x ~= 0 then
								error("Ion.soa: non-finite f32", 0)
							end
							arr[i] = x
							p += 4
						end
					else
						for i = 1, n do
							arr[i] = buffer.readf32(b, p)
							p += 4
						end
					end
				elseif kind == "vec3" then
					if safe then
						if HAS_VEC3_OPS and NATIVE_VEC3 then
							for i = 1, n do
								local v = bufferExt.readvectorf32x3(b, p)
								if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
									error("Ion.soa: non-finite vec3", 0)
								end
								arr[i] = v :: any
								p += 12
							end
						else
							for i = 1, n do
								local x, y, z = buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)
								if (x - x) + (y - y) + (z - z) ~= 0 then
									error("Ion.soa: non-finite vec3", 0)
								end
								arr[i] = if NATIVE_VEC3 then vector.create(x, y, z) :: any else makeVec3(x, y, z)
								p += 12
							end
						end
					elseif HAS_VEC3_OPS and NATIVE_VEC3 then
						for i = 1, n do
							arr[i] = bufferExt.readvectorf32x3(b, p) :: any
							p += 12
						end
					elseif NATIVE_VEC3 then
						for i = 1, n do
							arr[i] = vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
							p += 12
						end
					else
						for i = 1, n do
							arr[i] = makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
							p += 12
						end
					end
				elseif safe and not fBoundsOnly[fi] then
					local rf = fRS[fi]
					local sc = ctx :: SafeCtx
					for i = 1, n do
						local v = rf(b, p, sc)
						if v == nil then
							return sfailSoA(sc, sc.err or "malformed SoA field")
						end
						arr[i] = v
						p += sz
					end
				else
					local rf = fR[fi]
					for i = 1, n do
						arr[i] = rf(b, p)
						p += sz
					end
				end
			end
			cols[fKeys[fi]] = arr
		end

		-- 4) Read dynamic / optional columns
		for di = 1, dc do
			local s = dynFields[di]
			if s.kind == "opt" then
				if safe then
					checkBounds(ctx :: SafeCtx, p, maskBytes)
					if remBits ~= 0 then
						checkZeroPadding(buffer.readu8(b, p + maskBytes - 1), remBits)
					end
				end
				local maskStart = p
				p += maskBytes
				local arr = table.create(n)
				if safe then
					local ir = s.inner.readSafe
					local sc = ctx :: SafeCtx
					for i = 1, n do
						local byte = buffer.readu8(b, maskStart + (i - 1) // 8)
						if bit32.btest(byte, bit32.lshift(1, (i - 1) % 8)) then
							local v, np = ir(b, p, sc)
							if np < 0 then
								return sfailSoA(sc, sc.err or "malformed SoA field")
							end
							arr[i], p = v, np
						end
					end
				else
					local ir = s.inner.read
					for i = 1, n do
						local byte = buffer.readu8(b, maskStart + (i - 1) // 8)
						if bit32.btest(byte, bit32.lshift(1, (i - 1) % 8)) then
							arr[i], p = ir(b, p)
						end
					end
				end
				cols[s.key] = arr
			else
				local arr = table.create(n)
				if safe then
					local cr = s.codec.readSafe
					local sc = ctx :: SafeCtx
					for i = 1, n do
						local v, np = cr(b, p, sc)
						if np < 0 then
							return sfailSoA(sc, sc.err or "malformed SoA field")
						end
						arr[i], p = v, np
					end
				else
					local cr = s.codec.read
					for i = 1, n do
						arr[i], p = cr(b, p)
					end
				end
				cols[s.key] = arr
			end
		end

		if safe then
			leaveDepth(ctx :: SafeCtx)
		end
		return cols, p, n
	end

	local function readSoA(b: buffer, pos: number, ctx: SafeCtx?): (any, number)
		local res, nextP = readSoAInternal(b, pos, ctx, colMode)
		return res, nextP
	end

	local hasAnyDelta = false
	for fi = 1, fc do
		if fDelta[fi] then
			hasAnyDelta = true
			break
		end
	end

	-- Zero-row-allocation streaming view reader (reuses a single scratch row table across all N rows).
	local function readEachSoA(b: buffer, pos: number, fn: (number, any) -> (), ctx: SafeCtx?): (number, number)
		local safe = ctx ~= nil
		if safe then
			-- Atomic safety: validate & decode columns first so fn is NEVER called on malformed input (leaked = 0).
			local sc = ctx :: SafeCtx
			local cols, nextP, n = readSoAInternal(b, pos, sc, true)
			if nextP < 0 then
				error(sc.err or "malformed SoA payload", 0)
			end
			if sc.exact and nextP ~= sc.len then
				error(`trailing bytes: read {nextP} of {sc.len}`, 0)
			end
			if n == 0 then
				return 0, nextP
			end
			local colMap = cols :: { [string]: { any } }
			local scratch = table.clone(template)
			local keyCount = #keys
			local colList = table.create(keyCount) :: { { any }? }
			for ki = 1, keyCount do
				colList[ki] = colMap[keys[ki]]
			end
			for i = 1, n do
				for ki = 1, keyCount do
					local c = colList[ki]
					scratch[keys[ki]] = if c ~= nil then c[i] else nil
				end
				fn(i, scratch)
			end
			return n, nextP
		end

		if not hasAnyDelta and dc == 0 then
			-- Pure fixed-stride SoA zero-allocation path: compute column offsets in O(K) and stream directly into 1 scratch row!
			local n, p = readCount(b, pos, nil)
			if n == 0 then
				return 0, p
			end
			local maskBytes = math.ceil(n / 8)
			local boolOffs = table.create(nBools) :: { number }
			for bi = 1, nBools do
				boolOffs[bi] = p
				p += maskBytes
			end
			local optBoolBytes = math.ceil(n / 4)
			local optBoolOffs = table.create(nOptBools) :: { number }
			for obi = 1, nOptBools do
				optBoolOffs[obi] = p * 8
				p += optBoolBytes
			end
			local obOffs = table.create(nOB) :: { number }
			for oi = 1, nOB do
				obOffs[oi] = p * 8
				p += math.ceil((n * obW[oi]) / 8)
			end
			local fOffs = table.create(fc) :: { number }
			for fi = 1, fc do
				fOffs[fi] = p
				p += n * fSizes[fi]
			end
			local scratch = table.clone(template)
			for i = 1, n do
				local idx0 = i - 1
				local byteOff = idx0 // 8
				local bitMask = bit32.lshift(1, idx0 % 8)
				for bi = 1, nBools do
					scratch[boolKeys[bi]] = bit32.btest(buffer.readu8(b, boolOffs[bi] + byteOff), bitMask)
				end
				for obi = 1, nOptBools do
					local code = buffer.readbits(b, optBoolOffs[obi] + idx0 * 2, 2)
					scratch[optBoolKeys[obi]] = if code == 3 then true elseif code == 1 then false else nil
				end
				for oi = 1, nOB do
					local bw = obW[oi]
					scratch[obKeys[oi]] = obRB[oi](buffer.readbits(b, obOffs[oi] + idx0 * bw, bw))
				end
				for fi = 1, fc do
					scratch[fKeys[fi]] = fR[fi](b, fOffs[fi] + idx0 * fSizes[fi])
				end
				fn(i, scratch)
			end
			return n, p
		end

		-- Variable/delta columns: decode flat columns (only K arrays, zero per-row tables) then stream through 1 scratch row.
		local cols, nextP, n = readSoAInternal(b, pos, nil, true)
		if n == 0 then
			return 0, nextP
		end
		local colMap = cols :: { [string]: { any } }
		local scratch = table.clone(template)
		local keyCount = #keys
		local colList = table.create(keyCount) :: { { any }? }
		for ki = 1, keyCount do
			colList[ki] = colMap[keys[ki]]
		end
		for i = 1, n do
			for ki = 1, keyCount do
				local c = colList[ki]
				scratch[keys[ki]] = if c ~= nil then c[i] else nil
			end
			fn(i, scratch)
		end
		return n, nextP
	end

	local sig = `soa({prefix}:{maxN}:{table.concat(deltaSigParts, ",")}:{structCodec.signature})`
	return table.freeze({
		kind = "soa",
		signature = sig,
		fixedSize = nil,
		minBits = 8,
		elem = structCodec,
		prefix = prefix,
		maxCount = maxN,
		_plan = {
			kind = "soa",
			structPlan = plan,
			prefix = prefix,
			maxCount = maxN,
			colMode = colMode,
			delta = o.delta,
		},
		write = function(w: Writer, v: any)
			writeSoA(w, v, false)
		end,
		writeChecked = function(w: Writer, v: any)
			writeSoA(w, v, true)
		end,
		read = function(b: buffer, p: number): (any, number)
			return readSoA(b, p, nil)
		end,
		readSafe = function(b: buffer, p: number, ctx: SafeCtx): (any, number)
			return readSoA(b, p, ctx)
		end,
		readEach = readEachSoA,
	}) :: AnyCodec
end

function SoA.soaColumns(structCodec: AnyCodec, opts: SoARowOptions?): AnyCodec
	local merged: { [string]: any } = if opts ~= nil then table.clone(opts :: any) else {}
	merged.mode = "columns"
	return SoA.soa(structCodec, merged :: any)
end

return table.freeze(SoA)
