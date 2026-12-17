--!strict
-- Sample Ion v0.2 schema shared by Studio checks and the optional offline AOT compiler.
return function(Ion: any)
	local count = 40
	local function snapshot(position: any)
		return Ion.struct({
			seq = Ion.u32,
			mobs = Ion.array(
				Ion.struct({
					id = Ion.u16,
					position = position,
				}),
				count
			),
		})
	end

	local Ability = Ion.tagged({
		Dash = Ion.struct({ direction = Ion.vec3 }),
		Heal = Ion.struct({ target = Ion.u16, amount = Ion.u16 }),
	}, "kind")

	return {
		Tiny = Ion.toClient(Ion.struct({
			seq = Ion.u32,
			flag = Ion.bool,
		})),
		Ready = Ion.toServer(Ion.bool),
		Mode = Ion.toServer(Ion.u8),
		Indexed = Ion.toClient(Ion.struct({
			seq = Ion.u32,
			positions = Ion.fixedArray(Ion.vec3, count),
		})),
		Packed = Ion.toClient(Ion.struct({
			seq = Ion.u32,
			positions = Ion.fixedArray(Ion.vec3Q(1 / 16, true), count),
		})),
		Full = Ion.toClient(snapshot(Ion.vec3)),
		Compact = Ion.toClient(snapshot(Ion.vec3Q(0.01))),
		Ability = Ion.toServer(Ability),
		Lookup = Ion.rpc(Ion.u16, Ion.bool),
	}
end
