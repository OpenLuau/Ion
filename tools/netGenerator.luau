--!strict
--!optimize 2

-- Ion v0.2 Full-Network AOT Emitter (tools/netGenerator.luau).
-- Emits compact, Luau `--codegen`-friendly `compiled.create(name, options, customTransport, deps)`:
--   * Flat upvalue buffers/cursors + 1-slot hot peer cache (zero Writer-table loads on fixed hot paths).
--   * Shared slow/grow/variable/sendList/sendExcept/validate helpers so even large schemas stay well
--     below Luau's native codegen module size budget (100% native machine code on both upload & download).
--   * Balanced binary-search event dispatch + consecutive-ID lookahead + direct single-listener calls.
--   * Single-pass bounds-safe client inbound + strict atomic decodeSafe (0 leaks) on server inbound.
--   * 100% bit-for-bit wire-identical to Ion v0.2's zero-codegen runtime.

local Network = require("../src/Network")

type PlannedChannel = Network.PlannedChannel
type SchemaPlan = Network.SchemaPlan

export type EmitHelpers = {
	canInlineFixed: (c: any) -> boolean,
	emitFixedWrite: (lines: { string }, ind: string, c: any, bVar: string, posExpr: string, valExpr: string, checked: boolean) -> (),
	emitFixedReadAssign: (lines: { string }, ind: string, c: any, lhs: string, bVar: string, posExpr: string, safe: boolean, failFn: ((string) -> string)?) -> (),
	emitStrRead: (lines: { string }, ind: string, c: any, dstVar: string, bVar: string, pVar: string, safe: boolean, failFn: ((string) -> string)?) -> (),
	canInlineFlatFixedStruct: (c: any) -> boolean,
	emitFlatFixedStructWrite: (lines: { string }, ind: string, c: any, bVar: string, posExpr: string, vVar: string, checked: boolean) -> (),
	emitFlatFixedStructRead: (lines: { string }, ind: string, c: any, dstVar: string, bVar: string, posExpr: string, safe: boolean, failFn: ((string) -> string)?) -> (),
}

local function propLit(name: string): string
	return string.format("%q", name)
end

local function readFnFor(c: any, safe: boolean): string
	if c.kind == "soa" and c._plan ~= nil and c._plan.colMode == true then
		return if safe then "readColsSafe" else "readCols"
	end
	return if safe then "readSafe" else "read"
end

local function primKindFor(c: any): number
	local k = c.kind
	if k == "u8" then
		return 1
	elseif k == "u16" then
		return 2
	elseif k == "u32" then
		return 3
	elseif k == "i8" then
		return 4
	elseif k == "i16" then
		return 5
	elseif k == "i32" then
		return 6
	elseif k == "f32" then
		return 7
	elseif k == "f64" then
		return 8
	elseif k == "bool" then
		return 9
	elseif k == "vec3" then
		return 10
	end
	return 0
end

local function emitIdWrite(lines: { string }, ind: string, bufVar: string, posExpr: string, id: number, hdrBytes: number)
	if hdrBytes == 1 then
		table.insert(lines, `{ind}buffer.writeu8({bufVar}, {posExpr}, {id})`)
	else
		table.insert(lines, `{ind}buffer.writeu8({bufVar}, {posExpr}, 255)`)
		table.insert(lines, `{ind}buffer.writeu16({bufVar}, {posExpr} + 1, {id})`)
	end
end

local function emitDispatchTree(lines: { string }, ind: string, list: { PlannedChannel }, lo: number, hi: number, idVar: string, emitLeaf: (ch: PlannedChannel, leafInd: string) -> ())
	local count = hi - lo + 1
	if count <= 0 then
		return
	end
	if count <= 4 then
		for i = lo, hi do
			local kw = if i == lo then "if" else "elseif"
			local ch = list[i]
			table.insert(lines, `{ind}{kw} {idVar} == {ch.id} then`)
			emitLeaf(ch, ind .. "\t")
		end
		table.insert(lines, `{ind}else return end`)
		return
	end
	local mid = (lo + hi) // 2
	local midId = list[mid].id
	table.insert(lines, `{ind}if {idVar} <= {midId} then`)
	emitDispatchTree(lines, ind .. "\t", list, lo, mid, idVar, emitLeaf)
	table.insert(lines, `{ind}else`)
	emitDispatchTree(lines, ind .. "\t", list, mid + 1, hi, idVar, emitLeaf)
	table.insert(lines, `{ind}end`)
end

local function emitServerDispatchTree(lines: { string }, ind: string, list: { PlannedChannel }, lo: number, hi: number, idVar: string, emitLeaf: (ch: PlannedChannel, leafInd: string) -> ())
	local count = hi - lo + 1
	if count <= 0 then
		table.insert(lines, `{ind}return -1`)
		return
	end
	if count <= 4 then
		for i = lo, hi do
			local kw = if i == lo then "if" else "elseif"
			local ch = list[i]
			table.insert(lines, `{ind}{kw} {idVar} == {ch.id} then`)
			emitLeaf(ch, ind .. "\t")
		end
		table.insert(lines, `{ind}else return -1 end`)
		return
	end
	local mid = (lo + hi) // 2
	local midId = list[mid].id
	table.insert(lines, `{ind}if {idVar} <= {midId} then`)
	emitServerDispatchTree(lines, ind .. "\t", list, lo, mid, idVar, emitLeaf)
	table.insert(lines, `{ind}else`)
	emitServerDispatchTree(lines, ind .. "\t", list, mid + 1, hi, idVar, emitLeaf)
	table.insert(lines, `{ind}end`)
end

local function isNoThrowCodec(c: any): boolean
	if type(c) ~= "table" then
		return false
	end
	local k = c.kind
	if k == "soa" or k == "delta" or k == "fixedArray" or k == "bytes" or k == "varint" or k == "zigzag" or k == "enum" or k == "range" or k == "vec2" or k == "vec3Q" or k == "color3" or k == "rot32" or k == "rot48" or k == "cframe" or k == "cframeQ" then
		return false
	end
	if k == "array" or k == "keyedArray" then
		return isNoThrowCodec(c.elem)
	elseif k == "opt" then
		return isNoThrowCodec(c.inner)
	elseif k == "map" then
		return isNoThrowCodec(c.keyCodec) and isNoThrowCodec(c.valCodec)
	elseif k == "tagged" then
		for _, vc in c.idxToCodec do
			if not isNoThrowCodec(vc) then
				return false
			end
		end
		return true
	elseif k == "struct" and c._plan ~= nil then
		for _, s in c._plan.fixedFields do
			if not isNoThrowCodec(s.codec) then
				return false
			end
		end
		for _, s in c._plan.dynFields do
			if s.kind == "opt" then
				if not isNoThrowCodec(s.inner) then
					return false
				end
			elseif not isNoThrowCodec(s.codec) then
				return false
			end
		end
		return true
	end
	return true
end

local function emitNetworkCreate(schemaTable: { [string]: any }, refVars: { [string]: string }, helpers: EmitHelpers): string
	local hasChannels = false
	for _, spec in schemaTable do
		if type(spec) ~= "table" or (spec._kind ~= "event" and spec._kind ~= "rpc") then
			return ""
		end
		hasChannels = true
	end
	if not hasChannels then
		return ""
	end

	local planned: SchemaPlan = Network.planSchema(schemaTable)
	local channels = planned.channels

	local maxId = 0
	for _, ch in channels do
		if ch.id > maxId then
			maxId = ch.id
		end
		if ch.kind == "event" then
			for _, c in ch.codecs do
				if refVars[c.signature] == nil then
					return ""
				end
			end
		else
			if ch.reqCodec == nil or ch.resCodec == nil then
				return ""
			end
			if refVars[ch.reqCodec.signature] == nil or refVars[ch.resCodec.signature] == nil then
				return ""
			end
		end
	end

	local clientInboundR: { PlannedChannel } = {}
	local clientInboundU: { PlannedChannel } = {}
	local serverInboundR: { PlannedChannel } = {}
	local serverInboundU: { PlannedChannel } = {}
	local hasToServer = false
	local hasToClient = false
	local hasRpc = false

	for _, ch in channels do
		if ch.kind == "event" then
			if ch.direction == "toClient" then
				hasToClient = true
				if ch.unreliable then
					table.insert(clientInboundU, ch)
				else
					table.insert(clientInboundR, ch)
				end
			else
				hasToServer = true
				if ch.unreliable then
					table.insert(serverInboundU, ch)
				else
					table.insert(serverInboundR, ch)
				end
			end
		else
			hasRpc = true
			table.insert(clientInboundR, ch)
			table.insert(serverInboundR, ch)
		end
	end

	local function sortById(arr: { PlannedChannel })
		table.sort(arr, function(a: PlannedChannel, b: PlannedChannel)
			return a.id < b.id
		end)
	end
	sortById(clientInboundR)
	sortById(clientInboundU)
	sortById(serverInboundR)
	sortById(serverInboundU)

	local lines: { string } = {}
	local function add(s: string)
		table.insert(lines, s)
	end

	local compactMode = #channels > 32
	add([[
local function _growBuf(oldBuf, used, need, flushTarget)
	local cap = if oldBuf ~= nil then buffer.len(oldBuf) else 512
	if cap < 64 then cap = 64 end
	while cap < need do cap *= 2 end
	local nb = buffer.create(cap)
	if used > 0 and oldBuf ~= nil then buffer.copy(nb, 0, oldBuf, 0, used) end
	return nb, cap, if cap < flushTarget then cap else flushTarget - 1
end

local function _resumeThread(co, ...)
	if coroutine.status(co) ~= "suspended" then return end
	if task and task.spawn then task.spawn(co, ...) else
		local ok, err = coroutine.resume(co, ...)
		if not ok then warn(err) end
	end
end

local _aScratchInUse = false
local _aScratchIds = {}
local _aScratchArgs = {}
local _aScratchQids = {}
local _aScratchBytes = {}
local _aScratchCtx = nil
local _aScratchLossy = nil
local _aW = { buf = nil, pos = 0, cap = 0 }
local _aImmW = { buf = buffer.create(512), pos = 0, cap = 512 }
local _aBatchStage = { buf = buffer.create(512), pos = 0, cap = 512 }
local _aDirectW = { buf = nil, pos = 0, cap = 0 }
local _aRpcPool = { buf = buffer.create(64), pos = 0, cap = 64, limitCap = 65536, fastCap = 64 }
local _aRpcInUse = false

local function _encodeRpcOk(w, resWrite, reply)
	local ob = ensure(w, 1)
	buffer.writeu8(ob, w.pos, 0)
	w.pos += 1
	resWrite(w, reply)
	if w.pos > 65536 then error("Ion: RPC response exceeds 65536B", 0) end
end
]])

	-- Static module-level schema metadata (shared across all network instances -> zero per-instance allocs)
	add("local _CH_NAMES = {")
	for _, ch in channels do
		add(`\t[{ch.id}] = {propLit(ch.name)},`)
	end
	add("}")
	add("local _BATCH_META_R = {}")
	add("local _BATCH_META_U = {}")
	for _, ch in channels do
		if ch.kind == "event" and #ch.codecs == 1 then
			local c1 = ch.codecs[1]
			local ref1 = refVars[c1.signature]
			local fszLit = if c1.fixedSize ~= nil then tostring(c1.fixedSize) else "nil"
			local minB = math.max(c1.minBits or 8, 8)
			local rName = readFnFor(c1, false)
			local rsName = readFnFor(c1, true)
			local dirLit = if ch.direction == "toServer" then "true" else "false"
			local pkLit = tostring(primKindFor(c1))
			local tblName = if ch.unreliable then "_BATCH_META_U" else "_BATCH_META_R"
			add(`{tblName}[{ch.id}] = \{ toServer = {dirLit}, fsz = {fszLit}, pKind = {pkLit}, minBits = {minB}, rAt = {ref1}.readAt, r = {ref1}.{rName}, rsAt = {ref1}.readSafeAt, rs = {ref1}.{rsName} \}`)
		end
	end
	if compactMode then
		add("local _CH_DESC = {")
		for _, ch in channels do
			if ch.kind == "event" and #ch.codecs == 1 then
				local c1 = ch.codecs[1]
				local ref1 = refVars[c1.signature]
				local fszLit = if c1.fixedSize ~= nil then tostring(c1.fixedSize) else "nil"
				local pkLit = tostring(primKindFor(c1))
				local dirLit = if ch.direction == "toServer" then "true" else "false"
				local lossyLit = if ch.unreliable then "true" else "false"
				local immLit = if ch.immediate ~= nil then (if ch.immediate then "true" else "false") else "nil"
				add(`\t[{propLit(ch.name)}] = \{ toServer = {dirLit}, lossy = {lossyLit}, id = {ch.id}, hdrB = {ch.headerBytes}, imm = {immLit}, fsz = {fszLit}, pk = {pkLit}, ref = {ref1} \},`)
			end
		end
		add("}")
	end

	local useClientTableR = #clientInboundR > 32
	local useClientTableU = #clientInboundU > 32
	local useServerTableR = #serverInboundR > 32
	local useServerTableU = #serverInboundU > 32
	if useClientTableR or useClientTableU or useServerTableR or useServerTableU then
		add("local _PRIM_SZ = { 1, 2, 4, 1, 2, 4, 4, 8, 1, 12 }")
	end
	local function emitPrimTable(tblName: string, list: { PlannedChannel }): boolean
		local anyNonPrim = false
		local parts = {}
		for _, ch in list do
			local pk = if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then primKindFor(ch.codecs[1]) else 0
			if pk > 0 then
				table.insert(parts, `[{ch.id}] = {pk}`)
			else
				anyNonPrim = true
			end
		end
		add(`local {tblName} = \{ {table.concat(parts, ", ")} \}`)
		return anyNonPrim
	end
	local hasClientNonPrimR = if useClientTableR then emitPrimTable("_C_PRIM_R", clientInboundR) else false
	local hasClientNonPrimU = if useClientTableU then emitPrimTable("_C_PRIM_U", clientInboundU) else false
	local hasServerNonPrimR = if useServerTableR then emitPrimTable("_S_PRIM_R", serverInboundR) else false
	local hasServerNonPrimU = if useServerTableU then emitPrimTable("_S_PRIM_U", serverInboundU) else false

	local allServerNoThrow = true
	for _, list in { serverInboundR, serverInboundU } do
		for _, ch in list do
			if ch.kind == "rpc" then
				if not isNoThrowCodec(ch.reqCodec) then
					allServerNoThrow = false
					break
				end
			else
				for _, cj in ch.codecs do
					if not isNoThrowCodec(cj) then
						allServerNoThrow = false
						break
					end
				end
			end
			if not allServerNoThrow then
				break
			end
		end
	end

	local hasServerFix1 = false
	if allServerNoThrow then
		local lenR, fnR, lenU, fnU = {}, {}, {}, {}
		for _, ch in serverInboundR do
			if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then
				local c1 = ch.codecs[1]
				local fsz = c1.fixedSize
				if fsz ~= nil then
					table.insert(lenR, `[{ch.id}] = {1 + fsz}`)
					table.insert(fnR, `[{ch.id}] = {refVars[c1.signature]}.readSafeAt`)
					hasServerFix1 = true
				end
			end
		end
		for _, ch in serverInboundU do
			if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then
				local c1 = ch.codecs[1]
				local fsz = c1.fixedSize
				if fsz ~= nil then
					table.insert(lenU, `[{ch.id}] = {1 + fsz}`)
					table.insert(fnU, `[{ch.id}] = {refVars[c1.signature]}.readSafeAt`)
					hasServerFix1 = true
				end
			end
		end
		if hasServerFix1 then
			add(`local _S_FIX1_LEN_R = \{ {table.concat(lenR, ", ")} \}`)
			add(`local _S_FIX1_FN_R = \{ {table.concat(fnR, ", ")} \}`)
			add(`local _S_FIX1_LEN_U = \{ {table.concat(lenU, ", ")} \}`)
			add(`local _S_FIX1_FN_U = \{ {table.concat(fnU, ", ")} \}`)
			add("local _aFastCtx = { len = 0, maxBytes = 65536, maxItems = 65536, itemsLeft = 65536, maxStringBytes = 65536, maxDepth = 32, depth = 0, exact = true, noThrow = true, err = nil }")
		end
	end

	add(`compiled.signature = {string.format("%q", planned.signature)}`)
	add("compiled.create = function(name, options, customTransport, deps)")
	add('\tif type(name) ~= "string" or #name == 0 or #name > 64 or not string.match(name, "^[%w_]+$") then error("Ion.net: invalid network name", 3) end')
	add("\tlocal opts = options or {}")
	add("\tlocal validateOn = opts.validate == true")
	add("\tlocal statsOn = opts.stats == true")
	add("\tlocal immediateDefault = opts.immediate == true")
	add("\tlocal timeout = opts.timeout or 10")
	add("\tlocal Transport, Dispatch, Safety, Codecs = deps.Transport, deps.Dispatch, deps.Safety, deps.Codecs")
	if hasRpc then
		add("\tlocal RPC_ERR_STR = Codecs.str(1024)")
	end
	add(`\tlocal SIGNATURE = {string.format("%q", planned.signature)}`)
	add(`\tlocal MAX_ID = {maxId}`)
	add("\tlocal closed, dirty, isServer = false, false, false")
	add("\tlocal bridge, wake, activePeers, isPlayerFn, sendRaw, dispatch")
	add("\tlocal hasOnLeave = false")
	add("\tlocal cbGen = 0")
	if hasRpc then
		add("\tlocal nextQid, pendThread, pendChan, pendTimer = 0, {}, {}, {}")
		add("\tlocal rpcHandlers, rpcHandleTok, rpcInFlight = {}, {}, {}")
	end
	add("\tlocal cbs, cbs0, delivers = {}, {}, {}")
	add("\tlocal syncLists, asyncLists = {}, {}")
	add("\tlocal batchLists, viewLists = {}, {}")
	add("\tlocal syncToks, asyncToks, batchToks, viewToks = {}, {}, {}, {}")
	add("\tlocal sentCnt = if statsOn then table.create(MAX_ID, 0) else nil")
	add("\tlocal sentByt = if statsOn then table.create(MAX_ID, 0) else nil")
	add("\tlocal recvCnt = if statsOn then table.create(MAX_ID, 0) else nil")
	add("\tlocal recvByt = if statsOn then table.create(MAX_ID, 0) else nil")

	add([[
	local cRBuf, cRPos, cRCap, cRLim = nil, 0, 0, 0
	local cUBuf, cUPos, cUCap, cULim = nil, 0, 0, 0

	local bRBuf, bRPos, bRCap, bRLim = nil, 0, 0, 0
	local bUBuf, bUPos, bUCap, bULim = nil, 0, 0, 0

	local peerR, peerU = nil, nil
	local dirtyPeersR, dirtyRCount = nil, 0
	local dirtyPeersU, dirtyUCount = nil, 0
	local hasPrivateR, hasPrivateU = false, false
	local pRLast, pRBuf, pRPos, pRCap, pRLim, pRRec = nil, nil, 0, 0, 0, nil
	local pULast, pUBuf, pUPos, pUCap, pULim, pURec = nil, nil, 0, 0, 0, nil

	local function flushCR(keepCap)
		if cRPos > 0 then local n = cRPos; local out = buffer.create(n); buffer.copy(out, 0, cRBuf, 0, n); cRPos = 0; if not keepCap and n <= 16384 and cRCap > 16384 then cRBuf = buffer.create(4096); cRCap = 4096; cRLim = 4096 end; sendRaw(nil, out, false) end
	end
	local function flushCU(keepCap)
		if cUPos > 0 then local n = cUPos; local out = buffer.create(n); buffer.copy(out, 0, cUBuf, 0, n); cUPos = 0; if not keepCap and n <= 16384 and cUCap > 16384 then cUBuf = buffer.create(4096); cUCap = 4096; cULim = 899 end; sendRaw(nil, out, true) end
	end
	local function flushBR(keepCap)
		if bRPos > 0 then local n = bRPos; local out = buffer.create(n); buffer.copy(out, 0, bRBuf, 0, n); bRPos = 0; if not keepCap and n <= 16384 and bRCap > 16384 then bRBuf = buffer.create(4096); bRCap = 4096; bRLim = 4096 end; sendRaw(nil, out, false) end
	end
	local function flushBU(keepCap)
		if bUPos > 0 then local n = bUPos; local out = buffer.create(n); buffer.copy(out, 0, bUBuf, 0, n); bUPos = 0; if not keepCap and n <= 16384 and bUCap > 16384 then bUBuf = buffer.create(4096); bUCap = 4096; bULim = 899 end; sendRaw(nil, out, true) end
	end
	local function switchPeerR(player)
		if peerR == nil then peerR = {}; dirtyPeersR = {} end
		if pRLast ~= nil then
			pRRec.buf, pRRec.pos, pRRec.cap = pRBuf, pRPos, pRCap
			if pRPos > 0 and not pRRec.queued then pRRec.queued = true; dirtyRCount += 1; dirtyPeersR[dirtyRCount] = pRLast end
		end
		local rec = peerR[player]
		if rec == nil then local nb = buffer.create(512); rec = { buf = nb, pos = 0, cap = 512, queued = false }; peerR[player] = rec end
		if not rec.queued then rec.queued = true; dirtyRCount += 1; dirtyPeersR[dirtyRCount] = player end
		pRLast, pRRec, pRBuf, pRPos, pRCap = player, rec, rec.buf, rec.pos, rec.cap
		pRLim = if pRCap < 64512 then pRCap else 64511
	end
	local function switchPeerU(player)
		if peerU == nil then peerU = {}; dirtyPeersU = {} end
		if pULast ~= nil then
			pURec.buf, pURec.pos, pURec.cap = pUBuf, pUPos, pUCap
			if pUPos > 0 and not pURec.queued then pURec.queued = true; dirtyUCount += 1; dirtyPeersU[dirtyUCount] = pULast end
		end
		local rec = peerU[player]
		if rec == nil then local nb = buffer.create(512); rec = { buf = nb, pos = 0, cap = 512, queued = false }; peerU[player] = rec end
		if not rec.queued then rec.queued = true; dirtyUCount += 1; dirtyPeersU[dirtyUCount] = player end
		pULast, pURec, pUBuf, pUPos, pUCap = player, rec, rec.buf, rec.pos, rec.cap
		pULim = if pUCap < 900 then pUCap else 899
	end
	local function flushHotPeerR(keepCap)
		if pRPos > 0 then local n = pRPos; local out = buffer.create(n); buffer.copy(out, 0, pRBuf, 0, n); pRPos = 0; pRRec.pos = 0; if not keepCap and n <= 16384 and pRCap > 16384 then pRBuf = buffer.create(4096); pRCap = 4096; pRLim = 4096; pRRec.buf = pRBuf; pRRec.cap = 4096 end; sendRaw(pRLast, out, false) end
	end
	local function flushHotPeerU(keepCap)
		if pUPos > 0 then local n = pUPos; local out = buffer.create(n); buffer.copy(out, 0, pUBuf, 0, n); pUPos = 0; pURec.pos = 0; if not keepCap and n <= 16384 and pUCap > 16384 then pUBuf = buffer.create(4096); pUCap = 4096; pULim = 899; pURec.buf = pUBuf; pURec.cap = 4096 end; sendRaw(pULast, out, true) end
	end
	local function flushPrivateR()
		if not hasPrivateR then return end
		hasPrivateR = false
		local dc = dirtyRCount
		if dc == 0 then
			if pRLast ~= nil and pRPos > 0 then
				local n = pRPos; local out = buffer.create(n); buffer.copy(out, 0, pRBuf, 0, n); pRPos = 0; pRRec.pos = 0
				if n <= 16384 and pRCap > 16384 then pRBuf = buffer.create(4096); pRCap = 4096; pRLim = 4096; pRRec.buf = pRBuf; pRRec.cap = 4096 end
				sendRaw(pRLast, out, false)
			end
			return
		end
		if pRLast ~= nil then pRRec.buf, pRRec.pos, pRRec.cap = pRBuf, pRPos, pRCap end
		dirtyRCount = 0
		for i = 1, dc do
			local peer = dirtyPeersR[i]; dirtyPeersR[i] = nil
			local rec = peerR[peer]
			if rec ~= nil then
				rec.queued = false
				local n = rec.pos
				if n > 0 then rec.pos = 0; local out = buffer.create(n); buffer.copy(out, 0, rec.buf, 0, n); if n <= 16384 and rec.cap > 16384 then rec.buf = buffer.create(4096); rec.cap = 4096 end; sendRaw(peer, out, false) end
			end
		end
		if pRLast ~= nil then pRBuf, pRPos, pRCap = pRRec.buf, pRRec.pos, pRRec.cap; pRLim = if pRCap < 64512 then pRCap else 64511 end
	end
	local function flushPrivateU()
		if not hasPrivateU then return end
		hasPrivateU = false
		local dc = dirtyUCount
		if dc == 0 then
			if pULast ~= nil and pUPos > 0 then
				local n = pUPos; local out = buffer.create(n); buffer.copy(out, 0, pUBuf, 0, n); pUPos = 0; pURec.pos = 0
				if n <= 16384 and pUCap > 16384 then pUBuf = buffer.create(4096); pUCap = 4096; pULim = 899; pURec.buf = pUBuf; pURec.cap = 4096 end
				sendRaw(pULast, out, true)
			end
			return
		end
		if pULast ~= nil then pURec.buf, pURec.pos, pURec.cap = pUBuf, pUPos, pUCap end
		dirtyUCount = 0
		for i = 1, dc do
			local peer = dirtyPeersU[i]; dirtyPeersU[i] = nil
			local rec = peerU[peer]
			if rec ~= nil then
				rec.queued = false
				local n = rec.pos
				if n > 0 then rec.pos = 0; local out = buffer.create(n); buffer.copy(out, 0, rec.buf, 0, n); if n <= 16384 and rec.cap > 16384 then rec.buf = buffer.create(4096); rec.cap = 4096 end; sendRaw(peer, out, true) end
			end
		end
		if pULast ~= nil then pUBuf, pUPos, pUCap = pURec.buf, pURec.pos, pURec.cap; pULim = if pUCap < 900 then pUCap else 899 end
	end
	local function flushAll()
		if not dirty or closed then return end
		dirty = false
		_aW.buf = nil; _aW.cap = 0; _aDirectW.buf = nil; _aDirectW.cap = 0
		if _aImmW.cap > 16384 then _aImmW.buf = buffer.create(512); _aImmW.cap = 512 end
		if not isServer then flushCR(false); flushCU(false); return end
		flushBR(false); flushBU(false); flushPrivateR(); flushPrivateU()
	end
	local function _appendRawC(lossy, raw)
		if type(raw) ~= "buffer" then error("Ion: expected buffer for raw send", 3) end
		local n = buffer.len(raw); if n == 0 then return end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		if n > lim then error("Ion: raw frame exceeds limit", 3) end
		if immediateDefault then sendRaw(nil, raw, lossy); return end
		if lossy then
			if cUPos > 0 and cUPos + n > flT then flushCU(true) end
			if cUPos == 0 and n >= flT then sendRaw(nil, raw, true); return end
			local np = cUPos + n; if np > cUCap then cUBuf, cUCap, cULim = _growBuf(cUBuf, cUPos, np, flT) end
			buffer.copy(cUBuf, cUPos, raw, 0, n); cUPos = np
			if np >= flT then flushCU(true) elseif not dirty then dirty = true; if wake then wake() end end
		else
			if cRPos > 0 and cRPos + n > flT then flushCR(true) end
			if cRPos == 0 and n >= flT then sendRaw(nil, raw, false); return end
			local np = cRPos + n; if np > cRCap then cRBuf, cRCap, cRLim = _growBuf(cRBuf, cRPos, np, flT) end
			buffer.copy(cRBuf, cRPos, raw, 0, n); cRPos = np
			if np >= flT then flushCR(true) elseif not dirty then dirty = true; if wake then wake() end end
		end
	end
	local function _appendRawP(lossy, player, raw)
		if type(raw) ~= "buffer" then error("Ion: expected buffer for raw send", 3) end
		local n = buffer.len(raw); if n == 0 then return end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		if n > lim then error("Ion: raw frame exceeds limit", 3) end
		if immediateDefault then sendRaw(player, raw, lossy); return end
		if lossy then
			if bUPos > 0 then flushBU(true) end; if player ~= pULast then switchPeerU(player) end
			if pUPos > 0 and pUPos + n > flT then flushHotPeerU(true) end
			if pUPos == 0 and n >= flT then sendRaw(player, raw, true); return end
			local np = pUPos + n; if np > pUCap then pUBuf, pUCap, pULim = _growBuf(pUBuf, pUPos, np, flT); pURec.buf, pURec.cap = pUBuf, pUCap end
			buffer.copy(pUBuf, pUPos, raw, 0, n); pUPos = np
			if np >= flT then flushHotPeerU(true) else hasPrivateU = true; if not dirty then dirty = true; if wake then wake() end end end
		else
			if bRPos > 0 then flushBR(true) end; if player ~= pRLast then switchPeerR(player) end
			if pRPos > 0 and pRPos + n > flT then flushHotPeerR(true) end
			if pRPos == 0 and n >= flT then sendRaw(player, raw, false); return end
			local np = pRPos + n; if np > pRCap then pRBuf, pRCap, pRLim = _growBuf(pRBuf, pRPos, np, flT); pRRec.buf, pRRec.cap = pRBuf, pRCap end
			buffer.copy(pRBuf, pRPos, raw, 0, n); pRPos = np
			if np >= flT then flushHotPeerR(true) else hasPrivateR = true; if not dirty then dirty = true; if wake then wake() end end end
		end
	end
	local function _appendRawB(lossy, raw)
		if type(raw) ~= "buffer" then error("Ion: expected buffer for raw send", 3) end
		local n = buffer.len(raw); if n == 0 then return end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		if n > lim then error("Ion: raw frame exceeds limit", 3) end
		if immediateDefault then sendRaw(nil, raw, lossy); return end
		if lossy then
			if hasPrivateU then flushPrivateU() end
			if bUPos > 0 and bUPos + n > flT then flushBU(true) end
			if bUPos == 0 and n >= flT then sendRaw(nil, raw, true); return end
			local np = bUPos + n; if np > bUCap then bUBuf, bUCap, bULim = _growBuf(bUBuf, bUPos, np, flT) end
			buffer.copy(bUBuf, bUPos, raw, 0, n); bUPos = np
			if np >= flT then flushBU(true) elseif not dirty then dirty = true; if wake then wake() end end
		else
			if hasPrivateR then flushPrivateR() end
			if bRPos > 0 and bRPos + n > flT then flushBR(true) end
			if bRPos == 0 and n >= flT then sendRaw(nil, raw, false); return end
			local np = bRPos + n; if np > bRCap then bRBuf, bRCap, bRLim = _growBuf(bRBuf, bRPos, np, flT) end
			buffer.copy(bRBuf, bRPos, raw, 0, n); bRPos = np
			if np >= flT then flushBR(true) elseif not dirty then dirty = true; if wake then wake() end end
		end
	end
	local function _writePrimMany(pKind, b, p, items, idx, cnt)
		local last = idx + cnt - 1
		if pKind == 1 then for i = idx, last do buffer.writeu8(b, p, items[i]); p += 1 end
		elseif pKind == 2 then for i = idx, last do buffer.writeu16(b, p, items[i]); p += 2 end
		elseif pKind == 3 then for i = idx, last do buffer.writeu32(b, p, items[i]); p += 4 end
		elseif pKind == 4 then for i = idx, last do buffer.writei8(b, p, items[i]); p += 1 end
		elseif pKind == 5 then for i = idx, last do buffer.writei16(b, p, items[i]); p += 2 end
		elseif pKind == 6 then for i = idx, last do buffer.writei32(b, p, items[i]); p += 4 end
		elseif pKind == 7 then for i = idx, last do buffer.writef32(b, p, items[i]); p += 4 end
		elseif pKind == 8 then for i = idx, last do buffer.writef64(b, p, items[i]); p += 8 end
		elseif pKind == 9 then for i = idx, last do buffer.writeu8(b, p, if items[i] then 1 else 0); p += 1 end
		elseif pKind == 10 then
			if HAS_VEC3_OPS and NATIVE_VEC3 then for i = idx, last do buffer.writevectorf32x3(b, p, items[i]); p += 12 end
			else for i = idx, last do local _v = items[i]; buffer.writef32(b, p, _v.X); buffer.writef32(b, p + 4, _v.Y); buffer.writef32(b, p + 8, _v.Z); p += 12 end end
		end
		return p
	end
	local function _readPrimMany(pKind, b, p, arr, cnt)
		if pKind == 1 then for j = 1, cnt do arr[j] = buffer.readu8(b, p); p += 1 end
		elseif pKind == 2 then for j = 1, cnt do arr[j] = buffer.readu16(b, p); p += 2 end
		elseif pKind == 3 then for j = 1, cnt do arr[j] = buffer.readu32(b, p); p += 4 end
		elseif pKind == 4 then for j = 1, cnt do arr[j] = buffer.readi8(b, p); p += 1 end
		elseif pKind == 5 then for j = 1, cnt do arr[j] = buffer.readi16(b, p); p += 2 end
		elseif pKind == 6 then for j = 1, cnt do arr[j] = buffer.readi32(b, p); p += 4 end
		elseif pKind == 7 then for j = 1, cnt do arr[j] = buffer.readf32(b, p); p += 4 end
		elseif pKind == 8 then for j = 1, cnt do arr[j] = buffer.readf64(b, p); p += 8 end
		elseif pKind == 9 then for j = 1, cnt do arr[j] = buffer.readu8(b, p) == 1; p += 1 end
		elseif pKind == 10 then
			if HAS_VEC3_OPS and NATIVE_VEC3 then for j = 1, cnt do arr[j] = buffer.readvectorf32x3(b, p); p += 12 end
			elseif NATIVE_VEC3 then for j = 1, cnt do arr[j] = vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)); p += 12 end
			else for j = 1, cnt do arr[j] = makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)); p += 12 end end
		end
		return p
	end
	local function _emitBatchChunk(mode, lossy, id, hdrB, isImm, player, buf, payloadOff, payloadLen, cnt)
		local vSz = if cnt < 128 then 1 elseif cnt < 16384 then 2 else 3
		local tot = 1 + hdrB + vSz + payloadLen
		local out = buffer.create(tot)
		buffer.writeu8(out, 0, 254)
		local p = 1
		if hdrB == 1 then buffer.writeu8(out, p, id); p += 1 else buffer.writeu8(out, p, 255); buffer.writeu16(out, p + 1, id); p += 3 end
		p = writeVarUint(out, p, cnt)
		if payloadLen > 0 then buffer.copy(out, p, buf, payloadOff, payloadLen) end
		if isImm then
			sendRaw(if mode == 2 then player else nil, out, lossy)
		elseif mode == 1 then _appendRawC(lossy, out)
		elseif mode == 2 then _appendRawP(lossy, player, out)
		else _appendRawB(lossy, out) end
		if statsOn then
			local rec = if mode == 3 then #bridge.players() else 1
			sentCnt[id] += cnt * rec; sentByt[id] += payloadLen * rec
		end
	end
	local function _sendManyShared(mode, lossy, id, hdrB, isImm, fsz, pKind, wAt, wFn, player, items)
		if closed then error("Ion: network is destroyed", 3) end
		if type(items) ~= "table" then error("Ion: sendMany expects an array table", 3) end
		local n = #items; if n == 0 then return end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		if fsz ~= nil then
			local maxPer = math.max(1, (flT - (1 + hdrB + 4)) // fsz)
			local idx = 1
			local usePrim = pKind > 0 and not validateOn
			while idx <= n do
				local cnt = n - idx + 1; if cnt > maxPer then cnt = maxPer end
				local pLen = cnt * fsz
				local vSz = if cnt < 128 then 1 elseif cnt < 16384 then 2 else 3
				local tot = 1 + hdrB + vSz + pLen
				if tot > lim then error("Ion: batch exceeds limit", 3) end
				if not isImm and not immediateDefault then
					local dst, pos
					if mode == 1 then
						if lossy then
							if cUPos > 0 and cUPos + tot > flT then flushCU(true) end
							local np = cUPos + tot
							if np > cUCap then cUBuf, cUCap, cULim = _growBuf(cUBuf, cUPos, np, flT) end
							dst, pos = cUBuf, cUPos; cUPos = np
						else
							if cRPos > 0 and cRPos + tot > flT then flushCR(true) end
							local np = cRPos + tot
							if np > cRCap then cRBuf, cRCap, cRLim = _growBuf(cRBuf, cRPos, np, flT) end
							dst, pos = cRBuf, cRPos; cRPos = np
						end
					elseif mode == 2 then
						if lossy then
							if bUPos > 0 then flushBU(true) end; if player ~= pULast then switchPeerU(player) end
							if pUPos > 0 and pUPos + tot > flT then flushHotPeerU(true) end
							local np = pUPos + tot
							if np > pUCap then pUBuf, pUCap, pULim = _growBuf(pUBuf, pUPos, np, flT); pURec.buf, pURec.cap = pUBuf, pUCap end
							dst, pos = pUBuf, pUPos; pUPos = np
						else
							if bRPos > 0 then flushBR(true) end; if player ~= pRLast then switchPeerR(player) end
							if pRPos > 0 and pRPos + tot > flT then flushHotPeerR(true) end
							local np = pRPos + tot
							if np > pRCap then pRBuf, pRCap, pRLim = _growBuf(pRBuf, pRPos, np, flT); pRRec.buf, pRRec.cap = pRBuf, pRCap end
							dst, pos = pRBuf, pRPos; pRPos = np
						end
					else
						if lossy then
							if hasPrivateU then flushPrivateU() end
							if bUPos > 0 and bUPos + tot > flT then flushBU(true) end
							local np = bUPos + tot
							if np > bUCap then bUBuf, bUCap, bULim = _growBuf(bUBuf, bUPos, np, flT) end
							dst, pos = bUBuf, bUPos; bUPos = np
						else
							if hasPrivateR then flushPrivateR() end
							if bRPos > 0 and bRPos + tot > flT then flushBR(true) end
							local np = bRPos + tot
							if np > bRCap then bRBuf, bRCap, bRLim = _growBuf(bRBuf, bRPos, np, flT) end
							dst, pos = bRBuf, bRPos; bRPos = np
						end
					end
					buffer.writeu8(dst, pos, 254); pos += 1
					if hdrB == 1 then buffer.writeu8(dst, pos, id); pos += 1 else buffer.writeu8(dst, pos, 255); buffer.writeu16(dst, pos + 1, id); pos += 3 end
					pos = writeVarUint(dst, pos, cnt)
					if usePrim then _writePrimMany(pKind, dst, pos, items, idx, cnt)
					elseif wAt ~= nil then for j = 0, cnt - 1 do wAt(dst, pos, items[idx + j]); pos += fsz end
					else _aDirectW.buf, _aDirectW.pos, _aDirectW.cap = dst, pos, buffer.len(dst); for j = 0, cnt - 1 do wFn(_aDirectW, items[idx + j]) end; _aDirectW.buf = nil; _aDirectW.cap = 0 end
					if mode == 1 then
						if lossy then if cUPos >= flT then flushCU(true) elseif not dirty then dirty = true; if wake then wake() end end
						else if cRPos >= flT then flushCR(true) elseif not dirty then dirty = true; if wake then wake() end end end
					elseif mode == 2 then
						if lossy then if pUPos >= flT then flushHotPeerU(true) else hasPrivateU = true; if not dirty then dirty = true; if wake then wake() end end end
						else if pRPos >= flT then flushHotPeerR(true) else hasPrivateR = true; if not dirty then dirty = true; if wake then wake() end end end end
					else
						if lossy then if bUPos >= flT then flushBU(true) elseif not dirty then dirty = true; if wake then wake() end end
						else if bRPos >= flT then flushBR(true) elseif not dirty then dirty = true; if wake then wake() end end end
					end
					if statsOn then
						local rec = if mode == 3 then #bridge.players() else 1
						sentCnt[id] += cnt * rec; sentByt[id] += pLen * rec
					end
				else
					_aBatchStage.pos = 0; local sb = ensure(_aBatchStage, pLen)
					if usePrim then _writePrimMany(pKind, sb, 0, items, idx, cnt)
					elseif wAt ~= nil then local sp = 0; for j = 0, cnt - 1 do wAt(sb, sp, items[idx + j]); sp += fsz end
					else for j = 0, cnt - 1 do wFn(_aBatchStage, items[idx + j]) end; sb = _aBatchStage.buf end
					_emitBatchChunk(mode, lossy, id, hdrB, isImm, player, sb, 0, pLen, cnt)
				end
				idx += cnt
			end
			return
		end
		local idx = 1
		local hdrOv = 1 + hdrB + 4
		while idx <= n do
			_aBatchStage.pos = 0
			local cnt = 0
			while idx <= n do
				local before = _aBatchStage.pos
				wFn(_aBatchStage, items[idx])
				local itemLen = _aBatchStage.pos - before
				if itemLen + hdrOv > lim then error("Ion: batch item exceeds limit", 3) end
				if cnt > 0 and hdrOv + _aBatchStage.pos > flT then _aBatchStage.pos = before; break end
				cnt += 1; idx += 1
				if hdrOv + _aBatchStage.pos >= flT then break end
			end
			_emitBatchChunk(mode, lossy, id, hdrB, isImm, player, _aBatchStage.buf, 0, _aBatchStage.pos, cnt)
		end
	end
]])

	-- Emit shared compact send helpers (keeps compiled.create tiny -> 100% Luau native codegen!)
	if hasToServer then
		add([[
	local function _cFixedSlow(lossy, id, total, wAt, v)
		if lossy then
			if cUPos > 0 and cUPos + total > 900 then flushCU() end
			local np = cUPos + total
			if np > cUCap then cUBuf, cUCap, cULim = _growBuf(cUBuf, cUPos, np, 900) end
			buffer.writeu8(cUBuf, cUPos, id)
			if wAt ~= nil then wAt(cUBuf, cUPos + 1, v) end
			cUPos = np
			if np >= 900 then flushCU() elseif not dirty then dirty = true; if wake then wake() end end
		else
			if cRPos > 0 and cRPos + total > 64512 then flushCR(true) end
			local np = cRPos + total
			if np > cRCap then cRBuf, cRCap, cRLim = _growBuf(cRBuf, cRPos, np, 64512) end
			buffer.writeu8(cRBuf, cRPos, id)
			if wAt ~= nil then wAt(cRBuf, cRPos + 1, v) end
			cRPos = np
			if np >= 64512 then flushCR(true) elseif not dirty then dirty = true; if wake then wake() end end
		end
	end
	local function _cVarFastU(id, wFn, v)
		if closed then error("Ion: network is destroyed", 3) end
		local prev = cUPos
		if prev + 1 > cUCap then cUBuf, cUCap, cULim = _growBuf(cUBuf, prev, prev + 1, 900) end
		buffer.writeu8(cUBuf, prev, id)
		_aW.buf, _aW.pos, _aW.cap = cUBuf, prev + 1, cUCap
		wFn(_aW, v)
		local np = _aW.pos
		if _aW.cap ~= cUCap then cUBuf, cUCap = _aW.buf, _aW.cap; cULim = if cUCap < 900 then cUCap else 899 end
		local msgBytes = np - prev
		if msgBytes > 900 then error("Ion: message exceeds limit", 3) end
		if prev > 0 and np > 900 then
			local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, cUBuf, prev, msgBytes)
			cUPos = prev; flushCU()
			if msgBytes > cUCap then cUBuf, cUCap, cULim = _growBuf(cUBuf, 0, msgBytes, 900) end
			buffer.copy(cUBuf, 0, tmp, 0, msgBytes); np = msgBytes
		end
		cUPos = np
		if np >= 900 then flushCU() elseif not dirty then dirty = true; if wake then wake() end end
	end
	local function _cVarFastR(id, wFn, v)
		if closed then error("Ion: network is destroyed", 3) end
		local prev = cRPos
		if prev + 1 > cRCap then cRBuf, cRCap, cRLim = _growBuf(cRBuf, prev, prev + 1, 64512) end
		buffer.writeu8(cRBuf, prev, id)
		_aW.buf, _aW.pos, _aW.cap = cRBuf, prev + 1, cRCap
		wFn(_aW, v)
		local np = _aW.pos
		if _aW.cap ~= cRCap then cRBuf, cRCap = _aW.buf, _aW.cap; cRLim = if cRCap < 64512 then cRCap else 64511 end
		local msgBytes = np - prev
		if msgBytes > 65536 then error("Ion: message exceeds limit", 3) end
		if prev > 0 and np > 64512 then
			local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, cRBuf, prev, msgBytes)
			cRPos = prev; flushCR(true)
			if msgBytes > cRCap then cRBuf, cRCap, cRLim = _growBuf(cRBuf, 0, msgBytes, 64512) end
			buffer.copy(cRBuf, 0, tmp, 0, msgBytes); np = msgBytes
		end
		cRPos = np
		if np >= 64512 then flushCR(true) elseif not dirty then dirty = true; if wake then wake() end end
	end
	local function _cGeneralSend(lossy, id, hdrB, isImm, writeMsg, a1, a2, a3, a4, a5, a6, a7, a8)
		if isServer then error("Ion: channel can only be sent from client", 3) end
		if closed then error("Ion: network is destroyed", 3) end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		if isImm then
			_aImmW.pos = 0
			local total = writeMsg(_aImmW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			if total > lim then _aImmW.pos = 0; error("Ion: message exceeds limit", 3) end
			local out = buffer.create(total); buffer.copy(out, 0, _aImmW.buf, 0, total)
			if statsOn then sentCnt[id] += 1; sentByt[id] += total - hdrB end
			sendRaw(nil, out, lossy)
			return
		end
		if lossy then
			local prev = cUPos
			if cUBuf == nil then cUBuf, cUCap, cULim = _growBuf(nil, 0, 512, flT) end
			_aW.buf, _aW.pos, _aW.cap = cUBuf, prev, cUCap
			local msgBytes = writeMsg(_aW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			local np = _aW.pos
			if _aW.cap ~= cUCap then cUBuf, cUCap = _aW.buf, _aW.cap; cULim = if cUCap < flT then cUCap else flT - 1 end
			if msgBytes > lim then error("Ion: message exceeds limit", 3) end
			if prev > 0 and np > flT then
				local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, cUBuf, prev, msgBytes)
				cUPos = prev; flushCU(true)
				if msgBytes > cUCap then cUBuf, cUCap, cULim = _growBuf(cUBuf, 0, msgBytes, flT) end
				buffer.copy(cUBuf, 0, tmp, 0, msgBytes); np = msgBytes
			end
			cUPos = np
			if statsOn then sentCnt[id] += 1; sentByt[id] += msgBytes - hdrB end
			if np >= flT then flushCU(true) elseif not dirty then dirty = true; if wake then wake() end end
		else
			local prev = cRPos
			if cRBuf == nil then cRBuf, cRCap, cRLim = _growBuf(nil, 0, 512, flT) end
			_aW.buf, _aW.pos, _aW.cap = cRBuf, prev, cRCap
			local msgBytes = writeMsg(_aW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			local np = _aW.pos
			if _aW.cap ~= cRCap then cRBuf, cRCap = _aW.buf, _aW.cap; cRLim = if cRCap < flT then cRCap else flT - 1 end
			if msgBytes > lim then error("Ion: message exceeds limit", 3) end
			if prev > 0 and np > flT then
				local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, cRBuf, prev, msgBytes)
				cRPos = prev; flushCR(true)
				if msgBytes > cRCap then cRBuf, cRCap, cRLim = _growBuf(cRBuf, 0, msgBytes, flT) end
				buffer.copy(cRBuf, 0, tmp, 0, msgBytes); np = msgBytes
			end
			cRPos = np
			if statsOn then sentCnt[id] += 1; sentByt[id] += msgBytes - hdrB end
			if np >= flT then flushCR(true) elseif not dirty then dirty = true; if wake then wake() end end
		end
	end
]])
	end

	if hasToClient then
		add([[
	local function _pFixedSlow(lossy, id, total, wAt, v)
		if lossy then
			if pUPos > 0 and pUPos + total > 900 then flushHotPeerU(true) end
			local np = pUPos + total
			if np > pUCap then pUBuf, pUCap, pULim = _growBuf(pUBuf, pUPos, np, 900); pURec.buf, pURec.cap = pUBuf, pUCap end
			buffer.writeu8(pUBuf, pUPos, id)
			if wAt ~= nil then wAt(pUBuf, pUPos + 1, v) end
			pUPos = np
			if np >= 900 then flushHotPeerU(true) else hasPrivateU = true; if not dirty then dirty = true; if wake then wake() end end end
		else
			if pRPos > 0 and pRPos + total > 64512 then flushHotPeerR(true) end
			local np = pRPos + total
			if np > pRCap then pRBuf, pRCap, pRLim = _growBuf(pRBuf, pRPos, np, 64512); pRRec.buf, pRRec.cap = pRBuf, pRCap end
			buffer.writeu8(pRBuf, pRPos, id)
			if wAt ~= nil then wAt(pRBuf, pRPos + 1, v) end
			pRPos = np
			if np >= 64512 then flushHotPeerR(true) else hasPrivateR = true; if not dirty then dirty = true; if wake then wake() end end end
		end
	end
	local function _bFixedSlow(lossy, id, total, wAt, v)
		if lossy then
			if bUPos > 0 and bUPos + total > 900 then flushBU(true) end
			local np = bUPos + total
			if np > bUCap then bUBuf, bUCap, bULim = _growBuf(bUBuf, bUPos, np, 900) end
			buffer.writeu8(bUBuf, bUPos, id)
			if wAt ~= nil then wAt(bUBuf, bUPos + 1, v) end
			bUPos = np
			if np >= 900 then flushBU(true) elseif not dirty then dirty = true; if wake then wake() end end
		else
			if bRPos > 0 and bRPos + total > 64512 then flushBR(true) end
			local np = bRPos + total
			if np > bRCap then bRBuf, bRCap, bRLim = _growBuf(bRBuf, bRPos, np, 64512) end
			buffer.writeu8(bRBuf, bRPos, id)
			if wAt ~= nil then wAt(bRBuf, bRPos + 1, v) end
			bRPos = np
			if np >= 64512 then flushBR(true) elseif not dirty then dirty = true; if wake then wake() end end
		end
	end
	local function _pVarFastU(id, wFn, player, v)
		if closed then error("Ion: network is destroyed", 3) end
		if player ~= pULast then
			if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
			if bUPos > 0 then flushBU(true) end
			switchPeerU(player)
		else
			if not hasOnLeave then if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end end
			if bUPos > 0 then flushBU(true) end
		end
		local prev = pUPos
		if prev + 1 > pUCap then pUBuf, pUCap, pULim = _growBuf(pUBuf, prev, prev + 1, 900); pURec.buf, pURec.cap = pUBuf, pUCap end
		buffer.writeu8(pUBuf, prev, id)
		_aW.buf, _aW.pos, _aW.cap = pUBuf, prev + 1, pUCap
		wFn(_aW, v)
		local np = _aW.pos
		if _aW.cap ~= pUCap then pUBuf, pUCap = _aW.buf, _aW.cap; pULim = if pUCap < 900 then pUCap else 899; pURec.buf, pURec.cap = pUBuf, pUCap end
		local msgBytes = np - prev
		if msgBytes > 900 then error("Ion: message exceeds limit", 3) end
		if prev > 0 and np > 900 then
			local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, pUBuf, prev, msgBytes)
			pUPos = prev; flushHotPeerU(true)
			if msgBytes > pUCap then pUBuf, pUCap, pULim = _growBuf(pUBuf, 0, msgBytes, 900); pURec.buf, pURec.cap = pUBuf, pUCap end
			buffer.copy(pUBuf, 0, tmp, 0, msgBytes); np = msgBytes
		end
		pUPos = np
		if np >= 900 then flushHotPeerU(true) else if not hasPrivateU then hasPrivateU = true end; if not dirty then dirty = true; if wake then wake() end end end
	end
	local function _pVarFastR(id, wFn, player, v)
		if closed then error("Ion: network is destroyed", 3) end
		if player ~= pRLast then
			if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
			if bRPos > 0 then flushBR(true) end
			switchPeerR(player)
		else
			if not hasOnLeave then if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end end
			if bRPos > 0 then flushBR(true) end
		end
		local prev = pRPos
		if prev + 1 > pRCap then pRBuf, pRCap, pRLim = _growBuf(pRBuf, prev, prev + 1, 64512); pRRec.buf, pRRec.cap = pRBuf, pRCap end
		buffer.writeu8(pRBuf, prev, id)
		_aW.buf, _aW.pos, _aW.cap = pRBuf, prev + 1, pRCap
		wFn(_aW, v)
		local np = _aW.pos
		if _aW.cap ~= pRCap then pRBuf, pRCap = _aW.buf, _aW.cap; pRLim = if pRCap < 64512 then pRCap else 64511; pRRec.buf, pRRec.cap = pRBuf, pRCap end
		local msgBytes = np - prev
		if msgBytes > 65536 then error("Ion: message exceeds limit", 3) end
		if prev > 0 and np > 64512 then
			local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, pRBuf, prev, msgBytes)
			pRPos = prev; flushHotPeerR(true)
			if msgBytes > pRCap then pRBuf, pRCap, pRLim = _growBuf(pRBuf, 0, msgBytes, 64512); pRRec.buf, pRRec.cap = pRBuf, pRCap end
			buffer.copy(pRBuf, 0, tmp, 0, msgBytes); np = msgBytes
		end
		pRPos = np
		if np >= 64512 then flushHotPeerR(true) else if not hasPrivateR then hasPrivateR = true end; if not dirty then dirty = true; if wake then wake() end end end
	end
	local function _bVarFastU(id, wFn, v)
		if closed then error("Ion: network is destroyed", 3) end
		if hasPrivateU then flushPrivateU() end
		local prev = bUPos
		if prev + 1 > bUCap then bUBuf, bUCap, bULim = _growBuf(bUBuf, prev, prev + 1, 900) end
		buffer.writeu8(bUBuf, prev, id)
		_aW.buf, _aW.pos, _aW.cap = bUBuf, prev + 1, bUCap
		wFn(_aW, v)
		local np = _aW.pos
		if _aW.cap ~= bUCap then bUBuf, bUCap = _aW.buf, _aW.cap; bULim = if bUCap < 900 then bUCap else 899 end
		local msgBytes = np - prev
		if msgBytes > 900 then error("Ion: message exceeds limit", 3) end
		if prev > 0 and np > 900 then
			local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, bUBuf, prev, msgBytes)
			bUPos = prev; flushBU(true)
			if msgBytes > bUCap then bUBuf, bUCap, bULim = _growBuf(bUBuf, 0, msgBytes, 900) end
			buffer.copy(bUBuf, 0, tmp, 0, msgBytes); np = msgBytes
		end
		bUPos = np
		if np >= 900 then flushBU(true) elseif not dirty then dirty = true; if wake then wake() end end
	end
	local function _bVarFastR(id, wFn, v)
		if closed then error("Ion: network is destroyed", 3) end
		if hasPrivateR then flushPrivateR() end
		local prev = bRPos
		if prev + 1 > bRCap then bRBuf, bRCap, bRLim = _growBuf(bRBuf, prev, prev + 1, 64512) end
		buffer.writeu8(bRBuf, prev, id)
		_aW.buf, _aW.pos, _aW.cap = bRBuf, prev + 1, bRCap
		wFn(_aW, v)
		local np = _aW.pos
		if _aW.cap ~= bRCap then bRBuf, bRCap = _aW.buf, _aW.cap; bRLim = if bRCap < 64512 then bRCap else 64511 end
		local msgBytes = np - prev
		if msgBytes > 65536 then error("Ion: message exceeds limit", 3) end
		if prev > 0 and np > 64512 then
			local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, bRBuf, prev, msgBytes)
			bRPos = prev; flushBR(true)
			if msgBytes > bRCap then bRBuf, bRCap, bRLim = _growBuf(bRBuf, 0, msgBytes, 64512) end
			buffer.copy(bRBuf, 0, tmp, 0, msgBytes); np = msgBytes
		end
		bRPos = np
		if np >= 64512 then flushBR(true) elseif not dirty then dirty = true; if wake then wake() end end
	end
	local function _pGeneralSend(lossy, id, hdrB, isImm, writeMsg, player, a1, a2, a3, a4, a5, a6, a7, a8)
		if not isServer then error("Ion: channel can only be sent from server", 3) end
		if closed then error("Ion: network is destroyed", 3) end
		if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		if isImm then
			_aImmW.pos = 0
			local total = writeMsg(_aImmW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			if total > lim then _aImmW.pos = 0; error("Ion: message exceeds limit", 3) end
			local out = buffer.create(total); buffer.copy(out, 0, _aImmW.buf, 0, total)
			if statsOn then sentCnt[id] += 1; sentByt[id] += total - hdrB end
			sendRaw(player, out, lossy)
			return
		end
		if lossy then
			if bUPos > 0 then flushBU() end
			if player ~= pULast then switchPeerU(player) end
			local prev = pUPos
			_aW.buf, _aW.pos, _aW.cap = pUBuf, prev, pUCap
			local msgBytes = writeMsg(_aW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			local np = _aW.pos
			if _aW.cap ~= pUCap then pUBuf, pUCap = _aW.buf, _aW.cap; pULim = if pUCap < flT then pUCap else flT - 1; pURec.buf, pURec.cap = pUBuf, pUCap end
			if msgBytes > lim then error("Ion: message exceeds limit", 3) end
			if prev > 0 and np > flT then
				local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, pUBuf, prev, msgBytes)
				pUPos = prev; flushHotPeerU()
				if msgBytes > pUCap then pUBuf, pUCap, pULim = _growBuf(pUBuf, 0, msgBytes, flT); pURec.buf, pURec.cap = pUBuf, pUCap end
				buffer.copy(pUBuf, 0, tmp, 0, msgBytes); np = msgBytes
			end
			pUPos = np
			if statsOn then sentCnt[id] += 1; sentByt[id] += msgBytes - hdrB end
			if np >= flT then flushHotPeerU() else hasPrivateU = true; if not dirty then dirty = true; if wake then wake() end end end
		else
			if bRPos > 0 then flushBR() end
			if player ~= pRLast then switchPeerR(player) end
			local prev = pRPos
			_aW.buf, _aW.pos, _aW.cap = pRBuf, prev, pRCap
			local msgBytes = writeMsg(_aW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			local np = _aW.pos
			if _aW.cap ~= pRCap then pRBuf, pRCap = _aW.buf, _aW.cap; pRLim = if pRCap < flT then pRCap else flT - 1; pRRec.buf, pRRec.cap = pRBuf, pRCap end
			if msgBytes > lim then error("Ion: message exceeds limit", 3) end
			if prev > 0 and np > flT then
				local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, pRBuf, prev, msgBytes)
				pRPos = prev; flushHotPeerR()
				if msgBytes > pRCap then pRBuf, pRCap, pRLim = _growBuf(pRBuf, 0, msgBytes, flT); pRRec.buf, pRRec.cap = pRBuf, pRCap end
				buffer.copy(pRBuf, 0, tmp, 0, msgBytes); np = msgBytes
			end
			pRPos = np
			if statsOn then sentCnt[id] += 1; sentByt[id] += msgBytes - hdrB end
			if np >= flT then flushHotPeerR() else hasPrivateR = true; if not dirty then dirty = true; if wake then wake() end end end
		end
	end
	local function _bGeneralSend(lossy, id, hdrB, isImm, writeMsg, a1, a2, a3, a4, a5, a6, a7, a8)
		if not isServer then error("Ion: channel can only be broadcast from server", 3) end
		if closed then error("Ion: network is destroyed", 3) end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		if isImm then
			_aImmW.pos = 0
			local total = writeMsg(_aImmW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			if total > lim then _aImmW.pos = 0; error("Ion: message exceeds limit", 3) end
			local out = buffer.create(total); buffer.copy(out, 0, _aImmW.buf, 0, total)
			if statsOn then local nr = #bridge.players(); sentCnt[id] += nr; sentByt[id] += (total - hdrB) * nr end
			sendRaw(nil, out, lossy)
			return
		end
		if lossy then
			if hasPrivateU then flushPrivateU() end
			local prev = bUPos
			if bUBuf == nil then bUBuf, bUCap, bULim = _growBuf(nil, 0, 512, flT) end
			_aW.buf, _aW.pos, _aW.cap = bUBuf, prev, bUCap
			local msgBytes = writeMsg(_aW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			local np = _aW.pos
			if _aW.cap ~= bUCap then bUBuf, bUCap = _aW.buf, _aW.cap; bULim = if bUCap < flT then bUCap else flT - 1 end
			if msgBytes > lim then error("Ion: message exceeds limit", 3) end
			if prev > 0 and np > flT then
				local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, bUBuf, prev, msgBytes)
				bUPos = prev; flushBU()
				if msgBytes > bUCap then bUBuf, bUCap, bULim = _growBuf(bUBuf, 0, msgBytes, flT) end
				buffer.copy(bUBuf, 0, tmp, 0, msgBytes); np = msgBytes
			end
			bUPos = np
			if statsOn then local nr = #bridge.players(); sentCnt[id] += nr; sentByt[id] += (msgBytes - hdrB) * nr end
			if np >= flT then flushBU() elseif not dirty then dirty = true; if wake then wake() end end
		else
			if hasPrivateR then flushPrivateR() end
			local prev = bRPos
			if bRBuf == nil then bRBuf, bRCap, bRLim = _growBuf(nil, 0, 512, flT) end
			_aW.buf, _aW.pos, _aW.cap = bRBuf, prev, bRCap
			local msgBytes = writeMsg(_aW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
			local np = _aW.pos
			if _aW.cap ~= bRCap then bRBuf, bRCap = _aW.buf, _aW.cap; bRLim = if bRCap < flT then bRCap else flT - 1 end
			if msgBytes > lim then error("Ion: message exceeds limit", 3) end
			if prev > 0 and np > flT then
				local tmp = buffer.create(msgBytes); buffer.copy(tmp, 0, bRBuf, prev, msgBytes)
				bRPos = prev; flushBR()
				if msgBytes > bRCap then bRBuf, bRCap, bRLim = _growBuf(bRBuf, 0, msgBytes, flT) end
				buffer.copy(bRBuf, 0, tmp, 0, msgBytes); np = msgBytes
			end
			bRPos = np
			if statsOn then local nr = #bridge.players(); sentCnt[id] += nr; sentByt[id] += (msgBytes - hdrB) * nr end
			if np >= flT then flushBR() elseif not dirty then dirty = true; if wake then wake() end end
		end
	end
	local function _sendListShared(lossy, id, hdrB, isImm, writeMsg, players, a1, a2, a3, a4, a5, a6, a7, a8)
		if not isServer then error("Ion: channel can only be sent from server", 3) end
		if closed then error("Ion: network is destroyed", 3) end
		local nPlayers = #players; if nPlayers == 0 then return end
		local lim = if lossy then 900 else 65536
		local flT = if lossy then 900 else 64512
		_aImmW.pos = 0
		local total = writeMsg(_aImmW, validateOn, a1, a2, a3, a4, a5, a6, a7, a8)
		if total > lim then _aImmW.pos = 0; error("Ion: message exceeds limit", 3) end
		if isImm then
			local srcBuf = buffer.create(total); buffer.copy(srcBuf, 0, _aImmW.buf, 0, total)
			local sc = 0
			for i = 1, nPlayers do
				local p = players[i]
				if (activePeers ~= nil and activePeers[p]) or (activePeers == nil and isPlayerFn(p)) then sendRaw(p, srcBuf, lossy); sc += 1 end
			end
			if statsOn then sentCnt[id] += sc; sentByt[id] += (total - hdrB) * sc end
			return
		end
		local srcBuf = _aImmW.buf
		local sc = 0
		local anyQueued = false
		if lossy then
			if bUPos > 0 then flushBU() end
			if peerU == nil then peerU = {}; dirtyPeersU = {} end
			if pULast ~= nil then
				pURec.buf, pURec.pos, pURec.cap = pUBuf, pUPos, pUCap
				if pUPos > 0 and not pURec.queued then pURec.queued = true; dirtyUCount += 1; dirtyPeersU[dirtyUCount] = pULast end
			end
			for i = 1, nPlayers do
				local p = players[i]
				if (activePeers ~= nil and activePeers[p]) or (activePeers == nil and isPlayerFn(p)) then
					local rec = peerU[p]
					if rec == nil then local nb = buffer.create(512); rec = { buf = nb, pos = 0, cap = 512, queued = false }; peerU[p] = rec end
					local rPos = rec.pos
					if rPos > 0 and rPos + total > flT then
						local out = buffer.create(rPos); buffer.copy(out, 0, rec.buf, 0, rPos); rec.pos = 0; rPos = 0; sendRaw(p, out, true)
					end
					if rPos + total > rec.cap then local nb, nc = _growBuf(rec.buf, rPos, rPos + total, flT); rec.buf, rec.cap = nb, nc end
					buffer.copy(rec.buf, rPos, srcBuf, 0, total); rPos += total
					if rPos >= flT then
						local out = buffer.create(rPos); buffer.copy(out, 0, rec.buf, 0, rPos); rec.pos = 0; sendRaw(p, out, true)
					else
						rec.pos = rPos
						if not rec.queued then rec.queued = true; dirtyUCount += 1; dirtyPeersU[dirtyUCount] = p end
						anyQueued = true
					end
					sc += 1
				end
			end
			if pULast ~= nil then pUBuf, pUPos, pUCap = pURec.buf, pURec.pos, pURec.cap; pULim = if pUCap < 900 then pUCap else 899 end
			if anyQueued then hasPrivateU = true; if not dirty then dirty = true; if wake then wake() end end end
		else
			if bRPos > 0 then flushBR() end
			if peerR == nil then peerR = {}; dirtyPeersR = {} end
			if pRLast ~= nil then
				pRRec.buf, pRRec.pos, pRRec.cap = pRBuf, pRPos, pRCap
				if pRPos > 0 and not pRRec.queued then pRRec.queued = true; dirtyRCount += 1; dirtyPeersR[dirtyRCount] = pRLast end
			end
			for i = 1, nPlayers do
				local p = players[i]
				if (activePeers ~= nil and activePeers[p]) or (activePeers == nil and isPlayerFn(p)) then
					local rec = peerR[p]
					if rec == nil then local nb = buffer.create(512); rec = { buf = nb, pos = 0, cap = 512, queued = false }; peerR[p] = rec end
					local rPos = rec.pos
					if rPos > 0 and rPos + total > flT then
						local out = buffer.create(rPos); buffer.copy(out, 0, rec.buf, 0, rPos); rec.pos = 0; rPos = 0; sendRaw(p, out, false)
					end
					if rPos + total > rec.cap then local nb, nc = _growBuf(rec.buf, rPos, rPos + total, flT); rec.buf, rec.cap = nb, nc end
					buffer.copy(rec.buf, rPos, srcBuf, 0, total); rPos += total
					if rPos >= flT then
						local out = buffer.create(rPos); buffer.copy(out, 0, rec.buf, 0, rPos); rec.pos = 0; sendRaw(p, out, false)
					else
						rec.pos = rPos
						if not rec.queued then rec.queued = true; dirtyRCount += 1; dirtyPeersR[dirtyRCount] = p end
						anyQueued = true
					end
					sc += 1
				end
			end
			if pRLast ~= nil then pRBuf, pRPos, pRCap = pRRec.buf, pRRec.pos, pRRec.cap; pRLim = if pRCap < 64512 then pRCap else 64511 end
			if anyQueued then hasPrivateR = true; if not dirty then dirty = true; if wake then wake() end end end
		end
		if statsOn then sentCnt[id] += sc; sentByt[id] += (total - hdrB) * sc end
	end
	local function _sendExceptShared(lossy, id, hdrB, isImm, writeMsg, excluded, a1, a2, a3, a4, a5, a6, a7, a8)
		if closed then error("Ion: network is destroyed", 3) end
		if not isServer then error("Ion: channel can only be sent from server", 3) end
		local all = bridge.players(); local list = table.create(#all); local n = 0
		for i = 1, #all do local p = all[i]; if p ~= excluded then n += 1; list[n] = p end end
		if n > 0 then _sendListShared(lossy, id, hdrB, isImm, writeMsg, list, a1, a2, a3, a4, a5, a6, a7, a8) end
	end
]])
	end

	-- Emit client single-pass receive leaf
	local function emitClientLeaf(ch: PlannedChannel, ind: string, isTableHandler: boolean)
		local id = ch.id
		local retStmt = if isTableHandler then "return pos" else ""
		local bailStmt = if isTableHandler then "return -1" else "return"
		if ch.kind == "rpc" then
			local resC = ch.resCodec :: any
			local resRef = refVars[resC.signature]
			table.insert(lines, `{ind}if pos + 3 > len then {bailStmt} end`)
			table.insert(lines, `{ind}local _ps = pos; local qid = buffer.readu16(b, pos); local status = buffer.readu8(b, pos + 2); pos += 3; local res`)
			table.insert(lines, `{ind}if status == 0 then`)
			if helpers.canInlineFixed(resC) then
				local sz = resC.fixedSize
				table.insert(lines, `{ind}\tif pos + {sz} > len then {bailStmt} end`)
				helpers.emitFixedReadAssign(lines, ind .. "\t", resC, "res", "b", "pos", false)
				table.insert(lines, `{ind}\tpos += {sz}`)
			else
				table.insert(lines, `{ind}\tres, pos = {resRef}.{readFnFor(resC, false)}(b, pos)`)
			end
			table.insert(lines, `{ind}elseif status == 1 then res, pos = RPC_ERR_STR.read(b, pos) else {bailStmt} end`)
			table.insert(lines, `{ind}if statsOn then recvCnt[{id}] += 1; recvByt[{id}] += pos - _ps end`)
			table.insert(lines, `{ind}local co = pendThread[qid]`)
			table.insert(lines, `{ind}if co ~= nil and pendChan[qid] == {id} then pendThread[qid] = nil; pendChan[qid] = nil; local tm = pendTimer[qid]; if tm ~= nil then pendTimer[qid] = nil; if task and task.cancel then pcall(task.cancel, tm) end end; _resumeThread(co, status == 0, res) end`)
			if isTableHandler then
				table.insert(lines, `{ind}return pos`)
			end
			return
		end

		local arity = #ch.codecs
		local canLookahead = ch.headerBytes == 1

		if arity == 0 then
			table.insert(lines, `{ind}local cb = cbs[{id}]`)
			if canLookahead then
				table.insert(lines, `{ind}local _g = cbGen`)
				table.insert(lines, `{ind}if cb ~= nil and not statsOn then while true do cb(); if closed then {bailStmt} end; if pos >= len or buffer.readu8(b, pos) ~= {id} or cbGen ~= _g then break end; pos += 1 end`)
				table.insert(lines, `{ind}else local del = delivers[{id}]; while true do if statsOn then recvCnt[{id}] += 1 end; if cb ~= nil then cb() elseif del ~= nil then del(nil, nil) end; if closed then {bailStmt} end; if pos >= len or buffer.readu8(b, pos) ~= {id} or cbGen ~= _g then break end; pos += 1 end end`)
			else
				table.insert(lines, `{ind}if statsOn then recvCnt[{id}] += 1 end; if cb ~= nil then cb() elseif delivers[{id}] ~= nil then delivers[{id}](nil, nil) end`)
			end
		elseif arity == 1 then
			local c1 = ch.codecs[1]
			local ref1 = refVars[c1.signature]
			local fsz = c1.fixedSize
			local inlineFixed = helpers.canInlineFixed(c1)
			local inlineStruct = not inlineFixed and not compactMode and helpers.canInlineFlatFixedStruct(c1)
			local inlineStr = c1.kind == "str"
			local rName = readFnFor(c1, false)
			local hasView = c1.kind == "array" or c1.kind == "keyedArray" or c1.kind == "soa"

			table.insert(lines, `{ind}local cb = cbs[{id}]`)
			if hasView then
				table.insert(lines, `{ind}local vList = viewLists[{id}]`)
				table.insert(lines, `{ind}if vList ~= nil and cb == nil and delivers[{id}] == nil and {ref1}.readEach ~= nil then`)
				table.insert(lines, `{ind}\tlocal _ps = pos; local nv = #vList; if nv == 1 then _, pos = {ref1}.readEach(b, pos, vList[1], nil) else _, pos = {ref1}.readEach(b, pos, function(_vi, _vr) for _vj = 1, nv do vList[_vj](_vi, _vr) end end, nil) end`)
				table.insert(lines, `{ind}\tif statsOn then recvCnt[{id}] += 1; recvByt[{id}] += pos - _ps end`)
				table.insert(lines, `{ind}\tif closed then {bailStmt} end`)
				if isTableHandler then
					table.insert(lines, `{ind}\treturn pos`)
				end
				table.insert(lines, `{ind}else`)
			end
			if canLookahead then
				if not inlineFixed and not inlineStruct and fsz ~= nil then
					table.insert(lines, `{ind}local _rAt = {ref1}.readAt`)
				elseif fsz == nil and not inlineStr then
					table.insert(lines, `{ind}local _rFn = {ref1}.{rName}`)
				end
				table.insert(lines, `{ind}local _g = cbGen`)
				table.insert(lines, `{ind}if cb ~= nil and not statsOn then`)
				if fsz ~= nil then
					table.insert(lines, `{ind}\tif pos + {fsz} > len then {bailStmt} end`)
				end
				table.insert(lines, `{ind}\twhile true do`)
				if fsz ~= nil then
					if inlineFixed then
						table.insert(lines, `{ind}\t\tlocal _v`)
						helpers.emitFixedReadAssign(lines, ind .. "\t\t", c1, "_v", "b", "pos", false)
						table.insert(lines, `{ind}\t\tpos += {fsz}; cb(_v)`)
					elseif inlineStruct then
						table.insert(lines, `{ind}\t\tlocal _v`)
						helpers.emitFlatFixedStructRead(lines, ind .. "\t\t", c1, "_v", "b", "pos", false, nil)
						table.insert(lines, `{ind}\t\tpos += {fsz}; cb(_v)`)
					else
						table.insert(lines, `{ind}\t\tlocal _v = _rAt(b, pos); pos += {fsz}; cb(_v)`)
					end
					table.insert(lines, `{ind}\t\tif closed then {bailStmt} end`)
					table.insert(lines, `{ind}\t\tif pos + {1 + fsz} > len or buffer.readu8(b, pos) ~= {id} or cbGen ~= _g then break end; pos += 1`)
				elseif inlineStr then
					table.insert(lines, `{ind}\t\tlocal _v`)
					helpers.emitStrRead(lines, ind .. "\t\t", c1, "_v", "b", "pos", false)
					table.insert(lines, `{ind}\t\tcb(_v)`)
					table.insert(lines, `{ind}\t\tif closed then {bailStmt} end`)
					table.insert(lines, `{ind}\t\tif pos >= len or buffer.readu8(b, pos) ~= {id} or cbGen ~= _g then break end; pos += 1`)
				else
					table.insert(lines, `{ind}\t\tlocal _v; _v, pos = _rFn(b, pos); cb(_v)`)
					table.insert(lines, `{ind}\t\tif closed then {bailStmt} end`)
					table.insert(lines, `{ind}\t\tif pos >= len or buffer.readu8(b, pos) ~= {id} or cbGen ~= _g then break end; pos += 1`)
				end
				table.insert(lines, `{ind}\tend`)
				table.insert(lines, `{ind}else`)
				table.insert(lines, `{ind}\tlocal del = delivers[{id}]`)
				if fsz ~= nil then
					table.insert(lines, `{ind}\tif pos + {fsz} > len then {bailStmt} end`)
				end
				table.insert(lines, `{ind}\twhile true do`)
				if fsz ~= nil then
					table.insert(lines, `{ind}\t\tlocal _v`)
					if inlineFixed then
						helpers.emitFixedReadAssign(lines, ind .. "\t\t", c1, "_v", "b", "pos", false)
					elseif inlineStruct then
						helpers.emitFlatFixedStructRead(lines, ind .. "\t\t", c1, "_v", "b", "pos", false, nil)
					else
						table.insert(lines, `{ind}\t\t_v = _rAt(b, pos)`)
					end
					table.insert(lines, `{ind}\t\tpos += {fsz}; if statsOn then recvCnt[{id}] += 1; recvByt[{id}] += {fsz} end`)
				elseif inlineStr then
					table.insert(lines, `{ind}\t\tlocal _ps = pos; local _v`)
					helpers.emitStrRead(lines, ind .. "\t\t", c1, "_v", "b", "pos", false)
					table.insert(lines, `{ind}\t\tif statsOn then recvCnt[{id}] += 1; recvByt[{id}] += pos - _ps end`)
				else
					table.insert(lines, `{ind}\t\tlocal _ps = pos; local _v; _v, pos = _rFn(b, pos); if statsOn then recvCnt[{id}] += 1; recvByt[{id}] += pos - _ps end`)
				end
				table.insert(lines, `{ind}\t\tif cb ~= nil then cb(_v) elseif del ~= nil then del(nil, _v) end`)
				table.insert(lines, `{ind}\t\tif closed then {bailStmt} end`)
				if fsz ~= nil then
					table.insert(lines, `{ind}\t\tif pos + {1 + fsz} > len or buffer.readu8(b, pos) ~= {id} or cbGen ~= _g then break end; pos += 1`)
				else
					table.insert(lines, `{ind}\t\tif pos >= len or buffer.readu8(b, pos) ~= {id} or cbGen ~= _g then break end; pos += 1`)
				end
				table.insert(lines, `{ind}\tend`)
				table.insert(lines, `{ind}end`)
			else
				table.insert(lines, `{ind}local _ps = pos; local _v`)
				if fsz ~= nil then
					table.insert(lines, `{ind}if pos + {fsz} > len then {bailStmt} end`)
					if inlineFixed then
						helpers.emitFixedReadAssign(lines, ind, c1, "_v", "b", "pos", false)
					elseif inlineStruct then
						helpers.emitFlatFixedStructRead(lines, ind, c1, "_v", "b", "pos", false, nil)
					else
						table.insert(lines, `{ind}_v = {ref1}.readAt(b, pos)`)
					end
					table.insert(lines, `{ind}pos += {fsz}`)
				else
					table.insert(lines, `{ind}_v, pos = {ref1}.{rName}(b, pos)`)
				end
				table.insert(lines, `{ind}if statsOn then recvCnt[{id}] += 1; recvByt[{id}] += pos - _ps end`)
				table.insert(lines, `{ind}if cb ~= nil then cb(_v) elseif delivers[{id}] ~= nil then delivers[{id}](nil, _v) end`)
			end
			if hasView then
				table.insert(lines, `{ind}end`)
			end
		else
			table.insert(lines, `{ind}local _ps = pos; local _pk = table.create({arity})`)
			for j = 1, arity do
				local cj = ch.codecs[j]
				local refj = refVars[cj.signature]
				if cj.fixedSize ~= nil then
					table.insert(lines, `{ind}if pos + {cj.fixedSize} > len then {bailStmt} end`)
					if helpers.canInlineFixed(cj) then
						helpers.emitFixedReadAssign(lines, ind, cj, `_pk[{j}]`, "b", "pos", false)
					else
						table.insert(lines, `{ind}_pk[{j}] = {refj}.readAt(b, pos)`)
					end
					table.insert(lines, `{ind}pos += {cj.fixedSize}`)
				else
					table.insert(lines, `{ind}_pk[{j}], pos = {refj}.{readFnFor(cj, false)}(b, pos)`)
				end
			end
			table.insert(lines, `{ind}if statsOn then recvCnt[{id}] += 1; recvByt[{id}] += pos - _ps end`)
			table.insert(lines, `{ind}local del = delivers[{id}]; if del ~= nil then del(nil, _pk) end`)
		end
		if retStmt ~= "" then
			table.insert(lines, `{ind}{retStmt}`)
		end
	end

	-- Emit server atomic decodeSafe leaf (returns -1 on failure, zero error() throws!)
	local function emitServerLeaf(ch: PlannedChannel, ind: string, isTableHandler: boolean)
		local id = ch.id
		local failRet = if isTableHandler then "return -1, 0" else "return -1"
		local function failS(_msg: string): string
			return failRet
		end
		if ch.kind == "rpc" then
			local reqC = ch.reqCodec :: any
			local reqRef = refVars[reqC.signature]
			table.insert(lines, `{ind}if ctx.itemsLeft <= 0 then {failRet} end; ctx.itemsLeft -= 1`)
			table.insert(lines, `{ind}local _ps = pos; if pos + 2 > len then {failRet} end; local qid = buffer.readu16(b, pos); pos += 2`)
			table.insert(lines, `{ind}local req; req, pos = {reqRef}.{readFnFor(reqC, true)}(b, pos, ctx); if pos < 0 then {failRet} end`)
			table.insert(lines, `{ind}dc += 1; dIds[dc] = {id}; dArgs[dc] = req; dQids[dc] = qid; if statsOn then dBytes[dc] = pos - _ps end`)
			if isTableHandler then
				table.insert(lines, `{ind}return pos, dc`)
			end
			return
		end

		local arity = #ch.codecs
		local canLookahead = ch.headerBytes == 1

		if arity == 0 then
			if canLookahead then
				table.insert(lines, `{ind}local _iRem = ctx.itemsLeft; if _iRem > len - pos then local _sDc = dc; while true do dc += 1; dIds[dc] = {id}; dArgs[dc] = nil; dQids[dc] = 0; if statsOn then dBytes[dc] = 0 end; if pos >= len or buffer.readu8(b, pos) ~= {id} then break end; pos += 1 end; ctx.itemsLeft = _iRem - (dc - _sDc) else while true do if _iRem <= 0 then {failRet} end; _iRem -= 1; dc += 1; dIds[dc] = {id}; dArgs[dc] = nil; dQids[dc] = 0; if statsOn then dBytes[dc] = 0 end; if pos >= len or buffer.readu8(b, pos) ~= {id} then break end; pos += 1 end; ctx.itemsLeft = _iRem end`)
			else
				table.insert(lines, `{ind}if ctx.itemsLeft <= 0 then {failRet} end; ctx.itemsLeft -= 1; dc += 1; dIds[dc] = {id}; dArgs[dc] = nil; dQids[dc] = 0; if statsOn then dBytes[dc] = 0 end`)
			end
		elseif arity == 1 then
			local c1 = ch.codecs[1]
			local ref1 = refVars[c1.signature]
			local fsz = c1.fixedSize
			local inlineFixed = helpers.canInlineFixed(c1)
			local inlineStruct = not inlineFixed and not compactMode and helpers.canInlineFlatFixedStruct(c1)
			local inlineStr = c1.kind == "str"
			local rsName = readFnFor(c1, true)

			if canLookahead then
				if not inlineFixed and not inlineStruct and fsz ~= nil then
					table.insert(lines, `{ind}local _rsAt = {ref1}.readSafeAt`)
				elseif fsz == nil and not inlineStr then
					table.insert(lines, `{ind}local _rsFn = {ref1}.{rsName}`)
				end
				if fsz ~= nil then
					table.insert(lines, `{ind}if pos + {fsz} > len then {failRet} end`)
					table.insert(lines, `{ind}local _iRem = ctx.itemsLeft; local _sDc = dc; local _chkI = _iRem <= len - pos`)
					table.insert(lines, `{ind}while true do`)
					table.insert(lines, `{ind}\tif _chkI then if _iRem <= 0 then {failRet} end; _iRem -= 1 end`)
					table.insert(lines, `{ind}\tlocal _v`)
					if inlineFixed then
						helpers.emitFixedReadAssign(lines, ind .. "\t", c1, "_v", "b", "pos", true, failS)
					elseif inlineStruct then
						helpers.emitFlatFixedStructRead(lines, ind .. "\t", c1, "_v", "b", "pos", true, failS)
					else
						table.insert(lines, `{ind}\t_v = _rsAt(b, pos, ctx); if _v == nil then {failRet} end`)
					end
					table.insert(lines, `{ind}\tpos += {fsz}; dc += 1; dIds[dc] = {id}; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = {fsz} end`)
					table.insert(lines, `{ind}\tif pos + {1 + fsz} > len or buffer.readu8(b, pos) ~= {id} then break end; pos += 1`)
					table.insert(lines, `{ind}end`)
					table.insert(lines, `{ind}ctx.itemsLeft = if _chkI then _iRem else _iRem - (dc - _sDc)`)
				elseif inlineStr then
					table.insert(lines, `{ind}while true do`)
					table.insert(lines, `{ind}\tif ctx.itemsLeft <= 0 then {failRet} end; ctx.itemsLeft -= 1`)
					table.insert(lines, `{ind}\tlocal _ps = pos; local _v`)
					helpers.emitStrRead(lines, ind .. "\t", c1, "_v", "b", "pos", true, failS)
					table.insert(lines, `{ind}\tdc += 1; dIds[dc] = {id}; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = pos - _ps end`)
					table.insert(lines, `{ind}\tif pos >= len or buffer.readu8(b, pos) ~= {id} then break end; pos += 1`)
					table.insert(lines, `{ind}end`)
				else
					table.insert(lines, `{ind}while true do`)
					table.insert(lines, `{ind}\tif ctx.itemsLeft <= 0 then {failRet} end; ctx.itemsLeft -= 1`)
					table.insert(lines, `{ind}\tlocal _ps = pos; local _v; _v, pos = _rsFn(b, pos, ctx); if pos < 0 then {failRet} end`)
					table.insert(lines, `{ind}\tdc += 1; dIds[dc] = {id}; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = pos - _ps end`)
					table.insert(lines, `{ind}\tif pos >= len or buffer.readu8(b, pos) ~= {id} then break end; pos += 1`)
					table.insert(lines, `{ind}end`)
				end
			else
				table.insert(lines, `{ind}if ctx.itemsLeft <= 0 then {failRet} end; ctx.itemsLeft -= 1`)
				table.insert(lines, `{ind}local _ps = pos; local _v`)
				if fsz ~= nil then
					table.insert(lines, `{ind}if pos + {fsz} > len then {failRet} end`)
					if inlineFixed then
						helpers.emitFixedReadAssign(lines, ind, c1, "_v", "b", "pos", true, failS)
					elseif inlineStruct then
						helpers.emitFlatFixedStructRead(lines, ind, c1, "_v", "b", "pos", true, failS)
					else
						table.insert(lines, `{ind}_v = {ref1}.readSafeAt(b, pos, ctx); if _v == nil then {failRet} end`)
					end
					table.insert(lines, `{ind}pos += {fsz}`)
				elseif inlineStr then
					helpers.emitStrRead(lines, ind, c1, "_v", "b", "pos", true, failS)
				else
					table.insert(lines, `{ind}_v, pos = {ref1}.{rsName}(b, pos, ctx); if pos < 0 then {failRet} end`)
				end
				table.insert(lines, `{ind}dc += 1; dIds[dc] = {id}; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = pos - _ps end`)
			end
		else
			table.insert(lines, `{ind}if ctx.itemsLeft <= 0 then {failRet} end; ctx.itemsLeft -= 1`)
			table.insert(lines, `{ind}local _ps = pos; local _pk = table.create({arity})`)
			for j = 1, arity do
				local cj = ch.codecs[j]
				table.insert(lines, `{ind}_pk[{j}], pos = {refVars[cj.signature]}.{readFnFor(cj, true)}(b, pos, ctx); if pos < 0 then {failRet} end`)
			end
			table.insert(lines, `{ind}dc += 1; dIds[dc] = {id}; dArgs[dc] = _pk; dQids[dc] = 0; if statsOn then dBytes[dc] = pos - _ps end`)
		end
		if isTableHandler then
			table.insert(lines, `{ind}return pos, dc`)
		end
	end

	-- Client receive
	if useClientTableR or useClientTableU then
		add([[
	local function _readClientPrim(pk, id, b, pos, len)
		local fsz = _PRIM_SZ[pk]
		if pos + fsz > len then return -1 end
		local cb = cbs[id]
		local _g = cbGen
		local step = 1 + fsz
		if cb ~= nil and not statsOn then
			if pk == 3 then
				while true do cb(buffer.readu32(b, pos)); pos += 4; if closed then return -1 end; if pos + 5 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 1 then
				while true do cb(buffer.readu8(b, pos)); pos += 1; if closed then return -1 end; if pos + 2 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 7 then
				while true do cb(buffer.readf32(b, pos)); pos += 4; if closed then return -1 end; if pos + 5 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 2 then
				while true do cb(buffer.readu16(b, pos)); pos += 2; if closed then return -1 end; if pos + 3 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 6 then
				while true do cb(buffer.readi32(b, pos)); pos += 4; if closed then return -1 end; if pos + 5 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 8 then
				while true do cb(buffer.readf64(b, pos)); pos += 8; if closed then return -1 end; if pos + 9 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 9 then
				while true do cb(buffer.readu8(b, pos) == 1); pos += 1; if closed then return -1 end; if pos + 2 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 4 then
				while true do cb(buffer.readi8(b, pos)); pos += 1; if closed then return -1 end; if pos + 2 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			elseif pk == 5 then
				while true do cb(buffer.readi16(b, pos)); pos += 2; if closed then return -1 end; if pos + 3 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1 end
			else
				while true do
					local _v = if HAS_VEC3_OPS and NATIVE_VEC3 then buffer.readvectorf32x3(b, pos) elseif NATIVE_VEC3 then vector.create(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)) else makeVec3(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8))
					pos += 12; cb(_v); if closed then return -1 end; if pos + 13 > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end; pos += 1
				end
			end
		else
			local del = delivers[id]
			while true do
				local _v
				if pk == 1 then _v = buffer.readu8(b, pos)
				elseif pk == 2 then _v = buffer.readu16(b, pos)
				elseif pk == 3 then _v = buffer.readu32(b, pos)
				elseif pk == 4 then _v = buffer.readi8(b, pos)
				elseif pk == 5 then _v = buffer.readi16(b, pos)
				elseif pk == 6 then _v = buffer.readi32(b, pos)
				elseif pk == 7 then _v = buffer.readf32(b, pos)
				elseif pk == 8 then _v = buffer.readf64(b, pos)
				elseif pk == 9 then _v = buffer.readu8(b, pos) == 1
				else _v = if HAS_VEC3_OPS and NATIVE_VEC3 then buffer.readvectorf32x3(b, pos) elseif NATIVE_VEC3 then vector.create(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)) else makeVec3(buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)) end
				pos += fsz; if statsOn then recvCnt[id] += 1; recvByt[id] += fsz end
				if cb ~= nil then cb(_v) elseif del ~= nil then del(nil, _v) end
				if closed then return -1 end
				if pos + step > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end
				pos += 1
			end
		end
		return pos
	end
]])
	end
	if hasClientNonPrimR or hasClientNonPrimU then
		add([[
	local function _mkClientFixH(id, fsz, rAt)
		return function(b, pos, len)
			if pos + fsz > len then return -1 end
			local cb = cbs[id]; local _g = cbGen
			if cb ~= nil and not statsOn then
				while true do
					local _v = rAt(b, pos); pos += fsz; cb(_v)
					if closed then return -1 end
					if pos + 1 + fsz > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end
					pos += 1
				end
			else
				local del = delivers[id]
				while true do
					local _v = rAt(b, pos); pos += fsz
					if statsOn then recvCnt[id] += 1; recvByt[id] += fsz end
					if cb ~= nil then cb(_v) elseif del ~= nil then del(nil, _v) end
					if closed then return -1 end
					if pos + 1 + fsz > len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end
					pos += 1
				end
			end
			return pos
		end
	end
	local function _mkClientVarH(id, rFn, rEach)
		return function(b, pos, len)
			local cb = cbs[id]; local _g = cbGen
			if rEach ~= nil then
				local vList = viewLists[id]
				if vList ~= nil and cb == nil and delivers[id] == nil then
					local _ps = pos; local nv = #vList
					if nv == 1 then _, pos = rEach(b, pos, vList[1], nil)
					else _, pos = rEach(b, pos, function(_vi, _vr) for _vj = 1, nv do vList[_vj](_vi, _vr) end end, nil) end
					if statsOn then recvCnt[id] += 1; recvByt[id] += pos - _ps end
					if closed then return -1 end
					return pos
				end
			end
			if cb ~= nil and not statsOn then
				while true do
					local _v; _v, pos = rFn(b, pos); cb(_v)
					if closed then return -1 end
					if pos >= len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end
					pos += 1
				end
			else
				local del = delivers[id]
				while true do
					local _ps = pos; local _v; _v, pos = rFn(b, pos)
					if statsOn then recvCnt[id] += 1; recvByt[id] += pos - _ps end
					if cb ~= nil then cb(_v) elseif del ~= nil then del(nil, _v) end
					if closed then return -1 end
					if pos >= len or buffer.readu8(b, pos) ~= id or cbGen ~= _g then break end
					pos += 1
				end
			end
			return pos
		end
	end
]])
	end
	if hasClientNonPrimR then
		add("\tlocal clientHandlersR = {}")
		for _, ch in clientInboundR do
			local pk = if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then primKindFor(ch.codecs[1]) else 0
			if pk > 0 then
				continue
			end
			if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then
				local c1 = ch.codecs[1]
				local ref1 = refVars[c1.signature]
				if c1.fixedSize ~= nil then
					add(`\tclientHandlersR[{ch.id}] = _mkClientFixH({ch.id}, {c1.fixedSize}, {ref1}.readAt)`)
				else
					local rEachExpr = if c1.kind == "array" or c1.kind == "keyedArray" or c1.kind == "soa" then `{ref1}.readEach` else "nil"
					add(`\tclientHandlersR[{ch.id}] = _mkClientVarH({ch.id}, {ref1}.{readFnFor(c1, false)}, {rEachExpr})`)
				end
			else
				add(`\tclientHandlersR[{ch.id}] = function(b, pos, len)`)
				emitClientLeaf(ch, "\t\t", true)
				add("\tend")
			end
		end
	end
	if hasClientNonPrimU then
		add("\tlocal clientHandlersU = {}")
		for _, ch in clientInboundU do
			local pk = if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then primKindFor(ch.codecs[1]) else 0
			if pk > 0 then
				continue
			end
			if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then
				local c1 = ch.codecs[1]
				local ref1 = refVars[c1.signature]
				if c1.fixedSize ~= nil then
					add(`\tclientHandlersU[{ch.id}] = _mkClientFixH({ch.id}, {c1.fixedSize}, {ref1}.readAt)`)
				else
					local rEachExpr = if c1.kind == "array" or c1.kind == "keyedArray" or c1.kind == "soa" then `{ref1}.readEach` else "nil"
					add(`\tclientHandlersU[{ch.id}] = _mkClientVarH({ch.id}, {ref1}.{readFnFor(c1, false)}, {rEachExpr})`)
				end
			else
				add(`\tclientHandlersU[{ch.id}] = function(b, pos, len)`)
				emitClientLeaf(ch, "\t\t", true)
				add("\tend")
			end
		end
	end

	add([[
	local function _decodeBatchClient(b, pos, len, metaTbl)
		if pos >= len then return -1 end
		local hb = buffer.readu8(b, pos); pos += 1
		local bid = hb
		if hb == 255 then if pos + 2 > len then return -1 end; bid = buffer.readu16(b, pos); if bid < 254 then return -1 end; pos += 2
		elseif hb == 254 then return -1 end
		local m = metaTbl[bid]; if m == nil or m.toServer then return -1 end
		local cnt; cnt, pos = readVarUint(b, pos); if cnt == 0 then return -1 end
		local ps = pos
		local bList = batchLists[bid]; local hasB = bList ~= nil and #bList > 0
		local cb, del = cbs[bid], delivers[bid]
		local arr = if hasB then table.create(cnt) else nil
		local fsz = m.fsz
		if fsz ~= nil then
			if pos + cnt * fsz > len then return -1 end
			local pk = m.pKind
			if hasB and pk > 0 then
				pos = _readPrimMany(pk, b, pos, arr, cnt)
			elseif hasB then
				local rAt = m.rAt
				for j = 1, cnt do arr[j] = rAt(b, pos); pos += fsz end
			else
				local rAt = m.rAt
				for _ = 1, cnt do local v = rAt(b, pos); pos += fsz; if cb ~= nil then cb(v) elseif del ~= nil then del(nil, v) end; if closed then return -1 end end
			end
		else
			local r = m.r
			if hasB then for j = 1, cnt do arr[j], pos = r(b, pos) end
			else for _ = 1, cnt do local v; v, pos = r(b, pos); if cb ~= nil then cb(v) elseif del ~= nil then del(nil, v) end; if closed then return -1 end end end
		end
		if statsOn then recvCnt[bid] += cnt; recvByt[bid] += pos - ps end
		if hasB then
			for j = 1, #bList do if closed then return -1 end; bList[j](arr) end
			if cb ~= nil then for j = 1, cnt do if closed then return -1 end; cb(arr[j]) end
			elseif del ~= nil then for j = 1, cnt do if closed then return -1 end; del(nil, arr[j]) end end
		end
		return pos
	end
	local function _decodeBatchServer(b, pos, len, ctx, metaTbl, dc, dIds, dArgs, dQids, dBytes)
		if pos >= len then return -1, 0 end
		local hb = buffer.readu8(b, pos); pos += 1
		local bid = hb
		if hb == 255 then if pos + 2 > len then return -1, 0 end; bid = buffer.readu16(b, pos); if bid < 254 then return -1, 0 end; pos += 2
		elseif hb == 254 then return -1, 0 end
		local m = metaTbl[bid]; if m == nil or not m.toServer then return -1, 0 end
		local cnt; cnt, pos = readVarUintSafeS(b, pos, len); if pos < 0 or cnt == 0 then return -1, 0 end
		if cnt > ctx.itemsLeft or cnt * m.minBits > (len - pos) * 8 then return -1, 0 end
		ctx.itemsLeft -= cnt
		local ps = pos; local arr = table.create(cnt)
		local fsz = m.fsz
		if fsz ~= nil then
			if pos + cnt * fsz > len then return -1, 0 end
			local pk = m.pKind
			if pk >= 1 and pk <= 6 then
				pos = _readPrimMany(pk, b, pos, arr, cnt)
			else
				local rsAt = m.rsAt
				for j = 1, cnt do local v = rsAt(b, pos, ctx); if v == nil then return -1, 0 end; arr[j] = v; pos += fsz end
			end
		else
			local rs = m.rs
			for j = 1, cnt do arr[j], pos = rs(b, pos, ctx); if pos < 0 then return -1, 0 end end
		end
		dc += 1; dIds[dc] = bid; dArgs[dc] = arr; dQids[dc] = -1; if statsOn then dBytes[dc] = pos - ps end
		return pos, dc
	end
]])

	add("\tlocal function receiveClient(_player, raw, unreliable)")
	add('\t\tif closed or type(raw) ~= "buffer" then return end')
	add("\t\tlocal b = raw; local len = buffer.len(b); if len == 0 then return end")
	add("\t\tlocal pos = 0")
	add("\t\tif unreliable then")
	if #clientInboundU == 0 then
		add("\t\t\treturn")
	elseif useClientTableU then
		local fbU = if hasClientNonPrimU then "local h = clientHandlersU[id]; if h == nil then return end; pos = h(b, pos, len); if pos < 0 then return end" else "return"
		add(`\t\t\twhile pos < len do`)
		add(`\t\t\t\tif closed then return end`)
		add(`\t\t\t\tlocal b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos = _decodeBatchClient(b, pos, len, _BATCH_META_U); if pos < 0 then return end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return end; id = buffer.readu16(b, pos); if id < 254 then return end; pos += 2 end`)
		add(`\t\t\t\tlocal pk = _C_PRIM_U[id]`)
		add(`\t\t\t\tif pk ~= nil then`)
		add(`\t\t\t\t\tlocal cb = cbs[id]`)
		add(`\t\t\t\t\tif cb ~= nil and not statsOn then`)
		add(`\t\t\t\t\t\tif pk == 3 then if pos + 4 > len then return end; local _v = buffer.readu32(b, pos); pos += 4; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 1 then if pos >= len then return end; local _v = buffer.readu8(b, pos); pos += 1; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 7 then if pos + 4 > len then return end; local _v = buffer.readf32(b, pos); pos += 4; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 2 then if pos + 2 > len then return end; local _v = buffer.readu16(b, pos); pos += 2; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 6 then if pos + 4 > len then return end; local _v = buffer.readi32(b, pos); pos += 4; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 8 then if pos + 8 > len then return end; local _v = buffer.readf64(b, pos); pos += 8; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 9 then if pos >= len then return end; local _v = buffer.readu8(b, pos) == 1; pos += 1; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 4 then if pos >= len then return end; local _v = buffer.readi8(b, pos); pos += 1; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 5 then if pos + 2 > len then return end; local _v = buffer.readi16(b, pos); pos += 2; cb(_v); continue end`)
		add(`\t\t\t\t\tend`)
		add(`\t\t\t\t\tpos = _readClientPrim(pk, id, b, pos, len); if pos < 0 then return end`)
		add(`\t\t\t\telse {fbU} end`)
		add(`\t\t\tend`)
	else
		add("\t\t\twhile pos < len do")
		add("\t\t\t\tif closed then return end")
		add("\t\t\t\tlocal b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos = _decodeBatchClient(b, pos, len, _BATCH_META_U); if pos < 0 then return end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return end; id = buffer.readu16(b, pos); if id < 254 then return end; pos += 2 end")
		emitDispatchTree(lines, "\t\t\t\t", clientInboundU, 1, #clientInboundU, "id", function(ch, lind)
			emitClientLeaf(ch, lind, false)
		end)
		add("\t\t\tend")
	end
	add("\t\telse")
	if #clientInboundR == 0 then
		add("\t\t\treturn")
	elseif useClientTableR then
		local fbR = if hasClientNonPrimR then "local h = clientHandlersR[id]; if h == nil then return end; pos = h(b, pos, len); if pos < 0 then return end" else "return"
		add(`\t\t\twhile pos < len do`)
		add(`\t\t\t\tif closed then return end`)
		add(`\t\t\t\tlocal b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos = _decodeBatchClient(b, pos, len, _BATCH_META_R); if pos < 0 then return end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return end; id = buffer.readu16(b, pos); if id < 254 then return end; pos += 2 end`)
		add(`\t\t\t\tlocal pk = _C_PRIM_R[id]`)
		add(`\t\t\t\tif pk ~= nil then`)
		add(`\t\t\t\t\tlocal cb = cbs[id]`)
		add(`\t\t\t\t\tif cb ~= nil and not statsOn then`)
		add(`\t\t\t\t\t\tif pk == 3 then if pos + 4 > len then return end; local _v = buffer.readu32(b, pos); pos += 4; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 1 then if pos >= len then return end; local _v = buffer.readu8(b, pos); pos += 1; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 7 then if pos + 4 > len then return end; local _v = buffer.readf32(b, pos); pos += 4; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 2 then if pos + 2 > len then return end; local _v = buffer.readu16(b, pos); pos += 2; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 6 then if pos + 4 > len then return end; local _v = buffer.readi32(b, pos); pos += 4; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 8 then if pos + 8 > len then return end; local _v = buffer.readf64(b, pos); pos += 8; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 9 then if pos >= len then return end; local _v = buffer.readu8(b, pos) == 1; pos += 1; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 4 then if pos >= len then return end; local _v = buffer.readi8(b, pos); pos += 1; cb(_v); continue`)
		add(`\t\t\t\t\t\telseif pk == 5 then if pos + 2 > len then return end; local _v = buffer.readi16(b, pos); pos += 2; cb(_v); continue end`)
		add(`\t\t\t\t\tend`)
		add(`\t\t\t\t\tpos = _readClientPrim(pk, id, b, pos, len); if pos < 0 then return end`)
		add(`\t\t\t\telse {fbR} end`)
		add(`\t\t\tend`)
	else
		add("\t\t\twhile pos < len do")
		add("\t\t\t\tif closed then return end")
		add("\t\t\t\tlocal b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos = _decodeBatchClient(b, pos, len, _BATCH_META_R); if pos < 0 then return end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return end; id = buffer.readu16(b, pos); if id < 254 then return end; pos += 2 end")
		emitDispatchTree(lines, "\t\t\t\t", clientInboundR, 1, #clientInboundR, "id", function(ch, lind)
			emitClientLeaf(ch, lind, false)
		end)
		add("\t\t\tend")
	end
	add("\t\tend")
	add("\tend")

	-- Server atomic decodeSafe
	if useServerTableR or useServerTableU then
		add([[
	local function _readServerPrim(pk, id, b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes)
		local fsz = _PRIM_SZ[pk]
		if pos + fsz > len then return -1, 0 end
		local iRem = ctx.itemsLeft; local sDc = dc; local chkI = iRem <= len - pos
		if pk == 3 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				dc += 1; dIds[dc] = id; dArgs[dc] = buffer.readu32(b, pos); dQids[dc] = 0; if statsOn then dBytes[dc] = 4 end
				pos += 4; if pos + 5 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 1 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				dc += 1; dIds[dc] = id; dArgs[dc] = buffer.readu8(b, pos); dQids[dc] = 0; if statsOn then dBytes[dc] = 1 end
				pos += 1; if pos + 2 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 2 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				dc += 1; dIds[dc] = id; dArgs[dc] = buffer.readu16(b, pos); dQids[dc] = 0; if statsOn then dBytes[dc] = 2 end
				pos += 2; if pos + 3 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 4 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				dc += 1; dIds[dc] = id; dArgs[dc] = buffer.readi8(b, pos); dQids[dc] = 0; if statsOn then dBytes[dc] = 1 end
				pos += 1; if pos + 2 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 5 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				dc += 1; dIds[dc] = id; dArgs[dc] = buffer.readi16(b, pos); dQids[dc] = 0; if statsOn then dBytes[dc] = 2 end
				pos += 2; if pos + 3 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 6 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				dc += 1; dIds[dc] = id; dArgs[dc] = buffer.readi32(b, pos); dQids[dc] = 0; if statsOn then dBytes[dc] = 4 end
				pos += 4; if pos + 5 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 7 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				local _v = buffer.readf32(b, pos); if _v - _v ~= 0 then return -1, 0 end
				dc += 1; dIds[dc] = id; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = 4 end
				pos += 4; if pos + 5 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 8 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				local _v = buffer.readf64(b, pos); if _v - _v ~= 0 then return -1, 0 end
				dc += 1; dIds[dc] = id; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = 8 end
				pos += 8; if pos + 9 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		elseif pk == 9 then
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				local _b = buffer.readu8(b, pos); if _b > 1 then return -1, 0 end
				dc += 1; dIds[dc] = id; dArgs[dc] = _b == 1; dQids[dc] = 0; if statsOn then dBytes[dc] = 1 end
				pos += 1; if pos + 2 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		else
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				local _v
				if HAS_VEC3_OPS and NATIVE_VEC3 then
					_v = buffer.readvectorf32x3(b, pos); if (_v.x - _v.x) + (_v.y - _v.y) + (_v.z - _v.z) ~= 0 then return -1, 0 end
				else
					local _x, _y, _z = buffer.readf32(b, pos), buffer.readf32(b, pos + 4), buffer.readf32(b, pos + 8)
					if (_x - _x) + (_y - _y) + (_z - _z) ~= 0 then return -1, 0 end
					_v = if NATIVE_VEC3 then vector.create(_x, _y, _z) else makeVec3(_x, _y, _z)
				end
				dc += 1; dIds[dc] = id; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = 12 end
				pos += 12; if pos + 13 > len or buffer.readu8(b, pos) ~= id then break end; pos += 1
			end
		end
		ctx.itemsLeft = if chkI then iRem else iRem - (dc - sDc)
		return pos, dc
	end
]])
	end
	if hasServerNonPrimR or hasServerNonPrimU then
		add([[
	local function _mkServerFixH(id, fsz, rsAt)
		return function(b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes)
			if pos + fsz > len then return -1, 0 end
			local iRem = ctx.itemsLeft; local sDc = dc; local chkI = iRem <= len - pos
			while true do
				if chkI then if iRem <= 0 then return -1, 0 end; iRem -= 1 end
				local _v = rsAt(b, pos, ctx); if _v == nil then return -1, 0 end; pos += fsz
				dc += 1; dIds[dc] = id; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = fsz end
				if pos + 1 + fsz > len or buffer.readu8(b, pos) ~= id then break end
				pos += 1
			end
			ctx.itemsLeft = if chkI then iRem else iRem - (dc - sDc)
			return pos, dc
		end
	end
	local function _mkServerVarH(id, rsFn)
		return function(b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes)
			while true do
				if ctx.itemsLeft <= 0 then return -1, 0 end; ctx.itemsLeft -= 1
				local _ps = pos; local _v; _v, pos = rsFn(b, pos, ctx); if pos < 0 then return -1, 0 end
				dc += 1; dIds[dc] = id; dArgs[dc] = _v; dQids[dc] = 0; if statsOn then dBytes[dc] = pos - _ps end
				if pos >= len or buffer.readu8(b, pos) ~= id then break end
				pos += 1
			end
			return pos, dc
		end
	end
]])
	end
	if hasServerNonPrimR then
		add("\tlocal serverHandlersR = {}")
		for _, ch in serverInboundR do
			local pk = if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then primKindFor(ch.codecs[1]) else 0
			if pk > 0 then
				continue
			end
			if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then
				local c1 = ch.codecs[1]
				local ref1 = refVars[c1.signature]
				if c1.fixedSize ~= nil then
					add(`\tserverHandlersR[{ch.id}] = _mkServerFixH({ch.id}, {c1.fixedSize}, {ref1}.readSafeAt)`)
				else
					add(`\tserverHandlersR[{ch.id}] = _mkServerVarH({ch.id}, {ref1}.{readFnFor(c1, true)})`)
				end
			else
				add(`\tserverHandlersR[{ch.id}] = function(b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes)`)
				emitServerLeaf(ch, "\t\t", true)
				add("\tend")
			end
		end
	end
	if hasServerNonPrimU then
		add("\tlocal serverHandlersU = {}")
		for _, ch in serverInboundU do
			local pk = if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then primKindFor(ch.codecs[1]) else 0
			if pk > 0 then
				continue
			end
			if ch.kind == "event" and ch.headerBytes == 1 and #ch.codecs == 1 then
				local c1 = ch.codecs[1]
				local ref1 = refVars[c1.signature]
				if c1.fixedSize ~= nil then
					add(`\tserverHandlersU[{ch.id}] = _mkServerFixH({ch.id}, {c1.fixedSize}, {ref1}.readSafeAt)`)
				else
					add(`\tserverHandlersU[{ch.id}] = _mkServerVarH({ch.id}, {ref1}.{readFnFor(c1, true)})`)
				end
			else
				add(`\tserverHandlersU[{ch.id}] = function(b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes)`)
				emitServerLeaf(ch, "\t\t", true)
				add("\tend")
			end
		end
	end

	add("\tlocal function decodeServerFrame(b, len, ctx, unreliable, dIds, dArgs, dQids, dBytes)")
	add("\t\tlocal pos, dc = 0, 0")
	add("\t\tif unreliable then")
	if #serverInboundU == 0 then
		add("\t\t\treturn -1")
	elseif useServerTableU then
		local fbSU = if hasServerNonPrimU then "local h = serverHandlersU[id]; if h == nil then return -1 end; pos, dc = h(b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end" else "return -1"
		add(`\t\t\twhile pos < len do local b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos, dc = _decodeBatchServer(b, pos, len, ctx, _BATCH_META_U, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return -1 end; id = buffer.readu16(b, pos); if id < 254 then return -1 end; pos += 2 end; local pk = _S_PRIM_U[id]; if pk ~= nil then pos, dc = _readServerPrim(pk, id, b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end else {fbSU} end end`)
	else
		add("\t\t\twhile pos < len do")
		add("\t\t\t\tlocal b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos, dc = _decodeBatchServer(b, pos, len, ctx, _BATCH_META_U, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return -1 end; id = buffer.readu16(b, pos); if id < 254 then return -1 end; pos += 2 end")
		emitServerDispatchTree(lines, "\t\t\t\t", serverInboundU, 1, #serverInboundU, "id", function(ch, lind)
			emitServerLeaf(ch, lind, false)
		end)
		add("\t\t\tend")
	end
	add("\t\telse")
	if #serverInboundR == 0 then
		add("\t\t\treturn -1")
	elseif useServerTableR then
		local fbSR = if hasServerNonPrimR then "local h = serverHandlersR[id]; if h == nil then return -1 end; pos, dc = h(b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end" else "return -1"
		add(`\t\t\twhile pos < len do local b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos, dc = _decodeBatchServer(b, pos, len, ctx, _BATCH_META_R, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return -1 end; id = buffer.readu16(b, pos); if id < 254 then return -1 end; pos += 2 end; local pk = _S_PRIM_R[id]; if pk ~= nil then pos, dc = _readServerPrim(pk, id, b, pos, len, ctx, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end else {fbSR} end end`)
	else
		add("\t\t\twhile pos < len do")
		add("\t\t\t\tlocal b0 = buffer.readu8(b, pos); pos += 1; if b0 == 254 then pos, dc = _decodeBatchServer(b, pos, len, ctx, _BATCH_META_R, dc, dIds, dArgs, dQids, dBytes); if pos < 0 then return -1 end; continue end; local id = b0; if b0 == 255 then if pos + 2 > len then return -1 end; id = buffer.readu16(b, pos); if id < 254 then return -1 end; pos += 2 end")
		emitServerDispatchTree(lines, "\t\t\t\t", serverInboundR, 1, #serverInboundR, "id", function(ch, lind)
			emitServerLeaf(ch, lind, false)
		end)
		add("\t\t\tend")
	end
	add("\t\tend")
	add("\t\treturn dc")
	add("\tend")

	add([[
	local function _dispatchBatchServer(player, did, arr)
		local bList = batchLists[did]
		if bList ~= nil then for j = 1, #bList do if closed then return end; bList[j](player, arr) end end
		local cb = cbs[did]
		if cb ~= nil then for j = 1, #arr do if closed then return end; cb(player, arr[j]) end
		else local del = delivers[did]; if del ~= nil then for j = 1, #arr do if closed then return end; del(player, arr[j]) end end end
	end
	local _rIdx, _rDc, _rPlayer = 1, 0, nil
	local function _runRecvBorrowed()
		local dc, player = _rDc, _rPlayer
		local dIds, dArgs, dQids, dBytes = _aScratchIds, _aScratchArgs, _aScratchQids, _aScratchBytes
		while _rIdx <= dc do
			if closed then _rIdx = dc + 1; return end
			local i = _rIdx; _rIdx = i + 1
			local did = dIds[i]
			local qid = dQids[i]
			local arg = dArgs[i]; dArgs[i] = nil
			if statsOn then recvCnt[did] += if qid == -1 then #arg else 1; recvByt[did] += dBytes[i] end
			if qid == -1 then _dispatchBatchServer(player, did, arg)
			else
				local cb = cbs[did]
				if cb ~= nil then cb(player, arg)
				else local cb0 = cbs0[did]; if cb0 ~= nil then cb0(player)
				else local del = delivers[did]; if del ~= nil then del(player, arg, qid) end end end
			end
		end
	end
	local function receiveServer(player, raw, unreliable)
		if closed or type(raw) ~= "buffer" then return end
		local len = buffer.len(raw)
		if len == 0 then return end
		local limits = if unreliable then Safety.LIMITS.UNRELIABLE else Safety.LIMITS.NET
		if len > limits.maxBytes then return end
]])
	if allServerNoThrow and hasServerFix1 then
		add([[
		if not statsOn then
			local b0 = buffer.readu8(raw, 0)
			local fLen = if unreliable then _S_FIX1_LEN_U[b0] else _S_FIX1_LEN_R[b0]
			if fLen == len then
				local cb = cbs[b0]
				if cb ~= nil then
					_aFastCtx.len = len; _aFastCtx.maxDepth = limits.maxDepth; _aFastCtx.depth = 0; _aFastCtx.err = nil
					local rFn = if unreliable then _S_FIX1_FN_U[b0] else _S_FIX1_FN_R[b0]
					local _v = rFn(raw, 1, _aFastCtx)
					if _v == nil then return end
					local cOk, cErr = pcall(cb, player, _v)
					if not cOk then warn(cErr) end
					return
				end
			end
		end
]])
	end
	local setNoThrowScratch = if allServerNoThrow then " _aScratchCtx.noThrow = true;" else ""
	add([[
		local borrowed = not _aScratchInUse
		local ctx, dIds, dArgs, dQids, dBytes
		if borrowed then
			_aScratchInUse = true
			if _aScratchCtx == nil then]])
	add(`\t\t\t\t_aScratchCtx = Safety.newCtx(len, limits);{setNoThrowScratch} _aScratchLossy = unreliable`)
	add([[
			else
				_aScratchCtx.len = len; _aScratchCtx.itemsLeft = limits.maxItems; _aScratchCtx.depth = 0; _aScratchCtx.err = nil
				if _aScratchLossy ~= unreliable then
					_aScratchLossy = unreliable
					_aScratchCtx.maxBytes, _aScratchCtx.maxItems, _aScratchCtx.maxStringBytes, _aScratchCtx.maxDepth, _aScratchCtx.exact = limits.maxBytes, limits.maxItems, limits.maxStringBytes, limits.maxDepth, limits.exact
				end
			end
			ctx, dIds, dArgs, dQids, dBytes = _aScratchCtx, _aScratchIds, _aScratchArgs, _aScratchQids, _aScratchBytes
		else
			ctx, dIds, dArgs, dQids, dBytes = Safety.newCtx(len, limits), {}, {}, {}, {}]])
	if allServerNoThrow then
		add("\t\t\tctx.noThrow = true")
	end
	add("\t\tend")
	if allServerNoThrow then
		add([[
		local dc = decodeServerFrame(raw, len, ctx, unreliable, dIds, dArgs, dQids, dBytes)
		if dc < 0 or closed then
			if borrowed then if dArgs[1] ~= nil then table.clear(dArgs) end; _aScratchInUse = false end
			return
		end
]])
	else
		add([[
		local ok, dcOrErr = pcall(decodeServerFrame, raw, len, ctx, unreliable, dIds, dArgs, dQids, dBytes)
		if not ok or dcOrErr < 0 or closed then
			if borrowed then if dArgs[1] ~= nil then table.clear(dArgs) end; _aScratchInUse = false end
			return
		end
		local dc = dcOrErr
]])
	end
	add([[
		if borrowed then
			if dc == 1 and dQids[1] == 0 then
				local did = dIds[1]; local arg = dArgs[1]; dArgs[1] = nil
				if statsOn then recvCnt[did] += 1; recvByt[did] += dBytes[1] end
				local cb = cbs[did]
				if cb ~= nil then local cOk, cErr = pcall(cb, player, arg); if not cOk then warn(cErr) end
				else local cb0 = cbs0[did]; if cb0 ~= nil then local cOk, cErr = pcall(cb0, player); if not cOk then warn(cErr) end
				else local del = delivers[did]; if del ~= nil then local cOk, cErr = pcall(del, player, arg, 0); if not cOk then warn(cErr) end end end end
				_aScratchInUse = false
				return
			end
			_rIdx, _rDc, _rPlayer = 1, dc, player
			while _rIdx <= dc and not closed do
				local cOk, cErr = pcall(_runRecvBorrowed)
				if not cOk then warn(cErr) end
			end
			_rPlayer = nil
			if _rIdx <= dc then for j = _rIdx, dc do dArgs[j] = nil end end
			_aScratchInUse = false
		else
			local idx = 1
			local function runLocal()
				while idx <= dc do
					if closed then idx = dc + 1; return end
					local i = idx; idx = i + 1
					local did = dIds[i]
					local qid = dQids[i]
					if statsOn then recvCnt[did] += if qid == -1 then #dArgs[i] else 1; recvByt[did] += dBytes[i] end
					if qid == -1 then _dispatchBatchServer(player, did, dArgs[i])
					else
						local cb = cbs[did]
						if cb ~= nil then cb(player, dArgs[i])
						else local cb0 = cbs0[did]; if cb0 ~= nil then cb0(player)
						else local del = delivers[did]; if del ~= nil then del(player, dArgs[i], qid) end end end
					end
				end
			end
			while idx <= dc and not closed do
				local cOk, cErr = pcall(runLocal)
				if not cOk then warn(cErr) end
			end
		end
	end

	local openFn = customTransport or Transport.open
	bridge = openFn(name, SIGNATURE, timeout, function(player, data, lossy)
		if isServer then receiveServer(player, data, lossy) else receiveClient(player, data, lossy) end
	end, flushAll)
	isServer, wake, activePeers, isPlayerFn, sendRaw = bridge.server, bridge.wake, bridge.activePeers, bridge.isPlayer, bridge.send
	dispatch = bridge.dispatch or Dispatch
	hasOnLeave = bridge.onLeave ~= nil

	if bridge.onLeave then
		bridge.onLeave(function(player)
			if peerR ~= nil then peerR[player] = nil end
			if peerU ~= nil then peerU[player] = nil end
			if player == pRLast then pRLast, pRRec, pRBuf, pRPos, pRCap, pRLim = nil, nil, nil, 0, 0, 0 end
			if player == pULast then pULast, pURec, pUBuf, pUPos, pUCap, pULim = nil, nil, nil, 0, 0, 0 end
]])
	if hasRpc then
		add("\t\t\trpcInFlight[player] = nil")
	end
	add([[
		end)
	end

	local function rebuildDeliver(id, arity)
		cbGen += 1
		local sList, aList = syncLists[id], asyncLists[id]
		local ns, na = if sList then #sList else 0, if aList then #aList else 0
		if ns == 0 and na == 0 then cbs[id], cbs0[id], delivers[id] = nil, nil, nil; return end
		if ns == 1 and na == 0 then
			local fn = sList[1]
			if arity == 1 or (arity == 0 and not isServer) then
				cbs[id], cbs0[id] = fn, nil
				delivers[id] = if isServer then function(p, val) fn(p, val) end elseif arity == 0 then function() fn() end else function(_, val) fn(val) end
			elseif arity == 0 then
				cbs[id], cbs0[id] = nil, fn
				delivers[id] = function(p) fn(p) end
			else
				cbs[id], cbs0[id] = nil, nil
				delivers[id] = if isServer then function(p, val) fn(p, table.unpack(val, 1, arity)) end else function(_, val) fn(table.unpack(val, 1, arity)) end
			end
			return
		end
		cbs[id], cbs0[id] = nil, nil
		if ns == 0 and na == 1 then
			local fn = aList[1]
			if isServer then
				delivers[id] = if arity == 0 then function(p) dispatch(fn, p) end elseif arity == 1 then function(p, val) dispatch(fn, p, val) end else function(p, val) dispatch(fn, p, table.unpack(val, 1, arity)) end
			else
				delivers[id] = if arity == 0 then function() dispatch(fn) end elseif arity == 1 then function(_, val) dispatch(fn, val) end else function(_, val) dispatch(fn, table.unpack(val, 1, arity)) end
			end
			return
		end
		delivers[id] = function(p, val)
			if sList then
				local nS = #sList
				if isServer then
					if arity == 0 then for j = 1, nS do if closed then return end; local ok, err = pcall(sList[j], p); if not ok then warn(err) end end elseif arity == 1 then for j = 1, nS do if closed then return end; local ok, err = pcall(sList[j], p, val); if not ok then warn(err) end end else for j = 1, nS do if closed then return end; local ok, err = pcall(sList[j], p, table.unpack(val, 1, arity)); if not ok then warn(err) end end end
				else
					if arity == 0 then for j = 1, nS do if closed then return end; sList[j]() end elseif arity == 1 then for j = 1, nS do if closed then return end; sList[j](val) end else for j = 1, nS do if closed then return end; sList[j](table.unpack(val, 1, arity)) end end
				end
			end
			if aList and not closed then
				local nA = #aList
				if isServer then
					if arity == 0 then for j = 1, nA do if closed then return end; dispatch(aList[j], p) end elseif arity == 1 then for j = 1, nA do if closed then return end; dispatch(aList[j], p, val) end else for j = 1, nA do if closed then return end; dispatch(aList[j], p, table.unpack(val, 1, arity)) end end
				else
					if arity == 0 then for j = 1, nA do if closed then return end; dispatch(aList[j]) end elseif arity == 1 then for j = 1, nA do if closed then return end; dispatch(aList[j], val) end else for j = 1, nA do if closed then return end; dispatch(aList[j], table.unpack(val, 1, arity)) end end
				end
			end
		end
	end

	local function makeReg(id, chName, expectServer, arity, isSync)
		return function(fn)
			if closed then error("Ion: network is destroyed", 3) end
			if type(fn) ~= "function" then error("Ion: listener must be a function", 3) end
			if isServer ~= expectServer then error("Ion: cannot listen on " .. chName .. " from this side", 3) end
			local lists = if isSync then syncLists else asyncLists
			local toks = if isSync then syncToks else asyncToks
			local prev = lists[id]
			local prevT = toks[id]
			local nextList = if prev ~= nil then table.clone(prev) else {}
			local nextToks = if prevT ~= nil then table.clone(prevT) else {}
			local tok = {}
			table.insert(nextList, fn); table.insert(nextToks, tok)
			lists[id] = nextList; toks[id] = nextToks; rebuildDeliver(id, arity)
			local active = true
			return table.freeze({
				Disconnect = function()
					if not active then return end
					active = false
					if closed then return end
					local cur = lists[id]
					local curT = toks[id]
					if cur == nil or curT == nil then return end
					local idx = table.find(curT, tok)
					if idx ~= nil then
						local nextL = table.clone(cur)
						local nextT = table.clone(curT)
						table.remove(nextL, idx)
						table.remove(nextT, idx)
						lists[id] = if #nextL > 0 then nextL else nil
						toks[id] = if #nextT > 0 then nextT else nil
						rebuildDeliver(id, arity)
					end
				end,
			})
		end
	end

	local function makeBatchReg(id, chName, isToServer)
		return function(fn)
			if closed then error("Ion: network is destroyed", 3) end
			if isToServer and not isServer then error("Ion: " .. chName .. " can only be listened on server", 3) end
			if not isToServer and isServer then error("Ion: " .. chName .. " can only be listened on client", 3) end
			if type(fn) ~= "function" then error("Ion: expected listener function", 3) end
			local cur = batchLists[id]; local curT = batchToks[id]
			local nextL = if cur then table.clone(cur) else {}
			local nextT = if curT then table.clone(curT) else {}
			local tok = {}
			table.insert(nextL, fn); table.insert(nextT, tok)
			batchLists[id] = nextL; batchToks[id] = nextT
			local active = true
			return table.freeze({ Disconnect = function() if not active then return end; active = false; local l = batchLists[id]; local t = batchToks[id]; local idx = if t then table.find(t, tok) else nil; if idx ~= nil then local p = table.clone(l); local pt = table.clone(t); table.remove(p, idx); table.remove(pt, idx); batchLists[id] = if #p > 0 then p else nil; batchToks[id] = if #pt > 0 then pt else nil end end })
		end
	end
	local function makeViewReg(id, chName)
		return function(fn)
			if closed then error("Ion: network is destroyed", 3) end
			if isServer then error("Ion: " .. chName .. " can only be listened on client", 3) end
			if type(fn) ~= "function" then error("Ion: expected listener function", 3) end
			local cur = viewLists[id]; local curT = viewToks[id]
			local nextL = if cur then table.clone(cur) else {}
			local nextT = if curT then table.clone(curT) else {}
			local tok = {}
			table.insert(nextL, fn); table.insert(nextT, tok)
			viewLists[id] = nextL; viewToks[id] = nextT
			local active = true
			return table.freeze({ Disconnect = function() if not active then return end; active = false; local l = viewLists[id]; local t = viewToks[id]; local idx = if t then table.find(t, tok) else nil; if idx ~= nil then local p = table.clone(l); local pt = table.clone(t); table.remove(p, idx); table.remove(pt, idx); viewLists[id] = if #p > 0 then p else nil; viewToks[id] = if #pt > 0 then pt else nil end end })
		end
	end

	local controller = {}
]])

	if compactMode then
		if hasToServer then
			add([[
	local function _mkCFix(lossy, id, total, wAt)
		if lossy then
			return function(v)
				if closed then error("Ion: network is destroyed", 2) end
				local np = cUPos + total
				if np <= cULim then buffer.writeu8(cUBuf, cUPos, id); wAt(cUBuf, cUPos + 1, v); cUPos = np; if not dirty then dirty = true; if wake then wake() end end; return end
				_cFixedSlow(true, id, total, wAt, v)
			end
		end
		return function(v)
			if closed then error("Ion: network is destroyed", 2) end
			local np = cRPos + total
			if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); wAt(cRBuf, cRPos + 1, v); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end
			_cFixedSlow(false, id, total, wAt, v)
		end
	end
	local function _mkCPrim(lossy, id, pk, wAt)
		if not lossy then
			if pk == 3 then return function(v) if closed then error("Ion: network is destroyed", 2) end; local np = cRPos + 5; if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); buffer.writeu32(cRBuf, cRPos + 1, v); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _cFixedSlow(false, id, 5, wAt, v) end
			elseif pk == 1 then return function(v) if closed then error("Ion: network is destroyed", 2) end; local np = cRPos + 2; if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); buffer.writeu8(cRBuf, cRPos + 1, v); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _cFixedSlow(false, id, 2, wAt, v) end
			elseif pk == 7 then return function(v) if closed then error("Ion: network is destroyed", 2) end; local np = cRPos + 5; if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); buffer.writef32(cRBuf, cRPos + 1, v); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _cFixedSlow(false, id, 5, wAt, v) end
			elseif pk == 2 then return function(v) if closed then error("Ion: network is destroyed", 2) end; local np = cRPos + 3; if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); buffer.writeu16(cRBuf, cRPos + 1, v); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _cFixedSlow(false, id, 3, wAt, v) end
			elseif pk == 6 then return function(v) if closed then error("Ion: network is destroyed", 2) end; local np = cRPos + 5; if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); buffer.writei32(cRBuf, cRPos + 1, v); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _cFixedSlow(false, id, 5, wAt, v) end
			elseif pk == 8 then return function(v) if closed then error("Ion: network is destroyed", 2) end; local np = cRPos + 9; if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); buffer.writef64(cRBuf, cRPos + 1, v); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _cFixedSlow(false, id, 9, wAt, v) end
			elseif pk == 9 then return function(v) if closed then error("Ion: network is destroyed", 2) end; local np = cRPos + 2; if np <= cRLim then buffer.writeu8(cRBuf, cRPos, id); buffer.writeu8(cRBuf, cRPos + 1, if v then 1 else 0); cRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _cFixedSlow(false, id, 2, wAt, v) end end
		end
		return _mkCFix(lossy, id, 1 + _PRIM_SZ[pk], wAt)
	end
	local function _mkC1WM(id, hdrB, w, wc)
		return function(cur, chk, a1)
			local st = cur.pos; local hb = if st + hdrB <= cur.cap then cur.buf else ensure(cur, hdrB)
			if hdrB == 1 then buffer.writeu8(hb, st, id) else buffer.writeu8(hb, st, 255); buffer.writeu16(hb, st + 1, id) end
			cur.pos = st + hdrB
			if chk then wc(cur, a1) else w(cur, a1) end
			return cur.pos - st
		end
	end
	local function _mkToServer1(lossy, id, hdrB, chName, isImm, fsz, pKind, cRef)
		local wm = _mkC1WM(id, hdrB, cRef.write, cRef.writeChecked)
		local sendFn
		if not isServer and not isImm and not validateOn and not statsOn and hdrB == 1 then
			if pKind > 0 then
				sendFn = _mkCPrim(lossy, id, pKind, cRef.writeAt)
			elseif fsz ~= nil and 1 + fsz <= (if lossy then 900 else 65536) then
				sendFn = _mkCFix(lossy, id, 1 + fsz, cRef.writeAt)
			else
				local wFn = cRef.write
				sendFn = if lossy then function(v) _cVarFastU(id, wFn, v) end else function(v) _cVarFastR(id, wFn, v) end
			end
		else
			sendFn = function(a1) _cGeneralSend(lossy, id, hdrB, isImm, wm, a1) end
		end
		return table.freeze({
			send = sendFn,
			sendMany = function(items) if isServer then error("Ion: " .. chName .. " can only be sent from client", 3) end; _sendManyShared(1, lossy, id, hdrB, isImm, fsz, pKind, if validateOn then cRef.writeCheckedAt else cRef.writeAt, if validateOn then cRef.writeChecked else cRef.write, nil, items) end,
			on = makeReg(id, chName, true, 1, true), onAsync = makeReg(id, chName, true, 1, false), onBatch = makeBatchReg(id, chName, true),
		})
	end
]])
		end
		if hasToClient then
			add([[
	local function _mkPFix(lossy, id, total, wAt)
		if lossy then
			if hasOnLeave then
				return function(player, v)
					if closed then error("Ion: network is destroyed", 2) end
					if player ~= pULast then
						if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
						if bUPos > 0 then flushBU(true) end; switchPeerU(player)
					elseif bUPos > 0 then flushBU(true) end
					local np = pUPos + total
					if np <= pULim then buffer.writeu8(pUBuf, pUPos, id); wAt(pUBuf, pUPos + 1, v); pUPos = np; if not hasPrivateU then hasPrivateU = true end; if not dirty then dirty = true; if wake then wake() end end; return end
					_pFixedSlow(true, id, total, wAt, v)
				end
			end
			return function(player, v)
				if closed then error("Ion: network is destroyed", 2) end
				if player ~= pULast then
					if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
					if bUPos > 0 then flushBU(true) end; switchPeerU(player)
				else
					if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
					if bUPos > 0 then flushBU(true) end
				end
				local np = pUPos + total
				if np <= pULim then buffer.writeu8(pUBuf, pUPos, id); wAt(pUBuf, pUPos + 1, v); pUPos = np; if not hasPrivateU then hasPrivateU = true end; if not dirty then dirty = true; if wake then wake() end end; return end
				_pFixedSlow(true, id, total, wAt, v)
			end
		end
		if hasOnLeave then
			return function(player, v)
				if closed then error("Ion: network is destroyed", 2) end
				if player ~= pRLast then
					if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
					if bRPos > 0 then flushBR(true) end; switchPeerR(player)
				elseif bRPos > 0 then flushBR(true) end
				local np = pRPos + total
				if np <= pRLim then buffer.writeu8(pRBuf, pRPos, id); wAt(pRBuf, pRPos + 1, v); pRPos = np; if not hasPrivateR then hasPrivateR = true end; if not dirty then dirty = true; if wake then wake() end end; return end
				_pFixedSlow(false, id, total, wAt, v)
			end
		end
		return function(player, v)
			if closed then error("Ion: network is destroyed", 2) end
			if player ~= pRLast then
				if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
				if bRPos > 0 then flushBR(true) end; switchPeerR(player)
			else
				if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
				if bRPos > 0 then flushBR(true) end
			end
			local np = pRPos + total
			if np <= pRLim then buffer.writeu8(pRBuf, pRPos, id); wAt(pRBuf, pRPos + 1, v); pRPos = np; if not hasPrivateR then hasPrivateR = true end; if not dirty then dirty = true; if wake then wake() end end; return end
			_pFixedSlow(false, id, total, wAt, v)
		end
	end
	local function _mkPPrim(lossy, id, pk, wAt)
		if not lossy and hasOnLeave then
			if pk == 3 then
				return function(player, v)
					if closed then error("Ion: network is destroyed", 2) end
					if player ~= pRLast then if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end; if bRPos > 0 then flushBR(true) end; switchPeerR(player) elseif bRPos > 0 then flushBR(true) end
					local np = pRPos + 5; if np <= pRLim then buffer.writeu8(pRBuf, pRPos, id); buffer.writeu32(pRBuf, pRPos + 1, v); pRPos = np; if not hasPrivateR then hasPrivateR = true end; if not dirty then dirty = true; if wake then wake() end end; return end
					_pFixedSlow(false, id, 5, wAt, v)
				end
			elseif pk == 1 then
				return function(player, v)
					if closed then error("Ion: network is destroyed", 2) end
					if player ~= pRLast then if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end; if bRPos > 0 then flushBR(true) end; switchPeerR(player) elseif bRPos > 0 then flushBR(true) end
					local np = pRPos + 2; if np <= pRLim then buffer.writeu8(pRBuf, pRPos, id); buffer.writeu8(pRBuf, pRPos + 1, v); pRPos = np; if not hasPrivateR then hasPrivateR = true end; if not dirty then dirty = true; if wake then wake() end end; return end
					_pFixedSlow(false, id, 2, wAt, v)
				end
			elseif pk == 7 then
				return function(player, v)
					if closed then error("Ion: network is destroyed", 2) end
					if player ~= pRLast then if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end; if bRPos > 0 then flushBR(true) end; switchPeerR(player) elseif bRPos > 0 then flushBR(true) end
					local np = pRPos + 5; if np <= pRLim then buffer.writeu8(pRBuf, pRPos, id); buffer.writef32(pRBuf, pRPos + 1, v); pRPos = np; if not hasPrivateR then hasPrivateR = true end; if not dirty then dirty = true; if wake then wake() end end; return end
					_pFixedSlow(false, id, 5, wAt, v)
				end
			end
		end
		return _mkPFix(lossy, id, 1 + _PRIM_SZ[pk], wAt)
	end
	local function _mkBFix(lossy, id, total, wAt)
		if lossy then
			return function(v)
				if closed then error("Ion: network is destroyed", 2) end
				if hasPrivateU then flushPrivateU() end
				local np = bUPos + total
				if np <= bULim then buffer.writeu8(bUBuf, bUPos, id); wAt(bUBuf, bUPos + 1, v); bUPos = np; if not dirty then dirty = true; if wake then wake() end end; return end
				_bFixedSlow(true, id, total, wAt, v)
			end
		end
		return function(v)
			if closed then error("Ion: network is destroyed", 2) end
			if hasPrivateR then flushPrivateR() end
			local np = bRPos + total
			if np <= bRLim then buffer.writeu8(bRBuf, bRPos, id); wAt(bRBuf, bRPos + 1, v); bRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end
			_bFixedSlow(false, id, total, wAt, v)
		end
	end
	local function _mkBPrim(lossy, id, pk, wAt)
		if not lossy then
			if pk == 3 then return function(v) if closed then error("Ion: network is destroyed", 2) end; if hasPrivateR then flushPrivateR() end; local np = bRPos + 5; if np <= bRLim then buffer.writeu8(bRBuf, bRPos, id); buffer.writeu32(bRBuf, bRPos + 1, v); bRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _bFixedSlow(false, id, 5, wAt, v) end
			elseif pk == 1 then return function(v) if closed then error("Ion: network is destroyed", 2) end; if hasPrivateR then flushPrivateR() end; local np = bRPos + 2; if np <= bRLim then buffer.writeu8(bRBuf, bRPos, id); buffer.writeu8(bRBuf, bRPos + 1, v); bRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _bFixedSlow(false, id, 2, wAt, v) end
			elseif pk == 7 then return function(v) if closed then error("Ion: network is destroyed", 2) end; if hasPrivateR then flushPrivateR() end; local np = bRPos + 5; if np <= bRLim then buffer.writeu8(bRBuf, bRPos, id); buffer.writef32(bRBuf, bRPos + 1, v); bRPos = np; if not dirty then dirty = true; if wake then wake() end end; return end; _bFixedSlow(false, id, 5, wAt, v) end end
		end
		return _mkBFix(lossy, id, 1 + _PRIM_SZ[pk], wAt)
	end
	local function _mkToClient1(lossy, id, hdrB, chName, isImm, fsz, pKind, cRef)
		local wm = function(cur, chk, a1)
			local st = cur.pos; local hb = if st + hdrB <= cur.cap then cur.buf else ensure(cur, hdrB)
			if hdrB == 1 then buffer.writeu8(hb, st, id) else buffer.writeu8(hb, st, 255); buffer.writeu16(hb, st + 1, id) end
			cur.pos = st + hdrB
			if chk then cRef.writeChecked(cur, a1) else cRef.write(cur, a1) end
			return cur.pos - st
		end
		local sendFn, bcastFn
		if isServer and not isImm and not validateOn and not statsOn and hdrB == 1 then
			if pKind > 0 then
				sendFn = _mkPPrim(lossy, id, pKind, cRef.writeAt)
				bcastFn = _mkBPrim(lossy, id, pKind, cRef.writeAt)
			elseif fsz ~= nil and 1 + fsz <= (if lossy then 900 else 65536) then
				sendFn = _mkPFix(lossy, id, 1 + fsz, cRef.writeAt)
				bcastFn = _mkBFix(lossy, id, 1 + fsz, cRef.writeAt)
			else
				local wFn = cRef.write
				sendFn = if lossy then function(player, v) _pVarFastU(id, wFn, player, v) end else function(player, v) _pVarFastR(id, wFn, player, v) end
				bcastFn = if lossy then function(v) _bVarFastU(id, wFn, v) end else function(v) _bVarFastR(id, wFn, v) end
			end
		else
			sendFn = function(player, a1) _pGeneralSend(lossy, id, hdrB, isImm, wm, player, a1) end
			bcastFn = function(a1) _bGeneralSend(lossy, id, hdrB, isImm, wm, a1) end
		end
		return table.freeze({
			send = sendFn, broadcast = bcastFn,
			sendList = function(players, a1) _sendListShared(lossy, id, hdrB, isImm, wm, players, a1) end,
			sendExcept = function(excluded, a1) _sendExceptShared(lossy, id, hdrB, isImm, wm, excluded, a1) end,
			sendMany = function(player, items) if not isServer then error("Ion: " .. chName .. " can only be sent from server", 3) end; if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end; _sendManyShared(2, lossy, id, hdrB, isImm, fsz, pKind, if validateOn then cRef.writeCheckedAt else cRef.writeAt, if validateOn then cRef.writeChecked else cRef.write, player, items) end,
			broadcastMany = function(items) if not isServer then error("Ion: " .. chName .. " can only be broadcast from server", 3) end; _sendManyShared(3, lossy, id, hdrB, isImm, fsz, pKind, if validateOn then cRef.writeCheckedAt else cRef.writeAt, if validateOn then cRef.writeChecked else cRef.write, nil, items) end,
			on = makeReg(id, chName, false, 1, true), onAsync = makeReg(id, chName, false, 1, false), onBatch = makeBatchReg(id, chName, false), onView = makeViewReg(id, chName),
		})
	end
]])
		end
	end

	-- Register server RPC dispatchers eagerly so unhandled RPCs always reply even before .handle() is accessed
	if hasRpc then
		add("\tif isServer then")
		add([[
		local function _sendRpcErr(id, hdrB, player, qid, msg)
			local alive = if activePeers ~= nil then activePeers[player] == true else isPlayerFn(player)
			if closed or not alive then return end
			local borrowedW = not _aRpcInUse
			local w
			if borrowedW then _aRpcInUse = true; w = _aRpcPool; w.pos = 0 else w = { buf = buffer.create(64), pos = 0, cap = 64, limitCap = 65536, fastCap = 64 } end
			local hb = ensure(w, hdrB + 3)
			if hdrB == 1 then buffer.writeu8(hb, 0, id) else buffer.writeu8(hb, 0, 255); buffer.writeu16(hb, 1, id) end
			buffer.writeu16(hb, hdrB, qid); buffer.writeu8(hb, hdrB + 2, 1); w.pos = hdrB + 3
			RPC_ERR_STR.write(w, msg)
			local lenOut = w.pos
			local out = buffer.create(lenOut); buffer.copy(out, 0, w.buf, 0, lenOut)
			if borrowedW then if w.cap > 16384 then w.buf = buffer.create(64); w.cap = 64; w.fastCap = 64 end; w.pos = 0; _aRpcInUse = false end
			if statsOn then sentCnt[id] += 1; sentByt[id] += lenOut - hdrB end
			sendRaw(player, out, false)
		end
]])
		for _, ch in channels do
			if ch.kind == "rpc" then
				local id = ch.id
				local hdrB = ch.headerBytes
				local resC = ch.resCodec :: any
				local resRef = refVars[resC.signature]
				local resFsz = resC.fixedSize
				local resInline = helpers.canInlineFixed(resC)
				local resTypeCheck = if resC.kind == "bool" then 'type(reply) == "boolean"' elseif resC.kind == "u8" or resC.kind == "u16" or resC.kind == "u32" or resC.kind == "i8" or resC.kind == "i16" or resC.kind == "i32" or resC.kind == "f32" or resC.kind == "f64" or resC.kind == "f16" then 'type(reply) == "number"' else nil
				add("\t\tdo")
				add(`\t\t\tlocal _resW = if validateOn then {resRef}.writeChecked else {resRef}.write`)
				add(`\t\t\tlocal function _runRpc(player, qid, req)`)
				add(`\t\t\t\tlocal infl = rpcInFlight[player] or 0`)
				add(`\t\t\t\tif infl >= 64 then _sendRpcErr({id}, {hdrB}, player, qid, "Ion: too many in-flight RPCs"); return end`)
				add(`\t\t\t\tlocal handler = rpcHandlers[{id}]`)
				add(`\t\t\t\tif handler == nil then _sendRpcErr({id}, {hdrB}, player, qid, "unhandled rpc"); return end`)
				add(`\t\t\t\trpcInFlight[player] = infl + 1`)
				add(`\t\t\t\tlocal callOk, reply = pcall(handler, player, req)`)
				add(`\t\t\t\tlocal rem = (rpcInFlight[player] or 1) - 1; rpcInFlight[player] = if rem > 0 then rem else 0`)
				add(`\t\t\t\tif not callOk then _sendRpcErr({id}, {hdrB}, player, qid, string.sub(tostring(reply), 1, 1024)); return end`)
				if resInline and resFsz ~= nil and resTypeCheck ~= nil and hdrB + 3 + resFsz <= 65536 then
					local outLen = hdrB + 3 + resFsz
					add("\t\t\t\tif not validateOn then")
					add(`\t\t\t\t\tif {resTypeCheck} then`)
					add("\t\t\t\t\t\tif not closed and (if activePeers ~= nil then activePeers[player] == true else isPlayerFn(player)) then")
					add(`\t\t\t\t\t\t\tlocal out = buffer.create({outLen})`)
					emitIdWrite(lines, "\t\t\t\t\t\t\t", "out", "0", id, hdrB)
					add(`\t\t\t\t\t\t\tbuffer.writeu16(out, {hdrB}, qid); buffer.writeu8(out, {hdrB + 2}, 0)`)
					helpers.emitFixedWrite(lines, "\t\t\t\t\t\t\t", resC, "out", tostring(hdrB + 3), "reply", false)
					add(`\t\t\t\t\t\t\tif statsOn then sentCnt[{id}] += 1; sentByt[{id}] += {outLen - hdrB} end`)
					add("\t\t\t\t\t\t\tsendRaw(player, out, false)")
					add("\t\t\t\t\t\tend; return")
					add("\t\t\t\t\tend")
					add(`\t\t\t\t\t_sendRpcErr({id}, {hdrB}, player, qid, "Ion: invalid RPC reply type"); return`)
					add("\t\t\t\tend")
				end
				add("\t\t\t\tlocal alive = if activePeers ~= nil then activePeers[player] == true else isPlayerFn(player)")
				add("\t\t\t\tif closed or not alive then return end")
				add("\t\t\t\tlocal borrowedW = not _aRpcInUse")
				add("\t\t\t\tlocal w")
				add("\t\t\t\tif borrowedW then _aRpcInUse = true; w = _aRpcPool; w.pos = 0 else w = { buf = buffer.create(64), pos = 0, cap = 64, limitCap = 65536, fastCap = 64 } end")
				add(`\t\t\t\tlocal hb = ensure(w, {hdrB + 2})`)
				emitIdWrite(lines, "\t\t\t\t", "hb", "0", id, hdrB)
				add(`\t\t\t\tbuffer.writeu16(hb, {hdrB}, qid); w.pos = {hdrB + 2}`)
				add("\t\t\t\tlocal st = w.pos; local encOk, encErr = pcall(_encodeRpcOk, w, _resW, reply)")
				add("\t\t\t\tif not encOk then w.pos = st; local eb = ensure(w, 1); buffer.writeu8(eb, w.pos, 1); w.pos += 1; RPC_ERR_STR.write(w, string.sub(tostring(encErr), 1, 1024)) end")
				add("\t\t\t\tlocal lenOut = w.pos")
				add("\t\t\t\tlocal out = buffer.create(lenOut); buffer.copy(out, 0, w.buf, 0, lenOut)")
				add("\t\t\t\tif borrowedW then if w.cap > 16384 then w.buf = buffer.create(64); w.cap = 64; w.fastCap = 64 end; w.pos = 0; _aRpcInUse = false end")
				add(`\t\t\t\tif statsOn then sentCnt[{id}] += 1; sentByt[{id}] += lenOut - {hdrB} end; sendRaw(player, out, false)`)
				add("\t\t\tend")
				add(`\t\t\tdelivers[{id}] = function(player, req, qid) dispatch(_runRpc, player, qid, req) end`)
				add("\t\tend")
			end
		end
		add("\tend")
	end

	-- Lazy per-channel binding builder: channels are materialized on first access and cached on controller via rawset
	add("\tlocal function _buildCh(chName)")
	if compactMode then
		add("\t\tlocal d = _CH_DESC[chName]")
		add("\t\tif d ~= nil then")
		add("\t\t\tlocal isImm = if d.imm ~= nil then d.imm else immediateDefault")
		if hasToServer and hasToClient then
			add("\t\t\tif d.toServer then return _mkToServer1(d.lossy, d.id, d.hdrB, chName, isImm, d.fsz, d.pk, d.ref) end")
			add("\t\t\treturn _mkToClient1(d.lossy, d.id, d.hdrB, chName, isImm, d.fsz, d.pk, d.ref)")
		elseif hasToServer then
			add("\t\t\treturn _mkToServer1(d.lossy, d.id, d.hdrB, chName, isImm, d.fsz, d.pk, d.ref)")
		elseif hasToClient then
			add("\t\t\treturn _mkToClient1(d.lossy, d.id, d.hdrB, chName, isImm, d.fsz, d.pk, d.ref)")
		end
		add("\t\tend")
	end

	local firstBranch = true
	for _, ch in channels do
		if compactMode and ch.kind == "event" and #ch.codecs == 1 then
			continue
		end
		local id = ch.id
		local hdrB = ch.headerBytes
		local chLit = propLit(ch.name)
		local lossy = ch.unreliable
		local limit = if lossy then 900 else 65536
		local lossyLit = if lossy then "true" else "false"
		local immExpr = if ch.immediate ~= nil then (if ch.immediate then "true" else "false") else "immediateDefault"
		local kw = if firstBranch then "if" else "elseif"
		firstBranch = false

		add(`\t\t{kw} chName == {chLit} then`)
		if ch.kind == "event" then
			local arity = #ch.codecs
			local c1 = if arity == 1 then ch.codecs[1] else nil
			local ref1 = if c1 ~= nil then refVars[c1.signature] else ""
			local fsz1: number? = if c1 ~= nil then c1.fixedSize else nil

			add("\t\t\tlocal function _wm(w, chk, a1, a2, a3, a4, a5, a6, a7, a8)")
			add(`\t\t\t\tlocal _st = w.pos; local _hb = if _st + {hdrB} <= w.cap then w.buf else ensure(w, {hdrB})`)
			emitIdWrite(lines, "\t\t\t\t", "_hb", "_st", id, hdrB)
			add(`\t\t\t\tw.pos = _st + {hdrB}`)
			for j = 1, arity do
				local refj = refVars[ch.codecs[j].signature]
				add(`\t\t\t\tif chk then {refj}.writeChecked(w, a{j}) else {refj}.write(w, a{j}) end`)
			end
			add("\t\t\t\treturn w.pos - _st")
			add("\t\t\tend")
			add(`\t\t\tlocal isImm = {immExpr}`)

			if ch.direction == "toServer" then
				local bVar = if lossy then "cUBuf" else "cRBuf"
				local pVar = if lossy then "cUPos" else "cRPos"
				local lVar = if lossy then "cULim" else "cRLim"
				add("\t\t\tlocal sendFn")
				add("\t\t\tif not isServer and not isImm and not validateOn and not statsOn then")
				if hdrB == 1 and arity == 0 then
					add("\t\t\t\tsendFn = function()")
					add('\t\t\t\t\tif closed then error("Ion: network is destroyed", 2) end')
					add(`\t\t\t\t\tlocal np = {pVar} + 1; if np <= {lVar} then buffer.writeu8({bVar}, {pVar}, {id}); {pVar} = np; if not dirty then dirty = true; if wake then wake() end end; return end`)
					add(`\t\t\t\t\t_cFixedSlow({lossyLit}, {id}, 1, nil, nil)`)
					add("\t\t\t\tend")
				elseif hdrB == 1 and arity == 1 and fsz1 ~= nil and 1 + fsz1 <= limit then
					local total = 1 + fsz1
					local inlineF = helpers.canInlineFixed(c1)
					local inlineS = not inlineF and not compactMode and helpers.canInlineFlatFixedStruct(c1)
					add(`\t\t\t\tlocal _wAt = {ref1}.writeAt`)
					add("\t\t\t\tsendFn = function(v)")
					add('\t\t\t\t\tif closed then error("Ion: network is destroyed", 2) end')
					add(`\t\t\t\t\tlocal np = {pVar} + {total}`)
					add(`\t\t\t\t\tif np <= {lVar} then`)
					add(`\t\t\t\t\t\tbuffer.writeu8({bVar}, {pVar}, {id})`)
					if inlineF then
						helpers.emitFixedWrite(lines, "\t\t\t\t\t\t", c1, bVar, `{pVar} + 1`, "v", false)
					elseif inlineS then
						helpers.emitFlatFixedStructWrite(lines, "\t\t\t\t\t\t", c1, bVar, `{pVar} + 1`, "v", false)
					else
						add(`\t\t\t\t\t\t_wAt({bVar}, {pVar} + 1, v)`)
					end
					add(`\t\t\t\t\t\t{pVar} = np; if not dirty then dirty = true; if wake then wake() end end; return`)
					add("\t\t\t\t\tend")
					add(`\t\t\t\t\t_cFixedSlow({lossyLit}, {id}, {total}, _wAt, v)`)
					add("\t\t\t\tend")
				elseif hdrB == 1 and arity == 1 then
					local varFn = if lossy then "_cVarFastU" else "_cVarFastR"
					add(`\t\t\t\tlocal _wFn = {ref1}.write`)
					add(`\t\t\t\tsendFn = function(v) {varFn}({id}, _wFn, v) end`)
				else
					add(`\t\t\t\tsendFn = function(a1, a2, a3, a4, a5, a6, a7, a8) _cGeneralSend({lossyLit}, {id}, {hdrB}, false, _wm, a1, a2, a3, a4, a5, a6, a7, a8) end`)
				end
				add("\t\t\telse")
				add(`\t\t\t\tsendFn = function(a1, a2, a3, a4, a5, a6, a7, a8) _cGeneralSend({lossyLit}, {id}, {hdrB}, isImm, _wm, a1, a2, a3, a4, a5, a6, a7, a8) end`)
				add("\t\t\tend")
				local pkLit = if c1 ~= nil then tostring(primKindFor(c1)) else "0"
				local sendManyExpr = if arity == 1 then `function(items) if isServer then error("Ion: " .. {chLit} .. " can only be sent from client", 3) end; _sendManyShared(1, {lossyLit}, {id}, {hdrB}, isImm, {if fsz1 ~= nil then tostring(fsz1) else "nil"}, {pkLit}, if validateOn then {ref1}.writeCheckedAt else {ref1}.writeAt, if validateOn then {ref1}.writeChecked else {ref1}.write, nil, items) end` else 'function() error("Ion: sendMany requires single-codec channel", 3) end'
				add(`\t\t\treturn table.freeze(\{ send = sendFn, sendMany = {sendManyExpr}, on = makeReg({id}, {chLit}, true, {arity}, true), onAsync = makeReg({id}, {chLit}, true, {arity}, false), onBatch = makeBatchReg({id}, {chLit}, true) \})`)
			else
				-- toClient
				local bbVar = if lossy then "bUBuf" else "bRBuf"
				local bpVar = if lossy then "bUPos" else "bRPos"
				local blVar = if lossy then "bULim" else "bRLim"
				local flBFn = if lossy then "flushBU" else "flushBR"
				local flPrivFn = if lossy then "flushPrivateU" else "flushPrivateR"
				local hasPrivVar = if lossy then "hasPrivateU" else "hasPrivateR"
				local pLast = if lossy then "pULast" else "pRLast"
				local pbVar = if lossy then "pUBuf" else "pRBuf"
				local ppVar = if lossy then "pUPos" else "pRPos"
				local plVar = if lossy then "pULim" else "pRLim"
				local swPeer = if lossy then "switchPeerU" else "switchPeerR"

				add("\t\t\tlocal sendFn, bcastFn")
				add("\t\t\tif isServer and not isImm and not validateOn and not statsOn then")
				if hdrB == 1 and arity == 0 then
					add("\t\t\t\tif hasOnLeave then")
					add("\t\t\t\t\tsendFn = function(player)")
					add('\t\t\t\t\t\tif closed then error("Ion: network is destroyed", 2) end')
					add(`\t\t\t\t\t\tif player ~= {pLast} then if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end; if {bpVar} > 0 then {flBFn}(true) end; {swPeer}(player) elseif {bpVar} > 0 then {flBFn}(true) end`)
					add(`\t\t\t\t\t\tlocal np = {ppVar} + 1; if np <= {plVar} then buffer.writeu8({pbVar}, {ppVar}, {id}); {ppVar} = np; if not {hasPrivVar} then {hasPrivVar} = true end; if not dirty then dirty = true; if wake then wake() end end; return end`)
					add(`\t\t\t\t\t\t_pFixedSlow({lossyLit}, {id}, 1, nil, nil)`)
					add("\t\t\t\t\tend")
					add("\t\t\t\telse")
					add("\t\t\t\t\tsendFn = function(player)")
					add('\t\t\t\t\t\tif closed then error("Ion: network is destroyed", 2) end')
					add(`\t\t\t\t\t\tif activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end`)
					add(`\t\t\t\t\t\tif {bpVar} > 0 then {flBFn}(true) end; if player ~= {pLast} then {swPeer}(player) end`)
					add(`\t\t\t\t\t\tlocal np = {ppVar} + 1; if np <= {plVar} then buffer.writeu8({pbVar}, {ppVar}, {id}); {ppVar} = np; if not {hasPrivVar} then {hasPrivVar} = true end; if not dirty then dirty = true; if wake then wake() end end; return end`)
					add(`\t\t\t\t\t\t_pFixedSlow({lossyLit}, {id}, 1, nil, nil)`)
					add("\t\t\t\t\tend")
					add("\t\t\t\tend")
					add("\t\t\t\tbcastFn = function()")
					add('\t\t\t\t\tif closed then error("Ion: network is destroyed", 2) end')
					add(`\t\t\t\t\tif {hasPrivVar} then {flPrivFn}() end`)
					add(`\t\t\t\t\tlocal np = {bpVar} + 1; if np <= {blVar} then buffer.writeu8({bbVar}, {bpVar}, {id}); {bpVar} = np; if not dirty then dirty = true; if wake then wake() end end; return end`)
					add(`\t\t\t\t\t_bFixedSlow({lossyLit}, {id}, 1, nil, nil)`)
					add("\t\t\t\tend")
				elseif hdrB == 1 and arity == 1 and fsz1 ~= nil and 1 + fsz1 <= limit then
					local total = 1 + fsz1
					local inlineF = helpers.canInlineFixed(c1)
					local inlineS = not inlineF and not compactMode and helpers.canInlineFlatFixedStruct(c1)
					add(`\t\t\t\tlocal _wAt = {ref1}.writeAt`)
					local function emitPSend(checkPeerAlways: boolean)
						add("\t\t\t\t\tsendFn = function(player, v)")
						add('\t\t\t\t\t\tif closed then error("Ion: network is destroyed", 2) end')
						if checkPeerAlways then
							add("\t\t\t\t\t\tif activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end")
							add(`\t\t\t\t\t\tif {bpVar} > 0 then {flBFn}(true) end; if player ~= {pLast} then {swPeer}(player) end`)
						else
							add(`\t\t\t\t\t\tif player ~= {pLast} then if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end; if {bpVar} > 0 then {flBFn}(true) end; {swPeer}(player) elseif {bpVar} > 0 then {flBFn}(true) end`)
						end
						add(`\t\t\t\t\t\tlocal np = {ppVar} + {total}`)
						add(`\t\t\t\t\t\tif np <= {plVar} then`)
						add(`\t\t\t\t\t\t\tbuffer.writeu8({pbVar}, {ppVar}, {id})`)
						if inlineF then
							helpers.emitFixedWrite(lines, "\t\t\t\t\t\t\t", c1, pbVar, `{ppVar} + 1`, "v", false)
						elseif inlineS then
							helpers.emitFlatFixedStructWrite(lines, "\t\t\t\t\t\t\t", c1, pbVar, `{ppVar} + 1`, "v", false)
						else
							add(`\t\t\t\t\t\t\t_wAt({pbVar}, {ppVar} + 1, v)`)
						end
						add(`\t\t\t\t\t\t\t{ppVar} = np; if not {hasPrivVar} then {hasPrivVar} = true end; if not dirty then dirty = true; if wake then wake() end end; return`)
						add("\t\t\t\t\t\tend")
						add(`\t\t\t\t\t\t_pFixedSlow({lossyLit}, {id}, {total}, _wAt, v)`)
						add("\t\t\t\t\tend")
					end
					add("\t\t\t\tif hasOnLeave then")
					emitPSend(false)
					add("\t\t\t\telse")
					emitPSend(true)
					add("\t\t\t\tend")
					add("\t\t\t\tbcastFn = function(v)")
					add('\t\t\t\t\tif closed then error("Ion: network is destroyed", 2) end')
					add(`\t\t\t\t\tif {hasPrivVar} then {flPrivFn}() end`)
					add(`\t\t\t\t\tlocal np = {bpVar} + {total}`)
					add(`\t\t\t\t\tif np <= {blVar} then`)
					add(`\t\t\t\t\t\tbuffer.writeu8({bbVar}, {bpVar}, {id})`)
					if inlineF then
						helpers.emitFixedWrite(lines, "\t\t\t\t\t\t", c1, bbVar, `{bpVar} + 1`, "v", false)
					elseif inlineS then
						helpers.emitFlatFixedStructWrite(lines, "\t\t\t\t\t\t", c1, bbVar, `{bpVar} + 1`, "v", false)
					else
						add(`\t\t\t\t\t\t_wAt({bbVar}, {bpVar} + 1, v)`)
					end
					add(`\t\t\t\t\t\t{bpVar} = np; if not dirty then dirty = true; if wake then wake() end end; return`)
					add("\t\t\t\t\tend")
					add(`\t\t\t\t\t_bFixedSlow({lossyLit}, {id}, {total}, _wAt, v)`)
					add("\t\t\t\tend")
				elseif hdrB == 1 and arity == 1 then
					local pVarFn = if lossy then "_pVarFastU" else "_pVarFastR"
					local bVarFn = if lossy then "_bVarFastU" else "_bVarFastR"
					add(`\t\t\t\tlocal _wFn = {ref1}.write`)
					add(`\t\t\t\tsendFn = function(player, v) {pVarFn}({id}, _wFn, player, v) end`)
					add(`\t\t\t\tbcastFn = function(v) {bVarFn}({id}, _wFn, v) end`)
				else
					add(`\t\t\t\tsendFn = function(player, a1, a2, a3, a4, a5, a6, a7, a8) _pGeneralSend({lossyLit}, {id}, {hdrB}, false, _wm, player, a1, a2, a3, a4, a5, a6, a7, a8) end`)
					add(`\t\t\t\tbcastFn = function(a1, a2, a3, a4, a5, a6, a7, a8) _bGeneralSend({lossyLit}, {id}, {hdrB}, false, _wm, a1, a2, a3, a4, a5, a6, a7, a8) end`)
				end
				add("\t\t\telse")
				add(`\t\t\t\tsendFn = function(player, a1, a2, a3, a4, a5, a6, a7, a8) _pGeneralSend({lossyLit}, {id}, {hdrB}, isImm, _wm, player, a1, a2, a3, a4, a5, a6, a7, a8) end`)
				add(`\t\t\t\tbcastFn = function(a1, a2, a3, a4, a5, a6, a7, a8) _bGeneralSend({lossyLit}, {id}, {hdrB}, isImm, _wm, a1, a2, a3, a4, a5, a6, a7, a8) end`)
				add("\t\t\tend")
				add("\t\t\treturn table.freeze({")
				add("\t\t\t\tsend = sendFn, broadcast = bcastFn,")
				add(`\t\t\t\tsendList = function(players, a1, a2, a3, a4, a5, a6, a7, a8) _sendListShared({lossyLit}, {id}, {hdrB}, isImm, _wm, players, a1, a2, a3, a4, a5, a6, a7, a8) end,`)
				add(`\t\t\t\tsendExcept = function(excluded, a1, a2, a3, a4, a5, a6, a7, a8) _sendExceptShared({lossyLit}, {id}, {hdrB}, isImm, _wm, excluded, a1, a2, a3, a4, a5, a6, a7, a8) end,`)
				if arity == 1 then
					local fszLit = if fsz1 ~= nil then tostring(fsz1) else "nil"
					local pkLit = tostring(primKindFor(c1))
					add(`\t\t\t\tsendMany = function(player, items) if not isServer then error("Ion: " .. {chLit} .. " can only be sent from server", 3) end; if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end; _sendManyShared(2, {lossyLit}, {id}, {hdrB}, isImm, {fszLit}, {pkLit}, if validateOn then {ref1}.writeCheckedAt else {ref1}.writeAt, if validateOn then {ref1}.writeChecked else {ref1}.write, player, items) end,`)
					add(`\t\t\t\tbroadcastMany = function(items) if not isServer then error("Ion: " .. {chLit} .. " can only be broadcast from server", 3) end; _sendManyShared(3, {lossyLit}, {id}, {hdrB}, isImm, {fszLit}, {pkLit}, if validateOn then {ref1}.writeCheckedAt else {ref1}.writeAt, if validateOn then {ref1}.writeChecked else {ref1}.write, nil, items) end,`)
				else
					add('\t\t\t\tsendMany = function() error("Ion: sendMany requires single-codec channel", 3) end,')
					add('\t\t\t\tbroadcastMany = function() error("Ion: broadcastMany requires single-codec channel", 3) end,')
				end
				add(`\t\t\t\ton = makeReg({id}, {chLit}, false, {arity}, true), onAsync = makeReg({id}, {chLit}, false, {arity}, false), onBatch = makeBatchReg({id}, {chLit}, false), onView = makeViewReg({id}, {chLit}),`)
				add("\t\t\t})")
			end
		else
			-- RPC channel
			local reqC = ch.reqCodec :: any
			local reqRef = refVars[reqC.signature]
			local reqFsz = reqC.fixedSize
			local reqInline = helpers.canInlineFixed(reqC)
			add("\t\t\treturn table.freeze({")
			add("\t\t\t\tcall = function(req, callTimeout)")
			add(`\t\t\t\t\tif closed then error("Ion: network is destroyed", 3) end; if isServer then error("Ion: RPC " .. {chLit} .. " can only be called from client", 3) end`)
			add('\t\t\t\t\tlocal qid = nextQid; nextQid = (qid + 1) % 65536; if pendThread[qid] ~= nil then error("Ion: RPC queue exhausted", 3) end')
			if reqFsz ~= nil and hdrB + 2 + reqFsz <= 65536 then
				local reqLen = hdrB + 2 + reqFsz
				add("\t\t\t\t\tlocal out, reqLen")
				add("\t\t\t\t\tif not validateOn then")
				add(`\t\t\t\t\t\treqLen = {reqLen}; out = buffer.create({reqLen})`)
				emitIdWrite(lines, "\t\t\t\t\t\t", "out", "0", id, hdrB)
				add(`\t\t\t\t\t\tbuffer.writeu16(out, {hdrB}, qid)`)
				if reqInline then
					helpers.emitFixedWrite(lines, "\t\t\t\t\t\t", reqC, "out", tostring(hdrB + 2), "req", false)
				else
					add(`\t\t\t\t\t\t{reqRef}.writeAt(out, {hdrB + 2}, req)`)
				end
				add("\t\t\t\t\telse")
				add(`\t\t\t\t\t\t_aImmW.pos = 0; local hb = ensure(_aImmW, {hdrB + 2})`)
				emitIdWrite(lines, "\t\t\t\t\t\t", "hb", "0", id, hdrB)
				add(`\t\t\t\t\t\tbuffer.writeu16(hb, {hdrB}, qid); _aImmW.pos = {hdrB + 2}`)
				add(`\t\t\t\t\t\tlocal ok, err = pcall({reqRef}.writeChecked, _aImmW, req)`)
				add('\t\t\t\t\t\tif not ok then _aImmW.pos = 0; if _aImmW.cap > 16384 then _aImmW.buf = buffer.create(512); _aImmW.cap = 512 end; error(err, 3) end; if _aImmW.pos > 65536 then _aImmW.pos = 0; if _aImmW.cap > 16384 then _aImmW.buf = buffer.create(512); _aImmW.cap = 512 end; error("Ion: RPC request exceeds 65536B", 3) end')
				add("\t\t\t\t\t\treqLen = _aImmW.pos; out = buffer.create(reqLen); buffer.copy(out, 0, _aImmW.buf, 0, reqLen); if _aImmW.cap > 16384 then _aImmW.buf = buffer.create(512); _aImmW.cap = 512 end")
				add("\t\t\t\t\tend")
			else
				add(`\t\t\t\t\t_aImmW.pos = 0; local hb = ensure(_aImmW, {hdrB + 2})`)
				emitIdWrite(lines, "\t\t\t\t\t", "hb", "0", id, hdrB)
				add(`\t\t\t\t\tbuffer.writeu16(hb, {hdrB}, qid); _aImmW.pos = {hdrB + 2}`)
				add(`\t\t\t\t\tlocal ok, err = pcall(if validateOn then {reqRef}.writeChecked else {reqRef}.write, _aImmW, req)`)
				add('\t\t\t\t\tif not ok then _aImmW.pos = 0; if _aImmW.cap > 16384 then _aImmW.buf = buffer.create(512); _aImmW.cap = 512 end; error(err, 3) end; if _aImmW.pos > 65536 then _aImmW.pos = 0; if _aImmW.cap > 16384 then _aImmW.buf = buffer.create(512); _aImmW.cap = 512 end; error("Ion: RPC request exceeds 65536B", 3) end')
				add("\t\t\t\t\tlocal reqLen = _aImmW.pos; local out = buffer.create(reqLen); buffer.copy(out, 0, _aImmW.buf, 0, reqLen); if _aImmW.cap > 16384 then _aImmW.buf = buffer.create(512); _aImmW.cap = 512 end")
			end
			add("\t\t\t\t\tlocal co = coroutine.running(); local t = callTimeout or 10")
			add('\t\t\t\t\tif t > 0 and task and task.delay then pendTimer[qid] = task.delay(t, function() local pc = pendThread[qid]; if pc ~= nil then pendThread[qid] = nil; pendChan[qid] = nil; pendTimer[qid] = nil; _resumeThread(pc, false, "Ion: RPC timed out") end end) end')
			add(`\t\t\t\t\tpendThread[qid] = co; pendChan[qid] = {id}; if statsOn then sentCnt[{id}] += 1; sentByt[{id}] += reqLen - {hdrB} end`)
			add("\t\t\t\t\tsendRaw(nil, out, false); local replyOk, replyVal = coroutine.yield(); if not replyOk then error(replyVal, 2) end; return replyVal")
			add("\t\t\t\tend,")
			add(`\t\t\t\thandle = function(fn) if closed then error("Ion: network is destroyed", 3) end; if not isServer then error("Ion: RPC " .. {chLit} .. " can only be handled on server", 3) end; rpcHandlers[{id}] = fn; local tok = \{}; rpcHandleTok[{id}] = tok; local active = true; return table.freeze(\{ Disconnect = function() if not active then return end; active = false; if rpcHandleTok[{id}] == tok then rpcHandlers[{id}] = nil; rpcHandleTok[{id}] = nil end end \}) end,`)
			add("\t\t\t})")
		end
	end
	if not firstBranch then
		add("\t\tend")
	end
	add("\t\treturn nil")
	add("\tend")

	add("\tcontroller.flush = flushAll")
	add([[
	controller.sendRaw = function(player, raw, unreliable, parallel)
		if closed then error("Ion: network is destroyed", 3) end
		local lossy = unreliable == true
		if parallel == true then
			if type(raw) ~= "buffer" then error("Ion: expected buffer for raw send", 3) end
			local n = buffer.len(raw); if n == 0 then return end
			local lim = if lossy then 900 else 65536
			if n > lim then error("Ion: raw frame exceeds limit", 3) end
			local sendPar = bridge.sendParallel or sendRaw
			if isServer then
				if player ~= nil then
					if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
				end
				sendPar(player, raw, lossy)
			else
				sendPar(nil, raw, lossy)
			end
			return
		end
		if isServer then
			if player == nil then _appendRawB(lossy, raw); return end
			if activePeers ~= nil then if not activePeers[player] then return end elseif not isPlayerFn(player) then return end
			_appendRawP(lossy, player, raw)
		else
			_appendRawC(lossy, raw)
		end
	end
	controller.broadcastRaw = function(raw, unreliable, parallel)
		if closed then error("Ion: network is destroyed", 3) end
		if not isServer then error("Ion: broadcastRaw can only be called from server", 3) end
		local lossy = unreliable == true
		if parallel == true then
			if type(raw) ~= "buffer" then error("Ion: expected buffer for raw send", 3) end
			local n = buffer.len(raw); if n == 0 then return end
			local lim = if lossy then 900 else 65536
			if n > lim then error("Ion: raw frame exceeds limit", 3) end
			local sendPar = bridge.sendParallel or sendRaw
			sendPar(nil, raw, lossy)
			return
		end
		_appendRawB(lossy, raw)
	end
	controller.stats = function()
		local out = {}
		for id, chName in _CH_NAMES do
			if sentCnt ~= nil then
				out[chName] = { sent = sentCnt[id], received = recvCnt[id], sentBytes = sentByt[id], receivedBytes = recvByt[id] }
			else
				out[chName] = { sent = 0, received = 0, sentBytes = 0, receivedBytes = 0 }
			end
		end
		return out
	end
	controller.destroy = function()
		if closed then return end
		closed = true
]])
	if hasRpc then
		add([[
		local snapCo, snapTm = nil, nil
		if next(pendThread) ~= nil then
			snapCo = table.clone(pendThread)
			snapTm = table.clone(pendTimer)
		end
		table.clear(pendThread); table.clear(pendChan); table.clear(pendTimer); table.clear(rpcHandlers); table.clear(rpcHandleTok); table.clear(rpcInFlight)
]])
	end
	add([[
		table.clear(cbs); table.clear(cbs0); table.clear(delivers); table.clear(syncLists); table.clear(asyncLists); table.clear(batchLists); table.clear(viewLists); table.clear(syncToks); table.clear(asyncToks); table.clear(batchToks); table.clear(viewToks)
		if peerR ~= nil then table.clear(peerR) end
		if peerU ~= nil then table.clear(peerU) end
		if dirtyPeersR ~= nil then table.clear(dirtyPeersR); dirtyRCount = 0 end
		if dirtyPeersU ~= nil then table.clear(dirtyPeersU); dirtyUCount = 0 end
		pRLast, pRRec, pRBuf, pRPos, pRCap, pRLim = nil, nil, nil, 0, 0, 0
		pULast, pURec, pUBuf, pUPos, pUCap, pULim = nil, nil, nil, 0, 0, 0
		cRBuf, cRPos, cRCap, cRLim = nil, 0, 0, 0
		cUBuf, cUPos, cUCap, cULim = nil, 0, 0, 0
		bRBuf, bRPos, bRCap, bRLim = nil, 0, 0, 0
		bUBuf, bUPos, bUCap, bULim = nil, 0, 0, 0
		_aW.buf = nil; _aW.cap = 0; _aDirectW.buf = nil; _aDirectW.cap = 0
		hasPrivateR, hasPrivateU, dirty = false, false, false; bridge.close()
]])
	if hasRpc then
		add([[
		if snapCo ~= nil then
			for qid, co in snapCo do
				local tm = snapTm[qid]
				if tm ~= nil and task and task.cancel then pcall(task.cancel, tm) end
				pcall(_resumeThread, co, false, "Ion: network destroyed")
			end
		end
]])
	end
	add([[
	end
	return setmetatable(controller, {
		__index = function(self, k)
			local ch = _buildCh(k)
			if ch ~= nil then rawset(self, k, ch) end
			return ch
		end,
		__newindex = function() error("attempt to modify a readonly table", 2) end,
		__iter = function(self)
			for _, chName in _CH_NAMES do
				if rawget(self, chName) == nil then
					local ch = _buildCh(chName)
					if ch ~= nil then rawset(self, chName, ch) end
				end
			end
			return next, self
		end,
	})
end
]])

	local _ = hasRpc
	return table.concat(lines, "\n")
end

return emitNetworkCreate
