--!strict
-- 100-entity snapshot codecs in Ion v2.
-- Uses columnar SoA (row-table or column-table output) with zigzag-delta IDs
-- plus a key-addressed copy-on-write delta codec for incremental ticks.
return function(Ion: any)
	local Entity = Ion.struct({
		id = Ion.u16,
		action = Ion.u8,
		phase = Ion.u8,
		rotation = Ion.u8,
		team = Ion.u8,
		velocity = Ion.u8,
	})

	return {
		SnapshotRows = Ion.struct({
			tick = Ion.u8,
			entities = Ion.soa(Entity, { max = 100, delta = { "id" } }),
		}),
		SnapshotColumns = Ion.struct({
			tick = Ion.u8,
			entities = Ion.soaColumns(Entity, { max = 100, delta = { "id" } }),
		}),
		EntityDelta = Ion.delta(Ion.keyedArray("id", Entity, 100), {
			epsilon = 0.01,
		}),
	}
end
