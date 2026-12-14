--!strict
-- Independent peers share only buffers. Delivery is synchronous and deterministic.
return function(test: (string, () -> ()) -> (), serializer: any, network: any)
	local function rejects(callback: () -> ())
		assert(not pcall(callback), "operation should fail")
	end
	local two = { "Kai", "Mae" }
	local function mock(isServer: boolean, batch: boolean?)
		local inbox: any = {}
		local output: { any } = {}
		local function open(_: string, signature: string, _: number, receive: any, tick: any)
			inbox.signature = signature
			inbox.receive = receive
			inbox.tick = tick
			inbox.online = {
				Kai = true,
				Mae = true,
			}
			return {
				server = isServer,
				isPlayer = function(player: any)
					return inbox.online[player]
				end,
				players = function()
					return two
				end,
				send = function(player: any, data: buffer, lossy: boolean)
					table.insert(output, {
						peer = player,
						data = data,
						lossy = lossy,
					})
				end,
				close = function()
					inbox.closed = true
				end,
				dispatch = function<Args...>(callback: (Args...) -> (), ...: Args...)
					callback(...)
				end,
			}
		end
		local schema = {
			Ready = network.event(10, serializer.bool, {
				direction = "clientToServer",
			}),
			Update = network.event(
				11,
				serializer.struct({
					ids = serializer.array(serializer.u16, 6),
				}),
				{
					direction = "serverToClient",
				}
			),
			Label = network.event(12, serializer.string(1000), {
				direction = "serverToClient",
				unreliable = true,
			}),
		}
		return network.create("Test", schema, {
			profile = true,
			batch = batch,
		}, open), inbox, output
	end
	test("Invalid startup options fail before opening the transport", function()
		local schema = {
			Ready = network.event(1, serializer.bool, {
				direction = "clientToServer",
			}),
		}
		local opened = false
		for _, key in { "batch", "profile", "inspect", "sync", "parallel", "compiled", "timeout" } do
			rejects(function()
				network.create("Invalid", schema, {
					[key] = "yes",
				}, function()
					opened = true
				end)
			end)
		end
		assert(not opened)
	end)

	test("ID frequencies prioritize short slots and respect pinned IDs", function()
		local events: any = {
			Pinned = network.event(1, serializer.bool, {
				direction = "serverToClient",
			}),
		}
		for i = 1, 300 do
			events["Name" .. i] = network.event(nil, serializer.bool, {
				direction = "serverToClient",
			})
		end
		local function build(weights: any)
			return network.create("Priority", events, {
				idWeights = weights,
			}, function()
				return {
					server = false,
				}
			end)
		end
		local weighted = build({
			Name99 = 1000,
			Name98 = 1000,
		})
		assert(weighted.Pinned.id == 1 and weighted.Name98.id == 2 and weighted.Name99.id == 3)
		assert(build(nil).Name99.id > 254)
		rejects(function()
			build({
				Unknown = 1,
			})
		end)
		rejects(function()
			build({
				Name1 = -1,
			})
		end)
		rejects(function()
			build({
				Name1 = math.huge,
			})
		end)
	end)
	test("broadcast queues detach safely on private sends and support overlapping groups", function()
		local peers = { "a", "b", "c", "d", "e" }
		local received: any = {}
		local sender = network.create("Broadcast", {
			Tick = network.event(1, serializer.u8, {
				direction = "serverToClient",
			}),
		}, {
			batch = true,
			adaptive = true,
		}, function()
			return {
				server = true,
				isPlayer = function()
					return true
				end,
				players = function()
					return peers
				end,
				send = function(player: any, packetData: buffer)
					received[player] = packetData
				end,
			}
		end)
		sender.Tick:FireAll(1)
		sender.Tick:FireExcept("e", 2)
		sender.Tick:FireClient("a", 3)
		sender.Tick:FireList({ "e", "d" }, 4)
		sender:Flush()
		assert(received.b == received.c and received.b ~= received.a)
		local expectedByPeer: { [string]: string } = {
			a = "123",
			b = "12",
			c = "12",
			d = "124",
			e = "14",
		}
		for key, expected in expectedByPeer do
			local data = received[key]
			assert(buffer.len(data) == 2 * #expected)
			for i = 1, #expected do
				assert(buffer.readu8(data, i * 2 - 1) == tonumber(expected:sub(i, i)))
			end
		end
		local escaped = received.a
		sender.Tick:FireAll(8)
		sender:Flush()
		assert(buffer.readu8(escaped, 5) == 3 and sender:Stats().Tick.sent == 17)
	end)
	test("client and server build the same deterministic protocol", function()
		local _, serverInbox = mock(true)
		local _, clientInbox = mock(false)
		assert(serverInbox.signature == clientInbox.signature)
	end)
	test("automatic ids follow names and skip pinned ids", function()
		local channel = network.event(nil, serializer.u8, {
			direction = "clientToServer",
		})
		local pinned = network.event(2, serializer.u8, {
			direction = "clientToServer",
		})
		local codes = {}
		local net = network.create("Auto", {
			Z = channel,
			Pinned = pinned,
			A = channel,
		}, {}, function()
			return {
				server = false,
				send = function(_: unknown, packetData: buffer)
					table.insert(codes, buffer.readu8(packetData, 0))
				end,
			}
		end)
		net.A:Fire(4)
		net.Pinned:Fire(5)
		net.Z:Fire(6)
		assert(codes[1] == 1 and codes[2] == 2 and codes[3] == 3)
	end)
	test("server receives sender and typed value", function()
		local server, inbox = mock(true)
		local client, _, out = mock(false)
		local calls = 0
		server.Ready:OnServer(function(player: string, data: boolean)
			assert(player == "Kai" and not data)
			calls += 1
		end)
		client.Ready:Fire(false)
		assert(#out == 1 and out[1].peer == nil)
		inbox.receive("Kai", out[1].data, false)
		assert(calls == 1 and server:Stats().Ready.receivedBytes == 1)
	end)
	test("send snapshots the value immediately", function()
		local server, _, out = mock(true, true)
		local client, inbox = mock(false)
		local got = 0
		client.Update:OnClient(function(data: any)
			got = data.ids[1]
		end)
		local ids = { 75, 90 }
		server.Update:FireClient("Kai", {
			ids = ids,
		})
		ids[1] = 2
		server:Flush()
		inbox.receive(nil, out[1].data, false)
		assert(got == 75)
	end)
	test("duplicate IDs and reserved names fail before opening", function()
		local channel = network.event(3, serializer.u8, {
			direction = "clientToServer",
		})
		local opened = false
		local function open()
			opened = true
		end
		rejects(function()
			network.create("Dup", {
				A = channel,
				B = channel,
			}, {}, open)
		end)
		rejects(function()
			network.create("Reserved", {
				Flush = channel,
			}, {}, open)
		end)
		assert(not opened)
	end)
	test("wrong direction and side fail before enqueue", function()
		local server, _, out = mock(true)
		local client = mock(false)
		rejects(function()
			server.Ready:FireClient("Kai", true)
		end)
		rejects(function()
			client.Ready:FireClient("Kai", true)
		end)
		rejects(function()
			client.Update:Fire({
				ids = {},
			})
		end)
		rejects(function()
			server.Update:Connect(function() end)
		end)
		assert(#out == 0)
	end)
	test("lists are validated before sending and count unique deliveries", function()
		local server, _, out = mock(true)
		rejects(function()
			server.Update:FireList({ "Kai", "Kai" }, {
				ids = { 1 },
			})
		end)
		rejects(function()
			server.Update:FireList({ "Kai", "Zed" }, {
				ids = { 1 },
			})
		end)
		assert(#out == 0)
		server.Update:FireList(two, {
			ids = { 1 },
		})
		server.Update:FireExcept("Mae", {
			ids = { 1 },
		})
		assert(#out == 3 and out[3].peer == "Kai" and server:Stats().Update.sent == 3)
	end)
	test("recipient scratch isolates nested validation and rejects malformed lists", function()
		local server, inbox, out = mock(true)
		local value = {
			ids = { 1 },
		}
		local function send(players: any)
			server.Update:FireList(players, value)
		end
		send(two)
		rejects(function()
			send({
				[1] = "Kai",
				[3] = "Mae",
			})
		end)
		rejects(function()
			send({
				[1] = "Kai",
				[1.5] = "Mae",
			})
		end)
		rejects(function()
			send({
				[1] = "Kai",
				extra = "Mae",
			})
		end)
		-- A nested list overlaps both the outer prefix and its next player.
		inbox.online = setmetatable({
			Kai = true,
		}, {
			__index = function(target: any, key: any)
				rawset(target, key, true)
				send(two)
				return true
			end,
		})
		send(two)
		assert(#out == 6)
		rejects(function()
			send({ "Kai", "Mae", "Kai" })
		end)
		send(two)
		assert(#out == 8 and server:Stats().Update.sent == 8)
	end)
	test("broadcast is encoded once, counts two deliveries and isolates stats", function()
		local server, _, out = mock(true)
		server.Update:FireAll({
			ids = { 4, 5 },
		})
		local stats = server:Stats().Update
		assert(#out == 1 and out[1].peer == nil and stats.sent == 2 and stats.sentBytes == 12)
		assert(stats.fields["Update.ids[]"] == 8 and stats.fields["Update.ids.length"] == 4)
		stats.fields["Update.ids[]"] = 0
		assert(server:Stats().Update.fields["Update.ids[]"] == 8)
		server:ResetStats()
		assert(server:Stats().Update.sent == 0)
	end)
	test("two reliable messages keep order and split from unreliable", function()
		local server, sx, out = mock(true, true)
		local client, inbox = mock(false)
		local seen = {}
		client.Update:Connect(function(payload: any)
			table.insert(seen, payload.ids[1])
		end)
		server.Update:FireClient("Kai", {
			ids = { 2 },
		})
		server.Label:FireClient("Kai", "fast")
		server.Update:FireClient("Kai", {
			ids = { 3 },
		})
		assert(#out == 0)
		sx.tick()
		assert(#out == 2 and not out[1].lossy and out[2].lossy)
		inbox.receive(nil, out[1].data, false)
		assert(#seen == 2 and seen[1] == 2 and seen[2] == 3)
	end)
	test("unreliable size boundary and batch split", function()
		local server, _, out = mock(true, true)
		server.Label:FireClient("Kai", string.rep("a", 957))
		rejects(function()
			server.Label:FireClient("Kai", string.rep("a", 958))
		end)
		server.Label:FireClient("Kai", string.rep("a", 600))
		server.Label:FireClient("Kai", string.rep("b", 600))
		server:Flush()
		assert(#out == 3 and buffer.len(out[1].data) == 960 and server:Stats().Label.sent == 3)
	end)
	test("extended IDs stay unambiguous in a mixed stream", function()
		local schema: any = {}
		for _, i in { 1, 254, 255, 256, 65535 } do
			schema["E" .. i] = network.event(i, serializer.u16, {
				direction = "serverToClient",
			})
		end
		local packet: buffer? = nil
		local net = network.create("Wide", schema, {
			batch = true,
		}, function()
			return {
				server = true,
				isPlayer = function()
					return true
				end,
				send = function(_: unknown, packetData: buffer)
					packet = packetData
				end,
			}
		end)
		local receive: any
		local client = network.create("Wide", schema, {}, function(_: unknown, _: unknown, _: unknown, callback: any)
			receive = callback
			return {
				server = false,
				dispatch = function(callback: any, value: any)
					callback(value)
				end,
			}
		end)
		local count = 0
		for _, i in { 1, 254, 255, 256, 65535 } do
			client["E" .. i]:OnClient(function(value: number)
				assert(value == i)
				count += 1
			end)
			net["E" .. i]:FireClient("Kai", i)
		end
		net:Flush()
		assert(packet and buffer.len(packet) == 21)
		receive(nil, packet, false)
		assert(count == 5)
	end)
	test("uniform flush uses a single transport call until a private write", function()
		local server, _, output = mock(true, true)
		server._state.io.broadcastAtFlush = true
		server.Label:FireAll("hello")
		server.Label:FireAll("world")
		server:Flush()
		assert(#output == 1 and output[1].peer == nil and output[1].lossy)
		assert(buffer.len(output[1].data) == 16)
		server.Label:FireAll("all")
		server.Label:FireClient("Mae", "private")
		server:Flush()
		assert(#output == 3)
		local lengths: { [string]: number } = {}
		for index = 2, 3 do
			lengths[output[index].peer] = buffer.len(output[index].data)
		end
		assert(lengths.Kai == 6 and lengths.Mae == 16)
		assert(server:Stats().Label.sent == 7)
	end)

	test("bad worker pools are rejected before opening remotes", function()
		local opened = false
		local schema = {
			Ready = network.event(1, serializer.bool, {
				direction = "clientToServer",
			}),
			Get = network.query(2, serializer.bool, serializer.bool),
		}
		for _, pool in
			{ {
				Missing = {},
			}, {
				Ready = {},
			}, {
				Ready = { false },
			}, {
				Get = { false },
			} }
		do
			rejects(function()
				network.create("WorkerTest", schema, {
					parallel = pool,
				}, function()
					opened = true
				end)
			end)
		end
		assert(not opened)
	end)
	test("retiring a queued player skips delivery", function()
		local server, inbox, out = mock(true, true)
		server.Update:FireAll({
			ids = {},
		})
		inbox.online.Kai = nil
		server:Flush()
		assert(#out == 1 and out[1].peer == "Mae")
	end)
	test("listener cleanup and destroy are idempotent", function()
		local server, serverInbox, out = mock(true)
		local client, inbox = mock(false)
		local calls = 0
		local connection = client.Label:OnClient(function()
			calls += 1
		end)
		server.Label:FireClient("Kai", "hi")
		inbox.receive(nil, out[1].data, true)
		connection:Disconnect()
		connection:Disconnect()
		inbox.receive(nil, out[1].data, true)
		assert(calls == 1)
		server:Destroy()
		server:Destroy()
		rejects(function()
			server.Label:FireAll("hi")
		end)
		assert(serverInbox.closed == true)
	end)
	test("inspection is lazy, optional and independent of user counters", function()
		local event = network.event(
			1,
			serializer.struct({
				ids = serializer.array(serializer.u16, 10),
				tag = serializer.u32,
			}),
			{
				direction = "serverToClient",
			}
		)
		local function create(enabled: boolean)
			local reader: any
			local net = network.create("Inspector", {
				Move = event,
			}, {
				inspect = enabled,
			}, function()
				return {
					server = true,
					players = function()
						return two
					end,
					send = function() end,
					inspect = function(callback: any)
						reader = callback
					end,
				}
			end)
			return net, reader
		end
		local _, disabled = create(false)
		assert(disabled == nil)
		local sender, inspect = create(true)
		sender.Move:FireAll({
			ids = { 1, 2, 3 },
			tag = 5,
		})
		sender.Move:FireAll({
			ids = {},
			tag = 6,
		})
		local revision, stats = inspect(true)
		assert(stats.Move.fields["Move.ids[]"] == 12 and stats.Move.fields["Move.ids.length"] == 8)
		assert(stats.Move.fields["Move.tag"] == 16 and stats.Move.sentBytes == 36)
		assert(next(sender:Stats().Move.fields) == nil)
		local _, noFields = inspect(false)
		assert(next(noFields.Move.fields) == nil)
		sender:ResetStats()
		local updated, totals = inspect(true)
		assert(updated ~= revision and totals.Move.sentBytes == 0 and next(totals.Move.fields) == nil)
	end)
	test("projected short arrays account for one count byte per frame", function()
		local codec = serializer.struct({
			rows = serializer.shortArray(serializer.pick({
				id = serializer.u16,
			}), 2),
		})
		local sender = network.create("Short", {
			Data = network.event(1, codec, {
				direction = "clientToServer",
			}),
		}, {
			profile = true,
		}, function()
			return {
				server = false,
				send = function() end,
			}
		end)
		sender.Data:Fire({
			rows = { {
				id = 7,
				ignored = true,
			}, {
				id = 9,
			} },
		})
		sender.Data:Fire({
			rows = {},
		})
		rejects(function()
			sender.Data:Fire({
				rows = { {
					id = 65536,
				} },
			})
		end)
		local stats = sender:Stats().Data
		assert(stats.fields["Data.rows.length"] == 2 and stats.fields["Data.rows[].id"] == 4 and stats.sentBytes == 6)
	end)
	test("multiple variable fields keep exact visitor totals", function()
		local codec = serializer.struct({
			a = serializer.string(32),
			b = serializer.array(serializer.u16, 10),
		})
		local sender = network.create("Mixed", {
			Data = network.event(1, codec, {
				direction = "clientToServer",
			}),
		}, {
			profile = true,
		}, function()
			return {
				server = false,
				send = function() end,
			}
		end)
		sender.Data:Fire({
			a = "hello",
			b = { 1, 2, 3 },
		})
		local stats = sender:Stats().Data
		assert(stats.fields["Data.a"] == 5 and stats.fields["Data.b[]"] == 6 and stats.sentBytes == 15)
	end)
	test("field names sharing a path still account for every byte", function()
		local codec = serializer.struct({
			["a.b"] = serializer.u8,
			a = serializer.struct({
				b = serializer.u16,
			}),
		})
		local sender = network.create("Names", {
			Data = network.event(1, codec, {
				direction = "clientToServer",
			}),
		}, {
			profile = true,
		}, function()
			return {
				server = false,
				send = function() end,
			}
		end)
		sender.Data:Fire({
			["a.b"] = 8,
			a = {
				b = 16,
			},
		})
		assert(sender:Stats().Data.fields["Data.a.b"] == 3)
	end)
	test("scratch reuse never changes previously delivered buffers", function()
		local sender, _, out = mock(true, true)
		local first = ""
		for i = 1, 5 do
			sender.Label:FireClient("Kai", string.rep(tostring(i), 100 + i * 70))
			sender:Flush()
			if i == 1 then
				first = buffer.tostring(out[1].data)
			end
		end
		assert(#out == 5 and buffer.tostring(out[1].data) == first)
	end)
	test("subscriptions may change while a listener list is running", function()
		local sender, _, out = mock(true)
		local receiver, inbox = mock(false)
		local order = {}
		local second: any
		local changed = false
		receiver.Label:OnClient(function()
			table.insert(order, "first")
			if not changed then
				changed = true
				second:Disconnect()
				receiver.Label:OnClient(function()
					table.insert(order, "new")
				end)
			end
		end)
		second = receiver.Label:OnClient(function()
			table.insert(order, "old")
		end)
		sender.Label:FireClient("Kai", "ok")
		inbox.receive(nil, out[1].data, true)
		inbox.receive(nil, out[1].data, true)
		assert(table.concat(order, ",") == "first,first,new")
	end)
	test("nested delivery sees additions but the outer pass keeps its original length", function()
		local sender, _, out = mock(true)
		local receiver, inbox = mock(false)
		sender.Label:FireClient("Kai", "ok")
		local order = {}
		local nested = false
		receiver.Label:OnClient(function()
			table.insert(order, "a")
			if nested then
				return
			end
			nested = true
			receiver.Label:OnClient(function()
				table.insert(order, "c")
			end)
			inbox.receive(nil, out[1].data, true)
		end)
		receiver.Label:OnClient(function()
			table.insert(order, "b")
		end)
		inbox.receive(nil, out[1].data, true)
		assert(table.concat(order) == "aabcb")
	end)
	test("batch observers can remove themselves and the next observer during delivery", function()
		local sender, _, out = mock(false)
		local receiver, inbox = mock(true)
		type Subscription = {
			Disconnect: (Subscription) -> (),
		}
		local first: Subscription, second: Subscription
		local calls = 0
		first = receiver.Ready:OnServerBatch(function(peer: any, values: any)
			assert(peer == "Kai" and values[1] == true)
			calls += 1
			first:Disconnect()
			second:Disconnect()
		end)
		second = receiver.Ready:OnServerBatch(function()
			error("disconnected observer ran")
		end)
		sender.Ready:Fire(true)
		inbox.receive("Kai", out[1].data, false)
		assert(calls == 1 and receiver.Ready.observers == nil)
		receiver.Ready:OnServerBatch(function()
			calls += 1
		end)
		first:Disconnect()
		inbox.receive("Kai", out[1].data, false)
		assert(calls == 2)
	end)
	test("destroy during dispatch skips remaining listeners", function()
		local sender, _, out = mock(true)
		local receiver, inbox = mock(false)
		receiver.Label:OnClient(function()
			receiver:Destroy()
		end)
		receiver.Label:OnClient(function()
			error("listener ran after destroy")
		end)
		sender.Label:FireClient("Kai", "ok")
		inbox.receive(nil, out[1].data, true)
		assert(inbox.closed)
	end)
	test("a rejected send leaves both neighboring messages intact", function()
		local server, _, output = mock(true, true)
		local client, inbox = mock(false)
		local ids: { number } = {}
		client.Update:OnClient(function(update: {
			ids: { number },
		})
			table.insert(ids, update.ids[1])
		end)
		server.Update:FireClient("Kai", {
			ids = { 17 },
		})
		rejects(function()
			server.Update:FireClient("Kai", {
				ids = { 42, 65536 },
			})
		end)
		server.Update:FireClient("Kai", {
			ids = { 29 },
		})
		server:Flush()
		server:Flush()
		assert(#output == 1 and server:Stats().Update.sent == 2)
		inbox.receive(nil, output[1].data, false)
		assert(#ids == 2 and ids[1] == 17 and ids[2] == 29)
	end)

	test("destroy discards pending delivery even when the frame callback is retained", function()
		local server, inbox, output = mock(true, true)
		server.Update:FireClient("Kai", {
			ids = { 1 },
		})
		server:Destroy()
		inbox.tick()
		assert(inbox.closed and #output == 0)
	end)

	test("a bad batch delivers no partial messages", function()
		local server, _, out = mock(true, true)
		local client, inbox = mock(false)
		local count = 0
		client.Update:Connect(function()
			count += 1
		end)
		server.Update:FireClient("Kai", {
			ids = { 1, 2 },
		})
		server.Update:FireClient("Kai", {
			ids = { 3, 4 },
		})
		server:Flush()
		local packetData = out[1].data
		local clipped = buffer.create(buffer.len(packetData) - 1)
		buffer.copy(clipped, 0, packetData, 0, buffer.len(clipped))
		inbox.receive(nil, clipped, false)
		inbox.receive(nil, packetData, true)
		assert(count == 0 and client:Stats().Update.received == 0)
	end)
end
