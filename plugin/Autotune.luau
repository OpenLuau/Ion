--!strict
-- Compare normal and profiled writers on the same strict server queues.
type Record = {
	read signature: string,
	read size: number?,
}
type Bindings = { [string]: (any) -> any }
type Tune = ({ string }, (string, number, number) -> (number, number, number), number) -> (string, {
	[string]: number,
})
return function(network: any, tune: Tune, records: { [string]: Record }, samples: { [string]: { unknown } }, normal: Bindings, direct: Bindings)
	assert(type(samples) == "table" and next(samples), "Auto needs sample frames.")
	local names: { string }, groups: { [string]: { string } } = {}, {}
	for eventName, vals in samples do
		assert(type(eventName) == "string" and records[eventName] and type(vals) == "table" and #vals >= 1 and #vals <= 1024, "Invalid sample")
		table.insert(names, eventName)
	end
	table.sort(names)
	for _, eventName in names do
		local record = records[eventName]
		local signature = record.signature
		if direct[signature] then
			local group = groups[signature] or {}
			groups[signature] = group
			table.insert(group, eventName)
		end
	end
	local hot: { [string]: boolean | number }, lines = {}, {}
	for _, eventName in names do
		local record = records[eventName]
		local group = groups[record.signature]
		if not group or group[1] ~= eventName then
			continue
		end
		local function candidate(bindings: Bindings)
			local frames, capture = {}, true
			local sender = network.create("Tuning", {
				Update = network.event(1, record, {
					direction = "serverToClient",
				}),
			}, {
				batch = true,
				compiled = bindings,
				inspect = false,
			}, function()
				return {
					server = true,
					isPlayer = function()
						return true
					end,
					send = function(_: unknown, data: buffer)
						if capture then
							table.insert(frames, buffer.tostring(data))
						end
					end,
				}
			end)
			local event = sender.Update
			local function run()
				for _, name in group do
					local values = samples[name]
					for i = 1, #values do
						event:FireClient(1, values[i])
					end
					sender:Flush()
				end
			end
			run()
			capture = false
			return run, frames
		end
		local base, expected = candidate(normal)
		local runners: { [string]: () -> () }, choices = {
			normal = base,
		}, { "normal" }
		local function add(name: string, bindings: Bindings)
			local run, actual = candidate(bindings)
			assert(#actual == #expected, "Frame count differs")
			for i, frame in expected do
				assert(actual[i] == frame, "Output differs")
			end
			runners[name] = run
			table.insert(choices, name)
		end
		add("direct", direct)
		local bytes = 0
		for _, frame in expected do
			bytes += #frame
		end
		local iterations = math.clamp(math.floor(32768 / math.max(bytes, 1)), 1, 512)
		local function measure(choice: string, _pass: number, _index: number)
			local runner, startTime = runners[choice], os.clock()
			for _ = 1, iterations do
				runner()
			end
			return (os.clock() - startTime) * 1e6 / iterations, 0, bytes
		end
		local winner, scores = tune(choices, measure, 12)
		if scores[winner] >= scores.normal * 0.97 then
			winner = "normal"
		else
			local _, confirmation = tune({ winner, "normal" }, measure, 10)
			if confirmation[winner] >= confirmation.normal * 0.97 then
				winner = "normal"
			end
		end
		if winner == "direct" then
			hot[eventName] = true
		end
		local timings = {}
		for _, name in choices do
			table.insert(timings, string.format("%s %.2f", name, scores[name]))
		end
		table.insert(lines, `{table.concat(group, ", ")}   {table.concat(timings, " / ")} µs → {winner}`)
	end
	return hot, "Trial frame · strict send + flush\n" .. table.concat(lines, "\n") .. "\n\n"
end
