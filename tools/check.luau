-- Run with "lune run tools/check" from the checkout root.
local luau = require("@lune/luau")
local fs = require("@lune/fs")
local roblox = require("@lune/roblox")
local Vec, Vec2, Col3, CF = roblox.Vector3, roblox.Vector2, roblox.Color3, roblox.CFrame
local env = {
	Vector3 = Vec,
	Vector2 = Vec2,
	Color3 = Col3,
	CFrame = CF,
}

local function loadModule(path)
	return luau.load(fs.readFile(path .. ".luau"), {
		debugName = path,
		environment = env,
		injectGlobals = true,
	})()
end
local S = loadModule("src/Serializer")
local N = loadModule("src/Network")
local generate = require("./generator")
local count = 0
local function register(name, fn)
	local ok, reason = pcall(fn)
	assert(ok, name .. "   " .. tostring(reason))
	count += 1
end
loadModule("tests/Serializer_Test")(register, S, Vec, false)
loadModule("tests/Network_Test")(register, S, N)
register("RPC releases completed timers and failed requests", function()
	local timers, receive, packet, fail = {}, nil, nil, false
	local scheduler = {
		delay = function(_, fn)
			timers[fn] = true
			return fn
		end,
		cancel = function(fn)
			assert(timers[fn])
			timers[fn] = nil
		end,
	}
	local network = luau.load(fs.readFile("src/Network.luau"), {
		environment = {
			task = scheduler,
		},
		injectGlobals = true,
	})()
	local net = network.create("Timers", {
		Q = network.query(1, S.u8, S.u8),
	}, {}, function(_, _, _, recv)
		receive = recv
		return {
			server = false,
			close = function() end,
			send = function(_, b)
				if fail then
					error("send failure")
				end
				packet = b
			end,
		}
	end)
	local function request(v)
		local ok, result
		local thread = coroutine.create(function()
			ok, result = pcall(net.Q.Invoke, net.Q, v, 5)
		end)
		assert(coroutine.resume(thread))
		return function()
			return ok, result
		end
	end
	assert(request(300)() == false)
	fail = true
	assert(request(1)() == false)
	fail = false
	assert(next(net._state.pendingQ) == nil and next(timers) == nil)
	local first = request(2)
	local id = buffer.readu16(packet, 1)
	net._state.nextQid = id - 1
	local second = request(3)
	assert(buffer.readu16(packet, 1) ~= id)
	local reply = buffer.create(5)
	buffer.writeu8(reply, 0, 1)
	buffer.writeu16(reply, 1, id)
	buffer.writeu8(reply, 3, 1)
	buffer.writeu8(reply, 4, 42)
	receive(nil, reply, false)
	local ok, res = first()
	assert(ok and res == 42 and second() == nil)
	-- A duplicate response cannot complete another pending request.
	receive(nil, reply, false)
	assert(second() == nil)
	local timeout = next(timers)
	assert(timeout and next(timers, timeout) == nil)
	timers[timeout] = nil
	timeout()
	assert(second() == false and next(net._state.pendingQ) == nil)
	-- The second request has timed out. Its late reply must be ignored.
	local expiredId = buffer.readu16(packet, 1)
	local third = request(4)
	buffer.writeu16(reply, 1, expiredId)
	receive(nil, reply, false)
	assert(third() == nil)
	net:Destroy()
	assert(third() == false and next(timers) == nil)
end)
register("Examples filter public rows, respect closed portals and reuse output", function()
	local portals = loadModule("examples/PortalZones")({ 1, 2, 3 }, { {
		a = 1,
		b = 2,
	}, {
		a = 2,
		b = 3,
		open = false,
	} })
	assert(portals[1][2] and not portals[1][3])
	local viewer = {
		id = 1,
		position = vector.zero,
		zone = 1,
	}
	local nearby = {
		id = 2,
		position = vector.create(-1, 0, 0),
		zone = 2,
	}
	local hidden = {
		id = 3,
		position = vector.create(2, 0, 0),
		zone = 3,
	}
	local grid = loadModule("examples/SpatialInterest")(5)
	grid.rebuild({ viewer, nearby, hidden })
	local visible = grid.query(viewer, {}, portals[1])
	assert(#visible == 1 and visible[1] == nearby)
	local selectRows = loadModule("examples/ActiveRows")(table.freeze(visible))
	local rows, full = selectRows(visible, {})
	assert(full and rows == visible)
	rows, full = selectRows(visible, { nearby, hidden })
	assert(not full and #rows == 1 and rows[1] == nearby)
	grid.rebuild({ viewer })
	assert(#grid.query(viewer, {}, portals[1]) == 0)
	local filter = loadModule("examples/Interest")(1, 5)
	local entity = {
		id = 2,
		position = Vec.new(3, 0, 0),
	}
	local output = filter({ entity }, Vec.zero, 0, {})
	assert(output[1] == entity)
	assert(#filter({ entity }, Vec.zero, 1, output) == 0)
end)

register("The fixed roster example fits in one unreliable payload", function()
	local codec = loadModule("examples/ColumnSnapshot")(S).Entities
	local data = S.encode(codec, {
		tick = 255,
		values = table.create(600, 1),
	})
	assert(buffer.len(data) == 601 and #S.decode(codec, data).values == 600)
end)

local schema = loadModule("tests/fixtures/Schema")(S)
local compiled = loadModule("tests/fixtures/Compiled")

register("Ion.batched checks values and defers sends until flush", function()
	local sent = 0
	local function open()
		return {
			server = true,
			isPlayer = function(peer)
				return peer == "recipient"
			end,
			send = function(peer, packet)
				assert(peer == "recipient" and buffer.len(packet) > 0)
				sent += 1
			end,
			close = function() end,
		}
	end
	local ion = luau.load(fs.readFile("src/Ion.luau"), {
		environment = {
			script = {
				Network = N,
				Serializer = S,
				Transport = {
					open = open,
				},
			},
			require = function(module)
				return module
			end,
		},
		injectGlobals = true,
	})()
	local options = ion.batched(compiled)
	assert(options.compiled == compiled and options.batch)
	local net = ion.create("Bursts", {
		Score = ion.toClient(S.u8),
	}, options)
	assert(not pcall(function()
		net.Score:FireClient("recipient", 256)
	end))
	net.Score:FireClient("recipient", 42)
	assert(sent == 0)
	net:Flush()
	assert(sent == 1)
	net:Destroy()
end)

loadModule("tests/Compiled_Test")(register, S, Vec, schema, compiled, N)
loadModule("tests/Integration_Test")(register, S, N, generate, {
	Vector3 = Vec,
	Vector2 = Vec2,
	Color3 = Col3,
	CFrame = CF,
	load = function(src, name)
		return luau.load(src, {
			debugName = name,
			environment = env,
			injectGlobals = true,
		})
	end,
})
print("Passed " .. count .. " portable checks")
