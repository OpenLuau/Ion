--!strict
return function(codec: typeof(require(game:GetService("ReplicatedStorage").Ion.Serializer)))
	local item = codec.struct({
		id = codec.u16,
		amount = codec.u16,
	})
	return {
		Action = codec.u8,
		Score = codec.u32,
		Item = item,
		Inventory = codec.array(item, 128),
		Position = codec.struct({
			sequence = codec.u16,
			position = codec.vector3,
		}),
		Message = codec.struct({
			author = codec.u32,
			text = codec.string(256),
		}),
		Flags = codec.array(codec.bool, 128),
	}
end
