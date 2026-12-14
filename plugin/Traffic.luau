--!strict
-- Studio-local pull sampler. No service calls occur while hidden.
local RunService = game:GetService("RunService")
type Metrics = {
	sent: number,
	received: number,
	sentBytes: number,
	receivedBytes: number,
	predictionHits: number?,
	vectors: { [string]: boolean },
	fields: { [string]: number },
	direction: string?,
	id: number?,
	signature: string?,
	known: boolean?,
	batch: boolean?,
	lossy: boolean?,
	compiled: boolean?,
	direct: boolean?,
	typesOnly: boolean?,
	checked: boolean?,
	shareRepeats: boolean?,
	sync: boolean?,
	pooled: boolean?,
}
type Reading = {
	at: number,
	generation: number,
	stats: { [string]: Metrics },
	duplicate: boolean?,
}
type Field = {
	name: string,
	rate: number,
}
type Event = {
	name: string,
	sendRate: number,
	receiveRate: number,
	msgRate: number,
	fields: { Field },
	advice: string,
	settings: string?,
	signature: string?,
}
type History = { [Instance]: Reading }
local prior: History, history: { number }, revision, lastSide, frequency: { [string]: number } = {}, {}, 0, "", {}

local function hotList(): string
	local names, total, covered, selected = {}, 0, 0, {}
	for name, count in frequency do
		total += count
		table.insert(names, name)
	end
	table.sort(names, function(left, right)
		return if frequency[left] == frequency[right] then left < right else frequency[left] > frequency[right]
	end)
	for _, name in names do
		if covered >= total * 0.8 or #selected >= 8 then
			break
		end
		table.insert(selected, name)
		covered += frequency[name]
	end
	return table.concat(selected, ",")
end

local function rebase()
	revision += 1
	prior = {}
end

local function reset()
	rebase()
	history = {}
	table.clear(frequency)
end

local function advise(info: Metrics, fields: { Field }, want: boolean, messageRate: number, rate: number): string
	if messageRate == 0 then
		return ""
	end
	for _, field in fields do
		if info.vectors[field.name] and field.rate > 0 then
			local savings = if field.rate >= 2000 then string.format("%.2f kB/s", field.rate / 2000) else string.format("%.0f B/s", field.rate / 2)
			return `Try quantizedVector3 for {field.name:match("[^.]+$") or field.name} to save about {savings}.`
		end
	end
	if want and not info.known then
		return "Use profile = true for this variable layout's field breakdown."
	end
	if not info.batch and not info.lossy and messageRate >= 30 and rate / messageRate < 100 then
		return "Frequent small events. Try batch = true."
	end
	if info.batch and messageRate >= 30 and rate / messageRate < 100 then
		return "Use OnClientBatch or OnServerBatch to handle consecutive messages."
	end
	if info.lossy and rate / messageRate > 850 then
		return "Near the unreliable size limit."
	end
	if not info.compiled and messageRate >= 15 then
		return "Preview this schema in Compiler for a faster codec."
	end
	return ""
end

local function calculate(side: string, current: History, want: boolean)
	local events: { Event }, sent, recv, messages, matched, duplicates = {}, 0, 0, 0, false, false
	for source, reading in current do
		local previous = prior[source]
		if reading.duplicate then
			duplicates = true
		end
		if not previous or previous.generation ~= reading.generation then
			continue
		end
		local elapsed = reading.at - previous.at
		if elapsed <= 0 then
			continue
		end
		matched = true
		for name, info in reading.stats do
			local old = previous.stats[name]
			if not old then
				continue
			end
			local sendRate, receiveRate, messageRate = math.max(0, info.sentBytes - old.sentBytes) / elapsed, math.max(0, info.receivedBytes - old.receivedBytes) / elapsed, math.max(0, info.sent + info.received - old.sent - old.received) / elapsed
			if messageRate == 0 then
				continue
			end
			if info.batch and info.direction == "serverToClient" and info.id and info.id < 255 and not info.shareRepeats and not reading.duplicate then
				local count = if side == "Server" then info.sent - old.sent else info.received - old.received
				if count > 0 then
					frequency[name] = (frequency[name] or 0) + count
				end
			end
			local fields: { Field } = {}
			if want and old.known and info.known then
				for path, bytes in info.fields do
					local rate = (bytes - (old.fields[path] or 0)) / elapsed
					if rate > 0 then
						table.insert(fields, {
							name = path,
							rate = rate,
						})
					end
				end
				table.sort(fields, function(left: Field, right: Field)
					return if left.rate == right.rate then left.name < right.name else left.rate > right.rate
				end)
			end
			sent += sendRate
			recv += receiveRate
			messages += messageRate
			local validation = if info.typesOnly then "  /  type checks" elseif info.checked == false then "  /  unchecked send" else ""
			local hits, sentCount = (info.predictionHits or 0) - (old.predictionHits or 0), info.sent - old.sent
			local reuse = if hits > 0 and sentCount > 0 then string.format("  /  %.0f%% reused", 100 * hits / sentCount) else ""
			local sets = (if info.lossy then "Unreliable" else "Reliable") .. (if info.direct then "  /  direct" elseif info.compiled then "  /  compiled" else "  /  standard") .. (if info.shareRepeats then "  /  shared" elseif info.batch then "  /  batched" else "") .. (if info.sync then "  /  sync" elseif info.pooled then "  /  pooled" else "") .. validation .. reuse
			table.insert(events, {
				settings = sets,
				signature = info.signature,
				name = source.Name .. "." .. name,
				sendRate = sendRate,
				receiveRate = receiveRate,
				msgRate = messageRate,
				fields = fields,
				advice = if reading.duplicate then "Multiple receivers for this network. Require once per side." else advise(info, fields, want, messageRate, sendRate + receiveRate),
			})
		end
	end
	table.sort(events, function(left: Event, right: Event)
		local x, y = left.sendRate + left.receiveRate, right.sendRate + right.receiveRate
		return if x == y then left.name < right.name else x > y
	end)
	prior = current
	if matched then
		if #history == 60 then
			table.remove(history, 1)
		end
		table.insert(history, sent + recv)
	end
	local status = if side == "Studio" then "Start Play to measure traffic" elseif not next(current) then "Waiting for an Ion network" elseif not matched then "Sampling…" elseif duplicates then "Duplicates" elseif messages == 0 then "No traffic this interval" else "Live"
	return {
		side = side,
		status = status,
		hot = hotList(),
		events = events,
		history = table.clone(history),
		sendRate = sent,
		receiveRate = recv,
		msgRate = messages,
	}
end

local function sample(want: boolean)
	local side = if not RunService:IsRunning() then "Studio" elseif RunService:IsServer() then "Server" else "Client"
	if lastSide ~= side then
		reset()
		lastSide = side
	end
	local stamp, current: History = revision, {}
	if side ~= "Studio" then
		local storage: Instance = if side == "Server" then game:GetService("ServerStorage") else game:GetService("ReplicatedStorage")
		local folder = storage:FindFirstChild("__IonInspector")
		if folder and folder:IsA("Folder") and folder:GetAttribute("IonVersion") == 1 then
			local sink, pending: { [Instance]: boolean }, pendingCount, names: { [string]: Instance }, duplicatesBySource: { [Instance]: boolean } = Instance.new("BindableEvent"), {}, 0, {}, {}
			sink.Event:Connect(function(source: Instance, generation: number, status: { [string]: Metrics })
				if not pending[source] or type(status) ~= "table" then
					return
				end
				pending[source] = nil
				pendingCount -= 1
				current[source] = {
					at = os.clock(),
					generation = generation,
					stats = status,
				}
			end)
			for _, source in folder:GetChildren() do
				if source:IsA("BindableEvent") then
					if names[source.Name] then
						duplicatesBySource[names[source.Name]] = true
						continue
					end
					names[source.Name], pending[source] = source, true
					pendingCount += 1
					source:Fire(sink, want)
				end
			end
			for _ = 1, 3 do
				if pendingCount == 0 then
					break
				end
				RunService.Heartbeat:Wait()
			end
			sink:Destroy()
			for source in duplicatesBySource do
				local reading = current[source]
				if reading then
					reading.duplicate = true
				end
			end
		end
	end
	if stamp ~= revision then
		return {
			side = side,
			status = "Sampling…",
			events = {},
			history = {},
			sendRate = 0,
			receiveRate = 0,
			msgRate = 0,
		}
	end
	return calculate(side, current, want)
end
return table.freeze({
	sample = sample,
	reset = reset,
	rebase = rebase,
	_calculate = calculate,
})
