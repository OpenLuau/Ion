--!strict
--!optimize 2

-- Track B: Compressed Networking Pareto & Protocol Scenarios.
-- Measures 2D CPU (encode + decode us) vs Wire Bytes (raw + Zstd-L1 via hex sample) vs 900B MTU,
-- plus 1->N server fanout, RPC round-trip, and hostile malformed buffer rejection.

local Types = require("../adapters/types")
local harness = require("../harness")
local workloads = require("./workloads")

type Adapter = Types.Adapter

local SAMPLES = 11
local WARMUPS = 2
local sink: any = nil

local HEX = "0123456789abcdef"
local function toHex(b: buffer): string
	local len = buffer.len(b)
	local out = table.create(len * 2) :: { string }
	local o = 1
	for i = 0, len - 1 do
		local v = buffer.readu8(b, i)
		local hi = bit32.rshift(v, 4) + 1
		local lo = bit32.band(v, 15) + 1
		out[o] = string.sub(HEX, hi, hi)
		out[o + 1] = string.sub(HEX, lo, lo)
		o += 2
	end
	return table.concat(out)
end

local function sampleLoopUs(iters: number, fn: () -> any): { number }
	for _ = 1, math.max(8, iters // 4) do
		sink = fn()
	end
	harness.gc()
	local out = table.create(SAMPLES) :: { number }
	for s = 1, SAMPLES do
		local t0 = os.clock()
		for _ = 1, iters do
			sink = fn()
		end
		local dt = os.clock() - t0
		harness.checkDeadline(dt, "pareto")
		out[s] = (dt * 1e6) / iters
	end
	return out
end

local M = {}

function M.runParetoWorkloads(adapter: Adapter): { any }
	local rows: { any } = {}
	local variants = adapter.paretoVariants or {}
	local snapBase, snapDirty = workloads.snapshotEntities(100, 0.1)
	local mtuPool = workloads.mtuEntities(128)

	-- 1) Entity Snapshot 100 (full) + Entity Delta 10% dirty
	for _, variant in variants do
		local h = variant.setup("entity_snapshot_100")
		if h then
			local ok, err = pcall(function()
				local prepBase = if h.prepare then h.prepare(snapBase) else snapBase
				local prepDirty = if h.prepare then h.prepare(snapDirty) else snapDirty
				local rawBuf = h.encode(prepBase)
				local dec = h.decode(rawBuf)
				local verifyDec = if h.normalizeDecoded then h.normalizeDecoded(dec) else dec
				local vOk, vErr = workloads.verifySnapshots(snapBase, verifyDec)
				harness.expect(vOk, `{variant.id}: {tostring(vErr)}`)

				local encUs = sampleLoopUs(60, function()
					return h.encode(prepBase)
				end)
				local decUs = sampleLoopUs(60, function()
					return h.decode(rawBuf)
				end)
				table.insert(rows, {
					workload = "entity_snapshot_100",
					adapter = adapter.manifest.name,
					variant = variant.id,
					label = variant.label,
					status = "ok",
					bytes = buffer.len(rawBuf),
					encodeSamplesUs = encUs,
					decodeSamplesUs = decUs,
					sampleHex = toHex(rawBuf),
				})

				-- Optional zero-alloc streaming view decode (onView / decodeEach) verified against exact checksum
				if h.decodeView then
					local expectedSum = 0
					for i = 1, #snapBase do
						expectedSum += snapBase[i].id + snapBase[i].hp
					end
					local gotSum = h.decodeView(rawBuf)
					harness.expect(gotSum == expectedSum, `{variant.id} decodeView checksum {gotSum} ~= {expectedSum}`)
					local viewUs = sampleLoopUs(80, function()
						return (h.decodeView :: any)(rawBuf)
					end)
					table.insert(rows, {
						workload = "snapshot_view_100",
						adapter = adapter.manifest.name,
						variant = variant.id .. "_view",
						label = variant.label .. " (onView)",
						status = "ok",
						bytes = buffer.len(rawBuf),
						encodeSamplesUs = encUs,
						decodeSamplesUs = viewUs,
						sampleHex = toHex(rawBuf),
					})
				end

				-- Delta 10% dirty: use native delta if supported, else measure full snapshot cost honestly
				if h.encodeDelta and h.decodeDelta then
					local dBuf = h.encodeDelta(prepBase, prepDirty)
					local dDec = h.decodeDelta(prepBase, dBuf)
					local verifyDelta = if h.normalizeDecoded then h.normalizeDecoded(dDec) else dDec
					local dOk, dErr = workloads.verifySnapshots(snapDirty, verifyDelta)
					harness.expect(dOk, `{variant.id} delta: {tostring(dErr)}`)
					local dEncUs = sampleLoopUs(80, function()
						return (h.encodeDelta :: any)(prepBase, prepDirty)
					end)
					local dDecUs = sampleLoopUs(80, function()
						return (h.decodeDelta :: any)(prepBase, dBuf)
					end)
					table.insert(rows, {
						workload = "entity_delta_10pct",
						adapter = adapter.manifest.name,
						variant = variant.id,
						label = variant.label .. " (delta)",
						status = "ok",
						bytes = buffer.len(dBuf),
						encodeSamplesUs = dEncUs,
						decodeSamplesUs = dDecUs,
						sampleHex = toHex(dBuf),
					})
				else
					local dBuf = h.encode(prepDirty)
					local dEncUs = sampleLoopUs(60, function()
						return h.encode(prepDirty)
					end)
					local dDecUs = sampleLoopUs(60, function()
						return h.decode(dBuf)
					end)
					table.insert(rows, {
						workload = "entity_delta_10pct",
						adapter = adapter.manifest.name,
						variant = variant.id,
						label = variant.label .. " (full resend)",
						status = "ok",
						bytes = buffer.len(dBuf),
						encodeSamplesUs = dEncUs,
						decodeSamplesUs = dDecUs,
						sampleHex = toHex(dBuf),
					})
				end
			end)
			if h.destroy then
				pcall(h.destroy)
			end
			if not ok then
				table.insert(rows, {
					workload = "entity_snapshot_100",
					adapter = adapter.manifest.name,
					variant = variant.id,
					label = variant.label,
					status = "error",
					detail = tostring(err),
				})
			end
		end

		-- 2) Unreliable <= 900B MTU capacity + encode/decode speed
		local m = variant.setup("mtu_900_unreliable")
		if m then
			local ok, err = pcall(function()
				local n = if m.meta and m.meta.entitiesIn900B then m.meta.entitiesIn900B else 40
				local slice = table.create(n)
				for i = 1, n do
					slice[i] = mtuPool[i]
				end
				local prepSlice = if m.prepare then m.prepare(slice) else slice
				local rawBuf = m.encode(prepSlice)
				harness.expect(buffer.len(rawBuf) <= 900, `{variant.id} mtu > 900B: {buffer.len(rawBuf)}`)
				local dec = m.decode(rawBuf)
				local verifyDec = if m.normalizeDecoded then m.normalizeDecoded(dec) else dec
				local vOk, vErr = workloads.verifyMtuEntities(slice, verifyDec)
				harness.expect(vOk, `{variant.id} mtu verify: {tostring(vErr)}`)
				local encUs = sampleLoopUs(80, function()
					return m.encode(prepSlice)
				end)
				local decUs = sampleLoopUs(80, function()
					return m.decode(rawBuf)
				end)
				table.insert(rows, {
					workload = "mtu_900_unreliable",
					adapter = adapter.manifest.name,
					variant = variant.id,
					label = variant.label,
					status = "ok",
					bytes = buffer.len(rawBuf),
					entitiesIn900B = n,
					encodeSamplesUs = encUs,
					decodeSamplesUs = decUs,
					sampleHex = toHex(rawBuf),
				})
			end)
			if m.destroy then
				pcall(m.destroy)
			end
			if not ok then
				table.insert(rows, {
					workload = "mtu_900_unreliable",
					adapter = adapter.manifest.name,
					variant = variant.id,
					label = variant.label,
					status = "error",
					detail = tostring(err),
				})
			end
		end
	end

	-- 3) Server 1->N Fanout (32 and 100 players: broadcast 1 Mixed + 10% personalized u8)
	for _, nPlayers in { 32, 100 } do
		local wid = `fanout_{nPlayers}`
		local pair = adapter.createPair("download", nPlayers)
		local mixedVals = workloads.mixed(2, `fan_{nPlayers}`)
		local ok, err = pcall(function()
			local got = 0
			local unsub1 = pair.on("Mixed", function()
				got += 1
			end)
			local unsub2 = pair.on("SingleU8", function()
				got += 1
			end)
			local persCount = math.max(1, nPlayers // 10)
			local expectedGot = nPlayers + persCount
			local function step(): (number, number)
				got = 0
				local t0 = os.clock()
				if pair.broadcast then
					pair.broadcast("Mixed", mixedVals[1])
				else
					for p = 1, nPlayers do
						pair.send("Mixed", mixedVals[1], p)
					end
				end
				for p = 1, persCount do
					pair.send("SingleU8", p % 256, p)
				end
				pair.flush()
				local t1 = os.clock()
				local _, recipientBytes = pair.deliver()
				if got ~= expectedGot then
					harness.fail("wrong", `{wid}: fanout delivered {got}/{expectedGot}`)
				end
				return (t1 - t0) * 1e6, recipientBytes
			end

			for _ = 1, WARMUPS do
				step()
			end
			harness.gc()
			local samples = table.create(SAMPLES) :: { number }
			local lastBytes = 0
			for s = 1, SAMPLES do
				local acc = 0
				for _ = 1, 25 do
					local u, b = step()
					acc += u
					lastBytes = b
				end
				samples[s] = acc / 25
			end
			unsub1()
			unsub2()
			table.insert(rows, {
				workload = wid,
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = adapter.manifest.name,
				status = "ok",
				bytes = lastBytes,
				encodeSamplesUs = samples,
				decodeSamplesUs = { 0 },
			})
		end)
		pcall(pair.destroy)
		if not ok then
			table.insert(rows, {
				workload = wid,
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = adapter.manifest.name,
				status = "error",
				detail = tostring(err),
			})
		end
	end

	-- 4) RPC Lookup round-trip
	if adapter.manifest.capabilities.rpc then
		local pair = adapter.createPair("upload", 1)
		local ok, err = pcall(function()
			local unsub = (pair.rpcHandle :: any)(function(req: number)
				return req % 2 == 0
			end)
			local samples = sampleLoopUs(100, function()
				return (pair.rpcCall :: any)(42)
			end)
			unsub()
			table.insert(rows, {
				workload = "rpc_lookup",
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = adapter.manifest.name,
				status = "ok",
				bytes = 0,
				encodeSamplesUs = samples,
				decodeSamplesUs = { 0 },
			})
		end)
		pcall(pair.destroy)
		if not ok then
			table.insert(rows, {
				workload = "rpc_lookup",
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = adapter.manifest.name,
				status = "error",
				detail = tostring(err),
			})
		end
	else
		table.insert(rows, {
			workload = "rpc_lookup",
			adapter = adapter.manifest.name,
			variant = adapter.manifest.name,
			label = adapter.manifest.name,
			status = "unsupported",
			detail = "no native RPC",
		})
	end

	-- 5) Hostile malformed decode resilience + rejection time
	do
		local pair = adapter.createPair("upload", 1)
		local ok, err = pcall(function()
			if not pair.deliverRaw then
				harness.fail("unsupported", "no deliverRaw hook")
			end
			local hostiles = workloads.buildHostileBuffers(pair)
			local COUNT_ITERS = 100
			local badCallbacks = 0
			local u1 = pair.on("SingleU8", function()
				badCallbacks += 1
			end)
			local u2 = pair.on("Mixed", function()
				badCallbacks += 1
			end)
			local u3 = pair.on("EntitiesFrame", function()
				badCallbacks += 1
			end)
			local samples = sampleLoopUs(COUNT_ITERS, function()
				for i = 1, #hostiles do
					pcall(pair.deliverRaw :: any, hostiles[i].data)
				end
				return nil
			end)
			-- Separate warmup/timing from callback leak counting across a clean measurement window.
			badCallbacks = 0
			for _ = 1, COUNT_ITERS do
				for i = 1, #hostiles do
					pcall(pair.deliverRaw :: any, hostiles[i].data)
				end
			end
			u1()
			u2()
			u3()
			table.insert(rows, {
				workload = "hostile_decode",
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = adapter.manifest.name,
				status = "ok",
				bytes = 0,
				leakedCallbacks = badCallbacks,
				hostileFrames = COUNT_ITERS * #hostiles,
				encodeSamplesUs = { 0 },
				decodeSamplesUs = samples,
			})
		end)
		pcall(pair.destroy)
		if not ok then
			table.insert(rows, {
				workload = "hostile_decode",
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = adapter.manifest.name,
				status = "error",
				detail = tostring(err),
			})
		end
	end

	-- 6) Bulk Batch 1000: native sendMany (Wire v2.1 254 batch opcode) vs single-event send()
	do
		local pair = adapter.createPair("download", 1)
		local batchVals = table.create(1000)
		for i = 1, 1000 do
			batchVals[i] = (i - 1) % 256
		end
		local ok, err = pcall(function()
			local got = 0
			local unsub: () -> ()
			if pair.sendMany and pair.onBatch then
				unsub = pair.onBatch("SingleU8", function(items: { any })
					got += #items
				end)
			else
				unsub = pair.on("SingleU8", function()
					got += 1
				end)
			end
			local function step(): (number, number)
				got = 0
				local t0 = os.clock()
				if pair.sendMany then
					pair.sendMany("SingleU8", batchVals, 1)
				else
					for i = 1, 1000 do
						pair.send("SingleU8", batchVals[i], 1)
					end
				end
				pair.flush()
				local _, totalBytes = pair.deliver()
				local dt = (os.clock() - t0) * 1e6
				if got ~= 1000 then
					harness.fail("wrong", `bulk_batch_1000 delivered {got}/1000`)
				end
				return dt, totalBytes
			end
			for _ = 1, WARMUPS do
				step()
			end
			harness.gc()
			local samples = table.create(SAMPLES) :: { number }
			local wireBytes = 0
			for s = 1, SAMPLES do
				local dt, wb = step()
				samples[s] = dt
				wireBytes = wb
			end
			unsub()
			table.insert(rows, {
				workload = "bulk_batch_1000",
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = if pair.sendMany then adapter.manifest.name .. " (sendMany)" else adapter.manifest.name .. " (send x1000)",
				status = "ok",
				bytes = wireBytes,
				encodeSamplesUs = samples,
				decodeSamplesUs = { 0 },
			})
		end)
		pcall(pair.destroy)
		if not ok then
			table.insert(rows, {
				workload = "bulk_batch_1000",
				adapter = adapter.manifest.name,
				variant = adapter.manifest.name,
				label = adapter.manifest.name,
				status = "error",
				detail = tostring(err),
			})
		end
	end

	return rows
end

return M
