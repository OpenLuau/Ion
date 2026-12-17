--!strict
--!optimize 2
--!native

-- Parallel inbound decodeSafe worker running inside a cloned InboundActor.
-- Decodes and validates raw client bursts off the main thread via Ion.attachWorker,
-- then increments the SharedTable completion counter once the batch is validated.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SharedTableRegistry = game:GetService("SharedTableRegistry")
local Shared: any = (require :: any)(ReplicatedStorage:WaitForChild("SharedWorkload"))
local Ion = Shared.Ion

local actor = script:GetActor()
if actor == nil then
	return
end

local poolName = (actor:GetAttribute("IonPoolName") :: string?) or "InboundBench"
local workerIndex = (actor:GetAttribute("IonWorkerIndex") :: number?) or 1
local doneTable = SharedTableRegistry:GetSharedTable("IonBenchDone_" .. poolName)

Ion.attachWorker(Shared.Schema, {
	name = poolName,
	actor = actor,
	workerIndex = workerIndex,
	isServer = true,
	onBatch = {
		ClientAction = function(_player: any, items: { any })
			-- Realistic server-side physics/validation pass over decoded items
			local acc = 0
			for i = 1, #items do
				local it = items[i]
				acc += it.seq + it.slot + it.flags
			end
			if doneTable ~= nil then
				SharedTable.increment(doneTable, "items", #items)
				SharedTable.increment(doneTable, "done", 1)
				if acc < 0 then
					SharedTable.increment(doneTable, "neg", 1)
				end
			end
		end,
	},
})
