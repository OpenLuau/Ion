--!strict
--!optimize 2
--!native

-- Ion v2 Lean Network Protocol Runtime.
-- Defaults:
--   * Batched per Heartbeat into recycled growing peer cursors (+ net.flush() & opt-in immediate).
--   * Dot-call API (ch.send, ch.broadcast, ch.on, ch.onAsync, net.flush, net.stats, net.destroy).
--   * Sync-by-default listeners (ch.on) + pooled-coroutine async listeners (ch.onAsync).
--   * Trust-by-default typed outbound writes (+ opt-in { validate = true } for runtime send checks).
--   * Server inbound ALWAYS runs strict atomic decodeSafe (entire frame validated before delivery, 0 leaks).
--   * Client inbound decodes & dispatches trusted server frames in a single bounds-safe pass.
--   * Opt-in per-message telemetry ({ stats = true }); zero counter overhead by default.

local Codecs = require("./Codecs")
local Cursor = require("./Cursor")
local Dispatch = require("./Dispatch")
local Plan = require("./Plan")
local Safety = require("./Safety")
local Transport = require("./Transport")

type Writer = Cursor.Writer
type AnyCodec = Codecs.AnyCodec
type Bridge = Transport.Bridge

local UNRELIABLE_LIMIT = 900
local RELIABLE_LIMIT = 65536
local BATCH_FLUSH_TARGET = 64512
local BATCH_OPCODE = 254
local MAX_INFLIGHT_RPC_PER_PLAYER = 64
local HANDSHAKE_PREFIX = "ion/v2.1|"
local RPC_ERR_STR = Codecs.str(1024)

local PRIM_OPS = Codecs.PRIM_OPS
local packF16, unpackF16 = Cursor.packF16, Cursor.unpackF16
local makeVec3 = Cursor.makeVec3
local NATIVE_VEC3 = Cursor.NATIVE_VEC3
local HAS_VEC3_OPS = Cursor.HAS_VEC3_OPS
local bufferExt: any = buffer

export type CompiledBinding = {
	write: (w: Writer, v: any) -> (),
	writeChecked: (w: Writer, v: any) -> (),
	read: (b: buffer, pos: number) -> (any, number),
	readSafe: (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number),
	writeAt: ((b: buffer, pos: number, v: any) -> ())?,
	writeCheckedAt: ((b: buffer, pos: number, v: any) -> ())?,
	readAt: ((b: buffer, pos: number) -> any)?,
	readSafeAt: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> any)?,
	readCols: ((b: buffer, pos: number) -> (any, number))?,
	readColsSafe: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number))?,
	readEach: ((b: buffer, pos: number, fn: (number, any) -> (), ctx: Safety.SafeCtx?) -> (number, number))?,
}

export type CompiledBindings = { [string]: any }

export type ChannelSettings = {
	read unreliable: boolean?,
	read immediate: boolean?,
	read id: number?,
	read parallel: boolean?,
}

export type NetOptions = {
	read compiled: CompiledBindings?,
	read immediate: boolean?,
	read validate: boolean?,
	read stats: boolean?,
	read timeout: number?,
	read parallel: any?,
}

export type EventStats = {
	sent: number,
	received: number,
	sentBytes: number,
	receivedBytes: number,
}

type ChannelEntry = {
	id: number,
	headerBytes: number,
	name: string,
	kind: "event" | "rpc",
	isEvent: boolean,
	direction: "toServer" | "toClient" | "rpc",
	unreliable: boolean,
	immediate: boolean,
	arity: number,
	codecs: { AnyCodec },
	writeFns: { (w: Writer, v: any) -> () }?,
	readFns: { (b: buffer, pos: number) -> (any, number) }?,
	readSafeFns: { (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number) }?,
	write1: ((w: Writer, v: any) -> ())?,
	read1: ((b: buffer, pos: number) -> (any, number))?,
	readSafe1: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number))?,
	fixedSize1: number?,
	primOp: number,
	writeAt1: ((b: buffer, pos: number, v: any) -> ())?,
	readAt1: ((b: buffer, pos: number) -> any)?,
	readSafeAt1: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> any)?,
	readEach1: ((b: buffer, pos: number, fn: (number, any) -> (), ctx: Safety.SafeCtx?) -> (number, number))?,
	sync1: ((...any) -> ())?,
	deliver: ((...any) -> ())?,
	batchList: { (...any) -> () }?,
	viewList: { (number, any) -> () }?,
	parallel: boolean,
	-- RPC fields
	reqCodec: AnyCodec?,
	resCodec: AnyCodec?,
	reqWrite: ((w: Writer, v: any) -> ())?,
	resWrite: ((w: Writer, v: any) -> ())?,
	reqReadSafe: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number))?,
	resRead: ((b: buffer, pos: number) -> (any, number))?,
	resReadSafe: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number))?,
	rpcHandler: ((any, any) -> any)?,
	rpcToken: any?,
	syncList: { (...any) -> () }?,
	asyncList: { (...any) -> () }?,
	sent: number,
	received: number,
	sentBytes: number,
	receivedBytes: number,
}

type PendingRpc = {
	thread: thread,
	timer: thread?,
	channelId: number,
}

type NetState = {
	name: string,
	closed: boolean,
	isServer: boolean,
	validate: boolean,
	statsOn: boolean,
	immediateDefault: boolean,
	bridge: Bridge,
	dispatch: (callback: (...any) -> (), ...any) -> (),
	entriesById: { [number]: ChannelEntry },
	entriesByName: { [string]: ChannelEntry },
	inboundR: { [number]: ChannelEntry },
	inboundU: { [number]: ChannelEntry },
	serverNoThrow: boolean,
	dirty: boolean,
	hasPrivateR: boolean,
	hasPrivateU: boolean,
	peerGen: number,
	cbGen: number,
	clientR: Writer?,
	clientU: Writer?,
	bcastR: Writer?,
	bcastU: Writer?,
	peerR: { [any]: Writer }?,
	peerU: { [any]: Writer }?,
	nextQid: number,
	pendingRpc: { [number]: PendingRpc }?,
	inflightRpc: { [any]: number }?,
	clearCaches: { () -> () }?,
}

local EMPTY_INBOUND: { [number]: ChannelEntry } = table.freeze({}) :: any
local SHARED_IMM_CURSOR: Writer = Cursor.new(512)

local function getClientCursor(state: NetState, unreliable: boolean): Writer
	if unreliable then
		local w = state.clientU
		if w == nil then
			local nw = Cursor.new(512, UNRELIABLE_LIMIT - 1)
			state.clientU = nw
			return nw
		end
		return w
	end
	local w = state.clientR
	if w == nil then
		local nw = Cursor.new(512, BATCH_FLUSH_TARGET - 1)
		state.clientR = nw
		return nw
	end
	return w
end

-- plexer-ignore[ast_clone]: inline specialization avoids extra call+branch on hot broadcast send
local function getBcastCursor(state: NetState, unreliable: boolean): Writer
	if unreliable then
		local w = state.bcastU
		if w == nil then
			local nw = Cursor.new(512, UNRELIABLE_LIMIT - 1)
			state.bcastU = nw
			return nw
		end
		return w
	end
	local w = state.bcastR
	if w == nil then
		local nw = Cursor.new(512, BATCH_FLUSH_TARGET - 1)
		state.bcastR = nw
		return nw
	end
	return w
end

local function getPeerMap(state: NetState, unreliable: boolean): { [any]: Writer }
	if unreliable then
		local m = state.peerU
		if m == nil then
			local nm: { [any]: Writer } = {}
			state.peerU = nm
			return nm
		end
		return m
	else
		local m = state.peerR
		if m == nil then
			local nm: { [any]: Writer } = {}
			state.peerR = nm
			return nm
		end
		return m
	end
end

export type PlannedChannel = {
	id: number,
	headerBytes: number,
	name: string,
	kind: "event" | "rpc",
	direction: "toServer" | "toClient" | "rpc",
	unreliable: boolean,
	immediate: boolean?,
	parallel: boolean,
	codecs: { AnyCodec },
	reqCodec: AnyCodec?,
	resCodec: AnyCodec?,
}

export type SchemaPlan = {
	names: { string },
	channels: { PlannedChannel },
	signature: string,
}

local function writeEventId(w: Writer, id: number, headerBytes: number)
	if headerBytes == 1 then
		local p = w.pos
		local b = if p + 1 <= w.cap then w.buf else Cursor.ensure(w, 1)
		buffer.writeu8(b, p, id)
		w.pos = p + 1
	else
		local p = w.pos
		local b = if p + 3 <= w.cap then w.buf else Cursor.ensure(w, 3)
		buffer.writeu8(b, p, 255)
		buffer.writeu16(b, p + 1, id)
		w.pos = p + 3
	end
end

local function writePrimAt(op: number, b: buffer, p: number, v: any)
	if op == 1 then
		buffer.writeu8(b, p, v)
	elseif op == 2 then
		buffer.writeu16(b, p, v)
	elseif op == 3 then
		buffer.writeu32(b, p, v)
	elseif op == 4 then
		buffer.writei8(b, p, v)
	elseif op == 5 then
		buffer.writei16(b, p, v)
	elseif op == 6 then
		buffer.writei32(b, p, v)
	elseif op == 7 then
		buffer.writef32(b, p, v)
	elseif op == 8 then
		buffer.writef64(b, p, v)
	elseif op == 9 then
		buffer.writeu16(b, p, packF16(v))
	elseif op == 10 then
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			bufferExt.writevectorf32x3(b, p, v)
		else
			buffer.writef32(b, p, v.X)
			buffer.writef32(b, p + 4, v.Y)
			buffer.writef32(b, p + 8, v.Z)
		end
	elseif op == 11 then
		buffer.writeu8(b, p, if v then 1 else 0)
	end
end

local function readPrimAt(op: number, b: buffer, p: number): any
	if op == 1 then
		return buffer.readu8(b, p)
	elseif op == 2 then
		return buffer.readu16(b, p)
	elseif op == 3 then
		return buffer.readu32(b, p)
	elseif op == 4 then
		return buffer.readi8(b, p)
	elseif op == 5 then
		return buffer.readi16(b, p)
	elseif op == 6 then
		return buffer.readi32(b, p)
	elseif op == 7 then
		return buffer.readf32(b, p)
	elseif op == 8 then
		return buffer.readf64(b, p)
	elseif op == 9 then
		return unpackF16(buffer.readu16(b, p))
	elseif op == 10 then
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			return bufferExt.readvectorf32x3(b, p) :: any
		elseif NATIVE_VEC3 then
			return vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
		end
		return makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
	else
		return buffer.readu8(b, p) == 1
	end
end

local function writePrimBatch(op: number, b: buffer, p: number, items: { any }, idx: number, count: number): number
	local last = idx + count - 1
	if op == 1 then
		for i = idx, last do
			buffer.writeu8(b, p, items[i])
			p += 1
		end
	elseif op == 2 then
		for i = idx, last do
			buffer.writeu16(b, p, items[i])
			p += 2
		end
	elseif op == 3 then
		for i = idx, last do
			buffer.writeu32(b, p, items[i])
			p += 4
		end
	elseif op == 4 then
		for i = idx, last do
			buffer.writei8(b, p, items[i])
			p += 1
		end
	elseif op == 5 then
		for i = idx, last do
			buffer.writei16(b, p, items[i])
			p += 2
		end
	elseif op == 6 then
		for i = idx, last do
			buffer.writei32(b, p, items[i])
			p += 4
		end
	elseif op == 7 then
		for i = idx, last do
			buffer.writef32(b, p, items[i])
			p += 4
		end
	elseif op == 8 then
		for i = idx, last do
			buffer.writef64(b, p, items[i])
			p += 8
		end
	elseif op == 9 then
		for i = idx, last do
			buffer.writeu16(b, p, packF16(items[i]))
			p += 2
		end
	elseif op == 10 then
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			for i = idx, last do
				bufferExt.writevectorf32x3(b, p, items[i])
				p += 12
			end
		else
			for i = idx, last do
				local v = items[i]
				buffer.writef32(b, p, v.X)
				buffer.writef32(b, p + 4, v.Y)
				buffer.writef32(b, p + 8, v.Z)
				p += 12
			end
		end
	else
		for i = idx, last do
			buffer.writeu8(b, p, if items[i] then 1 else 0)
			p += 1
		end
	end
	return p
end

local function readPrimBatch(op: number, b: buffer, p: number, arr: { any }, count: number): number
	if op == 1 then
		for j = 1, count do
			arr[j] = buffer.readu8(b, p)
			p += 1
		end
	elseif op == 2 then
		for j = 1, count do
			arr[j] = buffer.readu16(b, p)
			p += 2
		end
	elseif op == 3 then
		for j = 1, count do
			arr[j] = buffer.readu32(b, p)
			p += 4
		end
	elseif op == 4 then
		for j = 1, count do
			arr[j] = buffer.readi8(b, p)
			p += 1
		end
	elseif op == 5 then
		for j = 1, count do
			arr[j] = buffer.readi16(b, p)
			p += 2
		end
	elseif op == 6 then
		for j = 1, count do
			arr[j] = buffer.readi32(b, p)
			p += 4
		end
	elseif op == 7 then
		for j = 1, count do
			arr[j] = buffer.readf32(b, p)
			p += 4
		end
	elseif op == 8 then
		for j = 1, count do
			arr[j] = buffer.readf64(b, p)
			p += 8
		end
	elseif op == 9 then
		for j = 1, count do
			arr[j] = unpackF16(buffer.readu16(b, p))
			p += 2
		end
	elseif op == 10 then
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			for j = 1, count do
				arr[j] = bufferExt.readvectorf32x3(b, p) :: any
				p += 12
			end
		elseif NATIVE_VEC3 then
			for j = 1, count do
				arr[j] = vector.create(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)) :: any
				p += 12
			end
		else
			for j = 1, count do
				arr[j] = makeVec3(buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8))
				p += 12
			end
		end
	else
		for j = 1, count do
			arr[j] = buffer.readu8(b, p) == 1
			p += 1
		end
	end
	return p
end

local function readPrimSafeVal(op: number, b: buffer, p: number): (boolean, any)
	if op == 1 then
		return true, buffer.readu8(b, p)
	elseif op == 2 then
		return true, buffer.readu16(b, p)
	elseif op == 3 then
		return true, buffer.readu32(b, p)
	elseif op == 4 then
		return true, buffer.readi8(b, p)
	elseif op == 5 then
		return true, buffer.readi16(b, p)
	elseif op == 6 then
		return true, buffer.readi32(b, p)
	elseif op == 7 then
		local n = buffer.readf32(b, p)
		if n - n ~= 0 then
			return false, nil
		end
		return true, n
	elseif op == 8 then
		local n = buffer.readf64(b, p)
		if n - n ~= 0 then
			return false, nil
		end
		return true, n
	elseif op == 9 then
		local bits = buffer.readu16(b, p)
		if bit32.extract(bits, 10, 5) == 31 then
			return false, nil
		end
		return true, Cursor.unpackF16(bits)
	elseif op == 10 then
		if HAS_VEC3_OPS and NATIVE_VEC3 then
			local v = bufferExt.readvectorf32x3(b, p)
			if (v.x - v.x) + (v.y - v.y) + (v.z - v.z) ~= 0 then
				return false, nil
			end
			return true, v :: any
		end
		local x, y, z = buffer.readf32(b, p), buffer.readf32(b, p + 4), buffer.readf32(b, p + 8)
		if (x - x) + (y - y) + (z - z) ~= 0 then
			return false, nil
		end
		if NATIVE_VEC3 then
			return true, vector.create(x, y, z) :: any
		end
		return true, makeVec3(x, y, z)
	else
		local x = buffer.readu8(b, p)
		if x > 1 then
			return false, nil
		end
		return true, x == 1
	end
end

local function reportError(err: any)
	if type(warn) == "function" then
		warn(err)
	end
end

local function resumeThread(co: thread, ...: any)
	if coroutine.status(co) ~= "suspended" then
		return
	end
	if task and task.spawn then
		task.spawn(co, ...)
	else
		local ok, err = coroutine.resume(co, ...)
		if not ok then
			reportError(err)
		end
	end
end

local function flushCursor(state: NetState, peer: any?, w: Writer, unreliable: boolean, keepCap: boolean?)
	local n = w.committed
	if n == 0 then
		return
	end
	w.committed = 0
	w.pos = n
	local out = Cursor.finish(w, keepCap or n > Cursor.MAX_POOLED_CAP)
	state.bridge.send(peer, out, unreliable)
end

local function flushBroadcast(state: NetState, unreliable: boolean)
	local bw = if unreliable then state.bcastU else state.bcastR
	if bw ~= nil and bw.committed > 0 then
		flushCursor(state, nil, bw, unreliable)
	end
end

local function flushPrivate(state: NetState, unreliable: boolean)
	if unreliable then
		if not state.hasPrivateU then
			return
		end
		state.hasPrivateU = false
		local map = state.peerU
		if map ~= nil then
			for peer, w in map do
				if w.committed > 0 then
					flushCursor(state, peer, w, true)
				end
			end
		end
	else
		if not state.hasPrivateR then
			return
		end
		state.hasPrivateR = false
		local map = state.peerR
		if map ~= nil then
			for peer, w in map do
				if w.committed > 0 then
					flushCursor(state, peer, w, false)
				end
			end
		end
	end
end

local function flushAll(state: NetState)
	if not state.dirty or state.closed then
		return
	end
	state.dirty = false
	if not state.isServer then
		if state.clientR ~= nil then
			flushCursor(state, nil, state.clientR, false)
		end
		if state.clientU ~= nil then
			flushCursor(state, nil, state.clientU, true)
		end
		return
	end
	flushBroadcast(state, false)
	flushBroadcast(state, true)
	flushPrivate(state, false)
	flushPrivate(state, true)
end

local function getPeerCursor(state: NetState, peer: any, unreliable: boolean): Writer
	local map = getPeerMap(state, unreliable)
	local w = map[peer]
	if w == nil then
		local fresh = Cursor.new(512, if unreliable then UNRELIABLE_LIMIT - 1 else BATCH_FLUSH_TARGET - 1)
		map[peer] = fresh
		return fresh
	end
	return w
end

local function writeArgsInto(entry: ChannelEntry, w: Writer, a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any): number
	local startPos = w.pos
	writeEventId(w, entry.id, entry.headerBytes)
	local arity = entry.arity
	if arity == 1 then
		(entry.write1 :: (w: Writer, v: any) -> ())(w, a1)
	elseif arity >= 2 then
		local wfs = entry.writeFns :: { (w: Writer, v: any) -> () }
		if arity == 2 then
			wfs[1](w, a1)
			wfs[2](w, a2)
		elseif arity == 3 then
			wfs[1](w, a1)
			wfs[2](w, a2)
			wfs[3](w, a3)
		elseif arity == 4 then
			wfs[1](w, a1)
			wfs[2](w, a2)
			wfs[3](w, a3)
			wfs[4](w, a4)
		else
			local args: { any } = { a1, a2, a3, a4, a5, a6, a7, a8 }
			for i = 1, arity do
				wfs[i](w, args[i])
			end
		end
	end
	return w.pos - startPos
end

local function enqueue(state: NetState, entry: ChannelEntry, targetPeer: any?, w: Writer, a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
	if state.closed then
		error(`Ion: network "{state.name}" is destroyed`, 3)
	end
	local lossy = entry.unreliable
	local limit = if lossy then UNRELIABLE_LIMIT else RELIABLE_LIMIT
	local flushTarget = if lossy then UNRELIABLE_LIMIT else BATCH_FLUSH_TARGET

	if entry.immediate then
		local imm = SHARED_IMM_CURSOR
		imm.pos = 0
		imm.committed = 0
		local total = writeArgsInto(entry, imm, a1, a2, a3, a4, a5, a6, a7, a8)
		if total > limit then
			imm.pos = 0
			error(`Ion: "{entry.name}" message ({total}B) exceeds {limit}B limit`, 3)
		end
		imm.committed = total
		local out = Cursor.finish(imm)
		if state.statsOn then
			local recipients = if targetPeer == nil and state.isServer then #state.bridge.players() else 1
			entry.sent += recipients
			entry.sentBytes += (total - entry.headerBytes) * recipients
		end
		if entry.parallel and state.bridge.sendParallel ~= nil then
			state.bridge.sendParallel(targetPeer, out, lossy)
		else
			state.bridge.send(targetPeer, out, lossy)
		end
		return
	end

	-- Preserve ordering between broadcast and per-peer queues on server
	if state.isServer then
		if targetPeer == nil then
			flushPrivate(state, lossy)
		else
			flushBroadcast(state, lossy)
		end
	end

	local prev = w.committed
	w.pos = prev
	local msgBytes = writeArgsInto(entry, w, a1, a2, a3, a4, a5, a6, a7, a8)
	if msgBytes > limit then
		w.pos = prev
		error(`Ion: "{entry.name}" message ({msgBytes}B) exceeds {limit}B limit`, 3)
	end

	if prev > 0 and prev + msgBytes > flushTarget then
		local msgBuf = buffer.create(msgBytes)
		buffer.copy(msgBuf, 0, w.buf, prev, msgBytes)
		w.pos = prev
		flushCursor(state, targetPeer, w, lossy, true)
		local b = Cursor.ensure(w, msgBytes)
		buffer.copy(b, 0, msgBuf, 0, msgBytes)
		w.pos = msgBytes
		w.committed = msgBytes
	else
		w.committed = prev + msgBytes
	end

	if state.statsOn then
		local recipients = if targetPeer == nil and state.isServer then #state.bridge.players() else 1
		entry.sent += recipients
		entry.sentBytes += (msgBytes - entry.headerBytes) * recipients
	end

	if w.committed >= flushTarget then
		flushCursor(state, targetPeer, w, lossy, true)
	else
		if state.isServer and targetPeer ~= nil then
			if lossy then
				state.hasPrivateU = true
			else
				state.hasPrivateR = true
			end
		end
		if not state.dirty then
			state.dirty = true
			if state.bridge.wake then
				state.bridge.wake()
			end
		end
	end
end

local function enqueueRawFrame(state: NetState, targetPeer: any?, w: Writer, raw: buffer, lossy: boolean)
	if type(raw) ~= "buffer" then
		error(`Ion: expected buffer for raw send, got {typeof(raw)}`, 3)
	end
	local msgBytes = buffer.len(raw)
	if msgBytes == 0 then
		return
	end
	local limit = if lossy then UNRELIABLE_LIMIT else RELIABLE_LIMIT
	if msgBytes > limit then
		error(`Ion: raw frame ({msgBytes}B) exceeds {limit}B limit`, 3)
	end
	if state.immediateDefault then
		state.bridge.send(targetPeer, raw, lossy)
		return
	end
	if state.isServer then
		if targetPeer == nil then
			flushPrivate(state, lossy)
		else
			flushBroadcast(state, lossy)
		end
	end
	local flushTarget = if lossy then UNRELIABLE_LIMIT else BATCH_FLUSH_TARGET
	local prev = w.committed
	if prev > 0 and prev + msgBytes > flushTarget then
		flushCursor(state, targetPeer, w, lossy, true)
		prev = 0
	end
	if prev == 0 and msgBytes >= flushTarget then
		state.bridge.send(targetPeer, raw, lossy)
		return
	end
	w.pos = prev
	local b = Cursor.ensure(w, msgBytes)
	buffer.copy(b, prev, raw, 0, msgBytes)
	w.pos = prev + msgBytes
	w.committed = prev + msgBytes
	if w.committed >= flushTarget then
		flushCursor(state, targetPeer, w, lossy, true)
	else
		if state.isServer and targetPeer ~= nil then
			if lossy then
				state.hasPrivateU = true
			else
				state.hasPrivateR = true
			end
		end
		if not state.dirty then
			state.dirty = true
			if state.bridge.wake then
				state.bridge.wake()
			end
		end
	end
end

-- Homogeneous batch encoder using wire v2.1 opcode 254: [254][id_hdr][varint count][payload_1..payload_count]
local function enqueueMany(state: NetState, entry: ChannelEntry, targetPeer: any?, w: Writer, items: { any })
	if state.closed then
		error(`Ion: network "{state.name}" is destroyed`, 3)
	end
	if type(items) ~= "table" then
		error(`Ion: "{entry.name}" sendMany expects an array table`, 3)
	end
	local n = #items
	if n == 0 then
		return
	end
	local lossy = entry.unreliable
	local limit = if lossy then UNRELIABLE_LIMIT else RELIABLE_LIMIT
	local flushTarget = if lossy then UNRELIABLE_LIMIT else BATCH_FLUSH_TARGET

	if state.isServer then
		if targetPeer == nil then
			flushPrivate(state, lossy)
		else
			flushBroadcast(state, lossy)
		end
	end

	local id = entry.id
	local hdrB = entry.headerBytes
	local fixedSz = entry.fixedSize1
	local statsOn = state.statsOn

	if fixedSz ~= nil then
		local hdrMax = 1 + hdrB + 4
		local maxPerPkt = math.max(1, (flushTarget - hdrMax) // fixedSz)
		local pOp = entry.primOp
		local wAt = entry.writeAt1
		local w1 = entry.write1 :: (w: Writer, v: any) -> ()
		local idx = 1
		while idx <= n do
			local chunkN = n - idx + 1
			if chunkN > maxPerPkt then
				chunkN = maxPerPkt
			end
			local vSz = Cursor.varUintSize(chunkN)
			local totalBytes = 1 + hdrB + vSz + chunkN * fixedSz
			if totalBytes > limit then
				error(`Ion: "{entry.name}" batch ({totalBytes}B) exceeds {limit}B limit`, 3)
			end
			if entry.immediate then
				local imm = SHARED_IMM_CURSOR
				imm.pos = 0
				local b = Cursor.ensure(imm, totalBytes)
				buffer.writeu8(b, 0, BATCH_OPCODE)
				local p = 1
				if hdrB == 1 then
					buffer.writeu8(b, p, id)
					p += 1
				else
					buffer.writeu8(b, p, 255)
					buffer.writeu16(b, p + 1, id)
					p += 3
				end
				p = Cursor.writeVarUint(b, p, chunkN)
				if pOp > 0 and not state.validate then
					p = writePrimBatch(pOp, b, p, items, idx, chunkN)
				elseif wAt ~= nil then
					for j = 0, chunkN - 1 do
						wAt(b, p, items[idx + j])
						p += fixedSz
					end
				else
					imm.pos = p
					for j = 0, chunkN - 1 do
						w1(imm, items[idx + j])
					end
					p = imm.pos
				end
				imm.pos = p
				imm.committed = p
				local out = Cursor.finish(imm, true)
				if entry.parallel and state.bridge.sendParallel ~= nil then
					state.bridge.sendParallel(targetPeer, out, lossy)
				else
					state.bridge.send(targetPeer, out, lossy)
				end
			else
				local prev = w.committed
				if prev > 0 and prev + totalBytes > flushTarget then
					flushCursor(state, targetPeer, w, lossy, true)
					prev = 0
				end
				w.pos = prev
				local b = Cursor.ensure(w, totalBytes)
				buffer.writeu8(b, prev, BATCH_OPCODE)
				local p = prev + 1
				if hdrB == 1 then
					buffer.writeu8(b, p, id)
					p += 1
				else
					buffer.writeu8(b, p, 255)
					buffer.writeu16(b, p + 1, id)
					p += 3
				end
				p = Cursor.writeVarUint(b, p, chunkN)
				if pOp > 0 and not state.validate then
					p = writePrimBatch(pOp, b, p, items, idx, chunkN)
				elseif wAt ~= nil then
					for j = 0, chunkN - 1 do
						wAt(b, p, items[idx + j])
						p += fixedSz
					end
				else
					w.pos = p
					for j = 0, chunkN - 1 do
						w1(w, items[idx + j])
					end
					p = w.pos
				end
				w.pos = p
				w.committed = p
				if w.committed >= flushTarget then
					flushCursor(state, targetPeer, w, lossy, true)
				else
					if state.isServer and targetPeer ~= nil then
						if lossy then
							state.hasPrivateU = true
						else
							state.hasPrivateR = true
						end
					end
					if not state.dirty then
						state.dirty = true
						if state.bridge.wake then
							state.bridge.wake()
						end
					end
				end
			end
			if statsOn then
				local recipients = if targetPeer == nil and state.isServer then #state.bridge.players() else 1
				entry.sent += chunkN * recipients
				entry.sentBytes += (chunkN * fixedSz) * recipients
			end
			idx += chunkN
		end
		return
	end

	-- Variable-width batch: encode into staging cursor and emit [254][id_hdr][varint chunkN][payloads] chunks cleanly within flushTarget.
	local w1 = entry.write1 :: (w: Writer, v: any) -> ()
	local stage = Cursor.new(512)
	local idx = 1
	while idx <= n do
		stage.pos = 0
		local chunkN = 0
		local hdrOverhead = 1 + hdrB + 4
		while idx <= n do
			local before = stage.pos
			w1(stage, items[idx])
			local itemLen = stage.pos - before
			if itemLen + hdrOverhead > limit then
				error(`Ion: "{entry.name}" item ({itemLen}B) exceeds {limit}B limit`, 3)
			end
			if chunkN > 0 and hdrOverhead + stage.pos > flushTarget then
				stage.pos = before
				break
			end
			chunkN += 1
			idx += 1
			if hdrOverhead + stage.pos >= flushTarget then
				break
			end
		end
		local payloadBytes = stage.pos
		local vSz = Cursor.varUintSize(chunkN)
		local totalBytes = 1 + hdrB + vSz + payloadBytes
		if entry.immediate then
			local out = buffer.create(totalBytes)
			buffer.writeu8(out, 0, BATCH_OPCODE)
			local p = 1
			if hdrB == 1 then
				buffer.writeu8(out, p, id)
				p += 1
			else
				buffer.writeu8(out, p, 255)
				buffer.writeu16(out, p + 1, id)
				p += 3
			end
			p = Cursor.writeVarUint(out, p, chunkN)
			buffer.copy(out, p, stage.buf, 0, payloadBytes)
			if entry.parallel and state.bridge.sendParallel ~= nil then
				state.bridge.sendParallel(targetPeer, out, lossy)
			else
				state.bridge.send(targetPeer, out, lossy)
			end
		else
			local prev = w.committed
			if prev > 0 and prev + totalBytes > flushTarget then
				flushCursor(state, targetPeer, w, lossy, true)
				prev = 0
			end
			w.pos = prev
			local b = Cursor.ensure(w, totalBytes)
			buffer.writeu8(b, prev, BATCH_OPCODE)
			local p = prev + 1
			if hdrB == 1 then
				buffer.writeu8(b, p, id)
				p += 1
			else
				buffer.writeu8(b, p, 255)
				buffer.writeu16(b, p + 1, id)
				p += 3
			end
			p = Cursor.writeVarUint(b, p, chunkN)
			buffer.copy(b, p, stage.buf, 0, payloadBytes)
			w.pos = p + payloadBytes
			w.committed = w.pos
			if w.committed >= flushTarget then
				flushCursor(state, targetPeer, w, lossy, true)
			else
				if state.isServer and targetPeer ~= nil then
					if lossy then
						state.hasPrivateU = true
					else
						state.hasPrivateR = true
					end
				end
				if not state.dirty then
					state.dirty = true
					if state.bridge.wake then
						state.bridge.wake()
					end
				end
			end
		end
		if statsOn then
			local recipients = if targetPeer == nil and state.isServer then #state.bridge.players() else 1
			entry.sent += chunkN * recipients
			entry.sentBytes += payloadBytes * recipients
		end
	end
end

-- Module-level recycled scratch buffers for server-side atomic decodeSafe
local scratchCtx: Safety.SafeCtx = Safety.newCtx(0, Safety.LIMITS.NET)
local scratchEntries: { ChannelEntry } = {}
local scratchArgs: { any } = {}
local scratchA2: { any } = {}
local scratchA3: { any } = {}
local scratchA4: { any } = {}
local scratchA5: { any } = {}
local scratchA6: { any } = {}
local scratchA7: { any } = {}
local scratchA8: { any } = {}
local scratchQids: { number } = {}
local scratchBytes: { number } = {}
local scratchInUse = false
local scratchLossy: boolean? = nil

-- Pooled RPC reply writer & zero-closure encoder helpers
local rpcReplyPool: Writer = Cursor.new(64)
local rpcReplyInUse = false

local function encodeRpcOk(w: Writer, resWrite: (Writer, any) -> (), reply: any)
	local hb = Cursor.ensure(w, 1)
	buffer.writeu8(hb, w.pos, 0)
	w.pos += 1
	resWrite(w, reply)
	if w.pos > RELIABLE_LIMIT then
		error("Ion: RPC response exceeds 65536B", 0)
	end
end

local function sendRpcReply(state: NetState, entry: ChannelEntry, player: any?, qid: number, errMsg: string?, reply: any)
	if state.closed then
		return
	end
	local activePeers = state.bridge.activePeers
	local isPlayerFn = state.bridge.isPlayer
	local alive = if activePeers ~= nil then activePeers[player] == true else isPlayerFn(player)
	if not alive then
		return
	end
	local borrowedW = not rpcReplyInUse
	local w: Writer
	if borrowedW then
		rpcReplyInUse = true
		w = rpcReplyPool
		w.pos = 0
		w.committed = 0
	else
		w = Cursor.new(64)
	end
	writeEventId(w, entry.id, entry.headerBytes)
	local b = Cursor.ensure(w, 3)
	buffer.writeu16(b, w.pos, qid)
	w.pos += 2
	if errMsg ~= nil then
		buffer.writeu8(b, w.pos, 1)
		w.pos += 1
		RPC_ERR_STR.write(w, string.sub(errMsg, 1, 1024))
	else
		local start = w.pos
		local encOk, encErr = pcall(encodeRpcOk, w, entry.resWrite :: any, reply)
		if not encOk then
			w.pos = start
			local eb = Cursor.ensure(w, 1)
			buffer.writeu8(eb, w.pos, 1)
			w.pos += 1
			RPC_ERR_STR.write(w, string.sub(tostring(encErr), 1, 1024))
		end
	end
	local out = Cursor.finish(w)
	if borrowedW then
		rpcReplyInUse = false
	end
	if state.statsOn then
		entry.sent += 1
		entry.sentBytes += buffer.len(out) - entry.headerBytes
	end
	state.bridge.send(player, out, false)
end

local function runRpcServer(state: NetState, entry: ChannelEntry, player: any?, qid: number, req: any)
	if player ~= nil then
		local inflightMap = state.inflightRpc
		local cur = if inflightMap ~= nil then inflightMap[player] or 0 else 0
		if cur >= MAX_INFLIGHT_RPC_PER_PLAYER then
			sendRpcReply(state, entry, player, qid, "rpc concurrency limit exceeded", nil)
			return
		end
	end
	local handler = entry.rpcHandler
	if handler == nil then
		sendRpcReply(state, entry, player, qid, "unhandled rpc", nil)
		return
	end
	if player ~= nil then
		local inflightMap = state.inflightRpc
		if inflightMap == nil then
			local fresh: { [any]: number } = {}
			state.inflightRpc = fresh
			inflightMap = fresh
		end
		local map = inflightMap :: { [any]: number }
		map[player] = (map[player] or 0) + 1
	end
	local callOk, reply = pcall(handler, player, req)
	if player ~= nil and state.inflightRpc ~= nil then
		local map = state.inflightRpc :: { [any]: number? }
		local cur = map[player]
		if cur ~= nil then
			map[player] = if cur <= 1 then 0 else cur - 1
		end
	end
	if callOk then
		sendRpcReply(state, entry, player, qid, nil, reply)
	else
		sendRpcReply(state, entry, player, qid, tostring(reply), nil)
	end
end

-- Server-side atomic decodeFrameSafe: validates EVERY byte before ANY listener fires (0 leaks).
local function decodeFrameSafe(data: buffer, len: number, ctx: Safety.SafeCtx, inbound: { [number]: ChannelEntry }, dEntries: { ChannelEntry }, dArgs: { any }, dA2: { any }, dA3: { any }, dA4: { any }, dA5: { any }, dA6: { any }, dA7: { any }, dA8: { any }, dQids: { number }, dBytes: { number }, statsOn: boolean): (number, boolean)
	local pos = 0
	local dc = 0
	local usedMulti = false
	while pos < len do
		local b0 = buffer.readu8(data, pos)
		pos += 1
		if b0 == BATCH_OPCODE then
			-- Wire v2.1 homogeneous batch run: [254][id_hdr][varint count][payload_1..payload_count]
			if pos >= len then
				return -1, usedMulti
			end
			local hb = buffer.readu8(data, pos)
			pos += 1
			local bid: number
			if hb == 255 then
				if pos + 2 > len then
					return -1, usedMulti
				end
				bid = buffer.readu16(data, pos)
				if bid < 254 then
					return -1, usedMulti
				end
				pos += 2
			elseif hb == BATCH_OPCODE then
				return -1, usedMulti
			else
				bid = hb
			end
			local entry = inbound[bid]
			if entry == nil or not entry.isEvent or entry.arity ~= 1 then
				return -1, usedMulti
			end
			local count: number
			count, pos = Cursor.readVarUintSafeS(data, pos, len)
			if pos < 0 or count == 0 then
				return -1, usedMulti
			end
			local c1 = entry.codecs[1]
			local minB = math.max(c1.minBits or 8, 8)
			if count > ctx.itemsLeft or count * minB > (len - pos) * 8 then
				return -1, usedMulti
			end
			ctx.itemsLeft -= count
			local payloadStart = pos
			local batchArr = table.create(count)
			local pOp = entry.primOp
			if pOp > 0 then
				local fsz = entry.fixedSize1 :: number
				if pos + count * fsz > len then
					return -1, usedMulti
				end
				if pOp <= 6 then
					pos = readPrimBatch(pOp, data, pos, batchArr, count)
				else
					for j = 1, count do
						local okP, valP = readPrimSafeVal(pOp, data, pos)
						if not okP then
							return -1, usedMulti
						end
						batchArr[j] = valP
						pos += fsz
					end
				end
			elseif entry.readSafeAt1 ~= nil then
				local fsz = entry.fixedSize1 :: number
				if pos + count * fsz > len then
					return -1, usedMulti
				end
				local rSafeAt = entry.readSafeAt1 :: (b: buffer, pos: number, ctx: Safety.SafeCtx) -> any
				for j = 1, count do
					local v = rSafeAt(data, pos, ctx)
					if v == nil then
						return -1, usedMulti
					end
					batchArr[j] = v
					pos += fsz
				end
			else
				local rSafe1 = entry.readSafe1 :: (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number)
				for j = 1, count do
					batchArr[j], pos = rSafe1(data, pos, ctx)
					if pos < 0 then
						return -1, usedMulti
					end
				end
			end
			dc += 1
			dEntries[dc] = entry
			dArgs[dc] = batchArr
			dQids[dc] = -1
			if statsOn then
				dBytes[dc] = pos - payloadStart
			end
			continue
		end
		local id: number
		if b0 == 255 then
			if pos + 2 > len then
				return -1, usedMulti
			end
			id = buffer.readu16(data, pos)
			if id < 254 then
				return -1, usedMulti
			end
			pos += 2
		else
			id = b0
		end
		local entry = inbound[id]
		if entry == nil then
			return -1, usedMulti
		end
		if entry.isEvent then
			if entry.headerBytes == 1 then
				local pOp = entry.primOp
				if pOp > 0 then
					local fixedSz = entry.fixedSize1 :: number
					local itemsRem = ctx.itemsLeft
					if itemsRem > len - pos then
						local startDc = dc
						while true do
							if pos + fixedSz > len then
								return -1, usedMulti
							end
							local okP, valP = readPrimSafeVal(pOp, data, pos)
							if not okP then
								return -1, usedMulti
							end
							dc += 1
							dEntries[dc] = entry
							dArgs[dc] = valP
							dQids[dc] = 0
							if statsOn then
								dBytes[dc] = fixedSz
							end
							pos += fixedSz
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
						ctx.itemsLeft = itemsRem - (dc - startDc)
					else
						while true do
							if itemsRem <= 0 then
								return -1, usedMulti
							end
							itemsRem -= 1
							if pos + fixedSz > len then
								return -1, usedMulti
							end
							local okP, valP = readPrimSafeVal(pOp, data, pos)
							if not okP then
								return -1, usedMulti
							end
							dc += 1
							dEntries[dc] = entry
							dArgs[dc] = valP
							dQids[dc] = 0
							if statsOn then
								dBytes[dc] = fixedSz
							end
							pos += fixedSz
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
						ctx.itemsLeft = itemsRem
					end
				elseif entry.readSafeAt1 ~= nil then
					local fixedSz = entry.fixedSize1 :: number
					local rSafeAt = entry.readSafeAt1 :: (b: buffer, pos: number, ctx: Safety.SafeCtx) -> any
					local itemsRem = ctx.itemsLeft
					if itemsRem > len - pos then
						local startDc = dc
						while true do
							if pos + fixedSz > len then
								return -1, usedMulti
							end
							local val = rSafeAt(data, pos, ctx)
							if val == nil then
								return -1, usedMulti
							end
							pos += fixedSz
							dc += 1
							dEntries[dc] = entry
							dArgs[dc] = val
							dQids[dc] = 0
							if statsOn then
								dBytes[dc] = fixedSz
							end
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
						ctx.itemsLeft = itemsRem - (dc - startDc)
					else
						while true do
							if itemsRem <= 0 then
								return -1, usedMulti
							end
							itemsRem -= 1
							if pos + fixedSz > len then
								return -1, usedMulti
							end
							local val = rSafeAt(data, pos, ctx)
							if val == nil then
								return -1, usedMulti
							end
							pos += fixedSz
							dc += 1
							dEntries[dc] = entry
							dArgs[dc] = val
							dQids[dc] = 0
							if statsOn then
								dBytes[dc] = fixedSz
							end
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
						ctx.itemsLeft = itemsRem
					end
				elseif entry.arity == 1 then
					local rSafe1 = entry.readSafe1 :: (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number)
					while true do
						if ctx.itemsLeft <= 0 then
							return -1, usedMulti
						end
						ctx.itemsLeft -= 1
						local payloadStart = pos
						local val
						val, pos = rSafe1(data, pos, ctx)
						if pos < 0 then
							return -1, usedMulti
						end
						dc += 1
						dEntries[dc] = entry
						dArgs[dc] = val
						dQids[dc] = 0
						if statsOn then
							dBytes[dc] = pos - payloadStart
						end
						if pos >= len or buffer.readu8(data, pos) ~= id then
							break
						end
						pos += 1
					end
				elseif entry.arity == 0 then
					local itemsRem = ctx.itemsLeft
					if itemsRem > len - pos then
						local startDc = dc
						while true do
							dc += 1
							dEntries[dc] = entry
							dArgs[dc] = nil
							dQids[dc] = 0
							if statsOn then
								dBytes[dc] = 0
							end
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
						ctx.itemsLeft = itemsRem - (dc - startDc)
					else
						while true do
							if itemsRem <= 0 then
								return -1, usedMulti
							end
							itemsRem -= 1
							dc += 1
							dEntries[dc] = entry
							dArgs[dc] = nil
							dQids[dc] = 0
							if statsOn then
								dBytes[dc] = 0
							end
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
						ctx.itemsLeft = itemsRem
					end
				else
					-- Flat multi-arg decode (ZERO table allocation!)
					if ctx.itemsLeft <= 0 then
						return -1, usedMulti
					end
					ctx.itemsLeft -= 1
					usedMulti = true
					local arity = entry.arity
					local rfs = entry.readSafeFns :: { (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number) }
					local payloadStart = pos
					dc += 1
					dEntries[dc] = entry
					dQids[dc] = 0
					dArgs[dc], pos = rfs[1](data, pos, ctx)
					if pos < 0 then
						return -1, usedMulti
					end
					dA2[dc], pos = rfs[2](data, pos, ctx)
					if pos < 0 then
						return -1, usedMulti
					end
					if arity >= 3 then
						dA3[dc], pos = rfs[3](data, pos, ctx)
						if pos < 0 then
							return -1, usedMulti
						end
						if arity >= 4 then
							dA4[dc], pos = rfs[4](data, pos, ctx)
							if pos < 0 then
								return -1, usedMulti
							end
							if arity >= 5 then
								dA5[dc], pos = rfs[5](data, pos, ctx)
								if pos < 0 then
									return -1, usedMulti
								end
								if arity >= 6 then
									dA6[dc], pos = rfs[6](data, pos, ctx)
									if pos < 0 then
										return -1, usedMulti
									end
									if arity >= 7 then
										dA7[dc], pos = rfs[7](data, pos, ctx)
										if pos < 0 then
											return -1, usedMulti
										end
										if arity >= 8 then
											dA8[dc], pos = rfs[8](data, pos, ctx)
											if pos < 0 then
												return -1, usedMulti
											end
										end
									end
								end
							end
						end
					end
					if statsOn then
						dBytes[dc] = pos - payloadStart
					end
				end
			else
				if ctx.itemsLeft <= 0 then
					return -1, usedMulti
				end
				ctx.itemsLeft -= 1
				local payloadStart = pos
				local arity = entry.arity
				dc += 1
				dEntries[dc] = entry
				dQids[dc] = 0
				if arity == 0 then
					dArgs[dc] = nil
				elseif arity == 1 then
					dArgs[dc], pos = (entry.readSafe1 :: any)(data, pos, ctx)
					if pos < 0 then
						return -1, usedMulti
					end
				else
					usedMulti = true
					local rfs = entry.readSafeFns :: { (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number) }
					dArgs[dc], pos = rfs[1](data, pos, ctx)
					if pos < 0 then
						return -1, usedMulti
					end
					dA2[dc], pos = rfs[2](data, pos, ctx)
					if pos < 0 then
						return -1, usedMulti
					end
					if arity >= 3 then
						dA3[dc], pos = rfs[3](data, pos, ctx)
						if pos < 0 then
							return -1, usedMulti
						end
						if arity >= 4 then
							dA4[dc], pos = rfs[4](data, pos, ctx)
							if pos < 0 then
								return -1, usedMulti
							end
							if arity >= 5 then
								dA5[dc], pos = rfs[5](data, pos, ctx)
								if pos < 0 then
									return -1, usedMulti
								end
								if arity >= 6 then
									dA6[dc], pos = rfs[6](data, pos, ctx)
									if pos < 0 then
										return -1, usedMulti
									end
									if arity >= 7 then
										dA7[dc], pos = rfs[7](data, pos, ctx)
										if pos < 0 then
											return -1, usedMulti
										end
										if arity >= 8 then
											dA8[dc], pos = rfs[8](data, pos, ctx)
											if pos < 0 then
												return -1, usedMulti
											end
										end
									end
								end
							end
						end
					end
				end
				if statsOn then
					dBytes[dc] = pos - payloadStart
				end
			end
		else
			-- Server receiving RPC request: [qid: u16][req]
			if ctx.itemsLeft <= 0 then
				return -1, usedMulti
			end
			ctx.itemsLeft -= 1
			local payloadStart = pos
			if pos + 2 > len then
				return -1, usedMulti
			end
			local qid = buffer.readu16(data, pos)
			pos += 2
			local req: any
			req, pos = (entry.reqReadSafe :: any)(data, pos, ctx)
			if pos < 0 then
				return -1, usedMulti
			end
			dc += 1
			dEntries[dc] = entry
			dArgs[dc] = req
			dQids[dc] = qid
			if statsOn then
				dBytes[dc] = pos - payloadStart
			end
		end
	end
	return dc, usedMulti
end

-- Client-side single-pass bounds-safe decoder (trusted server -> client, zero pcall, zero scratch arrays).
local function handleIncomingClient(state: NetState, raw: unknown, unreliable: boolean)
	if state.closed or type(raw) ~= "buffer" then
		return
	end
	local data = raw :: buffer
	local len = buffer.len(data)
	if len == 0 then
		return
	end
	local inbound = if unreliable then state.inboundU else state.inboundR
	local statsOn = state.statsOn
	local pos = 0

	while pos < len do
		if state.closed then
			return
		end
		local b0 = buffer.readu8(data, pos)
		pos += 1
		if b0 == BATCH_OPCODE then
			if pos >= len then
				return
			end
			local hb = buffer.readu8(data, pos)
			pos += 1
			local bid: number
			if hb == 255 then
				if pos + 2 > len then
					return
				end
				bid = buffer.readu16(data, pos)
				if bid < 254 then
					return
				end
				pos += 2
			elseif hb == BATCH_OPCODE then
				return
			else
				bid = hb
			end
			local entry = inbound[bid]
			if entry == nil or not entry.isEvent or entry.arity ~= 1 then
				return
			end
			local count: number
			count, pos = Cursor.readVarUint(data, pos)
			if count == 0 then
				return
			end
			local payloadStart = pos
			local bList = entry.batchList
			local hasBatch = bList ~= nil and #bList > 0
			local sync1 = entry.sync1
			local deliver = entry.deliver
			local batchArr = if hasBatch then table.create(count) else nil
			local pOp = entry.primOp
			if pOp > 0 then
				local fsz = entry.fixedSize1 :: number
				if pos + count * fsz > len then
					return
				end
				if hasBatch then
					pos = readPrimBatch(pOp, data, pos, batchArr :: { any }, count)
				else
					for _ = 1, count do
						local val = readPrimAt(pOp, data, pos)
						pos += fsz
						if sync1 ~= nil then
							sync1(val)
						elseif deliver ~= nil then
							deliver(nil, val)
						end
						if state.closed then
							return
						end
					end
				end
			elseif entry.readAt1 ~= nil then
				local fsz = entry.fixedSize1 :: number
				if pos + count * fsz > len then
					return
				end
				local rAt = entry.readAt1 :: (b: buffer, pos: number) -> any
				if hasBatch then
					local arr = batchArr :: { any }
					for j = 1, count do
						arr[j] = rAt(data, pos)
						pos += fsz
					end
				else
					for _ = 1, count do
						local val = rAt(data, pos)
						pos += fsz
						if sync1 ~= nil then
							sync1(val)
						elseif deliver ~= nil then
							deliver(nil, val)
						end
						if state.closed then
							return
						end
					end
				end
			else
				local r1 = entry.read1 :: (b: buffer, pos: number) -> (any, number)
				if hasBatch then
					local arr = batchArr :: { any }
					for j = 1, count do
						arr[j], pos = r1(data, pos)
					end
				else
					for _ = 1, count do
						local val
						val, pos = r1(data, pos)
						if sync1 ~= nil then
							sync1(val)
						elseif deliver ~= nil then
							deliver(nil, val)
						end
						if state.closed then
							return
						end
					end
				end
			end
			if statsOn then
				entry.received += count
				entry.receivedBytes += pos - payloadStart
			end
			if hasBatch and bList ~= nil then
				local arr = batchArr :: { any }
				for j = 1, #bList do
					if state.closed then
						return
					end
					bList[j](arr)
				end
				if sync1 ~= nil then
					for j = 1, count do
						if state.closed then
							return
						end
						sync1(arr[j])
					end
				elseif deliver ~= nil then
					for j = 1, count do
						if state.closed then
							return
						end
						deliver(nil, arr[j])
					end
				end
			end
			continue
		end
		local id: number
		if b0 == 255 then
			if pos + 2 > len then
				return
			end
			id = buffer.readu16(data, pos)
			if id < 254 then
				return
			end
			pos += 2
		else
			id = b0
		end
		local entry = inbound[id]
		if entry == nil then
			return
		end
		if entry.isEvent then
			if entry.headerBytes == 1 then
				local pOp = entry.primOp
				if pOp > 0 then
					local fixedSz = entry.fixedSize1 :: number
					local sync1 = entry.sync1
					local g = state.cbGen
					if sync1 ~= nil and not statsOn then
						if pOp == 1 then
							while true do
								if pos + 1 > len then
									return
								end
								local val = buffer.readu8(data, pos)
								pos += 1
								sync1(val)
								if state.closed then
									return
								end
								if pos >= len or buffer.readu8(data, pos) ~= id or state.cbGen ~= g then
									break
								end
								pos += 1
							end
						elseif pOp == 2 then
							while true do
								if pos + 2 > len then
									return
								end
								local val = buffer.readu16(data, pos)
								pos += 2
								sync1(val)
								if state.closed then
									return
								end
								if pos >= len or buffer.readu8(data, pos) ~= id or state.cbGen ~= g then
									break
								end
								pos += 1
							end
						elseif pOp == 3 then
							while true do
								if pos + 4 > len then
									return
								end
								local val = buffer.readu32(data, pos)
								pos += 4
								sync1(val)
								if state.closed then
									return
								end
								if pos >= len or buffer.readu8(data, pos) ~= id or state.cbGen ~= g then
									break
								end
								pos += 1
							end
						elseif pOp == 7 then
							while true do
								if pos + 4 > len then
									return
								end
								local val = buffer.readf32(data, pos)
								pos += 4
								sync1(val)
								if state.closed then
									return
								end
								if pos >= len or buffer.readu8(data, pos) ~= id or state.cbGen ~= g then
									break
								end
								pos += 1
							end
						elseif pOp == 11 then
							while true do
								if pos + 1 > len then
									return
								end
								local val = buffer.readu8(data, pos) == 1
								pos += 1
								sync1(val)
								if state.closed then
									return
								end
								if pos >= len or buffer.readu8(data, pos) ~= id or state.cbGen ~= g then
									break
								end
								pos += 1
							end
						else
							while true do
								if pos + fixedSz > len then
									return
								end
								local val = readPrimAt(pOp, data, pos)
								pos += fixedSz
								sync1(val)
								if state.closed then
									return
								end
								if pos >= len or buffer.readu8(data, pos) ~= id or state.cbGen ~= g then
									break
								end
								pos += 1
							end
						end
					else
						while true do
							if pos + fixedSz > len then
								return
							end
							local val = readPrimAt(pOp, data, pos)
							pos += fixedSz
							if statsOn then
								entry.received += 1
								entry.receivedBytes += fixedSz
							end
							local s1 = entry.sync1
							if s1 ~= nil then
								s1(val)
							else
								local deliver = entry.deliver
								if deliver ~= nil then
									deliver(nil, val)
								end
							end
							if state.closed then
								return
							end
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
					end
				elseif entry.readAt1 ~= nil then
					local fixedSz = entry.fixedSize1 :: number
					local rAt = entry.readAt1 :: (b: buffer, pos: number) -> any
					while true do
						if pos + fixedSz > len then
							return
						end
						local val = rAt(data, pos)
						pos += fixedSz
						if statsOn then
							entry.received += 1
							entry.receivedBytes += fixedSz
						end
						local sync1 = entry.sync1
						if sync1 ~= nil then
							sync1(val)
						else
							local deliver = entry.deliver
							if deliver ~= nil then
								deliver(nil, val)
							end
						end
						if state.closed then
							return
						end
						if pos >= len or buffer.readu8(data, pos) ~= id then
							break
						end
						pos += 1
					end
				elseif entry.arity == 1 then
					local r1 = entry.read1 :: (b: buffer, pos: number) -> (any, number)
					local vList = entry.viewList
					local rEach = entry.readEach1
					if vList ~= nil and #vList > 0 and rEach ~= nil and entry.sync1 == nil and entry.deliver == nil then
						local v1 = vList[1]
						local nv = #vList
						while true do
							local payloadStart = pos
							local _cnt
							if nv == 1 then
								_cnt, pos = rEach(data, pos, v1, nil)
							else
								_cnt, pos = rEach(data, pos, function(idx: number, row: any)
									for j = 1, nv do
										vList[j](idx, row)
									end
								end, nil)
							end
							if statsOn then
								entry.received += 1
								entry.receivedBytes += pos - payloadStart
							end
							if state.closed then
								return
							end
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
					else
						while true do
							local payloadStart = pos
							local val
							val, pos = r1(data, pos)
							if statsOn then
								entry.received += 1
								entry.receivedBytes += pos - payloadStart
							end
							local sync1 = entry.sync1
							if sync1 ~= nil then
								sync1(val)
							else
								local deliver = entry.deliver
								if deliver ~= nil then
									deliver(nil, val)
								end
							end
							if vList ~= nil and #vList > 0 and type(val) == "table" then
								for j = 1, #vList do
									local vf = vList[j]
									for k = 1, #val do
										vf(k, val[k])
									end
								end
							end
							if state.closed then
								return
							end
							if pos >= len or buffer.readu8(data, pos) ~= id then
								break
							end
							pos += 1
						end
					end
				elseif entry.arity == 0 then
					while true do
						if statsOn then
							entry.received += 1
						end
						local sync1 = entry.sync1
						if sync1 ~= nil then
							sync1()
						else
							local deliver = entry.deliver
							if deliver ~= nil then
								deliver(nil, nil)
							end
						end
						if state.closed then
							return
						end
						if pos >= len or buffer.readu8(data, pos) ~= id then
							break
						end
						pos += 1
					end
				else
					local arity = entry.arity
					local rfs = entry.readFns :: { (b: buffer, pos: number) -> (any, number) }
					local payloadStart = pos
					local packed = table.create(arity)
					for i = 1, arity do
						local v
						v, pos = rfs[i](data, pos)
						packed[i] = v
					end
					if statsOn then
						entry.received += 1
						entry.receivedBytes += pos - payloadStart
					end
					local deliver = entry.deliver
					if deliver ~= nil then
						deliver(nil, packed)
					end
				end
			else
				local payloadStart = pos
				local arity = entry.arity
				local val: any = nil
				if arity == 1 then
					val, pos = (entry.read1 :: any)(data, pos)
				elseif arity > 1 then
					local packed = table.create(arity)
					local rfs = entry.readFns :: { (b: buffer, pos: number) -> (any, number) }
					for i = 1, arity do
						local v
						v, pos = rfs[i](data, pos)
						packed[i] = v
					end
					val = packed
				end
				if statsOn then
					entry.received += 1
					entry.receivedBytes += pos - payloadStart
				end
				local sync1 = entry.sync1
				if sync1 ~= nil and arity <= 1 then
					if arity == 0 then
						sync1()
					else
						sync1(val)
					end
				else
					local deliver = entry.deliver
					if deliver ~= nil then
						deliver(nil, val)
					end
				end
			end
		else
			-- Client receiving RPC response: [qid: u16][status: u8][res | errStr]
			if pos + 3 > len then
				return
			end
			local payloadStart = pos
			local qid = buffer.readu16(data, pos)
			pos += 2
			local status = buffer.readu8(data, pos)
			pos += 1
			local res: any
			if status == 0 then
				res, pos = (entry.resRead :: any)(data, pos)
			elseif status == 1 then
				res, pos = RPC_ERR_STR.read(data, pos)
			else
				return
			end
			if statsOn then
				entry.received += 1
				entry.receivedBytes += pos - payloadStart
			end
			local pendingMap = state.pendingRpc
			local pend = if pendingMap ~= nil then pendingMap[qid] else nil
			if pend ~= nil and pend.channelId == entry.id then
				(pendingMap :: { [number]: PendingRpc? })[qid] = nil
				if pend.timer ~= nil and task and task.cancel then
					pcall(task.cancel, pend.timer)
				end
				resumeThread(pend.thread, status == 0, res)
			end
		end
	end
end

-- Reusable outer-pcall server dispatch state (1 pcall per packet instead of N!)
local dispState: NetState = nil :: any
local dispPlayer: any = nil
local dispIdx = 1
local dispDc = 0
local dispStats = false

local function dispatchServerItem(st: NetState, entry: ChannelEntry, pl: any?, val: any, qid: number, i: number, dA2: { any }, dA3: { any }, dA4: { any }, dA5: { any }, dA6: { any }, dA7: { any }, dA8: { any })
	if entry.isEvent then
		if qid == -1 then
			-- Wire v2.1 batch delivery: invoke onBatch listeners AND fall through to per-item sync1/deliver listeners
			local arr = val :: { any }
			local bList = entry.batchList
			if bList ~= nil then
				for j = 1, #bList do
					if st.closed then
						return
					end
					bList[j](pl, arr)
				end
			end
			local sync1 = entry.sync1
			if sync1 ~= nil then
				for j = 1, #arr do
					if st.closed then
						return
					end
					sync1(pl, arr[j])
				end
			else
				local deliver = entry.deliver
				if deliver ~= nil then
					for j = 1, #arr do
						if st.closed then
							return
						end
						deliver(pl, arr[j])
					end
				end
			end
			return
		end
		local arity = entry.arity
		local sync1 = entry.sync1
		if sync1 ~= nil then
			if arity == 0 then
				sync1(pl)
			elseif arity == 1 then
				sync1(pl, val)
			elseif arity == 2 then
				sync1(pl, val, dA2[i])
			elseif arity == 3 then
				sync1(pl, val, dA2[i], dA3[i])
			elseif arity == 4 then
				sync1(pl, val, dA2[i], dA3[i], dA4[i])
			elseif arity == 5 then
				sync1(pl, val, dA2[i], dA3[i], dA4[i], dA5[i])
			elseif arity == 6 then
				sync1(pl, val, dA2[i], dA3[i], dA4[i], dA5[i], dA6[i])
			elseif arity == 7 then
				sync1(pl, val, dA2[i], dA3[i], dA4[i], dA5[i], dA6[i], dA7[i])
			else
				sync1(pl, val, dA2[i], dA3[i], dA4[i], dA5[i], dA6[i], dA7[i], dA8[i])
			end
		else
			local deliver = entry.deliver
			if deliver ~= nil then
				if arity <= 1 then
					deliver(pl, val)
				elseif arity == 2 then
					deliver(pl, val, dA2[i])
				elseif arity == 3 then
					deliver(pl, val, dA2[i], dA3[i])
				elseif arity == 4 then
					deliver(pl, val, dA2[i], dA3[i], dA4[i])
				elseif arity == 5 then
					deliver(pl, val, dA2[i], dA3[i], dA4[i], dA5[i])
				elseif arity == 6 then
					deliver(pl, val, dA2[i], dA3[i], dA4[i], dA5[i], dA6[i])
				elseif arity == 7 then
					deliver(pl, val, dA2[i], dA3[i], dA4[i], dA5[i], dA6[i], dA7[i])
				else
					deliver(pl, val, dA2[i], dA3[i], dA4[i], dA5[i], dA6[i], dA7[i], dA8[i])
				end
			end
		end
	else
		local inflightMap = st.inflightRpc
		if pl ~= nil and inflightMap ~= nil and (inflightMap[pl] or 0) >= MAX_INFLIGHT_RPC_PER_PLAYER then
			sendRpcReply(st, entry, pl, qid, "rpc concurrency limit exceeded", nil)
		else
			st.dispatch(runRpcServer, st, entry, pl, qid, val)
		end
	end
end

local function runBorrowedDispatch()
	local st = dispState
	local pl = dispPlayer
	local statsOn = dispStats
	local dEntries = scratchEntries
	local dArgs = scratchArgs
	local dQids = scratchQids
	local dBytes = scratchBytes
	local dc = dispDc
	while dispIdx <= dc do
		if st.closed then
			dispIdx = dc + 1
			return
		end
		local i = dispIdx
		dispIdx = i + 1
		local entry = dEntries[i]
		local val = dArgs[i]
		local qid = dQids[i]
		dEntries[i] = nil :: any
		dArgs[i] = nil
		if statsOn then
			entry.received += if qid == -1 then #(val :: { any }) else 1
			entry.receivedBytes += dBytes[i]
		end
		if entry.isEvent and qid == 0 and entry.arity == 1 then
			local sync1 = entry.sync1
			if sync1 ~= nil then
				sync1(pl, val)
			else
				local deliver = entry.deliver
				if deliver ~= nil then
					deliver(pl, val)
				end
			end
		else
			dispatchServerItem(st, entry, pl, val, qid, i, scratchA2, scratchA3, scratchA4, scratchA5, scratchA6, scratchA7, scratchA8)
		end
	end
end

-- Server-side inbound decoder: validates the ENTIRE buffer atomically before dispatching ANY callback.
local function handleIncomingServer(state: NetState, player: any?, raw: unknown, unreliable: boolean)
	if state.closed or type(raw) ~= "buffer" then
		return
	end
	local data = raw :: buffer
	local len = buffer.len(data)
	if len == 0 then
		return
	end
	local limits = if unreliable then Safety.LIMITS.UNRELIABLE else Safety.LIMITS.NET
	if len > limits.maxBytes then
		return
	end

	local borrowed = not scratchInUse
	local ctx: Safety.SafeCtx
	local dEntries: { ChannelEntry }
	local dArgs: { any }
	local dA2: { any }, dA3: { any }, dA4: { any }, dA5: { any }, dA6: { any }, dA7: { any }, dA8: { any }
	local dQids: { number }
	local dBytes: { number }
	if borrowed then
		scratchInUse = true
		ctx = scratchCtx
		ctx.len = len
		ctx.itemsLeft = limits.maxItems
		ctx.depth = 0
		ctx.err = nil
		if scratchLossy ~= unreliable then
			scratchLossy = unreliable
			ctx.maxBytes = limits.maxBytes
			ctx.maxItems = limits.maxItems
			ctx.maxStringBytes = limits.maxStringBytes
			ctx.maxDepth = limits.maxDepth
			ctx.exact = limits.exact
		end
		dEntries = scratchEntries
		dArgs = scratchArgs
		dA2, dA3, dA4, dA5, dA6, dA7, dA8 = scratchA2, scratchA3, scratchA4, scratchA5, scratchA6, scratchA7, scratchA8
		dQids = scratchQids
		dBytes = scratchBytes
	else
		ctx = Safety.newCtx(len, limits)
		dEntries = {}
		dArgs = {}
		dA2, dA3, dA4, dA5, dA6, dA7, dA8 = {}, {}, {}, {}, {}, {}, {}
		dQids = {}
		dBytes = {}
	end

	local statsOn = state.statsOn
	local inbound = if unreliable then state.inboundU else state.inboundR
	ctx.noThrow = state.serverNoThrow
	local dc: number
	local usedMulti: boolean
	if state.serverNoThrow then
		dc, usedMulti = decodeFrameSafe(data, len, ctx, inbound, dEntries, dArgs, dA2, dA3, dA4, dA5, dA6, dA7, dA8, dQids, dBytes, statsOn)
	else
		local ok, dcOrErr, um = pcall(decodeFrameSafe, data, len, ctx, inbound, dEntries, dArgs, dA2, dA3, dA4, dA5, dA6, dA7, dA8, dQids, dBytes, statsOn)
		if not ok then
			dc = -1
			usedMulti = true
		else
			dc = dcOrErr :: number
			usedMulti = um == true
		end
	end

	if dc < 0 or state.closed then
		if borrowed then
			if dEntries[1] ~= nil then
				local nClr = if dc > 0 then dc else #dEntries
				for k = 1, nClr do
					dEntries[k] = nil :: any
					dArgs[k] = nil
				end
			end
			if usedMulti then
				table.clear(dA2)
				table.clear(dA3)
				table.clear(dA4)
				table.clear(dA5)
				table.clear(dA6)
				table.clear(dA7)
				table.clear(dA8)
			end
			scratchInUse = false
		end
		return
	end

	if borrowed then
		if dc == 1 and dQids[1] == 0 then
			local e1 = dEntries[1]
			local v1 = dArgs[1]
			dEntries[1] = nil :: any
			dArgs[1] = nil
			if statsOn then
				e1.received += 1
				e1.receivedBytes += dBytes[1]
			end
			if e1.isEvent and e1.arity == 1 then
				local sync1 = e1.sync1
				if sync1 ~= nil then
					local okCb, cbErr = pcall(sync1, player, v1)
					if not okCb then
						reportError(cbErr)
					end
				else
					local deliver = e1.deliver
					if deliver ~= nil then
						local okCb, cbErr = pcall(deliver, player, v1)
						if not okCb then
							reportError(cbErr)
						end
					end
				end
			else
				local okCb, cbErr = pcall(dispatchServerItem, state, e1, player, v1, 0, 1, dA2, dA3, dA4, dA5, dA6, dA7, dA8)
				if not okCb then
					reportError(cbErr)
				end
			end
			if usedMulti then
				table.clear(dA2)
				table.clear(dA3)
				table.clear(dA4)
				table.clear(dA5)
				table.clear(dA6)
				table.clear(dA7)
				table.clear(dA8)
			end
			scratchInUse = false
			return
		end
		dispState = state
		dispPlayer = player
		dispStats = statsOn
		dispIdx = 1
		dispDc = dc
		while dispIdx <= dc and not state.closed do
			local okCb, cbErr = pcall(runBorrowedDispatch)
			if not okCb then
				reportError(cbErr)
			end
		end
		dispState = nil :: any
		dispPlayer = nil
		if dispIdx <= dc then
			for k = dispIdx, dc do
				dEntries[k] = nil :: any
				dArgs[k] = nil
			end
		end
		if usedMulti then
			table.clear(dA2)
			table.clear(dA3)
			table.clear(dA4)
			table.clear(dA5)
			table.clear(dA6)
			table.clear(dA7)
			table.clear(dA8)
		end
		scratchInUse = false
	else
		local idx = 1
		local function runLocal()
			while idx <= dc do
				if state.closed then
					idx = dc + 1
					return
				end
				local i = idx
				idx = i + 1
				local entry = dEntries[i]
				local val = dArgs[i]
				local qid = dQids[i]
				if statsOn then
					entry.received += if qid == -1 then #(val :: { any }) else 1
					entry.receivedBytes += dBytes[i]
				end
				dispatchServerItem(state, entry, player, val, qid, i, dA2, dA3, dA4, dA5, dA6, dA7, dA8)
			end
		end
		while idx <= dc and not state.closed do
			local okCb, cbErr = pcall(runLocal)
			if not okCb then
				reportError(cbErr)
			end
		end
	end
end

local Network = {}

Network.DEPS = table.freeze({
	Transport = Transport,
	Dispatch = Dispatch,
	Safety = Safety,
	Cursor = Cursor,
	Codecs = Codecs,
})

function Network.planSchema(schema: { [string]: any }): SchemaPlan
	if type(schema) ~= "table" then
		error("Ion.net: schema must be a table of channel descriptors", 3)
	end

	local names: { string } = {}
	local usedIds: { [number]: string } = {}
	for chName, spec in schema do
		if type(chName) ~= "string" or not string.match(chName, "^[%a][%w_]*$") then
			error(`Ion.net: invalid channel name "{tostring(chName)}"`, 3)
		end
		if chName == "flush" or chName == "sendRaw" or chName == "broadcastRaw" or chName == "stats" or chName == "destroy" then
			error(`Ion.net: channel name "{chName}" shadows controller method`, 3)
		end
		if type(spec) ~= "table" or (spec._kind ~= "event" and spec._kind ~= "rpc") then
			error(`Ion.net: "{chName}" must be created with Ion.toServer, Ion.toClient, or Ion.rpc`, 3)
		end
		if spec.id ~= nil then
			local pid = spec.id
			if type(pid) ~= "number" or pid < 1 or pid > 65535 or math.floor(pid) ~= pid then
				error(`Ion.net: invalid pinned id on "{chName}"`, 3)
			end
			if usedIds[pid] ~= nil then
				error(`Ion.net: duplicate pinned id {pid} on "{chName}" and "{usedIds[pid]}"`, 3)
			end
			usedIds[pid] = chName
		end
		table.insert(names, chName)
	end
	table.sort(names)

	local nextId = 1
	local channels = table.create(#names) :: { PlannedChannel }
	local sigParts = table.create(#names) :: { string }

	for i, chName in names do
		local spec = schema[chName]
		local id: number = spec.id
		if id == nil then
			while usedIds[nextId] ~= nil do
				nextId += 1
			end
			id = nextId
			usedIds[id] = chName
			nextId += 1
		end
		local headerBytes = if id <= 253 then 1 else 3

		if spec._kind == "event" then
			local codecs: { AnyCodec } = spec.codecs
			local argSigs = table.create(#codecs) :: { string }
			for j = 1, #codecs do
				argSigs[j] = codecs[j].signature
			end
			local lossy = spec.unreliable == true
			local isPar = spec.parallel == true
			channels[i] = {
				id = id,
				headerBytes = headerBytes,
				name = chName,
				kind = "event" :: "event",
				direction = spec.direction :: "toServer" | "toClient",
				unreliable = lossy,
				immediate = spec.immediate :: boolean?,
				parallel = isPar,
				codecs = codecs,
				reqCodec = nil,
				resCodec = nil,
			}
			sigParts[i] = `{id}:{Plan.encodeToken(chName)}:{spec.direction}:{if lossy then "U" else "R"}{if isPar then ":P" else ""}:({table.concat(argSigs, ",")})`
		else
			local reqC: AnyCodec, resC: AnyCodec = spec.req, spec.res
			channels[i] = {
				id = id,
				headerBytes = headerBytes,
				name = chName,
				kind = "rpc",
				direction = "rpc",
				unreliable = false,
				immediate = true,
				parallel = false,
				codecs = { reqC },
				reqCodec = reqC,
				resCodec = resC,
			}
			sigParts[i] = `{id}:{Plan.encodeToken(chName)}:rpc:{reqC.signature}->{resC.signature}`
		end
	end

	return {
		names = names,
		channels = channels,
		signature = HANDSHAKE_PREFIX .. table.concat(sigParts, "|"),
	}
end

function Network.create(name: string, schema: { [string]: any }, options: NetOptions?, customTransport: ((string, string, number, (any?, unknown, boolean) -> (), (() -> ())?, Transport.ParallelTransportOpts?) -> Bridge)?): any
	if type(name) ~= "string" or #name == 0 or #name > 64 or not string.match(name, "^[%w_]+$") then
		error(`Ion.net: invalid network name "{tostring(name)}"`, 3)
	end

	local opts: NetOptions = options or {}
	local compiledRaw = opts.compiled
	if compiledRaw ~= nil and type(compiledRaw) ~= "table" then
		error("Ion.net: options.compiled must be a table", 3)
	end
	local compiledMap: { [string]: CompiledBinding }? = if compiledRaw ~= nil then (if type((compiledRaw :: any).codecs) == "table" then (compiledRaw :: any).codecs else compiledRaw) :: { [string]: CompiledBinding } else nil
	local validate = opts.validate == true
	local statsOn = opts.stats == true
	local immediateDefault = opts.immediate == true
	local timeout = opts.timeout or 10

	local planned = Network.planSchema(schema)
	if compiledRaw ~= nil and type((compiledRaw :: any).signature) == "string" then
		if (compiledRaw :: any).signature ~= planned.signature then
			error(`Ion: compiled schema mismatch on network "{name}" — re-run tools/ion compile`, 3)
		end
	end
	local names = planned.names
	local entriesById: { [number]: ChannelEntry } = {}
	local entriesByName: { [string]: ChannelEntry } = {}

	local function resolveCodec(c: AnyCodec): (any, any, any)
		local bound = if compiledMap ~= nil then compiledMap[c.signature] else nil
		local wFn = if bound ~= nil then (if validate then bound.writeChecked else bound.write) else (if validate then c.writeChecked else c.write)
		local isSoACols = c.kind == "soa" and (c :: any)._plan ~= nil and (c :: any)._plan.colMode == true
		local rFn = if bound ~= nil then (if isSoACols and bound.readCols ~= nil then bound.readCols else bound.read) else c.read
		local rSafeFn = if bound ~= nil then (if isSoACols and bound.readColsSafe ~= nil then bound.readColsSafe else bound.readSafe) else c.readSafe
		return wFn, rFn, rSafeFn
	end

	local maxId = 0
	for _, ch in planned.channels do
		if ch.id > maxId then
			maxId = ch.id
		end
		if ch.kind == "event" then
			local codecs = ch.codecs
			local arity = #codecs
			local wfs: { (w: Writer, v: any) -> () }? = nil
			local rfs: { (b: buffer, pos: number) -> (any, number) }? = nil
			local rsfs: { (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number) }? = nil
			local write1: ((w: Writer, v: any) -> ())? = nil
			local read1: ((b: buffer, pos: number) -> (any, number))? = nil
			local readSafe1: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number))? = nil
			if arity == 1 then
				write1, read1, readSafe1 = resolveCodec(codecs[1])
			elseif arity >= 2 then
				local wArr = table.create(arity) :: { (w: Writer, v: any) -> () }
				local rArr = table.create(arity) :: { (b: buffer, pos: number) -> (any, number) }
				local rsArr = table.create(arity) :: { (b: buffer, pos: number, ctx: Safety.SafeCtx) -> (any, number) }
				for j = 1, arity do
					local wFn, rFn, rSafeFn = resolveCodec(codecs[j])
					wArr[j] = wFn
					rArr[j] = rFn
					rsArr[j] = rSafeFn
				end
				wfs, rfs, rsfs = wArr, rArr, rsArr
				write1, read1, readSafe1 = wArr[1], rArr[1], rsArr[1]
			end
			local fixedSz1: number? = nil
			local writeAt1: ((b: buffer, pos: number, v: any) -> ())? = nil
			local readAt1: ((b: buffer, pos: number) -> any)? = nil
			local readSafeAt1: ((b: buffer, pos: number, ctx: Safety.SafeCtx) -> any)? = nil
			local readEach1: ((b: buffer, pos: number, fn: (number, any) -> (), ctx: Safety.SafeCtx?) -> (number, number))? = nil
			local primOp = 0
			if arity == 1 then
				local c1 = codecs[1]
				local bound1 = if compiledMap ~= nil then compiledMap[c1.signature] else nil
				if bound1 ~= nil and bound1.readEach ~= nil then
					readEach1 = bound1.readEach
				elseif c1.readEach ~= nil then
					readEach1 = c1.readEach
				end
				if c1.fixedSize ~= nil then
					fixedSz1 = c1.fixedSize
					if bound1 ~= nil and bound1.writeAt ~= nil then
						writeAt1 = if validate then bound1.writeCheckedAt else bound1.writeAt
						readAt1 = bound1.readAt
						readSafeAt1 = bound1.readSafeAt
					elseif c1.writeAt ~= nil then
						writeAt1 = if validate then c1.writeCheckedAt else c1.writeAt
						readAt1 = c1.readAt
						readSafeAt1 = c1.readSafeAt
					end
				end
				if ch.headerBytes == 1 then
					primOp = PRIM_OPS[c1.kind] or 0
				end
			end
			local imm = if ch.parallel then true elseif ch.immediate ~= nil then ch.immediate == true else immediateDefault
			local entry: ChannelEntry = {
				id = ch.id,
				headerBytes = ch.headerBytes,
				name = ch.name,
				kind = "event",
				isEvent = true,
				direction = ch.direction,
				unreliable = ch.unreliable,
				immediate = imm,
				parallel = ch.parallel,
				arity = arity,
				codecs = codecs,
				writeFns = wfs,
				readFns = rfs,
				readSafeFns = rsfs,
				write1 = write1,
				read1 = read1,
				readSafe1 = readSafe1,
				fixedSize1 = fixedSz1,
				primOp = primOp,
				writeAt1 = writeAt1,
				readAt1 = readAt1,
				readSafeAt1 = readSafeAt1,
				readEach1 = readEach1,
				sync1 = nil,
				deliver = nil,
				batchList = nil,
				viewList = nil,
				syncList = nil,
				asyncList = nil,
				sent = 0,
				received = 0,
				sentBytes = 0,
				receivedBytes = 0,
			}
			entriesById[ch.id] = entry
			entriesByName[ch.name] = entry
		else
			local reqC = ch.reqCodec :: AnyCodec
			local resC = ch.resCodec :: AnyCodec
			local reqW, _, reqRS = resolveCodec(reqC)
			local resW, resR, resRS = resolveCodec(resC)
			local entry: ChannelEntry = {
				id = ch.id,
				headerBytes = ch.headerBytes,
				name = ch.name,
				kind = "rpc",
				isEvent = false,
				direction = "rpc",
				unreliable = false,
				immediate = true,
				arity = 1,
				codecs = { reqC },
				writeFns = nil,
				readFns = nil,
				readSafeFns = nil,
				write1 = reqW,
				read1 = resR,
				readSafe1 = reqRS,
				fixedSize1 = nil,
				primOp = 0,
				writeAt1 = nil,
				readAt1 = nil,
				readSafeAt1 = nil,
				readEach1 = nil,
				sync1 = nil,
				deliver = nil,
				batchList = nil,
				viewList = nil,
				parallel = false,
				reqCodec = reqC,
				resCodec = resC,
				reqWrite = reqW,
				resWrite = resW,
				reqReadSafe = reqRS,
				resRead = resR,
				resReadSafe = resRS,
				syncList = nil,
				asyncList = nil,
				sent = 0,
				received = 0,
				sentBytes = 0,
				receivedBytes = 0,
			}
			entriesById[ch.id] = entry
			entriesByName[ch.name] = entry
		end
	end

	local state: NetState
	local openFn = customTransport or Transport.open
	local parPool: any = opts.parallel

	local hasParR, hasParU = false, false
	for _, ch in planned.channels do
		if ch.parallel then
			if ch.unreliable then
				hasParU = true
			else
				hasParR = true
			end
		end
	end

	local parallelOpts: Transport.ParallelTransportOpts? = nil
	if hasParR or hasParU then
		parallelOpts = {
			hasReliable = hasParR,
			hasUnreliable = hasParU,
			onParallelReceive = function(player: Player?, data: unknown, lossy: boolean)
				if state.closed or type(data) ~= "buffer" then
					return
				end
				local raw = data :: buffer
				local len = buffer.len(raw)
				if len == 0 then
					return
				end
				local limits = if lossy then Safety.LIMITS.UNRELIABLE else Safety.LIMITS.NET
				if len > limits.maxBytes then
					return
				end
				if parPool ~= nil and type(parPool.forwardRaw) == "function" then
					local fwd: (any, any?, buffer, boolean) -> () = parPool.forwardRaw
					fwd(player, player, raw, lossy)
				elseif state.isServer then
					handleIncomingServer(state, player, raw, lossy)
				else
					handleIncomingClient(state, raw, lossy)
				end
			end,
		}
	end

	local bridge = openFn(name, planned.signature, timeout, function(player, data, lossy)
		if state.isServer then
			handleIncomingServer(state, player, data, lossy)
		else
			handleIncomingClient(state, data, lossy)
		end
	end, function()
		flushAll(state)
	end, parallelOpts)

	local inboundR: { [number]: ChannelEntry }? = nil
	local inboundU: { [number]: ChannelEntry }? = nil
	local isServerSide = bridge.server
	local serverNoThrow = true
	local function isCodecNoThrowSafe(c: AnyCodec): boolean
		if not c.noThrowSafe or c.kind == "soa" then
			return false
		end
		if compiledMap ~= nil then
			local bound = compiledMap[c.signature]
			if bound ~= nil and (bound :: any).noThrowSafe ~= true then
				return false
			end
		end
		return true
	end

	for id, entry in entriesById do
		if entry.isEvent then
			local valid = if isServerSide then entry.direction == "toServer" else entry.direction == "toClient"
			if valid then
				if entry.unreliable then
					if inboundU == nil then
						inboundU = table.create(maxId) :: any
					end
					(inboundU :: { [number]: ChannelEntry })[id] = entry
				else
					if inboundR == nil then
						inboundR = table.create(maxId) :: any
					end
					(inboundR :: { [number]: ChannelEntry })[id] = entry
				end
				if isServerSide and serverNoThrow then
					for _, c in entry.codecs do
						if not isCodecNoThrowSafe(c) then
							serverNoThrow = false
							break
						end
					end
				end
			end
		else
			if inboundR == nil then
				inboundR = table.create(maxId) :: any
			end
			(inboundR :: { [number]: ChannelEntry })[id] = entry
			if isServerSide and serverNoThrow then
				if entry.reqCodec == nil or not isCodecNoThrowSafe(entry.reqCodec) then
					serverNoThrow = false
				end
			end
		end
	end

	state = ({
		name = name,
		closed = false,
		isServer = isServerSide,
		validate = validate,
		statsOn = statsOn,
		immediateDefault = immediateDefault,
		bridge = bridge,
		dispatch = bridge.dispatch or Dispatch,
		entriesById = entriesById,
		entriesByName = entriesByName,
		inboundR = inboundR or EMPTY_INBOUND,
		inboundU = inboundU or EMPTY_INBOUND,
		serverNoThrow = serverNoThrow,
		dirty = false,
		hasPrivateR = false,
		hasPrivateU = false,
		peerGen = 0,
		cbGen = 0,
		clientR = nil,
		clientU = nil,
		bcastR = nil,
		bcastU = nil,
		peerR = nil,
		peerU = nil,
		nextQid = 0,
		pendingRpc = nil,
		inflightRpc = nil,
		clearCaches = nil,
	} :: any) :: NetState

	if bridge.onLeave then
		bridge.onLeave(function(player: Player)
			if state.peerR ~= nil then
				(state.peerR :: { [any]: Writer? })[player] = nil
			end
			if state.peerU ~= nil then
				(state.peerU :: { [any]: Writer? })[player] = nil
			end
			if state.inflightRpc ~= nil then
				(state.inflightRpc :: { [any]: number? })[player] = nil
			end
			state.peerGen += 1
			local cc = state.clearCaches
			if cc ~= nil then
				for i = 1, #cc do
					cc[i]()
				end
			end
			if parPool ~= nil and type(parPool.removePlayer) == "function" then
				local rem: (any) -> () = parPool.removePlayer
				rem(player)
			end
		end)
	end

	local function rebuildDeliver(entry: ChannelEntry)
		state.cbGen += 1
		local syncList = entry.syncList
		local asyncList = entry.asyncList
		local ns = if syncList ~= nil then #syncList else 0
		local na = if asyncList ~= nil then #asyncList else 0
		if ns == 0 and na == 0 then
			entry.sync1 = nil
			entry.deliver = nil
			return
		end
		local arity = entry.arity
		local isServer = state.isServer
		local dispatch = state.dispatch
		if ns == 1 and na == 0 and arity <= 1 then
			local fn = (syncList :: { (...any) -> () })[1]
			entry.sync1 = fn
			if isServer then
				if arity == 0 then
					entry.deliver = function(p: any?, _val: any)
						fn(p)
					end
				else
					entry.deliver = function(p: any?, val: any)
						fn(p, val)
					end
				end
			else
				if arity == 0 then
					entry.deliver = function(_p: any?, _val: any)
						fn()
					end
				else
					entry.deliver = function(_p: any?, val: any)
						fn(val)
					end
				end
			end
			return
		end
		entry.sync1 = nil
		if ns == 1 and na == 0 then
			local fn = (syncList :: { (...any) -> () })[1]
			if isServer then
				entry.sync1 = fn
				entry.deliver = nil
			else
				entry.sync1 = nil
				entry.deliver = function(_p: any?, val: any)
					fn(table.unpack(val, 1, arity))
				end
			end
			return
		end
		if ns == 0 and na == 1 then
			local fn = (asyncList :: { (...any) -> () })[1]
			if isServer then
				if arity == 0 then
					entry.deliver = function(p: any?)
						dispatch(fn, p)
					end
				elseif arity == 1 then
					entry.deliver = function(p: any?, val: any)
						dispatch(fn, p, val)
					end
				else
					entry.deliver = function(p: any?, a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
						if arity == 2 then
							dispatch(fn, p, a1, a2)
						elseif arity == 3 then
							dispatch(fn, p, a1, a2, a3)
						elseif arity == 4 then
							dispatch(fn, p, a1, a2, a3, a4)
						elseif arity == 5 then
							dispatch(fn, p, a1, a2, a3, a4, a5)
						elseif arity == 6 then
							dispatch(fn, p, a1, a2, a3, a4, a5, a6)
						elseif arity == 7 then
							dispatch(fn, p, a1, a2, a3, a4, a5, a6, a7)
						else
							dispatch(fn, p, a1, a2, a3, a4, a5, a6, a7, a8)
						end
					end
				end
			else
				if arity == 0 then
					entry.deliver = function(_p: any?, _val: any)
						dispatch(fn)
					end
				elseif arity == 1 then
					entry.deliver = function(_p: any?, val: any)
						dispatch(fn, val)
					end
				else
					entry.deliver = function(_p: any?, val: any)
						dispatch(fn, table.unpack(val, 1, arity))
					end
				end
			end
			return
		end
		entry.deliver = function(p: any?, val: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
			local sList = syncList
			local nSync = if sList ~= nil then #sList else 0
			if nSync > 0 and sList ~= nil then
				if isServer then
					if arity == 0 then
						for j = 1, nSync do
							if state.closed then
								return
							end
							local okCb, cbErr = pcall(sList[j], p)
							if not okCb then
								reportError(cbErr)
							end
						end
					elseif arity == 1 then
						for j = 1, nSync do
							if state.closed then
								return
							end
							local okCb, cbErr = pcall(sList[j], p, val)
							if not okCb then
								reportError(cbErr)
							end
						end
					else
						for j = 1, nSync do
							if state.closed then
								return
							end
							local okCb, cbErr
							if arity == 2 then
								okCb, cbErr = pcall(sList[j], p, val, a2)
							elseif arity == 3 then
								okCb, cbErr = pcall(sList[j], p, val, a2, a3)
							elseif arity == 4 then
								okCb, cbErr = pcall(sList[j], p, val, a2, a3, a4)
							elseif arity == 5 then
								okCb, cbErr = pcall(sList[j], p, val, a2, a3, a4, a5)
							elseif arity == 6 then
								okCb, cbErr = pcall(sList[j], p, val, a2, a3, a4, a5, a6)
							elseif arity == 7 then
								okCb, cbErr = pcall(sList[j], p, val, a2, a3, a4, a5, a6, a7)
							else
								okCb, cbErr = pcall(sList[j], p, val, a2, a3, a4, a5, a6, a7, a8)
							end
							if not okCb then
								reportError(cbErr)
							end
						end
					end
				else
					if arity == 0 then
						for j = 1, nSync do
							if state.closed then
								return
							end
							sList[j]()
						end
					elseif arity == 1 then
						for j = 1, nSync do
							if state.closed then
								return
							end
							sList[j](val)
						end
					else
						for j = 1, nSync do
							if state.closed then
								return
							end
							sList[j](table.unpack(val, 1, arity))
						end
					end
				end
			end
			if state.closed then
				return
			end
			local aList = asyncList
			local nAsync = if aList ~= nil then #aList else 0
			if nAsync > 0 and aList ~= nil then
				if isServer then
					if arity == 0 then
						for j = 1, nAsync do
							dispatch(aList[j], p)
						end
					elseif arity == 1 then
						for j = 1, nAsync do
							dispatch(aList[j], p, val)
						end
					elseif arity == 2 then
						for j = 1, nAsync do
							dispatch(aList[j], p, val, a2)
						end
					elseif arity == 3 then
						for j = 1, nAsync do
							dispatch(aList[j], p, val, a2, a3)
						end
					elseif arity == 4 then
						for j = 1, nAsync do
							dispatch(aList[j], p, val, a2, a3, a4)
						end
					elseif arity == 5 then
						for j = 1, nAsync do
							dispatch(aList[j], p, val, a2, a3, a4, a5)
						end
					elseif arity == 6 then
						for j = 1, nAsync do
							dispatch(aList[j], p, val, a2, a3, a4, a5, a6)
						end
					elseif arity == 7 then
						for j = 1, nAsync do
							dispatch(aList[j], p, val, a2, a3, a4, a5, a6, a7)
						end
					else
						for j = 1, nAsync do
							dispatch(aList[j], p, val, a2, a3, a4, a5, a6, a7, a8)
						end
					end
				else
					if arity == 0 then
						for j = 1, nAsync do
							dispatch(aList[j])
						end
					elseif arity == 1 then
						for j = 1, nAsync do
							dispatch(aList[j], val)
						end
					else
						for j = 1, nAsync do
							dispatch(aList[j], table.unpack(val, 1, arity))
						end
					end
				end
			end
		end
	end

	local controller: { [string]: any } = {}
	local activePeers = bridge.activePeers
	local isPlayerFn = bridge.isPlayer
	local wake = bridge.wake

	local function makeListenerReg(entry: ChannelEntry, isSync: boolean)
		return function(fn: (...any) -> ())
			if state.closed then
				error(`Ion: network "{state.name}" is destroyed`, 3)
			end
			if type(fn) ~= "function" then
				error("Ion: listener must be a function", 3)
			end
			local expectServer = entry.direction == "toServer"
			if state.isServer ~= expectServer then
				error(`Ion: cannot listen on "{entry.name}" from this side`, 3)
			end
			local cur = if isSync then entry.syncList else entry.asyncList
			local nextList: { (...any) -> () } = if cur ~= nil then table.clone(cur) else {}
			table.insert(nextList, fn)
			if isSync then
				entry.syncList = nextList
			else
				entry.asyncList = nextList
			end
			rebuildDeliver(entry)
			local active = true
			return table.freeze({
				Disconnect = function()
					if not active then
						return
					end
					active = false
					local listNow = if isSync then entry.syncList else entry.asyncList
					local idx = if listNow ~= nil then table.find(listNow, fn) else nil
					if idx ~= nil and listNow ~= nil then
						local pruned = table.clone(listNow)
						table.remove(pruned, idx)
						if isSync then
							entry.syncList = if #pruned > 0 then pruned else nil
						else
							entry.asyncList = if #pruned > 0 then pruned else nil
						end
						rebuildDeliver(entry)
					end
				end,
			})
		end
	end

	local function makeBatchReg(en: ChannelEntry)
		return function(fn: (...any) -> ())
			if state.closed then
				error(`Ion: network "{state.name}" is destroyed`, 3)
			end
			if en.direction == "toServer" and not state.isServer then
				error(`Ion: "{en.name}" can only be listened on server`, 3)
			end
			if en.direction == "toClient" and state.isServer then
				error(`Ion: "{en.name}" can only be listened on client`, 3)
			end
			if type(fn) ~= "function" then
				error(`Ion: expected listener function on "{en.name}"`, 3)
			end
			local cur = en.batchList
			local nextList: { (...any) -> () } = if cur ~= nil then table.clone(cur) else {}
			table.insert(nextList, fn)
			en.batchList = nextList
			local active = true
			return table.freeze({
				Disconnect = function()
					if not active then
						return
					end
					active = false
					local curNow = en.batchList
					local idx = if curNow ~= nil then table.find(curNow, fn) else nil
					if idx ~= nil and curNow ~= nil then
						local pruned = table.clone(curNow)
						table.remove(pruned, idx)
						en.batchList = if #pruned > 0 then pruned else nil
					end
				end,
			})
		end
	end

	local function buildChannel(chName: string): any
		local entry = entriesByName[chName]
		if entry == nil then
			return nil
		end
		if entry.kind == "event" then
			local id = entry.id
			local lossy = entry.unreliable
			local limit = if lossy then UNRELIABLE_LIMIT else RELIABLE_LIMIT
			local flushTarget = if lossy then UNRELIABLE_LIMIT else BATCH_FLUSH_TARGET

			if entry.direction == "toServer" then
				local sendFn: (...any) -> ()
				if not isServerSide and not entry.immediate and entry.headerBytes == 1 and entry.arity <= 1 then
					local w = getClientCursor(state, lossy)
					if entry.arity == 0 then
						sendFn = function()
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local p = w.committed
							local np = p + 1
							if np <= w.fastCap then
								buffer.writeu8(w.buf, p, id)
								w.pos = np
								w.committed = np
								if statsOn then
									entry.sent += 1
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							if p > 0 and np > flushTarget then
								flushCursor(state, nil, w, lossy)
								p = 0
								np = 1
							end
							w.pos = p
							local b = if np <= w.cap then w.buf else Cursor.ensure(w, 1)
							buffer.writeu8(b, p, id)
							w.pos = np
							w.committed = np
							if statsOn then
								entry.sent += 1
							end
							if np >= flushTarget then
								flushCursor(state, nil, w, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					elseif entry.primOp > 0 and not validate then
						local pOp = entry.primOp
						local payloadSz = entry.fixedSize1 :: number
						local totalBytes = 1 + payloadSz
						sendFn = function(a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local p = w.committed
							local np = p + totalBytes
							if np <= w.fastCap then
								local b = w.buf
								buffer.writeu8(b, p, id)
								if pOp == 1 then
									buffer.writeu8(b, p + 1, a1)
								elseif pOp == 2 then
									buffer.writeu16(b, p + 1, a1)
								elseif pOp == 3 then
									buffer.writeu32(b, p + 1, a1)
								elseif pOp == 7 then
									buffer.writef32(b, p + 1, a1)
								elseif pOp == 11 then
									buffer.writeu8(b, p + 1, if a1 then 1 else 0)
								else
									writePrimAt(pOp, b, p + 1, a1)
								end
								w.pos = np
								w.committed = np
								if statsOn then
									entry.sent += 1
									entry.sentBytes += payloadSz
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							if p > 0 and np > flushTarget then
								flushCursor(state, nil, w, lossy)
								p = 0
								np = totalBytes
							end
							w.pos = p
							local b = if np <= w.cap then w.buf else Cursor.ensure(w, totalBytes)
							buffer.writeu8(b, p, id)
							writePrimAt(pOp, b, p + 1, a1)
							w.pos = np
							w.committed = np
							if statsOn then
								entry.sent += 1
								entry.sentBytes += payloadSz
							end
							if np >= flushTarget then
								flushCursor(state, nil, w, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					elseif entry.fixedSize1 ~= nil and entry.writeAt1 ~= nil and 1 + (entry.fixedSize1 :: number) <= limit then
						local payloadSz = entry.fixedSize1 :: number
						local totalBytes = 1 + payloadSz
						local wAt = entry.writeAt1 :: (b: buffer, pos: number, v: any) -> ()
						sendFn = function(a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local p = w.committed
							local np = p + totalBytes
							if np <= w.fastCap then
								local b = w.buf
								wAt(b, p + 1, a1)
								buffer.writeu8(b, p, id)
								w.pos = np
								w.committed = np
								if statsOn then
									entry.sent += 1
									entry.sentBytes += payloadSz
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							w.pos = p
							local b = if np <= w.cap then w.buf else Cursor.ensure(w, totalBytes)
							wAt(b, p + 1, a1)
							buffer.writeu8(b, p, id)
							if p > 0 and np > flushTarget then
								local msgBuf = buffer.create(totalBytes)
								buffer.copy(msgBuf, 0, b, p, totalBytes)
								w.pos = p
								flushCursor(state, nil, w, lossy)
								local nb = Cursor.ensure(w, totalBytes)
								buffer.copy(nb, 0, msgBuf, 0, totalBytes)
								np = totalBytes
							end
							w.pos = np
							w.committed = np
							if statsOn then
								entry.sent += 1
								entry.sentBytes += payloadSz
							end
							if np >= flushTarget then
								flushCursor(state, nil, w, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					else
						local write1 = entry.write1 :: (w: Writer, v: any) -> ()
						sendFn = function(a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local prev = w.committed
							local idEnd = prev + 1
							local b0 = if idEnd <= w.cap then w.buf else Cursor.ensure(w, 1)
							buffer.writeu8(b0, prev, id)
							w.pos = idEnd
							write1(w, a1)
							local np = w.pos
							local msgBytes = np - prev
							if msgBytes > limit then
								w.pos = prev
								error(`Ion: "{chName}" message ({msgBytes}B) exceeds {limit}B limit`, 2)
							end
							if prev > 0 and np > flushTarget then
								local msgBuf = buffer.create(msgBytes)
								buffer.copy(msgBuf, 0, w.buf, prev, msgBytes)
								w.pos = prev
								flushCursor(state, nil, w, lossy)
								local nb = Cursor.ensure(w, msgBytes)
								buffer.copy(nb, 0, msgBuf, 0, msgBytes)
								w.pos = msgBytes
								w.committed = msgBytes
							else
								w.committed = np
							end
							if statsOn then
								entry.sent += 1
								entry.sentBytes += msgBytes - 1
							end
							if w.committed >= flushTarget then
								flushCursor(state, nil, w, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					end
				else
					sendFn = function(a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
						if state.isServer then
							error(`Ion: "{chName}" can only be sent from client`, 3)
						end
						local w = getClientCursor(state, lossy)
						enqueue(state, entry, nil, w, a1, a2, a3, a4, a5, a6, a7, a8)
					end
				end
				return table.freeze({
					send = sendFn,
					sendMany = function(items: { any })
						if state.isServer then
							error(`Ion: "{chName}" can only be sent from client`, 3)
						end
						local w = getClientCursor(state, lossy)
						enqueueMany(state, entry, nil, w, items)
					end,
					on = makeListenerReg(entry, true),
					onAsync = makeListenerReg(entry, false),
					onBatch = makeBatchReg(entry),
				})
			else
				-- toClient channel
				local sendFn: (...any) -> ()
				local bcastFn: (...any) -> ()
				local peerMap: { [any]: Writer }? = if isServerSide then getPeerMap(state, lossy) else nil
				local bcastW: Writer? = if isServerSide then getBcastCursor(state, lossy) else nil

				if isServerSide and not entry.immediate and entry.headerBytes == 1 and entry.arity <= 1 then
					local bcastW = bcastW :: Writer
					local peerMap = peerMap :: { [any]: Writer }
					local cachedPlayer: any = nil
					local cachedPw: Writer? = nil
					local cachedGen = -1
					local cc: { () -> () }
					if state.clearCaches == nil then
						cc = {}
						state.clearCaches = cc
					else
						cc = state.clearCaches
					end
					table.insert(cc, function()
						cachedPlayer = nil
						cachedPw = nil
						cachedGen = -1
					end)

					local function getHotPeer(player: any): Writer?
						if activePeers ~= nil then
							if not activePeers[player] then
								return nil
							end
						elseif not isPlayerFn(player) then
							return nil
						end
						if player == cachedPlayer and cachedGen == state.peerGen and cachedPw ~= nil then
							return cachedPw
						end
						local pw = peerMap[player]
						if pw == nil then
							pw = Cursor.new(512, if lossy then UNRELIABLE_LIMIT - 1 else BATCH_FLUSH_TARGET - 1)
							peerMap[player] = pw
						end
						cachedPlayer = player
						cachedPw = pw
						cachedGen = state.peerGen
						return pw
					end

					if entry.arity == 0 then
						sendFn = function(player: Player)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local pw: Writer?
							if player == cachedPlayer and cachedGen == state.peerGen and cachedPw ~= nil then
								pw = cachedPw
							else
								pw = getHotPeer(player)
								if pw == nil then
									return
								end
							end
							local pw2 = pw :: Writer
							if bcastW.committed > 0 then
								flushCursor(state, nil, bcastW, lossy)
							end
							local p = pw2.committed
							local np = p + 1
							if np <= pw2.fastCap then
								buffer.writeu8(pw2.buf, p, id)
								pw2.pos = np
								pw2.committed = np
								if statsOn then
									entry.sent += 1
								end
								if lossy then
									if not state.hasPrivateU then
										state.hasPrivateU = true
									end
								else
									if not state.hasPrivateR then
										state.hasPrivateR = true
									end
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							if p > 0 and np > flushTarget then
								flushCursor(state, player, pw2, lossy)
								p = 0
								np = 1
							end
							pw2.pos = p
							local b = if np <= pw2.cap then pw2.buf else Cursor.ensure(pw2, 1)
							buffer.writeu8(b, p, id)
							pw2.pos = np
							pw2.committed = np
							if statsOn then
								entry.sent += 1
							end
							if np >= flushTarget then
								flushCursor(state, player, pw2, lossy)
							else
								if lossy then
									if not state.hasPrivateU then
										state.hasPrivateU = true
									end
								else
									if not state.hasPrivateR then
										state.hasPrivateR = true
									end
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
							end
						end
						bcastFn = function()
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							flushPrivate(state, lossy)
							local p = bcastW.committed
							local np = p + 1
							if np <= bcastW.fastCap then
								buffer.writeu8(bcastW.buf, p, id)
								bcastW.pos = np
								bcastW.committed = np
								if statsOn then
									entry.sent += #state.bridge.players()
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							if p > 0 and np > flushTarget then
								flushCursor(state, nil, bcastW, lossy)
								p = 0
								np = 1
							end
							bcastW.pos = p
							local b = if np <= bcastW.cap then bcastW.buf else Cursor.ensure(bcastW, 1)
							buffer.writeu8(b, p, id)
							bcastW.pos = np
							bcastW.committed = np
							if statsOn then
								entry.sent += #state.bridge.players()
							end
							if np >= flushTarget then
								flushCursor(state, nil, bcastW, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					elseif entry.primOp > 0 and not validate then
						local pOp = entry.primOp
						local payloadSz = entry.fixedSize1 :: number
						local totalBytes = 1 + payloadSz
						sendFn = function(player: Player, a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local pw: Writer?
							if player == cachedPlayer and cachedGen == state.peerGen and cachedPw ~= nil then
								pw = cachedPw
							else
								pw = getHotPeer(player)
								if pw == nil then
									return
								end
							end
							local pw2 = pw :: Writer
							if bcastW.committed > 0 then
								flushCursor(state, nil, bcastW, lossy)
							end
							local p = pw2.committed
							local np = p + totalBytes
							if np <= pw2.fastCap then
								local b = pw2.buf
								buffer.writeu8(b, p, id)
								if pOp == 1 then
									buffer.writeu8(b, p + 1, a1)
								elseif pOp == 2 then
									buffer.writeu16(b, p + 1, a1)
								elseif pOp == 3 then
									buffer.writeu32(b, p + 1, a1)
								elseif pOp == 7 then
									buffer.writef32(b, p + 1, a1)
								elseif pOp == 11 then
									buffer.writeu8(b, p + 1, if a1 then 1 else 0)
								else
									writePrimAt(pOp, b, p + 1, a1)
								end
								pw2.pos = np
								pw2.committed = np
								if statsOn then
									entry.sent += 1
									entry.sentBytes += payloadSz
								end
								if lossy then
									if not state.hasPrivateU then
										state.hasPrivateU = true
									end
								else
									if not state.hasPrivateR then
										state.hasPrivateR = true
									end
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							if p > 0 and np > flushTarget then
								flushCursor(state, player, pw2, lossy)
								p = 0
								np = totalBytes
							end
							pw2.pos = p
							local b = if np <= pw2.cap then pw2.buf else Cursor.ensure(pw2, totalBytes)
							buffer.writeu8(b, p, id)
							writePrimAt(pOp, b, p + 1, a1)
							pw2.pos = np
							pw2.committed = np
							if statsOn then
								entry.sent += 1
								entry.sentBytes += payloadSz
							end
							if np >= flushTarget then
								flushCursor(state, player, pw2, lossy)
							else
								if lossy then
									if not state.hasPrivateU then
										state.hasPrivateU = true
									end
								else
									if not state.hasPrivateR then
										state.hasPrivateR = true
									end
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
							end
						end
						bcastFn = function(a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							flushPrivate(state, lossy)
							local p = bcastW.committed
							local np = p + totalBytes
							if np <= bcastW.fastCap then
								local b = bcastW.buf
								buffer.writeu8(b, p, id)
								if pOp == 1 then
									buffer.writeu8(b, p + 1, a1)
								elseif pOp == 2 then
									buffer.writeu16(b, p + 1, a1)
								elseif pOp == 3 then
									buffer.writeu32(b, p + 1, a1)
								elseif pOp == 7 then
									buffer.writef32(b, p + 1, a1)
								elseif pOp == 11 then
									buffer.writeu8(b, p + 1, if a1 then 1 else 0)
								else
									writePrimAt(pOp, b, p + 1, a1)
								end
								bcastW.pos = np
								bcastW.committed = np
								if statsOn then
									local nRecip = #state.bridge.players()
									entry.sent += nRecip
									entry.sentBytes += payloadSz * nRecip
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							if p > 0 and np > flushTarget then
								flushCursor(state, nil, bcastW, lossy)
								p = 0
								np = totalBytes
							end
							bcastW.pos = p
							local b = if np <= bcastW.cap then bcastW.buf else Cursor.ensure(bcastW, totalBytes)
							buffer.writeu8(b, p, id)
							writePrimAt(pOp, b, p + 1, a1)
							bcastW.pos = np
							bcastW.committed = np
							if statsOn then
								local nRecip = #state.bridge.players()
								entry.sent += nRecip
								entry.sentBytes += payloadSz * nRecip
							end
							if np >= flushTarget then
								flushCursor(state, nil, bcastW, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					elseif entry.fixedSize1 ~= nil and entry.writeAt1 ~= nil and 1 + (entry.fixedSize1 :: number) <= limit then
						local payloadSz = entry.fixedSize1 :: number
						local totalBytes = 1 + payloadSz
						local wAt = entry.writeAt1 :: (b: buffer, pos: number, v: any) -> ()
						sendFn = function(player: Player, a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local pw: Writer?
							if player == cachedPlayer and cachedGen == state.peerGen and cachedPw ~= nil then
								pw = cachedPw
							else
								pw = getHotPeer(player)
								if pw == nil then
									return
								end
							end
							local pw2 = pw :: Writer
							if bcastW.committed > 0 then
								flushCursor(state, nil, bcastW, lossy)
							end
							local p = pw2.committed
							local np = p + totalBytes
							if np <= pw2.fastCap then
								local b = pw2.buf
								wAt(b, p + 1, a1)
								buffer.writeu8(b, p, id)
								pw2.pos = np
								pw2.committed = np
								if statsOn then
									entry.sent += 1
									entry.sentBytes += payloadSz
								end
								if lossy then
									if not state.hasPrivateU then
										state.hasPrivateU = true
									end
								else
									if not state.hasPrivateR then
										state.hasPrivateR = true
									end
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							pw2.pos = p
							local b = if np <= pw2.cap then pw2.buf else Cursor.ensure(pw2, totalBytes)
							wAt(b, p + 1, a1)
							buffer.writeu8(b, p, id)
							if p > 0 and np > flushTarget then
								local msgBuf = buffer.create(totalBytes)
								buffer.copy(msgBuf, 0, b, p, totalBytes)
								pw2.pos = p
								flushCursor(state, player, pw2, lossy)
								local nb = Cursor.ensure(pw2, totalBytes)
								buffer.copy(nb, 0, msgBuf, 0, totalBytes)
								np = totalBytes
							end
							pw2.pos = np
							pw2.committed = np
							if statsOn then
								entry.sent += 1
								entry.sentBytes += payloadSz
							end
							if np >= flushTarget then
								flushCursor(state, player, pw2, lossy)
							else
								if lossy then
									state.hasPrivateU = true
								else
									state.hasPrivateR = true
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
							end
						end
						bcastFn = function(a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							flushPrivate(state, lossy)
							local p = bcastW.committed
							local np = p + totalBytes
							if np <= bcastW.fastCap then
								local b = bcastW.buf
								wAt(b, p + 1, a1)
								buffer.writeu8(b, p, id)
								bcastW.pos = np
								bcastW.committed = np
								if statsOn then
									local nRecip = #state.bridge.players()
									entry.sent += nRecip
									entry.sentBytes += payloadSz * nRecip
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
								return
							end
							bcastW.pos = p
							local b = if np <= bcastW.cap then bcastW.buf else Cursor.ensure(bcastW, totalBytes)
							wAt(b, p + 1, a1)
							buffer.writeu8(b, p, id)
							if p > 0 and np > flushTarget then
								local msgBuf = buffer.create(totalBytes)
								buffer.copy(msgBuf, 0, b, p, totalBytes)
								bcastW.pos = p
								flushCursor(state, nil, bcastW, lossy)
								local nb = Cursor.ensure(bcastW, totalBytes)
								buffer.copy(nb, 0, msgBuf, 0, totalBytes)
								np = totalBytes
							end
							bcastW.pos = np
							bcastW.committed = np
							if statsOn then
								local nRecip = #state.bridge.players()
								entry.sent += nRecip
								entry.sentBytes += payloadSz * nRecip
							end
							if np >= flushTarget then
								flushCursor(state, nil, bcastW, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					else
						local write1 = entry.write1 :: (w: Writer, v: any) -> ()
						sendFn = function(player: Player, a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							local pw: Writer?
							if player == cachedPlayer and cachedGen == state.peerGen and cachedPw ~= nil then
								pw = cachedPw
							else
								pw = getHotPeer(player)
								if pw == nil then
									return
								end
							end
							local pw2 = pw :: Writer
							if bcastW.committed > 0 then
								flushCursor(state, nil, bcastW, lossy)
							end
							local prev = pw2.committed
							local idEnd = prev + 1
							local b0 = if idEnd <= pw2.cap then pw2.buf else Cursor.ensure(pw2, 1)
							buffer.writeu8(b0, prev, id)
							pw2.pos = idEnd
							write1(pw2, a1)
							local np = pw2.pos
							local msgBytes = np - prev
							if msgBytes > limit then
								pw2.pos = prev
								error(`Ion: "{chName}" message ({msgBytes}B) exceeds {limit}B limit`, 2)
							end
							if prev > 0 and np > flushTarget then
								local msgBuf = buffer.create(msgBytes)
								buffer.copy(msgBuf, 0, pw2.buf, prev, msgBytes)
								pw2.pos = prev
								flushCursor(state, player, pw2, lossy)
								local nb = Cursor.ensure(pw2, msgBytes)
								buffer.copy(nb, 0, msgBuf, 0, msgBytes)
								pw2.pos = msgBytes
								pw2.committed = msgBytes
							else
								pw2.committed = np
							end
							if statsOn then
								entry.sent += 1
								entry.sentBytes += msgBytes - 1
							end
							if pw2.committed >= flushTarget then
								flushCursor(state, player, pw2, lossy)
							else
								if lossy then
									if not state.hasPrivateU then
										state.hasPrivateU = true
									end
								else
									if not state.hasPrivateR then
										state.hasPrivateR = true
									end
								end
								if not state.dirty then
									state.dirty = true
									if wake then
										wake()
									end
								end
							end
						end
						bcastFn = function(a1: any)
							if state.closed then
								error(`Ion: network "{state.name}" is destroyed`, 2)
							end
							flushPrivate(state, lossy)
							local prev = bcastW.committed
							local idEnd = prev + 1
							local b0 = if idEnd <= bcastW.cap then bcastW.buf else Cursor.ensure(bcastW, 1)
							buffer.writeu8(b0, prev, id)
							bcastW.pos = idEnd
							write1(bcastW, a1)
							local np = bcastW.pos
							local msgBytes = np - prev
							if msgBytes > limit then
								bcastW.pos = prev
								error(`Ion: "{chName}" message ({msgBytes}B) exceeds {limit}B limit`, 2)
							end
							if prev > 0 and np > flushTarget then
								local msgBuf = buffer.create(msgBytes)
								buffer.copy(msgBuf, 0, bcastW.buf, prev, msgBytes)
								bcastW.pos = prev
								flushCursor(state, nil, bcastW, lossy)
								local nb = Cursor.ensure(bcastW, msgBytes)
								buffer.copy(nb, 0, msgBuf, 0, msgBytes)
								bcastW.pos = msgBytes
								bcastW.committed = msgBytes
							else
								bcastW.committed = np
							end
							if statsOn then
								local nRecip = #state.bridge.players()
								entry.sent += nRecip
								entry.sentBytes += (msgBytes - 1) * nRecip
							end
							if bcastW.committed >= flushTarget then
								flushCursor(state, nil, bcastW, lossy)
							elseif not state.dirty then
								state.dirty = true
								if wake then
									wake()
								end
							end
						end
					end
				else
					sendFn = function(player: Player, a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
						if state.closed then
							error(`Ion: network "{state.name}" is destroyed`, 3)
						end
						if not state.isServer then
							error(`Ion: "{chName}" can only be sent from server`, 3)
						end
						if activePeers ~= nil then
							if not activePeers[player] then
								return
							end
						elseif not isPlayerFn(player) then
							return
						end
						local w = getPeerCursor(state, player, lossy)
						enqueue(state, entry, player, w, a1, a2, a3, a4, a5, a6, a7, a8)
					end
					bcastFn = function(a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
						if not state.isServer then
							error(`Ion: "{chName}" can only be broadcast from server`, 3)
						end
						enqueue(state, entry, nil, bcastW or getBcastCursor(state, lossy), a1, a2, a3, a4, a5, a6, a7, a8)
					end
				end

				local function sendListFn(players: { Player }, a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
					if not state.isServer then
						error(`Ion: "{chName}" can only be sent from server`, 3)
					end
					if state.closed then
						error(`Ion: network "{state.name}" is destroyed`, 3)
					end
					local nPlayers = #players
					if nPlayers == 0 then
						return
					end
					-- Serialize ONCE into SHARED_IMM_CURSOR, then copy/send to every valid player
					local imm = SHARED_IMM_CURSOR
					imm.pos = 0
					imm.committed = 0
					local total = writeArgsInto(entry, imm, a1, a2, a3, a4, a5, a6, a7, a8)
					if total > limit then
						imm.pos = 0
						error(`Ion: "{chName}" message ({total}B) exceeds {limit}B limit`, 3)
					end
					imm.committed = total
					if entry.immediate then
						local out = Cursor.finish(imm)
						local sentCount = 0
						local peersMap = activePeers
						local sendFnRoute = if entry.parallel and state.bridge.sendParallel ~= nil then state.bridge.sendParallel else state.bridge.send
						for i = 1, nPlayers do
							local p = players[i]
							local okPeer = if peersMap ~= nil then peersMap[p] == true else isPlayerFn(p)
							if okPeer then
								sendFnRoute(p, out, lossy)
								sentCount += 1
							end
						end
						if statsOn then
							entry.sent += sentCount
							entry.sentBytes += (total - entry.headerBytes) * sentCount
						end
						return
					end
					flushBroadcast(state, lossy)
					local srcBuf = imm.buf
					local sentCount = 0
					local anyQueued = false
					local peersMap = activePeers
					local peerMap = getPeerMap(state, lossy)
					local fastLim = flushTarget - 1
					for i = 1, nPlayers do
						local p = players[i]
						local okPeer = if peersMap ~= nil then peersMap[p] == true else isPlayerFn(p)
						if okPeer then
							local pw = peerMap[p]
							if pw == nil then
								pw = Cursor.new(512, fastLim)
								peerMap[p] = pw
							end
							local pPos = pw.committed
							if pPos > 0 and pPos + total > flushTarget then
								flushCursor(state, p, pw, lossy)
								pPos = 0
							end
							pw.pos = pPos
							local dst = if pPos + total <= pw.cap then pw.buf else Cursor.ensure(pw, total)
							buffer.copy(dst, pPos, srcBuf, 0, total)
							local np = pPos + total
							pw.pos = np
							pw.committed = np
							if np >= flushTarget then
								flushCursor(state, p, pw, lossy)
							else
								anyQueued = true
							end
							sentCount += 1
						end
					end
					if anyQueued then
						if lossy then
							state.hasPrivateU = true
						else
							state.hasPrivateR = true
						end
						if not state.dirty then
							state.dirty = true
							if wake ~= nil then
								wake()
							end
						end
					end
					if statsOn then
						entry.sent += sentCount
						entry.sentBytes += (total - entry.headerBytes) * sentCount
					end
				end

				return table.freeze({
					send = sendFn,
					broadcast = bcastFn,
					sendList = sendListFn,
					sendExcept = function(excluded: Player, a1: any, a2: any, a3: any, a4: any, a5: any, a6: any, a7: any, a8: any)
						if state.closed then
							error(`Ion: network "{state.name}" is destroyed`, 3)
						end
						if not state.isServer then
							error(`Ion: "{chName}" can only be sent from server`, 3)
						end
						local all = state.bridge.players()
						local list = table.create(#all) :: { Player }
						local n = 0
						for i = 1, #all do
							local p = all[i]
							if p ~= excluded then
								n += 1
								list[n] = p
							end
						end
						if n > 0 then
							sendListFn(list, a1, a2, a3, a4, a5, a6, a7, a8)
						end
					end,
					sendMany = function(player: Player, items: { any })
						if state.closed then
							error(`Ion: network "{state.name}" is destroyed`, 3)
						end
						if not state.isServer then
							error(`Ion: "{chName}" can only be sent from server`, 3)
						end
						if activePeers ~= nil then
							if not activePeers[player] then
								return
							end
						elseif not isPlayerFn(player) then
							return
						end
						local w = getPeerCursor(state, player, lossy)
						enqueueMany(state, entry, player, w, items)
					end,
					broadcastMany = function(items: { any })
						if state.closed then
							error(`Ion: network "{state.name}" is destroyed`, 3)
						end
						if not state.isServer then
							error(`Ion: "{chName}" can only be broadcast from server`, 3)
						end
						enqueueMany(state, entry, nil, bcastW or getBcastCursor(state, lossy), items)
					end,
					on = makeListenerReg(entry, true),
					onAsync = makeListenerReg(entry, false),
					onBatch = makeBatchReg(entry),
					onView = function(fn: (number, any) -> ())
						if state.closed then
							error(`Ion: network "{state.name}" is destroyed`, 3)
						end
						if state.isServer then
							error(`Ion: "{chName}" can only be listened on client`, 3)
						end
						if type(fn) ~= "function" then
							error(`Ion: expected listener function on "{chName}"`, 3)
						end
						local cur = entry.viewList
						local nextList: { (number, any) -> () } = if cur ~= nil then table.clone(cur) else {}
						table.insert(nextList, fn)
						entry.viewList = nextList
						local active = true
						return table.freeze({
							Disconnect = function()
								if not active then
									return
								end
								active = false
								local curNow = entry.viewList
								local idx = if curNow ~= nil then table.find(curNow, fn) else nil
								if idx ~= nil and curNow ~= nil then
									local pruned = table.clone(curNow)
									table.remove(pruned, idx)
									entry.viewList = if #pruned > 0 then pruned else nil
								end
							end,
						})
					end,
				})
			end
		else
			-- RPC channel
			return table.freeze({
				call = function(req: any, callTimeout: number?): any
					if state.closed then
						error(`Ion: network "{state.name}" is destroyed`, 3)
					end
					if state.isServer then
						error(`Ion: RPC "{chName}" can only be called from client`, 3)
					end
					local pendingMap: { [number]: PendingRpc }
					if state.pendingRpc == nil then
						pendingMap = {}
						state.pendingRpc = pendingMap
					else
						pendingMap = state.pendingRpc
					end
					local qid = state.nextQid
					state.nextQid = (qid + 1) % 65536
					if pendingMap[qid] ~= nil then
						error("Ion: RPC queue exhausted", 3)
					end
					local w = SHARED_IMM_CURSOR
					w.pos = 0
					w.committed = 0
					writeEventId(w, entry.id, entry.headerBytes)
					local hb = Cursor.ensure(w, 2)
					buffer.writeu16(hb, w.pos, qid)
					w.pos += 2
					local ok, err = pcall(entry.reqWrite :: any, w, req)
					if not ok then
						w.pos = 0
						w.committed = 0
						error(err, 3)
					end
					if w.pos > RELIABLE_LIMIT then
						w.pos = 0
						w.committed = 0
						error(`Ion: RPC "{chName}" request exceeds 65536B`, 3)
					end
					w.committed = w.pos
					local out = Cursor.finish(w)
					local co = coroutine.running()
					local timer: thread? = nil
					local t = callTimeout or 10
					if t > 0 and task and task.delay then
						timer = task.delay(t, function()
							local pend = pendingMap[qid]
							if pend ~= nil then
								(pendingMap :: { [number]: PendingRpc? })[qid] = nil
								resumeThread(pend.thread, false, `Ion: RPC "{chName}" timed out after {t}s`)
							end
						end)
					end
					pendingMap[qid] = { thread = co, timer = timer, channelId = entry.id }
					if statsOn then
						entry.sent += 1
						entry.sentBytes += buffer.len(out) - entry.headerBytes
					end
					state.bridge.send(nil, out, false)
					local replyOk, replyVal = coroutine.yield()
					if not replyOk then
						error(replyVal, 2)
					end
					return replyVal
				end,
				handle = function(fn: (Player, any) -> any)
					if state.closed then
						error(`Ion: network "{state.name}" is destroyed`, 3)
					end
					if not state.isServer then
						error(`Ion: RPC "{chName}" can only be handled on server`, 3)
					end
					local tok = {}
					entry.rpcHandler = fn
					entry.rpcToken = tok
					local disconnected = false
					return table.freeze({
						Disconnect = function()
							if disconnected then
								return
							end
							disconnected = true
							if entry.rpcToken == tok then
								entry.rpcHandler = nil
								entry.rpcToken = nil
							end
						end,
					})
				end,
			})
		end
	end

	controller.flush = function()
		if not state.dirty or state.closed then
			return
		end
		flushAll(state)
	end

	controller.sendRaw = function(player: Player?, raw: buffer, unreliable: boolean?, parallel: boolean?)
		if state.closed then
			error(`Ion: network "{state.name}" is destroyed`, 3)
		end
		local lossy = unreliable == true
		if parallel == true then
			if type(raw) ~= "buffer" then
				error(`Ion: expected buffer for raw send, got {typeof(raw)}`, 3)
			end
			local msgBytes = buffer.len(raw)
			if msgBytes == 0 then
				return
			end
			local maxBytes = if lossy then UNRELIABLE_LIMIT else RELIABLE_LIMIT
			if msgBytes > maxBytes then
				error(`Ion: raw frame ({msgBytes}B) exceeds {maxBytes}B limit`, 3)
			end
			local sendPar = bridge.sendParallel or bridge.send
			if state.isServer then
				if player ~= nil then
					if activePeers ~= nil then
						if not activePeers[player] then
							return
						end
					elseif not isPlayerFn(player) then
						return
					end
				end
				sendPar(player, raw, lossy)
			else
				sendPar(nil, raw, lossy)
			end
			return
		end
		if state.isServer then
			if player == nil then
				enqueueRawFrame(state, nil, getBcastCursor(state, lossy), raw, lossy)
				return
			end
			if activePeers ~= nil then
				if not activePeers[player] then
					return
				end
			elseif not isPlayerFn(player) then
				return
			end
			local w = getPeerCursor(state, player, lossy)
			enqueueRawFrame(state, player, w, raw, lossy)
		else
			enqueueRawFrame(state, nil, getClientCursor(state, lossy), raw, lossy)
		end
	end

	controller.broadcastRaw = function(raw: buffer, unreliable: boolean?, parallel: boolean?)
		if state.closed then
			error(`Ion: network "{state.name}" is destroyed`, 3)
		end
		if not state.isServer then
			error(`Ion: broadcastRaw can only be called from server`, 3)
		end
		local lossy = unreliable == true
		if parallel == true then
			if type(raw) ~= "buffer" then
				error(`Ion: expected buffer for raw send, got {typeof(raw)}`, 3)
			end
			local msgBytes = buffer.len(raw)
			if msgBytes == 0 then
				return
			end
			local maxBytes = if lossy then UNRELIABLE_LIMIT else RELIABLE_LIMIT
			if msgBytes > maxBytes then
				error(`Ion: raw frame ({msgBytes}B) exceeds {maxBytes}B limit`, 3)
			end
			local sendPar = bridge.sendParallel or bridge.send
			sendPar(nil, raw, lossy)
			return
		end
		enqueueRawFrame(state, nil, getBcastCursor(state, lossy), raw, lossy)
	end

	controller.stats = function(): { [string]: EventStats }
		local out: { [string]: EventStats } = {}
		for chName, entry in entriesByName do
			out[chName] = {
				sent = entry.sent,
				received = entry.received,
				sentBytes = entry.sentBytes,
				receivedBytes = entry.receivedBytes,
			}
		end
		return out
	end

	controller.destroy = function()
		if state.closed then
			return
		end
		state.closed = true
		local pending: { [number]: PendingRpc }? = nil
		if state.pendingRpc ~= nil then
			pending = table.clone(state.pendingRpc)
			table.clear(state.pendingRpc)
		end
		for _, entry in entriesByName do
			entry.syncList = nil
			entry.asyncList = nil
			entry.sync1 = nil
			entry.deliver = nil
			entry.batchList = nil
			entry.viewList = nil
			entry.rpcHandler = nil
			entry.rpcToken = nil
		end
		if state.inflightRpc ~= nil then
			table.clear(state.inflightRpc)
			state.inflightRpc = nil
		end
		if state.clearCaches ~= nil then
			for i = 1, #state.clearCaches do
				state.clearCaches[i]()
			end
			table.clear(state.clearCaches)
		end
		if state.peerR ~= nil then
			table.clear(state.peerR)
			state.peerR = nil
		end
		if state.peerU ~= nil then
			table.clear(state.peerU)
			state.peerU = nil
		end
		state.clientR = nil
		state.clientU = nil
		state.bcastR = nil
		state.bcastU = nil
		state.dirty = false
		local closeOk, closeErr = pcall(state.bridge.close)
		if pending ~= nil then
			for _, pend in pending do
				if pend.timer ~= nil and task and task.cancel then
					pcall(task.cancel, pend.timer)
				end
				pcall(resumeThread, pend.thread, false, `Ion: network "{state.name}" destroyed`)
			end
		end
		if not closeOk then
			reportError(closeErr)
		end
	end

	return setmetatable(controller, {
		__index = function(self: { [string]: any }, k: any): any
			if type(k) == "string" then
				local ch = buildChannel(k)
				if ch ~= nil then
					rawset(self, k, ch)
				end
				return ch
			end
			return nil
		end,
		__newindex = function()
			error("attempt to modify a readonly table", 2)
		end,
		__iter = function(self: { [string]: any })
			for _, chName in names do
				if rawget(self, chName) == nil then
					local ch = buildChannel(chName)
					if ch ~= nil then
						rawset(self, chName, ch)
					end
				end
			end
			return next, self
		end,
	})
end

return table.freeze(Network)
