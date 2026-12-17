--!strict
--!optimize 2

-- Ion v0.2 Optional Full-Network AOT Compiler (tools/generator.luau).
-- Consumes the exact canonical layout IR from `src/Plan.luau` and `src/Network.luau` to emit
-- straight-line `--!native --!optimize 2` Luau codec bindings and full-network `create()` modules
-- that are 100% bit-for-bit wire-identical to Ion v0.2's zero-codegen runtime.

local emitNetworkCreate = require("./netGenerator")
local SoADeltaGen = require("./soaDeltaGen")

local RESERVED: { [string]: boolean } = {
	["and"] = true,
	["break"] = true,
	["do"] = true,
	["else"] = true,
	["elseif"] = true,
	["end"] = true,
	["false"] = true,
	["for"] = true,
	["function"] = true,
	["if"] = true,
	["in"] = true,
	["local"] = true,
	["nil"] = true,
	["not"] = true,
	["or"] = true,
	["repeat"] = true,
	["return"] = true,
	["then"] = true,
	["true"] = true,
	["until"] = true,
	["while"] = true,
}

local function prop(obj: string, k: string): string
	if RESERVED[k] or not string.match(k, "^[%a_][%w_]*$") then
		return `{obj}[{string.format("%q", k)}]`
	end
	return `{obj}.{k}`
end

local function keyLit(k: string): string
	if RESERVED[k] or not string.match(k, "^[%a_][%w_]*$") then
		return `[{string.format("%q", k)}]`
	end
	return k
end

local function off(base: string, delta: number): string
	return if delta == 0 then base else `{base} + {delta}`
end

local INT_INFO: { [string]: { w: string, r: string, lo: number, hi: number, chk: string } } = {
	u8 = { w = "buffer.writeu8", r = "buffer.readu8", lo = 0, hi = 255, chk = "bit32.band(_v, 0xFF) ~= _v" },
	u16 = { w = "buffer.writeu16", r = "buffer.readu16", lo = 0, hi = 65535, chk = "bit32.band(_v, 0xFFFF) ~= _v" },
	u32 = { w = "buffer.writeu32", r = "buffer.readu32", lo = 0, hi = 4294967295, chk = "bit32.bor(_v, 0) ~= _v" },
	i8 = { w = "buffer.writei8", r = "buffer.readi8", lo = -128, hi = 127, chk = "bit32.band(_v + 128, 0xFF) ~= _v + 128" },
	i16 = { w = "buffer.writei16", r = "buffer.readi16", lo = -32768, hi = 32767, chk = "bit32.band(_v + 32768, 0xFFFF) ~= _v + 32768" },
	i32 = { w = "buffer.writei32", r = "buffer.readi32", lo = -2147483648, hi = 2147483647, chk = "bit32.bor(_v + 2147483648, 0) ~= _v + 2147483648" },
}

local function canInlineFixed(c: any): boolean
	local k = c.kind
	return INT_INFO[k] ~= nil or k == "f32" or k == "f64" or k == "f16" or k == "vec3" or k == "vec3f16" or k == "bool" or k == "bits"
end

local canCompile: (c: any) -> boolean

local function canCompileStruct(c: any): boolean
	if c.kind ~= "struct" or c._plan == nil then
		return false
	end
	local plan = c._plan
	if plan.headerBytes > 4 then
		return false
	end
	for _, s in plan.bitFields do
		if s.kind == "bit" then
			local ck = s.codec.kind
			if ck ~= "bool" and ck ~= "enum" and ck ~= "bits" then
				return false
			end
		elseif s.kind == "opt" then
			if not canCompile(s.inner) then
				return false
			end
		elseif s.kind ~= "opt_bool" then
			return false
		end
	end
	for _, s in plan.fixedFields do
		if not (canInlineFixed(s.codec) or canCompileStruct(s.codec)) then
			return false
		end
	end
	for _, s in plan.dynFields do
		if s.kind == "opt" then
			if not canCompile(s.inner) then
				return false
			end
		elseif s.kind == "dyn" then
			if not canCompile(s.codec) then
				return false
			end
		else
			return false
		end
	end
	return true
end

canCompile = function(c: any): boolean
	if type(c) ~= "table" or type(c.signature) ~= "string" then
		return false
	end
	if canInlineFixed(c) or c.kind == "str" then
		return true
	end
	if c.kind == "opt" then
		return canCompile(c.inner)
	end
	if canCompileStruct(c) then
		return true
	end
	if c.kind == "array" or c.kind == "keyedArray" then
		return c.elem.kind == "bool" or canCompile(c.elem)
	end
	if c.kind == "map" then
		return canCompile(c.keyCodec) and canCompile(c.valCodec)
	end
	if c.kind == "tagged" then
		for _, vc in c.idxToCodec do
			if not canCompile(vc) then
				return false
			end
		end
		return true
	end
	if c.kind == "soa" and c._plan ~= nil and c.elem ~= nil then
		return canCompileStruct(c.elem)
	end
	if c.kind == "delta" and c._plan ~= nil then
		local t = c._plan.target
		if type(t) ~= "table" then
			return false
		end
		local function hasSubDeltaField(sc: any): boolean
			local sp = sc._plan
			if sp == nil then
				return true
			end
			for _, s in sp.fixedFields do
				if s.codec.kind == "struct" then
					return true
				end
			end
			for _, s in sp.dynFields do
				if s.kind == "dyn" then
					local ck = s.codec.kind
					if ck == "struct" or ck == "map" or ck == "keyedArray" then
						return true
					end
				end
			end
			return false
		end
		if t.kind == "struct" then
			return canCompileStruct(t) and not hasSubDeltaField(t)
		elseif t.kind == "keyedArray" then
			if t.elem == nil or not canCompileStruct(t.elem) or hasSubDeltaField(t.elem) then
				return false
			end
			local ep = t.elem._plan
			local kc: any = nil
			for _, s in ep.bitFields do
				if s.key == t.keyField then
					kc = s.codec
					break
				end
			end
			if kc == nil then
				for _, s in ep.fixedFields do
					if s.key == t.keyField then
						kc = s.codec
						break
					end
				end
			end
			if kc == nil then
				for _, s in ep.dynFields do
					if s.key == t.keyField then
						kc = s.codec
						break
					end
				end
			end
			return kc ~= nil and (canInlineFixed(kc) or canCompile(kc))
		elseif t.kind == "map" then
			return canCompile(t.keyCodec) and canCompile(t.valCodec)
		end
	end
	return false
end

local function readMethodFor(c: any, safe: boolean): string
	if c.kind == "soa" and c._plan ~= nil and c._plan.colMode == true then
		return if safe then "readColsSafe" else "readCols"
	end
	return if safe then "readSafe" else "read"
end

local function minBytesForCodec(c: any): number
	if c.fixedSize ~= nil then
		return c.fixedSize
	elseif c.kind == "struct" and c._plan ~= nil then
		local total = c._plan.fixedPrefixBytes
		for _, s in c._plan.dynFields do
			if s.kind == "dyn" then
				total += minBytesForCodec(s.codec)
			end
		end
		return total
	elseif c.kind == "str" or c.kind == "array" or c.kind == "keyedArray" or c.kind == "map" then
		return if c.prefix == "u16" then 2 else 1
	elseif c.kind == "opt" or c.kind == "tagged" then
		return 1
	end
	return math.floor((c.minBits or 8) / 8)
end

-- Emit straight-line fixed-offset primitive write into buffer `b` at `posExpr`.
local function emitFixedWrite(lines: { string }, ind: string, c: any, bVar: string, posExpr: string, valExpr: string, checked: boolean)
	local k = c.kind
	local ii = INT_INFO[k]
	if ii ~= nil then
		if checked then
			table.insert(lines, `{ind}do local _v = {valExpr}; if type(_v) ~= "number" or {ii.chk} then error("Ion: invalid {k}", 0) end; {ii.w}({bVar}, {posExpr}, _v) end`)
		else
			table.insert(lines, `{ind}{ii.w}({bVar}, {posExpr}, {valExpr})`)
		end
	elseif k == "f32" then
		if checked then
			table.insert(lines, `{ind}do local _v = {valExpr}; if type(_v) ~= "number" or _v - _v ~= 0 or math.abs(_v) > 3.4028234663852886e38 then error("Ion: invalid f32", 0) end; buffer.writef32({bVar}, {posExpr}, _v) end`)
		else
			table.insert(lines, `{ind}buffer.writef32({bVar}, {posExpr}, {valExpr})`)
		end
	elseif k == "f64" then
		if checked then
			table.insert(lines, `{ind}do local _v = {valExpr}; if type(_v) ~= "number" or _v - _v ~= 0 then error("Ion: invalid f64", 0) end; buffer.writef64({bVar}, {posExpr}, _v) end`)
		else
			table.insert(lines, `{ind}buffer.writef64({bVar}, {posExpr}, {valExpr})`)
		end
	elseif k == "f16" then
		if checked then
			table.insert(lines, `{ind}do local _v = {valExpr}; if type(_v) ~= "number" or _v - _v ~= 0 or _v < -65504 or _v > 65504 then error("Ion: invalid f16", 0) end; buffer.writef32(F32_SCRATCH, 0, _v); local _fb = buffer.readu32(F32_SCRATCH, 0); local _fs = bit32.band(bit32.rshift(_fb, 16), 0x8000); local _fa = bit32.band(_fb, 0x7FFFFFFF); local _fh; if _fa >= 0x38800000 and _fa < 0x477FE000 then _fh = _fs + bit32.rshift(_fa - 0x38000000 + 0x1000, 13) elseif _fa == 0 then _fh = _fs elseif _fa >= 0x477FE000 then _fh = _fs + 0x7BFF else local _sub = math.round(math.abs(_v) * 16777216); _fh = _fs + (if _sub >= 1024 then 0x0400 else _sub) end; buffer.writeu16({bVar}, {posExpr}, _fh) end`)
		else
			table.insert(lines, `{ind}do local _v = {valExpr}; buffer.writef32(F32_SCRATCH, 0, _v); local _fb = buffer.readu32(F32_SCRATCH, 0); local _fs = bit32.band(bit32.rshift(_fb, 16), 0x8000); local _fa = bit32.band(_fb, 0x7FFFFFFF); local _fh; if _fa >= 0x38800000 and _fa < 0x477FE000 then _fh = _fs + bit32.rshift(_fa - 0x38000000 + 0x1000, 13) elseif _fa == 0 then _fh = _fs elseif _fa >= 0x477FE000 then _fh = _fs + 0x7BFF else local _sub = math.round(math.abs(_v) * 16777216); _fh = _fs + (if _sub >= 1024 then 0x0400 else _sub) end; buffer.writeu16({bVar}, {posExpr}, _fh) end`)
		end
	elseif k == "bool" then
		if checked then
			table.insert(lines, `{ind}do local _v = {valExpr}; if type(_v) ~= "boolean" then error("Ion: invalid bool", 0) end; buffer.writeu8({bVar}, {posExpr}, if _v then 1 else 0) end`)
		else
			table.insert(lines, `{ind}buffer.writeu8({bVar}, {posExpr}, if {valExpr} then 1 else 0)`)
		end
	elseif k == "vec3" then
		if checked then
			table.insert(lines, `{ind}do local _v = {valExpr}; if type(_v) == "vector" then local _x, _y, _z = _v.x, _v.y, _v.z; if (_x - _x) + (_y - _y) + (_z - _z) ~= 0 then error("Ion: non-finite vec3", 0) end; if HAS_VEC3_OPS then buffer.writevectorf32x3({bVar}, {posExpr}, _v) else buffer.writef32({bVar}, {posExpr}, _x); buffer.writef32({bVar}, {posExpr} + 4, _y); buffer.writef32({bVar}, {posExpr} + 8, _z) end else writeVec3Checked({bVar}, {posExpr}, _v) end end`)
		else
			table.insert(lines, `{ind}do local _v = {valExpr}; if HAS_VEC3_OPS and NATIVE_VEC3 then buffer.writevectorf32x3({bVar}, {posExpr}, _v) else buffer.writef32({bVar}, {posExpr}, _v.X); buffer.writef32({bVar}, {posExpr} + 4, _v.Y); buffer.writef32({bVar}, {posExpr} + 8, _v.Z) end end`)
		end
	elseif k == "vec3f16" then
		if checked then
			table.insert(lines, `{ind}writeVec3F16Checked({bVar}, {posExpr}, {valExpr})`)
		else
			table.insert(lines, `{ind}do local _v = {valExpr}; buffer.writeu16({bVar}, {posExpr}, packF16(_v.X or _v.x)); buffer.writeu16({bVar}, {posExpr} + 2, packF16(_v.Y or _v.y)); buffer.writeu16({bVar}, {posExpr} + 4, packF16(_v.Z or _v.z)) end`)
		end
	elseif k == "bits" then
		local wfn = if c.fixedSize == 1 then "buffer.writeu8" else "buffer.writeu16"
		local maxV = bit32.lshift(1, c.bitWidth) - 1
		if checked then
			table.insert(lines, `{ind}do local _v = {valExpr}; if type(_v) ~= "number" or _v < 0 or _v > {maxV} or _v ~= math.floor(_v) then error("Ion: invalid bits", 0) end; {wfn}({bVar}, {posExpr}, _v) end`)
		else
			table.insert(lines, `{ind}{wfn}({bVar}, {posExpr}, {valExpr})`)
		end
	end
end

-- Emit straight-line fixed-offset primitive read expression (or inline statement when vec3/f32/f64).
local function fixedReadExpr(c: any, bVar: string, posExpr: string, safe: boolean): string
	local k = c.kind
	local ii = INT_INFO[k]
	if ii ~= nil then
		return `{ii.r}({bVar}, {posExpr})`
	elseif k == "f32" then
		return if safe then `readF32Safe({bVar}, {posExpr})` else `buffer.readf32({bVar}, {posExpr})`
	elseif k == "f64" then
		return if safe then `readF64Safe({bVar}, {posExpr})` else `buffer.readf64({bVar}, {posExpr})`
	elseif k == "f16" then
		return if safe then `readF16Safe({bVar}, {posExpr})` else `unpackF16(buffer.readu16({bVar}, {posExpr}))`
	elseif k == "bool" then
		return if safe then `readBoolSafe({bVar}, {posExpr})` else `(buffer.readu8({bVar}, {posExpr}) == 1)`
	elseif k == "vec3" then
		return if safe then `readVec3Safe({bVar}, {posExpr})` else `readVec3Raw({bVar}, {posExpr})`
	elseif k == "vec3f16" then
		return if safe then `readVec3F16Safe({bVar}, {posExpr})` else `readVec3F16Raw({bVar}, {posExpr})`
	elseif k == "bits" then
		local rfn = if c.fixedSize == 1 then "buffer.readu8" else "buffer.readu16"
		return `{rfn}({bVar}, {posExpr})`
	end
	error(`generator: unsupported fixed primitive {k}`)
end

-- Emit inline fixed-offset primitive read assigning to `lhs` (avoids helper calls for vec3/f32/f64/f16/bool in -O2!).
local function emitFixedReadAssign(lines: { string }, ind: string, c: any, lhs: string, bVar: string, posExpr: string, safe: boolean, failFn: ((string) -> string)?)
	local k = c.kind
	local function fail(msg: string): string
		return if failFn ~= nil then failFn(msg) else `error({string.format("%q", msg)}, 0)`
	end
	if k == "vec3" then
		if safe then
			table.insert(lines, `{ind}if HAS_VEC3_OPS and NATIVE_VEC3 then local _v = buffer.readvectorf32x3({bVar}, {posExpr}); if (_v.x - _v.x) + (_v.y - _v.y) + (_v.z - _v.z) ~= 0 then {fail("Ion: non-finite vec3")} end; {lhs} = _v else local _x, _y, _z = buffer.readf32({bVar}, {posExpr}), buffer.readf32({bVar}, {posExpr} + 4), buffer.readf32({bVar}, {posExpr} + 8); if (_x - _x) + (_y - _y) + (_z - _z) ~= 0 then {fail("Ion: non-finite vec3")} end; {lhs} = if NATIVE_VEC3 then vector.create(_x, _y, _z) else makeVec3(_x, _y, _z) end`)
		else
			table.insert(lines, `{ind}{lhs} = if HAS_VEC3_OPS and NATIVE_VEC3 then buffer.readvectorf32x3({bVar}, {posExpr}) elseif NATIVE_VEC3 then vector.create(buffer.readf32({bVar}, {posExpr}), buffer.readf32({bVar}, {posExpr} + 4), buffer.readf32({bVar}, {posExpr} + 8)) else makeVec3(buffer.readf32({bVar}, {posExpr}), buffer.readf32({bVar}, {posExpr} + 4), buffer.readf32({bVar}, {posExpr} + 8))`)
		end
	elseif safe and (k == "f32" or k == "f64") then
		local rfn = if k == "f32" then "buffer.readf32" else "buffer.readf64"
		table.insert(lines, `{ind}do local _n = {rfn}({bVar}, {posExpr}); if _n - _n ~= 0 then {fail(`Ion: non-finite {k}`)} end; {lhs} = _n end`)
	elseif k == "f16" then
		if safe then
			table.insert(lines, `{ind}do local _b16 = buffer.readu16({bVar}, {posExpr}); local _se8 = bit32.rshift(_b16, 10) * 8; local _sc16 = buffer.readf64(F16_BSCALE, _se8); if _sc16 ~= _sc16 then {fail("Ion: non-finite f16")} end; {lhs} = (buffer.readf64(F16_BBIAS, _se8) + bit32.band(_b16, 0x03FF)) * _sc16 end`)
		else
			table.insert(lines, `{ind}do local _b16 = buffer.readu16({bVar}, {posExpr}); local _se8 = bit32.rshift(_b16, 10) * 8; local _sc16 = buffer.readf64(F16_BSCALE, _se8); if _sc16 == _sc16 then {lhs} = (buffer.readf64(F16_BBIAS, _se8) + bit32.band(_b16, 0x03FF)) * _sc16 else local _m16 = bit32.band(_b16, 0x03FF); {lhs} = if _m16 == 0 then (if _b16 >= 32768 then -math.huge else math.huge) else 0 / 0 end end`)
		end
	elseif safe and k == "bool" then
		table.insert(lines, `{ind}do local _xb = buffer.readu8({bVar}, {posExpr}); if _xb > 1 then {fail("Ion: invalid bool")} end; {lhs} = _xb == 1 end`)
	elseif safe and k == "vec3f16" then
		table.insert(lines, `{ind}do local _x, _y, _z = readF16SafeS({bVar}, {posExpr}), readF16SafeS({bVar}, {posExpr} + 2), readF16SafeS({bVar}, {posExpr} + 4); if _x == nil or _y == nil or _z == nil then {fail("Ion: non-finite vec3f16")} end; {lhs} = if NATIVE_VEC3 then vector.create(_x, _y, _z) else makeVec3(_x, _y, _z) end`)
	elseif safe and k == "bits" then
		local rfn = if c.fixedSize == 1 then "buffer.readu8" else "buffer.readu16"
		local maxV = bit32.lshift(1, c.bitWidth) - 1
		table.insert(lines, `{ind}do local _x = {rfn}({bVar}, {posExpr}); if _x > {maxV} then {fail("Ion: bits value out of range")} end; {lhs} = _x end`)
	else
		table.insert(lines, `{ind}{lhs} = {fixedReadExpr(c, bVar, posExpr, safe)}`)
	end
end

-- Emit fused prefix + payload buffer ensure for fixed-stride arrays.
local function emitWritePrefixAndEnsure(lines: { string }, ind: string, prefix: string, wVar: string, nExpr: string, payloadBytesExpr: string, bVar: string, pVar: string)
	if prefix == "u8" then
		table.insert(lines, `{ind}local {pVar} = {wVar}.pos`)
		table.insert(lines, `{ind}local _need = 1 + {payloadBytesExpr}`)
		table.insert(lines, `{ind}local {bVar} = if {pVar} + _need <= {wVar}.cap then {wVar}.buf else ensure({wVar}, _need)`)
		table.insert(lines, `{ind}buffer.writeu8({bVar}, {pVar}, {nExpr}); {pVar} += 1`)
	elseif prefix == "u16" then
		table.insert(lines, `{ind}local {pVar} = {wVar}.pos`)
		table.insert(lines, `{ind}local _need = 2 + {payloadBytesExpr}`)
		table.insert(lines, `{ind}local {bVar} = if {pVar} + _need <= {wVar}.cap then {wVar}.buf else ensure({wVar}, _need)`)
		table.insert(lines, `{ind}buffer.writeu16({bVar}, {pVar}, {nExpr}); {pVar} += 2`)
	else
		table.insert(lines, `{ind}local {pVar} = {wVar}.pos`)
		table.insert(lines, `{ind}local _need = 8 + {payloadBytesExpr}`)
		table.insert(lines, `{ind}local {bVar} = if {pVar} + _need <= {wVar}.cap then {wVar}.buf else ensure({wVar}, _need)`)
		table.insert(lines, `{ind}if {nExpr} < 128 then buffer.writeu8({bVar}, {pVar}, {nExpr}); {pVar} += 1 else {pVar} = writeVarUint({bVar}, {pVar}, {nExpr}) end`)
	end
end

local function emitWritePrefix(lines: { string }, ind: string, prefix: string, wVar: string, nExpr: string)
	if prefix == "u8" then
		table.insert(lines, `{ind}do local _b = ensure({wVar}, 1); buffer.writeu8(_b, {wVar}.pos, {nExpr}); {wVar}.pos += 1 end`)
	elseif prefix == "u16" then
		table.insert(lines, `{ind}do local _b = ensure({wVar}, 2); buffer.writeu16(_b, {wVar}.pos, {nExpr}); {wVar}.pos += 2 end`)
	else
		table.insert(lines, `{ind}do local _b = ensure({wVar}, 8); {wVar}.pos = writeVarUint(_b, {wVar}.pos, {nExpr}) end`)
	end
end

local function emitReadPrefix(lines: { string }, ind: string, prefix: string, nVar: string, bVar: string, pVar: string, safe: boolean, maxVal: number, failFn: ((string) -> string)?)
	local function fail(msg: string): string
		return if failFn ~= nil then failFn(msg) else `error({string.format("%q", msg)}, 0)`
	end
	if prefix == "u8" then
		if safe then
			table.insert(lines, `{ind}if {pVar} + 1 > ctx.len then {fail("buffer truncated")} end`)
		end
		table.insert(lines, `{ind}local {nVar} = buffer.readu8({bVar}, {pVar}); {pVar} += 1`)
	elseif prefix == "u16" then
		if safe then
			table.insert(lines, `{ind}if {pVar} + 2 > ctx.len then {fail("buffer truncated")} end`)
		end
		table.insert(lines, `{ind}local {nVar} = buffer.readu16({bVar}, {pVar}); {pVar} += 2`)
	else
		if safe then
			table.insert(lines, `{ind}local {nVar}; {nVar}, {pVar} = readVarUintSafeS({bVar}, {pVar}, ctx.len); if {pVar} < 0 then {fail("truncated varint")} end`)
		else
			table.insert(lines, `{ind}local {nVar}; {nVar}, {pVar} = readVarUint({bVar}, {pVar})`)
		end
	end
	if safe then
		table.insert(lines, `{ind}if {nVar} > {maxVal} then {fail("Ion: length exceeds max")} end`)
	end
end

local function emitStrWrite(lines: { string }, ind: string, c: any, wVar: string, valExpr: string, checked: boolean)
	local prefBytes = if c.prefix == "u8" then 1 elseif c.prefix == "u16" then 2 else 8
	table.insert(lines, `{ind}do`)
	table.insert(lines, `{ind}\tlocal _s = {valExpr}`)
	if checked then
		table.insert(lines, `{ind}\tif type(_s) ~= "string" then error("Ion: expected string", 0) end`)
	end
	table.insert(lines, `{ind}\tlocal _sn = #_s`)
	if checked then
		table.insert(lines, `{ind}\tif _sn > {c.maxCount} then error("Ion: string too long", 0) end`)
	end
	table.insert(lines, `{ind}\tlocal _sp = {wVar}.pos`)
	table.insert(lines, `{ind}\tlocal _need = _sn + {prefBytes}`)
	table.insert(lines, `{ind}\tlocal _sb = if _sp + _need <= {wVar}.cap then {wVar}.buf else ensure({wVar}, _need)`)
	if c.prefix == "u8" then
		table.insert(lines, `{ind}\tbuffer.writeu8(_sb, _sp, _sn); _sp += 1`)
	elseif c.prefix == "u16" then
		table.insert(lines, `{ind}\tbuffer.writeu16(_sb, _sp, _sn); _sp += 2`)
	else
		table.insert(lines, `{ind}\t_sp = writeVarUint(_sb, _sp, _sn)`)
	end
	table.insert(lines, `{ind}\tif _sn > 0 then buffer.writestring(_sb, _sp, _s, _sn); _sp += _sn end`)
	table.insert(lines, `{ind}\t{wVar}.pos = _sp`)
	table.insert(lines, `{ind}end`)
end

local function emitStrRead(lines: { string }, ind: string, c: any, dstExpr: string, bVar: string, pVar: string, safe: boolean, failFn: ((string) -> string)?)
	local function fail(msg: string): string
		return if failFn ~= nil then failFn(msg) else `error({string.format("%q", msg)}, 0)`
	end
	table.insert(lines, `{ind}do`)
	emitReadPrefix(lines, ind .. "\t", c.prefix, "_sn", bVar, pVar, safe, c.maxCount, failFn)
	if safe then
		table.insert(lines, `{ind}\tif _sn > ctx.maxStringBytes or {pVar} + _sn > ctx.len then {fail("buffer truncated")} end`)
	end
	table.insert(lines, `{ind}\t{dstExpr} = if _sn == 0 then "" else buffer.readstring({bVar}, {pVar}, _sn)`)
	table.insert(lines, `{ind}\t{pVar} += _sn`)
	table.insert(lines, `{ind}end`)
end

local function emitHdrWrite(lines: { string }, ind: string, bVar: string, posExpr: string, width: number, hdrVar: string)
	if width == 1 then
		table.insert(lines, `{ind}buffer.writeu8({bVar}, {posExpr}, {hdrVar})`)
	elseif width == 2 then
		table.insert(lines, `{ind}buffer.writeu16({bVar}, {posExpr}, {hdrVar})`)
	elseif width == 3 then
		table.insert(lines, `{ind}buffer.writeu16({bVar}, {posExpr}, bit32.band({hdrVar}, 0xFFFF)); buffer.writeu8({bVar}, {posExpr} + 2, bit32.rshift({hdrVar}, 16))`)
	elseif width == 4 then
		table.insert(lines, `{ind}buffer.writeu32({bVar}, {posExpr}, {hdrVar})`)
	end
end

local function hdrReadExpr(bVar: string, posExpr: string, width: number): string
	if width == 1 then
		return `buffer.readu8({bVar}, {posExpr})`
	elseif width == 2 then
		return `buffer.readu16({bVar}, {posExpr})`
	elseif width == 3 then
		return `(buffer.readu16({bVar}, {posExpr}) + bit32.lshift(buffer.readu8({bVar}, {posExpr} + 2), 16))`
	end
	return `buffer.readu32({bVar}, {posExpr})`
end

-- Generate enum lookup helper declarations when needed
type EmitCtx = {
	helpers: { string },
	enumId: number,
	enumTables: { [string]: { toIdx: string, vals: string } },
	tplId: number,
	refId: number,
	refVars: { [string]: string },
}

local function getEnumVars(ectx: EmitCtx, c: any): (string, string)
	local hit = ectx.enumTables[c.signature]
	if hit then
		return hit.toIdx, hit.vals
	end
	ectx.enumId += 1
	local idxName = `_eMap{ectx.enumId}`
	local valName = `_eVal{ectx.enumId}`
	local mapParts = {}
	local valParts = {}
	for i, name in c.enumValues do
		table.insert(mapParts, `[{string.format("%q", name)}] = {i - 1}`)
		table.insert(valParts, string.format("%q", name))
	end
	table.insert(ectx.helpers, `local {idxName} = \{ {table.concat(mapParts, ", ")} \}`)
	table.insert(ectx.helpers, `local {valName} = \{ {table.concat(valParts, ", ")} \}`)
	ectx.enumTables[c.signature] = { toIdx = idxName, vals = valName }
	return idxName, valName
end

local function makeTemplateVar(ectx: EmitCtx, plan: any): string
	ectx.tplId += 1
	local name = `_tpl{ectx.tplId}`
	local optKeys: { [string]: boolean } = {}
	for _, bf in plan.bitFields do
		if bf.kind == "opt" or bf.kind == "opt_bool" then
			optKeys[bf.key] = true
		end
	end
	for _, df in plan.dynFields do
		if df.kind == "opt" then
			optKeys[df.key] = true
		end
	end
	local parts = {}
	for _, k in plan.keys do
		if not optKeys[k] then
			table.insert(parts, `{keyLit(k)} = false`)
		end
	end
	table.insert(ectx.helpers, `local {name} = table.freeze(\{ {table.concat(parts, ", ")} \})`)
	return name
end

local function countNonOptFields(plan: any): number
	local optKeys: { [string]: boolean } = {}
	for _, bf in plan.bitFields do
		if bf.kind == "opt" or bf.kind == "opt_bool" then
			optKeys[bf.key] = true
		end
	end
	local n = 0
	for _, k in plan.keys do
		if not optKeys[k] then
			n += 1
		end
	end
	return n
end

local function isFlatStruct(plan: any): boolean
	for _, s in plan.fixedFields do
		if not canInlineFixed(s.codec) then
			return false
		end
	end
	for _, s in plan.dynFields do
		if s.kind == "opt" then
			if s.inner.kind ~= "str" and not canInlineFixed(s.inner) then
				return false
			end
		elseif s.codec.kind ~= "str" then
			return false
		end
	end
	return true
end

local function canInlineFlatFixedStruct(c: any): boolean
	if c == nil or c.kind ~= "struct" or c.fixedSize == nil or c._plan == nil then
		return false
	end
	local plan = c._plan
	if (plan.headerBytes ~= 0 and plan.headerBytes ~= 1) or #plan.dynFields ~= 0 or #plan.fixedFields > 8 then
		return false
	end
	if plan.headerBytes == 1 then
		for _, bf in plan.bitFields do
			if bf.kind ~= "bit" or bf.codec.kind ~= "bool" then
				return false
			end
		end
	end
	for _, s in plan.fixedFields do
		if not canInlineFixed(s.codec) then
			return false
		end
	end
	return true
end

local function emitFlatFixedStructWrite(lines: { string }, ind: string, c: any, bVar: string, posExpr: string, vVar: string, checked: boolean)
	local plan = c._plan
	if checked then
		table.insert(lines, `{ind}if type({vVar}) ~= "table" then error("Ion: expected struct table", 0) end`)
	end
	if plan.headerBytes == 1 then
		table.insert(lines, `{ind}local _fh = 0`)
		for _, bf in plan.bitFields do
			local fv = prop(vVar, bf.key)
			if checked then
				table.insert(lines, `{ind}do local _bv = {fv}; if type(_bv) ~= "boolean" then error("Ion: expected boolean", 0) end; if _bv then _fh += {bf.bitMask} end end`)
			else
				table.insert(lines, `{ind}if {fv} then _fh += {bf.bitMask} end`)
			end
		end
		table.insert(lines, `{ind}buffer.writeu8({bVar}, {posExpr}, _fh)`)
	end
	for _, s in plan.fixedFields do
		emitFixedWrite(lines, ind, s.codec, bVar, off(posExpr, s.byteOffset), prop(vVar, s.key), checked)
	end
end

local function emitFlatFixedStructRead(lines: { string }, ind: string, c: any, dstVar: string, bVar: string, posExpr: string, safe: boolean, failFn: ((string) -> string)?)
	local plan = c._plan
	local varByKey: { [string]: string } = {}
	if plan.headerBytes == 1 then
		table.insert(lines, `{ind}local _fh = buffer.readu8({bVar}, {posExpr})`)
		if safe and plan.headerBits < 8 then
			local failExpr = if failFn ~= nil then failFn("non-zero padding bits") else 'error("non-zero padding bits", 0)'
			table.insert(lines, `{ind}if bit32.rshift(_fh, {plan.headerBits}) ~= 0 then {failExpr} end`)
		end
		for i, bf in plan.bitFields do
			local bName = `_sb{i}`
			table.insert(lines, `{ind}local {bName} = bit32.btest(_fh, {bf.bitMask})`)
			varByKey[bf.key] = bName
		end
	end
	for i, s in plan.fixedFields do
		local vName = `_sf{i}`
		table.insert(lines, `{ind}local {vName}`)
		emitFixedReadAssign(lines, ind, s.codec, vName, bVar, off(posExpr, s.byteOffset), safe, failFn)
		varByKey[s.key] = vName
	end
	local parts = table.create(#plan.keys)
	for i, k in plan.keys do
		parts[i] = `{keyLit(k)} = {varByKey[k]}`
	end
	table.insert(lines, `{ind}{dstVar} = \{ {table.concat(parts, ", ")} \}`)
end

local function makeStructSkeleton(plan: any): string
	local optKeys: { [string]: boolean } = {}
	for _, bf in plan.bitFields do
		if bf.kind == "opt" or bf.kind == "opt_bool" then
			optKeys[bf.key] = true
		end
	end
	for _, df in plan.dynFields do
		if df.kind == "opt" then
			optKeys[df.key] = true
		end
	end
	local parts = {}
	for _, k in plan.keys do
		if not optKeys[k] then
			table.insert(parts, `{keyLit(k)} = false`)
		end
	end
	return `\{ {table.concat(parts, ", ")} \}`
end

local function maxBytesForStruct(plan: any): number?
	if not isFlatStruct(plan) then
		return nil
	end
	local total: number = plan.fixedPrefixBytes
	for _, s in plan.dynFields do
		if s.kind == "opt" then
			if canInlineFixed(s.inner) then
				total += s.inner.fixedSize
			elseif s.inner.kind == "str" and (s.inner.maxCount or math.huge) <= 128 then
				local prefB = if s.inner.prefix == "u8" then 1 elseif s.inner.prefix == "u16" then 2 else 8
				total += prefB + s.inner.maxCount
			else
				return nil
			end
		elseif s.codec.kind == "str" and (s.codec.maxCount or math.huge) <= 128 then
			local prefB = if s.codec.prefix == "u8" then 1 elseif s.codec.prefix == "u16" then 2 else 8
			total += prefB + s.codec.maxCount
		else
			return nil
		end
	end
	return if total <= 256 then total else nil
end

local function emitStrWriteLocal(lines: { string }, ind: string, c: any, wVar: string, bVar: string, capVar: string, pVar: string, valExpr: string, checked: boolean, skipEnsure: boolean?)
	local prefBytes = if c.prefix == "u8" then 1 elseif c.prefix == "u16" then 2 else 8
	table.insert(lines, `{ind}do`)
	table.insert(lines, `{ind}\tlocal _s = {valExpr}`)
	if checked then
		table.insert(lines, `{ind}\tif type(_s) ~= "string" then error("Ion: expected string", 0) end`)
	end
	table.insert(lines, `{ind}\tlocal _sn = #_s`)
	if checked then
		table.insert(lines, `{ind}\tif _sn > {c.maxCount} then error("Ion: string too long", 0) end`)
	end
	if not skipEnsure then
		table.insert(lines, `{ind}\tlocal _need = _sn + {prefBytes}`)
		table.insert(lines, `{ind}\tif {pVar} + _need > {capVar} then {wVar}.pos = {pVar}; {bVar} = ensure({wVar}, _need); {capVar} = {wVar}.cap end`)
	end
	if c.prefix == "u8" then
		table.insert(lines, `{ind}\tbuffer.writeu8({bVar}, {pVar}, _sn); {pVar} += 1`)
	elseif c.prefix == "u16" then
		table.insert(lines, `{ind}\tbuffer.writeu16({bVar}, {pVar}, _sn); {pVar} += 2`)
	else
		table.insert(lines, `{ind}\t{pVar} = writeVarUint({bVar}, {pVar}, _sn)`)
	end
	table.insert(lines, `{ind}\tif _sn > 0 then buffer.writestring({bVar}, {pVar}, _s, _sn); {pVar} += _sn end`)
	table.insert(lines, `{ind}end`)
end

-- Emit inline struct write into cursor `wVar` for value `vVar`.
-- When `extBufVar` and `extPosVar` are provided, the caller has already ensured capacity for the full struct.
local function emitStructWriteBody(ectx: EmitCtx, lines: { string }, ind: string, plan: any, wVar: string, vVar: string, checked: boolean, extBufVar: string?, extPosVar: string?)
	if checked then
		table.insert(lines, `{ind}if type({vVar}) ~= "table" then error("Ion: expected struct table", 0) end`)
	end
	local hBytes: number = plan.headerBytes
	local fixedPre: number = plan.fixedPrefixBytes
	local preEnsured = extBufVar ~= nil and extPosVar ~= nil
	local flatDyn = not preEnsured and isFlatStruct(plan) and #plan.dynFields > 0
	local bufExpr = if preEnsured then extBufVar :: string else "_b"
	if preEnsured then
		table.insert(lines, `{ind}local _base = {extPosVar}`)
		table.insert(lines, `{ind}local _p = _base + {fixedPre}`)
	elseif flatDyn then
		table.insert(lines, `{ind}local _base = {wVar}.pos`)
		table.insert(lines, `{ind}local _cap = {wVar}.cap`)
		table.insert(lines, `{ind}local _b = {wVar}.buf`)
		if fixedPre > 0 then
			table.insert(lines, `{ind}if _base + {fixedPre} > _cap then _b = ensure({wVar}, {fixedPre}); _cap = {wVar}.cap end`)
		end
		table.insert(lines, `{ind}local _p = _base + {fixedPre}`)
	else
		table.insert(lines, `{ind}local _base = {wVar}.pos`)
		table.insert(lines, `{ind}local _b = if _base + {fixedPre} <= {wVar}.cap then {wVar}.buf else ensure({wVar}, {fixedPre})`)
		table.insert(lines, `{ind}{wVar}.pos = _base + {fixedPre}`)
	end
	if hBytes > 0 then
		table.insert(lines, `{ind}local _hdr = 0`)
		for _, s in plan.bitFields do
			local fv = prop(vVar, s.key)
			if s.kind == "bit" then
				local ck = s.codec.kind
				if ck == "bool" then
					if checked then
						table.insert(lines, `{ind}do local _bv = {fv}; if type(_bv) ~= "boolean" then error("Ion: expected bool", 0) end; if _bv then _hdr += {s.bitMask} end end`)
					else
						table.insert(lines, `{ind}if {fv} then _hdr += {s.bitMask} end`)
					end
				elseif ck == "enum" then
					local eMap = getEnumVars(ectx, s.codec)
					table.insert(lines, `{ind}do local _ei = {eMap}[{fv}]; if _ei == nil then error("Ion: invalid enum", 0) end; _hdr += bit32.lshift(_ei, {s.bitPos}) end`)
				elseif ck == "bits" then
					local maxV = bit32.lshift(1, s.bitWidth) - 1
					if checked then
						table.insert(lines, `{ind}do local _bi = {fv}; if type(_bi) ~= "number" or _bi < 0 or _bi > {maxV} or _bi ~= math.floor(_bi) then error("Ion: invalid bits", 0) end; _hdr += bit32.lshift(_bi, {s.bitPos}) end`)
					else
						table.insert(lines, `{ind}_hdr += bit32.lshift({fv}, {s.bitPos})`)
					end
				end
			elseif s.kind == "opt_bool" then
				if checked then
					table.insert(lines, `{ind}do local _ob = {fv}; if _ob ~= nil then if type(_ob) ~= "boolean" then error("Ion: expected optional bool", 0) end; _hdr += {s.bitMask} + (if _ob then {s.bitMask * 2} else 0) end end`)
				else
					table.insert(lines, `{ind}do local _ob = {fv}; if _ob ~= nil then _hdr += {s.bitMask} + (if _ob then {s.bitMask * 2} else 0) end end`)
				end
			end
		end
	end
	for _, s in plan.fixedFields do
		if canInlineFixed(s.codec) then
			emitFixedWrite(lines, ind, s.codec, bufExpr, off("_base", s.byteOffset), prop(vVar, s.key), checked)
		else
			local ref = ectx.refVars[s.codec.signature]
			local fn = if checked then "writeCheckedAt" else "writeAt"
			table.insert(lines, `{ind}{ref}.{fn}({bufExpr}, {off("_base", s.byteOffset)}, {prop(vVar, s.key)})`)
		end
	end
	if preEnsured or flatDyn then
		for _, s in plan.dynFields do
			local fv = prop(vVar, s.key)
			if s.kind == "opt" then
				table.insert(lines, `{ind}do local _ov = {fv}; if _ov ~= nil then`)
				table.insert(lines, `{ind}\t_hdr += {s.bitMask}`)
				if s.inner.kind == "str" then
					emitStrWriteLocal(lines, ind .. "\t", s.inner, wVar, bufExpr, "_cap", "_p", "_ov", checked, preEnsured)
				else
					local sz = s.inner.fixedSize
					if not preEnsured then
						table.insert(lines, `{ind}\tif _p + {sz} > _cap then {wVar}.pos = _p; _b = ensure({wVar}, {sz}); _cap = {wVar}.cap end`)
					end
					emitFixedWrite(lines, ind .. "\t", s.inner, bufExpr, "_p", "_ov", checked)
					table.insert(lines, `{ind}\t_p += {sz}`)
				end
				table.insert(lines, `{ind}end end`)
			else
				emitStrWriteLocal(lines, ind, s.codec, wVar, bufExpr, "_cap", "_p", fv, checked, preEnsured)
			end
		end
		if hBytes > 0 then
			emitHdrWrite(lines, ind, bufExpr, "_base", hBytes, "_hdr")
		end
		if preEnsured then
			table.insert(lines, `{ind}{extPosVar} = _p`)
		else
			table.insert(lines, `{ind}{wVar}.pos = _p`)
		end
	else
		for _, s in plan.dynFields do
			local fv = prop(vVar, s.key)
			if s.kind == "opt" then
				table.insert(lines, `{ind}do local _ov = {fv}; if _ov ~= nil then`)
				table.insert(lines, `{ind}\t_hdr += {s.bitMask}`)
				if s.inner.kind == "str" then
					emitStrWrite(lines, ind .. "\t", s.inner, wVar, "_ov", checked)
				elseif canInlineFixed(s.inner) then
					local sz = s.inner.fixedSize
					table.insert(lines, `{ind}\tlocal _ob = ensure({wVar}, {sz})`)
					emitFixedWrite(lines, ind .. "\t", s.inner, "_ob", `{wVar}.pos`, "_ov", checked)
					table.insert(lines, `{ind}\t{wVar}.pos += {sz}`)
				else
					local ref = ectx.refVars[s.inner.signature]
					local fn = if checked then "writeChecked" else "write"
					table.insert(lines, `{ind}\t{ref}.{fn}({wVar}, _ov)`)
				end
				table.insert(lines, `{ind}end end`)
			elseif s.codec.kind == "str" then
				emitStrWrite(lines, ind, s.codec, wVar, fv, checked)
			else
				local ref = ectx.refVars[s.codec.signature]
				local fn = if checked then "writeChecked" else "write"
				table.insert(lines, `{ind}{ref}.{fn}({wVar}, {fv})`)
			end
		end
		if hBytes > 0 then
			emitHdrWrite(lines, ind, `{wVar}.buf`, "_base", hBytes, "_hdr")
		end
	end
end

-- Emit inline struct read from buffer `bVar` at `pVar`, assigning table to `dstVar` and advancing `pVar`.
-- Uses DUPTABLE table literals for <= 24 non-optional fields and table.clone(_tplN) for > 24 fields.
local function emitStructReadBody(ectx: EmitCtx, lines: { string }, ind: string, plan: any, tplVar: string?, bVar: string, pVar: string, dstVar: string, safe: boolean, skipBounds: boolean?, skipDepth: boolean?, isAt: boolean?, parentDepthPop: boolean?, extraKey: string?, extraValLit: string?)
	local hBytes: number = plan.headerBytes
	local fixedPre: number = plan.fixedPrefixBytes
	local flat = isFlatStruct(plan)
	local trackDepth = safe and not skipDepth
	local popSelf = trackDepth and not flat
	local depthDec = (if popSelf then 1 else 0) + (if parentDepthPop then 1 else 0)
	local popPrefix = if depthDec == 1 then "ctx.depth -= 1; " elseif depthDec == 2 then "ctx.depth -= 2; " else ""
	local failHelper = if isAt then "_sfailAt" else "_sfail"
	local function fail(msg: string): string
		return `{popPrefix}return {failHelper}(ctx, {string.format("%q", msg)})`
	end
	local function failNoSelfPop(msg: string): string
		local p = if parentDepthPop then "ctx.depth -= 1; " else ""
		return `{p}return {failHelper}(ctx, {string.format("%q", msg)})`
	end
	if safe then
		if trackDepth then
			if flat then
				table.insert(lines, `{ind}if ctx.depth + 1 > ctx.maxDepth then {failNoSelfPop("nesting depth exceeded")} end`)
			else
				table.insert(lines, `{ind}ctx.depth += 1; if ctx.depth > ctx.maxDepth then {fail("nesting depth exceeded")} end`)
			end
		end
		if not skipBounds then
			table.insert(lines, `{ind}if {pVar} + {fixedPre} > ctx.len then {fail("buffer truncated")} end`)
		end
	end
	if hBytes > 0 then
		table.insert(lines, `{ind}local _hdr = {hdrReadExpr(bVar, pVar, hBytes)}`)
		if safe and (plan.headerBits % 8) ~= 0 then
			table.insert(lines, `{ind}if bit32.rshift(_hdr, {plan.headerBits}) ~= 0 then {fail("non-zero padding bits")} end`)
		end
	end

	local useLiteral = tplVar == nil
	if useLiteral then
		-- Evaluate fields in exact canonical wire order into local temps, then construct a single DUPTABLE literal!
		local varByKey: { [string]: string } = {}
		local optKeys: { [string]: boolean } = {}
		local optOrder: { string } = {}
		for idx, k in plan.keys do
			varByKey[k] = `_f{idx}`
		end
		for _, bf in plan.bitFields do
			if bf.kind == "opt" or bf.kind == "opt_bool" then
				optKeys[bf.key] = true
				table.insert(optOrder, bf.key)
			end
		end

		if hBytes > 0 then
			for _, s in plan.bitFields do
				local vName = varByKey[s.key]
				if s.kind == "bit" then
					local ck = s.codec.kind
					if ck == "bool" then
						table.insert(lines, `{ind}local {vName} = bit32.btest(_hdr, {s.bitMask})`)
					elseif ck == "enum" then
						local _, eVal = getEnumVars(ectx, s.codec)
						if safe then
							table.insert(lines, `{ind}local {vName} = {eVal}[bit32.extract(_hdr, {s.bitPos}, {s.bitWidth}) + 1]; if {vName} == nil then {fail("Ion: invalid enum")} end`)
						else
							table.insert(lines, `{ind}local {vName} = {eVal}[bit32.extract(_hdr, {s.bitPos}, {s.bitWidth}) + 1]`)
						end
					elseif ck == "bits" then
						table.insert(lines, `{ind}local {vName} = bit32.extract(_hdr, {s.bitPos}, {s.bitWidth})`)
					end
				elseif s.kind == "opt_bool" then
					table.insert(lines, `{ind}local {vName} = nil`)
					table.insert(lines, `{ind}if bit32.btest(_hdr, {s.bitMask}) then {vName} = bit32.btest(_hdr, {s.bitMask * 2})`)
					if safe then
						table.insert(lines, `{ind}elseif bit32.btest(_hdr, {s.bitMask * 2}) then {fail("non-canonical opt(bool)")}`)
					end
					table.insert(lines, `{ind}end`)
				end
			end
		end

		for _, s in plan.fixedFields do
			local vName = varByKey[s.key]
			if canInlineFixed(s.codec) then
				table.insert(lines, `{ind}local {vName}`)
				emitFixedReadAssign(lines, ind, s.codec, vName, bVar, off(pVar, s.byteOffset), safe, if safe then fail else nil)
			else
				local ref = ectx.refVars[s.codec.signature]
				if safe then
					table.insert(lines, `{ind}local {vName} = {ref}.readSafeAt({bVar}, {off(pVar, s.byteOffset)}, ctx); if {vName} == nil then {popPrefix}return {if isAt then "nil" else "nil, -1"} end`)
				else
					table.insert(lines, `{ind}local {vName} = {ref}.readAt({bVar}, {off(pVar, s.byteOffset)})`)
				end
			end
		end

		if not skipBounds then
			table.insert(lines, `{ind}{pVar} += {fixedPre}`)
		end

		for _, s in plan.dynFields do
			local vName = varByKey[s.key]
			table.insert(lines, `{ind}local {vName} = nil`)
			if s.kind == "opt" then
				table.insert(lines, `{ind}if bit32.btest(_hdr, {s.bitMask}) then`)
				if s.inner.kind == "str" then
					emitStrRead(lines, ind .. "\t", s.inner, vName, bVar, pVar, safe, if safe then fail else nil)
				elseif canInlineFixed(s.inner) then
					local sz = s.inner.fixedSize
					if safe then
						table.insert(lines, `{ind}\tif {pVar} + {sz} > ctx.len then {fail("buffer truncated")} end`)
					end
					emitFixedReadAssign(lines, ind .. "\t", s.inner, vName, bVar, pVar, safe, if safe then fail else nil)
					table.insert(lines, `{ind}\t{pVar} += {sz}`)
				else
					local ref = ectx.refVars[s.inner.signature]
					local rfn = readMethodFor(s.inner, safe)
					if safe then
						table.insert(lines, `{ind}\t{vName}, {pVar} = {ref}.{rfn}({bVar}, {pVar}, ctx); if {pVar} < 0 then {popPrefix}return {if isAt then "nil" else "nil, -1"} end`)
					else
						table.insert(lines, `{ind}\t{vName}, {pVar} = {ref}.{rfn}({bVar}, {pVar})`)
					end
				end
				table.insert(lines, `{ind}end`)
			elseif s.codec.kind == "str" then
				emitStrRead(lines, ind, s.codec, vName, bVar, pVar, safe, if safe then fail else nil)
			else
				local ref = ectx.refVars[s.codec.signature]
				local rfn = readMethodFor(s.codec, safe)
				if safe then
					table.insert(lines, `{ind}{vName}, {pVar} = {ref}.{rfn}({bVar}, {pVar}, ctx); if {pVar} < 0 then {popPrefix}return {if isAt then "nil" else "nil, -1"} end`)
				else
					table.insert(lines, `{ind}{vName}, {pVar} = {ref}.{rfn}({bVar}, {pVar})`)
				end
			end
		end

		local litParts = {}
		local hasExtra = false
		for _, k in plan.keys do
			if k == extraKey then
				hasExtra = true
				if extraValLit ~= nil then
					table.insert(litParts, `{keyLit(k)} = {extraValLit}`)
				end
			else
				table.insert(litParts, `{keyLit(k)} = {varByKey[k]}`)
			end
		end
		if extraKey ~= nil and extraValLit ~= nil and not hasExtra then
			table.insert(litParts, `{keyLit(extraKey)} = {extraValLit}`)
		end
		table.insert(lines, `{ind}local {dstVar} = \{ {table.concat(litParts, ", ")} \}`)
		if popSelf then
			table.insert(lines, `{ind}ctx.depth -= 1`)
		end
		return
	end

	table.insert(lines, `{ind}local {dstVar} = table.clone({tplVar})`)
	if hBytes > 0 then
		for _, s in plan.bitFields do
			local target = prop(dstVar, s.key)
			if s.kind == "bit" then
				local ck = s.codec.kind
				if ck == "bool" then
					table.insert(lines, `{ind}{target} = bit32.btest(_hdr, {s.bitMask})`)
				elseif ck == "enum" then
					local _, eVal = getEnumVars(ectx, s.codec)
					if safe then
						table.insert(lines, `{ind}do local _ev = {eVal}[bit32.extract(_hdr, {s.bitPos}, {s.bitWidth}) + 1]; if _ev == nil then {fail("Ion: invalid enum")} end; {target} = _ev end`)
					else
						table.insert(lines, `{ind}{target} = {eVal}[bit32.extract(_hdr, {s.bitPos}, {s.bitWidth}) + 1]`)
					end
				elseif ck == "bits" then
					table.insert(lines, `{ind}{target} = bit32.extract(_hdr, {s.bitPos}, {s.bitWidth})`)
				end
			elseif s.kind == "opt_bool" then
				table.insert(lines, `{ind}if bit32.btest(_hdr, {s.bitMask}) then {target} = bit32.btest(_hdr, {s.bitMask * 2})`)
				if safe then
					table.insert(lines, `{ind}elseif bit32.btest(_hdr, {s.bitMask * 2}) then {fail("non-canonical opt(bool)")}`)
				end
				table.insert(lines, `{ind}end`)
			end
		end
	end
	for _, s in plan.fixedFields do
		if canInlineFixed(s.codec) then
			emitFixedReadAssign(lines, ind, s.codec, prop(dstVar, s.key), bVar, off(pVar, s.byteOffset), safe, if safe then fail else nil)
		else
			local ref = ectx.refVars[s.codec.signature]
			if safe then
				table.insert(lines, `{ind}do local _sv = {ref}.readSafeAt({bVar}, {off(pVar, s.byteOffset)}, ctx); if _sv == nil then {popPrefix}return {if isAt then "nil" else "nil, -1"} end; {prop(dstVar, s.key)} = _sv end`)
			else
				table.insert(lines, `{ind}{prop(dstVar, s.key)} = {ref}.readAt({bVar}, {off(pVar, s.byteOffset)})`)
			end
		end
	end
	if not skipBounds then
		table.insert(lines, `{ind}{pVar} += {fixedPre}`)
	end
	for _, s in plan.dynFields do
		local target = prop(dstVar, s.key)
		if s.kind == "opt" then
			table.insert(lines, `{ind}if bit32.btest(_hdr, {s.bitMask}) then`)
			if s.inner.kind == "str" then
				emitStrRead(lines, ind .. "\t", s.inner, target, bVar, pVar, safe, if safe then fail else nil)
			elseif canInlineFixed(s.inner) then
				local sz = s.inner.fixedSize
				if safe then
					table.insert(lines, `{ind}\tif {pVar} + {sz} > ctx.len then {fail("buffer truncated")} end`)
				end
				emitFixedReadAssign(lines, ind .. "\t", s.inner, target, bVar, pVar, safe, if safe then fail else nil)
				table.insert(lines, `{ind}\t{pVar} += {sz}`)
			else
				local ref = ectx.refVars[s.inner.signature]
				local rfn = readMethodFor(s.inner, safe)
				if safe then
					table.insert(lines, `{ind}\t{target}, {pVar} = {ref}.{rfn}({bVar}, {pVar}, ctx); if {pVar} < 0 then {popPrefix}return {if isAt then "nil" else "nil, -1"} end`)
				else
					table.insert(lines, `{ind}\t{target}, {pVar} = {ref}.{rfn}({bVar}, {pVar})`)
				end
			end
			table.insert(lines, `{ind}end`)
		elseif s.codec.kind == "str" then
			emitStrRead(lines, ind, s.codec, target, bVar, pVar, safe, if safe then fail else nil)
		else
			local ref = ectx.refVars[s.codec.signature]
			local rfn = readMethodFor(s.codec, safe)
			if safe then
				table.insert(lines, `{ind}{target}, {pVar} = {ref}.{rfn}({bVar}, {pVar}, ctx); if {pVar} < 0 then {popPrefix}return {if isAt then "nil" else "nil, -1"} end`)
			else
				table.insert(lines, `{ind}{target}, {pVar} = {ref}.{rfn}({bVar}, {pVar})`)
			end
		end
	end
	if popSelf then
		table.insert(lines, `{ind}ctx.depth -= 1`)
	end
end

-- Emit inline zero-allocation struct read directly into an existing scratch table `dstVar`.
local function emitStructReadInto(ectx: EmitCtx, lines: { string }, ind: string, plan: any, bVar: string, pVar: string, dstVar: string, skipAdvance: boolean?)
	local hBytes: number = plan.headerBytes
	local fixedPre: number = plan.fixedPrefixBytes
	if hBytes > 0 then
		table.insert(lines, `{ind}local _hdr = {hdrReadExpr(bVar, pVar, hBytes)}`)
		for _, s in plan.bitFields do
			local target = prop(dstVar, s.key)
			if s.kind == "bit" then
				local ck = s.codec.kind
				if ck == "bool" then
					table.insert(lines, `{ind}{target} = bit32.btest(_hdr, {s.bitMask})`)
				elseif ck == "enum" then
					local _, eVal = getEnumVars(ectx, s.codec)
					table.insert(lines, `{ind}{target} = {eVal}[bit32.extract(_hdr, {s.bitPos}, {s.bitWidth}) + 1]`)
				elseif ck == "bits" then
					table.insert(lines, `{ind}{target} = bit32.extract(_hdr, {s.bitPos}, {s.bitWidth})`)
				end
			elseif s.kind == "opt_bool" then
				table.insert(lines, `{ind}if bit32.btest(_hdr, {s.bitMask}) then {target} = bit32.btest(_hdr, {s.bitMask * 2}) else {target} = nil end`)
			end
		end
	end
	for _, s in plan.fixedFields do
		local target = prop(dstVar, s.key)
		if canInlineFixed(s.codec) then
			emitFixedReadAssign(lines, ind, s.codec, target, bVar, off(pVar, s.byteOffset), false)
		else
			local ref = ectx.refVars[s.codec.signature]
			table.insert(lines, `{ind}{target} = {ref}.readAt({bVar}, {off(pVar, s.byteOffset)})`)
		end
	end
	if not skipAdvance then
		table.insert(lines, `{ind}{pVar} += {fixedPre}`)
	end
	for _, s in plan.dynFields do
		local target = prop(dstVar, s.key)
		if s.kind == "opt" then
			table.insert(lines, `{ind}if bit32.btest(_hdr, {s.bitMask}) then`)
			if s.inner.kind == "str" then
				emitStrRead(lines, ind .. "\t", s.inner, target, bVar, pVar, false)
			elseif canInlineFixed(s.inner) then
				emitFixedReadAssign(lines, ind .. "\t", s.inner, target, bVar, pVar, false)
				table.insert(lines, `{ind}\t{pVar} += {s.inner.fixedSize}`)
			else
				local ref = ectx.refVars[s.inner.signature]
				table.insert(lines, `{ind}\t{target}, {pVar} = {ref}.{readMethodFor(s.inner, false)}({bVar}, {pVar})`)
			end
			table.insert(lines, `{ind}else {target} = nil end`)
		elseif s.codec.kind == "str" then
			emitStrRead(lines, ind, s.codec, target, bVar, pVar, false)
		else
			local ref = ectx.refVars[s.codec.signature]
			table.insert(lines, `{ind}{target}, {pVar} = {ref}.{readMethodFor(s.codec, false)}({bVar}, {pVar})`)
		end
	end
end

local function generate(schemaTable: { [string]: any }): (string, number, number)
	local ectx: EmitCtx = { helpers = {}, enumId = 0, enumTables = {}, tplId = 0, refId = 0, refVars = {} }
	local seen: { [string]: boolean } = {}
	local entries: { string } = {}
	local compiledCount, totalCount = 0, 0
	local sdHelpers: SoADeltaGen.GenHelpers = {
		canInlineFixed = canInlineFixed,
		canCompile = canCompile,
		canCompileStruct = canCompileStruct,
		emitFixedWrite = emitFixedWrite,
		emitFixedReadAssign = emitFixedReadAssign,
		emitStrWrite = emitStrWrite,
		emitStrRead = emitStrRead,
		emitWritePrefix = emitWritePrefix,
		emitReadPrefix = emitReadPrefix,
		emitHdrWrite = emitHdrWrite,
		hdrReadExpr = hdrReadExpr,
		getEnumVars = getEnumVars,
		makeTemplateVar = makeTemplateVar,
		countNonOptFields = countNonOptFields,
		minBytesForCodec = minBytesForCodec,
	}

	local names: { string } = {}
	for k in schemaTable do
		table.insert(names, k)
	end
	table.sort(names)

	local function compileOne(c: any)
		if type(c) ~= "table" or type(c.signature) ~= "string" then
			return
		end
		if seen[c.signature] then
			return
		end
		seen[c.signature] = true
		totalCount += 1
		if not canCompile(c) then
			return
		end

		-- Compile child dependencies first so local _cN upvalues are defined before parent entries
		if c.kind == "opt" then
			compileOne(c.inner)
		elseif c.kind == "struct" then
			for _, s in c._plan.fixedFields do
				if not canInlineFixed(s.codec) then
					compileOne(s.codec)
				end
			end
			for _, s in c._plan.dynFields do
				if s.kind == "opt" then
					if s.inner.kind ~= "str" and not canInlineFixed(s.inner) then
						compileOne(s.inner)
					end
				elseif s.codec.kind ~= "str" then
					compileOne(s.codec)
				end
			end
		elseif c.kind == "array" or c.kind == "keyedArray" then
			local e = c.elem
			if e.kind == "struct" then
				for _, s in e._plan.fixedFields do
					if not canInlineFixed(s.codec) then
						compileOne(s.codec)
					end
				end
				for _, s in e._plan.dynFields do
					if s.kind == "opt" then
						if s.inner.kind ~= "str" and not canInlineFixed(s.inner) then
							compileOne(s.inner)
						end
					elseif s.codec.kind ~= "str" then
						compileOne(s.codec)
					end
				end
			elseif e.kind ~= "bool" and e.kind ~= "vec3" and e.kind ~= "str" and not canInlineFixed(e) then
				compileOne(e)
			end
		elseif c.kind == "map" then
			compileOne(c.keyCodec)
			compileOne(c.valCodec)
		elseif c.kind == "tagged" then
			for _, vc in c.idxToCodec do
				compileOne(vc)
			end
		elseif c.kind == "soa" then
			SoADeltaGen.collectSoADeps(c, sdHelpers, compileOne)
		elseif c.kind == "delta" then
			SoADeltaGen.collectDeltaDeps(c, sdHelpers, compileOne)
		end

		compiledCount += 1
		ectx.refId += 1
		local refVar = `_c{ectx.refId}`
		ectx.refVars[c.signature] = refVar

		local body: { string } = {}
		local sigLit = string.format("%q", c.signature)
		table.insert(body, `{refVar} = \{`)

		local function sfailFn(msg: string): string
			return `return _sfail(ctx, {string.format("%q", msg)})`
		end
		local function sfailAtFn(msg: string): string
			return `return _sfailAt(ctx, {string.format("%q", msg)})`
		end
		local function sfailPopFn(msg: string): string
			return `ctx.depth -= 1; return _sfail(ctx, {string.format("%q", msg)})`
		end
		if canInlineFixed(c) then
			local sz = c.fixedSize
			table.insert(body, `\tfixedSize = {sz},`)
			table.insert(body, `\tboundsSafeOnly = {tostring(c.boundsSafeOnly == true)},`)
			for _, pair in { { "writeAt", false }, { "writeCheckedAt", true } } :: { { any } } do
				table.insert(body, `\t{pair[1]} = function(b, _p, v)`)
				emitFixedWrite(body, "\t\t", c, "b", "_p", "v", pair[2])
				table.insert(body, "\tend,")
			end
			for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
				table.insert(body, `\t{pair[1]} = function(w, v)`)
				table.insert(body, `\t\tlocal _p = w.pos`)
				table.insert(body, `\t\tlocal b = if _p + {sz} <= w.cap then w.buf else ensure(w, {sz})`)
				emitFixedWrite(body, "\t\t", c, "b", "_p", "v", pair[2])
				table.insert(body, `\t\tw.pos = _p + {sz}`)
				table.insert(body, "\tend,")
			end
			table.insert(body, `\treadAt = function(b, pos) local _r;`)
			emitFixedReadAssign(body, "\t\t", c, "_r", "b", "pos", false)
			table.insert(body, "\t\treturn _r end,")
			table.insert(body, `\treadSafeAt = function(b, pos, ctx) local _r;`)
			emitFixedReadAssign(body, "\t\t", c, "_r", "b", "pos", true, sfailAtFn)
			table.insert(body, "\t\treturn _r end,")
			table.insert(body, `\tread = function(b, pos) local _r;`)
			emitFixedReadAssign(body, "\t\t", c, "_r", "b", "pos", false)
			table.insert(body, `\t\treturn _r, pos + {sz} end,`)
			table.insert(body, `\treadSafe = function(b, pos, ctx) if pos + {sz} > ctx.len then return _sfail(ctx, "buffer truncated") end; local _r;`)
			emitFixedReadAssign(body, "\t\t", c, "_r", "b", "pos", true, sfailFn)
			table.insert(body, `\t\treturn _r, pos + {sz} end,`)
		elseif c.kind == "str" then
			for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
				table.insert(body, `\t{pair[1]} = function(w, v)`)
				emitStrWrite(body, "\t\t", c, "w", "v", pair[2])
				table.insert(body, "\tend,")
			end
			for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
				local args = if pair[2] then "b, pos, ctx" else "b, pos"
				table.insert(body, `\t{pair[1]} = function({args})`)
				table.insert(body, "\t\tlocal out")
				emitStrRead(body, "\t\t", c, "out", "b", "pos", pair[2], if pair[2] then sfailFn else nil)
				table.insert(body, "\t\treturn out, pos")
				table.insert(body, "\tend,")
			end
		elseif c.kind == "struct" then
			local plan = c._plan
			local tplVar: string? = if countNonOptFields(plan) > 24 then makeTemplateVar(ectx, plan) else nil
			if plan.fixedSize ~= nil then
				table.insert(body, `\tfixedSize = {plan.fixedSize},`)
				for _, pair in { { "writeAt", false }, { "writeCheckedAt", true } } :: { { any } } do
					table.insert(body, `\t{pair[1]} = function(_b, _base, v)`)
					if pair[2] then
						table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected struct table", 0) end`)
					end
					if plan.headerBytes > 0 then
						table.insert(body, "\t\tlocal _hdr = 0")
						for _, s in plan.bitFields do
							local fv = prop("v", s.key)
							if s.kind == "bit" and s.codec.kind == "bool" then
								if pair[2] then
									table.insert(body, `\t\tdo local _bv = {fv}; if type(_bv) ~= "boolean" then error("Ion: expected bool", 0) end; if _bv then _hdr += {s.bitMask} end end`)
								else
									table.insert(body, `\t\tif {fv} then _hdr += {s.bitMask} end`)
								end
							elseif s.kind == "bit" and s.codec.kind == "enum" then
								local eMap = getEnumVars(ectx, s.codec)
								table.insert(body, `\t\tdo local _ei = {eMap}[{fv}]; if _ei == nil then error("Ion: invalid enum", 0) end; _hdr += bit32.lshift(_ei, {s.bitPos}) end`)
							elseif s.kind == "bit" and s.codec.kind == "bits" then
								local maxV = bit32.lshift(1, s.bitWidth) - 1
								if pair[2] then
									table.insert(body, `\t\tdo local _bi = {fv}; if type(_bi) ~= "number" or _bi < 0 or _bi > {maxV} or _bi ~= math.floor(_bi) then error("Ion: invalid bits", 0) end; _hdr += bit32.lshift(_bi, {s.bitPos}) end`)
								else
									table.insert(body, `\t\t_hdr += bit32.lshift({fv}, {s.bitPos})`)
								end
							elseif s.kind == "opt_bool" then
								if pair[2] then
									table.insert(body, `\t\tdo local _ob = {fv}; if _ob ~= nil then if type(_ob) ~= "boolean" then error("Ion: expected optional bool", 0) end; _hdr += {s.bitMask} + (if _ob then {s.bitMask * 2} else 0) end end`)
								else
									table.insert(body, `\t\tdo local _ob = {fv}; if _ob ~= nil then _hdr += {s.bitMask} + (if _ob then {s.bitMask * 2} else 0) end end`)
								end
							end
						end
						emitHdrWrite(body, "\t\t", "_b", "_base", plan.headerBytes, "_hdr")
					end
					for _, s in plan.fixedFields do
						if canInlineFixed(s.codec) then
							emitFixedWrite(body, "\t\t", s.codec, "_b", off("_base", s.byteOffset), prop("v", s.key), pair[2])
						else
							local ref = ectx.refVars[s.codec.signature]
							table.insert(body, `\t\t{ref}.{pair[1]}(_b, {off("_base", s.byteOffset)}, {prop("v", s.key)})`)
						end
					end
					table.insert(body, "\tend,")
				end
				for _, pair in { { "readAt", false }, { "readSafeAt", true } } :: { { any } } do
					local args = if pair[2] then "b, pos, ctx" else "b, pos"
					table.insert(body, `\t{pair[1]} = function({args})`)
					emitStructReadBody(ectx, body, "\t\t", plan, tplVar, "b", "pos", "res", pair[2], true, false, true)
					table.insert(body, "\t\treturn res")
					table.insert(body, "\tend,")
				end
			end
			for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
				table.insert(body, `\t{pair[1]} = function(w, v)`)
				emitStructWriteBody(ectx, body, "\t\t", plan, "w", "v", pair[2])
				table.insert(body, "\tend,")
			end
			for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
				local args = if pair[2] then "b, pos, ctx" else "b, pos"
				table.insert(body, `\t{pair[1]} = function({args})`)
				emitStructReadBody(ectx, body, "\t\t", plan, tplVar, "b", "pos", "res", pair[2])
				table.insert(body, "\t\treturn res, pos")
				table.insert(body, "\tend,")
			end
		elseif c.kind == "array" or c.kind == "keyedArray" then
			local elem = c.elem
			local maxN = c.maxCount
			local pref = c.prefix
			if elem.kind == "bool" then
				for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
					table.insert(body, `\t{pair[1]} = function(w, v)`)
					if pair[2] then
						table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected array", 0) end`)
					end
					table.insert(body, "\t\tlocal n = #v")
					if pair[2] then
						table.insert(body, `\t\tif n > {maxN} then error("Ion: array too long", 0) end`)
					end
					local nbExpr = "bit32.rshift(n + 7, 3)"
					emitWritePrefixAndEnsure(body, "\t\t", pref, "w", "n", nbExpr, "_b", "_p")
					table.insert(body, `\t\tw.pos = writeBoolsPacked(_b, _p, v, n, {tostring(pair[2])})`)
					table.insert(body, "\tend,")
				end
				for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
					local args = if pair[2] then "b, pos, ctx" else "b, pos"
					table.insert(body, `\t{pair[1]} = function({args})`)
					emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then sfailFn else nil)
					if pair[2] then
						table.insert(body, "\t\tlocal nb = math.ceil(n / 8)")
						table.insert(body, `\t\tif n > ctx.itemsLeft or pos + nb > ctx.len then return _sfail(ctx, "buffer truncated") end`)
						table.insert(body, "\t\tctx.itemsLeft -= n")
						table.insert(body, "\t\treturn readBoolsPacked(b, pos, n, true, ctx)")
					else
						table.insert(body, "\t\treturn readBoolsPacked(b, pos, n, false, nil)")
					end
					table.insert(body, "\tend,")
				end
			elseif elem.kind == "vec3" then
				for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
					table.insert(body, `\t{pair[1]} = function(w, v)`)
					if pair[2] then
						table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected array", 0) end`)
					end
					table.insert(body, "\t\tlocal n = #v")
					if pair[2] then
						table.insert(body, `\t\tif n > {maxN} then error("Ion: array too long", 0) end`)
					end
					emitWritePrefixAndEnsure(body, "\t\t", pref, "w", "n", "n * 12", "b", "p")
					if pair[2] then
						table.insert(body, "\t\tif HAS_VEC3_OPS and NATIVE_VEC3 then")
						table.insert(body, "\t\t\tfor i = 1, n do")
						table.insert(body, "\t\t\t\tlocal _v = v[i]")
						table.insert(body, `\t\t\t\tif type(_v) ~= "vector" then error("Ion: expected Vector3", 0) end`)
						table.insert(body, `\t\t\t\tif (_v.x - _v.x) + (_v.y - _v.y) + (_v.z - _v.z) ~= 0 then error("Ion: non-finite vec3", 0) end`)
						table.insert(body, "\t\t\t\tbuffer.writevectorf32x3(b, p, _v)")
						table.insert(body, "\t\t\t\tp += 12")
						table.insert(body, "\t\t\tend")
						table.insert(body, "\t\telseif NATIVE_VEC3 then")
						table.insert(body, "\t\t\tfor i = 1, n do")
						table.insert(body, "\t\t\t\tlocal _v = v[i]")
						table.insert(body, `\t\t\t\tif type(_v) ~= "vector" then error("Ion: expected Vector3", 0) end`)
						table.insert(body, "\t\t\t\tlocal _x, _y, _z = _v.x, _v.y, _v.z")
						table.insert(body, `\t\t\t\tif (_x - _x) + (_y - _y) + (_z - _z) ~= 0 then error("Ion: non-finite vec3", 0) end`)
						table.insert(body, "\t\t\t\tbuffer.writef32(b, p, _x); buffer.writef32(b, p + 4, _y); buffer.writef32(b, p + 8, _z)")
						table.insert(body, "\t\t\t\tp += 12")
						table.insert(body, "\t\t\tend")
						table.insert(body, "\t\telse")
						table.insert(body, "\t\t\tfor i = 1, n do writeVec3Checked(b, p, v[i]); p += 12 end")
						table.insert(body, "\t\tend")
					else
						table.insert(body, "\t\tif HAS_VEC3_OPS and NATIVE_VEC3 then")
						table.insert(body, "\t\t\tfor i = 1, n do buffer.writevectorf32x3(b, p, v[i]); p += 12 end")
						table.insert(body, "\t\telse")
						table.insert(body, "\t\t\tfor i = 1, n do local _v = v[i]; buffer.writef32(b, p, _v.X); buffer.writef32(b, p + 4, _v.Y); buffer.writef32(b, p + 8, _v.Z); p += 12 end")
						table.insert(body, "\t\tend")
					end
					table.insert(body, "\t\tw.pos = p")
					table.insert(body, "\tend,")
				end
				for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
					local args = if pair[2] then "b, pos, ctx" else "b, pos"
					table.insert(body, `\t{pair[1]} = function({args})`)
					emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then sfailFn else nil)
					if pair[2] then
						table.insert(body, `\t\tif n > ctx.itemsLeft or pos + n * 12 > ctx.len then return _sfail(ctx, "buffer truncated") end`)
						table.insert(body, "\t\tctx.itemsLeft -= n")
					end
					table.insert(body, "\t\tlocal out = table.create(n)")
					if pair[2] then
						table.insert(body, "\t\tif HAS_VEC3_OPS and NATIVE_VEC3 then")
						table.insert(body, "\t\t\tfor i = 1, n do")
						table.insert(body, "\t\t\t\tlocal _v = buffer.readvectorf32x3(b, pos)")
						table.insert(body, `\t\t\t\tif (_v.x - _v.x) + (_v.y - _v.y) + (_v.z - _v.z) ~= 0 then return _sfail(ctx, "Ion: non-finite vec3") end`)
						table.insert(body, "\t\t\t\tout[i] = _v")
						table.insert(body, "\t\t\t\tpos += 12")
						table.insert(body, "\t\t\tend")
						table.insert(body, "\t\telseif NATIVE_VEC3 then")
						table.insert(body, "\t\t\tfor i = 1, n do")
						table.insert(body, "\t\t\t\tlocal _x, _y, _z = buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)")
						table.insert(body, `\t\t\t\tif (_x - _x) + (_y - _y) + (_z - _z) ~= 0 then return _sfail(ctx, "Ion: non-finite vec3") end`)
						table.insert(body, "\t\t\t\tout[i] = vector.create(_x, _y, _z)")
						table.insert(body, "\t\t\t\tpos += 12")
						table.insert(body, "\t\t\tend")
						table.insert(body, "\t\telse")
						table.insert(body, "\t\t\tfor i = 1, n do")
						table.insert(body, "\t\t\t\tlocal _x, _y, _z = buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)")
						table.insert(body, `\t\t\t\tif (_x - _x) + (_y - _y) + (_z - _z) ~= 0 then return _sfail(ctx, "Ion: non-finite vec3") end`)
						table.insert(body, "\t\t\t\tout[i] = makeVec3(_x, _y, _z)")
						table.insert(body, "\t\t\t\tpos += 12")
						table.insert(body, "\t\t\tend")
						table.insert(body, "\t\tend")
					else
						table.insert(body, "\t\tif HAS_VEC3_OPS and NATIVE_VEC3 then")
						table.insert(body, "\t\t\tfor i = 1, n do out[i] = buffer.readvectorf32x3(b, pos); pos += 12 end")
						table.insert(body, "\t\telseif NATIVE_VEC3 then")
						table.insert(body, "\t\t\tfor i = 1, n do out[i] = vector.create(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)); pos += 12 end")
						table.insert(body, "\t\telse")
						table.insert(body, "\t\t\tfor i = 1, n do out[i] = makeVec3(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)); pos += 12 end")
						table.insert(body, "\t\tend")
					end
					table.insert(body, "\t\treturn out, pos")
					table.insert(body, "\tend,")
				end
			elseif canInlineFixed(elem) then
				local sz = elem.fixedSize
				for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
					table.insert(body, `\t{pair[1]} = function(w, v)`)
					if pair[2] then
						table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected array", 0) end`)
					end
					table.insert(body, "\t\tlocal n = #v")
					if pair[2] then
						table.insert(body, `\t\tif n > {maxN} then error("Ion: array too long", 0) end`)
					end
					emitWritePrefixAndEnsure(body, "\t\t", pref, "w", "n", `n * {sz}`, "b", "p")
					table.insert(body, "\t\tfor i = 1, n do")
					emitFixedWrite(body, "\t\t\t", elem, "b", "p", "v[i]", pair[2])
					table.insert(body, `\t\t\tp += {sz}`)
					table.insert(body, "\t\tend")
					table.insert(body, "\t\tw.pos = p")
					table.insert(body, "\tend,")
				end
				for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
					local args = if pair[2] then "b, pos, ctx" else "b, pos"
					table.insert(body, `\t{pair[1]} = function({args})`)
					emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then sfailFn else nil)
					if pair[2] then
						table.insert(body, `\t\tif n > ctx.itemsLeft or pos + n * {sz} > ctx.len then return _sfail(ctx, "buffer truncated") end`)
						table.insert(body, "\t\tctx.itemsLeft -= n")
					end
					table.insert(body, "\t\tlocal out = table.create(n)")
					table.insert(body, "\t\tfor i = 1, n do")
					emitFixedReadAssign(body, "\t\t\t", elem, "out[i]", "b", "pos", pair[2], if pair[2] then sfailFn else nil)
					table.insert(body, `\t\t\tpos += {sz}`)
					table.insert(body, "\t\tend")
					table.insert(body, "\t\treturn out, pos")
					table.insert(body, "\tend,")
				end
			elseif elem.kind == "str" then
				local sPref = elem.prefix
				local sPrefBytes = if sPref == "u8" then 1 elseif sPref == "u16" then 2 else 8
				for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
					table.insert(body, `\t{pair[1]} = function(w, v)`)
					if pair[2] then
						table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected array", 0) end`)
					end
					table.insert(body, "\t\tlocal n = #v")
					if pair[2] then
						table.insert(body, `\t\tif n > {maxN} then error("Ion: array too long", 0) end`)
					end
					emitWritePrefix(body, "\t\t", pref, "w", "n")
					table.insert(body, "\t\tlocal _b, _cap, _p = w.buf, w.cap, w.pos")
					table.insert(body, "\t\tfor i = 1, n do")
					table.insert(body, "\t\t\tlocal _s = v[i]")
					if pair[2] then
						table.insert(body, `\t\t\tif type(_s) ~= "string" then error("Ion: expected string", 0) end`)
					end
					table.insert(body, "\t\t\tlocal _sn = #_s")
					if pair[2] then
						table.insert(body, `\t\t\tif _sn > {elem.maxCount} then error("Ion: string too long", 0) end`)
					end
					table.insert(body, `\t\t\tlocal _need = _sn + {sPrefBytes}`)
					table.insert(body, "\t\t\tif _p + _need > _cap then w.pos = _p; _b = ensure(w, _need); _cap = w.cap end")
					if sPref == "u8" then
						table.insert(body, "\t\t\tbuffer.writeu8(_b, _p, _sn); _p += 1")
					elseif sPref == "u16" then
						table.insert(body, "\t\t\tbuffer.writeu16(_b, _p, _sn); _p += 2")
					else
						table.insert(body, "\t\t\t_p = writeVarUint(_b, _p, _sn)")
					end
					table.insert(body, "\t\t\tif _sn > 0 then buffer.writestring(_b, _p, _s, _sn); _p += _sn end")
					table.insert(body, "\t\tend")
					table.insert(body, "\t\tw.pos = _p")
					table.insert(body, "\tend,")
				end
				for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
					local args = if pair[2] then "b, pos, ctx" else "b, pos"
					local sMinB = if sPref == "u16" then 2 else 1
					table.insert(body, `\t{pair[1]} = function({args})`)
					emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then sfailFn else nil)
					if pair[2] then
						table.insert(body, `\t\tif n > ctx.itemsLeft or pos + n * {sMinB} > ctx.len then return _sfail(ctx, "buffer truncated") end`)
						table.insert(body, "\t\tctx.itemsLeft -= n")
					end
					table.insert(body, "\t\tlocal out = table.create(n)")
					table.insert(body, "\t\tfor i = 1, n do")
					emitStrRead(body, "\t\t\t", elem, "out[i]", "b", "pos", pair[2], if pair[2] then sfailFn else nil)
					table.insert(body, "\t\tend")
					table.insert(body, "\t\treturn out, pos")
					table.insert(body, "\tend,")
				end
			elseif elem.kind == "struct" then
				local plan = elem._plan
				local tplVar: string? = if countNonOptFields(plan) > 24 then makeTemplateVar(ectx, plan) else nil
				local flatElem = isFlatStruct(plan)
				local fixedSz: number? = plan.fixedSize
				if fixedSz ~= nil then
					-- ULTRA-FAST INLINED FIXED-STRUCT ARRAY LOOP (fused prefix ensure + zero per-element bounds checks!)
					for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
						table.insert(body, `\t{pair[1]} = function(w, v)`)
						if pair[2] then
							table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected array", 0) end`)
						end
						table.insert(body, "\t\tlocal n = #v")
						if pair[2] then
							table.insert(body, `\t\tif n > {maxN} then error("Ion: array too long", 0) end`)
						end
						emitWritePrefixAndEnsure(body, "\t\t", pref, "w", "n", `n * {fixedSz}`, "_b", "_p")
						table.insert(body, "\t\tfor i = 1, n do")
						table.insert(body, "\t\t\tlocal _e = v[i]")
						if pair[2] then
							table.insert(body, `\t\t\tif type(_e) ~= "table" then error("Ion: expected struct", 0) end`)
						end
						if plan.headerBytes > 0 then
							table.insert(body, "\t\t\tlocal _hdr = 0")
							for _, s in plan.bitFields do
								local fv = prop("_e", s.key)
								if s.kind == "bit" and s.codec.kind == "bool" then
									if pair[2] then
										table.insert(body, `\t\t\tdo local _bv = {fv}; if type(_bv) ~= "boolean" then error("Ion: expected bool", 0) end; if _bv then _hdr += {s.bitMask} end end`)
									else
										table.insert(body, `\t\t\tif {fv} then _hdr += {s.bitMask} end`)
									end
								elseif s.kind == "bit" and s.codec.kind == "enum" then
									local eMap = getEnumVars(ectx, s.codec)
									table.insert(body, `\t\t\tdo local _ei = {eMap}[{fv}]; if _ei == nil then error("Ion: invalid enum", 0) end; _hdr += bit32.lshift(_ei, {s.bitPos}) end`)
								elseif s.kind == "bit" and s.codec.kind == "bits" then
									local maxV = bit32.lshift(1, s.bitWidth) - 1
									if pair[2] then
										table.insert(body, `\t\t\tdo local _bi = {fv}; if type(_bi) ~= "number" or _bi < 0 or _bi > {maxV} or _bi ~= math.floor(_bi) then error("Ion: invalid bits", 0) end; _hdr += bit32.lshift(_bi, {s.bitPos}) end`)
									else
										table.insert(body, `\t\t\t_hdr += bit32.lshift({fv}, {s.bitPos})`)
									end
								elseif s.kind == "opt_bool" then
									if pair[2] then
										table.insert(body, `\t\t\tdo local _ob = {fv}; if _ob ~= nil then if type(_ob) ~= "boolean" then error("Ion: expected optional bool", 0) end; _hdr += {s.bitMask} + (if _ob then {s.bitMask * 2} else 0) end end`)
									else
										table.insert(body, `\t\t\tdo local _ob = {fv}; if _ob ~= nil then _hdr += {s.bitMask} + (if _ob then {s.bitMask * 2} else 0) end end`)
									end
								end
							end
							emitHdrWrite(body, "\t\t\t", "_b", "_p", plan.headerBytes, "_hdr")
						end
						for _, s in plan.fixedFields do
							if canInlineFixed(s.codec) then
								emitFixedWrite(body, "\t\t\t", s.codec, "_b", off("_p", s.byteOffset), prop("_e", s.key), pair[2])
							else
								local ref = ectx.refVars[s.codec.signature]
								local fn = if pair[2] then "writeCheckedAt" else "writeAt"
								table.insert(body, `\t\t\t{ref}.{fn}(_b, {off("_p", s.byteOffset)}, {prop("_e", s.key)})`)
							end
						end
						table.insert(body, `\t\t\t_p += {fixedSz}`)
						table.insert(body, "\t\tend")
						table.insert(body, "\t\tw.pos = _p")
						table.insert(body, "\tend,")
					end
					for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
						local args = if pair[2] then "b, pos, ctx" else "b, pos"
						table.insert(body, `\t{pair[1]} = function({args})`)
						if pair[2] then
							if flatElem then
								table.insert(body, '\t\tif ctx.depth + 2 > ctx.maxDepth then return _sfail(ctx, "nesting depth exceeded") end')
							else
								table.insert(body, '\t\tctx.depth += 1; if ctx.depth > ctx.maxDepth then ctx.depth -= 1; return _sfail(ctx, "nesting depth exceeded") end')
							end
						end
						emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then (if flatElem then sfailFn else sfailPopFn) else nil)
						if pair[2] then
							if flatElem then
								table.insert(body, `\t\tif n > ctx.itemsLeft or pos + n * {fixedSz} > ctx.len then return _sfail(ctx, "buffer truncated") end`)
							else
								table.insert(body, `\t\tif n > ctx.itemsLeft or pos + n * {fixedSz} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
							end
							table.insert(body, "\t\tctx.itemsLeft -= n")
						end
						table.insert(body, "\t\tlocal out = table.create(n)")
						table.insert(body, "\t\tfor i = 1, n do")
						emitStructReadBody(ectx, body, "\t\t\t", plan, tplVar, "b", "pos", "_r", pair[2], true, flatElem, false, pair[2] and not flatElem)
						table.insert(body, "\t\t\tout[i] = _r")
						table.insert(body, `\t\t\tpos += {fixedSz}`)
						table.insert(body, "\t\tend")
						if pair[2] and not flatElem then
							table.insert(body, "\t\tctx.depth -= 1")
						end
						table.insert(body, "\t\treturn out, pos")
						table.insert(body, "\tend,")
					end
					table.insert(body, "\treadEach = function(b, pos, fn, ctx)")
					table.insert(body, `\t\tif ctx ~= nil then local out, np = {refVar}.readSafe(b, pos, ctx); if np < 0 or out == nil then return -1, -1 end; if ctx.exact and np ~= ctx.len then local _msg = "trailing bytes: read " .. np .. " of " .. ctx.len; if ctx.noThrow then ctx.err = _msg; return -1, -1 end; error(_msg, 0) end; for i = 1, #out do fn(i, out[i]) end; return #out, np end`)
					emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", false, maxN)
					table.insert(body, "\t\tif n == 0 then return 0, pos end")
					table.insert(body, `\t\tlocal _r = {if tplVar ~= nil then `table.clone({tplVar})` else makeStructSkeleton(plan)}`)
					table.insert(body, "\t\tfor i = 1, n do")
					emitStructReadInto(ectx, body, "\t\t\t", plan, "b", "pos", "_r", true)
					table.insert(body, `\t\t\tpos += {fixedSz}`)
					table.insert(body, "\t\t\tfn(i, _r)")
					table.insert(body, "\t\tend")
					table.insert(body, "\t\treturn n, pos")
					table.insert(body, "\tend,")
				else
					-- Variable-width struct array with inlined struct body
					local minStructBytes = minBytesForCodec(elem)
					local maxStructBytes = maxBytesForStruct(plan)
					for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
						table.insert(body, `\t{pair[1]} = function(w, v)`)
						if pair[2] then
							table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected array", 0) end`)
						end
						table.insert(body, "\t\tlocal n = #v")
						if pair[2] then
							table.insert(body, `\t\tif n > {maxN} then error("Ion: array too long", 0) end`)
						end
						if maxStructBytes ~= nil then
							emitWritePrefixAndEnsure(body, "\t\t", pref, "w", "n", `n * {maxStructBytes}`, "_ab", "_ap")
							table.insert(body, "\t\tfor i = 1, n do")
							table.insert(body, "\t\t\tlocal _e = v[i]")
							emitStructWriteBody(ectx, body, "\t\t\t", plan, "w", "_e", pair[2], "_ab", "_ap")
							table.insert(body, "\t\tend")
							table.insert(body, "\t\tw.pos = _ap")
						else
							emitWritePrefix(body, "\t\t", pref, "w", "n")
							table.insert(body, "\t\tfor i = 1, n do")
							table.insert(body, "\t\t\tlocal _e = v[i]")
							emitStructWriteBody(ectx, body, "\t\t\t", plan, "w", "_e", pair[2])
							table.insert(body, "\t\tend")
						end
						table.insert(body, "\tend,")
					end
					for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
						local args = if pair[2] then "b, pos, ctx" else "b, pos"
						table.insert(body, `\t{pair[1]} = function({args})`)
						if pair[2] then
							if flatElem then
								table.insert(body, '\t\tif ctx.depth + 2 > ctx.maxDepth then return _sfail(ctx, "nesting depth exceeded") end')
							else
								table.insert(body, '\t\tctx.depth += 1; if ctx.depth > ctx.maxDepth then ctx.depth -= 1; return _sfail(ctx, "nesting depth exceeded") end')
							end
						end
						emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then (if flatElem then sfailFn else sfailPopFn) else nil)
						if pair[2] then
							if flatElem then
								table.insert(body, `\t\tif n > ctx.itemsLeft or pos + n * {minStructBytes} > ctx.len then return _sfail(ctx, "buffer truncated") end`)
							else
								table.insert(body, `\t\tif n > ctx.itemsLeft or pos + n * {minStructBytes} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
							end
							table.insert(body, "\t\tctx.itemsLeft -= n")
						end
						table.insert(body, "\t\tlocal out = table.create(n)")
						table.insert(body, "\t\tfor i = 1, n do")
						emitStructReadBody(ectx, body, "\t\t\t", plan, tplVar, "b", "pos", "_r", pair[2], false, flatElem, false, pair[2] and not flatElem)
						table.insert(body, "\t\t\tout[i] = _r")
						table.insert(body, "\t\tend")
						if pair[2] and not flatElem then
							table.insert(body, "\t\tctx.depth -= 1")
						end
						table.insert(body, "\t\treturn out, pos")
						table.insert(body, "\tend,")
					end
					table.insert(body, "\treadEach = function(b, pos, fn, ctx)")
					table.insert(body, `\t\tif ctx ~= nil then local out, np = {refVar}.readSafe(b, pos, ctx); if np < 0 or out == nil then return -1, -1 end; if ctx.exact and np ~= ctx.len then local _msg = "trailing bytes: read " .. np .. " of " .. ctx.len; if ctx.noThrow then ctx.err = _msg; return -1, -1 end; error(_msg, 0) end; for i = 1, #out do fn(i, out[i]) end; return #out, np end`)
					emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", false, maxN)
					table.insert(body, "\t\tif n == 0 then return 0, pos end")
					table.insert(body, `\t\tlocal _r = {if tplVar ~= nil then `table.clone({tplVar})` else makeStructSkeleton(plan)}`)
					table.insert(body, "\t\tfor i = 1, n do")
					emitStructReadInto(ectx, body, "\t\t\t", plan, "b", "pos", "_r", false)
					table.insert(body, "\t\t\tfn(i, _r)")
					table.insert(body, "\t\tend")
					table.insert(body, "\t\treturn n, pos")
					table.insert(body, "\tend,")
				end
			else
				-- General compilable element array (e.g. array(map), array(tagged), array(array))
				local eRef = ectx.refVars[elem.signature]
				local minElemBits = math.max(elem.minBits or 0, minBytesForCodec(elem) * 8)
				if minElemBits <= 0 then
					minElemBits = 8
				end
				for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
					local wfn = if pair[2] then "writeChecked" else "write"
					table.insert(body, `\t{pair[1]} = function(w, v)`)
					if pair[2] then
						table.insert(body, `\t\tif type(v) ~= "table" then error("Ion: expected array", 0) end`)
					end
					table.insert(body, "\t\tlocal n = #v")
					if pair[2] then
						table.insert(body, `\t\tif n > {maxN} then error("Ion: array too long", 0) end`)
					end
					emitWritePrefix(body, "\t\t", pref, "w", "n")
					table.insert(body, `\t\tfor i = 1, n do {eRef}.{wfn}(w, v[i]) end`)
					table.insert(body, "\tend,")
				end
				for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
					local args = if pair[2] then "b, pos, ctx" else "b, pos"
					table.insert(body, `\t{pair[1]} = function({args})`)
					if pair[2] then
						table.insert(body, '\t\tctx.depth += 1; if ctx.depth > ctx.maxDepth then ctx.depth -= 1; return _sfail(ctx, "nesting depth exceeded") end')
					end
					emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then sfailPopFn else nil)
					if pair[2] then
						table.insert(body, `\t\tif n > ctx.itemsLeft or n * {minElemBits} > (ctx.len - pos) * 8 then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
						table.insert(body, "\t\tctx.itemsLeft -= n")
					end
					table.insert(body, "\t\tlocal out = table.create(n)")
					table.insert(body, "\t\tfor i = 1, n do")
					local eReadFn = readMethodFor(elem, pair[2])
					if pair[2] then
						table.insert(body, `\t\t\tout[i], pos = {eRef}.{eReadFn}(b, pos, ctx); if pos < 0 then ctx.depth -= 1; return nil, -1 end`)
					else
						table.insert(body, `\t\t\tout[i], pos = {eRef}.{eReadFn}(b, pos)`)
					end
					table.insert(body, "\t\tend")
					if pair[2] then
						table.insert(body, "\t\tctx.depth -= 1")
					end
					table.insert(body, "\t\treturn out, pos")
					table.insert(body, "\tend,")
				end
			end
		elseif c.kind == "opt" then
			local iRef = ectx.refVars[c.inner.signature]
			for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
				local wfn = if pair[2] then "writeChecked" else "write"
				table.insert(body, `\t{pair[1]} = function(w, v)`)
				table.insert(body, "\t\tlocal b = ensure(w, 1)")
				table.insert(body, "\t\tif v == nil then buffer.writeu8(b, w.pos, 0); w.pos += 1; return end")
				table.insert(body, `\t\tbuffer.writeu8(b, w.pos, 1); w.pos += 1; {iRef}.{wfn}(w, v)`)
				table.insert(body, "\tend,")
			end
			table.insert(body, `\tread = function(b, pos) if buffer.readu8(b, pos) == 0 then return nil, pos + 1 end; return {iRef}.{readMethodFor(c.inner, false)}(b, pos + 1) end,`)
			table.insert(body, `\treadSafe = function(b, pos, ctx) if pos + 1 > ctx.len then return _sfail(ctx, "buffer truncated") end; local t = buffer.readu8(b, pos); if t == 0 then return nil, pos + 1 elseif t ~= 1 then return _sfail(ctx, "Ion.opt: invalid presence tag") end; return {iRef}.{readMethodFor(c.inner, true)}(b, pos + 1, ctx) end,`)
		elseif c.kind == "map" then
			local kc = c.keyCodec
			local vc = c.valCodec
			local kRef = ectx.refVars[kc.signature]
			local vRef = ectx.refVars[vc.signature]
			local pref = c.prefix
			local maxN = c.maxCount
			local minPairBits = math.max(kc.minBits or 0, minBytesForCodec(kc) * 8) + math.max(vc.minBits or 0, minBytesForCodec(vc) * 8)
			local singlePassPref = pref == "u8" or pref == "u16"
			local prefSz = if pref == "u8" then 1 else 2
			for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
				local wfn = if pair[2] then "writeChecked" else "write"
				table.insert(body, `\t{pair[1]} = function(w, tbl)`)
				if pair[2] then
					table.insert(body, `\t\tif type(tbl) ~= "table" then error("Ion.map: expected table", 0) end`)
				end
				if singlePassPref then
					table.insert(body, "\t\tlocal _cp = w.pos")
					table.insert(body, `\t\tif _cp + {prefSz} > w.cap then ensure(w, {prefSz}) end`)
					table.insert(body, `\t\tw.pos = _cp + {prefSz}`)
					table.insert(body, "\t\tlocal n = 0")
					table.insert(body, "\t\tfor k, v in tbl do")
					table.insert(body, "\t\t\tn += 1")
					if pair[2] then
						table.insert(body, `\t\t\tif n > {maxN} then error("Ion.map: too many entries", 0) end`)
					end
				else
					table.insert(body, "\t\tlocal n = 0; for _ in tbl do n += 1 end")
					if pair[2] then
						table.insert(body, `\t\tif n > {maxN} then error("Ion.map: too many entries", 0) end`)
					end
					emitWritePrefix(body, "\t\t", pref, "w", "n")
					table.insert(body, "\t\tfor k, v in tbl do")
				end
				if kc.kind == "str" then
					emitStrWrite(body, "\t\t\t", kc, "w", "k", pair[2])
				elseif canInlineFixed(kc) then
					local ksz = kc.fixedSize
					table.insert(body, `\t\t\tdo local _kp = w.pos; local _kb = if _kp + {ksz} <= w.cap then w.buf else ensure(w, {ksz})`)
					emitFixedWrite(body, "\t\t\t\t", kc, "_kb", "_kp", "k", pair[2])
					table.insert(body, `\t\t\t\tw.pos = _kp + {ksz} end`)
				else
					table.insert(body, `\t\t\t{kRef}.{wfn}(w, k)`)
				end
				if vc.kind == "str" then
					emitStrWrite(body, "\t\t\t", vc, "w", "v", pair[2])
				elseif canInlineFixed(vc) then
					local vsz = vc.fixedSize
					table.insert(body, `\t\t\tdo local _vp = w.pos; local _vb = if _vp + {vsz} <= w.cap then w.buf else ensure(w, {vsz})`)
					emitFixedWrite(body, "\t\t\t\t", vc, "_vb", "_vp", "v", pair[2])
					table.insert(body, `\t\t\t\tw.pos = _vp + {vsz} end`)
				else
					table.insert(body, `\t\t\t{vRef}.{wfn}(w, v)`)
				end
				table.insert(body, "\t\tend")
				if singlePassPref then
					if pref == "u8" then
						table.insert(body, "\t\tbuffer.writeu8(w.buf, _cp, n)")
					else
						table.insert(body, "\t\tbuffer.writeu16(w.buf, _cp, n)")
					end
				end
				table.insert(body, "\tend,")
			end
			for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
				local args = if pair[2] then "b, pos, ctx" else "b, pos"
				table.insert(body, `\t{pair[1]} = function({args})`)
				if pair[2] then
					table.insert(body, '\t\tctx.depth += 1; if ctx.depth > ctx.maxDepth then ctx.depth -= 1; return _sfail(ctx, "nesting depth exceeded") end')
				end
				emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", pair[2], maxN, if pair[2] then sfailPopFn else nil)
				if pair[2] then
					table.insert(body, `\t\tif n > ctx.itemsLeft or n * {minPairBits} > (ctx.len - pos) * 8 then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
					table.insert(body, "\t\tctx.itemsLeft -= n")
				end
				table.insert(body, "\t\tlocal out = {}")
				table.insert(body, "\t\tfor _ = 1, n do")
				table.insert(body, "\t\t\tlocal k, v")
				if kc.kind == "str" then
					emitStrRead(body, "\t\t\t", kc, "k", "b", "pos", pair[2], if pair[2] then sfailPopFn else nil)
				elseif canInlineFixed(kc) then
					local ksz = kc.fixedSize
					if pair[2] then
						table.insert(body, `\t\t\tif pos + {ksz} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
					end
					emitFixedReadAssign(body, "\t\t\t", kc, "k", "b", "pos", pair[2], if pair[2] then sfailPopFn else nil)
					table.insert(body, `\t\t\tpos += {ksz}`)
				else
					local kReadFn = readMethodFor(kc, pair[2])
					if pair[2] then
						table.insert(body, `\t\t\tk, pos = {kRef}.{kReadFn}(b, pos, ctx); if pos < 0 then ctx.depth -= 1; return nil, -1 end`)
					else
						table.insert(body, `\t\t\tk, pos = {kRef}.{kReadFn}(b, pos)`)
					end
				end
				if pair[2] and kc.kind ~= "str" then
					table.insert(body, `\t\t\tif k == nil or k ~= k then ctx.depth -= 1; return _sfail(ctx, "Ion.map: invalid key") end`)
				end
				if vc.kind == "str" then
					emitStrRead(body, "\t\t\t", vc, "v", "b", "pos", pair[2], if pair[2] then sfailPopFn else nil)
				elseif canInlineFixed(vc) then
					local vsz = vc.fixedSize
					if pair[2] then
						table.insert(body, `\t\t\tif pos + {vsz} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
					end
					emitFixedReadAssign(body, "\t\t\t", vc, "v", "b", "pos", pair[2], if pair[2] then sfailPopFn else nil)
					table.insert(body, `\t\t\tpos += {vsz}`)
				else
					local vReadFn = readMethodFor(vc, pair[2])
					if pair[2] then
						table.insert(body, `\t\t\tv, pos = {vRef}.{vReadFn}(b, pos, ctx); if pos < 0 then ctx.depth -= 1; return nil, -1 end`)
					else
						table.insert(body, `\t\t\tv, pos = {vRef}.{vReadFn}(b, pos)`)
					end
				end
				table.insert(body, "\t\t\tout[k] = v")
				table.insert(body, "\t\tend")
				if pair[2] then
					table.insert(body, "\t\tctx.depth -= 1")
				end
				table.insert(body, "\t\treturn out, pos")
				table.insert(body, "\tend,")
			end
		elseif c.kind == "tagged" then
			local tagKey = c.tagKey
			local tagProp = prop("v", tagKey)
			local valTagProp = prop("val", tagKey)
			local tags: { string } = c.idxToTag
			local vCodecs: { any } = c.idxToCodec
			for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
				local wfn = if pair[2] then "writeChecked" else "write"
				local wAtFn = if pair[2] then "writeCheckedAt" else "writeAt"
				local checked = pair[2] == true
				table.insert(body, `\t{pair[1]} = function(w, v)`)
				if checked then
					table.insert(body, `\t\tif type(v) ~= "table" then error("Ion.tagged: expected table", 0) end`)
				end
				table.insert(body, `\t\tlocal _tag = {tagProp}`)
				table.insert(body, "\t\tlocal _p = w.pos")
				for i, tName in tags do
					local kw = if i == 1 then "if" else "elseif"
					local vc = vCodecs[i]
					local vRef = ectx.refVars[vc.signature]
					local vsz = vc.fixedSize
					if canInlineFlatFixedStruct(vc) then
						local total = 1 + (vsz :: number)
						table.insert(body, `\t\t{kw} _tag == {string.format("%q", tName)} then`)
						table.insert(body, `\t\t\tlocal _b = if _p + {total} <= w.cap then w.buf else ensure(w, {total})`)
						table.insert(body, `\t\t\tbuffer.writeu8(_b, _p, {i - 1})`)
						emitFlatFixedStructWrite(body, "\t\t\t", vc, "_b", "_p + 1", "v", checked)
						table.insert(body, `\t\t\tw.pos = _p + {total}`)
					elseif vc.kind == "struct" and vc._plan ~= nil and countNonOptFields(vc._plan) <= 23 then
						table.insert(body, `\t\t{kw} _tag == {string.format("%q", tName)} then`)
						table.insert(body, `\t\t\tlocal _tb = if _p + 1 <= w.cap then w.buf else ensure(w, 1)`)
						table.insert(body, `\t\t\tbuffer.writeu8(_tb, _p, {i - 1}); w.pos = _p + 1`)
						emitStructWriteBody(ectx, body, "\t\t\t", vc._plan, "w", "v", checked)
					elseif vsz ~= nil then
						local total = 1 + vsz
						table.insert(body, `\t\t{kw} _tag == {string.format("%q", tName)} then local _b = if _p + {total} <= w.cap then w.buf else ensure(w, {total}); buffer.writeu8(_b, _p, {i - 1}); {vRef}.{wAtFn}(_b, _p + 1, v); w.pos = _p + {total}`)
					else
						table.insert(body, `\t\t{kw} _tag == {string.format("%q", tName)} then local _b = if _p + 1 <= w.cap then w.buf else ensure(w, 1); buffer.writeu8(_b, _p, {i - 1}); w.pos = _p + 1; {vRef}.{wfn}(w, v)`)
					end
				end
				table.insert(body, `\t\telse error("Ion.tagged: unknown variant", 0) end`)
				table.insert(body, "\tend,")
			end
			for _, pair in { { "read", false }, { "readSafe", true } } :: { { any } } do
				local safe = pair[2] == true
				local args = if safe then "b, pos, ctx" else "b, pos"
				table.insert(body, `\t{pair[1]} = function({args})`)
				if safe then
					table.insert(body, '\t\tctx.depth += 1; if ctx.depth > ctx.maxDepth then ctx.depth -= 1; return _sfail(ctx, "nesting depth exceeded") end')
					table.insert(body, '\t\tif pos + 1 > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end')
				end
				table.insert(body, "\t\tlocal _idx = buffer.readu8(b, pos); local val, np")
				for i, tName in tags do
					local kw = if i == 1 then "if" else "elseif"
					local vc = vCodecs[i]
					local vRef = ectx.refVars[vc.signature]
					local vsz = vc.fixedSize
					local tNameLit = string.format("%q", tName)
					if vc.kind == "struct" and vc._plan ~= nil and countNonOptFields(vc._plan) <= 23 then
						table.insert(body, `\t\t{kw} _idx == {i - 1} then`)
						table.insert(body, "\t\t\tnp = pos + 1")
						emitStructReadBody(ectx, body, "\t\t\t", vc._plan, nil, "b", "np", "_tv", safe, false, false, false, safe, tagKey, tNameLit)
						table.insert(body, "\t\t\tval = _tv")
					elseif vsz ~= nil then
						local total = 1 + vsz
						if safe then
							table.insert(body, `\t\t{kw} _idx == {i - 1} then if pos + {total} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end; val = {vRef}.readSafeAt(b, pos + 1, ctx); if val == nil then ctx.depth -= 1; return nil, -1 end; np = pos + {total}; {valTagProp} = {tNameLit}`)
						else
							table.insert(body, `\t\t{kw} _idx == {i - 1} then val = {vRef}.readAt(b, pos + 1); np = pos + {total}; {valTagProp} = {tNameLit}`)
						end
					else
						local vReadFn = readMethodFor(vc, safe)
						if safe then
							table.insert(body, `\t\t{kw} _idx == {i - 1} then val, np = {vRef}.{vReadFn}(b, pos + 1, ctx); if np < 0 then ctx.depth -= 1; return nil, -1 end; {valTagProp} = {tNameLit}`)
						else
							table.insert(body, `\t\t{kw} _idx == {i - 1} then val, np = {vRef}.{vReadFn}(b, pos + 1); {valTagProp} = {tNameLit}`)
						end
					end
				end
				if safe then
					table.insert(body, `\t\telse ctx.depth -= 1; return _sfail(ctx, "Ion.tagged: discriminant out of range") end`)
					table.insert(body, "\t\tctx.depth -= 1")
				else
					table.insert(body, `\t\telse error("Ion.tagged: discriminant out of range", 0) end`)
				end
				table.insert(body, "\t\treturn val, np")
				table.insert(body, "\tend,")
			end
		elseif c.kind == "soa" then
			SoADeltaGen.emitSoA(ectx, body, c, sdHelpers)
		elseif c.kind == "delta" then
			SoADeltaGen.emitDelta(ectx, body, c, sdHelpers)
		end

		table.insert(body, "}")
		table.insert(body, `compiled[{sigLit}] = {refVar}; _codecs[{sigLit}] = {refVar}`)
		table.insert(entries, table.concat(body, "\n"))
	end

	for _, name in names do
		local entry = schemaTable[name]
		if type(entry) == "table" and entry._kind == "event" then
			for _, c in entry.codecs do
				compileOne(c)
			end
		elseif type(entry) == "table" and entry._kind == "rpc" then
			compileOne(entry.req)
			compileOne(entry.res)
		else
			compileOne(entry)
		end
	end

	local preamble = [[
--!optimize 2
--!native
-- Auto-generated by Ion v0.2 AOT compiler. Wire-identical to Ion v0.2 runtime.

local HAS_VEC3_OPS = (buffer :: any).readvectorf32x3 ~= nil and (buffer :: any).writevectorf32x3 ~= nil
local NATIVE_VEC3 = (Vector3 :: any) == nil or type((Vector3 :: any).zero) == "vector"
local makeVec3 = if (Vector3 :: any) ~= nil then (Vector3 :: any).new else vector.create

local function ensure(w, need)
	local target = w.pos + need
	if target <= w.cap then
		return w.buf
	end
	local nextCap = if w.cap < 64 then 64 else w.cap
	while nextCap < target do
		nextCap *= 2
	end
	local nb = buffer.create(nextCap)
	if w.pos > 0 then
		buffer.copy(nb, 0, w.buf, 0, w.pos)
	end
	w.buf = nb
	w.cap = nextCap
	local lcap = w.limitCap
	if lcap ~= nil then
		w.fastCap = if nextCap < lcap then nextCap else lcap
	end
	return nb
end

local function writeVarUint(b, pos, v)
	if v < 128 then
		buffer.writeu8(b, pos, v)
		return pos + 1
	elseif v < 16384 then
		buffer.writeu8(b, pos, bit32.bor(bit32.band(v, 0x7F), 0x80))
		buffer.writeu8(b, pos + 1, bit32.rshift(v, 7))
		return pos + 2
	end
	while v >= 128 do
		local lo = v % 128
		buffer.writeu8(b, pos, lo + 128)
		v = (v - lo) / 128
		pos += 1
	end
	buffer.writeu8(b, pos, v)
	return pos + 1
end

local function readVarUint(b, pos)
	local b0 = buffer.readu8(b, pos)
	if b0 < 128 then return b0, pos + 1 end
	local b1 = buffer.readu8(b, pos + 1)
	if b1 < 128 then return (b0 - 128) + b1 * 128, pos + 2 end
	local val, mult, p = (b0 - 128) + (b1 - 128) * 128, 16384, pos + 2
	while true do
		local byte = buffer.readu8(b, p)
		p += 1
		if byte < 128 then return val + byte * mult, p end
		val += (byte - 128) * mult
		mult *= 128
	end
end

local function _sfail(ctx, msg)
	if ctx.noThrow then ctx.err = msg; return nil, -1 end
	error(msg, 0)
end

local function _sfailAt(ctx, msg)
	if ctx.noThrow then ctx.err = msg; return nil end
	error(msg, 0)
end

local function readVarUintSafeS(b, pos, len)
	if pos >= len then return 0, -1 end
	local b0 = buffer.readu8(b, pos)
	if b0 < 128 then return b0, pos + 1 end
	if pos + 1 >= len then return 0, -1 end
	local b1 = buffer.readu8(b, pos + 1)
	if b1 < 128 then
		if b1 == 0 then return 0, -1 end
		return (b0 - 128) + b1 * 128, pos + 2
	end
	local val, mult, p, cnt = (b0 - 128) + (b1 - 128) * 128, 16384, pos + 2, 2
	while true do
		if p >= len then return 0, -1 end
		local byte = buffer.readu8(b, p)
		p += 1
		cnt += 1
		if byte < 128 then
			if byte == 0 then return 0, -1 end
			if cnt == 8 and byte > 15 then return 0, -1 end
			return val + byte * mult, p
		end
		if cnt >= 8 then return 0, -1 end
		val += (byte - 128) * mult
		mult *= 128
	end
end

local function readVarUintSafe(b, pos, len)
	if pos >= len then error("truncated varint", 0) end
	local b0 = buffer.readu8(b, pos)
	if b0 < 128 then return b0, pos + 1 end
	if pos + 1 >= len then error("truncated varint", 0) end
	local b1 = buffer.readu8(b, pos + 1)
	if b1 < 128 then
		if b1 == 0 then error("non-canonical varint", 0) end
		return (b0 - 128) + b1 * 128, pos + 2
	end
	local val, mult, p, cnt = (b0 - 128) + (b1 - 128) * 128, 16384, pos + 2, 2
	while true do
		if p >= len then error("truncated varint", 0) end
		local byte = buffer.readu8(b, p)
		p += 1
		cnt += 1
		if byte < 128 then
			if byte == 0 then error("non-canonical varint", 0) end
			if cnt == 8 and byte > 15 then error("varint overflow", 0) end
			return val + byte * mult, p
		end
		if cnt >= 8 then error("varint too long", 0) end
		val += (byte - 128) * mult
		mult *= 128
	end
end

local function zigzagEncode(v)
	return if v >= 0 then v * 2 else (-v) * 2 - 1
end

local function zigzagDecode(u)
	return if u % 2 == 0 then u / 2 else -((u + 1) / 2)
end

local function valuesEqual(a, b, eps)
	if a == b then return true end
	local ta, tb = type(a), type(b)
	if ta ~= tb then return false end
	if ta == "number" then
		if a ~= a and b ~= b then return true end
		return eps > 0 and math.abs(a - b) <= eps
	end
	if ta == "vector" then
		if eps <= 0 then return false end
		return math.abs(a.x - b.x) <= eps and math.abs(a.y - b.y) <= eps and math.abs(a.z - b.z) <= eps
	end
	if ta == "buffer" then
		local la = buffer.len(a)
		if la ~= buffer.len(b) then return false end
		return buffer.tostring(a) == buffer.tostring(b)
	end
	if ta == "userdata" then
		if eps <= 0 then return false end
		local tfa = typeof(a)
		if tfa ~= typeof(b) then return false end
		if tfa == "Vector3" then
			return math.abs(a.X - b.X) <= eps and math.abs(a.Y - b.Y) <= eps and math.abs(a.Z - b.Z) <= eps
		elseif tfa == "Vector2" then
			return math.abs(a.X - b.X) <= eps and math.abs(a.Y - b.Y) <= eps
		elseif tfa == "CFrame" then
			return a:FuzzyEq(b, eps)
		end
		return false
	end
	if ta == "table" then
		local ka, kb = 0, 0
		for k, av in a do
			ka += 1
			if not valuesEqual(av, b[k], eps) then return false end
		end
		for _ in b do kb += 1 end
		return ka == kb
	end
	return false
end

local F16_BSCALE = buffer.create(64 * 8)
local F16_BBIAS = buffer.create(64 * 8)
for _s = 0, 1 do
	local _sgn = if _s == 1 then -1 else 1
	local _base = _s * 32
	buffer.writef64(F16_BSCALE, _base * 8, _sgn * (2 ^ -24))
	buffer.writef64(F16_BBIAS, _base * 8, 0)
	for _e = 1, 30 do
		buffer.writef64(F16_BSCALE, (_base + _e) * 8, _sgn * (2 ^ (_e - 25)))
		buffer.writef64(F16_BBIAS, (_base + _e) * 8, 1024)
	end
	buffer.writef64(F16_BSCALE, (_base + 31) * 8, 0 / 0)
	buffer.writef64(F16_BBIAS, (_base + 31) * 8, 0)
end

local F32_SCRATCH = buffer.create(4)
local _deltaSeenPool = {}
local _deltaSeenInUse = false

local function packF16(v)
	buffer.writef32(F32_SCRATCH, 0, v)
	local bits = buffer.readu32(F32_SCRATCH, 0)
	local sign = bit32.band(bit32.rshift(bits, 16), 0x8000)
	local absBits = bit32.band(bits, 0x7FFFFFFF)
	if absBits >= 0x477FE000 then return sign + 0x7BFF end
	if absBits < 0x38800000 then
		if absBits == 0 then return sign end
		local sub = math.round(math.abs(v) * 16777216)
		return sign + (if sub >= 1024 then 0x0400 else sub)
	end
	return sign + bit32.rshift(absBits - 0x38000000 + 0x1000, 13)
end

local function unpackF16(bits)
	local se8 = bit32.rshift(bits, 10) * 8
	local sc = buffer.readf64(F16_BSCALE, se8)
	if sc == sc then return (buffer.readf64(F16_BBIAS, se8) + bit32.band(bits, 0x03FF)) * sc end
	local mant = bit32.band(bits, 0x03FF)
	return if mant == 0 then (if bits >= 32768 then -math.huge else math.huge) else 0 / 0
end

local function readF16SafeS(b, p)
	local bits = buffer.readu16(b, p)
	local se8 = bit32.rshift(bits, 10) * 8
	local sc = buffer.readf64(F16_BSCALE, se8)
	if sc ~= sc then return nil end
	return (buffer.readf64(F16_BBIAS, se8) + bit32.band(bits, 0x03FF)) * sc
end

local function readF16Safe(b, p)
	local bits = buffer.readu16(b, p)
	local se8 = bit32.rshift(bits, 10) * 8
	local sc = buffer.readf64(F16_BSCALE, se8)
	if sc ~= sc then error("Ion: non-finite f16", 0) end
	return (buffer.readf64(F16_BBIAS, se8) + bit32.band(bits, 0x03FF)) * sc
end

local function readF32Safe(b, p)
	local n = buffer.readf32(b, p)
	if n - n ~= 0 then error("Ion: non-finite f32", 0) end
	return n
end

local function readF64Safe(b, p)
	local n = buffer.readf64(b, p)
	if n - n ~= 0 then error("Ion: non-finite f64", 0) end
	return n
end

local function readBoolSafe(b, p)
	local x = buffer.readu8(b, p)
	if x > 1 then error("Ion: invalid bool", 0) end
	return x == 1
end

local function writeVec3Raw(b, p, v)
	if HAS_VEC3_OPS and NATIVE_VEC3 then
		buffer.writevectorf32x3(b, p, v)
		return
	end
	buffer.writef32(b, p, v.X)
	buffer.writef32(b, p + 4, v.Y)
	buffer.writef32(b, p + 8, v.Z)
end

local function writeVec3Checked(b, p, v)
	if type(v) == "vector" then
		local x, y, z = v.x, v.y, v.z
		if (x - x) + (y - y) + (z - z) ~= 0 then error("Ion: non-finite vec3", 0) end
		if HAS_VEC3_OPS then
			buffer.writevectorf32x3(b, p, v)
		else
			buffer.writef32(b, p, x)
			buffer.writef32(b, p + 4, y)
			buffer.writef32(b, p + 8, z)
		end
		return
	elseif not NATIVE_VEC3 and typeof(v) == "Vector3" then
		local x, y, z = v.X, v.Y, v.Z
		if (x - x) + (y - y) + (z - z) ~= 0 then error("Ion: non-finite vec3", 0) end
		buffer.writef32(b, p, x)
		buffer.writef32(b, p + 4, y)
		buffer.writef32(b, p + 8, z)
		return
	end
	error("Ion: expected Vector3", 0)
end

local function writeVec3F16Checked(b, p, v)
	if type(v) == "vector" then
		local x, y, z = v.x, v.y, v.z
		if (x - x) + (y - y) + (z - z) ~= 0 then error("Ion: non-finite vec3f16", 0) end
		buffer.writeu16(b, p, packF16(x))
		buffer.writeu16(b, p + 2, packF16(y))
		buffer.writeu16(b, p + 4, packF16(z))
		return
	elseif not NATIVE_VEC3 and typeof(v) == "Vector3" then
		local x, y, z = v.X, v.Y, v.Z
		if (x - x) + (y - y) + (z - z) ~= 0 then error("Ion: non-finite vec3f16", 0) end
		buffer.writeu16(b, p, packF16(x))
		buffer.writeu16(b, p + 2, packF16(y))
		buffer.writeu16(b, p + 4, packF16(z))
		return
	end
	error("Ion: expected Vector3", 0)
end

local function readVec3Raw(b, p)
	if HAS_VEC3_OPS and NATIVE_VEC3 then
		return buffer.readvectorf32x3(b, p)
	elseif NATIVE_VEC3 then
		return vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
	end
	return makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
end

local function readVec3Safe(b, p)
	if HAS_VEC3_OPS and NATIVE_VEC3 then
		local v = buffer.readvectorf32x3(b, p)
		if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then error("Ion: non-finite vec3", 0) end
		return v
	end
	local x, y, z = buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)
	if (x - x) + (y - y) + (z - z) ~= 0 then error("Ion: non-finite vec3", 0) end
	if NATIVE_VEC3 then return vector.create(x, y, z) end
	return makeVec3(x, y, z)
end

local function readVec3F16Raw(b, p)
	if NATIVE_VEC3 then
		return vector.create(unpackF16(buffer.readu16(b, p)), unpackF16(buffer.readu16(b, p + 2)), unpackF16(buffer.readu16(b, p + 4)))
	end
	return makeVec3(unpackF16(buffer.readu16(b, p)), unpackF16(buffer.readu16(b, p + 2)), unpackF16(buffer.readu16(b, p + 4)))
end

local function readVec3F16Safe(b, p)
	local x, y, z = readF16Safe(b, p), readF16Safe(b, p + 2), readF16Safe(b, p + 4)
	if NATIVE_VEC3 then return vector.create(x, y, z) end
	return makeVec3(x, y, z)
end

local function writeBoolsPacked(b, pos, arr, n, checked)
	local full = n // 8
	local i = 1
	if checked then
		for _ = 1, full do
			local v0, v1, v2, v3, v4, v5, v6, v7 = arr[i], arr[i + 1], arr[i + 2], arr[i + 3], arr[i + 4], arr[i + 5], arr[i + 6], arr[i + 7]
			if type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then
				error("Ion: expected boolean", 0)
			end
			buffer.writeu8(b, pos, (if v0 then 1 else 0) + (if v1 then 2 else 0) + (if v2 then 4 else 0) + (if v3 then 8 else 0) + (if v4 then 16 else 0) + (if v5 then 32 else 0) + (if v6 then 64 else 0) + (if v7 then 128 else 0))
			pos += 1
			i += 8
		end
		if i <= n then
			local byte, bit = 0, 1
			for j = i, n do
				local bv = arr[j]
				if type(bv) ~= "boolean" then error("Ion: expected boolean", 0) end
				if bv then byte += bit end
				bit *= 2
			end
			buffer.writeu8(b, pos, byte)
			pos += 1
		end
	else
		for _ = 1, full do
			local v0, v1, v2, v3, v4, v5, v6, v7 = arr[i], arr[i + 1], arr[i + 2], arr[i + 3], arr[i + 4], arr[i + 5], arr[i + 6], arr[i + 7]
			buffer.writeu8(b, pos, (if v0 then 1 else 0) + (if v1 then 2 else 0) + (if v2 then 4 else 0) + (if v3 then 8 else 0) + (if v4 then 16 else 0) + (if v5 then 32 else 0) + (if v6 then 64 else 0) + (if v7 then 128 else 0))
			pos += 1
			i += 8
		end
		if i <= n then
			local byte, bit = 0, 1
			for j = i, n do
				if arr[j] then byte += bit end
				bit *= 2
			end
			buffer.writeu8(b, pos, byte)
			pos += 1
		end
	end
	return pos
end

local function readBoolsPacked(b, pos, n, safe, ctx)
	local out = table.create(n)
	local full = n // 8
	local i = 1
	for _ = 1, full do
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
			if ctx ~= nil then return _sfail(ctx, "non-zero padding bits") end
			error("non-zero padding bits", 0)
		end
		local bit = 1
		for j = i, n do
			out[j] = bit32.btest(byte, bit)
			bit *= 2
		end
	end
	return out, pos
end

local compiled = {}
local _codecs = {}
compiled.codecs = _codecs
]]

	local netCreateSrc = emitNetworkCreate(schemaTable, ectx.refVars, {
		canInlineFixed = canInlineFixed,
		emitFixedWrite = emitFixedWrite,
		emitFixedReadAssign = emitFixedReadAssign,
		emitStrRead = emitStrRead,
		canInlineFlatFixedStruct = canInlineFlatFixedStruct,
		emitFlatFixedStructWrite = emitFlatFixedStructWrite,
		emitFlatFixedStructRead = emitFlatFixedStructRead,
	})

	local fwdDecls = {}
	if ectx.refId > 0 then
		local batch = {}
		for i = 1, ectx.refId do
			table.insert(batch, `_c{i}`)
			if #batch == 24 or i == ectx.refId then
				table.insert(fwdDecls, `local {table.concat(batch, ", ")}`)
				table.clear(batch)
			end
		end
	end
	local fwdSrc = if #fwdDecls > 0 then table.concat(fwdDecls, "\n") .. "\n" else ""

	local out = preamble .. fwdSrc .. table.concat(ectx.helpers, "\n") .. "\n\n" .. table.concat(entries, "\n\n") .. "\n\n" .. netCreateSrc .. "\nreturn table.freeze(compiled)\n"
	return out, compiledCount, totalCount
end

return generate
