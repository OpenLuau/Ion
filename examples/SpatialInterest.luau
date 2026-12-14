--!strict
--!optimize 2
-- Optional server-side broad phase for public, replaceable state.
-- Rebuild once per tick, then keep positions and zones fixed until all queries finish.
-- Position is a Vector3. Zone IDs are positive integers. Zero/nil means unknown.
-- The optional visible set includes all reachable zones, including open portals.
-- Only supply it when the bake and dynamic visibility data are current.
type Row = {
	id: number,
	position: vector,
	zone: number?,
}
type Bucket = { [number]: { Row } }
type Grid = { [number]: { [number]: Bucket } }
return function(radius: number)
	assert(radius > 0 and radius < math.huge, "expected a finite positive radius")
	local grid: Grid = {}
	local r2 = radius * radius
	local function rebuild(rows: { Row })
		-- Build a new map so teleports and despawns cannot leave stale membership.
		local nextGrid: Grid = {}
		for _, row in rows do
			local p = row.position
			local x, z = math.floor(p.x / radius), math.floor(p.z / radius)
			local col = nextGrid[x]
			if not col then
				col = {}
				nextGrid[x] = col
			end
			local cell = col[z]
			if not cell then
				cell = {}
				col[z] = cell
			end
			local zone = row.zone or 0
			local group = cell[zone]
			if not group then
				group = {}
				cell[zone] = group
			end
			table.insert(group, row)
		end
		grid = nextGrid
	end
	local function query(viewer: Row, out: { Row }, visible: { [number]: boolean }?): { Row }
		table.clear(out)
		local p = viewer.position
		local x, z = math.floor(p.x / radius), math.floor(p.z / radius)
		local origin = viewer.zone or 0
		for i = x - 1, x + 1 do
			local col = grid[i]
			if not col then
				continue
			end
			for j = z - 1, z + 1 do
				local cell = col[j]
				if not cell then
					continue
				end
				for zone, group in cell do
					if visible and origin ~= 0 and zone ~= 0 and zone ~= origin and not visible[zone] then
						continue
					end
					for _, row in group do
						if row.id == viewer.id then
							continue
						end
						local d = row.position - p
						if vector.dot(d, d) <= r2 then
							table.insert(out, row)
						end
					end
				end
			end
		end
		return out
	end
	return {
		rebuild = rebuild,
		query = query,
	}
end
