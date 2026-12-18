--!strict
--!optimize 2
--!native

-- Pure Codec-Level Copy-on-Write Delta Compression (Ion.delta).
-- Supports struct, map, and keyedArray(keyField, struct) with optional epsilon tolerance.
-- Unchanged entities/fields emit ZERO bytes; receivers clone only modified tables (CoW).

local Codecs = require("./Codecs")
local Cursor = require("./Cursor")
local Plan = require("./Plan")
local Safety = require("./Safety")

type AnyCodec = Codecs.AnyCodec
type Writer = Cursor.Writer
type SafeCtx = Safety.SafeCtx
type Limits = Safety.Limits
type StructPlan = Plan.StructPlan

local ensure = Cursor.ensure
local writeVarUint, readVarUint, readVarUintSafe = Cursor.writeVarUint, Cursor.readVarUint, Cursor.readVarUintSafe
local checkBounds, checkItems, checkZeroPadding = Safety.checkBounds, Safety.checkItems, Safety.checkZeroPadding
local enterDepth, leaveDepth = Safety.enterDepth, Safety.leaveDepth

export type DeltaOptions = {
	read epsilon: number?, -- optional numeric/vector tolerance below which values are treated as unchanged
}

export type DeltaCodec<T> = {
	kind: "delta", -- codec discriminator ("delta")
	signature: string, -- canonical wire-compatibility signature for schema handshakes
	encode: (self: DeltaCodec<T>, base: T, cur: T, trusted: boolean?) -> buffer, -- encode only changes from base to cur into a compact patch buffer
	decode: (self: DeltaCodec<T>, base: T, data: buffer) -> (T, number), -- apply a trusted patch buffer onto base using copy-on-write sharing
	decodeSafe: (self: DeltaCodec<T>, base: T, data: buffer, limits: Limits?) -> (T?, string?, number?), -- atomically validate and apply an untrusted patch buffer onto base
	writeDelta: (w: Writer, base: T, cur: T, checked: boolean) -> (), -- low-level cursor writer used by AOT bindings
	applyDelta: (base: T, b: buffer, pos: number, ctx: SafeCtx?) -> (T, number), -- low-level cursor reader used by AOT bindings
}

local function valuesEqual(a: any, b: any, eps: number): boolean
	if a == b or (a ~= a and b ~= b) then
		return true
	end
	local ta = type(a)
	if ta ~= type(b) then
		return false
	end
	if ta == "buffer" then
		return buffer.len(a) == buffer.len(b) and buffer.tostring(a) == buffer.tostring(b)
	end
	if eps > 0 then
		if ta == "number" then
			return math.abs(a - b) <= eps
		elseif ta == "vector" then
			return math.abs(a.x - b.x) <= eps and math.abs(a.y - b.y) <= eps and math.abs(a.z - b.z) <= eps
		elseif typeof(a) == "Vector3" then
			return typeof(b) == "Vector3" and math.abs(a.X - b.X) <= eps and math.abs(a.Y - b.Y) <= eps and math.abs(a.Z - b.Z) <= eps
		elseif typeof(a) == "Vector2" then
			return typeof(b) == "Vector2" and math.abs(a.X - b.X) <= eps and math.abs(a.Y - b.Y) <= eps
		elseif typeof(a) == "CFrame" then
			return typeof(b) == "CFrame" and (a :: CFrame):FuzzyEq(b :: CFrame, eps)
		end
	end
	if ta ~= "table" then
		return false
	end
	for k, va in a do
		if not valuesEqual(va, b[k], eps) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

type DeltaCore = {
	write: (w: Writer, base: any, cur: any, checked: boolean) -> (),
	apply: (base: any, b: buffer, pos: number, ctx: SafeCtx?) -> (any, number),
}

local DELTA_SEEN_POOL: { [any]: boolean } = {}
local deltaSeenInUse = false

local buildCore: (codec: AnyCodec, eps: number) -> DeltaCore

local function buildStructCore(codec: AnyCodec, eps: number): DeltaCore
	local plan: StructPlan = codec._plan
	local keys = plan.keys
	local nFields = #keys
	local fieldCodecs = table.create(nFields) :: { AnyCodec }
	local fieldBits = table.create(nFields) :: { number }
	local fieldSub = table.create(nFields) :: { DeltaCore? }
	local isScalar = table.create(nFields) :: { boolean }

	-- Map key -> codec from plan slots
	local codecByKey: { [string]: AnyCodec } = {}
	for _, s in plan.bitFields do
		codecByKey[s.key] = s.codec
	end
	for _, s in plan.fixedFields do
		codecByKey[s.key] = s.codec
	end
	for _, s in plan.dynFields do
		codecByKey[s.key] = s.codec
	end

	for i = 1, nFields do
		local c = codecByKey[keys[i]]
		fieldCodecs[i] = c
		fieldBits[i] = if i <= 32 then bit32.lshift(1, i - 1) else 0
		local isTableFixed = c.kind == "struct" or c.kind == "fixedArray"
		local isOptScalar = c.kind == "opt" and c.inner ~= nil and c.inner.fixedSize ~= nil and c.inner.kind ~= "struct" and c.inner.kind ~= "fixedArray"
		isScalar[i] = (c.fixedSize ~= nil and not isTableFixed) or isOptScalar
		if c.kind == "struct" or c.kind == "map" or c.kind == "keyedArray" then
			fieldSub[i] = buildCore(c, eps)
		end
	end

	local maskBytes = math.ceil(nFields / 8)
	local useReg = maskBytes > 0 and maskBytes <= 4
	local tailBits = nFields % 8
	local zeroEps = eps == 0
	local writeHdrReg, readHdrReg = Cursor.writeHdrReg, Cursor.readHdrReg

	return {
		write = function(w: Writer, base: any, cur: any, checked: boolean)
			if maskBytes == 0 then
				return
			end
			local maskStart = w.pos
			local b = ensure(w, maskBytes)
			if not useReg then
				buffer.fill(b, maskStart, 0, maskBytes)
			end
			w.pos = maskStart + maskBytes
			local mask = 0
			for i = 1, nFields do
				local k = keys[i]
				local bv, cv = base[k], cur[k]
				local changed = if zeroEps and isScalar[i] then bv ~= cv else not valuesEqual(bv, cv, eps)
				if changed then
					if useReg then
						mask += fieldBits[i]
					else
						local byteIdx = maskStart + (i - 1) // 8
						buffer.writeu8(w.buf, byteIdx, bit32.bor(buffer.readu8(w.buf, byteIdx), bit32.lshift(1, (i - 1) % 8)))
					end
					local sub = fieldSub[i]
					if sub ~= nil and bv ~= nil and cv ~= nil then
						sub.write(w, bv, cv, checked)
					else
						local fc = fieldCodecs[i]
						if checked then
							fc.writeChecked(w, cv)
						else
							fc.write(w, cv)
						end
					end
				end
			end
			if useReg then
				writeHdrReg(w.buf, maskStart, maskBytes, mask)
			end
		end,
		apply = function(base: any, b: buffer, pos: number, ctx: SafeCtx?): (any, number)
			if maskBytes == 0 then
				return base, pos
			end
			local safe = ctx ~= nil
			if safe then
				checkBounds(ctx :: SafeCtx, pos, maskBytes)
				enterDepth(ctx :: SafeCtx)
			end
			local mask = if useReg then readHdrReg(b, pos, maskBytes) else 0
			if safe and tailBits ~= 0 then
				if useReg then
					checkZeroPadding(mask, nFields)
				else
					checkZeroPadding(buffer.readu8(b, pos + maskBytes - 1), tailBits)
				end
			end
			local p = pos + maskBytes
			if useReg then
				if mask == 0 then
					if safe then
						leaveDepth(ctx :: SafeCtx)
					end
					return base, p
				end
			else
				local anySet = false
				for mi = 0, maskBytes - 1 do
					if buffer.readu8(b, pos + mi) ~= 0 then
						anySet = true
						break
					end
				end
				if not anySet then
					if safe then
						leaveDepth(ctx :: SafeCtx)
					end
					return base, p
				end
			end
			local target = table.clone(base)
			for i = 1, nFields do
				local hit = if useReg then bit32.btest(mask, fieldBits[i]) else bit32.btest(buffer.readu8(b, pos + (i - 1) // 8), bit32.lshift(1, (i - 1) % 8))
				if hit then
					local k = keys[i]
					local sub = fieldSub[i]
					if sub ~= nil and target[k] ~= nil then
						target[k], p = sub.apply(target[k], b, p, ctx)
					else
						local fc = fieldCodecs[i]
						if safe then
							target[k], p = fc.readSafe(b, p, ctx :: SafeCtx)
						else
							target[k], p = fc.read(b, p)
						end
					end
				end
			end
			if safe then
				leaveDepth(ctx :: SafeCtx)
			end
			return target, p
		end,
	}
end

local function buildKeyedArrayCore(codec: AnyCodec, eps: number): DeltaCore
	local keyField = codec.keyField :: string
	local elem = codec.elem :: AnyCodec
	local elemPlan: StructPlan = elem._plan
	local elemCore = buildStructCore(elem, eps)
	local maxCount: number? = codec.maxCount

	-- Find key field codec inside elem struct
	local keyCodec: AnyCodec? = nil
	for _, s in elemPlan.bitFields do
		if s.key == keyField then
			keyCodec = s.codec
			break
		end
	end
	if keyCodec == nil then
		for _, s in elemPlan.fixedFields do
			if s.key == keyField then
				keyCodec = s.codec
				break
			end
		end
	end
	if keyCodec == nil then
		for _, s in elemPlan.dynFields do
			if s.key == keyField then
				keyCodec = s.codec
				break
			end
		end
	end
	if keyCodec == nil then
		error(`Ion.delta: keyField "{keyField}" not found in element struct`, 3)
	end
	local kc = keyCodec :: AnyCodec
	local elemKeys: { string }? = if elem._plan ~= nil then elem._plan.keys else nil
	local nElemKeys = if elemKeys ~= nil then #elemKeys else 0
	local function rowsEqual(a: any, b: any): boolean
		if elemKeys ~= nil and eps == 0 then
			local ks = elemKeys
			for ki = 1, nElemKeys do
				local fKey = ks[ki]
				local av = a[fKey]
				local bv = b[fKey]
				if av ~= bv then
					if not valuesEqual(av, bv, 0) then
						return false
					end
				end
			end
			return true
		end
		return valuesEqual(a, b, eps)
	end

	return {
		write = function(w: Writer, base: { any }, cur: { any }, checked: boolean)
			local nBase, nCur = #base, #cur
			if checked and maxCount ~= nil and nCur > maxCount then
				error(`Ion.delta: keyedArray length {nCur} > {maxCount}`, 0)
			end

			-- Aligned-order fast path (zero hash-table allocations when entity IDs stay in order!)
			if nBase == nCur then
				local aligned = true
				local changedIdx: { number }? = nil
				local nc = 0
				for i = 1, nCur do
					local bRow = base[i]
					local cRow = cur[i]
					if bRow ~= cRow then
						if bRow[keyField] ~= cRow[keyField] then
							aligned = false
							break
						end
						if not rowsEqual(bRow, cRow) then
							if changedIdx == nil then
								changedIdx = {}
							end
							nc += 1
							(changedIdx :: { number })[nc] = i
						end
					end
				end
				if aligned then
					local b = ensure(w, 1)
					if nc == 0 then
						buffer.writeu8(b, w.pos, 0)
						w.pos += 1
						return
					end
					buffer.writeu8(b, w.pos, 1)
					w.pos += 1
					b = ensure(w, 8)
					w.pos = writeVarUint(b, w.pos, nc)
					local idxs = changedIdx :: { number }
					for j = 1, nc do
						local idx = idxs[j]
						local row = cur[idx]
						local k = row[keyField]
						if checked then
							kc.writeChecked(w, k)
						else
							kc.write(w, k)
						end
						elemCore.write(w, base[idx], row, checked)
					end
					return
				end
			end

			-- General path: build index maps for arbitrary reorders/adds/removes
			local baseByKey: { [any]: number } = {}
			for i = 1, nBase do
				baseByKey[base[i][keyField]] = i
			end

			local changedIdx: { number } = {}
			local addedRows: { any } = {}
			local seenKeys: { [any]: boolean } = {}
			local nc, na = 0, 0
			for i = 1, nCur do
				local row = cur[i]
				local k = row[keyField]
				seenKeys[k] = true
				local bi = baseByKey[k]
				if bi == nil then
					na += 1
					addedRows[na] = row
				elseif base[bi] ~= row and not rowsEqual(base[bi], row) then
					nc += 1
					changedIdx[nc] = i
				end
			end

			local removedKeys: { any } = {}
			local nr = 0
			for i = 1, nBase do
				local k = base[i][keyField]
				if not seenKeys[k] then
					nr += 1
					removedKeys[nr] = k
				end
			end

			local flags = (if nc > 0 then 1 else 0) + (if na > 0 then 2 else 0) + (if nr > 0 then 4 else 0)
			local b = ensure(w, 1)
			buffer.writeu8(b, w.pos, flags)
			w.pos += 1

			if nc > 0 then
				b = ensure(w, 8)
				w.pos = writeVarUint(b, w.pos, nc)
				for j = 1, nc do
					local row = cur[changedIdx[j]]
					local k = row[keyField]
					local bRow = base[baseByKey[k]]
					if checked then
						kc.writeChecked(w, k)
					else
						kc.write(w, k)
					end
					elemCore.write(w, bRow, row, checked)
				end
			end
			if na > 0 then
				b = ensure(w, 8)
				w.pos = writeVarUint(b, w.pos, na)
				for j = 1, na do
					if checked then
						elem.writeChecked(w, addedRows[j])
					else
						elem.write(w, addedRows[j])
					end
				end
			end
			if nr > 0 then
				b = ensure(w, 8)
				w.pos = writeVarUint(b, w.pos, nr)
				for j = 1, nr do
					if checked then
						kc.writeChecked(w, removedKeys[j])
					else
						kc.write(w, removedKeys[j])
					end
				end
			end
		end,
		apply = function(base: { any }, b: buffer, pos: number, ctx: SafeCtx?): ({ any }, number)
			local safe = ctx ~= nil
			if safe then
				checkBounds(ctx :: SafeCtx, pos, 1)
				enterDepth(ctx :: SafeCtx)
			end
			local flags = buffer.readu8(b, pos)
			if safe and flags > 7 then
				leaveDepth(ctx :: SafeCtx)
				error(`Ion.delta: invalid keyedArray flags {flags}`, 0)
			end
			local p = pos + 1
			if flags == 0 then
				if safe then
					leaveDepth(ctx :: SafeCtx)
				end
				return base, p
			end

			local out = table.clone(base)
			local nOut = #out
			local idxByKey: { [any]: number }? = nil
			if flags ~= 1 then
				local map: { [any]: number } = {}
				for i = 1, nOut do
					map[out[i][keyField]] = i
				end
				idxByKey = map
			end

			if bit32.btest(flags, 1) then
				local nc: number
				if safe then
					nc, p = readVarUintSafe(b, p, (ctx :: SafeCtx).len)
					checkItems(ctx :: SafeCtx, nc, (ctx :: SafeCtx).len - p, 8)
				else
					nc, p = readVarUint(b, p)
				end
				local seenPatch: { [any]: boolean }? = nil
				local borrowedSeen = false
				if safe and nc > 1 then
					if not deltaSeenInUse then
						deltaSeenInUse = true
						borrowedSeen = true
						table.clear(DELTA_SEEN_POOL)
						seenPatch = DELTA_SEEN_POOL
					else
						seenPatch = {}
					end
				end
				local scan = 1
				for _ = 1, nc do
					local k: any
					if safe then
						k, p = kc.readSafe(b, p, ctx :: SafeCtx)
						if k == nil or k ~= k then
							if borrowedSeen then
								table.clear(DELTA_SEEN_POOL)
								deltaSeenInUse = false
							end
							leaveDepth(ctx :: SafeCtx)
							error("Ion.delta: invalid keyedArray key", 0)
						end
						if seenPatch ~= nil then
							if seenPatch[k] then
								if borrowedSeen then
									table.clear(DELTA_SEEN_POOL)
									deltaSeenInUse = false
								end
								leaveDepth(ctx :: SafeCtx)
								error(`Ion.delta: duplicate patch key "{tostring(k)}"`, 0)
							end
							seenPatch[k] = true
						end
					else
						k, p = kc.read(b, p)
					end
					local idx: number? = nil
					if idxByKey ~= nil then
						idx = idxByKey[k]
					else
						while scan <= nOut do
							if out[scan][keyField] == k then
								idx = scan
								scan += 1
								break
							end
							scan += 1
						end
						if idx == nil then
							local map: { [any]: number } = {}
							for i = 1, nOut do
								map[out[i][keyField]] = i
							end
							idxByKey = map
							idx = map[k]
						end
					end
					if idx == nil then
						if borrowedSeen then
							table.clear(DELTA_SEEN_POOL)
							deltaSeenInUse = false
						end
						if safe then
							leaveDepth(ctx :: SafeCtx)
						end
						error(`Ion.delta: patch key "{tostring(k)}" not in baseline`, 0)
					end
					local patched: any
					patched, p = elemCore.apply(out[idx], b, p, ctx)
					if safe and patched[keyField] ~= k then
						if borrowedSeen then
							table.clear(DELTA_SEEN_POOL)
							deltaSeenInUse = false
						end
						leaveDepth(ctx :: SafeCtx)
						error(`Ion.delta: patch mutated keyField "{keyField}"`, 0)
					end
					out[idx] = patched
				end
				if borrowedSeen then
					table.clear(DELTA_SEEN_POOL)
					deltaSeenInUse = false
				end
			end

			if bit32.btest(flags, 2) then
				local na: number
				if safe then
					na, p = readVarUintSafe(b, p, (ctx :: SafeCtx).len)
					if maxCount ~= nil and na > maxCount then
						leaveDepth(ctx :: SafeCtx)
						error(`Ion.delta: keyedArray additions {na} > {maxCount}`, 0)
					end
					checkItems(ctx :: SafeCtx, na, (ctx :: SafeCtx).len - p, elem.minBits)
				else
					na, p = readVarUint(b, p)
				end
				for _ = 1, na do
					local row: any
					if safe then
						row, p = elem.readSafe(b, p, ctx :: SafeCtx)
					else
						row, p = elem.read(b, p)
					end
					local rk = row[keyField]
					if safe and (rk == nil or rk ~= rk) then
						leaveDepth(ctx :: SafeCtx)
						error("Ion.delta: invalid keyedArray key", 0)
					end
					local map = idxByKey :: { [any]: number }
					local existing = map[rk]
					if existing ~= nil then
						if safe then
							leaveDepth(ctx :: SafeCtx)
							error("Ion.delta: duplicate key in addition", 0)
						end
						out[existing] = row
					else
						table.insert(out, row)
						map[rk] = #out
					end
				end
			end

			if bit32.btest(flags, 4) then
				local nr: number
				if safe then
					nr, p = readVarUintSafe(b, p, (ctx :: SafeCtx).len)
					checkItems(ctx :: SafeCtx, nr, (ctx :: SafeCtx).len - p, kc.minBits)
				else
					nr, p = readVarUint(b, p)
				end
				local removed: { [any]: boolean } = {}
				for _ = 1, nr do
					local k: any
					if safe then
						k, p = kc.readSafe(b, p, ctx :: SafeCtx)
						if k == nil or k ~= k then
							leaveDepth(ctx :: SafeCtx)
							error("Ion.delta: invalid keyedArray key", 0)
						end
					else
						k, p = kc.read(b, p)
					end
					removed[k] = true
				end
				local compacted = table.create(#out)
				local ci = 0
				for i = 1, #out do
					if not removed[out[i][keyField]] then
						ci += 1
						compacted[ci] = out[i]
					end
				end
				out = compacted
			end

			if safe and maxCount ~= nil and #out > maxCount then
				leaveDepth(ctx :: SafeCtx)
				error(`Ion.delta: keyedArray length {#out} > {maxCount}`, 0)
			end

			if safe then
				leaveDepth(ctx :: SafeCtx)
			end
			return out, p
		end,
	}
end

local function buildMapCore(codec: AnyCodec, eps: number): DeltaCore
	local kc = codec.keyCodec :: AnyCodec
	local vc = codec.valCodec :: AnyCodec
	local maxCount: number? = codec.maxCount
	return {
		write = function(w: Writer, base: { [any]: any }, cur: { [any]: any }, checked: boolean)
			local upK, upV, delK = {}, {}, {}
			local nu, nd, curCount = 0, 0, 0
			for k, cv in cur do
				curCount += 1
				if base[k] == nil or not valuesEqual(base[k], cv, eps) then
					nu += 1
					upK[nu], upV[nu] = k, cv
				end
			end
			if checked and maxCount ~= nil and curCount > maxCount then
				error(`Ion.delta: map entry count {curCount} > {maxCount}`, 0)
			end
			for k in base do
				if cur[k] == nil then
					nd += 1
					delK[nd] = k
				end
			end
			local flags = (if nu > 0 then 1 else 0) + (if nd > 0 then 2 else 0)
			local b = ensure(w, 1)
			buffer.writeu8(b, w.pos, flags)
			w.pos += 1
			if nu > 0 then
				b = ensure(w, 8)
				w.pos = writeVarUint(b, w.pos, nu)
				for i = 1, nu do
					if checked then
						kc.writeChecked(w, upK[i])
						vc.writeChecked(w, upV[i])
					else
						kc.write(w, upK[i])
						vc.write(w, upV[i])
					end
				end
			end
			if nd > 0 then
				b = ensure(w, 8)
				w.pos = writeVarUint(b, w.pos, nd)
				for i = 1, nd do
					if checked then
						kc.writeChecked(w, delK[i])
					else
						kc.write(w, delK[i])
					end
				end
			end
		end,
		apply = function(base: { [any]: any }, b: buffer, pos: number, ctx: SafeCtx?): ({ [any]: any }, number)
			local safe = ctx ~= nil
			if safe then
				checkBounds(ctx :: SafeCtx, pos, 1)
				enterDepth(ctx :: SafeCtx)
			end
			local flags = buffer.readu8(b, pos)
			if safe and flags > 3 then
				leaveDepth(ctx :: SafeCtx)
				error(`Ion.delta: invalid map flags {flags}`, 0)
			end
			local p = pos + 1
			if flags == 0 then
				if safe then
					leaveDepth(ctx :: SafeCtx)
				end
				return base, p
			end
			local out = table.clone(base)
			if bit32.btest(flags, 1) then
				local nu: number
				if safe then
					nu, p = readVarUintSafe(b, p, (ctx :: SafeCtx).len)
					if maxCount ~= nil and nu > maxCount then
						leaveDepth(ctx :: SafeCtx)
						error(`Ion.delta: map updates {nu} > {maxCount}`, 0)
					end
					checkItems(ctx :: SafeCtx, nu, (ctx :: SafeCtx).len - p, kc.minBits + vc.minBits)
				else
					nu, p = readVarUint(b, p)
				end
				for _ = 1, nu do
					local k, v
					if safe then
						k, p = kc.readSafe(b, p, ctx :: SafeCtx)
						if k == nil or k ~= k then
							leaveDepth(ctx :: SafeCtx)
							error("Ion.delta: invalid map key", 0)
						end
						v, p = vc.readSafe(b, p, ctx :: SafeCtx)
					else
						k, p = kc.read(b, p)
						v, p = vc.read(b, p)
					end
					out[k] = v
				end
			end
			if bit32.btest(flags, 2) then
				local nd: number
				if safe then
					nd, p = readVarUintSafe(b, p, (ctx :: SafeCtx).len)
					checkItems(ctx :: SafeCtx, nd, (ctx :: SafeCtx).len - p, kc.minBits)
				else
					nd, p = readVarUint(b, p)
				end
				for _ = 1, nd do
					local k
					if safe then
						k, p = kc.readSafe(b, p, ctx :: SafeCtx)
						if k == nil or k ~= k then
							leaveDepth(ctx :: SafeCtx)
							error("Ion.delta: invalid map key", 0)
						end
					else
						k, p = kc.read(b, p)
					end
					out[k] = nil
				end
			end
			if safe and maxCount ~= nil then
				local finalCount = 0
				for _ in out do
					finalCount += 1
					if finalCount > maxCount then
						leaveDepth(ctx :: SafeCtx)
						error(`Ion.delta: map entry count > {maxCount}`, 0)
					end
				end
			end
			if safe then
				leaveDepth(ctx :: SafeCtx)
			end
			return out, p
		end,
	}
end

buildCore = function(codec: AnyCodec, eps: number): DeltaCore
	if codec.kind == "struct" then
		return buildStructCore(codec, eps)
	elseif codec.kind == "keyedArray" then
		return buildKeyedArrayCore(codec, eps)
	elseif codec.kind == "map" then
		return buildMapCore(codec, eps)
	end
	error(`Ion.delta: unsupported codec kind "{codec.kind}" (use struct, map, or keyedArray)`, 3)
end

local Delta = {}
local deltaCursor = Cursor.new(1024)
local DEFAULT_NET_LIMITS = Safety.LIMITS.NET
local deltaCtx: SafeCtx = Safety.newCtx(0, DEFAULT_NET_LIMITS)
local deltaCtxInUse = false

local function makeDecodeSafe(applyFn: (any, buffer, number, SafeCtx?) -> (any, number), noThrowSafe: boolean?)
	local useNoThrow = noThrowSafe == true
	return function(_self: any, base: any, data: buffer, limits: Limits?): (any?, string?, number?)
		if type(data) ~= "buffer" then
			return nil, `expected buffer, got {typeof(data)}`, nil
		end
		local len = buffer.len(data)
		local lim = limits or DEFAULT_NET_LIMITS
		if len > lim.maxBytes then
			return nil, `delta buffer {len} exceeds maxBytes {lim.maxBytes}`, nil
		end
		local ctx: SafeCtx
		local pooled = not deltaCtxInUse
		if pooled then
			deltaCtxInUse = true
			ctx = deltaCtx
			ctx.len = len
			ctx.maxBytes = lim.maxBytes
			ctx.maxItems = lim.maxItems
			ctx.itemsLeft = lim.maxItems
			ctx.maxStringBytes = lim.maxStringBytes
			ctx.maxDepth = lim.maxDepth
			ctx.depth = 0
			ctx.exact = lim.exact
			ctx.noThrow = if useNoThrow then true else nil
			ctx.err = nil
		else
			ctx = Safety.newCtx(len, lim)
			if useNoThrow then
				ctx.noThrow = true
			end
		end
		if useNoThrow then
			local res, nextPos = applyFn(base, data, 0, ctx)
			local exact = ctx.exact
			local errMsg = ctx.err
			if pooled then
				ctx.err = nil
				ctx.noThrow = nil
				deltaCtxInUse = false
			end
			if nextPos < 0 then
				return nil, errMsg or "Ion.delta: malformed delta", nil
			end
			if exact and nextPos ~= len then
				return nil, `delta trailing bytes: read {nextPos} of {len}`, nil
			end
			return res, nil, nextPos
		end
		local ok, res, nextPos = pcall(applyFn, base, data, 0, ctx)
		local exact = ctx.exact
		if pooled then
			ctx.err = nil
			deltaCtxInUse = false
		end
		if not ok then
			if deltaSeenInUse then
				table.clear(DELTA_SEEN_POOL)
				deltaSeenInUse = false
			end
			return nil, tostring(res), nil
		end
		if exact and nextPos ~= len then
			return nil, `delta trailing bytes: read {nextPos} of {len}`, nil
		end
		return res, nil, nextPos
	end
end

function Delta.delta(codec: AnyCodec, opts: DeltaOptions?): DeltaCodec<any>
	local eps = if opts and opts.epsilon then opts.epsilon else 0
	local core = buildCore(codec, eps)
	local targetKey = if codec.kind == "keyedArray" then `keyed({codec.keyField},{codec.signature})` else codec.signature
	local epsKey = if eps ~= 0 then `,eps={string.format("%.17g", eps)}` else ""
	local sig = `delta({targetKey}{epsKey})`

	local obj: any = {
		kind = "delta",
		signature = sig,
		_plan = {
			kind = "delta",
			target = codec,
			epsilon = eps,
		},
		writeDelta = core.write,
		applyDelta = core.apply,
		encode = function(_self: any, base: any, cur: any, trusted: boolean?): buffer
			deltaCursor.pos = 0
			core.write(deltaCursor, base, cur, trusted ~= true)
			return Cursor.finish(deltaCursor)
		end,
		decode = function(_self: any, base: any, data: buffer): (any, number)
			return core.apply(base, data, 0, nil)
		end,
		decodeSafe = makeDecodeSafe(core.apply),
	}
	return table.freeze(obj) :: any
end

-- Bind an AOT-compiled Delta entry to a runtime DeltaCodec (falls back cleanly when absent).
function Delta.bind<T>(deltaCodec: DeltaCodec<T>, compiled: { [string]: any }?): DeltaCodec<T>
	if compiled == nil then
		return deltaCodec
	end
	local entry: any = compiled[deltaCodec.signature]
	if entry == nil and type(compiled.codecs) == "table" then
		entry = (compiled.codecs :: any)[deltaCodec.signature]
	end
	if type(entry) ~= "table" or type(entry.writeDelta) ~= "function" or type(entry.applyDelta) ~= "function" then
		return deltaCodec
	end
	local plan: any = (deltaCodec :: any)._plan
	if plan ~= nil then
		local target: any = plan.target
		local eps: number = plan.epsilon or 0
		if entry.keyField ~= nil and (target == nil or entry.keyField ~= target.keyField) then
			return deltaCodec
		end
		if entry.epsilon ~= nil and entry.epsilon ~= eps then
			return deltaCodec
		end
	end
	local wDelta: (Writer, any, any, boolean) -> () = entry.writeDelta
	local aDelta: (any, buffer, number, SafeCtx?) -> (any, number) = entry.applyDelta
	local bound: any = {
		kind = "delta",
		signature = deltaCodec.signature,
		_plan = plan,
		writeDelta = wDelta,
		applyDelta = aDelta,
		encode = function(_self: any, base: any, cur: any, trusted: boolean?): buffer
			deltaCursor.pos = 0
			wDelta(deltaCursor, base, cur, trusted ~= true)
			return Cursor.finish(deltaCursor)
		end,
		decode = function(_self: any, base: any, data: buffer): (any, number)
			return aDelta(base, data, 0, nil)
		end,
		decodeSafe = makeDecodeSafe(aDelta, entry.noThrowSafe == true),
	}
	return table.freeze(bound) :: any
end

return table.freeze(Delta)
