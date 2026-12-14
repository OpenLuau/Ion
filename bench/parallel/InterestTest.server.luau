--!native
local root = script.Parent
local compute = require(root.Interest)
local workers = {}
for index = 1, 8 do
	local actor = Instance.new("Actor")
	actor.Name = "Worker" .. index
	local worker = root.Template:Clone()
	worker.Enabled = true
	worker.Parent = actor
	actor.Parent = root
	workers[index] = actor
end
for _, actor in workers do
	if not actor:GetAttribute("Ready") then
		actor:GetAttributeChangedSignal("Ready"):Wait()
	end
end

local pending, total = 0, 0
local done = Instance.new("BindableEvent")
root.Completed.Event:Connect(function(value)
	total += value
	pending -= 1
	if pending == 0 then
		done:Fire()
	end
end)
local function median(values)
	table.sort(values)
	return values[(#values + 1) / 2]
end
-- Loop back real Ion frames on the server to isolate scheduling from transit.
local ion = game.ReplicatedStorage.Ion
local network, codec = require(ion.Network), require(ion.Serializer)
local request = codec.struct({
	id = codec.u16,
	count = codec.u16,
})
local schema = {
	Requests = network.event(1, request, {
		direction = "clientToServer",
	}),
}
local function makeClient(workerCount)
	local pool = table.move(workers, 1, workerCount, 1, {})
	local deliver
	local server = network.create("Lab", schema, {
		sync = true,
		parallel = if workerCount > 0
			then {
				Requests = pool,
			}
			else nil,
	}, function(_, _, _, receive)
		deliver = receive
		return {
			server = true,
		}
	end)
	assert(server:Describe().events[1].parallelWorkers == workerCount)
	if workerCount == 0 then
		server.Requests:OnServerBatch(function(_, batch)
			debug.profilebegin("Ion.Serial.Interest")
			total += compute(batch)
			debug.profileend()
		end)
	end
	return network.create("Lab", schema, {}, function()
		return {
			server = false,
			send = function(_, data, unreliable)
				deliver(root, data, unreliable)
			end,
		}
	end)
end
local counts = { 0, 2, 4, 8 }
local clients = {}
for _, workerCount in counts do
	clients[workerCount] = makeClient(workerCount)
end
local function trial(size, count, batches)
	local inputs = {}
	local expected = 0
	for index = 1, batches do
		local batch = {}
		for slot = 1, size do
			batch[slot] = {
				id = index + slot,
				count = count,
			}
		end
		inputs[index] = batch
		expected += compute(batch)
	end
	local samples = {}
	for _, workerCount in counts do
		samples[workerCount] = {}
	end
	for sample = -1, 15 do
		for offset = 1, #counts do
			local workerCount = counts[(offset + sample + 1) % #counts + 1]
			local client = clients[workerCount]
			task.wait()
			total, pending = 0, batches
			local start = os.clock()
			for _, batch in inputs do
				client.Requests:FireMany(batch)
			end
			if workerCount > 0 and pending > 0 then
				done.Event:Wait()
			end
			local elapsed = (os.clock() - start) * 1000
			assert(total == expected, "wrong checksum")
			if sample > 0 then
				table.insert(samples[workerCount], elapsed)
			end
		end
	end
	for _, workerCount in counts do
		print(string.format("IONPAR %d,%d,%d,%d,%.4f", batches, size, count, workerCount, median(samples[workerCount])))
	end
end
trial(1, 16, 4)
trial(8, 128, 16)
trial(16, 512, 16)
trial(32, 1024, 32)
for _, actor in workers do
	actor:Destroy()
end
done:Destroy()
print("IONPAR done")
