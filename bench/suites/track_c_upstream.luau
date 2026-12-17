--!strict
--!optimize 2

-- Track C: External & Competitor Benchmark Suites (All 8 Published Luau Suites).
-- Runs every adapter under identical matched-semantics rules (`shareRepeats = false`,
-- isolated processes, mandatory contract verification) across all 8 published ecosystem suites:
--   1. Blink (1Axen/blink @ 86b04ef, also reused verbatim by QuickNet)
--   2. Satset (bookek/satset @ 41f6894 — both Static and Moving PayloadVariants.luau)
--   3. BlinkBlox Scenarios (XopoIII/BlinkBlox @ f176395)
--   4. Relay event-v1 (steven-dinh/relay @ 31eb41a)
--   5. VirtualNet Payloads (Virtualdesign0/VirtualNet @ 4e7d72b)
--   6. NetRay-Compile (AstaWasTaken/NetRay-Compile @ bf31a77)
--   7. Courier RPG/Shooter Schedule (XoifaiI/Courier @ 16dc426)
--   8. Lync Suite (Axp3cter/Lync @ 3dbcbd3)

local Types = require("../adapters/types")
local harness = require("../harness")
local upstreamFixtures = require("../.cache/libs/upstream_fixtures")

type Adapter = Types.Adapter

local SAMPLES = 9
local WARMUPS = 2
local TRACK_C_BUDGET = 2.5
local HEX_SAMPLE_CAP = 65536

local M = {}

export type TrackCResult = {
	samplesUs: { number },
	sendUs: { number },
	recvUs: { number },
	bytes: number,
	packets: number,
	delivered: number,
	expected: number,
	sampleHex: string?,
	sampleHexBytes: number?,
}

local function toHexSample(pkts: { buffer }): (string?, number)
	local total = 0
	for _, b in pkts do
		total += buffer.len(b)
	end
	if total == 0 then
		return nil, 0
	end
	local cap = if total < HEX_SAMPLE_CAP then total else HEX_SAMPLE_CAP
	local parts = table.create(cap) :: { string }
	local outIdx = 0
	for _, b in pkts do
		local bl = buffer.len(b)
		for i = 0, bl - 1 do
			outIdx += 1
			parts[outIdx] = string.format("%02x", buffer.readu8(b, i))
			if outIdx >= cap then
				return table.concat(parts), cap
			end
		end
	end
	return table.concat(parts), outIdx
end

local function loadFixture(key: string): any
	math.randomseed(0)
	return upstreamFixtures[key](nil, nil, nil, nil, nil, {}, harness.Vector3, nil, nil, nil, typeof)
end

local payloadVariants: any = nil
local function getPayloadVariants(): any
	if payloadVariants == nil then
		payloadVariants = upstreamFixtures["satset/PayloadVariants"](nil, nil, nil, nil, nil, {}, harness.Vector3)
	end
	return payloadVariants
end

local function makeSatsetInputs(fixtureName: string, variant: string, volume: number): { any }
	local base = loadFixture("satset/" .. fixtureName)
	if variant == "static" then
		return table.create(volume, base)
	end
	local pv = getPayloadVariants()
	local out = table.create(volume) :: { any }
	for slot = 1, volume do
		out[slot] = pv.make(fixtureName, base, 1, "moving", slot)
	end
	return out
end

local function runBurstCase(adapter: Adapter, direction: Types.Direction, event: string, inputs: { any }, suiteOpt: string?): TrackCResult
	local pair = adapter.createPair(direction, 1, suiteOpt)
	local count = 0
	local expectedCount = #inputs
	local unsub = pair.on(event, function()
		count += 1
	end)

	local function executeOnce(): (number, number, number, number)
		count = 0
		local t0 = os.clock()
		for i = 1, expectedCount do
			pair.send(event, inputs[i], 1)
		end
		pair.flush()
		local t1 = os.clock()
		local nPkt, nBytes = pair.deliver()
		local t2 = os.clock()
		return (t1 - t0) * 1e6, (t2 - t1) * 1e6, nPkt, nBytes
	end

	local ok, resultOrErr = pcall(function(): TrackCResult
		local lastPkt, lastBytes = 0, 0
		for _ = 1, WARMUPS do
			local _, _, p, b = executeOnce()
			lastPkt, lastBytes = p, b
			if count ~= expectedCount then
				harness.fail("limit-exceeded", `incomplete delivery: {count}/{expectedCount} ({lastBytes}B across {lastPkt} pkts)`)
			end
		end
		local sampleHex, sampleHexBytes = toHexSample(pair.lastPackets())

		harness.gc()
		local totalSamples = table.create(SAMPLES) :: { number }
		local sendSamples = table.create(SAMPLES) :: { number }
		local recvSamples = table.create(SAMPLES) :: { number }
		local stop = os.clock() + harness.WALL
		local spent = 0
		for s = 1, SAMPLES do
			local sUs, rUs, p, b = executeOnce()
			if count ~= expectedCount then
				harness.fail("wrong", `delivery count dropped mid-run: {count}/{expectedCount}`)
			end
			local totUs = sUs + rUs
			harness.checkDeadline(totUs / 1e6, "upstream_burst")
			totalSamples[s] = totUs
			sendSamples[s] = sUs
			recvSamples[s] = rUs
			lastPkt, lastBytes = p, b
			spent += totUs / 1e6
			if spent > TRACK_C_BUDGET or os.clock() > stop then
				break
			end
		end

		return {
			samplesUs = totalSamples,
			sendUs = sendSamples,
			recvUs = recvSamples,
			bytes = lastBytes,
			packets = lastPkt,
			delivered = count,
			expected = expectedCount,
			sampleHex = sampleHex,
			sampleHexBytes = sampleHexBytes,
		}
	end)

	pcall(unsub)
	pcall(pair.destroy)
	if not ok then
		error(resultOrErr, 0)
	end
	return resultOrErr
end

-- Generic multi-frame runner (flushes and delivers every frame across `frames` frames per sample).
local function runFramedCase(adapter: Adapter, direction: Types.Direction, playerCount: number, frames: number, expectedPerFrame: number, suiteOpt: string?, setupFn: (pair: Types.Pair, onReceive: () -> ()) -> ({ () -> () }, (frame: number) -> ())): TrackCResult
	local pair = adapter.createPair(direction, playerCount, suiteOpt)
	local count = 0
	local unsubs: { () -> () } = {}

	local ok, resultOrErr = pcall(function(): TrackCResult
		local subs, sendFrame = setupFn(pair, function()
			count += 1
		end)
		unsubs = subs
		local expectedTotal = expectedPerFrame * frames

		local function executeOnce(): (number, number, number, number)
			count = 0
			local sendAcc, recvAcc, pktsAcc, bytesAcc = 0, 0, 0, 0
			for f = 1, frames do
				local t0 = os.clock()
				sendFrame(f)
				pair.flush()
				local t1 = os.clock()
				local p, b = pair.deliver()
				local t2 = os.clock()
				sendAcc += (t1 - t0) * 1e6
				recvAcc += (t2 - t1) * 1e6
				pktsAcc += p
				bytesAcc += b
			end
			return sendAcc, recvAcc, pktsAcc, bytesAcc
		end

		local lastPkt, lastBytes = 0, 0
		for _ = 1, WARMUPS do
			local _, _, p, b = executeOnce()
			lastPkt, lastBytes = p, b
			if count ~= expectedTotal then
				harness.fail("limit-exceeded", `incomplete framed delivery: {count}/{expectedTotal}`)
			end
		end
		local sampleHex, sampleHexBytes = toHexSample(pair.lastPackets())

		harness.gc()
		local totalSamples = table.create(SAMPLES) :: { number }
		local sendSamples = table.create(SAMPLES) :: { number }
		local recvSamples = table.create(SAMPLES) :: { number }
		local stop = os.clock() + harness.WALL
		local spent = 0
		for s = 1, SAMPLES do
			local sUs, rUs, p, b = executeOnce()
			if count ~= expectedTotal then
				harness.fail("wrong", `framed delivery count dropped mid-run: {count}/{expectedTotal}`)
			end
			local totUs = sUs + rUs
			harness.checkDeadline(totUs / 1e6, "upstream_framed")
			totalSamples[s] = totUs
			sendSamples[s] = sUs
			recvSamples[s] = rUs
			lastPkt, lastBytes = p, b
			spent += totUs / 1e6
			if spent > TRACK_C_BUDGET or os.clock() > stop then
				break
			end
		end

		return {
			samplesUs = totalSamples,
			sendUs = sendSamples,
			recvUs = recvSamples,
			bytes = lastBytes,
			packets = lastPkt,
			delivered = count,
			expected = expectedTotal,
			sampleHex = sampleHex,
			sampleHexBytes = sampleHexBytes,
		}
	end)

	for _, u in unsubs do
		pcall(u)
	end
	pcall(pair.destroy)
	if not ok then
		error(resultOrErr, 0)
	end
	return resultOrErr
end

-- =========================================================================
-- Payload builders matching each upstream suite's exact schemas & mutations
-- =========================================================================

local function makeBBUnit(id: number, frame: number)
	return {
		id = id,
		x = id * 3.5 + frame * 0.25,
		y = 12.75,
		z = id * -1.5 - frame * 0.125,
		health = (id * 7 + frame) % 101,
		moving = (id + frame) % 2 == 0,
		crouched = (id + frame) % 5 == 0,
	}
end

local function makeRelayTiny(seq: number)
	return { sequence = seq, enabled = seq % 2 == 0 }
end

local function makeRelayState(seq: number)
	return {
		sequence = seq,
		entityId = (seq % 1024) + 1,
		position = harness.vec3((seq % 200) * 1.5 - 150, 12.25 + (seq % 16) * 0.25, -(seq % 200) * 1.25),
		yaw = ((seq * 17) % 360) - 180,
		health = 50 + (seq % 51),
	}
end

local function makeVNetLarge(index: number)
	local samples = table.create(64) :: { number }
	for i = 1, 64 do
		samples[i] = index + i
	end
	local a = table.create(16) :: { number }
	local b = table.create(16) :: { number }
	for i = 1, 16 do
		a[i] = index * 2 + i
		b[i] = index * 3 + i
	end
	return {
		id = index,
		position = harness.vec3(index % 41, index % 37, index % 29),
		look = harness.vec3(index % 3, index % 5, index % 7),
		samples = samples,
		text = string.rep("x", 256),
		nested = {
			a = a,
			b = b,
			c = { ok = true, label = "large_" .. tostring(index) },
		},
	}
end

local function makeVNetMedium(index: number)
	return {
		id = index,
		position = harness.vec3(index % 31, index % 17, index % 13),
		look = harness.vec3(index % 7, index % 11, index % 5),
		stats = { hp = 100 + index % 50, mana = 40 + index % 25, speed = 16 + index % 4 },
		tags = { "bench", "medium", "packet" },
	}
end

local function makeCourierSchedulePayloads(count: number): { { event: string, value: any } }
	local out = table.create(count) :: { { event: string, value: any } }
	for i = 1, count do
		local kind = (i - 1) % 6
		if kind == 0 then
			out[i] = {
				event = "CourierMove",
				value = { dir = harness.vec3((i % 7) * 0.25, 0, -(i % 5) * 0.25), sprint = i % 2 == 0, seq = i % 65535 },
			}
		elseif kind == 1 then
			out[i] = {
				event = "CourierUnit",
				value = {
					id = i % 1024,
					at = harness.vec3(i * 1.5, 4.0, -i * 0.75),
					facing = harness.vec3(0, 1, 0),
					team = i % 4,
					vitals = { health = 500 + (i % 500), shield = i % 250, stamina = 80.5 },
					stance = i % 5,
				},
			}
		elseif kind == 2 then
			out[i] = {
				event = "CourierHits",
				value = {
					{ target = i % 500, amount = 45 + (i % 100), kind = i % 6, critical = i % 4 == 0, at = harness.vec3(i, 3, -i) },
					{ target = (i + 1) % 500, amount = 22 + (i % 50), kind = (i + 1) % 6, critical = false, at = harness.vec3(i + 1, 3, -i) },
				},
			}
		elseif kind == 3 then
			out[i] = {
				event = "CourierSlot",
				value = if i % 4 == 0
					then { index = i % 32, item = nil }
					else {
						index = i % 32,
						item = {
							id = 100 + (i % 200),
							kind = i % 6,
							rarity = i % 5,
							count = 1 + (i % 99),
							durability = if i % 3 == 0 then nil else 92.5,
						},
					},
			}
		elseif kind == 4 then
			out[i] = {
				event = "CourierQuest",
				value = { id = 10 + (i % 80), step = i % 8, progress = { i % 10, (i + 3) % 10, (i + 7) % 10 }, done = i % 5 == 0 },
			}
		else
			out[i] = {
				event = "CourierTokens",
				value = {
					gold = 1000 + i * 7,
					gems = 25 + (i % 50),
					shards = 400 + i * 3,
					honor = 900 + i,
				},
			}
		end
	end
	return out
end

local function makeCourierAbilities(count: number): { any }
	local out = table.create(count) :: { any }
	for i = 1, count do
		local k = (i - 1) % 5
		if k == 0 then
			out[i] = { Kind = "Dash", direction = harness.vec3((i % 5) * 0.2, 0, -(i % 7) * 0.2) }
		elseif k == 1 then
			out[i] = { Kind = "Blink", to = harness.vec3(i * 2.0, 5.0, -i * 1.5) }
		elseif k == 2 then
			out[i] = { Kind = "Shield", seconds = 2.5 + (i % 4) }
		elseif k == 3 then
			out[i] = { Kind = "Heal", target = i % 1000, amount = 100 + (i % 400) }
		else
			out[i] = { Kind = "Summon", creature = i % 32, at = harness.vec3(i, 2.0, i * 0.5), count = 1 + (i % 8) }
		end
	end
	return out
end

local function makeLyncMotion(i: number)
	return {
		id = i % 2048,
		x = i * 1.25,
		y = 10.5,
		z = -i * 0.75,
		vx = (i % 9) - 4,
		vy = 0.5,
		vz = -(i % 7),
		yaw = ((i * 13) % 360) - 180,
		grounded = i % 2 == 0,
	}
end

-- =========================================================================
-- All 51 Upstream Cases Across the 8 Published Luau Networking Suites
-- =========================================================================

local cases: { { name: string, suite: string, suiteLabel: string, run: (Adapter) -> TrackCResult } } = {}

local function add(name: string, suite: string, suiteLabel: string, run: (Adapter) -> TrackCResult)
	table.insert(cases, { name = name, suite = suite, suiteLabel = suiteLabel, run = run })
end

-- 1. Blink (1Axen/blink @ 86b04ef — also reused verbatim by QuickNet): 1,000 sends/burst
add("blink/entities_1000/upload", "blink", "Blink / QuickNet", function(a)
	return runBurstCase(a, "upload", "EntitiesBurst", table.create(1000, loadFixture("blink/Entities")))
end)
add("blink/entities_1000/download", "blink", "Blink / QuickNet", function(a)
	return runBurstCase(a, "download", "EntitiesBurst", table.create(1000, loadFixture("blink/Entities")))
end)
add("blink/booleans_1000/upload", "blink", "Blink / QuickNet", function(a)
	return runBurstCase(a, "upload", "Booleans", table.create(1000, loadFixture("blink/Booleans")))
end)
add("blink/booleans_1000/download", "blink", "Blink / QuickNet", function(a)
	return runBurstCase(a, "download", "Booleans", table.create(1000, loadFixture("blink/Booleans")))
end)

-- 2. Satset (bookek/satset @ 41f6894): 6 payloads x 200 sends x (static, moving) x (upload, download)
local SATSET_MAP = {
	{ key = "single", fixture = "SingleValue", event = "SingleU8" },
	{ key = "mixed", fixture = "Mixed", event = "Mixed" },
	{ key = "entities", fixture = "Entities", event = "EntitiesBurst" },
	{ key = "booleans", fixture = "Booleans", event = "Booleans" },
	{ key = "strings", fixture = "Strings", event = "Strings" },
	{ key = "vectors", fixture = "Vectors", event = "Vectors" },
}
for _, item in SATSET_MAP do
	for _, dir in { "upload", "download" } :: { Types.Direction } do
		add(`satset/{item.key}_static/{dir}`, "satset_static", "Satset (Static)", function(a)
			return runBurstCase(a, dir, item.event, makeSatsetInputs(item.fixture, "static", 200))
		end)
	end
end
for _, item in SATSET_MAP do
	for _, dir in { "upload", "download" } :: { Types.Direction } do
		add(`satset/{item.key}_moving/{dir}`, "satset_moving", "Satset (Moving)", function(a)
			return runBurstCase(a, dir, item.event, makeSatsetInputs(item.fixture, "moving", 200))
		end)
	end
end

-- 3. BlinkBlox Scenarios (XopoIII/BlinkBlox @ f176395)
add("blinkblox/many_events_128", "blinkblox", "BlinkBlox Scenarios", function(a)
	local names = table.create(128) :: { string }
	for i = 1, 128 do
		names[i] = string.format("Many%03d", i)
	end
	return runFramedCase(a, "download", 1, 20, 100, "many128", function(pair, onRecv)
		local unsubs = table.create(128) :: { () -> () }
		for i = 1, 128 do
			unsubs[i] = pair.on(names[i], onRecv)
		end
		return unsubs, function(frame: number)
			for i = 1, 100 do
				local idx = ((frame * 100 + i - 1) % 128) + 1
				pair.send(names[idx], (frame + i) % 256, 1)
			end
		end
	end)
end)

add("blinkblox/crowd_broadcast_50", "blinkblox", "BlinkBlox Scenarios", function(a)
	local frames = 5
	local units = table.create(100) :: { any }
	for i = 1, 100 do
		units[i] = makeBBUnit(i, 1)
	end
	return runFramedCase(a, "download", 50, frames, 100 * 50, nil, function(pair, onRecv)
		local unsubs = { pair.on("BBUnit", onRecv) }
		local bcast = pair.broadcast
		return unsubs, function(_frame: number)
			for i = 1, 100 do
				if bcast then
					bcast("BBUnit", units[i])
				else
					for p = 1, 50 do
						pair.send("BBUnit", units[i], p)
					end
				end
			end
		end
	end)
end)

add("blinkblox/unreliable_input", "blinkblox", "BlinkBlox Scenarios", function(a)
	local frames = 20
	local inputs = table.create(8) :: { any }
	for i = 1, 8 do
		inputs[i] = { move = (i * 19) % 256, turn = i * 100 - 400, jump = i == 1, sprint = i % 2 == 0 }
	end
	return runFramedCase(a, "upload", 1, frames, 8, nil, function(pair, onRecv)
		return { pair.on("BBInput", onRecv) }, function(_frame: number)
			for i = 1, 8 do
				pair.send("BBInput", inputs[i], 1)
			end
		end
	end)
end)

add("blinkblox/world_stream_50", "blinkblox", "BlinkBlox Scenarios", function(a)
	local frames = 10
	local world = table.create(16) :: { any }
	for i = 1, 16 do
		world[i] = makeBBUnit(i, 1)
	end
	local selves = table.create(50) :: { any }
	for p = 1, 50 do
		selves[p] = makeBBUnit(100 + p, 1)
	end
	return runFramedCase(a, "download", 50, frames, 50 + 50, nil, function(pair, onRecv)
		local unsubs = { pair.on("BBWorld", onRecv), pair.on("BBSelf", onRecv) }
		local bcast = pair.broadcast
		return unsubs, function(_frame: number)
			if bcast then
				bcast("BBWorld", world)
			else
				for p = 1, 50 do
					pair.send("BBWorld", world, p)
				end
			end
			for p = 1, 50 do
				pair.send("BBSelf", selves[p], p)
			end
		end
	end)
end)

-- 4. Relay event-v1 (steven-dinh/relay @ 31eb41a)
add("relay/tiny_steady_c2s", "relay", "Relay event-v1", function(a)
	local items = table.create(120) :: { any }
	for i = 1, 120 do
		items[i] = makeRelayTiny(i)
	end
	return runFramedCase(a, "upload", 1, 120, 1, nil, function(pair, onRecv)
		return { pair.on("RelayTiny", onRecv) }, function(frame: number)
			pair.send("RelayTiny", items[frame], 1)
		end
	end)
end)

add("relay/state_steady_c2s", "relay", "Relay event-v1", function(a)
	local items = table.create(120) :: { any }
	for i = 1, 120 do
		items[i] = makeRelayState(i)
	end
	return runFramedCase(a, "upload", 1, 120, 1, nil, function(pair, onRecv)
		return { pair.on("RelayState", onRecv) }, function(frame: number)
			pair.send("RelayState", items[frame], 1)
		end
	end)
end)

add("relay/state_burst_c2s", "relay", "Relay event-v1", function(a)
	local items = table.create(120) :: { any }
	for i = 1, 120 do
		items[i] = makeRelayState(i)
	end
	return runFramedCase(a, "upload", 1, 30, 4, nil, function(pair, onRecv)
		return { pair.on("RelayState", onRecv) }, function(frame: number)
			local base = (frame - 1) * 4
			for j = 1, 4 do
				pair.send("RelayState", items[base + j], 1)
			end
		end
	end)
end)

add("relay/state_broadcast_8p", "relay", "Relay event-v1", function(a)
	local items = table.create(120) :: { any }
	for i = 1, 120 do
		items[i] = makeRelayState(i)
	end
	return runFramedCase(a, "download", 8, 120, 8, nil, function(pair, onRecv)
		local bcast = pair.broadcast
		return { pair.on("RelayState", onRecv) }, function(frame: number)
			if bcast then
				bcast("RelayState", items[frame])
			else
				for p = 1, 8 do
					pair.send("RelayState", items[frame], p)
				end
			end
		end
	end)
end)

-- 5. VirtualNet Payloads (Virtualdesign0/VirtualNet @ 4e7d72b)
add("virtualnet/tiny_200", "virtualnet", "VirtualNet Payloads", function(a)
	local items = table.create(200) :: { number }
	for i = 1, 200 do
		items[i] = i * 17
	end
	return runBurstCase(a, "upload", "VNetTiny", items)
end)

add("virtualnet/small_200", "virtualnet", "VirtualNet Payloads", function(a)
	local items = table.create(200) :: { any }
	for i = 1, 200 do
		items[i] = { id = i, flag = i % 2 == 0, code = "item_" .. tostring(i) }
	end
	return runBurstCase(a, "upload", "VNetSmall", items)
end)

add("virtualnet/medium_100", "virtualnet", "VirtualNet Payloads", function(a)
	local items = table.create(100) :: { any }
	for i = 1, 100 do
		items[i] = makeVNetMedium(i)
	end
	return runBurstCase(a, "download", "VNetMedium", items)
end)

add("virtualnet/large_32", "virtualnet", "VirtualNet Payloads", function(a)
	local items = table.create(32) :: { any }
	for i = 1, 32 do
		items[i] = makeVNetLarge(i)
	end
	return runBurstCase(a, "download", "VNetLarge", items)
end)

add("virtualnet/frame_entity_200", "virtualnet", "VirtualNet Payloads", function(a)
	local items = table.create(200) :: { any }
	for i = 1, 200 do
		items[i] = {
			active = i % 2 == 0,
			health = 800 + (i % 200),
			id = 100000 + i,
			position = harness.vec3(12.5 + i * 0.25, 4.25, -19.75 - i * 0.125),
			velocity = harness.vec3(1.5, 0, -3.25),
		}
	end
	return runBurstCase(a, "download", "VNetFrameEntity", items)
end)

-- 6. NetRay-Compile (AstaWasTaken/NetRay-Compile @ bf31a77)
add("netray/car_4800_batched40", "netray", "NetRay-Compile", function(a)
	local cars = table.create(1000) :: { any }
	for id = 1, 1000 do
		cars[id] = {
			brand = "NetRay",
			carName = "Car" .. tostring(id),
			carId = id,
			available = id % 2 == 0,
			dealers = id % 16,
			price = id * 123.5,
		}
	end
	return runFramedCase(a, "upload", 1, 120, 40, nil, function(pair, onRecv)
		return { pair.on("NetRayCar", onRecv) }, function(frame: number)
			local base = (frame - 1) * 40
			for j = 1, 40 do
				local id = ((base + j - 1) % 1000) + 1
				pair.send("NetRayCar", cars[id], 1)
			end
		end
	end)
end)

add("netray/state_sparse_s2c", "netray", "NetRay-Compile", function(a)
	local items = table.create(20) :: { any }
	for i = 1, 20 do
		items[i] = { a = 1, b = i * 3, c = 3 }
	end
	return runFramedCase(a, "download", 1, 120, 20, nil, function(pair, onRecv)
		return { pair.on("NetRayState", onRecv) }, function(_frame: number)
			for i = 1, 20 do
				pair.send("NetRayState", items[i], 1)
			end
		end
	end)
end)

add("netray/state_changing_s2c", "netray", "NetRay-Compile", function(a)
	local items = table.create(20) :: { any }
	for i = 1, 20 do
		items[i] = { a = i, b = i * 3, c = i * 7 }
	end
	return runFramedCase(a, "download", 1, 120, 20, nil, function(pair, onRecv)
		return { pair.on("NetRayState", onRecv) }, function(_frame: number)
			for i = 1, 20 do
				pair.send("NetRayState", items[i], 1)
			end
		end
	end)
end)

-- 7. Courier RPG/Shooter Schedule (XoifaiI/Courier @ 16dc426)
add("courier/schedule_8msg", "courier", "Courier Schedule", function(a)
	local schedule = makeCourierSchedulePayloads(240)
	local evNames = { "CourierMove", "CourierUnit", "CourierHits", "CourierSlot", "CourierQuest", "CourierTokens" }
	return runFramedCase(a, "upload", 1, 30, 8, nil, function(pair, onRecv)
		local unsubs = {}
		for _, ev in evNames do
			table.insert(unsubs, pair.on(ev, onRecv))
		end
		return unsubs, function(frame: number)
			local base = (frame - 1) * 8
			for j = 1, 8 do
				local item = schedule[base + j]
				pair.send(item.event, item.value, 1)
			end
		end
	end)
end)

add("courier/schedule_64msg", "courier", "Courier Schedule", function(a)
	local schedule = makeCourierSchedulePayloads(640)
	local evNames = { "CourierMove", "CourierUnit", "CourierHits", "CourierSlot", "CourierQuest", "CourierTokens" }
	return runFramedCase(a, "upload", 1, 10, 64, nil, function(pair, onRecv)
		local unsubs = {}
		for _, ev in evNames do
			table.insert(unsubs, pair.on(ev, onRecv))
		end
		return unsubs, function(frame: number)
			local base = (frame - 1) * 64
			for j = 1, 64 do
				local item = schedule[base + j]
				pair.send(item.event, item.value, 1)
			end
		end
	end)
end)

add("courier/tagged_unions", "courier", "Courier Schedule", function(a)
	return runBurstCase(a, "upload", "CourierAbility", makeCourierAbilities(200))
end)

-- 8. Lync Suite (Axp3cter/Lync @ 3dbcbd3)
add("lync/empty_flush_1000", "lync", "Lync Suite", function(a)
	local pair = a.createPair("upload", 1)
	local ok, resultOrErr = pcall(function(): TrackCResult
		local function executeOnce(): (number, number)
			local t0 = os.clock()
			for _ = 1, 1000 do
				pair.flush()
			end
			local t1 = os.clock()
			return (t1 - t0) * 1e6, 0
		end
		for _ = 1, WARMUPS do
			executeOnce()
		end
		harness.gc()
		local totalSamples = table.create(SAMPLES) :: { number }
		local sendSamples = table.create(SAMPLES) :: { number }
		local recvSamples = table.create(SAMPLES) :: { number }
		for s = 1, SAMPLES do
			local sUs, rUs = executeOnce()
			totalSamples[s] = sUs
			sendSamples[s] = sUs
			recvSamples[s] = rUs
		end
		return {
			samplesUs = totalSamples,
			sendUs = sendSamples,
			recvUs = recvSamples,
			bytes = 0,
			packets = 0,
			delivered = 0,
			expected = 0,
			sampleHex = nil,
			sampleHexBytes = 0,
		}
	end)
	pcall(pair.destroy)
	if not ok then
		error(resultOrErr, 0)
	end
	return resultOrErr
end)

add("lync/empty_event_200", "lync", "Lync Suite", function(a)
	local pair = a.createPair("upload", 1)
	local count = 0
	local unsub = pair.on("LyncEmpty", function()
		count += 1
	end)
	local ok, resultOrErr = pcall(function(): TrackCResult
		local function executeOnce(): (number, number, number, number)
			count = 0
			local t0 = os.clock()
			for _ = 1, 200 do
				pair.send("LyncEmpty", nil, 1)
			end
			pair.flush()
			local t1 = os.clock()
			local p, b = pair.deliver()
			local t2 = os.clock()
			return (t1 - t0) * 1e6, (t2 - t1) * 1e6, p, b
		end
		local lastPkt, lastBytes = 0, 0
		for _ = 1, WARMUPS do
			local _, _, p, b = executeOnce()
			lastPkt, lastBytes = p, b
			if count ~= 200 then
				harness.fail("limit-exceeded", `LyncEmpty incomplete: {count}/200`)
			end
		end
		local sampleHex, sampleHexBytes = toHexSample(pair.lastPackets())
		harness.gc()
		local totalSamples = table.create(SAMPLES) :: { number }
		local sendSamples = table.create(SAMPLES) :: { number }
		local recvSamples = table.create(SAMPLES) :: { number }
		for s = 1, SAMPLES do
			local sUs, rUs, p, b = executeOnce()
			totalSamples[s] = sUs + rUs
			sendSamples[s] = sUs
			recvSamples[s] = rUs
			lastPkt, lastBytes = p, b
		end
		return {
			samplesUs = totalSamples,
			sendUs = sendSamples,
			recvUs = recvSamples,
			bytes = lastBytes,
			packets = lastPkt,
			delivered = count,
			expected = 200,
			sampleHex = sampleHex,
			sampleHexBytes = sampleHexBytes,
		}
	end)
	pcall(unsub)
	pcall(pair.destroy)
	if not ok then
		error(resultOrErr, 0)
	end
	return resultOrErr
end)

add("lync/fanout_10p", "lync", "Lync Suite", function(a)
	local motions = table.create(20) :: { any }
	for i = 1, 20 do
		motions[i] = makeLyncMotion(i)
	end
	return runFramedCase(a, "download", 10, 20, 10, nil, function(pair, onRecv)
		local bcast = pair.broadcast
		return { pair.on("LyncMotion", onRecv) }, function(frame: number)
			if bcast then
				bcast("LyncMotion", motions[frame])
			else
				for p = 1, 10 do
					pair.send("LyncMotion", motions[frame], p)
				end
			end
		end
	end)
end)

add("lync/motion_burst_200", "lync", "Lync Suite", function(a)
	local motions = table.create(200) :: { any }
	for i = 1, 200 do
		motions[i] = makeLyncMotion(i)
	end
	return runBurstCase(a, "download", "LyncMotion", motions)
end)

M.cases = cases

return M
