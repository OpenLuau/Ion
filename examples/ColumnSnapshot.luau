--!strict
-- Fixed 100-slot snapshot. For slot i in 1..100, write action at i,
-- id at 100+i, phase at 200+i, rotation at 300+i, team at 400+i,
-- velocity at 500+i. Build these columns directly during simulation.
-- tick is a wrapping u8. Both peers must agree on the slot layout.
return function(S: typeof(require(game:GetService("ReplicatedStorage").Ion.Serializer)))
	return {
		Entities = S.struct({
			tick = S.u8,
			values = S.fixedArray(S.u8, 600),
		}),
	}
end
