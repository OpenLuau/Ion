--!strict
--!optimize 2

-- Ion v0.2 AOT Code Emitter for Ion.soa (rows + columns + readEach) and Ion.delta (struct / keyedArray / map).
-- 100% bit-for-bit wire-identical to src/SoA.luau and src/Delta.luau.

local DELTA_INT_BOUNDS: { [string]: { number } } = {
	u8 = { 0, 255 },
	u16 = { 0, 65535 },
	u32 = { 0, 4294967295 },
	i8 = { -128, 127 },
	i16 = { -32768, 32767 },
	i32 = { -2147483648, 2147483647 },
}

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

local function hasFieldFlag(opt: (boolean | { string })?, key: string): boolean
	if opt == true then
		return true
	end
	if type(opt) == "table" then
		return table.find(opt, key) ~= nil
	end
	return false
end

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

local function isIdent(s: string): boolean
	return not RESERVED[s] and string.match(s, "^[%a_][%w_]*$") ~= nil
end

local function prop(obj: string, k: string): string
	if isIdent(k) then
		return `{obj}.{k}`
	end
	return `{obj}[{string.format("%q", k)}]`
end

local function keyLit(k: string): string
	if isIdent(k) then
		return k
	end
	return `[{string.format("%q", k)}]`
end

local function readMethodFor(c: any, safe: boolean): string
	if c.kind == "soa" and c._plan ~= nil and c._plan.colMode == true then
		return if safe then "readColsSafe" else "readCols"
	end
	return if safe then "readSafe" else "read"
end

local function hasSubDeltaField(structCodec: any): boolean
	local plan = structCodec._plan
	if plan == nil then
		return true
	end
	for _, s in plan.fixedFields do
		if s.codec.kind == "struct" then
			return true
		end
	end
	for _, s in plan.dynFields do
		if s.kind == "dyn" then
			local ck = s.codec.kind
			if ck == "struct" or ck == "map" or ck == "keyedArray" then
				return true
			end
		end
	end
	return false
end

local function findKeyCodec(plan: any, keyField: string): any
	for _, s in plan.bitFields do
		if s.key == keyField then
			return s.codec
		end
	end
	for _, s in plan.fixedFields do
		if s.key == keyField then
			return s.codec
		end
	end
	for _, s in plan.dynFields do
		if s.key == keyField then
			return s.codec
		end
	end
	return nil
end

export type GenHelpers = {
	canInlineFixed: (c: any) -> boolean,
	canCompile: (c: any) -> boolean,
	canCompileStruct: (c: any) -> boolean,
	emitFixedWrite: (lines: { string }, ind: string, c: any, bVar: string, posExpr: string, valExpr: string, checked: boolean) -> (),
	emitFixedReadAssign: (lines: { string }, ind: string, c: any, lhs: string, bVar: string, posExpr: string, safe: boolean, failFn: ((string) -> string)?) -> (),
	emitStrWrite: (lines: { string }, ind: string, c: any, wVar: string, valExpr: string, checked: boolean) -> (),
	emitStrRead: (lines: { string }, ind: string, c: any, dstVar: string, bVar: string, pVar: string, safe: boolean, failFn: ((string) -> string)?) -> (),
	emitWritePrefix: (lines: { string }, ind: string, prefix: string, wVar: string, nExpr: string) -> (),
	emitReadPrefix: (lines: { string }, ind: string, prefix: string, nVar: string, bVar: string, pVar: string, safe: boolean, maxN: number, failFn: ((string) -> string)?) -> (),
	emitHdrWrite: (lines: { string }, ind: string, bVar: string, posExpr: string, width: number, valExpr: string) -> (),
	hdrReadExpr: (bVar: string, posExpr: string, width: number) -> string,
	getEnumVars: (ectx: any, c: any) -> (string, string),
	makeTemplateVar: (ectx: any, plan: any) -> string,
	countNonOptFields: (plan: any) -> number,
	minBytesForCodec: (c: any) -> number,
}

local M = {}

function M.canCompileSoA(c: any, h: GenHelpers): boolean
	return type(c) == "table" and c.kind == "soa" and c._plan ~= nil and c.elem ~= nil and h.canCompileStruct(c.elem)
end

function M.canCompileDelta(c: any, h: GenHelpers): boolean
	if type(c) ~= "table" or c.kind ~= "delta" or c._plan == nil then
		return false
	end
	local target = c._plan.target
	if type(target) ~= "table" then
		return false
	end
	if target.kind == "struct" then
		return h.canCompileStruct(target) and not hasSubDeltaField(target)
	elseif target.kind == "keyedArray" then
		if target.elem == nil or not h.canCompileStruct(target.elem) or hasSubDeltaField(target.elem) then
			return false
		end
		local kc = findKeyCodec(target.elem._plan, target.keyField)
		return kc ~= nil and (h.canInlineFixed(kc) or h.canCompile(kc))
	elseif target.kind == "map" then
		return h.canCompile(target.keyCodec) and h.canCompile(target.valCodec)
	end
	return false
end

function M.collectSoADeps(c: any, h: GenHelpers, compileOne: (any) -> ())
	local plan = c._plan.structPlan
	for _, s in plan.fixedFields do
		if not h.canInlineFixed(s.codec) then
			compileOne(s.codec)
		end
	end
	for _, s in plan.dynFields do
		if s.kind == "opt" then
			if s.inner.kind ~= "str" and not h.canInlineFixed(s.inner) then
				compileOne(s.inner)
			end
		elseif s.codec.kind ~= "str" then
			compileOne(s.codec)
		end
	end
end

function M.collectDeltaDeps(c: any, h: GenHelpers, compileOne: (any) -> ())
	local function collectStructDeps(plan: any)
		for _, s in plan.bitFields do
			if s.kind == "opt_bool" then
				compileOne(s.codec)
			end
		end
		for _, s in plan.fixedFields do
			if not h.canInlineFixed(s.codec) then
				compileOne(s.codec)
			end
		end
		for _, s in plan.dynFields do
			if s.kind == "opt" or s.codec.kind ~= "str" then
				compileOne(s.codec)
			end
		end
	end
	local target = c._plan.target
	if target.kind == "struct" then
		collectStructDeps(target._plan)
	elseif target.kind == "keyedArray" then
		compileOne(target.elem)
		local elemPlan = target.elem._plan
		collectStructDeps(elemPlan)
		local kc = findKeyCodec(elemPlan, target.keyField)
		if kc ~= nil and not h.canInlineFixed(kc) then
			compileOne(kc)
		end
	elseif target.kind == "map" then
		compileOne(target.keyCodec)
		compileOne(target.valCodec)
	end
end

function M.emitSoA(ectx: any, body: { string }, c: any, h: GenHelpers)
	local sPlan = c._plan
	local plan = sPlan.structPlan
	local pref: string = sPlan.prefix
	local maxN: number = sPlan.maxCount
	local deltaOpt = sPlan.delta
	local keys: { string } = plan.keys

	local optKeySet: { [string]: boolean } = {}
	for _, bf in plan.bitFields do
		if bf.kind == "opt" or bf.kind == "opt_bool" then
			optKeySet[bf.key] = true
		end
	end
	for _, df in plan.dynFields do
		if df.kind == "opt" then
			optKeySet[df.key] = true
		end
	end

	local probeKey: string = keys[1] or ""
	for _, k in keys do
		if not optKeySet[k] then
			probeKey = k
			break
		end
	end

	local boolFields = {}
	local optBoolFields = {}
	local obFields = {}
	for _, s in plan.bitFields do
		if s.kind == "bit" and s.codec.kind == "bool" then
			table.insert(boolFields, s)
		elseif s.kind == "opt_bool" then
			table.insert(optBoolFields, s)
		elseif s.kind == "bit" then
			table.insert(obFields, s)
		end
	end

	local fixedFields = plan.fixedFields
	local dynFields = plan.dynFields

	local minRowBits = #boolFields + #optBoolFields * 2
	for _, s in obFields do
		minRowBits += s.bitWidth
	end
	for _, s in fixedFields do
		local useD = DELTA_INT_KINDS[s.codec.kind] == true and hasFieldFlag(deltaOpt, s.key)
		if useD then
			minRowBits += 8
		else
			minRowBits += s.byteSize * 8
		end
	end
	for _, s in dynFields do
		if s.kind == "opt" then
			minRowBits += 1
		else
			minRowBits += math.max(s.codec.minBits or 8, h.minBytesForCodec(s.codec) * 8)
		end
	end

	local tplVar: string? = if h.countNonOptFields(plan) > 24 then h.makeTemplateVar(ectx, plan) else nil
	local litSkeletonParts: { string } = {}
	for _, k in keys do
		if not optKeySet[k] then
			table.insert(litSkeletonParts, `{keyLit(k)} = false`)
		end
	end
	local litSkeleton = `\{ {table.concat(litSkeletonParts, ", ")} \}`

	-- Emit write / writeChecked (supports both row arrays AND native column tables!)
	for _, pair in { { "write", false }, { "writeChecked", true } } :: { { any } } do
		local checked = pair[2] :: boolean
		table.insert(body, `\t{pair[1]} = function(w, v)`)
		if checked then
			table.insert(body, '\t\tif type(v) ~= "table" then error("Ion.soa: expected table", 0) end')
		end
		if probeKey ~= "" then
			table.insert(body, `\t\tlocal asCols = v[1] == nil and type({prop("v", probeKey)}) == "table"`)
			table.insert(body, `\t\tlocal n = if asCols then #{prop("v", probeKey)} else #v`)
		else
			table.insert(body, "\t\tlocal asCols = false; local n = #v")
		end
		if checked then
			table.insert(body, `\t\tif n > {maxN} then error("Ion.soa: length exceeds max", 0) end`)
		end
		h.emitWritePrefix(body, "\t\t", pref, "w", "n")
		table.insert(body, "\t\tif n == 0 then return end")
		table.insert(body, "\t\tlocal maskBytes = (n + 7) // 8")

		-- 1) Bool columns (fused single pass in rows mode when >= 2 bool columns)
		if #boolFields >= 2 then
			table.insert(body, "\t\tif asCols then")
			for _, s in boolFields do
				local k = s.key
				table.insert(body, "\t\t\tdo")
				table.insert(body, "\t\t\t\tlocal _b = ensure(w, maskBytes); local _p = w.pos; local full = n // 8; local i = 1")
				table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}`)
				table.insert(body, "\t\t\t\tfor _ = 1, full do")
				table.insert(body, "\t\t\t\t\tlocal v0, v1, v2, v3, v4, v5, v6, v7 = col[i], col[i+1], col[i+2], col[i+3], col[i+4], col[i+5], col[i+6], col[i+7]")
				if checked then
					table.insert(body, '\t\t\t\t\tif type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then error("Ion.soa: expected bool", 0) end')
				end
				table.insert(body, "\t\t\t\t\tbuffer.writeu8(_b, _p, (if v0 then 1 else 0)+(if v1 then 2 else 0)+(if v2 then 4 else 0)+(if v3 then 8 else 0)+(if v4 then 16 else 0)+(if v5 then 32 else 0)+(if v6 then 64 else 0)+(if v7 then 128 else 0)); _p += 1; i += 8")
				table.insert(body, "\t\t\t\tend")
				table.insert(body, "\t\t\t\tif i <= n then local byte, bit = 0, 1; for j = i, n do local bv = col[j]" .. (if checked then '; if type(bv) ~= "boolean" then error("Ion.soa: expected bool", 0) end' else "") .. "; if bv then byte += bit end; bit *= 2 end; buffer.writeu8(_b, _p, byte); _p += 1 end")
				table.insert(body, "\t\t\t\tw.pos = _p")
				table.insert(body, "\t\t\tend")
			end
			table.insert(body, "\t\telse")
			table.insert(body, `\t\t\tlocal _b = ensure(w, maskBytes * {#boolFields}); local _base = w.pos; local full = n // 8; local i = 1`)
			table.insert(body, "\t\t\tfor _g = 0, full - 1 do")
			table.insert(body, "\t\t\t\tlocal r0, r1, r2, r3, r4, r5, r6, r7 = v[i], v[i+1], v[i+2], v[i+3], v[i+4], v[i+5], v[i+6], v[i+7]")
			for bi, s in boolFields do
				local k = s.key
				local offExpr = if bi == 1 then "_base + _g" else `_base + {bi - 1} * maskBytes + _g`
				if checked then
					table.insert(body, `\t\t\t\tdo local v0, v1, v2, v3, v4, v5, v6, v7 = {prop("r0", k)}, {prop("r1", k)}, {prop("r2", k)}, {prop("r3", k)}, {prop("r4", k)}, {prop("r5", k)}, {prop("r6", k)}, {prop("r7", k)}; if type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then error("Ion.soa: expected bool", 0) end; buffer.writeu8(_b, {offExpr}, (if v0 then 1 else 0)+(if v1 then 2 else 0)+(if v2 then 4 else 0)+(if v3 then 8 else 0)+(if v4 then 16 else 0)+(if v5 then 32 else 0)+(if v6 then 64 else 0)+(if v7 then 128 else 0)) end`)
				else
					table.insert(body, `\t\t\t\tbuffer.writeu8(_b, {offExpr}, (if {prop("r0", k)} then 1 else 0)+(if {prop("r1", k)} then 2 else 0)+(if {prop("r2", k)} then 4 else 0)+(if {prop("r3", k)} then 8 else 0)+(if {prop("r4", k)} then 16 else 0)+(if {prop("r5", k)} then 32 else 0)+(if {prop("r6", k)} then 64 else 0)+(if {prop("r7", k)} then 128 else 0))`)
				end
			end
			table.insert(body, "\t\t\t\ti += 8")
			table.insert(body, "\t\t\tend")
			table.insert(body, "\t\t\tif i <= n then")
			for bi, s in boolFields do
				local k = s.key
				local offExpr = if bi == 1 then "_base + full" else `_base + {bi - 1} * maskBytes + full`
				table.insert(body, `\t\t\t\tdo local byte, bit = 0, 1; for j = i, n do local bv = {prop("v[j]", k)}` .. (if checked then '; if type(bv) ~= "boolean" then error("Ion.soa: expected bool", 0) end' else "") .. `; if bv then byte += bit end; bit *= 2 end; buffer.writeu8(_b, {offExpr}, byte) end`)
			end
			table.insert(body, "\t\t\tend")
			table.insert(body, `\t\t\tw.pos = _base + maskBytes * {#boolFields}`)
			table.insert(body, "\t\tend")
		else
			for _, s in boolFields do
				local k = s.key
				table.insert(body, "\t\tdo")
				table.insert(body, "\t\t\tlocal _b = ensure(w, maskBytes); local _p = w.pos; local full = n // 8; local i = 1")
				table.insert(body, "\t\t\tif asCols then")
				table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}`)
				table.insert(body, "\t\t\t\tfor _ = 1, full do")
				table.insert(body, "\t\t\t\t\tlocal v0, v1, v2, v3, v4, v5, v6, v7 = col[i], col[i+1], col[i+2], col[i+3], col[i+4], col[i+5], col[i+6], col[i+7]")
				if checked then
					table.insert(body, '\t\t\t\t\tif type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then error("Ion.soa: expected bool", 0) end')
				end
				table.insert(body, "\t\t\t\t\tbuffer.writeu8(_b, _p, (if v0 then 1 else 0)+(if v1 then 2 else 0)+(if v2 then 4 else 0)+(if v3 then 8 else 0)+(if v4 then 16 else 0)+(if v5 then 32 else 0)+(if v6 then 64 else 0)+(if v7 then 128 else 0)); _p += 1; i += 8")
				table.insert(body, "\t\t\t\tend")
				table.insert(body, "\t\t\t\tif i <= n then local byte, bit = 0, 1; for j = i, n do local bv = col[j]" .. (if checked then '; if type(bv) ~= "boolean" then error("Ion.soa: expected bool", 0) end' else "") .. "; if bv then byte += bit end; bit *= 2 end; buffer.writeu8(_b, _p, byte); _p += 1 end")
				table.insert(body, "\t\t\telse")
				table.insert(body, "\t\t\t\tfor _ = 1, full do")
				table.insert(body, `\t\t\t\t\tlocal v0, v1, v2, v3, v4, v5, v6, v7 = {prop("v[i]", k)}, {prop("v[i+1]", k)}, {prop("v[i+2]", k)}, {prop("v[i+3]", k)}, {prop("v[i+4]", k)}, {prop("v[i+5]", k)}, {prop("v[i+6]", k)}, {prop("v[i+7]", k)}`)
				if checked then
					table.insert(body, '\t\t\t\t\tif type(v0) ~= "boolean" or type(v1) ~= "boolean" or type(v2) ~= "boolean" or type(v3) ~= "boolean" or type(v4) ~= "boolean" or type(v5) ~= "boolean" or type(v6) ~= "boolean" or type(v7) ~= "boolean" then error("Ion.soa: expected bool", 0) end')
				end
				table.insert(body, "\t\t\t\t\tbuffer.writeu8(_b, _p, (if v0 then 1 else 0)+(if v1 then 2 else 0)+(if v2 then 4 else 0)+(if v3 then 8 else 0)+(if v4 then 16 else 0)+(if v5 then 32 else 0)+(if v6 then 64 else 0)+(if v7 then 128 else 0)); _p += 1; i += 8")
				table.insert(body, "\t\t\t\tend")
				table.insert(body, `\t\t\t\tif i <= n then local byte, bit = 0, 1; for j = i, n do local bv = {prop("v[j]", k)}` .. (if checked then '; if type(bv) ~= "boolean" then error("Ion.soa: expected bool", 0) end' else "") .. "; if bv then byte += bit end; bit *= 2 end; buffer.writeu8(_b, _p, byte); _p += 1 end")
				table.insert(body, "\t\t\tend")
				table.insert(body, "\t\t\tw.pos = _p")
				table.insert(body, "\t\tend")
			end
		end

		-- 1b) Opt-bool columns (2 bits/row)
		for _, s in optBoolFields do
			local k = s.key
			table.insert(body, "\t\tdo")
			table.insert(body, "\t\t\tlocal obBytes = (n + 3) // 4; local _b = ensure(w, obBytes); buffer.fill(_b, w.pos, 0, obBytes); local bp = w.pos * 8")
			table.insert(body, "\t\t\tif asCols then")
			table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}; if col ~= nil then for i = 1, n do local bv = col[i]; if bv ~= nil then` .. (if checked then ' if type(bv) ~= "boolean" then error("Ion.soa: expected optional bool", 0) end;' else "") .. " buffer.writebits(_b, bp, 2, if bv then 3 else 1) end; bp += 2 end end")
			table.insert(body, "\t\t\telse")
			table.insert(body, `\t\t\t\tfor i = 1, n do local bv = {prop("v[i]", k)}; if bv ~= nil then` .. (if checked then ' if type(bv) ~= "boolean" then error("Ion.soa: expected optional bool", 0) end;' else "") .. " buffer.writebits(_b, bp, 2, if bv then 3 else 1) end; bp += 2 end")
			table.insert(body, "\t\t\tend")
			table.insert(body, "\t\t\tw.pos += obBytes")
			table.insert(body, "\t\tend")
		end

		-- 2) Non-bool bit columns (enum / bits)
		for _, s in obFields do
			local k = s.key
			local bw = s.bitWidth
			table.insert(body, "\t\tdo")
			table.insert(body, `\t\t\tlocal tb = (n * {bw} + 7) // 8; local _b = ensure(w, tb); buffer.fill(_b, w.pos, 0, tb); local bp = w.pos * 8`)
			if s.codec.kind == "enum" then
				local eMap = h.getEnumVars(ectx, s.codec)
				table.insert(body, "\t\t\tif asCols then")
				table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}; for i = 1, n do local _ei = {eMap}[col[i]]; if _ei == nil then error("Ion.soa: invalid enum", 0) end; buffer.writebits(_b, bp, {bw}, _ei); bp += {bw} end`)
				table.insert(body, "\t\t\telse")
				table.insert(body, `\t\t\t\tfor i = 1, n do local _ei = {eMap}[{prop("v[i]", k)}]; if _ei == nil then error("Ion.soa: invalid enum", 0) end; buffer.writebits(_b, bp, {bw}, _ei); bp += {bw} end`)
				table.insert(body, "\t\t\tend")
			else
				local maxV = bit32.lshift(1, bw) - 1
				table.insert(body, "\t\t\tif asCols then")
				table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}; for i = 1, n do local _bi = col[i]` .. (if checked then `; if type(_bi) ~= "number" or _bi < 0 or _bi > {maxV} or _bi ~= math.floor(_bi) then error("Ion.soa: invalid bits", 0) end` else "") .. `; buffer.writebits(_b, bp, {bw}, _bi); bp += {bw} end`)
				table.insert(body, "\t\t\telse")
				table.insert(body, `\t\t\t\tfor i = 1, n do local _bi = {prop("v[i]", k)}` .. (if checked then `; if type(_bi) ~= "number" or _bi < 0 or _bi > {maxV} or _bi ~= math.floor(_bi) then error("Ion.soa: invalid bits", 0) end` else "") .. `; buffer.writebits(_b, bp, {bw}, _bi); bp += {bw} end`)
				table.insert(body, "\t\t\tend")
			end
			table.insert(body, "\t\t\tw.pos += tb")
			table.insert(body, "\t\tend")
		end

		-- 3) Fixed-width columns (optional delta+zigzag; contiguous non-delta runs fused into 1 pass in rows mode!)
		do
			local fi = 1
			while fi <= #fixedFields do
				local s = fixedFields[fi]
				local k = s.key
				local fc = s.codec
				local useD = DELTA_INT_KINDS[fc.kind] == true and hasFieldFlag(deltaOpt, k)
				if useD then
					local bnd = DELTA_INT_BOUNDS[fc.kind]
					table.insert(body, "\t\tdo")
					table.insert(body, "\t\t\tlocal prev = 0; local _b = ensure(w, n * 9); local _p = w.pos")
					table.insert(body, "\t\t\tif asCols then")
					table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}`)
					table.insert(body, "\t\t\t\tfor i = 1, n do")
					table.insert(body, "\t\t\t\t\tlocal x = col[i]")
					if checked then
						if bnd ~= nil then
							table.insert(body, `\t\t\t\t\tif type(x) ~= "number" or x < {bnd[1]} or x > {bnd[2]} or x ~= math.floor(x) then error("Ion.soa: delta out of range", 0) end`)
						else
							table.insert(body, '\t\t\t\t\tif type(x) ~= "number" or x ~= math.floor(x) then error("Ion.soa: invalid delta int", 0) end')
						end
					end
					table.insert(body, "\t\t\t\t\tlocal _d = x - prev; prev = x; local _zz = if _d >= 0 then _d * 2 else -_d * 2 - 1; if _zz < 128 then buffer.writeu8(_b, _p, _zz); _p += 1 else _p = writeVarUint(_b, _p, _zz) end")
					table.insert(body, "\t\t\t\tend")
					table.insert(body, "\t\t\telse")
					table.insert(body, "\t\t\t\tfor i = 1, n do")
					table.insert(body, `\t\t\t\t\tlocal x = {prop("v[i]", k)}`)
					if checked then
						if bnd ~= nil then
							table.insert(body, `\t\t\t\t\tif type(x) ~= "number" or x < {bnd[1]} or x > {bnd[2]} or x ~= math.floor(x) then error("Ion.soa: delta out of range", 0) end`)
						else
							table.insert(body, '\t\t\t\t\tif type(x) ~= "number" or x ~= math.floor(x) then error("Ion.soa: invalid delta int", 0) end')
						end
					end
					table.insert(body, "\t\t\t\t\tlocal _d = x - prev; prev = x; local _zz = if _d >= 0 then _d * 2 else -_d * 2 - 1; if _zz < 128 then buffer.writeu8(_b, _p, _zz); _p += 1 else _p = writeVarUint(_b, _p, _zz) end")
					table.insert(body, "\t\t\t\tend")
					table.insert(body, "\t\t\tend")
					table.insert(body, "\t\t\tw.pos = _p")
					table.insert(body, "\t\tend")
					fi += 1
				else
					-- Collect contiguous non-delta fixed run
					local runStart = fi
					local runBytes = 0
					while fi <= #fixedFields do
						local rf = fixedFields[fi]
						if DELTA_INT_KINDS[rf.codec.kind] == true and hasFieldFlag(deltaOpt, rf.key) then
							break
						end
						runBytes += rf.byteSize
						fi += 1
					end
					local runEnd = fi - 1
					table.insert(body, "\t\tdo")
					table.insert(body, `\t\t\tlocal _b = ensure(w, n * {runBytes}); local _base = w.pos`)
					if runEnd == runStart then
						local sz = s.byteSize
						table.insert(body, "\t\t\tlocal _p = _base")
						table.insert(body, "\t\t\tif asCols then")
						table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}`)
						table.insert(body, "\t\t\t\tfor i = 1, n do")
						if h.canInlineFixed(fc) then
							h.emitFixedWrite(body, "\t\t\t\t\t", fc, "_b", "_p", "col[i]", checked)
						else
							local ref = ectx.refVars[fc.signature]
							local fn = if checked then "writeCheckedAt" else "writeAt"
							table.insert(body, `\t\t\t\t\t{ref}.{fn}(_b, _p, col[i])`)
						end
						table.insert(body, `\t\t\t\t\t_p += {sz}`)
						table.insert(body, "\t\t\t\tend")
						table.insert(body, "\t\t\telse")
						table.insert(body, "\t\t\t\tfor i = 1, n do")
						if h.canInlineFixed(fc) then
							h.emitFixedWrite(body, "\t\t\t\t\t", fc, "_b", "_p", prop("v[i]", k), checked)
						else
							local ref = ectx.refVars[fc.signature]
							local fn = if checked then "writeCheckedAt" else "writeAt"
							table.insert(body, `\t\t\t\t\t{ref}.{fn}(_b, _p, {prop("v[i]", k)})`)
						end
						table.insert(body, `\t\t\t\t\t_p += {sz}`)
						table.insert(body, "\t\t\t\tend")
						table.insert(body, "\t\t\tend")
					else
						table.insert(body, "\t\t\tif asCols then")
						table.insert(body, "\t\t\t\tlocal _p = _base")
						for ri = runStart, runEnd do
							local rf = fixedFields[ri]
							local rsz = rf.byteSize
							table.insert(body, `\t\t\t\tdo local col = {prop("v", rf.key)}; for i = 1, n do`)
							if h.canInlineFixed(rf.codec) then
								h.emitFixedWrite(body, "\t\t\t\t\t", rf.codec, "_b", "_p", "col[i]", checked)
							else
								local ref = ectx.refVars[rf.codec.signature]
								local fn = if checked then "writeCheckedAt" else "writeAt"
								table.insert(body, `\t\t\t\t\t{ref}.{fn}(_b, _p, col[i])`)
							end
							table.insert(body, `\t\t\t\t\t_p += {rsz}; end end`)
						end
						table.insert(body, "\t\t\telse")
						local accBytes = 0
						for ri = runStart, runEnd do
							local rf = fixedFields[ri]
							if accBytes == 0 then
								table.insert(body, `\t\t\t\tlocal _fp{ri} = _base`)
							else
								table.insert(body, `\t\t\t\tlocal _fp{ri} = _base + n * {accBytes}`)
							end
							accBytes += rf.byteSize
						end
						table.insert(body, "\t\t\t\tfor i = 1, n do")
						table.insert(body, "\t\t\t\t\tlocal _r = v[i]")
						for ri = runStart, runEnd do
							local rf = fixedFields[ri]
							if h.canInlineFixed(rf.codec) then
								h.emitFixedWrite(body, "\t\t\t\t\t", rf.codec, "_b", `_fp{ri}`, prop("_r", rf.key), checked)
							else
								local ref = ectx.refVars[rf.codec.signature]
								local fn = if checked then "writeCheckedAt" else "writeAt"
								table.insert(body, `\t\t\t\t\t{ref}.{fn}(_b, _fp{ri}, {prop("_r", rf.key)})`)
							end
							table.insert(body, `\t\t\t\t\t_fp{ri} += {rf.byteSize}`)
						end
						table.insert(body, "\t\t\t\tend")
						table.insert(body, "\t\t\tend")
					end
					table.insert(body, `\t\t\tw.pos = _base + n * {runBytes}`)
					table.insert(body, "\t\tend")
				end
			end
		end

		-- 4) Dynamic / Optional columns
		for _, s in dynFields do
			local k = s.key
			if s.kind == "opt" then
				local inner = s.inner
				table.insert(body, "\t\tdo")
				table.insert(body, "\t\t\tlocal mStart = w.pos; local _mb = ensure(w, maskBytes); buffer.fill(_mb, mStart, 0, maskBytes); w.pos = mStart + maskBytes")
				table.insert(body, "\t\t\tif asCols then")
				table.insert(body, `\t\t\t\tlocal col = {prop("v", k)}; if col ~= nil then for i = 1, n do local _ov = col[i]; if _ov ~= nil then local bi = mStart + (i - 1) // 8; buffer.writeu8(w.buf, bi, bit32.bor(buffer.readu8(w.buf, bi), bit32.lshift(1, (i - 1) % 8)))`)
				if inner.kind == "str" then
					h.emitStrWrite(body, "\t\t\t\t\t", inner, "w", "_ov", checked)
				elseif h.canInlineFixed(inner) then
					local sz = inner.fixedSize
					table.insert(body, `\t\t\t\t\tlocal _ob = if w.pos + {sz} <= w.cap then w.buf else ensure(w, {sz})`)
					h.emitFixedWrite(body, "\t\t\t\t\t", inner, "_ob", "w.pos", "_ov", checked)
					table.insert(body, `\t\t\t\t\tw.pos += {sz}`)
				else
					local ref = ectx.refVars[inner.signature]
					local fn = if checked then "writeChecked" else "write"
					table.insert(body, `\t\t\t\t\t{ref}.{fn}(w, _ov)`)
				end
				table.insert(body, "\t\t\t\tend end end")
				table.insert(body, "\t\t\telse")
				table.insert(body, `\t\t\t\tfor i = 1, n do local _ov = {prop("v[i]", k)}; if _ov ~= nil then local bi = mStart + (i - 1) // 8; buffer.writeu8(w.buf, bi, bit32.bor(buffer.readu8(w.buf, bi), bit32.lshift(1, (i - 1) % 8)))`)
				if inner.kind == "str" then
					h.emitStrWrite(body, "\t\t\t\t\t", inner, "w", "_ov", checked)
				elseif h.canInlineFixed(inner) then
					local sz = inner.fixedSize
					table.insert(body, `\t\t\t\t\tlocal _ob = if w.pos + {sz} <= w.cap then w.buf else ensure(w, {sz})`)
					h.emitFixedWrite(body, "\t\t\t\t\t", inner, "_ob", "w.pos", "_ov", checked)
					table.insert(body, `\t\t\t\t\tw.pos += {sz}`)
				else
					local ref = ectx.refVars[inner.signature]
					local fn = if checked then "writeChecked" else "write"
					table.insert(body, `\t\t\t\t\t{ref}.{fn}(w, _ov)`)
				end
				table.insert(body, "\t\t\t\tend end")
				table.insert(body, "\t\t\tend")
				table.insert(body, "\t\tend")
			else
				local dc = s.codec
				table.insert(body, "\t\tif asCols then")
				table.insert(body, `\t\t\tlocal col = {prop("v", k)}; for i = 1, n do`)
				if dc.kind == "str" then
					h.emitStrWrite(body, "\t\t\t\t", dc, "w", "col[i]", checked)
				else
					local ref = ectx.refVars[dc.signature]
					local fn = if checked then "writeChecked" else "write"
					table.insert(body, `\t\t\t\t{ref}.{fn}(w, col[i])`)
				end
				table.insert(body, "\t\t\tend")
				table.insert(body, "\t\telse")
				table.insert(body, "\t\t\tfor i = 1, n do")
				if dc.kind == "str" then
					h.emitStrWrite(body, "\t\t\t\t", dc, "w", prop("v[i]", k), checked)
				else
					local ref = ectx.refVars[dc.signature]
					local fn = if checked then "writeChecked" else "write"
					table.insert(body, `\t\t\t\t{ref}.{fn}(w, {prop("v[i]", k)})`)
				end
				table.insert(body, "\t\t\tend")
				table.insert(body, "\t\tend")
			end
		end
		table.insert(body, "\tend,")
	end

	-- Helper to emit read/readSafe for either rows mode (direct into DUPTABLE rows, 0 temp arrays!) or columns mode!
	local function emitSoARead(fnName: string, safe: boolean, asColsOut: boolean)
		local args = if safe then "b, pos, ctx" else "b, pos"
		table.insert(body, `\t{fnName} = function({args})`)
		if safe then
			table.insert(body, '\t\tctx.depth += 1; if ctx.depth > ctx.maxDepth then error("nesting depth exceeded", 0) end')
		end
		h.emitReadPrefix(body, "\t\t", pref, "n", "b", "pos", safe, maxN)
		if safe then
			table.insert(body, `\t\tif n > ctx.itemsLeft or n * {minRowBits} > (ctx.len - pos) * 8 then ctx.depth -= 1; error("buffer truncated", 0) end`)
			table.insert(body, "\t\tctx.itemsLeft -= n")
		end
		if asColsOut then
			local emptyParts = {}
			for _, k in keys do
				table.insert(emptyParts, `{keyLit(k)} = \{}`)
			end
			table.insert(body, `\t\tif n == 0 then` .. (if safe then " ctx.depth -= 1;" else "") .. ` return \{ {table.concat(emptyParts, ", ")} \}, pos end`)
		else
			table.insert(body, "\t\tif n == 0 then" .. (if safe then " ctx.depth -= 1;" else "") .. " return {}, pos end")
		end
		table.insert(body, "\t\tlocal maskBytes = (n + 7) // 8; local remBits = n % 8")

		local colVarByKey: { [string]: string } = {}
		if not asColsOut and not safe and #keys <= 24 then
			-- Fused single-pass DUPTABLE row reader (zero skeleton pre-init, zero multi-pass row mutations!)
			table.insert(body, "\t\tlocal out = table.create(n)")
			local boolOffs: { [string]: string } = {}
			for idx, s in boolFields do
				table.insert(body, `\t\tlocal _bo{idx} = pos; pos += maskBytes`)
				boolOffs[s.key] = `_bo{idx}`
			end
			local obOffs: { [string]: string } = {}
			if #optBoolFields > 0 then
				table.insert(body, "\t\tlocal obBytes = (n + 3) // 4")
				for idx, s in optBoolFields do
					table.insert(body, `\t\tlocal _obo{idx} = pos * 8; pos += obBytes`)
					obOffs[s.key] = `_obo{idx}`
				end
			end
			local enumOffs: { [string]: { var: string, bw: number, codec: any } } = {}
			for idx, s in obFields do
				table.insert(body, `\t\tlocal _oo{idx} = pos * 8; pos += (n * {s.bitWidth} + 7) // 8`)
				enumOffs[s.key] = { var = `_oo{idx}`, bw = s.bitWidth, codec = s.codec }
			end
			local fixedInfo: { [string]: { isDelta: boolean, var: string, sz: number, codec: any } } = {}
			for idx, s in fixedFields do
				local fc = s.codec
				local useD = DELTA_INT_KINDS[fc.kind] == true and hasFieldFlag(deltaOpt, s.key)
				if useD then
					table.insert(body, `\t\tlocal _dc{idx} = table.create(n); do local prev = 0; for i = 1, n do local _u = buffer.readu8(b, pos); if _u < 128 then pos += 1; prev += if bit32.btest(_u, 1) then -bit32.rshift(_u + 1, 1) else bit32.rshift(_u, 1) else _u, pos = readVarUint(b, pos); prev += zigzagDecode(_u) end; _dc{idx}[i] = prev end end`)
					fixedInfo[s.key] = { isDelta = true, var = `_dc{idx}`, sz = s.byteSize, codec = fc }
				else
					table.insert(body, `\t\tlocal _fo{idx} = pos; pos += n * {s.byteSize}`)
					fixedInfo[s.key] = { isDelta = false, var = `_fo{idx}`, sz = s.byteSize, codec = fc }
				end
			end
			local fusedDyn1 = #dynFields == 1 and dynFields[1].kind == "opt" and h.canInlineFixed(dynFields[1].inner)
			if fusedDyn1 then
				table.insert(body, "\t\tlocal _dm1 = pos; pos += maskBytes")
			end
			local needBitIdx = #boolFields > 0 or fusedDyn1
			local boolByteVar: { [string]: string } = {}
			if needBitIdx then
				local bNames = { "_bOff", "_bMsk" }
				local bVals = { "0", "128" }
				for idx, s in boolFields do
					boolByteVar[s.key] = `_bb{idx}`
					table.insert(bNames, `_bb{idx}`)
					table.insert(bVals, "0")
				end
				if fusedDyn1 then
					table.insert(bNames, "_bdm1")
					table.insert(bVals, "0")
				end
				table.insert(body, `\t\tlocal {table.concat(bNames, ", ")} = {table.concat(bVals, ", ")}`)
			end
			table.insert(body, "\t\tfor i = 1, n do")
			if needBitIdx then
				local reloadParts = { "_bMsk = 1" }
				for idx, s in boolFields do
					table.insert(reloadParts, `_bb{idx} = buffer.readu8(b, {boolOffs[s.key]} + _bOff)`)
				end
				if fusedDyn1 then
					table.insert(reloadParts, "_bdm1 = buffer.readu8(b, _dm1 + _bOff)")
				end
				table.insert(reloadParts, "_bOff += 1")
				table.insert(body, `\t\t\t_bMsk *= 2; if _bMsk > 128 then {table.concat(reloadParts, "; ")} end`)
			end
			if #optBoolFields > 0 or #obFields > 0 then
				table.insert(body, "\t\t\tlocal idx0 = i - 1")
			end
			-- Pre-read any fixed/optBool/dyn fields that need multi-statement reads
			local fieldExpr: { [string]: string } = {}
			for _, k in keys do
				if boolOffs[k] ~= nil then
					fieldExpr[k] = `bit32.btest({boolByteVar[k]}, _bMsk)`
				elseif obOffs[k] ~= nil then
					table.insert(body, `\t\t\tlocal _ob_{k}; do local _cd = buffer.readbits(b, {obOffs[k]} + idx0 * 2, 2); _ob_{k} = if _cd == 3 then true elseif _cd == 1 then false else nil end`)
					fieldExpr[k] = `_ob_{k}`
				elseif enumOffs[k] ~= nil then
					local ei = enumOffs[k]
					if ei.codec.kind == "enum" then
						local _, eVal = h.getEnumVars(ectx, ei.codec)
						fieldExpr[k] = `{eVal}[buffer.readbits(b, {ei.var} + idx0 * {ei.bw}, {ei.bw}) + 1]`
					else
						fieldExpr[k] = `buffer.readbits(b, {ei.var} + idx0 * {ei.bw}, {ei.bw})`
					end
				elseif fixedInfo[k] ~= nil then
					local fi = fixedInfo[k]
					if fi.isDelta then
						fieldExpr[k] = `{fi.var}[i]`
					else
						local varName = `_fv_{k}`
						table.insert(body, `\t\t\tlocal {varName}`)
						if h.canInlineFixed(fi.codec) then
							h.emitFixedReadAssign(body, "\t\t\t", fi.codec, varName, "b", fi.var, false)
						else
							local ref = ectx.refVars[fi.codec.signature]
							table.insert(body, `\t\t\t{varName} = {ref}.readAt(b, {fi.var})`)
						end
						table.insert(body, `\t\t\t{fi.var} += {fi.sz}`)
						fieldExpr[k] = varName
					end
				elseif fusedDyn1 and dynFields[1].key == k then
					local inner = dynFields[1].inner
					table.insert(body, "\t\t\tlocal _dv1 = nil")
					table.insert(body, "\t\t\tif bit32.btest(_bdm1, _bMsk) then")
					h.emitFixedReadAssign(body, "\t\t\t\t", inner, "_dv1", "b", "pos", false)
					table.insert(body, `\t\t\t\tpos += {inner.fixedSize}`)
					table.insert(body, "\t\t\tend")
					fieldExpr[k] = "_dv1"
				else
					fieldExpr[k] = "nil"
				end
			end
			local litParts = {}
			for _, k in keys do
				table.insert(litParts, `{keyLit(k)} = {fieldExpr[k]}`)
			end
			table.insert(body, `\t\t\tout[i] = \{ {table.concat(litParts, ", ")} \}`)
			table.insert(body, "\t\tend")
			if not fusedDyn1 and #dynFields > 0 then
				for _, s in dynFields do
					local k = s.key
					if s.kind == "opt" then
						local inner = s.inner
						table.insert(body, "\t\tdo")
						table.insert(body, "\t\t\tlocal mStart = pos; pos += maskBytes")
						table.insert(body, "\t\t\tfor i = 1, n do")
						table.insert(body, "\t\t\t\tif bit32.btest(buffer.readu8(b, mStart + (i - 1) // 8), bit32.lshift(1, (i - 1) % 8)) then")
						if inner.kind == "str" then
							h.emitStrRead(body, "\t\t\t\t\t", inner, prop("out[i]", k), "b", "pos", false)
						elseif h.canInlineFixed(inner) then
							h.emitFixedReadAssign(body, "\t\t\t\t\t", inner, prop("out[i]", k), "b", "pos", false)
							table.insert(body, `\t\t\t\t\tpos += {inner.fixedSize}`)
						else
							local ref = ectx.refVars[inner.signature]
							table.insert(body, `\t\t\t\t\t{prop("out[i]", k)}, pos = {ref}.{readMethodFor(inner, false)}(b, pos)`)
						end
						table.insert(body, "\t\t\t\tend")
						table.insert(body, "\t\t\tend")
						table.insert(body, "\t\tend")
					else
						local dc = s.codec
						table.insert(body, "\t\tfor i = 1, n do")
						if dc.kind == "str" then
							h.emitStrRead(body, "\t\t\t", dc, prop("out[i]", k), "b", "pos", false)
						else
							local ref = ectx.refVars[dc.signature]
							table.insert(body, `\t\t\t{prop("out[i]", k)}, pos = {ref}.{readMethodFor(dc, false)}(b, pos)`)
						end
						table.insert(body, "\t\tend")
					end
				end
			end
			table.insert(body, "\t\treturn out, pos")
			table.insert(body, "\tend,")
			return
		end
		if asColsOut then
			for idx, k in keys do
				colVarByKey[k] = `_col{idx}`
			end
		else
			table.insert(body, "\t\tlocal out = table.create(n)")
			if tplVar ~= nil then
				table.insert(body, `\t\tfor i = 1, n do out[i] = table.clone({tplVar}) end`)
			else
				table.insert(body, `\t\tfor i = 1, n do out[i] = {litSkeleton} end`)
			end
		end

		local function assign(k: string, idxExpr: string): string
			if asColsOut then
				return `{colVarByKey[k]}[{idxExpr}]`
			end
			return prop(`out[{idxExpr}]`, k)
		end

		-- 1) Bool columns
		for _, s in boolFields do
			local k = s.key
			if asColsOut then
				table.insert(body, `\t\tlocal {colVarByKey[k]} = table.create(n)`)
			end
			if safe then
				table.insert(body, '\t\tif pos + maskBytes > ctx.len then ctx.depth -= 1; error("buffer truncated", 0) end')
				table.insert(body, '\t\tif remBits ~= 0 and bit32.rshift(buffer.readu8(b, pos + maskBytes - 1), remBits) ~= 0 then ctx.depth -= 1; error("non-zero padding bits", 0) end')
			end
			table.insert(body, "\t\tdo")
			table.insert(body, "\t\t\tlocal full = n // 8; local ri = 1")
			table.insert(body, "\t\t\tfor _ = 1, full do")
			table.insert(body, "\t\t\t\tlocal byte = buffer.readu8(b, pos); pos += 1")
			table.insert(body, `\t\t\t\t{assign(k, "ri")} = bit32.btest(byte, 1); {assign(k, "ri+1")} = bit32.btest(byte, 2); {assign(k, "ri+2")} = bit32.btest(byte, 4); {assign(k, "ri+3")} = bit32.btest(byte, 8)`)
			table.insert(body, `\t\t\t\t{assign(k, "ri+4")} = bit32.btest(byte, 16); {assign(k, "ri+5")} = bit32.btest(byte, 32); {assign(k, "ri+6")} = bit32.btest(byte, 64); {assign(k, "ri+7")} = bit32.btest(byte, 128); ri += 8`)
			table.insert(body, "\t\t\tend")
			table.insert(body, `\t\t\tif ri <= n then local byte = buffer.readu8(b, pos); pos += 1; local bit = 1; for j = ri, n do {assign(k, "j")} = bit32.btest(byte, bit); bit *= 2 end end`)
			table.insert(body, "\t\tend")
		end

		-- 1b) Opt-bool columns
		for _, s in optBoolFields do
			local k = s.key
			if asColsOut then
				table.insert(body, `\t\tlocal {colVarByKey[k]} = table.create(n)`)
			end
			table.insert(body, "\t\tdo")
			table.insert(body, "\t\t\tlocal obBytes = (n + 3) // 4; local optTail = (n * 2) % 8")
			if safe then
				table.insert(body, '\t\t\tif pos + obBytes > ctx.len then ctx.depth -= 1; error("buffer truncated", 0) end')
				table.insert(body, '\t\t\tif optTail ~= 0 and bit32.rshift(buffer.readu8(b, pos + obBytes - 1), optTail) ~= 0 then ctx.depth -= 1; error("non-zero padding bits", 0) end')
			end
			table.insert(body, "\t\t\tlocal bp = pos * 8")
			table.insert(body, "\t\t\tfor i = 1, n do")
			table.insert(body, `\t\t\t\tlocal code = buffer.readbits(b, bp, 2); if code == 3 then {assign(k, "i")} = true elseif code == 1 then {assign(k, "i")} = false` .. (if safe then ' elseif code == 2 then ctx.depth -= 1; error("Ion.soa: non-canonical opt_bool", 0)' else "") .. " end; bp += 2")
			table.insert(body, "\t\t\tend")
			table.insert(body, "\t\t\tpos += obBytes")
			table.insert(body, "\t\tend")
		end

		-- 2) Non-bool bit columns
		for _, s in obFields do
			local k = s.key
			local bw = s.bitWidth
			if asColsOut then
				table.insert(body, `\t\tlocal {colVarByKey[k]} = table.create(n)`)
			end
			table.insert(body, "\t\tdo")
			table.insert(body, `\t\t\tlocal tb = (n * {bw} + 7) // 8; local tail = (n * {bw}) % 8`)
			if safe then
				table.insert(body, '\t\t\tif pos + tb > ctx.len then ctx.depth -= 1; error("buffer truncated", 0) end')
				table.insert(body, '\t\t\tif tail ~= 0 and bit32.rshift(buffer.readu8(b, pos + tb - 1), tail) ~= 0 then ctx.depth -= 1; error("non-zero padding bits", 0) end')
			end
			table.insert(body, "\t\t\tlocal bp = pos * 8")
			if s.codec.kind == "enum" then
				local _, eVal = h.getEnumVars(ectx, s.codec)
				table.insert(body, "\t\t\tfor i = 1, n do")
				if safe then
					table.insert(body, `\t\t\t\tlocal _ev = {eVal}[buffer.readbits(b, bp, {bw}) + 1]; if _ev == nil then ctx.depth -= 1; error("Ion.soa: invalid enum", 0) end; {assign(k, "i")} = _ev; bp += {bw}`)
				else
					table.insert(body, `\t\t\t\t{assign(k, "i")} = {eVal}[buffer.readbits(b, bp, {bw}) + 1]; bp += {bw}`)
				end
				table.insert(body, "\t\t\tend")
			else
				table.insert(body, `\t\t\tfor i = 1, n do {assign(k, "i")} = buffer.readbits(b, bp, {bw}); bp += {bw} end`)
			end
			table.insert(body, "\t\t\tpos += tb")
			table.insert(body, "\t\tend")
		end

		-- 3) Fixed-width columns
		for _, s in fixedFields do
			local k = s.key
			local fc = s.codec
			local sz = s.byteSize
			local useD = DELTA_INT_KINDS[fc.kind] == true and hasFieldFlag(deltaOpt, k)
			if asColsOut then
				table.insert(body, `\t\tlocal {colVarByKey[k]} = table.create(n)`)
			end
			if useD then
				local bnd = DELTA_INT_BOUNDS[fc.kind]
				table.insert(body, "\t\tdo")
				table.insert(body, "\t\t\tlocal prev = 0")
				if safe then
					table.insert(body, "\t\t\tlocal blen = ctx.len")
					table.insert(body, "\t\t\tfor i = 1, n do")
					table.insert(body, "\t\t\t\tlocal u; u, pos = readVarUintSafe(b, pos, blen); prev += zigzagDecode(u)")
					if bnd ~= nil then
						table.insert(body, `\t\t\t\tif prev < {bnd[1]} or prev > {bnd[2]} then ctx.depth -= 1; error("Ion.soa: delta out of range", 0) end`)
					end
					table.insert(body, `\t\t\t\t{assign(k, "i")} = prev`)
					table.insert(body, "\t\t\tend")
				else
					table.insert(body, `\t\t\tfor i = 1, n do local _u = buffer.readu8(b, pos); if _u < 128 then pos += 1; prev += if bit32.btest(_u, 1) then -bit32.rshift(_u + 1, 1) else bit32.rshift(_u, 1) else _u, pos = readVarUint(b, pos); prev += zigzagDecode(_u) end; {assign(k, "i")} = prev end`)
				end
				table.insert(body, "\t\tend")
			else
				if safe then
					table.insert(body, `\t\tif pos + n * {sz} > ctx.len then ctx.depth -= 1; error("buffer truncated", 0) end`)
				end
				table.insert(body, "\t\tfor i = 1, n do")
				if h.canInlineFixed(fc) then
					h.emitFixedReadAssign(body, "\t\t\t", fc, assign(k, "i"), "b", "pos", safe)
				else
					local ref = ectx.refVars[fc.signature]
					if safe then
						table.insert(body, `\t\t\tlocal _v = {ref}.readSafeAt(b, pos, ctx); if _v == nil then ctx.depth -= 1; return _sfail(ctx, ctx.err or "malformed SoA field") end; {assign(k, "i")} = _v`)
					else
						table.insert(body, `\t\t\t{assign(k, "i")} = {ref}.readAt(b, pos)`)
					end
				end
				table.insert(body, `\t\t\tpos += {sz}`)
				table.insert(body, "\t\tend")
			end
		end

		-- 4) Dynamic / Optional columns
		for _, s in dynFields do
			local k = s.key
			if asColsOut then
				table.insert(body, `\t\tlocal {colVarByKey[k]} = table.create(n)`)
			end
			if s.kind == "opt" then
				local inner = s.inner
				if safe then
					table.insert(body, '\t\tif pos + maskBytes > ctx.len then ctx.depth -= 1; error("buffer truncated", 0) end')
					table.insert(body, '\t\tif remBits ~= 0 and bit32.rshift(buffer.readu8(b, pos + maskBytes - 1), remBits) ~= 0 then ctx.depth -= 1; error("non-zero padding bits", 0) end')
				end
				table.insert(body, "\t\tdo")
				table.insert(body, "\t\t\tlocal mStart = pos; pos += maskBytes")
				table.insert(body, "\t\t\tfor i = 1, n do")
				table.insert(body, "\t\t\t\tif bit32.btest(buffer.readu8(b, mStart + (i - 1) // 8), bit32.lshift(1, (i - 1) % 8)) then")
				if inner.kind == "str" then
					h.emitStrRead(body, "\t\t\t\t\t", inner, assign(k, "i"), "b", "pos", safe)
				elseif h.canInlineFixed(inner) then
					local sz = inner.fixedSize
					if safe then
						table.insert(body, `\t\t\t\t\tif pos + {sz} > ctx.len then ctx.depth -= 1; error("buffer truncated", 0) end`)
					end
					h.emitFixedReadAssign(body, "\t\t\t\t\t", inner, assign(k, "i"), "b", "pos", safe)
					table.insert(body, `\t\t\t\t\tpos += {sz}`)
				else
					local ref = ectx.refVars[inner.signature]
					local fn = readMethodFor(inner, safe)
					if safe then
						table.insert(body, `\t\t\t\t\t{assign(k, "i")}, pos = {ref}.{fn}(b, pos, ctx); if pos < 0 then ctx.depth -= 1; return nil, -1 end`)
					else
						table.insert(body, `\t\t\t\t\t{assign(k, "i")}, pos = {ref}.{fn}(b, pos)`)
					end
				end
				table.insert(body, "\t\t\t\tend")
				table.insert(body, "\t\t\tend")
				table.insert(body, "\t\tend")
			else
				local dc = s.codec
				table.insert(body, "\t\tfor i = 1, n do")
				if dc.kind == "str" then
					h.emitStrRead(body, "\t\t\t", dc, assign(k, "i"), "b", "pos", safe)
				else
					local ref = ectx.refVars[dc.signature]
					local fn = readMethodFor(dc, safe)
					if safe then
						table.insert(body, `\t\t\t{assign(k, "i")}, pos = {ref}.{fn}(b, pos, ctx); if pos < 0 then ctx.depth -= 1; return nil, -1 end`)
					else
						table.insert(body, `\t\t\t{assign(k, "i")}, pos = {ref}.{fn}(b, pos)`)
					end
				end
				table.insert(body, "\t\tend")
			end
		end

		if safe then
			table.insert(body, "\t\tctx.depth -= 1")
		end
		if asColsOut then
			local retParts = {}
			for _, k in keys do
				table.insert(retParts, `{keyLit(k)} = {colVarByKey[k]}`)
			end
			table.insert(body, `\t\treturn \{ {table.concat(retParts, ", ")} \}, pos`)
		else
			table.insert(body, "\t\treturn out, pos")
		end
		table.insert(body, "\tend,")
	end

	emitSoARead("read", false, false)
	emitSoARead("readSafe", true, false)
	emitSoARead("readCols", false, true)
	emitSoARead("readColsSafe", true, true)

	-- Zero-row-allocation streaming view reader (readEach)
	table.insert(body, "\treadEach = function(b, pos, fn, ctx)")
	local canStreamDyn = #dynFields == 0 or (#dynFields == 1 and dynFields[1].kind == "opt" and h.canInlineFixed(dynFields[1].inner))
	if canStreamDyn then
		table.insert(body, "\t\tif ctx == nil then")
		h.emitReadPrefix(body, "\t\t\t", pref, "n", "b", "pos", false, maxN)
		table.insert(body, "\t\t\tif n == 0 then return 0, pos end")
		table.insert(body, "\t\t\tlocal maskBytes = (n + 7) // 8")
		for idx = 1, #boolFields do
			table.insert(body, `\t\t\tlocal _bo{idx} = pos; pos += maskBytes`)
		end
		if #optBoolFields > 0 then
			table.insert(body, "\t\t\tlocal obBytes = (n + 3) // 4")
			for idx = 1, #optBoolFields do
				table.insert(body, `\t\t\tlocal _obo{idx} = pos * 8; pos += obBytes`)
			end
		end
		for idx, s in obFields do
			table.insert(body, `\t\t\tlocal _oo{idx} = pos * 8; pos += (n * {s.bitWidth} + 7) // 8`)
		end
		local fixedIsDelta: { [number]: boolean } = {}
		for idx, s in fixedFields do
			local useD = DELTA_INT_KINDS[s.codec.kind] == true and hasFieldFlag(deltaOpt, s.key)
			fixedIsDelta[idx] = useD
			if useD then
				table.insert(body, `\t\t\tlocal _dc{idx} = table.create(n); do local prev = 0; for i = 1, n do local _u = buffer.readu8(b, pos); if _u < 128 then pos += 1; prev += if bit32.btest(_u, 1) then -bit32.rshift(_u + 1, 1) else bit32.rshift(_u, 1) else _u, pos = readVarUint(b, pos); prev += zigzagDecode(_u) end; _dc{idx}[i] = prev end end`)
			else
				table.insert(body, `\t\t\tlocal _fo{idx} = pos; pos += n * {s.byteSize}`)
			end
		end
		local hasOptDyn1 = #dynFields == 1
		if hasOptDyn1 then
			table.insert(body, "\t\t\tlocal _dm1 = pos; pos += maskBytes")
		end
		table.insert(body, `\t\t\tlocal _r = {if tplVar ~= nil then `table.clone({tplVar})` else litSkeleton}`)
		local reNeedBit = #boolFields > 0 or hasOptDyn1
		if reNeedBit then
			local bNames = { "_bOff", "_bMsk" }
			local bVals = { "0", "128" }
			for idx = 1, #boolFields do
				table.insert(bNames, `_bb{idx}`)
				table.insert(bVals, "0")
			end
			if hasOptDyn1 then
				table.insert(bNames, "_bdm1")
				table.insert(bVals, "0")
			end
			table.insert(body, `\t\t\tlocal {table.concat(bNames, ", ")} = {table.concat(bVals, ", ")}`)
		end
		table.insert(body, "\t\t\tfor i = 1, n do")
		if reNeedBit then
			local reloadParts = { "_bMsk = 1" }
			for idx = 1, #boolFields do
				table.insert(reloadParts, `_bb{idx} = buffer.readu8(b, _bo{idx} + _bOff)`)
			end
			if hasOptDyn1 then
				table.insert(reloadParts, "_bdm1 = buffer.readu8(b, _dm1 + _bOff)")
			end
			table.insert(reloadParts, "_bOff += 1")
			table.insert(body, `\t\t\t\t_bMsk *= 2; if _bMsk > 128 then {table.concat(reloadParts, "; ")} end`)
		end
		if #optBoolFields > 0 or #obFields > 0 then
			table.insert(body, "\t\t\t\tlocal idx0 = i - 1")
		end
		for idx, s in boolFields do
			table.insert(body, `\t\t\t\t{prop("_r", s.key)} = bit32.btest(_bb{idx}, _bMsk)`)
		end
		for idx, s in optBoolFields do
			table.insert(body, `\t\t\t\tdo local _cd = buffer.readbits(b, _obo{idx} + idx0 * 2, 2); {prop("_r", s.key)} = if _cd == 3 then true elseif _cd == 1 then false else nil end`)
		end
		for idx, s in obFields do
			local bw = s.bitWidth
			if s.codec.kind == "enum" then
				local _, eVal = h.getEnumVars(ectx, s.codec)
				table.insert(body, `\t\t\t\t{prop("_r", s.key)} = {eVal}[buffer.readbits(b, _oo{idx} + idx0 * {bw}, {bw}) + 1]`)
			else
				table.insert(body, `\t\t\t\t{prop("_r", s.key)} = buffer.readbits(b, _oo{idx} + idx0 * {bw}, {bw})`)
			end
		end
		for idx, s in fixedFields do
			if fixedIsDelta[idx] then
				table.insert(body, `\t\t\t\t{prop("_r", s.key)} = _dc{idx}[i]`)
			else
				local fc = s.codec
				if h.canInlineFixed(fc) then
					h.emitFixedReadAssign(body, "\t\t\t\t", fc, prop("_r", s.key), "b", `_fo{idx}`, false)
				else
					local ref = ectx.refVars[fc.signature]
					table.insert(body, `\t\t\t\t{prop("_r", s.key)} = {ref}.readAt(b, _fo{idx})`)
				end
				table.insert(body, `\t\t\t\t_fo{idx} += {s.byteSize}`)
			end
		end
		if hasOptDyn1 then
			local inner = dynFields[1].inner
			table.insert(body, "\t\t\t\tif bit32.btest(_bdm1, _bMsk) then")
			h.emitFixedReadAssign(body, "\t\t\t\t\t", inner, prop("_r", dynFields[1].key), "b", "pos", false)
			table.insert(body, `\t\t\t\t\tpos += {inner.fixedSize}`)
			table.insert(body, `\t\t\t\telse {prop("_r", dynFields[1].key)} = nil end`)
		end
		table.insert(body, "\t\t\t\tfn(i, _r)")
		table.insert(body, "\t\t\tend")
		table.insert(body, "\t\t\treturn n, pos")
		table.insert(body, "\t\tend")
	end
	-- Safe or variable/delta fallback: decode flat columns atomically then stream into 1 scratch row!
	local selfRef = ectx.refVars[c.signature]
	table.insert(body, `\t\tlocal cols, nextP`)
	table.insert(body, `\t\tif ctx ~= nil then`)
	table.insert(body, `\t\t\tcols, nextP = {selfRef}.readColsSafe(b, pos, ctx)`)
	table.insert(body, `\t\t\tif nextP < 0 or cols == nil then return -1, -1 end`)
	table.insert(body, `\t\t\tif ctx.exact and nextP ~= ctx.len then local _msg = "trailing bytes: read " .. nextP .. " of " .. ctx.len; if ctx.noThrow then ctx.err = _msg; return -1, -1 end; error(_msg, 0) end`)
	table.insert(body, `\t\telse`)
	table.insert(body, `\t\t\tcols, nextP = {selfRef}.readCols(b, pos)`)
	table.insert(body, `\t\tend`)
	local nExpr = if pref == "u8" then "buffer.readu8(b, pos)" elseif pref == "u16" then "buffer.readu16(b, pos)" else "(readVarUint(b, pos))"
	table.insert(body, `\t\tlocal n = {nExpr}; if n == 0 then return 0, nextP end`)
	table.insert(body, `\t\tlocal _r = {if tplVar ~= nil then `table.clone({tplVar})` else litSkeleton}`)
	for idx, k in keys do
		table.insert(body, `\t\tlocal _c{idx} = {prop("cols", k)}`)
	end
	table.insert(body, "\t\tfor i = 1, n do")
	for idx, k in keys do
		table.insert(body, `\t\t\t{prop("_r", k)} = _c{idx}[i]`)
	end
	table.insert(body, "\t\t\tfn(i, _r)")
	table.insert(body, "\t\tend")
	table.insert(body, "\t\treturn n, nextP")
	table.insert(body, "\tend,")
end

-- Helper to emit inline struct delta write + apply functions for reuse by both struct and keyedArray deltas.
local function emitStructDeltaFns(ectx: any, lines: { string }, ind: string, structCodec: any, eps: number, wName: string, aName: string, h: GenHelpers)
	local plan = structCodec._plan
	local keys: { string } = plan.keys
	local nFields = #keys
	local codecByKey: { [string]: any } = {}
	for _, s in plan.bitFields do
		codecByKey[s.key] = s.codec
	end
	for _, s in plan.fixedFields do
		codecByKey[s.key] = s.codec
	end
	for _, s in plan.dynFields do
		codecByKey[s.key] = s.codec
	end
	local maskBytes = math.ceil(nFields / 8)
	local useReg = maskBytes > 0 and maskBytes <= 4
	local tailBits = nFields % 8

	local function isScalarCodec(fc: any): boolean
		local isTableFixed = fc.kind == "struct" or fc.kind == "fixedArray"
		local isOptScalar = fc.kind == "opt" and fc.inner ~= nil and fc.inner.fixedSize ~= nil and fc.inner.kind ~= "struct" and fc.inner.kind ~= "fixedArray"
		return (fc.fixedSize ~= nil and not isTableFixed) or isOptScalar
	end

	-- Emit inline writeDelta
	table.insert(lines, `{ind}local function {wName}(w, base, cur, checked)`)
	if maskBytes == 0 then
		table.insert(lines, `{ind}end`)
	else
		table.insert(lines, `{ind}\tlocal mStart = w.pos; local _mb = ensure(w, {maskBytes})`)
		if not useReg then
			table.insert(lines, `{ind}\tbuffer.fill(_mb, mStart, 0, {maskBytes})`)
		end
		table.insert(lines, `{ind}\tw.pos = mStart + {maskBytes}`)
		if useReg then
			table.insert(lines, `{ind}\tlocal _mask = 0`)
		end
		for i = 1, nFields do
			local k = keys[i]
			local fc = codecByKey[k]
			local bvExpr = prop("base", k)
			local cvExpr = prop("cur", k)
			local cmpExpr: string
			if eps == 0 and isScalarCodec(fc) then
				cmpExpr = "_bv ~= _cv"
			elseif eps > 0 and (fc.kind == "f32" or fc.kind == "f64" or fc.kind == "f16") then
				cmpExpr = `math.abs(_bv - _cv) > {eps}`
			else
				cmpExpr = `not valuesEqual(_bv, _cv, {eps})`
			end
			table.insert(lines, `{ind}\tdo local _bv, _cv = {bvExpr}, {cvExpr}; if {cmpExpr} then`)
			if useReg then
				table.insert(lines, `{ind}\t\t_mask += {bit32.lshift(1, i - 1)}`)
			else
				local byteOff = (i - 1) // 8
				local bitM = bit32.lshift(1, (i - 1) % 8)
				table.insert(lines, `{ind}\t\tbuffer.writeu8(w.buf, mStart + {byteOff}, bit32.bor(buffer.readu8(w.buf, mStart + {byteOff}), {bitM}))`)
			end
			if h.canInlineFixed(fc) then
				local sz = fc.fixedSize
				table.insert(lines, `{ind}\t\tlocal _fb = if w.pos + {sz} <= w.cap then w.buf else ensure(w, {sz})`)
				table.insert(lines, `{ind}\t\tif checked then`)
				h.emitFixedWrite(lines, ind .. "\t\t\t", fc, "_fb", "w.pos", "_cv", true)
				table.insert(lines, `{ind}\t\telse`)
				h.emitFixedWrite(lines, ind .. "\t\t\t", fc, "_fb", "w.pos", "_cv", false)
				table.insert(lines, `{ind}\t\tend`)
				table.insert(lines, `{ind}\t\tw.pos += {sz}`)
			elseif fc.kind == "str" then
				table.insert(lines, `{ind}\t\tif checked then`)
				h.emitStrWrite(lines, ind .. "\t\t\t", fc, "w", "_cv", true)
				table.insert(lines, `{ind}\t\telse`)
				h.emitStrWrite(lines, ind .. "\t\t\t", fc, "w", "_cv", false)
				table.insert(lines, `{ind}\t\tend`)
			elseif fc.kind == "enum" then
				local eMap = h.getEnumVars(ectx, fc)
				local eSz = if #fc.enumValues <= 256 then 1 else 2
				local eWrite = if eSz == 1 then "buffer.writeu8" else "buffer.writeu16"
				table.insert(lines, `{ind}\t\tlocal _ei = {eMap}[_cv]; if _ei == nil then error("Ion.delta: invalid enum", 0) end; local _eb = if w.pos + {eSz} <= w.cap then w.buf else ensure(w, {eSz}); {eWrite}(_eb, w.pos, _ei); w.pos += {eSz}`)
			else
				local ref = ectx.refVars[fc.signature]
				table.insert(lines, `{ind}\t\tif checked then {ref}.writeChecked(w, _cv) else {ref}.write(w, _cv) end`)
			end
			table.insert(lines, `{ind}\tend end`)
		end
		if useReg then
			h.emitHdrWrite(lines, ind .. "\t", "w.buf", "mStart", maskBytes, "_mask")
			table.insert(lines, `{ind}\treturn _mask ~= 0`)
		else
			table.insert(lines, `{ind}\treturn w.pos ~= mStart + {maskBytes}`)
		end
		table.insert(lines, `{ind}end`)
	end

	-- Emit inline applyDelta (supports ctx.noThrow sentinel for zero-pcall decodeSafe!)
	local function dFail(msg: string): string
		return `ctx.depth -= 1; return _sfail(ctx, {string.format("%q", msg)})`
	end
	table.insert(lines, `{ind}local function {aName}(base, b, pos, ctx)`)
	if maskBytes == 0 then
		table.insert(lines, `{ind}\treturn base, pos`)
		table.insert(lines, `{ind}end`)
		return
	end
	table.insert(lines, `{ind}\tlocal safe = ctx ~= nil`)
	table.insert(lines, `{ind}\tif safe then if pos + {maskBytes} > ctx.len then return _sfail(ctx, "buffer truncated") end; ctx.depth += 1; if ctx.depth > ctx.maxDepth then ctx.depth -= 1; return _sfail(ctx, "nesting depth exceeded") end end`)
	if useReg then
		table.insert(lines, `{ind}\tlocal _mask = {h.hdrReadExpr("b", "pos", maskBytes)}`)
		if tailBits ~= 0 then
			table.insert(lines, `{ind}\tif safe and bit32.rshift(_mask, {nFields}) ~= 0 then ctx.depth -= 1; return _sfail(ctx, "non-zero padding bits") end`)
		end
		table.insert(lines, `{ind}\tlocal p = pos + {maskBytes}`)
		table.insert(lines, `{ind}\tif _mask == 0 then if safe then ctx.depth -= 1 end; return base, p end`)
	else
		if tailBits ~= 0 then
			table.insert(lines, `{ind}\tif safe and bit32.rshift(buffer.readu8(b, pos + {maskBytes - 1}), {tailBits}) ~= 0 then ctx.depth -= 1; return _sfail(ctx, "non-zero padding bits") end`)
		end
		table.insert(lines, `{ind}\tlocal p = pos + {maskBytes}`)
		table.insert(lines, `{ind}\tlocal _anyChanged = false; for _mi = 0, {maskBytes - 1} do if buffer.readu8(b, pos + _mi) ~= 0 then _anyChanged = true; break end end`)
		table.insert(lines, `{ind}\tif not _anyChanged then if safe then ctx.depth -= 1 end; return base, p end`)
	end
	table.insert(lines, `{ind}\tlocal target = table.clone(base)`)
	for i = 1, nFields do
		local k = keys[i]
		local fc = codecByKey[k]
		local cond = if useReg then `bit32.btest(_mask, {bit32.lshift(1, i - 1)})` else `bit32.btest(buffer.readu8(b, pos + {(i - 1) // 8}), {bit32.lshift(1, (i - 1) % 8)})`
		table.insert(lines, `{ind}\tif {cond} then`)
		if h.canInlineFixed(fc) then
			local sz = fc.fixedSize
			table.insert(lines, `{ind}\t\tif safe then if p + {sz} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
			h.emitFixedReadAssign(lines, ind .. "\t\t\t", fc, prop("target", k), "b", "p", true, dFail)
			table.insert(lines, `{ind}\t\telse`)
			h.emitFixedReadAssign(lines, ind .. "\t\t\t", fc, prop("target", k), "b", "p", false)
			table.insert(lines, `{ind}\t\tend; p += {sz}`)
		elseif fc.kind == "str" then
			table.insert(lines, `{ind}\t\tif safe then`)
			h.emitStrRead(lines, ind .. "\t\t\t", fc, prop("target", k), "b", "p", true, dFail)
			table.insert(lines, `{ind}\t\telse`)
			h.emitStrRead(lines, ind .. "\t\t\t", fc, prop("target", k), "b", "p", false)
			table.insert(lines, `{ind}\t\tend`)
		elseif fc.kind == "enum" then
			local _, eVal = h.getEnumVars(ectx, fc)
			local eSz = if #fc.enumValues <= 256 then 1 else 2
			local eRead = if eSz == 1 then "buffer.readu8" else "buffer.readu16"
			table.insert(lines, `{ind}\t\tif safe and p + {eSz} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
			table.insert(lines, `{ind}\t\tlocal _ev = {eVal}[{eRead}(b, p) + 1]; if safe and _ev == nil then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: invalid enum") end; {prop("target", k)} = _ev; p += {eSz}`)
		else
			local ref = ectx.refVars[fc.signature]
			local rSafe = readMethodFor(fc, true)
			local rFast = readMethodFor(fc, false)
			table.insert(lines, `{ind}\t\tif safe then {prop("target", k)}, p = {ref}.{rSafe}(b, p, ctx); if p < 0 then ctx.depth -= 1; return _sfail(ctx, ctx.err or "malformed delta field") end else {prop("target", k)}, p = {ref}.{rFast}(b, p) end`)
		end
		table.insert(lines, `{ind}\tend`)
	end
	table.insert(lines, `{ind}\tif safe then ctx.depth -= 1 end`)
	table.insert(lines, `{ind}\treturn target, p`)
	table.insert(lines, `{ind}end`)
end

local function isStructNoThrowDelta(structCodec: any, h: GenHelpers): boolean
	local plan = structCodec._plan
	if plan == nil then
		return false
	end
	for _, s in plan.bitFields do
		if not h.canInlineFixed(s.codec) and s.codec.kind ~= "enum" and s.codec.noThrowSafe ~= true then
			return false
		end
	end
	for _, s in plan.fixedFields do
		if not h.canInlineFixed(s.codec) and s.codec.kind ~= "enum" and s.codec.noThrowSafe ~= true then
			return false
		end
	end
	for _, s in plan.dynFields do
		local fc = s.codec
		if not h.canInlineFixed(fc) and fc.kind ~= "str" and fc.kind ~= "enum" and fc.noThrowSafe ~= true then
			return false
		end
	end
	return true
end

function M.emitDelta(ectx: any, body: { string }, c: any, h: GenHelpers)
	local dPlan = c._plan
	local target = dPlan.target
	local eps: number = dPlan.epsilon or 0
	table.insert(body, `\tepsilon = {eps},`)

	if target.kind == "struct" then
		local fnLines: { string } = {}
		emitStructDeltaFns(ectx, fnLines, "", target, eps, `_dw{ectx.refId}`, `_da{ectx.refId}`, h)
		table.insert(ectx.helpers, table.concat(fnLines, "\n"))
		if isStructNoThrowDelta(target, h) then
			table.insert(body, "\tnoThrowSafe = true,")
		end
		table.insert(body, `\twriteDelta = _dw{ectx.refId},`)
		table.insert(body, `\tapplyDelta = _da{ectx.refId},`)
	elseif target.kind == "keyedArray" then
		local elem = target.elem
		local elemPlan = elem._plan
		local keyField: string = target.keyField
		table.insert(body, `\tkeyField = {string.format("%q", keyField)},`)
		local maxCount: number? = target.maxCount
		local elemRef = ectx.refVars[elem.signature]
		local keyCodec: any = findKeyCodec(elemPlan, keyField)
		local dwElem = `_dwE{ectx.refId}`
		local daElem = `_daE{ectx.refId}`
		local fnLines: { string } = {}
		emitStructDeltaFns(ectx, fnLines, "", elem, eps, dwElem, daElem, h)
		table.insert(ectx.helpers, table.concat(fnLines, "\n"))

		-- Emit direct field-by-field struct equality helper (avoids pairs() loops on every entity)
		local eqElem = `_eqE{ectx.refId}`
		do
			local codecByKey: { [string]: any } = {}
			for _, s in elemPlan.bitFields do
				codecByKey[s.key] = s.codec
			end
			for _, s in elemPlan.fixedFields do
				codecByKey[s.key] = s.codec
			end
			for _, s in elemPlan.dynFields do
				codecByKey[s.key] = s.codec
			end
			table.insert(ectx.helpers, `local function {eqElem}(a, b)`)
			for _, k in elemPlan.keys do
				local fc = codecByKey[k]
				local isTableFixed = fc.kind == "struct" or fc.kind == "fixedArray"
				local isOptScalar = fc.kind == "opt" and fc.inner ~= nil and fc.inner.fixedSize ~= nil and fc.inner.kind ~= "struct" and fc.inner.kind ~= "fixedArray"
				local isScalar = (fc.fixedSize ~= nil and not isTableFixed) or isOptScalar or fc.kind == "str" or fc.kind == "enum"
				local ka, kb = prop("a", k), prop("b", k)
				if eps == 0 and isScalar then
					table.insert(ectx.helpers, `\tif {ka} ~= {kb} and ({ka} == {ka} or {kb} == {kb}) then return false end`)
				elseif eps > 0 and (fc.kind == "f32" or fc.kind == "f64" or fc.kind == "f16") then
					table.insert(ectx.helpers, `\tdo local _va, _vb = {ka}, {kb}; if _va ~= _vb and not (_va ~= _va and _vb ~= _vb) and math.abs(_va - _vb) > {eps} then return false end end`)
				else
					table.insert(ectx.helpers, `\tif not valuesEqual({ka}, {kb}, {eps}) then return false end`)
				end
			end
			table.insert(ectx.helpers, "\treturn true")
			table.insert(ectx.helpers, "end")
		end

		local kInline = h.canInlineFixed(keyCodec)
		local kSz = keyCodec.fixedSize

		-- Single-pass streaming aligned-order writeDelta (zero chIdx allocation, single field diff pass!)
		if isStructNoThrowDelta(elem, h) and (kInline or keyCodec.noThrowSafe == true) and elem.noThrowSafe == true then
			table.insert(body, "\tnoThrowSafe = true,")
		end
		table.insert(body, "\twriteDelta = function(w, base, cur, checked)")
		table.insert(body, "\t\tlocal nBase, nCur = #base, #cur")
		if maxCount ~= nil then
			table.insert(body, `\t\tif checked and nCur > {maxCount} then error("Ion.delta: keyedArray length exceeded", 0) end`)
		end
		table.insert(body, "\t\tif nBase == nCur then")
		table.insert(body, "\t\t\tlocal _startPos = w.pos")
		table.insert(body, "\t\t\tif _startPos + 2 > w.cap then ensure(w, 2) end")
		table.insert(body, "\t\t\tw.pos = _startPos + 2")
		table.insert(body, "\t\t\tlocal aligned = true; local nc = 0")
		table.insert(body, "\t\t\tfor i = 1, nCur do")
		table.insert(body, "\t\t\t\tlocal bRow, cRow = base[i], cur[i]")
		table.insert(body, "\t\t\t\tif bRow ~= cRow then")
		table.insert(body, `\t\t\t\t\tlocal k = {prop("cRow", keyField)}`)
		table.insert(body, `\t\t\t\t\tif {prop("bRow", keyField)} ~= k then w.pos = _startPos; aligned = false; break end`)
		table.insert(body, "\t\t\t\t\tlocal _entStart = w.pos")
		if kInline then
			table.insert(body, `\t\t\t\t\tlocal _kb = if _entStart + {kSz} <= w.cap then w.buf else ensure(w, {kSz})`)
			table.insert(body, "\t\t\t\t\tif checked then")
			h.emitFixedWrite(body, "\t\t\t\t\t\t", keyCodec, "_kb", "_entStart", "k", true)
			table.insert(body, "\t\t\t\t\telse")
			h.emitFixedWrite(body, "\t\t\t\t\t\t", keyCodec, "_kb", "_entStart", "k", false)
			table.insert(body, "\t\t\t\t\tend")
			table.insert(body, `\t\t\t\t\tw.pos = _entStart + {kSz}`)
		else
			local kRef = ectx.refVars[keyCodec.signature]
			table.insert(body, `\t\t\t\t\tif checked then {kRef}.writeChecked(w, k) else {kRef}.write(w, k) end`)
		end
		table.insert(body, `\t\t\t\t\tif {dwElem}(w, bRow, cRow, checked) then nc += 1 else w.pos = _entStart end`)
		table.insert(body, "\t\t\t\tend")
		table.insert(body, "\t\t\tend")
		table.insert(body, "\t\t\tif aligned then")
		table.insert(body, "\t\t\t\tif nc == 0 then buffer.writeu8(w.buf, _startPos, 0); w.pos = _startPos + 1; return end")
		table.insert(body, "\t\t\t\tif nc < 128 then buffer.writeu8(w.buf, _startPos, 1); buffer.writeu8(w.buf, _startPos + 1, nc); return end")
		table.insert(body, "\t\t\t\tlocal _vLen = if nc < 16384 then 2 elseif nc < 2097152 then 3 else 4")
		table.insert(body, "\t\t\t\tlocal _extra = _vLen - 1; local _payLen = w.pos - (_startPos + 2)")
		table.insert(body, "\t\t\t\tlocal _fb = ensure(w, _extra)")
		table.insert(body, "\t\t\t\tbuffer.copy(_fb, _startPos + 1 + _vLen, _fb, _startPos + 2, _payLen)")
		table.insert(body, "\t\t\t\tbuffer.writeu8(_fb, _startPos, 1); writeVarUint(_fb, _startPos + 1, nc); w.pos += _extra; return")
		table.insert(body, "\t\t\tend")
		table.insert(body, "\t\tend")
		-- General path
		table.insert(body, "\t\tlocal baseByKey = {}")
		table.insert(body, `\t\tfor i = 1, nBase do baseByKey[{prop("base[i]", keyField)}] = i end`)
		table.insert(body, "\t\tlocal chIdx, addRows, seen = {}, {}, {}; local nc, na = 0, 0")
		table.insert(body, "\t\tfor i = 1, nCur do")
		table.insert(body, `\t\t\tlocal row = cur[i]; local k = {prop("row", keyField)}; seen[k] = true; local bi = baseByKey[k]`)
		table.insert(body, `\t\t\tif bi == nil then na += 1; addRows[na] = row elseif base[bi] ~= row and not {eqElem}(base[bi], row) then nc += 1; chIdx[nc] = i end`)
		table.insert(body, "\t\tend")
		table.insert(body, "\t\tlocal remKeys = {}; local nr = 0")
		table.insert(body, `\t\tfor i = 1, nBase do local k = {prop("base[i]", keyField)}; if not seen[k] then nr += 1; remKeys[nr] = k end end`)
		table.insert(body, "\t\tlocal flags = (if nc > 0 then 1 else 0) + (if na > 0 then 2 else 0) + (if nr > 0 then 4 else 0)")
		table.insert(body, "\t\tlocal b = ensure(w, 1); buffer.writeu8(b, w.pos, flags); w.pos += 1")
		table.insert(body, "\t\tif nc > 0 then")
		table.insert(body, "\t\t\tb = ensure(w, 8); w.pos = writeVarUint(b, w.pos, nc)")
		table.insert(body, `\t\t\tfor j = 1, nc do local row = cur[chIdx[j]]; local k = {prop("row", keyField)}; local bRow = base[baseByKey[k]]`)
		if kInline then
			table.insert(body, `\t\t\t\tlocal _kb = if w.pos + {kSz} <= w.cap then w.buf else ensure(w, {kSz})`)
			table.insert(body, "\t\t\t\tif checked then")
			h.emitFixedWrite(body, "\t\t\t\t\t", keyCodec, "_kb", "w.pos", "k", true)
			table.insert(body, "\t\t\t\telse")
			h.emitFixedWrite(body, "\t\t\t\t\t", keyCodec, "_kb", "w.pos", "k", false)
			table.insert(body, `\t\t\t\tend; w.pos += {kSz}`)
		else
			local kRef = ectx.refVars[keyCodec.signature]
			table.insert(body, `\t\t\t\tif checked then {kRef}.writeChecked(w, k) else {kRef}.write(w, k) end`)
		end
		table.insert(body, `\t\t\t\t{dwElem}(w, bRow, row, checked)`)
		table.insert(body, "\t\t\tend")
		table.insert(body, "\t\tend")
		table.insert(body, "\t\tif na > 0 then")
		table.insert(body, "\t\t\tb = ensure(w, 8); w.pos = writeVarUint(b, w.pos, na)")
		table.insert(body, `\t\t\tfor j = 1, na do if checked then {elemRef}.writeChecked(w, addRows[j]) else {elemRef}.write(w, addRows[j]) end end`)
		table.insert(body, "\t\tend")
		table.insert(body, "\t\tif nr > 0 then")
		table.insert(body, "\t\t\tb = ensure(w, 8); w.pos = writeVarUint(b, w.pos, nr)")
		table.insert(body, "\t\t\tfor j = 1, nr do local k = remKeys[j]")
		if kInline then
			table.insert(body, `\t\t\t\tlocal _kb = if w.pos + {kSz} <= w.cap then w.buf else ensure(w, {kSz})`)
			table.insert(body, "\t\t\t\tif checked then")
			h.emitFixedWrite(body, "\t\t\t\t\t", keyCodec, "_kb", "w.pos", "k", true)
			table.insert(body, "\t\t\t\telse")
			h.emitFixedWrite(body, "\t\t\t\t\t", keyCodec, "_kb", "w.pos", "k", false)
			table.insert(body, `\t\t\t\tend; w.pos += {kSz}`)
		else
			local kRef = ectx.refVars[keyCodec.signature]
			table.insert(body, `\t\t\t\tif checked then {kRef}.writeChecked(w, k) else {kRef}.write(w, k) end`)
		end
		table.insert(body, "\t\t\tend")
		table.insert(body, "\t\tend")
		table.insert(body, "\tend,")

		-- applyDelta (pooled seenPatch + zero-pcall ctx.noThrow sentinel support!)
		local function kaFail(msg: string): string
			return `ctx.depth -= 1; return _sfail(ctx, {string.format("%q", msg)})`
		end
		local function kaSeenFail(msg: string): string
			return `if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; ctx.depth -= 1; return _sfail(ctx, {string.format("%q", msg)})`
		end
		table.insert(body, "\tapplyDelta = function(base, b, pos, ctx)")
		table.insert(body, "\t\tlocal safe = ctx ~= nil")
		table.insert(body, '\t\tif safe then if pos + 1 > ctx.len then return _sfail(ctx, "buffer truncated") end; ctx.depth += 1; if ctx.depth > ctx.maxDepth then ctx.depth -= 1; return _sfail(ctx, "nesting depth exceeded") end end')
		table.insert(body, '\t\tlocal flags = buffer.readu8(b, pos); if safe and flags > 7 then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: invalid keyedArray flags") end')
		table.insert(body, "\t\tlocal p = pos + 1; if flags == 0 then if safe then ctx.depth -= 1 end; return base, p end")
		table.insert(body, "\t\tlocal out = table.clone(base); local nOut = #out; local idxByKey = nil")
		table.insert(body, "\t\tif flags ~= 1 then")
		table.insert(body, "\t\t\tidxByKey = {}")
		table.insert(body, `\t\t\tfor i = 1, nOut do idxByKey[{prop("out[i]", keyField)}] = i end`)
		table.insert(body, "\t\tend")
		local elemMinBits = elem.minBits or (h.minBytesForCodec(elem) * 8)
		local keyMinBits = keyCodec.minBits or (h.minBytesForCodec(keyCodec) * 8)
		table.insert(body, "\t\tif bit32.btest(flags, 1) then")
		table.insert(body, '\t\t\tlocal nc; if safe then nc, p = readVarUintSafeS(b, p, ctx.len); if p < 0 or nc > ctx.itemsLeft or p + nc > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end; ctx.itemsLeft -= nc else nc, p = readVarUint(b, p) end')
		table.insert(body, "\t\t\tlocal scan = 1; local seenPatch = nil; local _bSeen = false")
		table.insert(body, "\t\t\tif safe and nc > 1 then if not _deltaSeenInUse then _deltaSeenInUse = true; _bSeen = true; table.clear(_deltaSeenPool); seenPatch = _deltaSeenPool else seenPatch = {} end end")
		table.insert(body, "\t\t\tfor _ = 1, nc do")
		table.insert(body, "\t\t\t\tlocal k")
		if kInline then
			table.insert(body, `\t\t\t\tif safe then if p + {kSz} > ctx.len then if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
			h.emitFixedReadAssign(body, "\t\t\t\t\t", keyCodec, "k", "b", "p", true, kaSeenFail)
			table.insert(body, "\t\t\t\telse")
			h.emitFixedReadAssign(body, "\t\t\t\t\t", keyCodec, "k", "b", "p", false)
			table.insert(body, `\t\t\t\tend; p += {kSz}`)
		else
			local kRef = ectx.refVars[keyCodec.signature]
			table.insert(body, `\t\t\t\tif safe then k, p = {kRef}.readSafe(b, p, ctx); if p < 0 then if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; ctx.depth -= 1; return _sfail(ctx, ctx.err or "Ion.delta: invalid key") end else k, p = {kRef}.read(b, p) end`)
		end
		table.insert(body, '\t\t\t\tif safe and (k == nil or k ~= k) then if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; ctx.depth -= 1; return _sfail(ctx, "Ion.delta: invalid key") end')
		table.insert(body, '\t\t\t\tif seenPatch ~= nil then if seenPatch[k] then if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; ctx.depth -= 1; return _sfail(ctx, "Ion.delta: duplicate patch key") end; seenPatch[k] = true end')
		table.insert(body, "\t\t\t\tlocal idx")
		table.insert(body, "\t\t\t\tif idxByKey ~= nil then")
		table.insert(body, "\t\t\t\t\tidx = idxByKey[k]")
		table.insert(body, "\t\t\t\telse")
		table.insert(body, `\t\t\t\t\twhile scan <= nOut do if {prop("out[scan]", keyField)} == k then idx = scan; scan += 1; break end; scan += 1 end`)
		table.insert(body, `\t\t\t\t\tif idx == nil then idxByKey = \{}; for i = 1, nOut do idxByKey[{prop("out[i]", keyField)}] = i end; idx = idxByKey[k] end`)
		table.insert(body, "\t\t\t\tend")
		table.insert(body, '\t\t\t\tif idx == nil then if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; if safe then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: patch key not in baseline") end; error("Ion.delta: patch key not in baseline", 0) end')
		table.insert(body, `\t\t\t\tlocal _patched; _patched, p = {daElem}(out[idx], b, p, ctx)`)
		table.insert(body, '\t\t\t\tif safe and p < 0 then if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; ctx.depth -= 1; return _sfail(ctx, ctx.err or "malformed delta patch") end')
		table.insert(body, `\t\t\t\tout[idx] = _patched`)
		table.insert(body, `\t\t\t\tif safe and {prop("_patched", keyField)} ~= k then if _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end; ctx.depth -= 1; return _sfail(ctx, "Ion.delta: patch mutated keyField") end`)
		table.insert(body, "\t\t\tend")
		table.insert(body, "\t\t\tif _bSeen then table.clear(_deltaSeenPool); _deltaSeenInUse = false end")
		table.insert(body, "\t\tend")
		table.insert(body, "\t\tif bit32.btest(flags, 2) then")
		local naMaxCheck = if maxCount ~= nil then ` if na > {maxCount} then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: keyedArray additions exceed maxCount") end;` else ""
		table.insert(body, `\t\t\tlocal na; if safe then na, p = readVarUintSafeS(b, p, ctx.len); if p < 0 then ctx.depth -= 1; return _sfail(ctx, "truncated varint") end;{naMaxCheck} if na > ctx.itemsLeft or na * {elemMinBits} > (ctx.len - p) * 8 then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end; ctx.itemsLeft -= na else na, p = readVarUint(b, p) end`)
		table.insert(body, "\t\t\tfor _ = 1, na do")
		table.insert(body, `\t\t\t\tlocal row; if safe then row, p = {elemRef}.readSafe(b, p, ctx); if p < 0 then ctx.depth -= 1; return _sfail(ctx, ctx.err or "Ion.delta: invalid row") end else row, p = {elemRef}.read(b, p) end`)
		table.insert(body, `\t\t\t\tlocal k = {prop("row", keyField)}; if safe and (k == nil or k ~= k) then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: invalid key") end`)
		table.insert(body, '\t\t\t\tlocal existing = idxByKey[k]; if existing ~= nil then if safe then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: duplicate keyedArray add key") end; out[existing] = row else local ni = #out + 1; out[ni] = row; idxByKey[k] = ni end')
		table.insert(body, "\t\t\tend")
		table.insert(body, "\t\tend")
		table.insert(body, "\t\tif bit32.btest(flags, 4) then")
		table.insert(body, `\t\t\tlocal nr; if safe then nr, p = readVarUintSafeS(b, p, ctx.len); if p < 0 or nr > ctx.itemsLeft or nr * {keyMinBits} > (ctx.len - p) * 8 then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end; ctx.itemsLeft -= nr else nr, p = readVarUint(b, p) end`)
		table.insert(body, "\t\t\tlocal removed = {}")
		table.insert(body, "\t\t\tfor _ = 1, nr do")
		table.insert(body, "\t\t\t\tlocal k")
		if kInline then
			table.insert(body, `\t\t\t\tif safe then if p + {kSz} > ctx.len then ctx.depth -= 1; return _sfail(ctx, "buffer truncated") end`)
			h.emitFixedReadAssign(body, "\t\t\t\t\t", keyCodec, "k", "b", "p", true, kaFail)
			table.insert(body, "\t\t\t\telse")
			h.emitFixedReadAssign(body, "\t\t\t\t\t", keyCodec, "k", "b", "p", false)
			table.insert(body, `\t\t\t\tend; p += {kSz}`)
		else
			local kRef = ectx.refVars[keyCodec.signature]
			table.insert(body, `\t\t\t\tif safe then k, p = {kRef}.readSafe(b, p, ctx); if p < 0 then ctx.depth -= 1; return _sfail(ctx, ctx.err or "Ion.delta: invalid key") end else k, p = {kRef}.read(b, p) end`)
		end
		table.insert(body, '\t\t\t\tif safe and (k == nil or k ~= k) then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: invalid key") end')
		table.insert(body, "\t\t\t\tremoved[k] = true")
		table.insert(body, "\t\t\tend")
		table.insert(body, `\t\t\tlocal kept = \{}; local nk = 0; for i = 1, #out do local r = out[i]; if not removed[{prop("r", keyField)}] then nk += 1; kept[nk] = r end end; out = kept`)
		table.insert(body, "\t\tend")
		if maxCount ~= nil then
			table.insert(body, `\t\tif safe and #out > {maxCount} then ctx.depth -= 1; return _sfail(ctx, "Ion.delta: keyedArray result exceeds maxCount") end`)
		end
		table.insert(body, "\t\tif safe then ctx.depth -= 1 end")
		table.insert(body, "\t\treturn out, p")
		table.insert(body, "\tend,")
	elseif target.kind == "map" then
		local kRef = ectx.refVars[target.keyCodec.signature]
		local vRef = ectx.refVars[target.valCodec.signature]
		local maxCount: number? = target.maxCount
		table.insert(body, "\twriteDelta = function(w, base, cur, checked)")
		table.insert(body, "\t\tlocal upK, upV, delK = {}, {}, {}; local nu, nd, curCount = 0, 0, 0")
		table.insert(body, `\t\tfor k, cv in cur do curCount += 1; if base[k] == nil or not valuesEqual(base[k], cv, {eps}) then nu += 1; upK[nu], upV[nu] = k, cv end end`)
		if maxCount ~= nil then
			table.insert(body, `\t\tif checked and curCount > {maxCount} then error("Ion.delta: map entry count exceeded", 0) end`)
		end
		table.insert(body, "\t\tfor k in base do if cur[k] == nil then nd += 1; delK[nd] = k end end")
		table.insert(body, "\t\tlocal flags = (if nu > 0 then 1 else 0) + (if nd > 0 then 2 else 0)")
		table.insert(body, "\t\tlocal b = ensure(w, 1); buffer.writeu8(b, w.pos, flags); w.pos += 1")
		table.insert(body, "\t\tif nu > 0 then")
		table.insert(body, "\t\t\tb = ensure(w, 8); w.pos = writeVarUint(b, w.pos, nu)")
		table.insert(body, `\t\t\tfor i = 1, nu do if checked then {kRef}.writeChecked(w, upK[i]); {vRef}.writeChecked(w, upV[i]) else {kRef}.write(w, upK[i]); {vRef}.write(w, upV[i]) end end`)
		table.insert(body, "\t\tend")
		table.insert(body, "\t\tif nd > 0 then")
		table.insert(body, "\t\t\tb = ensure(w, 8); w.pos = writeVarUint(b, w.pos, nd)")
		table.insert(body, `\t\t\tfor i = 1, nd do if checked then {kRef}.writeChecked(w, delK[i]) else {kRef}.write(w, delK[i]) end end`)
		table.insert(body, "\t\tend")
		table.insert(body, "\tend,")
		table.insert(body, "\tapplyDelta = function(base, b, pos, ctx)")
		table.insert(body, "\t\tlocal safe = ctx ~= nil")
		table.insert(body, '\t\tif safe then if pos + 1 > ctx.len then error("buffer truncated", 0) end; ctx.depth += 1; if ctx.depth > ctx.maxDepth then error("nesting depth exceeded", 0) end end')
		table.insert(body, '\t\tlocal flags = buffer.readu8(b, pos); if safe and flags > 3 then ctx.depth -= 1; error("Ion.delta: invalid map flags", 0) end')
		table.insert(body, "\t\tlocal p = pos + 1; if flags == 0 then if safe then ctx.depth -= 1 end; return base, p end")
		table.insert(body, "\t\tlocal out = table.clone(base)")
		table.insert(body, "\t\tif bit32.btest(flags, 1) then")
		table.insert(body, '\t\t\tlocal nu; if safe then nu, p = readVarUintSafe(b, p, ctx.len); if nu > ctx.itemsLeft then ctx.depth -= 1; error("item limit exceeded", 0) end; ctx.itemsLeft -= nu else nu, p = readVarUint(b, p) end')
		if maxCount ~= nil then
			table.insert(body, `\t\t\tif safe and nu > {maxCount} then ctx.depth -= 1; error("Ion.delta: map updates exceed maxCount", 0) end`)
		end
		local kReadSafe = readMethodFor(target.keyCodec, true)
		local kReadFast = readMethodFor(target.keyCodec, false)
		local vReadSafe = readMethodFor(target.valCodec, true)
		local vReadFast = readMethodFor(target.valCodec, false)
		table.insert(body, `\t\t\tfor _ = 1, nu do local k, v; if safe then k, p = {kRef}.{kReadSafe}(b, p, ctx); if p < 0 or k == nil or k ~= k then ctx.depth -= 1; error(ctx.err or "Ion.delta: invalid map key", 0) end; v, p = {vRef}.{vReadSafe}(b, p, ctx); if p < 0 then ctx.depth -= 1; error(ctx.err or "Ion.delta: invalid map value", 0) end else k, p = {kRef}.{kReadFast}(b, p); v, p = {vRef}.{vReadFast}(b, p) end; out[k] = v end`)
		table.insert(body, "\t\tend")
		table.insert(body, "\t\tif bit32.btest(flags, 2) then")
		table.insert(body, '\t\t\tlocal nd; if safe then nd, p = readVarUintSafe(b, p, ctx.len); if nd > ctx.itemsLeft then ctx.depth -= 1; error("item limit exceeded", 0) end; ctx.itemsLeft -= nd else nd, p = readVarUint(b, p) end')
		table.insert(body, `\t\t\tfor _ = 1, nd do local k; if safe then k, p = {kRef}.{kReadSafe}(b, p, ctx); if p < 0 or k == nil or k ~= k then ctx.depth -= 1; error(ctx.err or "Ion.delta: invalid map key", 0) end else k, p = {kRef}.{kReadFast}(b, p) end; out[k] = nil end`)
		table.insert(body, "\t\tend")
		if maxCount ~= nil then
			table.insert(body, `\t\tif safe then local cnt = 0; for _ in out do cnt += 1 end; if cnt > {maxCount} then ctx.depth -= 1; error("Ion.delta: map result exceeds maxCount", 0) end end`)
		end
		table.insert(body, "\t\tif safe then ctx.depth -= 1 end")
		table.insert(body, "\t\treturn out, p")
		table.insert(body, "\tend,")
	end
end

return table.freeze(M)
