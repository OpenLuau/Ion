--!strict
-- The same definitions are read by Studio and the optional offline generator.
return function(S: typeof(require(game:GetService("ReplicatedStorage").Ion.Serializer)))
	local count = 40
	local function snapshot(position: typeof(S.vector3))
		return S.struct({
			seq = S.u32,
			mobs = S.array(S.struct({
				id = S.u16,
				position = position,
			}), count),
		})
	end
	return {
		-- Small records exercise the fixed-width sender.
		Tiny = S.struct({
			seq = S.u32,
			flag = S.bool,
		}),
		Ready = S.struct({
			compact = S.bool,
		}),
		Mode = S.struct({
			mode = S.u8,
		}),
		-- With a stable roster, the array index is the drone id.
		Indexed = S.struct({
			seq = S.u32,
			positions = S.fixedArray(S.vector3, count),
		}),
		Packed = S.struct({
			seq = S.u32,
			positions = S.fixedArray(S.packedVector3(1 / 16), count),
		}),
		Full = snapshot(S.vector3),
		Compact = snapshot(S.quantizedVector3(0.01)),
	}, count
end
