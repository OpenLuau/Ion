--!strict
-- Static consumer check. Requiring this module never opens a network.
local storage = game:GetService("ReplicatedStorage")
local Ion = require(storage.Ion)
local Serializer = Ion.Serializer

local sample = Serializer.struct({
	id = Serializer.u16,
	active = Serializer.bool,
})
local columns = Serializer.columns({
	id = Serializer.u16,
	active = Serializer.bool,
}, 32)
local change = Serializer.union("kind", {
	add = Serializer.struct({
		kind = Serializer.enum({ "add" }),
		count = Serializer.u8,
	}),
	remove = Serializer.struct({
		kind = Serializer.enum({ "remove" }),
		reason = Serializer.string(32),
	}),
})

return function(player: Player, isServer: boolean, columnData: buffer, changeData: buffer, listData: buffer)
	local rows = Serializer.decode(columns, columnData)
	local ids: { number } = rows.id
	local flags: { boolean } = rows.active
	local update: {
		kind: string,
		count: number,
	} | {
		kind: string,
		reason: string,
	} = Serializer.decode(change, changeData)
	local samples: {
		{
			id: number,
			active: boolean,
		}
	} = Serializer.decode(Serializer.array(sample, 8), listData)
	local network = Ion.create("Types", {
		Changed = Ion.toClient(sample),
		Ready = Ion.toServer(Serializer.bool),
		Lookup = Ion.query(Serializer.u16, sample),
	}, Ion.batched(require(storage.Compiled)))
	local parallelWorkers: number = network:Describe().events[1].parallelWorkers
	assert(parallelWorkers == 0)
	local response: {
		id: number,
		active: boolean,
	}? = nil
	if isServer and #ids > 0 then
		network.Changed:FireClient(player, {
			id = ids[1],
			active = flags[1],
		})
		network.Ready:OnServer(function(sender, ready)
			local name: string = sender.Name
			local enabled: boolean = ready
			print(name, enabled)
		end)
	elseif not isServer then
		local setReady: (boolean) -> () = network.Ready:Sender()
		setReady(true)
		response = network.Lookup:Invoke(1, 5)
	end
	network:Destroy()
	return response, update, samples
end
