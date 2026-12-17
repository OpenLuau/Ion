--!strict
--!optimize 2

-- GC, Allocation Churn, and Leak Detection Suite (inspired by luau-reactivity-benchmark/gc.luau).
-- Measures:
--   churnKB    : uncollected heap growth across 200 mixed bursts (short-lived allocation pressure)
--   collectUs  : timed full GC pass reclaiming burst garbage
--   liveUs     : timed full GC pass tracing a live 32-player network with listeners
--   retainedKB : memory kept after first build -> traffic -> destroy -> GC (one-time pools/caches)
--   steadyKB   : mean incremental KB retained per further cycle over 10 cycles (~0 confirms no leak)

local Types = require("../adapters/types")
local harness = require("../harness")
local workloads = require("./workloads")

type Adapter = Types.Adapter

local M = {}

export type MemoryReport = {
	churnKB: number,
	collectSamplesUs: { number },
	liveSamplesUs: { number },
	retainedKB: number,
	steadyKB: number,
	liveKB: number,
}

local function runTrafficCycle(adapter: Adapter, bursts: number, mixed: { any }, ents: { any })
	local pair = adapter.createPair("download", 8)
	local unsub1 = pair.on("Mixed", function() end)
	local unsub2 = pair.on("EntitiesFrame", function() end)
	for _ = 1, bursts do
		for i = 1, #mixed do
			pair.send("Mixed", mixed[i], (i % 8) + 1)
		end
		pair.send("EntitiesFrame", ents[1], 1)
		pair.flush()
		pair.deliver()
	end
	unsub1()
	unsub2()
	pair.destroy()
end

function M.measure(adapter: Adapter): MemoryReport
	local mixed = workloads.mixed(6, "gc_mix")
	local ents = workloads.entities(2, 16, "gc_ent")

	-- 1) Retained vs steady leak across repeated create/traffic/destroy cycles
	harness.gc()
	local baseKB = gcinfo()
	runTrafficCycle(adapter, 10, mixed, ents)
	harness.gc()
	local afterFirstKB = gcinfo()
	local retainedKB = math.max(0, afterFirstKB - baseKB)

	local CYCLES = 10
	local loopBase = gcinfo()
	for _ = 1, CYCLES do
		runTrafficCycle(adapter, 10, mixed, ents)
		harness.gc()
	end
	local steadyKB = math.max(0, (gcinfo() - loopBase) / CYCLES)

	-- 2) Uncollected burst allocation churn (200 bursts with NO GC in between) + reclaim time
	local pair = adapter.createPair("download", 1)
	local unsub1 = pair.on("Mixed", function() end)
	local unsub2 = pair.on("EntitiesFrame", function() end)

	local function doBurstBatch(nBursts: number)
		for _ = 1, nBursts do
			for i = 1, #mixed do
				pair.send("Mixed", mixed[i], 1)
			end
			pair.send("EntitiesFrame", ents[1], 1)
			pair.flush()
			pair.deliver()
		end
	end

	-- Warmup
	doBurstBatch(20)
	harness.gc()
	-- Accumulate positive per-burst gcinfo() deltas so mid-batch incremental GC sweeps cannot hide churn.
	local churnKB = 0
	local prevKB = gcinfo()
	for _ = 1, 200 do
		for i = 1, #mixed do
			pair.send("Mixed", mixed[i], 1)
		end
		pair.send("EntitiesFrame", ents[1], 1)
		pair.flush()
		pair.deliver()
		local curKB = gcinfo()
		local delta = curKB - prevKB
		if delta > 0 then
			churnKB += delta
		end
		prevKB = curKB
	end

	-- Timed GC reclaim after 200 bursts
	local collectSamples = table.create(9) :: { number }
	for s = 1, 9 do
		harness.gc()
		doBurstBatch(150)
		local t0 = os.clock()
		harness.gc()
		collectSamples[s] = (os.clock() - t0) * 1e6
	end

	unsub1()
	unsub2()
	pair.destroy()
	harness.gc()

	-- 3) Live heap tracing cost across 32-player network
	local liveBase = gcinfo()
	local livePairs = table.create(8) :: { Types.Pair }
	for i = 1, 8 do
		local p = adapter.createPair("download", 32)
		p.on("Mixed", function() end)
		p.on("EntitiesFrame", function() end)
		p.send("Mixed", mixed[1], 1)
		p.flush()
		p.deliver()
		livePairs[i] = p
	end
	harness.gc()
	local liveKB = math.max(0, gcinfo() - liveBase)

	local liveSamples = table.create(9) :: { number }
	for s = 1, 9 do
		local t0 = os.clock()
		harness.gc()
		liveSamples[s] = (os.clock() - t0) * 1e6
	end

	for i = 1, #livePairs do
		livePairs[i].destroy()
	end
	harness.gc()

	return {
		churnKB = churnKB,
		collectSamplesUs = collectSamples,
		liveSamplesUs = liveSamples,
		retainedKB = retainedKB,
		steadyKB = steadyKB,
		liveKB = liveKB,
	}
end

return M
