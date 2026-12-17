--!strict
-- One selector per recipient. Freeze and reuse the visible list until
-- membership changes. Entity tables stay mutable and keep stable identities.
return function<T>(initial: { T })
	assert(table.isfrozen(initial), "freeze the visibility list")
	local previous: { T } = initial
	local members: { [T]: boolean } = {}
	for _, row in initial do
		members[row] = true
	end
	-- Grow with the active set. Clearing a full-roster-sized table
	-- costs time even when only a few rows changed.
	local output: { T } = {}
	local empty: { T } = {}
	table.freeze(empty)
	return function(visible: { T }, active: { T }, refresh: boolean?): ({ T }, boolean)
		if not rawequal(visible, previous) then
			assert(table.isfrozen(visible), "freeze each new visibility list")
			table.clear(members)
			for _, row in visible do
				members[row] = true
			end
			previous = visible
			table.clear(output)
			return visible, true
		end
		if refresh then
			return visible, true
		end
		if #active == 0 then
			return empty, false
		end
		table.clear(output)
		local n = 0
		for _, row in active do
			if members[row] then
				n += 1
				output[n] = row
			end
		end
		return output, false
	end
end
