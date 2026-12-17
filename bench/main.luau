--!strict
--!optimize 2

-- Single-process benchmark CLI dispatcher.
-- bench/benchmark.py launches one isolated `luau` process per `(adapter, row)` and parses the
-- single JSON line printed on stdout.
--
-- Usage:
--   luau -O2 bench/main.luau -a meta
--   luau -O2 bench/main.luau -a probe  <adapter>
--   luau -O2 bench/main.luau -a check  <adapter> <index>
--   luau -O2 bench/main.luau -a tracka <adapter> <index>
--   luau -O2 bench/main.luau -a trackb <adapter>
--   luau -O2 bench/main.luau -a memory <adapter>

local Types = require("./adapters/types")
local harness = require("./harness")
local contract = require("./suites/contract")
local trackA = require("./suites/track_a_speed")
local trackB = require("./suites/track_b_pareto")
local trackC = require("./suites/track_c_upstream")
local gcMemory = require("./suites/gc_memory")

type Adapter = Types.Adapter

local dynamicRequire = (require :: unknown) :: (string) -> Adapter

local function loadAdapter(name: string): Adapter
	return dynamicRequire("./adapters/" .. name)
end

local function classify(err: unknown): string
	if type(err) == "table" then
		local st = (err :: { status: unknown }).status
		if type(st) == "string" then
			return st
		end
	end
	local s = string.lower(tostring(err))
	if string.find(s, "stack overflow", 1, true) or string.find(s, "too many results", 1, true) then
		return "overflow"
	elseif string.find(s, "table overflow", 1, true) then
		return "table-overflow"
	elseif string.find(s, "not enough memory", 1, true) or string.find(s, "block too big", 1, true) or string.find(s, "string length overflow", 1, true) then
		return "oom"
	end
	return "error"
end

local command, adapterName, indexArg = ...
local idx = if indexArg ~= nil then tonumber(indexArg) else nil
local out: any = nil

if command == "meta" then
	local checks = table.create(#contract.checks)
	for i, c in contract.checks do
		checks[i] = { key = c.name, scale = c.scale }
	end
	local casesA = table.create(#trackA.cases)
	for i, c in trackA.cases do
		casesA[i] = { key = c.name, group = c.group }
	end
	local casesC = table.create(#trackC.cases)
	for i, c in trackC.cases do
		casesC[i] = { key = c.name, suite = c.suite, suiteLabel = c.suiteLabel }
	end
	out = {
		deadline = harness.DEADLINE,
		checks = checks,
		trackA = casesA,
		trackC = casesC,
	}
elseif command == "probe" then
	if type(adapterName) ~= "string" or adapterName == "" then
		out = { ok = false, detail = "missing adapter name" }
	else
		local ok, modOrErr = pcall(loadAdapter, adapterName)
		if not ok then
			out = { ok = false, detail = tostring(modOrErr) }
		elseif type(modOrErr) ~= "table" or type(modOrErr.manifest) ~= "table" or type(modOrErr.createPair) ~= "function" then
			out = { ok = false, detail = "adapter does not implement bench/adapters/types.luau" }
		else
			out = { ok = true, manifest = modOrErr.manifest }
		end
	end
elseif command == "check" then
	local adapter = loadAdapter(adapterName)
	local c = contract.checks[idx :: number]
	if not c then
		error(`invalid check index {tostring(idx)}`, 0)
	end
	local ok, err = pcall(c.run, adapter)
	if ok then
		out = { status = "ok" }
	else
		out = { status = classify(err), detail = tostring(err) }
	end
elseif command == "tracka" then
	local adapter = loadAdapter(adapterName)
	local c = trackA.cases[idx :: number]
	if not c then
		error(`invalid tracka index {tostring(idx)}`, 0)
	end
	local ok, res = pcall(c.run, adapter)
	if ok then
		out = {
			status = "ok",
			samplesUs = res.samplesUs,
			sendUs = res.sendUs,
			recvUs = res.recvUs,
			bytes = res.bytes,
			packets = res.packets,
			delivered = res.delivered,
			expected = res.expected,
		}
	else
		out = { status = classify(res), detail = tostring(res) }
	end
elseif command == "trackb" then
	local adapter = loadAdapter(adapterName)
	local ok, rows = pcall(trackB.runParetoWorkloads, adapter)
	if ok then
		out = { status = "ok", rows = rows }
	else
		out = { status = classify(rows), detail = tostring(rows) }
	end
elseif command == "trackc" then
	local adapter = loadAdapter(adapterName)
	local c = trackC.cases[idx :: number]
	if not c then
		error(`invalid trackc index {tostring(idx)}`, 0)
	end
	local ok, res = pcall(c.run, adapter)
	if ok then
		out = {
			status = "ok",
			samplesUs = res.samplesUs,
			sendUs = res.sendUs,
			recvUs = res.recvUs,
			bytes = res.bytes,
			packets = res.packets,
			delivered = res.delivered,
			expected = res.expected,
			sampleHex = res.sampleHex,
			sampleHexBytes = res.sampleHexBytes,
		}
	else
		out = { status = classify(res), detail = tostring(res) }
	end
elseif command == "memory" then
	local adapter = loadAdapter(adapterName)
	local ok, rep = pcall(gcMemory.measure, adapter)
	if ok then
		out = { status = "ok", report = rep }
	else
		out = { status = classify(rep), detail = tostring(rep) }
	end
else
	error(`unknown command: {tostring(command)}`, 0)
end

print(harness.json(out))
