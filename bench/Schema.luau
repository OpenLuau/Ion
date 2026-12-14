--!strict
-- Match the array bounds in each upstream IDL.
return function(codec: typeof(require(game:GetService("ReplicatedStorage").Ion.Serializer)))
	local entity = codec.struct({
		id = codec.u8,
		x = codec.u8,
		y = codec.u8,
		z = codec.u8,
		orientation = codec.u8,
		animation = codec.u8,
	})
	return {
		BlinkBooleans = codec.array(codec.bool, 1000),
		BlinkEntities = codec.array(entity, 1000),
		Booleans = codec.array(codec.bool, 65535),
		Entities = codec.array(entity, 65535),
		Vectors = codec.array(codec.vector3, 65535),
		Strings = codec.array(codec.string(65535), 65535),
		SingleValue = codec.u8,
		Mixed = codec.struct({
			id = codec.u8,
			health = codec.u8,
			position = codec.vector3,
			velocity = codec.vector3,
			name = codec.string(65535),
			isRunning = codec.bool,
			animation = codec.u8,
			team = codec.u8,
		}),
	}
end
