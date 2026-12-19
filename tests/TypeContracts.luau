--!strict
-- Static consumer check for Ion v0.2 Luau New Solver type inference.
-- Requiring this module never opens a network.
local storage = game:GetService("ReplicatedStorage")
local Ion = require(storage.Ion)

local Sample = Ion.struct({
	id = Ion.u16,
	active = Ion.bool,
	action = Ion.enum({ Idle = true, Move = true, Attack = true }),
})
type SampleRow = Ion.Infer<typeof(Sample)>

local Samples = Ion.array(Sample, 32)
local SampleSoA = Ion.soa(Sample, { max = 32, delta = { "id" } })
local SampleSoACols = Ion.soaColumns(Sample, { max = 32, delta = { "id" } })
local SampleDelta = Ion.delta(Ion.keyedArray("id", Sample, 32))

local Change = Ion.tagged({
	add = Ion.struct({
		count = Ion.u8,
	}),
	remove = Ion.struct({
		reason = Ion.str(32),
	}),
}, "kind")

local RefBag = Ion.struct({
	owner = Ion.inst(),
	parts = Ion.array(Ion.inst("BasePart")),
})
type RefBagRow = Ion.Infer<typeof(RefBag)>
local _instAsCodec: Ion.Codec<Instance?> = Ion.inst("BasePart")
local _ = _instAsCodec

return function(player: Player, isServer: boolean, sampleBuf: buffer, soaBuf: buffer, changeBuf: buffer, deltaBuf: buffer)
	local rows: { SampleRow } = Ion.decode(Samples, sampleBuf)
	Ion.decodeEach(Samples, sampleBuf, function(i: number, row: any)
		assert(i >= 1 and row ~= nil)
	end)
	local countEach: number?, errEach: string? = Ion.decodeEachSafe(Samples, sampleBuf, function(i: number, row: any)
		assert(i >= 1 and row ~= nil)
	end)
	assert(type(countEach) == "number" and (errEach == nil or type(errEach) == "string"))
	local soaRows: { SampleRow } = Ion.decode(SampleSoA, soaBuf)
	local soaCols = Ion.decode(SampleSoACols, soaBuf)
	local firstColId: number = soaCols.id[1]
	local firstColActive: boolean = soaCols.active[1]
	local firstColAction: "Idle" | "Move" | "Attack" = soaCols.action[1]
	local reencodedCols: buffer = Ion.encode(SampleSoACols, soaCols)
	assert(firstColId >= 0 and type(firstColActive) == "boolean" and type(firstColAction) == "string" and buffer.len(reencodedCols) >= 0)
	local change = Ion.decode(Change, changeBuf)
	local boundDelta = Ion.bindDelta(SampleDelta, nil)
	local patched, err = boundDelta:decodeSafe(rows, deltaBuf)

	local schema = {
		Changed = Ion.toClient(Sample),
		Frames = Ion.toClient(SampleSoA),
		Move = Ion.toServer(Ion.u16, Ion.vec3, { unreliable = true, parallel = true }),
		Ready = Ion.toServer(Ion.bool),
		Batch6 = Ion.toServer(Ion.u8, Ion.u16, Ion.u32, Ion.bool, Ion.f32, Ion.str(16), { unreliable = true }),
		Snapshot8 = Ion.toClient(Ion.u8, Ion.u16, Ion.u32, Ion.i8, Ion.i16, Ion.i32, Ion.bool, Ion.str(16), { immediate = true }),
		Grab = Ion.toServer(Ion.u16, Ion.inst("BasePart")),
		Pick = Ion.toServer(Ion.inst("BasePart")),
		Bag = Ion.toServer(RefBag),
		Show = Ion.toClient(Ion.inst("BasePart")),
		Lookup = Ion.rpc(Ion.u16, Sample),
	}
	local frames = Ion.frameCodec(schema)
	local outbox = Ion.createOutbox("TypeCheckOutbox", 2)
	local pool = Ion.createPool({}, "TypeCheckPool")
	local net = Ion.net("Types", schema, { parallel = pool })

	local stats = net.stats()
	local sentCount: number = stats.Changed.sent
	assert(sentCount >= 0, "sent count must be non-negative")

	local response: SampleRow? = nil
	if isServer and #rows > 0 then
		net.Changed.send(player, rows[1])
		net.Changed.sendMany(player, rows)
		net.Changed.broadcast(rows[1])
		net.Changed.broadcastMany(rows)
		net.Changed.sendList({ player }, rows[1])
		net.Changed.sendExcept(player, rows[1])
		net.sendRaw(player, frames.Changed.encode(rows[1]), false, false)
		net.broadcastRaw(frames.Changed.encodeMany(rows), false, false)
		outbox.push(1, player.UserId, frames.Changed.encode(rows[1]), false)
		outbox.drain(function(_peer, _buf, _lossy) end)
		net.Snapshot8.send(player, 1, 2, 3, -1, -2, -3, true, "ok")
		net.Snapshot8.broadcast(1, 2, 3, -1, -2, -3, false, "all")
		net.Ready.onAsync(function(sender: Player, ready: boolean)
			local name: string = sender.Name
			local enabled: boolean = ready
			print(name, enabled)
		end)
		net.Ready.onBatch(function(sender: Player, flags: { boolean })
			print(sender.Name, #flags)
		end)
		net.Move.on(function(sender: Player, id: number, pos: Vector3)
			print(sender.Name, id, pos.X)
		end)
		net.Batch6.on(function(sender: Player, a: number, b: number, c: number, d: boolean, e: number, f: string)
			print(sender.Name, a, b, c, d, e, f)
		end)
		net.Grab.on(function(sender: Player, id: number, part: Instance?)
			print(sender.Name, id, if part ~= nil then part.Name else "not visible")
		end)
		net.Pick.on(function(sender: Player, part: Instance?)
			print(sender.Name, if part ~= nil then part.Name else "not visible")
		end)
		net.Bag.on(function(sender: Player, bag: RefBagRow)
			print(sender.Name, bag.owner, #bag.parts)
		end)
		net.Show.send(player, nil)
		net.Show.broadcast(nil)
		net.Show.sendList({ player }, nil)
		net.Show.sendExcept(player, nil)
		net.Lookup.handle(function(_sender: Player, id: number): SampleRow
			return { id = id, active = true, action = "Idle" }
		end)
	elseif not isServer then
		net.Ready.send(true)
		net.Grab.send(1, nil)
		net.Pick.send(nil)
		net.Bag.send({ owner = nil, parts = {} })
		net.Show.on(function(part: Instance?)
			print(if part ~= nil then part.Name else "not visible")
		end)
		net.Ready.sendMany({ true, false })
		net.Move.send(1, Vector3.new(1, 2, 3))
		net.Batch6.send(1, 2, 3, true, 1.5, "hi")
		net.Changed.on(function(row: SampleRow)
			local id: number = row.id
			local active: boolean = row.active
			print(id, active)
		end)
		net.Changed.onBatch(function(batch: { SampleRow })
			print(#batch)
		end)
		net.Frames.onView(function(idx: number, row: any)
			print(idx, row)
		end)
		net.Snapshot8.on(function(a: number, b: number, c: number, d: number, e: number, f: number, g: boolean, h: string)
			print(a, b, c, d, e, f, g, h)
		end)
		response = net.Lookup.call(1, 5)
	end

	local workerConn = Ion.attachWorker(schema, {
		name = "TypeCheckPool",
		isServer = isServer,
		outbox = outbox,
		on = {
			Move = function(_p: any, _id: number, _pos: Vector3) end,
		},
	})
	workerConn.Disconnect()
	outbox.destroy()
	pool.destroy()
	net.flush()
	net.destroy()
	return response, change, soaRows, soaCols, patched, err
end
