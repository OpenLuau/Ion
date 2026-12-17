--!strict
--!optimize 2
--!nolint DeprecatedApi

-- Shared benchmark harness: deterministic sfc32/xmur3a PRNG, isolated sample collection,
-- mock Roblox environment (Vector3, CFrame, Color3, RemoteEvent, RunService), work counters,
-- deep equality, and minimal JSON serializer.

local M = {}

M.DEADLINE = 8 -- max seconds for a single timed sample block before timeout DNF
M.BUDGET = 10 -- max timed seconds across inner repeats
M.WALL = 30 -- max wall-clock seconds per invocation

local collectAll = (collectgarbage :: unknown) :: (string) -> number

function M.gc()
	collectAll("collect")
end

-- Structured failure carrying a classified status string.
local Failure = {
	__tostring = function(f: { message: string }): string
		return f.message
	end,
}

function M.fail(status: "timeout" | "wrong" | "limit-exceeded" | "unsupported", message: string): never
	error(setmetatable({ status = status, message = message }, Failure))
end

function M.expect(cond: boolean, message: string)
	if not cond then
		M.fail("wrong", message)
	end
end

function M.checkDeadline(secs: number, what: string)
	if secs > M.DEADLINE then
		M.fail("timeout", string.format("deadline exceeded: %.2fs %s", secs, what))
	end
end

-- Run `samples` timed blocks after `warmups` untimed warmups, returning all sample durations
-- in microseconds (preserving full distribution for median, IQR, MAD, and p95 in Python).
function M.sampleUs(warmups: number, samples: number, fn: () -> (), gcBeforeEach: boolean?): { number }
	for _ = 1, warmups do
		fn()
	end
	if gcBeforeEach ~= false then
		M.gc()
	end
	local out = table.create(samples) :: { number }
	local stop = os.clock() + M.WALL
	local spent = 0
	for i = 1, samples do
		if gcBeforeEach then
			M.gc()
		end
		local t0 = os.clock()
		fn()
		local dt = os.clock() - t0
		M.checkDeadline(dt, "sample")
		out[i] = dt * 1e6
		spent += dt
		if spent > M.BUDGET or os.clock() > stop then
			break
		end
	end
	return out
end

-- Deep structural equality (handles Luau native vectors, tables, floats with optional tolerance).
function M.deepEqual(a: any, b: any, eps: number?): boolean
	if a == b then
		return true
	end
	local ta, tb = type(a), type(b)
	if ta ~= tb then
		return false
	end
	if ta == "number" then
		if eps ~= nil then
			return math.abs(a - b) <= eps
		end
		return a == b
	elseif ta == "vector" then
		if eps ~= nil then
			return math.abs(a.x - b.x) <= eps and math.abs(a.y - b.y) <= eps and math.abs(a.z - b.z) <= eps
		end
		return a.x == b.x and a.y == b.y and a.z == b.z
	elseif ta ~= "table" then
		return false
	end
	for k, va in a do
		if not M.deepEqual(va, b[k], eps) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

-- Deep clone for isolating sender inputs from mutation checks.
function M.deepClone(v: any): any
	if type(v) ~= "table" then
		return v
	end
	local out = table.clone(v)
	for k, child in out do
		if type(child) == "table" then
			out[k] = M.deepClone(child)
		end
	end
	return out
end

-- Bit-exact sfc32 / xmur3a PRNG (identical to luau-reactivity-benchmark).
local band, bxor, rshift, lshift, lrotate = bit32.band, bit32.bxor, bit32.rshift, bit32.lshift, bit32.lrotate
local M32 = 0x100000000

local function imul(a: number, b: number): number
	local ah, al = rshift(a, 16), band(a, 0xffff)
	local bh, bl = rshift(b, 16), band(b, 0xffff)
	return (al * bl + lshift(band(ah * bl + al * bh, 0xffff), 16)) % M32
end

local function xmur3a(str: string): () -> number
	local h = 2166136261
	for i = 1, #str do
		local k = imul(string.byte(str, i), 3432918353)
		h = bxor(h, imul(lrotate(k, 15), 461845907))
		h = (imul(lrotate(h, 13), 5) + 3864292196) % M32
	end
	h = bxor(h, #str)
	return function(): number
		h = imul(bxor(h, rshift(h, 16)), 2246822507)
		h = imul(bxor(h, rshift(h, 13)), 3266489909)
		h = bxor(h, rshift(h, 16))
		return h
	end
end

function M.rng(seed: string?): () -> number
	local hash = xmur3a(seed or "ion-bench-v1")
	local a, b, c, d = hash(), hash(), hash(), hash()
	return function(): number
		local t = (a + b) % M32
		a = bxor(b, rshift(b, 9))
		b = (c * 9) % M32
		c = lrotate(c, 21)
		d = (d + 1) % M32
		t = (t + d) % M32
		c = (c + t) % M32
		return t / M32
	end
end

-- Deterministic integer in [lo, hi] inclusive.
function M.randInt(nextF: () -> number, lo: number, hi: number): number
	return lo + math.floor(nextF() * (hi - lo + 1))
end

-- Minimal portable Roblox mock primitives for headless Luau (Vector3 backed by native Luau vector).
M.IS_ROBLOX = (game :: any) ~= nil

M.Vector3 = if M.IS_ROBLOX
	then Vector3 :: any
	else {
		new = vector.create,
		zero = vector.zero,
		one = vector.create(1, 1, 1),
	}

function M.vec3(x: number, y: number, z: number): any
	return M.Vector3.new(x, y, z)
end

-- Mock Roblox environment factory for competitor libraries in headless Luau.
function M.createMockEnv(playerCount: number?)
	local count = playerCount or 1
	local players = table.create(count) :: { any }
	local playersParent = {}
	for i = 1, count do
		players[i] = {
			Name = `Player{i}`,
			UserId = i,
			Parent = playersParent,
			IsA = function(_, cls: string)
				return cls == "Player"
			end,
		}
	end

	local function makeSignal()
		local listeners: { (...any) -> () } = {}
		local sig = {}
		function sig:Connect(fn: (...any) -> ())
			table.insert(listeners, fn)
			local active = true
			return {
				Connected = true,
				Disconnect = function(conn: any)
					if not active then
						return
					end
					active = false
					conn.Connected = false
					local idx = table.find(listeners, fn)
					if idx then
						table.remove(listeners, idx)
					end
				end,
			}
		end
		function sig:Fire(...)
			for i = 1, #listeners do
				listeners[i](...)
			end
		end
		function sig:Clear()
			table.clear(listeners)
		end
		return sig
	end

	local packets: { { player: any, data: buffer, unreliable: boolean, refs: any, remote: any } } = {}
	local rawPackets: { buffer } = {}
	local lastPacketRemote: any = nil
	local rawStale = false

	local function pushRaw(data: any)
		if rawStale then
			table.clear(rawPackets)
			rawStale = false
		end
		if type(data) == "buffer" then
			table.insert(rawPackets, data)
		end
	end

	local function makeRemote(name: string, className: string, unreliable: boolean)
		local onServer = makeSignal()
		local onClient = makeSignal()
		local attrs: { [string]: any } = {}
		local r: any = {
			Name = name,
			ClassName = className,
			OnServerEvent = onServer,
			OnClientEvent = onClient,
			AttributeChanged = makeSignal(),
			_children = {},
		}
		function r:IsA(cls: string)
			return cls == className
		end
		function r:GetAttribute(k: string)
			return attrs[k]
		end
		function r:SetAttribute(k: string, v: any)
			attrs[k] = v
		end
		function r:FireServer(data: any, refs: any)
			lastPacketRemote = r
			table.insert(packets, { player = players[1], data = data, unreliable = unreliable, refs = refs, remote = r })
			pushRaw(data)
		end
		function r:FireClient(p: any, data: any, refs: any)
			lastPacketRemote = r
			table.insert(packets, { player = p, data = data, unreliable = unreliable, refs = refs, remote = r })
			pushRaw(data)
		end
		function r:FireAllClients(data: any, refs: any)
			lastPacketRemote = r
			for i = 1, #players do
				table.insert(packets, { player = players[i], data = data, unreliable = unreliable, refs = refs, remote = r })
			end
			pushRaw(data)
		end
		function r:Destroy()
			onServer:Clear()
			onClient:Clear()
		end
		return r
	end

	local storageChildren: { [string]: any } = {}
	local function makeFolder(name: string)
		local attrs: { [string]: any } = {}
		local children: { [string]: any } = {}
		local f: any = {
			Name = name,
			ClassName = "Folder",
			Archivable = true,
			_children = children,
		}
		function f:IsA(cls: string)
			return cls == "Folder"
		end
		function f:GetAttribute(k: string)
			return attrs[k]
		end
		function f:SetAttribute(k: string, v: any)
			attrs[k] = v
		end
		function f:FindFirstChild(childName: string)
			return children[childName]
		end
		function f:WaitForChild(childName: string)
			return children[childName]
		end
		function f:GetChildren()
			local arr = {}
			for _, v in children do
				table.insert(arr, v)
			end
			return arr
		end
		function f:Destroy()
			for _, v in children do
				if type(v.Destroy) == "function" then
					v:Destroy()
				end
			end
			table.clear(children)
			if storageChildren[name] == f then
				storageChildren[name] = nil
			end
		end
		return f
	end

	local function attachParent(obj: any, parent: any)
		if parent == nil then
			return
		end
		if parent._children then
			parent._children[obj.Name] = obj
		elseif parent == storageChildren then
			storageChildren[obj.Name] = obj
		end
	end

	local function wrapInstance(obj: any): any
		return setmetatable(obj, {
			__newindex = function(self, k, v)
				rawset(self, k, v)
				if k == "Parent" and v ~= nil then
					attachParent(self, v)
				elseif k == "Name" and rawget(self, "Parent") ~= nil then
					attachParent(self, rawget(self, "Parent"))
				end
			end,
		})
	end

	local defaultReliable = wrapInstance(makeRemote("Remote", "RemoteEvent", false))
	local defaultUnreliable = wrapInstance(makeRemote("Unreliable", "UnreliableRemoteEvent", true))

	local replicatedStorage: any = {
		_children = storageChildren,
	}
	function replicatedStorage:FindFirstChild(name: string)
		local found = storageChildren[name]
		if found then
			return found
		end
		if name == "ZAP" then
			return self
		end
		return nil
	end
	function replicatedStorage:WaitForChild(name: string)
		local found = self:FindFirstChild(name)
		if found then
			return found
		end
		if string.find(string.lower(name), "unreliable", 1, true) then
			return defaultUnreliable
		end
		return defaultReliable
	end

	local instanceApi = {
		new = function(className: string, parent: any?)
			local obj: any
			if className == "Folder" then
				obj = wrapInstance(makeFolder("Folder"))
			elseif className == "RemoteEvent" then
				obj = wrapInstance(makeRemote("RemoteEvent", "RemoteEvent", false))
				defaultReliable = obj
			elseif className == "UnreliableRemoteEvent" then
				obj = wrapInstance(makeRemote("UnreliableRemoteEvent", "UnreliableRemoteEvent", true))
				defaultUnreliable = obj
			else
				obj = wrapInstance(makeFolder(className))
			end
			if parent ~= nil then
				obj.Parent = parent
			end
			return obj
		end,
	}

	local serverHeartbeat = makeSignal()
	local clientHeartbeat = makeSignal()
	local playerAdded = makeSignal()
	local playerRemoving = makeSignal()

	local function makeGame(isServer: boolean)
		local hb = if isServer then serverHeartbeat else clientHeartbeat
		local services: { [string]: any } = {
			Players = {
				GetPlayers = function()
					return players
				end,
				PlayerAdded = playerAdded,
				PlayerRemoving = playerRemoving,
			},
			ReplicatedStorage = replicatedStorage,
			ServerStorage = wrapInstance(makeFolder("ServerStorage")),
			RunService = {
				IsServer = function()
					return isServer
				end,
				IsClient = function()
					return not isServer
				end,
				IsRunning = function()
					return true
				end,
				IsStudio = function()
					return false
				end,
				Heartbeat = hb,
				PreSimulation = hb,
				PostSimulation = hb,
			},
		}
		-- Allow `player.Parent == Players` checks (used by Ion Transport)
		for i = 1, #players do
			players[i].Parent = services.Players
		end
		return {
			GetService = function(_, key: string)
				return services[key]
			end,
		}
	end

	local function spawnImmediate(callback: any, ...: any)
		local thread = if type(callback) == "thread" then callback else coroutine.create(callback)
		local ok, err = coroutine.resume(thread, ...)
		if not ok then
			error(err, 0)
		end
		return thread
	end

	local taskApi = {
		spawn = spawnImmediate,
		defer = spawnImmediate,
		delay = function()
			return coroutine.create(function() end)
		end,
		cancel = function() end,
		wait = function()
			return 1 / 60
		end,
	}

	local mockCFrame = {
		new = vector.create,
		Angles = vector.create,
		identity = vector.zero,
	}
	local mockEnum = setmetatable({}, {
		__index = function()
			return {
				GetEnumItems = function()
					return {}
				end,
			}
		end,
	})

	local serverGame = makeGame(true)
	local clientGame = makeGame(false)
	-- Align player.Parent with serverGame:GetService("Players")
	local serverPlayers = serverGame:GetService("Players")
	for i = 1, #players do
		players[i].Parent = serverPlayers
	end

	return {
		players = players,
		serverGame = serverGame,
		clientGame = clientGame,
		Instance = instanceApi,
		task = taskApi,
		Vector3 = M.Vector3,
		CFrame = mockCFrame,
		Enum = mockEnum,
		packets = packets,
		rawPackets = rawPackets,
		stepServer = function(dt: number?)
			serverHeartbeat:Fire(dt or (1 / 60 + 1e-8))
		end,
		stepClient = function(dt: number?)
			clientHeartbeat:Fire(dt or (1 / 60 + 1e-8))
		end,
		clearPackets = function()
			table.clear(packets)
			table.clear(rawPackets)
			rawStale = false
		end,
		deliverAll = function(upload: boolean): (number, number)
			local totalBytes = 0
			local n = #packets
			local i = 1
			while i <= #packets do
				local pkt = packets[i]
				i += 1
				if type(pkt.data) == "buffer" then
					totalBytes += buffer.len(pkt.data)
				end
				local rem = pkt.remote or (if pkt.unreliable then defaultUnreliable else defaultReliable)
				if upload then
					rem.OnServerEvent:Fire(pkt.player, pkt.data, pkt.refs)
				else
					rem.OnClientEvent:Fire(pkt.data, pkt.refs)
				end
			end
			table.clear(packets)
			rawStale = true
			return n, totalBytes
		end,
		getLastRemote = function()
			return lastPacketRemote
		end,
		getReliable = function()
			return defaultReliable
		end,
		getUnreliable = function()
			return defaultUnreliable
		end,
		destroy = function()
			serverHeartbeat:Clear()
			clientHeartbeat:Clear()
			playerAdded:Clear()
			playerRemoving:Clear()
			table.clear(packets)
			table.clear(rawPackets)
			table.clear(storageChildren)
		end,
	}
end

-- Minimal JSON encoder (strings, numbers, booleans, arrays, objects).
function M.json(v: any): string
	local t = type(v)
	if t == "string" then
		return '"' .. (v :: string):gsub('[%c"\\]', function(c: string): string
			return string.format("\\u%04x", string.byte(c))
		end) .. '"'
	elseif t == "number" then
		local num = v :: number
		if num ~= num or num == math.huge or num == -math.huge then
			return "null"
		elseif num == 0 then
			return "0"
		end
		return string.format("%.17g", num)
	elseif t == "boolean" then
		return tostring(v)
	elseif t == "table" then
		local tbl = v :: { [any]: any }
		if next(tbl) == nil then
			return "[]"
		end
		local parts: { string } = {}
		local n = #tbl
		local isArray = n > 0
		if isArray then
			local count = 0
			for k in tbl do
				if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then
					isArray = false
					break
				end
				count += 1
			end
			if isArray and count == n then
				for idx = 1, n do
					parts[idx] = M.json(tbl[idx])
				end
				return "[" .. table.concat(parts, ",") .. "]"
			end
		end
		for k, x in tbl do
			table.insert(parts, M.json(tostring(k)) .. ":" .. M.json(x))
		end
		table.sort(parts)
		return "{" .. table.concat(parts, ",") .. "}"
	end
	return "null"
end

return M
