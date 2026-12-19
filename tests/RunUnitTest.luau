--!strict
-- Run from the server Command Bar in Studio during Play:
--   require(game.ServerStorage.UnitTest.RunUnitTest)()
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ion = require(ReplicatedStorage.Ion)

local function expectErr(fn: () -> (), label: string)
	local ok = pcall(fn)
	if ok then
		error(`expected error for {label}`, 2)
	end
end

local function checkBasisClose(a: CFrame, b: CFrame, minDot: number, label: string)
	assert(a.RightVector:Dot(b.RightVector) > minDot, `{label}: RightVector drift`)
	assert(a.UpVector:Dot(b.UpVector) > minDot, `{label}: UpVector drift`)
	assert(a.LookVector:Dot(b.LookVector) > minDot, `{label}: LookVector drift`)
end

local function run(): string
	local count = 0
	local function register(name: string, fn: () -> ())
		local ok, problem = pcall(fn)
		if not ok then
			error(`{name}: {tostring(problem)}`, 0)
		end
		count += 1
	end

	register("Vector2 codec roundtrip & non-finite rejection", function()
		local v = Vector2.new(-12.5, 42.25)
		local b = Ion.encode(Ion.vec2, v)
		assert(buffer.len(b) == 8, `vec2 expected 8B, got {buffer.len(b)}B`)
		local dec, err = Ion.decodeSafe(Ion.vec2, b)
		assert(err == nil and dec ~= nil, `vec2 decodeSafe failed: {tostring(err)}`)
		assert(math.abs(dec.X - v.X) < 1e-6 and math.abs(dec.Y - v.Y) < 1e-6, "vec2 mismatch")
		expectErr(function()
			Ion.encode(Ion.vec2, Vector2.new(0 / 0, 1))
		end, "vec2 NaN encode")
		local raw = buffer.create(8)
		buffer.writef32(raw, 4, math.huge)
		local _, infErr = Ion.decodeSafe(Ion.vec2, raw)
		assert(infErr ~= nil, "vec2 Inf decodeSafe must reject")
	end)

	register("Vector3, vec3f16, and vec3Q codecs", function()
		local v = Vector3.new(12.25, -4.5, 31.75)
		local b3 = Ion.encode(Ion.vec3, v)
		assert(buffer.len(b3) == 12, `vec3 expected 12B, got {buffer.len(b3)}B`)
		local d3, e3 = Ion.decodeSafe(Ion.vec3, b3)
		assert(e3 == nil and d3 ~= nil and (d3 - v).Magnitude < 1e-5, "vec3 mismatch")

		local bf16 = Ion.encode(Ion.vec3f16, v)
		assert(buffer.len(bf16) == 6, `vec3f16 expected 6B, got {buffer.len(bf16)}B`)
		local df16, ef16 = Ion.decodeSafe(Ion.vec3f16, bf16)
		assert(ef16 == nil and df16 ~= nil and (df16 - v).Magnitude < 0.1, "vec3f16 mismatch")

		local Q6 = Ion.vec3Q(1 / 16)
		local Q4 = Ion.vec3Q(1 / 16, true)
		local b6 = Ion.encode(Q6, v)
		local b4 = Ion.encode(Q4, v)
		assert(buffer.len(b6) == 6 and buffer.len(b4) == 4, "vec3Q sizes")
		local d6, e6 = Ion.decodeSafe(Q6, b6)
		local d4, e4 = Ion.decodeSafe(Q4, b4)
		assert(e6 == nil and d6 ~= nil and (d6 - v).Magnitude < 0.01, "vec3Q 6B mismatch")
		assert(e4 == nil and d4 ~= nil and (d4 - v).Magnitude < 0.01, "vec3Q 4B packed mismatch")

		expectErr(function()
			Ion.encode(Ion.vec3, Vector3.new(0 / 0, 0, 0))
		end, "vec3 NaN")
		expectErr(function()
			Ion.encode(Q4, Vector3.new(1000, 0, 0))
		end, "vec3Q packed overflow")
	end)

	register("Color3 codec roundtrip", function()
		local c = Color3.fromRGB(17, 128, 245)
		local b = Ion.encode(Ion.color3, c)
		assert(buffer.len(b) == 3, `color3 expected 3B, got {buffer.len(b)}B`)
		local dec, err = Ion.decodeSafe(Ion.color3, b)
		assert(err == nil and dec ~= nil, `color3 decodeSafe failed: {tostring(err)}`)
		assert(math.abs(dec.R - c.R) < 0.005 and math.abs(dec.G - c.G) < 0.005 and math.abs(dec.B - c.B) < 0.005, "color3 mismatch")
	end)

	register("rot32, rot48, cframe, and cframeQ codecs", function()
		local orient = CFrame.Angles(0.7, -1.2, 0.35)
		local pose = CFrame.new(15.5, -3.25, 28.0) * orient

		local br32 = Ion.encode(Ion.rot32, orient)
		assert(buffer.len(br32) == 4, `rot32 expected 4B, got {buffer.len(br32)}B`)
		local dr32, er32 = Ion.decodeSafe(Ion.rot32, br32)
		assert(er32 == nil and dr32 ~= nil, `rot32 decodeSafe failed: {tostring(er32)}`)
		checkBasisClose(orient, dr32, 0.999, "rot32")

		local br48 = Ion.encode(Ion.rot48, orient)
		assert(buffer.len(br48) == 6, `rot48 expected 6B, got {buffer.len(br48)}B`)
		local dr48, er48 = Ion.decodeSafe(Ion.rot48, br48)
		assert(er48 == nil and dr48 ~= nil, `rot48 decodeSafe failed: {tostring(er48)}`)
		checkBasisClose(orient, dr48, 0.99999, "rot48")

		local bcf = Ion.encode(Ion.cframe, pose)
		assert(buffer.len(bcf) == 18, `cframe expected 18B, got {buffer.len(bcf)}B`)
		local dcf, ecf = Ion.decodeSafe(Ion.cframe, bcf)
		assert(ecf == nil and dcf ~= nil, `cframe decodeSafe failed: {tostring(ecf)}`)
		assert((dcf.Position - pose.Position).Magnitude < 1e-4, "cframe position drift")
		checkBasisClose(pose, dcf, 0.99999, "cframe")

		local CFQ = Ion.cframeQ(Ion.vec3Q(1 / 16), Ion.rot32)
		local bcfq = Ion.encode(CFQ, pose)
		assert(buffer.len(bcfq) == 10, `cframeQ expected 10B, got {buffer.len(bcfq)}B`)
		local dcfq, ecfq = Ion.decodeSafe(CFQ, bcfq)
		assert(ecfq == nil and dcfq ~= nil, `cframeQ decodeSafe failed: {tostring(ecfq)}`)
		assert((dcfq.Position - pose.Position).Magnitude < 0.1, "cframeQ position drift")
		checkBasisClose(pose, dcfq, 0.999, "cframeQ")
	end)

	register("Composite Roblox struct, SoA, and Delta", function()
		local Pose = Ion.struct({
			id = Ion.u16,
			pos = Ion.vec3,
			uv = Ion.vec2,
			tint = Ion.color3,
			cf = Ion.cframe,
			active = Ion.bool,
		})
		local PoseSoA = Ion.soa(Pose, { max = 16, delta = { "id" } })
		local PoseDelta = Ion.delta(Ion.keyedArray("id", Pose, 16), { epsilon = 0.001 })
		local base = {
			{
				id = 1,
				pos = Vector3.new(1, 2, 3),
				uv = Vector2.new(0.25, 0.75),
				tint = Color3.fromRGB(200, 100, 50),
				cf = CFrame.new(1, 2, 3) * CFrame.Angles(0.2, 0.4, 0.6),
				active = true,
			},
		}
		local soaDec, soaErr = Ion.decodeSafe(PoseSoA, Ion.encode(PoseSoA, base))
		assert(soaErr == nil and soaDec ~= nil and #soaDec == 1 and soaDec[1].id == 1, "PoseSoA roundtrip")

		local cur = {
			{
				id = 1,
				pos = Vector3.new(1, 2, 3),
				uv = Vector2.new(0.25, 0.75),
				tint = Color3.fromRGB(200, 100, 50),
				cf = CFrame.new(5, 6, 7) * CFrame.Angles(0.5, -0.3, 0.1),
				active = false,
			},
		}
		local db = PoseDelta:encode(base, cur)
		local patched, dErr = PoseDelta:decodeSafe(base, db)
		assert(dErr == nil and patched ~= nil and #patched == 1, `PoseDelta failed: {tostring(dErr)}`)
		assert(patched[1].active == false and (patched[1].cf.Position - Vector3.new(5, 6, 7)).Magnitude < 1e-4, "PoseDelta patch")
		assert(base[1].active == true, "PoseDelta CoW must not mutate baseline")
	end)

	register("Ion.inst references, ordering, and hostile frames", function()
		local player: any = {}
		local otherPlayer: any = {}
		local clientFrames: { any } = {}
		local serverFrames: { any } = {}
		local srvReceive: any, srvReceiveRefs: any
		local cliReceive: any, cliReceiveRefs: any
		local function open(isServer: boolean)
			return function(_n: any, _s: any, _t: any, recv: any, _f: any, _p: any, onRefs: any)
				if isServer then
					srvReceive, srvReceiveRefs = recv, onRefs
				else
					cliReceive, cliReceiveRefs = recv, onRefs
				end
				local sink = if isServer then serverFrames else clientFrames
				return {
					server = isServer,
					players = function()
						return { player, otherPlayer }
					end,
					isPlayer = function()
						return true
					end,
					send = function(to: any, data: buffer)
						table.insert(sink, { to = to, data = data })
					end,
					sendRefs = function(to: any, data: buffer, refs: any)
						table.insert(sink, { to = to, data = data, refs = table.clone(refs) })
					end,
					close = function() end,
				}
			end
		end
		local function makeSchema()
			return {
				Grab = Ion.toServer(Ion.u16, Ion.inst("BasePart")),
				Bag = Ion.toServer(Ion.struct({ owner = Ion.inst(), extra = Ion.opt(Ion.inst()), parts = Ion.array(Ion.inst("BasePart")) })),
				Plain = Ion.toServer(Ion.u8),
				Show = Ion.toClient(Ion.u8, Ion.inst("BasePart")),
			}
		end
		local server = Ion.net("Refs", makeSchema(), nil, open(true))
		local client = Ion.net("Refs", makeSchema(), { validate = true }, open(false))
		local log: { any } = {}
		local clientLog: { any } = {}
		server.Grab.on(function(_p, id, part)
			table.insert(log, { "Grab", id, part })
		end)
		server.Bag.on(function(_p, bag)
			table.insert(log, { "Bag", bag })
		end)
		server.Plain.on(function(_p, n)
			table.insert(log, { "Plain", n })
		end)
		client.Show.on(function(n, part)
			table.insert(clientLog, { n, part })
		end)
		local function pumpToServer()
			client.flush()
			for _, frame in clientFrames do
				if frame.refs then
					srvReceiveRefs(player, frame.data, frame.refs)
				else
					srvReceive(player, frame.data, false)
				end
			end
			table.clear(clientFrames)
		end

		local part, other, folder = Instance.new("Part"), Instance.new("Part"), Instance.new("Folder")
		client.Plain.send(1)
		client.Grab.send(7, part)
		client.Plain.send(2)
		client.Bag.send({ owner = folder, extra = nil, parts = { part, part } })
		client.Grab.send(8, nil)
		client.flush()
		assert(#clientFrames == 1 and #clientFrames[1].refs == 3, "messages should share one frame and reuse a repeated reference")
		pumpToServer()
		assert(#log == 5, `expected 5 messages, got {#log}`)
		assert(log[1][2] == 1 and log[2][2] == 7 and log[2][3] == part and log[3][2] == 2, "reference order or value")
		local bag = log[4][2]
		assert(bag.owner == folder and bag.extra == nil and #bag.parts == 2 and bag.parts[2] == part, "nested references")
		assert(log[5][2] == 8 and log[5][3] == nil, "nil reference")

		-- Server -> client roundtrips (broadcast, send, sendList, sendExcept, and unseen nil delivery)
		server.Show.broadcast(1, part)
		server.Show.send(player, 2, other)
		server.Show.sendList({ player, otherPlayer }, 3, part)
		server.Show.sendExcept(player, 4, other)
		server.flush()
		assert(#serverFrames == 3, `expected 3 server frames, got {#serverFrames}`)
		for _, frame in serverFrames do
			if frame.to == nil or frame.to == player then
				if frame.refs then
					cliReceiveRefs(nil, frame.data, frame.refs)
				else
					cliReceive(nil, frame.data, false)
				end
			end
		end
		assert(#clientLog == 3 and clientLog[1][2] == part and clientLog[2][2] == other and clientLog[3][2] == part, "toClient reference values")
		table.clear(clientLog)
		cliReceiveRefs(nil, serverFrames[1].data, {}) -- unseen Instance arrives as nil on client
		assert(#clientLog == 1 and clientLog[1][1] == 1 and clientLog[1][2] == nil, "toClient unseen Instance arrives as nil")
		table.clear(serverFrames)

		-- Hostile frames: none may reach a listener (including multi-event atomicity, non-canonical, and >4096)
		client.Grab.send(9, part)
		client.flush()
		local good = clientFrames[1].data
		table.clear(clientFrames)
		client.Plain.send(42)
		client.Grab.send(10, part)
		client.flush()
		local multiGood = clientFrames[1].data
		table.clear(clientFrames)
		table.clear(log)
		local long = buffer.create(buffer.len(good) + 1)
		buffer.copy(long, 0, good)
		local short = buffer.create(buffer.len(good) - 1)
		buffer.copy(short, 0, good, 0, buffer.len(short))
		local nonCanon = buffer.create(6)
		buffer.copy(nonCanon, 0, good, 0, 3)
		buffer.writeu8(nonCanon, 3, 255)
		buffer.writeu16(nonCanon, 4, 1)
		local over4096 = buffer.create(6)
		buffer.copy(over4096, 0, good, 0, 3)
		buffer.writeu8(over4096, 3, 255)
		buffer.writeu16(over4096, 4, 4097)
		srvReceiveRefs(player, good, { folder }) -- wrong class
		srvReceiveRefs(player, multiGood, { folder }) -- valid leading Plain + wrong-class final Grab must leak 0 callbacks
		srvReceiveRefs(player, good, { "Part" }) -- not an Instance
		srvReceiveRefs(player, good, part) -- reference list is not a table
		srvReceiveRefs(player, long, { part }) -- trailing byte
		srvReceiveRefs(player, short, { part }) -- truncated
		srvReceiveRefs(player, nonCanon, { part }) -- non-canonical extended reference
		srvReceiveRefs(player, over4096, {}) -- reference index > 4096
		srvReceiveRefs(player, buffer.create(0), { part })
		srvReceiveRefs(player, "nope", { part })
		srvReceive(player, good, false) -- reference message without its references
		assert(#log == 0, `{#log} hostile frames reached a listener`)
		srvReceiveRefs(player, good, {}) -- sent, but not visible to this peer
		srvReceiveRefs(player, good, { part })
		assert(#log == 2 and log[1][3] == nil and log[2][3] == part, "valid frames after hostile frames")

		-- Exact 4096 succeeds; one-over 4097 fails
		local exact4096 = table.create(4096) :: { Instance? }
		for i = 1, 4096 do
			exact4096[i] = if i % 2 == 0 then part else other
		end
		table.clear(log)
		client.Bag.send({ owner = nil, extra = nil, parts = exact4096 })
		pumpToServer()
		assert(#log == 1 and #log[1][2].parts == 4096, "exact 4096 references should succeed")

		local overOne = table.create(4097) :: { Instance? }
		for i = 1, 4097 do
			overOne[i] = if i % 2 == 0 then part else other
		end
		expectErr(function()
			client.Grab.send(1, folder)
		end, "wrong class on send")
		expectErr(function()
			client.Bag.send({ owner = nil, extra = nil, parts = overOne })
		end, "more than 4096 references")
		expectErr(function()
			Ion.encode(Ion.inst(), part)
		end, "standalone encode")
		expectErr(function()
			(Ion.net :: any)("BadU", { A = Ion.toServer(Ion.inst(), { unreliable = true }) }, nil, open(true))
		end, "unreliable references")
		expectErr(function()
			(Ion.net :: any)("BadR", { A = Ion.rpc(Ion.inst(), Ion.u8) }, nil, open(true))
		end, "RPC references")
		client.Plain.send(3)
		table.clear(log)
		pumpToServer()
		assert(#log == 1 and log[1][2] == 3, "ordinary channel after send errors")

		-- Past 255 references the index widens, and past 1024 the batch splits
		table.clear(log)
		for i = 1, 3000 do
			client.Grab.send(i, if i % 2 == 0 then part else other)
		end
		client.flush()
		assert(#clientFrames == 3, `expected 3 frames, got {#clientFrames}`)
		pumpToServer()
		assert(#log == 3000, "large reference batch count")
		for i, entry in log do
			assert(entry[2] == i and entry[3] == (if i % 2 == 0 then part else other), "large reference batch order")
		end
		server.destroy()
		client.destroy()
		part:Destroy()
		other:Destroy()
		folder:Destroy()
	end)

	register("Real RemoteEvent & UnreliableRemoteEvent transport lifecycle", function()
		local netName = "StudioUnitTest_" .. tostring(math.random(100000, 999999))
		local schema = {
			ReliableMsg = Ion.toClient(Ion.u32, Ion.color3),
			LossyPose = Ion.toClient(Ion.u16, Ion.cframeQ(Ion.vec3Q(1 / 16), Ion.rot32), { unreliable = true }),
			Ping = Ion.toServer(Ion.u8),
		}
		local net = Ion.net(netName, schema, { validate = true, stats = true })
		local folder = ReplicatedStorage:FindFirstChild("Ion_" .. netName)
		assert(folder ~= nil and folder:IsA("Folder"), "expected Ion transport folder in ReplicatedStorage")
		local sig = folder:GetAttribute("Schema")
		assert(type(sig) == "string" and string.sub(sig, 1, 8) == "ion/0.2|", `unexpected Schema attribute: {tostring(sig)}`)
		local rel = folder:FindFirstChild("Reliable")
		local unrel = folder:FindFirstChild("Unreliable")
		assert(rel ~= nil and rel:IsA("RemoteEvent"), "expected Reliable RemoteEvent")
		assert(unrel ~= nil and unrel:IsA("UnreliableRemoteEvent"), "expected UnreliableRemoteEvent")

		local players = Players:GetPlayers()
		if #players > 0 then
			local target = players[1]
			net.ReliableMsg.send(target, 42, Color3.fromRGB(10, 20, 30))
			net.LossyPose.send(target, 7, CFrame.new(1, 2, 3))
			net.ReliableMsg.broadcast(99, Color3.fromRGB(255, 255, 255))
			net.flush()
			local st = net.stats()
			assert(st.ReliableMsg.sent == 1 + #players and st.LossyPose.sent == 1, "transport stats mismatch")
		end

		net.destroy()
		assert(ReplicatedStorage:FindFirstChild("Ion_" .. netName) == nil, "destroy must remove transport folder")
	end)

	return string.format("Ion v0.2 Studio suite passed %d checks", count)
end

return run
