--!strict
-- Build a conservative visibility set for each connected component of rooms.
-- Use only for maps with complete visibility links (windows, stairs, doors,
-- mirrors and other sightlines). Unknown door states are treated as open.
-- A closed link must actually block sight. Rebuild on topology changes.
type Portal = {
	a: number,
	b: number,
	open: boolean?,
}
type Set = { [number]: boolean }
return function(zones: { number }, portals: { Portal }): { [number]: Set }
	local links: { [number]: { number } } = {}
	for _, zone in zones do
		assert(zone > 0 and zone % 1 == 0 and not links[zone], "invalid or duplicate zone")
		links[zone] = {}
	end
	for _, link in portals do
		assert(links[link.a] and links[link.b], "unknown portal endpoint")
		if link.open ~= false then
			table.insert(links[link.a], link.b)
			table.insert(links[link.b], link.a)
		end
	end
	local masks: { [number]: Set } = {}
	for _, zone in zones do
		if masks[zone] then
			continue
		end
		local visible: Set = {
			[zone] = true,
		}
		local stack = { zone }
		while #stack > 0 do
			local current = assert(table.remove(stack))
			masks[current] = visible
			for _, other in links[current] do
				if not visible[other] then
					visible[other] = true
					table.insert(stack, other)
				end
			end
		end
		table.freeze(visible)
	end
	return table.freeze(masks)
end
