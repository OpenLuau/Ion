--!strict
--!optimize 2
--!native

-- Roblox Studio Parallel Luau crossover benchmark for Ion v0.2.
-- Measures real wall-clock latency for Serial (0 Actors) vs 2, 4, and 8 Actors across:
--   1. Outbound per-player spatial interest culling + Ion.soa frame encoding + SharedTable outbox drain
--   2. Inbound raw-buffer atomic decodeSafe + validation across 4/16/32/64 client bursts
--
-- Build and run in Roblox Studio:
--   rojo build parallel.project.json -o /tmp/ion_parallel.rbxl
--   Open /tmp/ion_parallel.rbxl in Studio and press Run (F8).

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerStorage = game:GetService("ServerStorage")
local SharedTableRegistry = game:GetService("SharedTableRegistry")

local Shared: any = (require :: any)(ReplicatedStorage:WaitForChild("SharedWorkload"))
local Ion = Shared.Ion

local templates = ServerStorage:WaitForChild("WorkerTemplates")
local fanoutTemplate = templates:WaitForChild("FanoutActor") :: Actor
local inboundTemplate = templates:WaitForChild("InboundActor") :: Actor

local actorRoot = Instance.new("Folder")
actorRoot.Name = "IonBenchActors"
actorRoot.Parent = game:GetService("ServerScriptService")

local frames = Ion.frameCodec(Shared.Schema)
local ACTOR_COUNTS = { 0, 2, 4, 8 }

local function median(samples: { number }): number
	table.sort(samples)
	local n = #samples
	if n == 0 then
		return 0
	end
	if n % 2 == 1 then
		return samples[(n + 1) // 2]
	end
	return (samples[n // 2] + samples[n // 2 + 1]) * 0.5
end

local function waitUntil(pred: () -> boolean, timeoutSec: number)
	local deadline = os.clock() + timeoutSec
	while not pred() do
		if os.clock() > deadline then
			error("Ion ParallelBench: timed out waiting for Actor workers")
		end
		RunService.Heartbeat:Wait()
	end
end

local function spawnWorkers(template: Actor, poolName: string, count: number, outboxName: string?): ({ Actor }, any, string)
	local doneKey = "IonBenchDone_" .. poolName
	local doneTable = SharedTable.new({ done = 0, items = 0, neg = 0 })
	SharedTableRegistry:SetSharedTable(doneKey, doneTable)

	local actors = table.create(count) :: { Actor }
	for i = 1, count do
		local clone = template:Clone()
		clone.Name = `{poolName}_{i}`
		clone:SetAttribute("IonPoolName", poolName)
		clone:SetAttribute("IonWorkerIndex", i)
		clone:SetAttribute("IonWorkerCount", count)
		if outboxName ~= nil then
			clone:SetAttribute("IonOutboxName", outboxName)
		end
		clone.Parent = actorRoot
		actors[i] = clone
	end

	waitUntil(function()
		for i = 1, count do
			if actors[i]:GetAttribute("Ready") ~= true then
				return false
			end
		end
		return true
	end, 10)

	return actors, doneTable, doneKey
end

local function benchFanoutCase(playerCount: number, entityCount: number, rounds: number)
	local worldBuf = Shared.buildWorldBuffer(entityCount, playerCount, 1)
	local results: { [number]: number } = {}

	for _, nActors in ACTOR_COUNTS do
		if nActors == 0 then
			-- Serial baseline on main thread
			local samples = table.create(rounds) :: { number }
			for r = 1, rounds do
				local t0 = os.clock()
				local sentBytes = 0
				for p = 1, playerCount do
					local buf = Shared.buildPlayerSnapshotFrame(worldBuf, p, frames.WorldSnapshot)
					sentBytes += buffer.len(buf)
				end
				samples[r] = (os.clock() - t0) * 1e6
				assert(sentBytes > 0)
			end
			results[0] = median(samples)
		else
			local poolName = `Fan_{playerCount}_{entityCount}_{nActors}`
			local outbox = Ion.createOutbox(poolName, nActors)
			local actors, doneTable, doneKey = spawnWorkers(fanoutTemplate, poolName, nActors, poolName)
			local pool = Ion.createPool(actors, poolName)

			local shards = table.create(nActors) :: { { number } }
			for i = 1, nActors do
				shards[i] = {}
			end
			for p = 1, playerCount do
				table.insert(shards[pool.shardFor(p)], p)
			end

			-- Warmup
			doneTable.done = 0
			pool.dispatchFanout(worldBuf, shards)
			waitUntil(function()
				return (doneTable.done :: number) >= nActors
			end, 5)
			outbox.clear()

			local samples = table.create(rounds) :: { number }
			for r = 1, rounds do
				doneTable.done = 0
				local t0 = os.clock()
				pool.dispatchFanout(worldBuf, shards)
				waitUntil(function()
					return (doneTable.done :: number) >= nActors
				end, 5)
				local drained = 0
				outbox.drain(function(_peer, _buf, _lossy)
					drained += 1
				end)
				samples[r] = (os.clock() - t0) * 1e6
				assert(drained == playerCount, `expected {playerCount} drained frames, got {drained}`)
			end
			results[nActors] = median(samples)

			pool.destroy()
			outbox.destroy()
			for i = 1, nActors do
				actors[i]:Destroy()
			end
			SharedTableRegistry:SetSharedTable(doneKey, nil)
		end
	end

	local base = results[0]
	print(string.format("[Fanout %3dp x %4de] Serial: %7.1f us | 2A: %7.1f us (%.2fx) | 4A: %7.1f us (%.2fx) | 8A: %7.1f us (%.2fx)", playerCount, entityCount, base, results[2], base / math.max(results[2], 1e-6), results[4], base / math.max(results[4], 1e-6), results[8], base / math.max(results[8], 1e-6)))
end

local function benchInboundCase(burstCount: number, msgsPerPacket: number, rounds: number)
	local packet = Shared.buildInboundBurst(frames.ClientAction, msgsPerPacket)
	local results: { [number]: number } = {}

	for _, nActors in ACTOR_COUNTS do
		if nActors == 0 then
			local samples = table.create(rounds) :: { number }
			for r = 1, rounds do
				local t0 = os.clock()
				local total = 0
				for _ = 1, burstCount do
					local items, err = frames.ClientAction.decodeSafe(packet)
					assert(err == nil and items ~= nil)
					for j = 1, #items do
						local it = items[j]
						total += it.seq + it.slot + it.flags
					end
				end
				samples[r] = (os.clock() - t0) * 1e6
				assert(total > 0)
			end
			results[0] = median(samples)
		else
			local poolName = `In_{burstCount}_{msgsPerPacket}_{nActors}`
			local actors, doneTable, doneKey = spawnWorkers(inboundTemplate, poolName, nActors, nil)
			local pool = Ion.createPool(actors, poolName)

			-- Warmup
			doneTable.done = 0
			for p = 1, burstCount do
				pool.forwardRaw(p, p, packet, true)
			end
			waitUntil(function()
				return (doneTable.done :: number) >= burstCount
			end, 5)

			local samples = table.create(rounds) :: { number }
			for r = 1, rounds do
				doneTable.done = 0
				local t0 = os.clock()
				for p = 1, burstCount do
					pool.forwardRaw(p, p, packet, true)
				end
				waitUntil(function()
					return (doneTable.done :: number) >= burstCount
				end, 5)
				samples[r] = (os.clock() - t0) * 1e6
			end
			results[nActors] = median(samples)

			pool.destroy()
			for i = 1, nActors do
				actors[i]:Destroy()
			end
			SharedTableRegistry:SetSharedTable(doneKey, nil)
		end
	end

	local base = results[0]
	print(string.format("[Inbound %2d pkts x %2d] Serial: %7.1f us | 2A: %7.1f us (%.2fx) | 4A: %7.1f us (%.2fx) | 8A: %7.1f us (%.2fx)", burstCount, msgsPerPacket, base, results[2], base / math.max(results[2], 1e-6), results[4], base / math.max(results[4], 1e-6), results[8], base / math.max(results[8], 1e-6)))
end

print("=== Ion v0.2 Roblox Studio Parallel Luau Crossover Benchmark ===")
benchFanoutCase(16, 128, 7)
benchFanoutCase(32, 512, 7)
benchFanoutCase(64, 512, 7)
benchFanoutCase(100, 1024, 5)

benchInboundCase(4, 32, 7)
benchInboundCase(16, 32, 7)
benchInboundCase(32, 64, 7)
benchInboundCase(64, 64, 5)

actorRoot:Destroy()
print("=== Parallel Luau Benchmark Complete ===")
