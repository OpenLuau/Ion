--!strict
--!optimize 2
--!native

-- Parallel outbound fanout worker running inside a cloned FanoutActor.
-- Performs per-player spatial interest culling + Ion.soa frame encoding in parallel,
-- writing finished buffers into its dedicated SharedTable outbox shard and incrementing
-- the SharedTable completion counter.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SharedTableRegistry = game:GetService("SharedTableRegistry")
local Shared: any = (require :: any)(ReplicatedStorage:WaitForChild("SharedWorkload"))
local Ion = Shared.Ion

local actor = script:GetActor()
if actor == nil then
	return
end

local poolName = (actor:GetAttribute("IonPoolName") :: string?) or "FanoutBench"
local workerIndex = (actor:GetAttribute("IonWorkerIndex") :: number?) or 1
local workerCount = (actor:GetAttribute("IonWorkerCount") :: number?) or 1
local outboxName = (actor:GetAttribute("IonOutboxName") :: string?) or poolName

local outbox = Ion.createOutbox(outboxName, workerCount)
local doneTable = SharedTableRegistry:GetSharedTable("IonBenchDone_" .. poolName)

Ion.attachWorker(Shared.Schema, {
	name = poolName,
	actor = actor,
	workerIndex = workerIndex,
	isServer = true,
	outbox = outbox,
	fanout = function(ctx, worldBuf: buffer, players: { any }?, _extra: any?)
		if players ~= nil then
			local frameCh = ctx.frames.WorldSnapshot
			for i = 1, #players do
				local playerIdx = players[i] :: number
				local frameBuf = Shared.buildPlayerSnapshotFrame(worldBuf, playerIdx, frameCh)
				ctx.emit(playerIdx, frameBuf, true)
			end
		end
		if doneTable ~= nil then
			SharedTable.increment(doneTable, "done", 1)
		end
	end,
})
