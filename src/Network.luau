--!strict
--!native
--!optimize 2
local RELIABLE, UNRELIABLE, BATCH_TARGET, BROADCAST = 65536, 960, 8192, {}
-- Each client has one outbound peer. Keep its queue in the array part.
local CLIENT_QUEUE = 1
type Fields = { [string]: number }
type Counter = {
	predictionHits: number,
	predictionMisses: number,
	sent: number,
	received: number,
	sentBytes: number,
	receivedBytes: number,
	fields: Fields,
}
type Batch = {
	data: buffer,
	bytes: number,
	capacity: number,
	copies: number?,
	sample: string?,
	repeatLimit: number?,
}
type Queues = { [unknown]: Batch }
type FieldPlan = {
	base: number,
	stride: number,
	fixed: Fields,
	row: Fields,
	vectors: { [string]: boolean },
}
type Writer = (buffer, number, unknown, string?) -> number
type Handler = (...any) -> ()
type Slot = {
	fn: Handler?,
}
type Subscribers = {
	listeners: { Slot },
	single: Handler?,
	published: boolean?,
	batchParent: Entry?,
}
type Pending = {
	thread: thread,
	entry: Query,
	done: boolean?,
	ok: boolean?,
	res: unknown,
	timer: thread?,
}
type Query = {
	owner: State,
	counter: Counter,
	name: string,
	header: number,
	id: number,
	reqCodec: Codec,
	resCodec: Codec,
	queryHandler: ((unknown, unknown) -> unknown)?,
}
type Transport = {
	server: boolean,
	players: () -> { Player },
	broadcastAtFlush: boolean?,
	isPlayer: (unknown) -> boolean,
	send: (unknown, buffer, boolean) -> (),
	dispatch: (Handler, ...any) -> (),
	close: () -> (),
	wake: (() -> ())?,
	onLeave: (((Player) -> ()) -> ())?,
	inspect: (((boolean) -> (number, { [string]: Counter })) -> ())?,
}
type State = {
	name: string,
	closed: boolean,
	io: Transport,
	profile: boolean,
	adaptive: boolean,
	batch: boolean,
	sync: boolean,
	pooled: boolean,
	runs: boolean,
	hasObs: boolean,
	flushGen: number,
	generation: number,
	predict: boolean,
	fusion: ("dense" | "predict")?,
	reliable: Queues,
	unreliable: Queues,
	spareR: Batch?,
	spareU: Batch?,
	previous: string?,
	refs: number,
	sizes: { [unknown]: number },
	lossySizes: { [unknown]: number },
	incoming: { [unknown]: {
		id: number,
		value: unknown,
		width: number,
		left: number,
	} },
	smallSeen: { [Player]: boolean }?,
	listSeen: { [Player]: boolean }?,
	pendingQ: { [number]: Pending },
	nextQid: number,
	ids: { [number]: Entry },
}
-- Compiled capabilities depend on the schema and the selected writer policy.
type Codec = {
	signature: string,
	size: number?,
	measure: (unknown, string, ((string, number) -> ())?) -> number,
	write: Writer,
	read: (buffer, number) -> (any, number),
	prepare: ((unknown, string, nil) -> buffer)?,
	byteCount: (unknown, string) -> number,
	writeChecked: Writer?,
	writeTypes: Writer?,
	writeBulk: ((buffer, number, { unknown }, number, number) -> ())?,
	writeBulkChecked: ((buffer, number, { unknown }, number, number) -> boolean)?,
	writeDense: ((buffer, { unknown }, number) -> ())?,
	predict: (({ unknown }, number) -> buffer?)?,
	plausible: (({ unknown }, number) -> boolean)?,
	uniformValue: ((unknown) -> unknown)?,
	samePayload: ((unknown, unknown, unknown) -> boolean)?,
	readBatch: ((buffer, number, number) -> { any }?)?,
	toView: ((unknown) -> unknown)?,
	[string]: any,
}
type Entry = Subscribers & {
	owner: State,
	codec: Codec,
	name: string,
	id: number,
	header: number,
	counter: Counter,
	direction: "serverToClient" | "clientToServer",
	lossy: boolean,
	visit: boolean,
	runs: boolean?,
	inbound: boolean?,
	writer: Writer?,
	stride: number?,
	frameBytes: number?,
	readInteger: ((buffer, number) -> number)?,
	isFrame: ((buffer, number) -> boolean)?,
	observers: Subscribers?,
	parallelWorkers: number?,
	plan: FieldPlan | false | nil,
	layout: { [number]: Entry }?,
	scan: ((buffer, number, number, number, number) -> boolean)?,
	readRun: ((buffer, number, number, number) -> ({ any }, number))?,
	fieldHandler: Handler?,
	columnHandler: Handler?,
	viewHandler: Handler?,
	[string]: any,
}
type ControllerState = {
	_state: State,
}
local Channel, QueryChannel, Controller, Network = {}, {}, {}, {}

local function newCounter(): Counter
	return {
		predictionHits = 0,
		predictionMisses = 0,
		sent = 0,
		received = 0,
		sentBytes = 0,
		receivedBytes = 0,
		fields = {},
	}
end

local function planFor(entry: Entry): FieldPlan | false
	if entry.plan ~= nil then
		return entry.plan
	end
	local plan: FieldPlan = {
		base = 0,
		stride = 0,
		fixed = {},
		row = {},
		vectors = {},
	}
	local function visitLayout(codec: Codec, path: string, repeated: boolean, scale: number): boolean
		local shape = codec._shape
		if shape and shape.fields then
			for fieldName, childCodec in shape.fields do
				if not visitLayout(childCodec, path .. "." .. fieldName, repeated, scale) then
					return false
				end
			end
		elseif shape and shape.exact then
			return visitLayout(shape.element, path .. "[]", repeated, scale * shape.limit)
		elseif codec.size then
			local target = if repeated then plan.row else plan.fixed
			target[path] = (target[path] or 0) + codec.size * scale
			if repeated then
				plan.stride += codec.size * scale
			else
				plan.base += codec.size * scale
			end
			if codec.signature == "vector3" then
				plan.vectors[path] = true
			end
		elseif repeated or plan.stride > 0 then
			return false
		else
			local prefix = if shape and shape.prefix then shape.prefix else 2
			plan.fixed[path .. ".length"] = (plan.fixed[path .. ".length"] or 0) + prefix
			plan.base += prefix
			if shape and shape.element and shape.element.size then
				return visitLayout(shape.element, path .. "[]", true, scale)
			elseif string.match(codec.signature, "^string%(") or string.match(codec.signature, "^native%(") or string.match(codec.signature, "^bytes%(") then
				plan.row[path], plan.stride = 1, 1
			else
				return false
			end
		end
		return true
	end
	local result = if visitLayout(entry.codec, entry.name, false, 1) then plan else false
	entry.plan = result
	return result
end

local function breakdown(entry: Entry, stats: Counter): Fields
	local plan = planFor(entry)
	if not plan then
		return table.clone(stats.fields)
	end
	local fields: Fields, count = {}, stats.sent + stats.received
	if count > 0 then
		for path, width in plan.fixed do
			fields[path] = width * count
		end
		if plan.stride > 0 then
			local rowCount = (stats.sentBytes + stats.receivedBytes - plan.base * count) / plan.stride
			for path, width in plan.row do
				fields[path] = (fields[path] or 0) + width * rowCount
			end
		end
	end
	return fields
end

local function accumulate(counter: Counter, fields: Fields?, count: number)
	if fields then
		for key, bytes in fields do
			counter.fields[key] = (counter.fields[key] or 0) + bytes * count
		end
	end
end

local function measurePayload(entry: Entry, value: unknown): (number, Fields?)
	if not entry.visit then
		return entry.codec.measure(value, entry.name), nil
	end
	local fields: Fields = {}
	return entry.codec.measure(value, entry.name, function(path: string, bytes: number)
		fields[path] = (fields[path] or 0) + bytes
	end), fields
end

local function trim(batch: Batch): buffer
	if buffer.len(batch.data) == batch.bytes then
		return batch.data
	end
	local output = buffer.create(batch.bytes)
	buffer.copy(output, 0, batch.data, 0, batch.bytes)
	return output
end

local function recycle(state: State, batch: Batch, lossy: boolean, sent: buffer?)
	if buffer.len(batch.data) <= BATCH_TARGET and batch.data ~= sent then
		batch.bytes = 0
		if lossy then
			state.spareU = batch
		else
			state.spareR = batch
		end
	end
end

local function materializeBroadcast(state: State, lossy: boolean)
	local queues: Queues = if lossy then state.unreliable else state.reliable
	local batch = queues[BROADCAST]
	if not batch then
		return
	end
	queues[BROADCAST] = nil
	if batch.bytes == 0 then
		return
	end
	local frame = trim(batch)
	local shape: Batch = {
		data = frame,
		bytes = batch.bytes,
		capacity = 0,
	}
	for _, player in state.io.players() do
		queues[player] = shape
	end
	recycle(state, batch, lossy, frame)
end

local function drain(state: State, queues: Queues, key: unknown, lossy: boolean)
	local batch = queues[key]
	if not batch then
		return
	end
	queues[key] = nil
	if batch.bytes == 0 then
		return
	end
	if key == BROADCAST then
		local data = trim(batch)
		-- Private sends detach the shared queue before appending. A remaining
		-- broadcast has one identical frame for everyone at flush time.
		if state.io.broadcastAtFlush then
			state.io.send(nil, data, lossy)
		else
			for _, player in state.io.players() do
				if state.io.isPlayer(player) then
					state.io.send(player, data, lossy)
				end
			end
		end
		recycle(state, batch, lossy, data)
		return
	end
	local peer = if state.io.server then key else nil
	if peer and not state.io.isPlayer(peer) then
		return
	end
	local data = batch.data
	if batch.copies then
		if not peer and state.previous == batch.sample and state.refs < 63 then
			data = buffer.create(5)
			buffer.writeu8(data, 4, buffer.readu8(batch.data, 0))
			state.refs += 1
		else
			data = buffer.create(batch.bytes + 3)
			buffer.copy(data, 3, batch.data, 0, batch.bytes)
			if not peer then
				state.previous = if batch.bytes <= 4096 then batch.sample else nil
				state.refs = 0
			end
		end
		buffer.writeu16(data, 1, batch.copies)
		batch.copies, batch.sample = nil, nil
		recycle(state, batch, false, data)
	elseif buffer.len(data) ~= batch.bytes then
		data = buffer.create(batch.bytes)
		buffer.copy(data, 0, batch.data, 0, batch.bytes)
		if state.adaptive then
			(if lossy then state.lossySizes else state.sizes)[key] = math.min(1024, batch.bytes)
		else
			recycle(state, batch, lossy, data)
		end
	end
	batch.sample = nil
	state.io.send(peer, data, lossy)
end

local function reserve(state: State, peer: unknown, size: number, lossy: boolean): Batch
	local queues: Queues, limit = if lossy then state.unreliable else state.reliable, if lossy then UNRELIABLE else BATCH_TARGET
	if peer and peer ~= BROADCAST and queues[BROADCAST] then
		materializeBroadcast(state, lossy)
	end
	local key = peer or CLIENT_QUEUE
	local batch: Batch? = queues[key]
	if batch and (batch.copies or batch.bytes + size > limit) then
		-- A different channel may still cache this peer's old batch.
		state.flushGen += 1
		drain(state, queues, key, lossy)
		batch = nil
	end
	if not batch then
		if key == BROADCAST then
			state.flushGen += 1
		end
		if state.io.wake then
			state.io.wake()
		end
		if state.adaptive and key ~= BROADCAST then
			local hint = (if lossy then state.lossySizes else state.sizes)[key]
			local capacity = if hint and hint > size then hint else size
			local exactBatch: Batch = {
				data = buffer.create(capacity),
				bytes = 0,
				capacity = capacity,
			}
			queues[key] = exactBatch
			return exactBatch
		end
		batch = if lossy then state.spareU else state.spareR
		if batch then
			if lossy then
				state.spareU = nil
			else
				state.spareR = nil
			end
		else
			-- A lone send can hand its buffer straight to the transport. Grow on the second write.
			local fresh: Batch = {
				data = buffer.create(size),
				bytes = 0,
				capacity = size,
			}
			queues[key] = fresh
			return fresh
		end
		queues[key] = batch
	elseif batch.capacity == 0 then
		local capacity = math.max(256, batch.bytes + size)
		local copyBuffer = buffer.create(capacity)
		buffer.copy(copyBuffer, 0, batch.data)
		local ownedBatch: Batch = {
			data = copyBuffer,
			bytes = batch.bytes,
			capacity = math.min(limit, capacity),
		}
		queues[key] = ownedBatch
		return ownedBatch
	end
	local currentBatch = queues[key]
	if currentBatch.bytes + size > buffer.len(currentBatch.data) then
		local capacity = math.max(256, currentBatch.bytes + size, math.min(limit, buffer.len(currentBatch.data) * 2))
		local grownBuffer = buffer.create(capacity)
		buffer.copy(grownBuffer, 0, currentBatch.data, 0, currentBatch.bytes)
		currentBatch.data, currentBatch.capacity = grownBuffer, math.min(limit, capacity)
	end
	return currentBatch
end

local function broadcast(state: State, players: { Player }, skip: Player?, data: buffer, lossy: boolean)
	if not state.batch then
		for _, player in players do
			if player ~= skip then
				state.io.send(player, data, lossy)
			end
		end
		return
	end
	materializeBroadcast(state, lossy)
	local queues, limit, frameSize = if lossy then state.unreliable else state.reliable, if lossy then UNRELIABLE else BATCH_TARGET, buffer.len(data)
	local sharedBatch: Batch?, sharedPrefix: Batch?, join: Batch? = nil, nil, nil
	for _, peer in players do
		if peer == skip then
			continue
		end
		local batch = queues[peer]
		if not batch then
			if not sharedBatch then
				if state.io.wake then
					state.io.wake()
				end
				local shared: Batch = {
					data = data,
					bytes = frameSize,
					capacity = 0,
				}
				sharedBatch = shared
			end
			queues[peer] = sharedBatch
		elseif batch.capacity == 0 and batch.bytes + frameSize <= limit and #players >= 4 and batch.bytes <= frameSize * #players then
			if sharedPrefix ~= batch then
				local combined = buffer.create(batch.bytes + frameSize)
				buffer.copy(combined, 0, batch.data)
				buffer.copy(combined, batch.bytes, data)
				local merged: Batch = {
					data = combined,
					bytes = batch.bytes + frameSize,
					capacity = 0,
				}
				join, sharedPrefix = merged, batch
			end
			queues[peer] = assert(join)
		else
			local destination = reserve(state, peer, frameSize, lossy)
			buffer.copy(destination.data, destination.bytes, data)
			destination.bytes += frameSize
		end
	end
end

local function flush(state: State)
	state.flushGen += 1
	local transport = state.io
	if not transport.server then
		if state.reliable[CLIENT_QUEUE] then
			drain(state, state.reliable, CLIENT_QUEUE, false)
		end
		if state.unreliable[CLIENT_QUEUE] then
			drain(state, state.unreliable, CLIENT_QUEUE, true)
		end
		return
	end
	for mode = 0, 1 do
		local lossy = mode == 1
		local queues: Queues = if lossy then state.unreliable else state.reliable
		if queues[BROADCAST] then
			drain(state, queues, BROADCAST, lossy)
		end
		for key, batch in queues do
			if not lossy and not batch.copies and batch.bytes > 0 and batch.bytes == buffer.len(batch.data) then
				queues[key] = nil
				if transport.isPlayer(key) then
					transport.send(key, batch.data, false)
				end
			else
				drain(state, queues, key, lossy)
			end
		end
	end
end

local function check(entry: Entry, isServer: boolean, sending: boolean)
	assert(not entry.owner.closed, "Ion: closed")
	if entry.owner.io.server ~= isServer or (entry.direction == "serverToClient") ~= (isServer == sending) then
		error("Ion: this channel cannot be used in that direction", 3)
	end
end

local function writeHeader(data: buffer, at: number, id: number, header: number)
	if header == 1 then
		buffer.writeu8(data, at, id)
	else
		buffer.writeu8(data, at, 255)
		buffer.writeu16(data, at + 1, id)
	end
end

local function encode(entry: Entry, value: unknown, recipients: number, queue: boolean?, peer: unknown): buffer
	local codec, writer, byteCount, fields: Fields?, prep: buffer? = entry.codec, entry.writer, 0, nil, nil
	if codec.prepare then
		prep = codec.prepare(value, entry.name, nil)
		byteCount = buffer.len(prep)
	elseif writer then
		byteCount = codec.size or codec.byteCount(value, entry.name)
	elseif not entry.visit and codec.writeChecked and (codec.size or codec.byteCount) then
		writer = codec.writeChecked
		byteCount = codec.size or codec.byteCount(value, entry.name)
	else
		byteCount, fields = measurePayload(entry, value)
	end
	local header, limit = entry.header, if entry.lossy then UNRELIABLE else RELIABLE
	if byteCount + header > limit then
		error(`Ion: {entry.name} payload {byteCount} > {limit - header}`, 3)
	end
	local batch: Batch? = if queue then reserve(entry.owner, peer, byteCount + header, entry.lossy) else nil
	local at, data = if batch then batch.bytes else 0, if batch then batch.data else buffer.create(byteCount + header)
	writeHeader(data, at, entry.id, header)
	local after = at + byteCount + header
	if prep then
		buffer.copy(data, at + header, prep)
	elseif (if writer then writer(data, at + header, value, entry.name) else codec.write(data, at + header, value)) ~= after then
		error("Ion: mismatch")
	end
	if batch then
		batch.bytes = after
	end
	local counter: Counter = entry.counter
	counter.sent += recipients
	counter.sentBytes += byteCount * recipients
	accumulate(counter, fields, recipients)
	return data
end

local function isImmutable(value: unknown): boolean
	if type(value) ~= "table" then
		return true
	end
	if not table.isfrozen(value) or getmetatable(value) ~= nil then
		return false
	end
	for _, child in value do
		if type(child) == "table" and not isImmutable(child) then
			return false
		end
	end
	return true
end

local function freezeTree(value: unknown)
	if type(value) == "table" then
		for _, child in value do
			if type(child) == "table" then
				freezeTree(child)
			end
		end
		table.freeze(value)
	end
end

local function bindRuns(state: State, entry: Entry, writer: Writer)
	local cached: unknown, encoded, scratch, codec, id, name, matches = nil, "", buffer.create(256), entry.codec, entry.id, entry.name, entry.codec.samePayload
	local prediction: unknown, candidate, repeatCount, threshold, hits, uniformValue: unknown = nil, "", 0, 3, 0, nil
	local function append(peer: unknown, value: unknown)
		local data: string
		if cached ~= nil and rawequal(value, cached) then
			data = encoded
		elseif prediction and matches and matches(value, prediction, uniformValue) then
			data = candidate
			hits += 1
			entry.counter.predictionHits += 1
		else
			if prediction then
				if hits < 8 then
					threshold = math.min(32, threshold * 2)
				elseif hits >= 16 then
					threshold = math.max(3, threshold // 2)
				end
				entry.counter.predictionMisses += 1
				prediction, hits = nil, 0
			end
			local byteCount = codec.size or codec.byteCount(value, name)
			assert(byteCount + 1 <= RELIABLE)
			if byteCount + 1 > buffer.len(scratch) then
				scratch = buffer.create(byteCount + 1)
			end
			buffer.writeu8(scratch, 0, id)
			assert(writer(scratch, 1, value, name) == byteCount + 1)
			data = buffer.readstring(scratch, 0, byteCount + 1)
			if not codec.projects and isImmutable(value) then
				cached, encoded = value, data
			elseif matches and byteCount <= 4096 then
				if data == candidate then
					repeatCount += 1
				else
					if repeatCount >= 16 then
						threshold = 3
					end
					candidate, repeatCount = data, 1
				end
				if repeatCount >= threshold then
					prediction = codec.read(scratch, 1)
					if codec.uniformValue then
						uniformValue = codec.uniformValue(prediction)
					end
					repeatCount = 0
				end
			elseif matches then
				candidate, repeatCount = "", 0
			end
		end
		local batch, frameSize = state.reliable[peer or CLIENT_QUEUE], #data
		local copies = batch and batch.copies or 1
		if batch and batch.bytes == frameSize and batch.sample == data and copies < (batch.repeatLimit or 1) then
			batch.copies = copies + 1
		else
			batch = reserve(state, peer, frameSize, false)
			buffer.writestring(batch.data, batch.bytes, data)
			if batch.bytes == 0 then
				batch.sample = data
				batch.repeatLimit = if frameSize + 3 > RELIABLE then 1 elseif frameSize <= 1024 then 1024 else math.floor(1048576 / frameSize)
			else
				batch.sample = nil
			end
			batch.bytes += frameSize
		end
		entry.counter.sent += 1
		entry.counter.sentBytes += frameSize - 1
	end
	return append
end

local function sendMany(entry: Entry, peer: unknown, items: { unknown })
	local state, codec = entry.owner, entry.codec
	local width = codec.size
	if not width or entry.header ~= 1 or type(items) ~= "table" or getmetatable(items) ~= nil then
		error("Ion: bulk sends need a dense list, a fixed-width codec and an ID below 255")
	end
	local currentCount, stride = #items, width + 1
	local frameSize = currentCount * stride
	assert(frameSize <= (if entry.lossy then UNRELIABLE else BATCH_TARGET), "Ion: bulk too large")
	if entry.fuse and currentCount >= 5 then
		local data: buffer? = nil
		if state.predict and entry.unchecked and codec.predict then
			local misses = entry.misses or 0
			if misses < 2 or not codec.plausible or codec.plausible(items, currentCount) then
				data = codec.predict(items, currentCount)
				if not data then
					entry.misses = math.min(2, misses + 1)
				elseif misses > 0 then
					entry.misses = 0
				end
			end
		end
		local tag = currentCount + (if data then 32768 else 0)
		if not data then
			data = buffer.create(4 + currentCount * width)
			if entry.unchecked and codec.writeDense then
				codec.writeDense(data, items, currentCount)
			else
				local write = assert(entry.writer)
				local i, at = 0, 4
				for key, value in items do
					i += 1
					if key ~= i or i > currentCount then
						error("Ion: consecutive")
					end
					at = write(data, at, value, entry.name)
				end
				assert(i == currentCount and at == buffer.len(data))
			end
		end
		local frame = assert(data)
		buffer.writeu8(frame, 1, entry.id)
		buffer.writeu16(frame, 2, tag)
		entry.counter.sent += currentCount
		entry.counter.sentBytes += currentCount * width
		state.io.send(peer, frame, false)
		return
	end
	if currentCount == 0 then
		assert(next(items) == nil, "Ion: sparse bulk")
		return
	end
	local batch = if state.batch then reserve(state, peer, frameSize, entry.lossy) else nil
	local data, at, name, id, writer = if batch then batch.data else buffer.create(frameSize), if batch then batch.bytes else 0, entry.name, entry.id, entry.writer
	if entry.unchecked and codec.writeBulk then
		codec.writeBulk(data, at, items, currentCount, id)
		at += frameSize
	elseif codec.writeBulkChecked and writer == codec.writeChecked and codec.writeBulkChecked(data, at, items, currentCount, id) then
		at += frameSize
	else
		local count = 0
		for key, value in items do
			count += 1
			if key ~= count or count > currentCount then
				error("Ion: consecutive")
			end
			buffer.writeu8(data, at, id)
			if writer then
				writer(data, at + 1, value, name)
			else
				assert(codec.measure(value, name) == width and codec.write(data, at + 1, value) == at + stride)
			end
			at += stride
		end
		assert(count == currentCount, "Ion: sparse bulk")
	end
	entry.counter.sent += currentCount
	entry.counter.sentBytes += currentCount * width
	if batch then
		batch.bytes = at
	else
		state.io.send(peer, data, entry.lossy)
	end
end

local function bindSender(state: State, entry: Entry, trusted: boolean, checks: string?)
	local transport, codec = state.io, entry.codec
	if entry.visit or not codec.writeChecked or (entry.direction == "serverToClient") ~= transport.server then
		return
	end
	local writer: Writer = codec.writeChecked
	if transport.server and not state.profile and not entry.runs and not codec.strictOnly then
		if checks == "types" then
			writer = codec.writeTypes or codec.writeChecked
		elseif trusted and not checks then
			writer = codec.write
		end
	end
	entry.writer, entry.unchecked, entry.typesOnly = writer, writer == codec.write, writer == codec.writeTypes
	if entry.header ~= 1 then
		return
	end
	if entry.fuse and state.predict then
		entry.misses = 0
	end
	if codec.hotSender then
		entry.specialized = true
	end
	if state.batch and transport.server then
		local bind: Handler? = if entry.unchecked then codec.bindHot elseif writer == codec.writeChecked and not entry.runs then codec.bindChecked else nil
		if bind then
			bind(state, entry, reserve, materializeBroadcast, BROADCAST)
			entry.direct = true
			return
		end
	end
	local name, id, lossy, fixedSize, measureBytes, isPlayer, send, counter = entry.name, entry.id, entry.lossy, codec.size, codec.byteCount, transport.isPlayer, transport.send, entry.counter
	local limit, queues: Queues = if lossy then UNRELIABLE else RELIABLE, if lossy then state.unreliable else state.reliable
	if state.batch and (fixedSize or measureBytes) then
		local appendRun = if entry.runs then bindRuns(state, entry, writer) else nil
		if not transport.server and codec.signature == "u8" then
			-- Both header and value fit in a single little-endian store.
			local function sendByte(value: unknown)
				if state.closed then
					error("Ion: closed", 2)
				end
				if type(value) ~= "number" or bit32.band(value, 255) ~= value then
					error("Ion: expected u8", 2)
				end
				local batch = queues[CLIENT_QUEUE]
				if not batch or batch.copies or batch.bytes + 2 > batch.capacity then
					batch = reserve(state, nil, 2, lossy)
				end
				local at = batch.bytes
				buffer.writeu16(batch.data, at, id + value * 256)
				batch.bytes = at + 2
				counter.sent += 1
				counter.sentBytes += 1
			end
			entry.sendValue = sendByte
			entry.Fire = function(self: Entry, value: unknown)
				assert(self == entry)
				sendByte(value)
			end
		elseif transport.server then
			local cachedPlayer: unknown, cachedBatch: Batch?, cachedGeneration = nil, nil, -1
			entry.FireClient = function(self: Entry, player: unknown, value: unknown)
				if self ~= entry or state.closed or not isPlayer(player) then
					error("Ion: invalid send", 2)
				end
				local batch: Batch?
				if cachedGeneration == state.flushGen and cachedPlayer == player then
					batch = cachedBatch
				else
					if queues[BROADCAST] then
						materializeBroadcast(state, lossy)
					end
					batch = queues[player]
				end
				if appendRun and (not batch or batch.bytes == 0 or batch.sample) then
					return appendRun(player, value)
				end
				local byteCount = fixedSize or measureBytes(value, name)
				local frameSize = byteCount + 1
				if not fixedSize and frameSize > limit then
					error("Ion: oversized", 2)
				end
				local currentBatch = if batch and not batch.copies and batch.bytes + frameSize <= batch.capacity then batch else reserve(state, player, frameSize, lossy)
				cachedPlayer, cachedBatch, cachedGeneration = player, currentBatch, state.flushGen
				local at, data = currentBatch.bytes, currentBatch.data
				buffer.writeu8(data, at, id)
				local stop = writer(data, at + 1, value, name)
				if not fixedSize and stop ~= at + frameSize then
					error("Ion: mismatch")
				end
				currentBatch.bytes = at + frameSize
				counter.sent += 1
				counter.sentBytes += byteCount
			end
		else
			entry.Fire = function(self: Entry, value: unknown)
				if self ~= entry or state.closed then
					error("Ion: closed", 2)
				end
				local batch = queues[CLIENT_QUEUE]
				if appendRun and (not batch or batch.bytes == 0 or batch.sample) then
					return appendRun(nil, value)
				end
				local byteCount = fixedSize or measureBytes(value, name)
				local frameSize = byteCount + 1
				if not fixedSize and frameSize > limit then
					error("Ion: oversized", 2)
				end
				if not batch or batch.copies or batch.bytes + frameSize > batch.capacity then
					batch = reserve(state, nil, frameSize, lossy)
				end
				local currentBatch = batch
				local at, data = currentBatch.bytes, currentBatch.data
				buffer.writeu8(data, at, id)
				local stop = writer(data, at + 1, value, name)
				if not fixedSize and stop ~= at + frameSize then
					error("Ion: mismatch")
				end
				currentBatch.bytes = at + frameSize
				counter.sent += 1
				counter.sentBytes += byteCount
			end
		end
	elseif not state.batch then
		local function sendImmediate(peer: unknown, value: unknown)
			local byteCount = fixedSize or measureBytes(value, name)
			local frameSize = byteCount + 1
			if frameSize > limit then
				error("Ion: oversized", 3)
			end
			local data = buffer.create(frameSize)
			buffer.writeu8(data, 0, id)
			if writer(data, 1, value, name) ~= frameSize then
				error("Ion: mismatch")
			end
			counter.sent += 1
			counter.sentBytes += byteCount
			send(peer, data, lossy)
		end
		if transport.server then
			entry.FireClient = function(self: Entry, player: unknown, value: unknown)
				if self ~= entry or state.closed or not isPlayer(player) then
					error("Ion: invalid send", 2)
				end
				sendImmediate(player, value)
			end
		else
			entry.Fire = function(self: Entry, value: unknown)
				if self ~= entry or state.closed then
					error("Ion: closed", 2)
				end
				sendImmediate(nil, value)
			end
		end
	end
end

function Channel.Sender(self: Entry): (unknown) -> ()
	check(self, false, true)
	if self.sendValue then
		return self.sendValue
	end
	local fire = self.Fire
	return function(value: unknown)
		fire(self, value)
	end
end

function Channel.Fire(self: Entry, value: unknown)
	check(self, false, true)
	local data = encode(self, value, 1, self.owner.batch, nil)
	if not self.owner.batch then
		self.owner.io.send(nil, data, self.lossy)
	end
end

function Channel.FireClient(self: Entry, player: unknown, value: unknown)
	check(self, true, true)
	assert(self.owner.io.isPlayer(player))
	local data = encode(self, value, 1, self.owner.batch, player)
	if not self.owner.batch then
		self.owner.io.send(player, data, self.lossy)
	end
end

function Channel.FireMany(self: Entry, items: { unknown })
	check(self, false, true)
	sendMany(self, nil, items)
end

function Channel.FireClientMany(self: Entry, player: unknown, items: { unknown })
	check(self, true, true)
	assert(self.owner.io.isPlayer(player))
	sendMany(self, player, items)
end

function Channel.FireList(self: Entry, players: { Player }, value: unknown)
	check(self, true, true)
	local state, playerCount, count, isPlayer = self.owner, #players, 0, self.owner.io.isPlayer
	local small = playerCount <= 8
	local seen = (if small then state.smallSeen else state.listSeen) or {}
	if small then
		state.smallSeen = nil
	else
		state.listSeen = nil
	end
	for i, player in players do
		count += 1
		assert((i == count or (type(i) == "number" and i % 1 == 0 and i >= 1 and i <= playerCount)) and isPlayer(player) and not seen[player])
		seen[player] = true
	end
	assert(count == playerCount)
	if playerCount <= 128 then
		table.clear(seen)
		if small then
			state.smallSeen = seen
		else
			state.listSeen = seen
		end
	end
	broadcast(state, players, nil, encode(self, value, playerCount), self.lossy)
end

function Channel.FireAll(self: Entry, value: unknown)
	check(self, true, true)
	local state = self.owner
	local recipients = state.io.players()
	if state.batch then
		local queues = if self.lossy then state.unreliable else state.reliable
		if #recipients == 1 then
			encode(self, value, 1, true, recipients[1])
			return
		end
		local key = next(queues)
		if key == nil or (key == BROADCAST and next(queues, key) == nil) then
			encode(self, value, #recipients, true, BROADCAST)
			return
		end
		broadcast(state, recipients, nil, encode(self, value, #recipients), self.lossy)
	else
		state.io.send(nil, encode(self, value, #recipients), self.lossy)
	end
end

function Channel.FireExcept(self: Entry, skip: Player, value: unknown)
	check(self, true, true)
	assert(self.owner.io.isPlayer(skip))
	local recipients = self.owner.io.players()
	broadcast(self.owner, recipients, skip, encode(self, value, #recipients - (if table.find(recipients, skip) then 1 else 0)), self.lossy)
end

local function subscribe(entry: Subscribers, listener: Handler)
	assert(type(listener) == "function", "Ion: expected handler")
	local slot: Slot = {
		fn = listener,
	}
	table.insert(entry.listeners, slot)
	entry.single = if #entry.listeners == 1 then listener else nil
	return {
		Disconnect = function()
			if not slot.fn then
				return
			end
			slot.fn = nil
			local listeners = entry.listeners
			local index = table.find(listeners, slot)
			if not index then
				return
			end
			if entry.published then
				listeners = table.clone(listeners)
				entry.listeners, entry.published = listeners, false
			end
			table.remove(listeners, index)
			entry.single = if #listeners == 1 then listeners[1].fn else nil
			if #listeners == 0 and entry.batchParent then
				entry.batchParent.observers = nil
			end
		end,
	}
end

local function subBatch(entry: Entry, listener: Handler)
	entry.owner.hasObs = true
	if not entry.observers then
		local observer: Subscribers = {
			batchParent = entry,
			listeners = {},
		}
		local connection = subscribe(observer, listener)
		entry.observers = observer
		return connection
	end
	return subscribe(entry.observers, listener)
end

-- One message per validated run. Worker scripts bind the topic in their own
-- Actor before the network starts. Ordinary listeners remain independent.
local function routeBatches(entry: Entry, topic: string, pool: { Actor }, server: boolean)
	local index, count = 0, #pool
	entry.parallelWorkers = count
	local function forward(...)
		index = if index == count then 1 else index + 1
		pool[index]:SendMessage(topic, ...)
	end
	if server then
		subBatch(entry, function(player: Player, values: { unknown })
			forward(values, player)
		end)
	else
		subBatch(entry, forward)
	end
end

local function subMode(self: Entry, ok: boolean, listener: Handler, wrap: Handler, wrapperKey: string, handlerKey: string)
	check(self, false, false)
	assert(type(listener) == "function" and ok and not self.runs)
	local subscription = subscribe(self, wrap)
	self[wrapperKey], self[handlerKey] = wrap, listener
	return {
		Disconnect = function()
			subscription:Disconnect()
			if self[wrapperKey] == wrap then
				if wrapperKey == "viewWrapper" then
					self.viewObj = nil
				end
				self[wrapperKey], self[handlerKey] = nil, nil
			end
		end,
	}
end

function Channel.Connect(self: Entry, listener: Handler)
	check(self, self.owner.io.server, false)
	return subscribe(self, listener)
end

function Channel.OnServer(self: Entry, listener: Handler)
	check(self, true, false)
	return subscribe(self, listener)
end

function Channel.OnClient(self: Entry, listener: Handler)
	check(self, false, false)
	return subscribe(self, listener)
end

function Channel.OnClientBatch(self: Entry, listener: Handler)
	check(self, false, false)
	return subBatch(self, listener)
end

function Channel.OnServerBatch(self: Entry, listener: Handler)
	check(self, true, false)
	return subBatch(self, listener)
end

function Channel.OnClientFields(self: Entry, listener: Handler)
	return subMode(self, self.codec.scanFields and self.stride, listener, function(value: unknown)
		listener(self.codec.unpackFields(value))
	end, "fieldWrapper", "fieldHandler")
end

function Channel.OnClientColumns(self: Entry, listener: Handler)
	return subMode(self, self.codec.readColumns and self.header == 1, listener, function(value: unknown)
		listener(self.codec.toColumns(value))
	end, "columnWrapper", "columnHandler")
end

function Channel.OnClientView(self: Entry, listener: Handler)
	local codec = self.codec
	local toView = assert(codec.toView, "Ion: view requires a supported schema and up-to-date bindings")
	return subMode(self, codec.makeView and self.header == 1, listener, function(value: unknown)
		listener(toView(value))
	end, "viewWrapper", "viewHandler")
end

local function finishQuery(state: State, queryId: number, slot: Pending, ok: boolean, payload: unknown)
	state.pendingQ[queryId] = nil
	if slot.timer and task.cancel then
		task.cancel(slot.timer)
	end
	if coroutine.status(slot.thread) == "suspended" then
		coroutine.resume(slot.thread, ok, payload)
	else
		slot.done, slot.ok, slot.res = true, ok, payload
	end
end

local function encodeQuery(entry: Query | Entry, codec: Codec, value: unknown, queryId: number, response: boolean): (buffer, number)
	local header = entry.header
	local offset = header + (if response then 3 else 2)
	local checked = codec.writeChecked
	local length = if checked and codec.size then codec.size else codec.measure(value, entry.name)
	assert(offset + length <= RELIABLE, "Ion: query exceeds reliable frame limit")
	local data = buffer.create(offset + length)
	writeHeader(data, 0, entry.id, header)
	buffer.writeu16(data, header, queryId)
	if response then
		buffer.writeu8(data, header + 2, 1)
	end
	local after = if checked then checked(data, offset, value, entry.name) else codec.write(data, offset, value)
	assert(after == offset + length, "Ion: query size mismatch")
	return data, after - header
end

function QueryChannel.Invoke(self: Query, request: unknown, timeout: number?): unknown
	local state = self.owner
	assert(not state.closed and not state.io.server, "Ion: client Invoke only")
	assert(timeout == nil or (type(timeout) == "number" and timeout > 0 and timeout < math.huge), "Ion: expected a positive finite query timeout")
	local caller = coroutine.running()
	local queryId = state.nextQid % 65535 + 1
	local first = queryId
	while state.pendingQ[queryId] do
		queryId = queryId % 65535 + 1
		assert(queryId ~= first, "Ion: too many pending queries")
	end
	state.nextQid = queryId
	local requestBuffer, byteCount = encodeQuery(self, self.reqCodec, request, queryId, false)
	local slot: Pending = {
		thread = caller,
		entry = self,
	}
	state.pendingQ[queryId] = slot
	local sent, failure = pcall(state.io.send, nil, requestBuffer, false)
	if not sent then
		state.pendingQ[queryId] = nil
		error(failure, 2)
	end
	self.counter.sent += 1
	self.counter.sentBytes += byteCount
	if slot.done then
		if not slot.ok then
			error(tostring(slot.res), 2)
		end
		return slot.res
	end
	if timeout and task and task.delay then
		slot.timer = task.delay(timeout, function()
			if state.pendingQ[queryId] == slot then
				state.pendingQ[queryId] = nil
				coroutine.resume(caller, false, "Ion: query timed out")
			end
		end)
	end
	local ok, response = coroutine.yield()
	if not ok then
		error(tostring(response), 2)
	end
	return response
end

function QueryChannel.OnInvoke(self: Query, listener: (unknown, unknown) -> unknown)
	assert(not self.owner.closed and self.owner.io.server and type(listener) == "function")
	self.queryHandler = listener
	return {
		Disconnect = function()
			if self.queryHandler == listener then
				self.queryHandler = nil
			end
		end,
	}
end

local function dispatch(state: State, peer: unknown, target: Subscribers, payload: unknown)
	local listener, dispatchCallback, isServer = target.single, state.io.dispatch, state.io.server
	if listener then
		if isServer then
			dispatchCallback(listener, peer, payload)
		else
			dispatchCallback(listener, payload)
		end
	else
		local listeners = target.listeners
		if #listeners == 0 then
			return
		end
		target.published = true
		for i = 1, #listeners do
			local callback = listeners[i].fn
			if callback then
				if isServer then
					dispatchCallback(callback, peer, payload)
				else
					dispatchCallback(callback, payload)
				end
			end
		end
	end
end

local function emit(state: State, peer: unknown, entry: Entry, value: unknown, byteCount: number)
	local counter: Counter = entry.counter
	counter.received += 1
	counter.receivedBytes += byteCount
	if entry.visit then
		local _, fields = measurePayload(entry, value)
		accumulate(counter, fields, 1)
	end
	dispatch(state, peer, entry, value)
end

local function notifyObservers(state: State, peer: unknown, observers: Subscribers?, values: { unknown })
	if not state.closed and observers then
		dispatch(state, peer, observers, values)
	end
end

local function deliverRun(state: State, peer: unknown, entry: Entry, items: { unknown }?, byteCount: number, count: number)
	local counter: Counter = entry.counter
	if items == nil or (entry.observers and #entry.listeners == 0) then
		counter.received += count
		counter.receivedBytes += count * byteCount
		if items then
			notifyObservers(state, peer, entry.observers, items)
		end
		return
	end
	local dispatchCallback, isServer = state.io.dispatch, state.io.server
	if state.sync then
		-- One protected call per run. Resume at the next row if a listener throws.
		local index = 0
		local function run()
			for i = index + 1, count do
				if state.closed then
					break
				end
				index = i
				local listener: Handler? = entry.single
				if listener then
					counter.received += 1
					counter.receivedBytes += byteCount
					if isServer then
						listener(peer, items[i])
					else
						listener(items[i])
					end
				else
					emit(state, peer, entry, items[i], byteCount)
				end
			end
		end
		repeat
			local ok, failure = pcall(run)
			if ok then
				break
			end
			warn("Ion handler failed", failure)
		until index >= count
	else
		for i = 1, count do
			if state.closed then
				break
			end
			local listener: Handler? = entry.single
			if listener then
				counter.received += 1
				counter.receivedBytes += byteCount
				if isServer then
					dispatchCallback(listener, peer, items[i])
				else
					dispatchCallback(listener, items[i])
				end
			else
				emit(state, peer, entry, items[i], byteCount)
			end
		end
	end
	if entry.observers then
		notifyObservers(state, peer, entry.observers, items)
	end
end

local function handleQuery(state: State, peer: unknown, entry: Entry, data: buffer, at: number, bytes: number)
	local queryId = buffer.readu16(data, at)
	at += 2
	if state.io.server then
		local request, after = entry.reqCodec.read(data, at)
		assert(after == bytes)
		entry.counter.received += 1
		entry.counter.receivedBytes += bytes - entry.header
		local queryHandler = entry.queryHandler
		if not queryHandler then
			return
		end
		state.io.dispatch(function()
			local ok, response = pcall(queryHandler, peer, request)
			if state.closed or not state.io.isPlayer(peer) then
				return
			end
			if ok then
				local encoded, reply, byteCount = pcall(encodeQuery, entry, entry.resCodec, response, queryId, true)
				if encoded then
					entry.counter.sent += 1
					entry.counter.sentBytes += byteCount
					state.io.send(peer, reply, false)
					return
				end
				-- A handler returning the wrong type must still complete the request.
				response = "Ion: invalid query response"
			end
			local message = tostring(response):sub(1, 200)
			local header = entry.header
			local reply = buffer.create(header + 5 + #message)
			writeHeader(reply, 0, entry.id, header)
			buffer.writeu16(reply, header, queryId)
			buffer.writeu8(reply, header + 2, 0)
			buffer.writeu16(reply, header + 3, #message)
			buffer.writestring(reply, header + 5, message)
			entry.counter.sent += 1
			entry.counter.sentBytes += 5 + #message
			state.io.send(peer, reply, false)
		end)
	else
		local flag, slot = buffer.readu8(data, at), state.pendingQ[queryId]
		if not slot or slot.entry ~= entry then
			return
		end
		local ok, payload: unknown
		if flag == 1 then
			local response, after = entry.resCodec.read(data, at + 1)
			assert(after == bytes)
			ok, payload = true, response
		else
			local length = buffer.readu16(data, at + 1)
			assert(flag == 0 and at + 3 + length == bytes)
			ok, payload = false, buffer.readstring(data, at + 3, length)
		end
		entry.counter.received += 1
		entry.counter.receivedBytes += bytes - entry.header
		finishQuery(state, queryId, slot, ok, payload)
	end
end

local function repeatRows(entry: Entry, count: number, value: unknown): { unknown }?
	if not entry.observers and #entry.listeners == 0 then
		return nil
	end
	return table.create(count, value)
end

local function decodeFrame(state: State, data: buffer, lossy: boolean, peer: unknown, bytes: number, firstId: number): (any, any, number, number?, number?)
	if firstId == 0 and not lossy then
		if state.fusion and not state.io.server then
			local entry = state.ids[buffer.readu8(data, 1)]
			assert(entry and entry.fuse and entry.stride)
			local codec, tag, width = entry.codec, buffer.readu16(data, 2), entry.stride - 1
			local count = tag % 32768
			assert(count >= 5 and count * entry.stride <= BATCH_TARGET)
			local fieldMode, silent = entry.fieldHandler and entry.single == entry.fieldWrapper and not entry.observers, not entry.observers and #entry.listeners == 0
			if tag >= 32768 then
				assert(state.predict and codec.predicted and bytes == 8 + count)
				local firstSequence = buffer.readu32(data, 4)
				assert(firstSequence + count - 1 <= 4294967295)
				-- readPredicted validates each flag while materializing rows.
				if silent or fieldMode then
					for i = 1, count do
						assert(buffer.readu8(data, 7 + i) <= 1)
					end
				end
				return entry, if silent then nil elseif fieldMode then data else codec.readPredicted(data, firstSequence, count), width, count, if fieldMode and not silent then 0 else nil
			end
			assert(bytes == 4 + width * count)
			if fieldMode or silent then
				assert(codec.scanFields(data, 0, 4, width, count))
				return entry, if silent then nil else data, width, count, if silent then nil else width
			end
			return entry, codec.readDense(data, count), width, count, nil
		elseif state.runs then
			local copies, id = buffer.readu16(data, 1), buffer.readu8(data, 3)
			if id == 0 then
				assert(state.io.server and bytes == 5 and copies >= 2 and copies <= 1024)
				local previous = state.incoming[peer]
				assert(previous and previous.id == buffer.readu8(data, 4) and previous.left > 0 and (previous.width + 1) * copies <= 1048576)
				previous.left -= 1
				local entry = state.ids[previous.id]
				return entry, repeatRows(entry, copies, previous.value), previous.width, copies, nil
			end
			local entry = state.ids[id]
			assert(entry and entry.runs and (entry.direction == "clientToServer") == state.io.server and copies >= 2 and copies <= 1024 and copies * (bytes - 3) <= 1048576)
			local payload, after = entry.codec.read(data, 4)
			assert(after == bytes)
			freezeTree(payload)
			if state.io.server then
				state.incoming[peer] = if bytes - 3 <= 4096
					then {
						id = id,
						value = payload,
						width = bytes - 4,
						left = 63,
					}
					else nil
			end
			return entry, repeatRows(entry, copies, payload), bytes - 4, copies, nil
		end
	end
	local messages: { any }?, at, count = nil, if firstId >= 255 then 3 else 1, 0
	local id = firstId
	while true do
		local entry = state.ids[id]
		assert(entry and entry.inbound ~= nil and entry.inbound == lossy)
		local stride = entry.stride
		if count == 0 and stride and entry.scan and not entry.observers and (entry.fieldHandler and entry.single == entry.fieldWrapper or #entry.listeners == 0) and bytes % stride == 0 and entry.scan(data, id, 1, stride, bytes / stride) then
			return entry, if entry.fieldHandler then data else nil, stride - 1, bytes / stride, if entry.fieldHandler then stride else nil
		end
		if count == 0 and stride and entry.layout and bytes >= 4 * stride and bytes % stride == 0 then
			-- Sample short groups and the tail. readMixed still checks every channel.
			if buffer.readu8(data, stride) ~= id or buffer.readu8(data, 2 * stride) ~= id or (bytes > 4 * stride and buffer.readu8(data, 4 * stride) ~= id) or buffer.readu8(data, bytes - stride) ~= id then
				local items = entry.codec.readMixed(data, entry.layout, bytes / stride)
				if items then
					return nil, items, stride - 1, bytes / stride, -1
				end
			end
		end
		local payload, after, width
		if entry.readRun and stride and at + stride <= bytes and buffer.readu8(data, at + stride - 1) == id then
			local values, runLength = entry.readRun(data, id, math.floor((bytes - at + 1) / stride), at)
			after = at - 1 + runLength * stride
			if count == 0 and after == bytes then
				return entry, values, stride - 1, runLength, nil
			end
			payload, width = values, -stride
		else
			if count == 0 and stride and not entry.readRun and bytes > stride and bytes % stride == 0 and entry.codec.readBatch then
				local values = entry.codec.readBatch(data, id, bytes / stride)
				if values then
					return entry, values, stride - 1, bytes / stride, nil
				end
			end
			payload, after = entry.codec.read(data, at)
			assert(after >= at and after <= bytes)
			width = after - at
		end
		if count == 0 then
			if after == bytes then
				return entry, payload, width, nil, nil
			end
			messages = table.create(3 * math.min(256, math.floor(bytes / after)))
		end
		local output = assert(messages)
		output[count + 1], output[count + 2], output[count + 3] = entry, payload, width
		count += 3
		if after == bytes then
			return nil, messages, count, nil, nil
		end
		id = buffer.readu8(data, after)
		at = after + 1
		if id == 255 then
			id = buffer.readu16(data, at)
			assert(id >= 255)
			at += 2
		end
	end
end

local function flushObs(state: State, peer: unknown, messages: { any }, i: number)
	local channel = messages[i]
	if channel ~= messages[i + 2] then
		local firstIndex = i
		while firstIndex > 1 and messages[firstIndex - 2] == channel do
			firstIndex -= 2
		end
		local group = table.create((i - firstIndex) / 2 + 1)
		for j = firstIndex, i, 2 do
			table.insert(group, messages[j + 1])
		end
		notifyObservers(state, peer, channel.observers, group)
	end
end

local function receive(state: State, peer: unknown, data: unknown, lossy: boolean)
	if state.closed or typeof(data) ~= "buffer" then
		return
	end
	local bytes = buffer.len(data)
	if bytes == 0 or bytes > (if lossy then UNRELIABLE else RELIABLE) then
		return
	end
	local firstId = buffer.readu8(data, 0)
	if firstId == 255 then
		if bytes < 3 then
			return
		end
		firstId = buffer.readu16(data, 1)
		if firstId < 255 then
			return
		end
	end
	local firstChannel = state.ids[firstId]
	if firstChannel and firstChannel.isQuery then
		if not lossy then
			pcall(handleQuery, state, peer, firstChannel, data, firstChannel.header, bytes)
		end
		return
	end
	if firstChannel and firstChannel.inbound == lossy and not firstChannel.visit then
		if firstChannel.viewHandler and firstChannel.single == firstChannel.viewWrapper and not firstChannel.observers then
			local ok, valid, after = pcall(firstChannel.codec.validateView, data, 1)
			if ok and valid and after == bytes then
				local counter = firstChannel.counter
				counter.received += 1
				counter.receivedBytes += bytes - 1
				-- Only reuse a view after its synchronous callback returns.
				-- Nested receives and yielding tasks need independent buffers.
				local view = firstChannel.viewObj
				if view then
					firstChannel.viewObj = nil
					view._bind(data, 1)
				else
					view = firstChannel.codec.makeView(data, 1)
				end
				state.io.dispatch(firstChannel.viewHandler, view)
				if state.sync and not state.closed and firstChannel.viewHandler then
					firstChannel.viewObj = view
				end
				return
			end
		elseif firstChannel.columnHandler and firstChannel.single == firstChannel.columnWrapper and not firstChannel.observers and (firstChannel.frameBytes == bytes or (firstChannel.isFrame and firstChannel.isFrame(data, bytes))) then
			local ok, row, after = pcall(firstChannel.codec.readColumns, data, 1)
			if ok and after == bytes then
				local counter = firstChannel.counter
				counter.received += 1
				counter.receivedBytes += bytes - 1
				state.io.dispatch(firstChannel.columnHandler, row)
				return
			end
		elseif not firstChannel.fieldHandler and (firstChannel.frameBytes == bytes or (firstChannel.isFrame and firstChannel.isFrame(data, bytes))) then
			-- Every bit pattern is valid for a fixed-width integer. The frame
			-- length and direction have already been checked.
			local readInteger = firstChannel.readInteger
			local row
			if readInteger then
				row = readInteger(data, firstChannel.header)
			else
				local ok, value, after = pcall(firstChannel.codec.read, data, firstChannel.header)
				if not ok or after ~= bytes then
					return
				end
				row = value
			end
			local listener = firstChannel.single
			local width = bytes - firstChannel.header
			if listener then
				local counter = firstChannel.counter
				counter.received += 1
				counter.receivedBytes += width
				if state.io.server then
					state.io.dispatch(listener, peer, row)
				else
					state.io.dispatch(listener, row)
				end
			else
				emit(state, peer, firstChannel, row, width)
			end
			if firstChannel.observers then
				notifyObservers(state, peer, firstChannel.observers, { row })
			end
			return
		end
	end
	local ok, entry, payload, byteCount, runLength, stride = pcall(decodeFrame, state, data, lossy, peer, bytes, firstId)
	if not ok then
		return
	end
	if stride == -1 and runLength then
		local total, isServer, index = runLength * 2, state.io.server, 1
		if state.sync then
			local function run()
				while index <= total and not state.closed do
					local channel, row, currentIndex = payload[index], payload[index + 1], index
					index += 2
					local listener: Handler? = channel.single
					if listener then
						local counter = channel.counter
						counter.received += 1
						counter.receivedBytes += byteCount
						if isServer then
							listener(peer, row)
						else
							listener(row)
						end
					else
						emit(state, peer, channel, row, byteCount)
					end
					if state.hasObs and channel.observers then
						flushObs(state, peer, payload, currentIndex)
					end
				end
			end
			repeat
				local success, failure = pcall(run)
				if success then
					break
				end
				warn("Ion handler failed", failure)
				if payload[index - 2].observers then
					flushObs(state, peer, payload, index - 2)
				end
			until index > total
		else
			for i = 1, total, 2 do
				if state.closed then
					break
				end
				local channel, row = payload[i], payload[i + 1]
				emit(state, peer, channel, row, byteCount)
				if state.hasObs and channel.observers then
					flushObs(state, peer, payload, i)
				end
			end
		end
		return
	elseif stride and runLength then
		local snap = buffer.create(bytes)
		buffer.copy(snap, 0, data)
		local codec, firstSequence, at, count, index = entry.codec, if stride == 0 then buffer.readu32(snap, 4) else 0, if stride == byteCount then 4 else 1, runLength, 0
		local function step(i: number, direct: boolean)
			local position = at + (i - 1) * stride
			local handler: Handler? = entry.fieldHandler
			if handler and entry.single == entry.fieldWrapper then
				local counter = entry.counter
				counter.received += 1
				counter.receivedBytes += byteCount
				if direct then
					if stride == 0 then
						handler(codec.predictedFields(firstSequence + i - 1, buffer.readu8(snap, 7 + i) == 1))
					else
						handler(codec.readFields(snap, position))
					end
				elseif stride == 0 then
					state.io.dispatch(entry.fieldHandler, codec.predictedFields(firstSequence + i - 1, buffer.readu8(snap, 7 + i) == 1))
				else
					state.io.dispatch(entry.fieldHandler, codec.readFields(snap, position))
				end
			else
				emit(state, peer, entry, if stride == 0 then codec.predicted(firstSequence + i - 1, buffer.readu8(snap, 7 + i) == 1) else codec.read(snap, position), byteCount)
			end
		end
		if state.sync then
			local function runFields()
				for i = index + 1, count do
					if state.closed then
						break
					end
					index = i
					step(i, true)
				end
			end
			repeat
				local success, failure = pcall(runFields)
				if success then
					break
				end
				warn("Ion handler failed", failure)
			until index >= count
		else
			for i = 1, count do
				if state.closed then
					break
				end
				step(i, false)
			end
		end
		return
	end
	if runLength then
		deliverRun(state, peer, entry, payload, byteCount, runLength)
	elseif entry then
		emit(state, peer, entry, payload, byteCount)
		if entry.observers then
			notifyObservers(state, peer, entry.observers, { payload })
		end
	else
		local isServer, direct, i = state.io.server, state.sync, 1
		while i <= byteCount and not state.closed do
			local channel, width = payload[i], payload[i + 2]
			if width < 0 then
				local rows = payload[i + 1]
				deliverRun(state, peer, channel, rows, -width - 1, #rows)
				i += 3
			elseif channel.observers then
				local firstIndex = i
				repeat
					i += 3
				until i > byteCount or payload[i] ~= channel
				local group = table.create((i - firstIndex) / 3)
				for j = firstIndex, i - 3, 3 do
					if state.closed then
						return
					end
					table.insert(group, payload[j + 1])
					emit(state, peer, channel, payload[j + 1], payload[j + 2])
				end
				notifyObservers(state, peer, channel.observers, group)
			elseif direct then
				local function runMixed()
					while i <= byteCount and not state.closed do
						local nextChannel, nextWidth = payload[i], payload[i + 2]
						if nextWidth < 0 or nextChannel.observers or nextChannel.visit or not nextChannel.single then
							break
						end
						local listener: Handler, row, counter = nextChannel.single, payload[i + 1], nextChannel.counter
						counter.received += 1
						counter.receivedBytes += nextWidth
						i += 3
						if isServer then
							listener(peer, row)
						else
							listener(row)
						end
					end
				end
				local success, failure = pcall(runMixed)
				if not success then
					warn("Ion handler failed", failure)
				end
				if i <= byteCount and not state.closed and payload[i + 2] >= 0 and not payload[i].observers and (payload[i].visit or not payload[i].single) then
					emit(state, peer, payload[i], payload[i + 1], payload[i + 2])
					i += 3
				end
			else
				emit(state, peer, channel, payload[i + 1], width)
				i += 3
			end
		end
	end
end

local function snapshot(state: State, fields: boolean, insp: boolean): { [string]: Counter }
	local response: { [string]: Counter } = {}
	for _, entry in state.ids do
		local snapshotEntry: any = table.clone(entry.counter)
		snapshotEntry.fields = if fields and not entry.isQuery then breakdown(entry, snapshotEntry) else {}
		if insp and not entry.isQuery then
			local plan = fields and planFor(entry)
			snapshotEntry.vectors, snapshotEntry.known, snapshotEntry.specialized, snapshotEntry.compiled = if plan then table.clone(plan.vectors) else {}, not not (plan or entry.visit), entry.specialized == true, entry.codec._compiled == true
			snapshotEntry.direct = entry.direct == true
			snapshotEntry.id, snapshotEntry.direction, snapshotEntry.signature = entry.id, entry.direction, entry.codec.signature
			snapshotEntry.checked, snapshotEntry.typesOnly, snapshotEntry.shareRepeats, snapshotEntry.sync, snapshotEntry.pooled, snapshotEntry.batch, snapshotEntry.lossy = not entry.unchecked and not entry.typesOnly, entry.typesOnly, entry.runs, state.sync, state.pooled, state.batch, entry.lossy
		end
		response[entry.name] = snapshotEntry
	end
	return response
end

function Controller.Describe(self: ControllerState)
	type Description = {
		id: number,
		name: string,
		direction: string,
		unreliable: boolean,
		signature: string,
		fixedBytes: number?,
		headerBytes: number,
		maxPayloadBytes: number,
		shareRepeats: boolean?,
		specialized: boolean,
		compiled: boolean,
		validation: string,
		bulkLimit: number,
		parallelWorkers: number,
	}
	local state, events: { Description } = self._state, {}
	for _, entry in state.ids do
		if entry.isQuery then
			continue
		end
		local limit, outbound = if entry.lossy then UNRELIABLE else RELIABLE, (entry.direction == "serverToClient") == state.io.server
		table.insert(events, {
			name = entry.name,
			id = entry.id,
			direction = entry.direction,
			unreliable = entry.lossy,
			signature = entry.codec.signature,
			fixedBytes = entry.codec.size,
			headerBytes = entry.header,
			maxPayloadBytes = limit - entry.header,
			shareRepeats = entry.runs,
			specialized = entry.specialized == true,
			compiled = entry.codec._compiled == true,
			validation = if not outbound then "receive" elseif entry.typesOnly then "types" elseif entry.unchecked then "unchecked" else "checked",
			parallelWorkers = entry.parallelWorkers or 0,
			bulkLimit = if entry.header == 1 and entry.codec.size then math.floor((if entry.lossy then UNRELIABLE else BATCH_TARGET) / (entry.codec.size + 1)) else 0,
		})
	end
	table.sort(events, function(left: Description, right: Description)
		return left.id < right.id
	end)
	return {
		network = state.name,
		side = if state.io.server then "server" else "client",
		batch = state.batch,
		pooled = state.pooled,
		sync = state.sync,
		profile = state.profile,
		events = events,
	}
end

function Controller.Stats(self: ControllerState)
	return snapshot(self._state, self._state.profile, false)
end

function Controller.ResetStats(self: ControllerState)
	self._state.generation += 1
	for _, entry in self._state.ids do
		local counter = entry.counter
		counter.predictionHits, counter.predictionMisses, counter.sent, counter.received, counter.sentBytes, counter.receivedBytes = 0, 0, 0, 0, 0, 0
		table.clear(counter.fields)
	end
end

function Controller.Flush(self: ControllerState)
	flush(self._state)
end

function Controller.Destroy(self: ControllerState)
	local state = self._state
	if state.closed then
		return
	end
	state.closed = true
	state.flushGen += 1
	state.io.close()
	state.previous, state.spareR, state.spareU = nil, nil, nil
	if state.incoming then
		table.clear(state.incoming)
	end
	table.clear(state.reliable)
	table.clear(state.unreliable)
	for queryId, pending in state.pendingQ do
		finishQuery(state, queryId, pending, false, "Ion: destroyed")
	end
	for _, entry in state.ids do
		if entry.observers then
			for _, slot in entry.observers.listeners do
				slot.fn = nil
			end
			entry.observers.listeners, entry.observers.single = {}, nil
		end
		entry.Fire, entry.FireClient, entry.sendValue, entry.viewObj = nil, nil, nil, nil
		entry.fieldWrapper, entry.fieldHandler, entry.columnWrapper, entry.columnHandler, entry.viewWrapper, entry.viewHandler, entry.single, entry.queryHandler = nil, nil, nil, nil, nil, nil, nil, nil
		if entry.listeners then
			for _, slot in entry.listeners do
				slot.fn = nil
			end
			entry.listeners = {}
		end
	end
end
table.freeze(Channel)
table.freeze(QueryChannel)
table.freeze(Controller)

function Network.event(id: number?, codec: any, options: any): any
	assert(id == nil or (type(id) == "number" and id % 1 == 0 and id >= 1 and id <= 65535))
	assert(type(options) == "table" and (options.direction == "clientToServer" or options.direction == "serverToClient") and (options.unreliable == nil or type(options.unreliable) == "boolean"))
	assert(type(codec) == "table" and type(codec.signature) == "string" and type(codec.measure) == "function" and type(codec.write) == "function" and type(codec.read) == "function")
	assert(options.serverChecks == nil or (options.direction == "serverToClient" and (options.serverChecks == "types" or options.serverChecks == "strict")))
	return table.freeze({
		id = id,
		codec = codec,
		direction = options.direction,
		serverChecks = options.serverChecks,
		unreliable = options.unreliable == true,
		_methods = Channel,
	})
end

function Network.query(id: number?, request: unknown, response: any): any
	assert((id == nil or (type(id) == "number" and id % 1 == 0 and id >= 1 and id <= 65535)) and type(request) == "table" and type(response) == "table" and request.signature and response.signature)
	return table.freeze({
		id = id,
		req = request,
		res = response,
		isQuery = true,
		_methods = QueryChannel,
	})
end

function Network.create(name: string, schema: any, options: any, open: any): any
	assert(type(name) == "string" and string.match(name, "^[%w_]+$") and #name <= 64 and type(schema) == "table" and next(schema), "Ion: invalid network")
	if options == nil then
		options = {}
	end
	assert(type(options) == "table", "Ion: expected an options table")
	for _, key in { "batch", "inspect", "profile", "trustedSend", "shareRepeats", "adaptive", "pooled", "sync" } do
		assert(options[key] == nil or type(options[key]) == "boolean", "Ion: expected boolean for " .. key)
	end
	assert(options.compiled == nil or type(options.compiled) == "table", "Ion: expected compiled bindings")
	assert(not options.shareRepeats or (options.batch == true and options.compiled and not options.trustedSend), "Ion: shareRepeats requires batch and compiled bindings with checked sends")
	assert(options.fusion == nil or ((options.fusion == "dense" or options.fusion == "predict") and options.compiled and not options.batch))
	assert(not (options.pooled and options.sync), "Ion: choose either pooled or sync")
	local timeout = if options.timeout == nil then 10 else options.timeout
	assert(type(timeout) == "number" and timeout > 0 and timeout < math.huge)
	local state: any = {
		name = name,
		adaptive = options.adaptive == true,
		fusion = options.fusion,
		predict = options.fusion == "predict",
		hasObs = false,
		generation = 0,
		flushGen = 0,
		closed = false,
		ids = {},
		profile = options.profile == true,
		pooled = options.pooled == true,
		sync = options.sync == true,
		runs = options.shareRepeats == true,
		batch = options.batch == true,
		reliable = {},
		unreliable = {},
		nextQid = 0,
		pendingQ = {},
	}
	if state.adaptive then
		state.sizes, state.lossySizes = setmetatable({}, {
			__mode = "k",
		}), setmetatable({}, {
			__mode = "k",
		})
	end
	local client: any = setmetatable({
		_state = state,
	}, {
		__index = Controller,
	})
	local names: { string }, used: { [number]: boolean } = {}, {}
	for key, specification in schema do
		assert(type(key) == "string" and string.match(key, "^[%a][%w_]*$") and not client[key] and type(specification) == "table" and (specification._methods == Channel or specification._methods == QueryChannel))
		if specification.id ~= nil then
			assert(not used[specification.id], "Ion: duplicate channel ID for " .. key)
			used[specification.id] = true
		end
		table.insert(names, key)
	end
	local weights = options.idWeights
	if weights ~= nil then
		assert(type(weights) == "table")
		for name, width in weights do
			assert(schema[name] and type(width) == "number" and width >= 0 and width < math.huge)
		end
		table.sort(names, function(left: string, right: string)
			local leftWeight, rightWeight = weights[left] or 0, weights[right] or 0
			return if leftWeight == rightWeight then left < right else leftWeight > rightWeight
		end)
	else
		table.sort(names)
	end
	local parts: { string }, nextId = {}, 1
	for _, key in names do
		local specification, id = schema[key], schema[key].id
		if id == nil then
			while used[nextId] do
				nextId += 1
			end
			assert(nextId <= 65535)
			id = nextId
			nextId += 1
		end
		local header = if id < 255 then 1 else 3
		if specification.isQuery then
			local reqC = if options.compiled and options.compiled[specification.req.signature] then options.compiled[specification.req.signature](specification.req) else specification.req
			local resC = if options.compiled and options.compiled[specification.res.signature] then options.compiled[specification.res.signature](specification.res) else specification.res
			local entry = setmetatable({
				owner = state,
				id = id,
				header = header,
				name = key,
				isQuery = true,
				reqCodec = reqC,
				resCodec = resC,
				counter = newCounter(),
			}, {
				__index = QueryChannel,
			})
			state.ids[id], client[key] = entry, entry
			table.insert(parts, `{id}/{key}/query/{specification.req.signature}/{specification.res.signature}`)
		else
			if specification.codec.size and specification.codec.size + header > (if specification.unreliable then UNRELIABLE else RELIABLE) then
				error("Ion: fixed payload exceeds frame limit for " .. key)
			end
			local codec = if options.compiled and options.compiled[specification.codec.signature] then options.compiled[specification.codec.signature](specification.codec) else specification.codec
			local entry: Entry = setmetatable({
				owner = state,
				id = id,
				header = header,
				name = key,
				codec = codec,
				direction = specification.direction,
				lossy = specification.unreliable,
				listeners = {},
				counter = newCounter(),
			}, {
				__index = Channel,
			})
			entry.visit = state.profile and not planFor(entry)
			if not entry.visit and header == 1 and (codec.readRun or codec.readBatch) and codec.size then
				entry.stride, entry.readRun, entry.scan = codec.size + 1, codec.readRun, codec.scanFields
			end
			entry.fuse = state.fusion and entry.direction == "serverToClient" and not entry.lossy and entry.stride and codec.scanFields ~= nil
			entry.runs = state.runs and not entry.lossy and header == 1 and codec._compiled == true and not codec._ops and not entry.visit
			state.ids[id], client[key] = entry, entry
			table.insert(parts, `{id}/{key}/{specification.direction}/{specification.unreliable}/{specification.codec.signature}` .. (if entry.runs then "/runs1" elseif entry.fuse then "/fusion1/" .. state.fusion else ""))
		end
	end
	-- Validate before opening the remotes and snapshot each pool across the
	-- potentially yielding client connection.
	local pools: { [string]: { Actor } }? = nil
	if options.parallel ~= nil then
		assert(type(options.parallel) == "table" and getmetatable(options.parallel) == nil, "Ion: parallel must map event names to Actor arrays")
		pools = {}
		for event, workers in options.parallel do
			assert(schema[event] and not schema[event].isQuery, "Ion: expected an event for parallel delivery")
			assert(type(workers) == "table" and getmetatable(workers) == nil and #workers > 0, "Ion: expected an Actor array")
			local pool: { Actor } = {}
			for index, actor in workers do
				assert(index == #pool + 1 and typeof(actor) == "Instance" and actor:IsA("Actor"), "Ion: invalid Actor array")
				assert(not table.find(pool, actor), "Ion: duplicate Actor")
				table.insert(pool, actor)
			end
			pools[event] = pool
		end
	end
	state.io = open(name, "ion2|" .. table.concat(parts, "|"), timeout, function(player: unknown, data: unknown, lossy: boolean)
		receive(state, player, data, lossy)
	end, if state.batch
		then function()
			flush(state)
		end
		else nil, state.pooled)
	local transport: Transport = state.io
	if transport.onLeave then
		transport.onLeave(function(player: unknown)
			state.flushGen += 1
			if state.incoming then
				state.incoming[player] = nil
			end
		end)
	end
	if state.runs and state.io.server then
		state.incoming = {}
	end
	if options.sync then
		state.io.dispatch = function(listener: Handler, ...: any)
			local success, failure = pcall(listener, ...)
			if not success then
				warn("Ion handler failed", failure)
			end
		end
	end
	local layouts: { [string]: Entry } = {}
	for _, entry in state.ids do
		if entry.isQuery then
			continue
		end
		if (entry.direction == "clientToServer") == state.io.server then
			entry.inbound = entry.lossy
			if pools and pools[entry.name] then
				routeBatches(entry, "Ion:" .. name .. ":" .. entry.name, pools[entry.name], state.io.server)
			end
		end
		if entry.inbound ~= nil and not entry.visit then
			if entry.codec.size then
				entry.frameBytes = entry.header + entry.codec.size
				entry.readInteger = entry.codec.readInteger
			elseif entry.header == 1 then
				entry.isFrame = entry.codec.isFrame
			end
			if entry.stride and entry.codec.readMixed then
				local lkey = (if entry.lossy then "U" else "R") .. entry.codec.signature
				local first = layouts[lkey]
				if first then
					local layout: { [number]: Entry } = first.layout or {}
					layout[first.id] = first
					first.layout = layout
					layout[entry.id], entry.layout = entry, layout
				else
					layouts[lkey] = entry
				end
			end
		end
		if entry.codec._compiled then
			bindSender(state, entry, options.trustedSend == true, schema[entry.name].serverChecks)
		end
	end
	if options.inspect ~= false and transport.inspect then
		transport.inspect(function(includeFields: boolean)
			return state.generation, snapshot(state, includeFields, true)
		end)
	end
	return client
end
return table.freeze(Network)
