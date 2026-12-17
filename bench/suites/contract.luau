--!strict
--!optimize 2

-- Mandatory executable conformance suite (--verify).
-- Any failure blocks publishing benchmark results.

local Types = require("../adapters/types")
local harness = require("../harness")
local workloads = require("./workloads")

type Adapter = Types.Adapter

local M = {}

local function runRoundTrip(adapter: Adapter, direction: Types.Direction)
	local pair = adapter.createPair(direction, 1)
	local ok, err = pcall(function()
		local cases: { { event: string, values: { any } } } = {
			{ event = "SingleU8", values = workloads.singleU8(8, "c_u8") },
			{ event = "Mixed", values = workloads.mixed(4, "c_mix") },
			{ event = "EntitiesFrame", values = workloads.entities(2, 12, "c_ent") },
			{ event = "Booleans", values = workloads.booleans(2, 64, "c_bool") },
			{ event = "Strings", values = workloads.strings(2, 8, "c_str") },
			{ event = "Vectors", values = workloads.vectors(2, 8, "c_vec") },
		}

		for _, c in cases do
			local got: { any } = {}
			local unsub = pair.on(c.event, function(v: any)
				table.insert(got, v)
			end)
			for _, v in c.values do
				pair.send(c.event, harness.deepClone(v), 1)
			end
			pair.flush()
			local nPkt, nBytes = pair.deliver()
			unsub()
			harness.expect(nPkt > 0 and nBytes > 0, `{direction}/{c.event}: expected non-empty packets`)
			harness.expect(#got == #c.values, `{direction}/{c.event}: delivered {#got} of {#c.values}`)
			for i = 1, #c.values do
				harness.expect(harness.deepEqual(c.values[i], got[i], 1e-4), `{direction}/{c.event}: value mismatch at index {i}`)
			end
		end
	end)
	pcall(pair.destroy)
	if not ok then
		error(err, 0)
	end
end

local function checkOrderingAndMutation(adapter: Adapter)
	local pair = adapter.createPair("upload", 1)
	local ok, err = pcall(function()
		local order: { string } = {}
		local gotMixed: { any } = {}
		local u1 = pair.on("SingleU8", function(v: any)
			table.insert(order, `u8:{v}`)
		end)
		local u2 = pair.on("Mixed", function(v: any)
			table.insert(order, `mix:{v.id}`)
			table.insert(gotMixed, v)
		end)

		local m1 = workloads.mixed(2, "c_mut")
		local m1Copy = harness.deepClone(m1[1])
		local m2Copy = harness.deepClone(m1[2])

		pair.send("SingleU8", 11, 1)
		pair.send("Mixed", m1[1], 1)
		-- Mutate sender input immediately after send (before flush) to verify snapshot/encode-on-send semantics.
		m1[1].health = 0
		m1[1].name = "MUTATED"
		pair.send("SingleU8", 22, 1)
		pair.send("Mixed", m1[2], 1)

		pair.flush()
		pair.deliver()
		u1()
		u2()

		harness.expect(#order == 4, `ordering/mutation: expected 4 total deliveries, got {#order}`)
		local u8Seq: { string } = {}
		local mixSeq: { string } = {}
		for _, entry in order do
			if string.sub(entry, 1, 3) == "u8:" then
				table.insert(u8Seq, entry)
			elseif string.sub(entry, 1, 4) == "mix:" then
				table.insert(mixSeq, entry)
			end
		end
		harness.expect(#u8Seq == 2 and u8Seq[1] == "u8:11" and u8Seq[2] == "u8:22", `ordering/mutation: SingleU8 per-channel order mismatch (got {table.concat(u8Seq, ",")})`)
		harness.expect(#mixSeq == 2 and mixSeq[1] == `mix:{m1Copy.id}` and mixSeq[2] == `mix:{m2Copy.id}`, `ordering/mutation: Mixed per-channel order mismatch (got {table.concat(mixSeq, ",")})`)
		harness.expect(#gotMixed == 2, `ordering/mutation: expected 2 mixed deliveries, got {#gotMixed}`)
		harness.expect(harness.deepEqual(gotMixed[1], m1Copy, 1e-4), `sender mutation leaked into delivered Mixed[1] (got health={tostring(gotMixed[1].health)}, name={tostring(gotMixed[1].name)})`)
		harness.expect(harness.deepEqual(gotMixed[2], m2Copy, 1e-4), "Mixed[2] mismatch after interleaved send")
		-- Receiver ownership independence: mutating received table must not affect next identical send.
		gotMixed[1].health = 255
		gotMixed[1].name = "RX_MUTATED"
		local second: any = nil
		local u3 = pair.on("Mixed", function(v: any)
			second = v
		end)
		pair.send("Mixed", harness.deepClone(m1Copy), 1)
		pair.flush()
		pair.deliver()
		u3()
		harness.expect(second ~= nil and second ~= gotMixed[1] and harness.deepEqual(second, m1Copy, 1e-4), "receiver ownership violation: shared/mutated table returned across frames")

		-- Empty flush must be a clean no-op.
		local extraCalls = 0
		local u4 = pair.on("SingleU8", function()
			extraCalls += 1
		end)
		pair.flush()
		local nPkt, nBytes = pair.deliver()
		u4()
		harness.expect(extraCalls == 0 and nPkt == 0 and nBytes == 0, "empty flush produced traffic or callbacks")
	end)
	pcall(pair.destroy)
	if not ok then
		error(err, 0)
	end
end

local function checkDisconnectAndHostile(adapter: Adapter)
	local pair = adapter.createPair("upload", 1)
	local ok, err = pcall(function()
		local hits = 0
		local unsub = pair.on("SingleU8", function()
			hits += 1
		end)
		pair.send("SingleU8", 7, 1)
		pair.flush()
		pair.deliver()
		harness.expect(hits == 1, `disconnect: expected 1 hit before unsub, got {hits}`)

		unsub()
		pair.send("SingleU8", 8, 1)
		pair.flush()
		pair.deliver()
		harness.expect(hits == 1, `disconnect: listener fired after unsubscribe ({hits})`)

		-- Hostile malformed buffers must never crash the server or corrupt subsequent valid traffic.
		if pair.deliverRaw then
			local hostiles = workloads.buildHostileBuffers(pair)
			local badHits = 0
			local uBad1 = pair.on("SingleU8", function()
				badHits += 1
			end)
			local uBad2 = pair.on("Mixed", function()
				badHits += 1
			end)
			local uBad3 = pair.on("EntitiesFrame", function()
				badHits += 1
			end)
			for _, h in hostiles do
				pcall(pair.deliverRaw, h.data)
			end
			uBad1()
			uBad2()
			uBad3()

			local valSpec: any = adapter.manifest.validation
			local isStrictAtomic = (type(valSpec) == "string" and (string.find(valSpec, "strict", 1, true) ~= nil or string.find(valSpec, "atomic", 1, true) ~= nil)) or (type(valSpec) == "table" and valSpec.inboundServer == "strict-atomic")
			if isStrictAtomic then
				harness.expect(badHits == 0, `strict-atomic adapter leaked {badHits} callback(s) on hostile malformed frames`)
			end

			-- Server must still decode valid traffic cleanly afterwards.
			local validGot: number? = nil
			local uOk = pair.on("SingleU8", function(v: any)
				validGot = v
			end)
			pair.send("SingleU8", 99, 1)
			pair.flush()
			pair.deliver()
			uOk()
			harness.expect(validGot == 99, "server failed to recover valid traffic after hostile buffers")
		end
	end)
	pcall(pair.destroy)
	if not ok then
		error(err, 0)
	end
end

local function checkMultiPlayerIsolation(adapter: Adapter)
	local pair = adapter.createPair("download", 2)
	local ok, err = pcall(function()
		local got: { number } = {}
		local unsub = pair.on("SingleU8", function(v: any)
			table.insert(got, v)
		end)

		-- Sending only to player 1 must produce 1 delivery (must not leak to player 2).
		pair.send("SingleU8", 11, 1)
		pair.flush()
		local nPkt1 = pair.deliver()
		harness.expect(nPkt1 == 1 and #got == 1 and got[1] == 11, `multi_player: send to player 1 leaked or dropped (pkts={nPkt1}, got={#got}, val={tostring(got[1])})`)

		-- Sending only to player 2 must produce 1 delivery (must not leak to player 1).
		table.clear(got)
		pair.send("SingleU8", 22, 2)
		pair.flush()
		local nPkt2 = pair.deliver()
		harness.expect(nPkt2 == 1 and #got == 1 and got[1] == 22, `multi_player: send to player 2 leaked or dropped (pkts={nPkt2}, got={#got}, val={tostring(got[1])})`)

		-- Distinct sends to player 1 and player 2 in the same flush must deliver both cleanly.
		table.clear(got)
		pair.send("SingleU8", 101, 1)
		pair.send("SingleU8", 202, 2)
		pair.flush()
		local nPktBoth = pair.deliver()
		table.sort(got)
		harness.expect(nPktBoth == 2 and #got == 2 and got[1] == 101 and got[2] == 202, `multi_player: distinct player sends mismatch (pkts={nPktBoth}, got={#got})`)

		-- Broadcast (if supported) must deliver to both players.
		if pair.broadcast then
			table.clear(got)
			pair.broadcast("SingleU8", 77)
			pair.flush()
			pair.deliver()
			harness.expect(#got == 2 and got[1] == 77 and got[2] == 77, `multi_player: broadcast expected 2 deliveries of 77, got {#got}`)
		end

		unsub()
	end)
	pcall(pair.destroy)
	if not ok then
		error(err, 0)
	end
end

local function checkRpc(adapter: Adapter)
	if not adapter.manifest.capabilities.rpc then
		return
	end
	local pair = adapter.createPair("upload", 1)
	local ok, err = pcall(function()
		if not pair.rpcHandle or not pair.rpcCall then
			harness.fail("wrong", "adapter declares rpc capability but omits rpcHandle/rpcCall")
		end
		local unsub = (pair.rpcHandle :: any)(function(req: number)
			return req % 2 == 0
		end)
		local r1 = (pair.rpcCall :: any)(42)
		local r2 = (pair.rpcCall :: any)(43)
		unsub()
		harness.expect(r1 == true and r2 == false, `rpc returned wrong results: {tostring(r1)}, {tostring(r2)}`)
	end)
	pcall(pair.destroy)
	if not ok then
		error(err, 0)
	end
end

local function checkParetoRoundTrips(adapter: Adapter)
	local variants = adapter.paretoVariants
	if not variants then
		return
	end
	local snapBase, snapDirty = workloads.snapshotEntities(100, 0.1)
	local mtuAll = workloads.mtuEntities(100)
	for _, variant in variants do
		local s = variant.setup("entity_snapshot_100")
		if s then
			local ok, err = pcall(function()
				local prepBase = if s.prepare then s.prepare(snapBase) else snapBase
				local prepDirty = if s.prepare then s.prepare(snapDirty) else snapDirty
				local b = s.encode(prepBase)
				harness.expect(type(b) == "buffer" and buffer.len(b) > 0, `{variant.id}: snapshot encode empty`)
				local dec = s.decode(b)
				local verifyDec = if s.normalizeDecoded then s.normalizeDecoded(dec) else dec
				local vOk, vErr = workloads.verifySnapshots(snapBase, verifyDec)
				harness.expect(vOk, `{variant.id} snapshot verify: {tostring(vErr)}`)
				if s.encodeDelta and s.decodeDelta then
					local db = s.encodeDelta(prepBase, prepDirty)
					harness.expect(type(db) == "buffer" and buffer.len(db) > 0, `{variant.id}: delta encode empty`)
					local dDec = s.decodeDelta(prepBase, db)
					local verifyDelta = if s.normalizeDecoded then s.normalizeDecoded(dDec) else dDec
					local dOk, dErr = workloads.verifySnapshots(snapDirty, verifyDelta)
					harness.expect(dOk, `{variant.id} delta verify: {tostring(dErr)}`)
				end
			end)
			if s.destroy then
				pcall(s.destroy)
			end
			if not ok then
				error(err, 0)
			end
		end

		local m = variant.setup("mtu_900_unreliable")
		if m then
			local ok, err = pcall(function()
				local n = if m.meta and m.meta.entitiesIn900B then m.meta.entitiesIn900B else 40
				local slice = table.create(n)
				for i = 1, n do
					slice[i] = mtuAll[i]
				end
				local prepSlice = if m.prepare then m.prepare(slice) else slice
				local b = m.encode(prepSlice)
				harness.expect(type(b) == "buffer" and buffer.len(b) <= 900, `{variant.id}: mtu batch exceeded 900B ({if type(b) == "buffer" then buffer.len(b) else -1}B for {n} entities)`)
				local dec = m.decode(b)
				local verifyDec = if m.normalizeDecoded then m.normalizeDecoded(dec) else dec
				local vOk, vErr = workloads.verifyMtuEntities(slice, verifyDec)
				harness.expect(vOk, `{variant.id} mtu verify: {tostring(vErr)}`)
			end)
			if m.destroy then
				pcall(m.destroy)
			end
			if not ok then
				error(err, 0)
			end
		end
	end
end

local function checkUpstreamRoundTrip(adapter: Adapter)
	local pair = adapter.createPair("upload", 1)
	local ok, err = pcall(function()
		local cases: { { event: string, values: { any } } } = {
			{
				event = "RelayState",
				values = {
					{ sequence = 42, entityId = 17, position = harness.vec3(12.5, 4.0, -9.25), yaw = 90.5, health = 85 },
				},
			},
			{
				event = "VNetMedium",
				values = {
					{
						id = 99,
						position = harness.vec3(10, 5, 2),
						look = harness.vec3(1, 2, 3),
						stats = { hp = 120, mana = 60, speed = 18 },
						tags = { "bench", "medium", "packet" },
					},
				},
			},
			{
				event = "VNetLarge",
				values = {
					{
						id = 7,
						position = harness.vec3(7, 7, 7),
						look = harness.vec3(1, 2, 0),
						samples = { 8, 9, 10, 11 },
						text = string.rep("x", 256),
						nested = { a = { 14, 15 }, b = { 21, 22 }, c = { ok = true, label = "large_7" } },
					},
				},
			},
			{
				event = "NetRayCar",
				values = {
					{ brand = "NetRay", carName = "Car42", carId = 42, available = true, dealers = 10, price = 5187.5 },
				},
			},
			{
				event = "CourierTokens",
				values = {
					{ gold = 1250, gems = 40, shards = 99999 },
				},
			},
			{
				event = "CourierSlot",
				values = {
					{ index = 1, item = { id = 301, kind = 2, rarity = 4, count = 5, durability = 75.5 } },
					{ index = 2, item = nil },
				},
			},
			{
				event = "BBInput",
				values = {
					{ move = 12, turn = -250, jump = true, sprint = false },
				},
			},
		}

		for _, c in cases do
			local got: { any } = {}
			local unsub = pair.on(c.event, function(v: any)
				table.insert(got, v)
			end)
			for _, v in c.values do
				pair.send(c.event, harness.deepClone(v), 1)
			end
			pair.flush()
			local nPkt, nBytes = pair.deliver()
			unsub()
			harness.expect(nPkt > 0 and nBytes > 0, `upstream/{c.event}: expected non-empty packets`)
			harness.expect(#got == #c.values, `upstream/{c.event}: delivered {#got} of {#c.values}`)
			for i = 1, #c.values do
				harness.expect(harness.deepEqual(c.values[i], got[i], 1e-4), `upstream/{c.event}: value mismatch at index {i}`)
			end
		end

		-- Zero-payload LyncEmpty check
		local emptyHits = 0
		local unsubEmpty = pair.on("LyncEmpty", function()
			emptyHits += 1
		end)
		pair.send("LyncEmpty", nil, 1)
		pair.send("LyncEmpty", nil, 1)
		pair.flush()
		pair.deliver()
		unsubEmpty()
		harness.expect(emptyHits == 2, `upstream/LyncEmpty: delivered {emptyHits} of 2`)

		-- Tagged union check (adapters without tagged unions cleanly report status == "unsupported")
		local abilityOk, abilityErr = pcall(function()
			local abilities: { any } = {
				{ Kind = "Dash", direction = harness.vec3(1, 0, -1) },
				{ Kind = "Heal", target = 12, amount = 450 },
				{ Kind = "Summon", creature = 3, at = harness.vec3(2, 4, 6), count = 2 },
			}
			local gotA: { any } = {}
			local uA = pair.on("CourierAbility", function(v: any)
				table.insert(gotA, v)
			end)
			for _, v in abilities do
				pair.send("CourierAbility", harness.deepClone(v), 1)
			end
			pair.flush()
			pair.deliver()
			uA()
			harness.expect(#gotA == #abilities, `upstream/CourierAbility: delivered {#gotA} of {#abilities}`)
			for i = 1, #abilities do
				harness.expect(harness.deepEqual(abilities[i], gotA[i], 1e-4), `upstream/CourierAbility mismatch at {i}`)
			end
		end)
		if not abilityOk then
			local isUnsupported = type(abilityErr) == "table" and (abilityErr :: any).status == "unsupported"
			if not isUnsupported then
				error(abilityErr, 0)
			end
		end
	end)
	pcall(pair.destroy)
	if not ok then
		error(err, 0)
	end

	-- 128-channel BlinkBlox ManyEvents routing check
	local mPair = adapter.createPair("download", 1, "many128")
	local mOk, mErr = pcall(function()
		local seen: { [string]: number } = {}
		local targets = { "Many001", "Many064", "Many128" }
		local unsubs = {}
		for _, ev in targets do
			table.insert(
				unsubs,
				mPair.on(ev, function(v: any)
					seen[ev] = v
				end)
			)
		end
		mPair.send("Many001", 11, 1)
		mPair.send("Many064", 64, 1)
		mPair.send("Many128", 128, 1)
		mPair.flush()
		mPair.deliver()
		for _, u in unsubs do
			u()
		end
		harness.expect(seen.Many001 == 11 and seen.Many064 == 64 and seen.Many128 == 128, `many128 routing mismatch: {tostring(seen.Many001)}, {tostring(seen.Many064)}, {tostring(seen.Many128)}`)
	end)
	pcall(mPair.destroy)
	if not mOk then
		error(mErr, 0)
	end
end

M.checks = {
	{
		name = "roundtrip_upload",
		scale = false,
		run = function(adapter: Adapter)
			runRoundTrip(adapter, "upload")
		end,
	},
	{
		name = "roundtrip_download",
		scale = false,
		run = function(adapter: Adapter)
			runRoundTrip(adapter, "download")
		end,
	},
	{
		name = "ordering_mutation",
		scale = false,
		run = checkOrderingAndMutation,
	},
	{
		name = "disconnect_hostile",
		scale = false,
		run = checkDisconnectAndHostile,
	},
	{
		name = "multi_player_isolation",
		scale = false,
		run = checkMultiPlayerIsolation,
	},
	{
		name = "rpc",
		scale = false,
		run = checkRpc,
	},
	{
		name = "pareto_roundtrip",
		scale = false,
		run = checkParetoRoundTrips,
	},
	{
		name = "upstream_roundtrip",
		scale = false,
		run = checkUpstreamRoundTrip,
	},
}

return M
