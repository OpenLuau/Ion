--!strict
-- Optional per-recipient snapshot selector. Input has already been filtered
-- for visibility. Use a different output array for each recipient.
type Entity = {
	id: number,
	position: Vector3,
}
return function(near: number, far: number)
	assert(near >= 0 and far >= near and far < math.huge, "invalid radii")
	local near2, far2 = near * near, far * far
	return function<T>(rows: { T & Entity }, origin: Vector3, tick: number, output: { T & Entity }, refresh: boolean?): { T & Entity }
		assert(rows ~= output, "use separate scratch space")
		table.clear(output)
		local n = 0
		for _, entity in rows do
			local row: Entity = entity
			local delta = row.position - origin
			local d2 = delta:Dot(delta)
			if d2 <= far2 and (refresh or d2 <= near2 or (row.id + tick) % 2 == 0) then
				n += 1
				output[n] = entity
			end
		end
		return output
	end
end
