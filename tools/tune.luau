--!strict
-- Offline only. The supplied callback replays identical precomputed inputs,
-- validates delivered values, then returns elapsed microseconds per frame.
local function median(xs: { number }): number
	table.sort(xs)
	local i = math.floor((#xs + 1) / 2)
	return (xs[i] + xs[#xs + 1 - i]) / 2
end
return function(candidates: { string }, measure: (string, number, number) -> (number, number, number), passes: number)
	assert(#candidates > 0 and passes >= 3 and passes % 1 == 0, "need candidates and at least 3 measured passes")
	local samples: { [string]: { number } } = {}
	for _, name in candidates do
		assert(not samples[name], "duplicate candidate")
		samples[name] = {}
	end
	for pass = -1, passes do
		for order = 1, #candidates do
			local name = candidates[(pass + order) % #candidates + 1]
			local send, read, bytes = measure(name, pass, order)
			assert(send >= 0 and read >= 0 and send + read < math.huge and bytes >= 0, "invalid measurement")
			if pass > 0 then
				table.insert(samples[name], send + read)
			end
		end
	end
	local choice, best = candidates[1], math.huge
	local scores: { [string]: number } = {}
	for _, name in candidates do
		local score = median(samples[name])
		scores[name] = score
		if score < best then
			choice, best = name, score
		end
	end
	return choice, scores
end
