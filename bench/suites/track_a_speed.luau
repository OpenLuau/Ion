--!strict
--!optimize 2

-- Track A: Matched-Semantics Speed suite.
-- All workloads use moving / mixed inputs, equal logical schemas, and independent ownership.
-- Returns full per-sample microsecond distributions plus wire bytes & delivery counters.

local Types = require("../adapters/types")
local harness = require("../harness")
local workloads = require("./workloads")

type Adapter = Types.Adapter

local SAMPLES = 15
local WARMUPS = 2

local M = {}

export type TrackAResult = {
	samplesUs: { number },
	sendUs: { number },
	recvUs: { number },
	bytes: number,
	packets: number,
	delivered: number,
	expected: number,
}

local function runBurstCase(adapter: Adapter, direction: Types.Direction, event: string, inputs: { any }): TrackAResult
	local pair = adapter.createPair(direction, 1)
	local count = 0
	local expectedCount = #inputs
	local unsub = pair.on(event, function()
		count += 1
	end)

	local function executeOnce(): (number, number, number, number)
		count = 0
		local t0 = os.clock()
		for i = 1, expectedCount do
			pair.send(event, inputs[i], 1)
		end
		pair.flush()
		local t1 = os.clock()
		local nPkt, nBytes = pair.deliver()
		local t2 = os.clock()
		return (t1 - t0) * 1e6, (t2 - t1) * 1e6, nPkt, nBytes
	end

	local ok, resultOrErr = pcall(function(): TrackAResult
		-- Warmup + verify delivery completeness
		local lastPkt, lastBytes = 0, 0
		for _ = 1, WARMUPS do
			local _, _, p, b = executeOnce()
			lastPkt, lastBytes = p, b
			if count ~= expectedCount then
				harness.fail("limit-exceeded", `incomplete delivery: {count}/{expectedCount} ({lastBytes}B across {lastPkt} pkts)`)
			end
		end

		harness.gc()
		local totalSamples = table.create(SAMPLES) :: { number }
		local sendSamples = table.create(SAMPLES) :: { number }
		local recvSamples = table.create(SAMPLES) :: { number }
		local stop = os.clock() + harness.WALL
		local spent = 0
		for s = 1, SAMPLES do
			local sUs, rUs, p, b = executeOnce()
			if count ~= expectedCount then
				harness.fail("wrong", `delivery count dropped mid-run: {count}/{expectedCount}`)
			end
			local totUs = sUs + rUs
			harness.checkDeadline(totUs / 1e6, "burst")
			totalSamples[s] = totUs
			sendSamples[s] = sUs
			recvSamples[s] = rUs
			lastPkt, lastBytes = p, b
			spent += totUs / 1e6
			if spent > harness.BUDGET or os.clock() > stop then
				break
			end
		end

		return {
			samplesUs = totalSamples,
			sendUs = sendSamples,
			recvUs = recvSamples,
			bytes = lastBytes,
			packets = lastPkt,
			delivered = count,
			expected = expectedCount,
		}
	end)

	pcall(unsub)
	pcall(pair.destroy)
	if not ok then
		error(resultOrErr, 0)
	end
	return resultOrErr
end

-- Realistic 60 Hz mixed multi-event game frame (fits cleanly under 8 KB so all libraries compete).
local function runGameFrameCase(adapter: Adapter, direction: Types.Direction): TrackAResult
	local pair = adapter.createPair(direction, 1)
	local INNER = 20 -- aggregate 20 distinct per-tick frames per timed sample so timer resolution is crisp
	local frames = table.create(INNER) :: { { u8s: { number }, mixed: { any }, ents: { { any } }, strBatch: { string } } }
	for f = 1, INNER do
		frames[f] = {
			u8s = workloads.singleU8(16, `gf_u8_{f}`),
			mixed = workloads.mixed(6, `gf_mix_{f}`),
			ents = workloads.entities(2, 16, `gf_ent_{f}`),
			strBatch = workloads.strings(1, 6, `gf_str_{f}`)[1],
		}
	end
	local expectedCount = 16 + 6 + 2 + 1

	local count = 0
	local unsubs = {
		pair.on("SingleU8", function()
			count += 1
		end),
		pair.on("Mixed", function()
			count += 1
		end),
		pair.on("EntitiesFrame", function()
			count += 1
		end),
		pair.on("Strings", function()
			count += 1
		end),
	}

	local function executeOnce(): (number, number, number, number)
		local sendAcc, recvAcc, pkts, bytes = 0, 0, 0, 0
		for f = 1, INNER do
			local fr = frames[f]
			local u8s = fr.u8s
			local mixed = fr.mixed
			local ents = fr.ents
			local strBatch = fr.strBatch
			count = 0
			local t0 = os.clock()
			for i = 1, #u8s do
				pair.send("SingleU8", u8s[i], 1)
			end
			for i = 1, #mixed do
				pair.send("Mixed", mixed[i], 1)
			end
			for i = 1, #ents do
				pair.send("EntitiesFrame", ents[i], 1)
			end
			pair.send("Strings", strBatch, 1)
			pair.flush()
			local t1 = os.clock()
			local p, b = pair.deliver()
			local t2 = os.clock()
			if count ~= expectedCount then
				harness.fail("limit-exceeded", `game_frame incomplete delivery: {count}/{expectedCount}`)
			end
			sendAcc += (t1 - t0) * 1e6
			recvAcc += (t2 - t1) * 1e6
			pkts, bytes = p, b
		end
		return sendAcc / INNER, recvAcc / INNER, pkts, bytes
	end

	local ok, resultOrErr = pcall(function(): TrackAResult
		for _ = 1, WARMUPS do
			executeOnce()
		end
		harness.gc()
		local totalSamples = table.create(SAMPLES) :: { number }
		local sendSamples = table.create(SAMPLES) :: { number }
		local recvSamples = table.create(SAMPLES) :: { number }
		local lastPkt, lastBytes = 0, 0
		for s = 1, SAMPLES do
			local sUs, rUs, p, b = executeOnce()
			totalSamples[s] = sUs + rUs
			sendSamples[s] = sUs
			recvSamples[s] = rUs
			lastPkt, lastBytes = p, b
		end
		return {
			samplesUs = totalSamples,
			sendUs = sendSamples,
			recvUs = recvSamples,
			bytes = lastBytes,
			packets = lastPkt,
			delivered = expectedCount,
			expected = expectedCount,
		}
	end)

	for _, u in unsubs do
		pcall(u)
	end
	pcall(pair.destroy)
	if not ok then
		error(resultOrErr, 0)
	end
	return resultOrErr
end

M.cases = {
	{
		name = "single_u8/upload",
		group = "frame",
		run = function(a: Adapter)
			return runBurstCase(a, "upload", "SingleU8", workloads.singleU8(200, "a_u8_up"))
		end,
	},
	{
		name = "single_u8/download",
		group = "frame",
		run = function(a: Adapter)
			return runBurstCase(a, "download", "SingleU8", workloads.singleU8(200, "a_u8_dn"))
		end,
	},
	{
		name = "mixed_game_frame/upload",
		group = "frame",
		run = function(a: Adapter)
			return runGameFrameCase(a, "upload")
		end,
	},
	{
		name = "mixed_game_frame/download",
		group = "frame",
		run = function(a: Adapter)
			return runGameFrameCase(a, "download")
		end,
	},
	{
		name = "entities_frame/upload",
		group = "frame",
		run = function(a: Adapter)
			-- 20 sends x 40 entities (~4,860B) -> fits under Packet's 8KB cap!
			return runBurstCase(a, "upload", "EntitiesFrame", workloads.entities(20, 40, "a_ef_up"))
		end,
	},
	{
		name = "entities_frame/download",
		group = "frame",
		run = function(a: Adapter)
			return runBurstCase(a, "download", "EntitiesFrame", workloads.entities(20, 40, "a_ef_dn"))
		end,
	},
	{
		name = "mixed_burst/upload",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "upload", "Mixed", workloads.mixed(200, "a_mix_up"))
		end,
	},
	{
		name = "mixed_burst/download",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "download", "Mixed", workloads.mixed(200, "a_mix_dn"))
		end,
	},
	{
		name = "entities_burst/upload",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "upload", "EntitiesBurst", workloads.entities(200, 100, "a_eb_up"))
		end,
	},
	{
		name = "entities_burst/download",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "download", "EntitiesBurst", workloads.entities(200, 100, "a_eb_dn"))
		end,
	},
	{
		name = "booleans_burst/upload",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "upload", "Booleans", workloads.booleans(200, 1000, "a_bl_up"))
		end,
	},
	{
		name = "booleans_burst/download",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "download", "Booleans", workloads.booleans(200, 1000, "a_bl_dn"))
		end,
	},
	{
		name = "strings_burst/upload",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "upload", "Strings", workloads.strings(200, 100, "a_st_up"))
		end,
	},
	{
		name = "strings_burst/download",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "download", "Strings", workloads.strings(200, 100, "a_st_dn"))
		end,
	},
	{
		name = "vectors_burst/upload",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "upload", "Vectors", workloads.vectors(200, 100, "a_vc_up"))
		end,
	},
	{
		name = "vectors_burst/download",
		group = "burst",
		run = function(a: Adapter)
			return runBurstCase(a, "download", "Vectors", workloads.vectors(200, 100, "a_vc_dn"))
		end,
	},
}

return M
