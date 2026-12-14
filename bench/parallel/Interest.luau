--!native
local codec = require(game.ReplicatedStorage.Ion.Serializer)
local layout = codec.array(codec.u16, 1024)
local positions = {}
for id = 1, 1024 do
	positions[id] = vector.create((id * 23) % 100, id % 17, (id * 41) % 100)
end

-- Build a visibility list for each observer and encode the result.
return function(batch)
	local checksum = 0
	for _, request in batch do
		local visible = {}
		local origin = positions[request.id]
		for id = 1, request.count do
			local delta = positions[id] - origin
			if vector.dot(delta, delta) < 400 then
				table.insert(visible, id)
			end
		end
		local data = codec.encode(layout, visible)
		checksum += buffer.len(data)
	end
	return checksum
end
