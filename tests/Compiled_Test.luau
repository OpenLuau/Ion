--!strict
-- Compiled and ordinary peers must be able to communicate in either direction.
return function(test: (string, () -> ()) -> (), serializer: any, Vec: any, schema: any, compiled: any, Network: any)
	local function codecOf(codec: any): any
		local bind: ((any) -> any)? = compiled[codec.signature]
		assert(type(bind) == "function", "regenerate the fixture for " .. codec.signature)
		return bind(codec)
	end
	test("compiled and ordinary decoders agree on every truncated fixed record", function()
		local plain = schema.Tiny
		local optimized = codecOf(plain)
		local bytes = buffer.tostring(serializer.encode(plain, {
			seq = 4294967295,
			flag = false,
		}))
		assert(bytes == "\0\255\255\255\255", "field order or integer width changed")
		for _, codec in { plain, optimized } do
			for length = 0, #bytes - 1 do
				assert(not pcall(serializer.decode, codec, buffer.fromstring(string.sub(bytes, 1, length))))
			end
			assert(not pcall(serializer.decode, codec, buffer.fromstring("\2" .. string.sub(bytes, 2))))
			local result = serializer.decode(codec, buffer.fromstring(bytes))
			assert(result.seq == 4294967295 and result.flag == false)
		end
	end)

	for _, name in { "Full", "Compact" } do
		test("identical bytes for " .. name .. " records and array boundaries", function()
			local slow = schema[name]
			local fast = codecOf(slow)
			for count = 0, 40 do
				local rows = {}
				for i = 1, count do
					rows[i] = {
						id = i,
						position = Vec.new(i * 0.125, -i * 0.875, math.sin(i + count)),
					}
				end
				local value = {
					seq = count,
					mobs = rows,
				}
				local x, y = serializer.encode(slow, value), serializer.encode(fast, value)
				assert(buffer.tostring(x) == buffer.tostring(y))
				local slowResult, fastResult = serializer.decode(slow, y), serializer.decode(fast, x)
				assert(slowResult.seq == count and fastResult.seq == count and #fastResult.mobs == count and #slowResult.mobs == count)
				for i = 1, count do
					assert(slowResult.mobs[i].position == fastResult.mobs[i].position and fastResult.mobs[i].id == i)
				end
			end
		end)
	end
	test("generated bounds and shape checks stay active", function()
		local fast = codecOf(schema.Compact)
		local function rejects(value: any)
			assert(not pcall(serializer.encode, fast, value))
		end
		rejects({
			seq = -1,
			mobs = {},
		})
		rejects({
			seq = 1,
			mobs = { {
				id = 0,
				position = Vec.new(10000, 0, 0),
			} },
		})
		rejects({
			seq = 1,
			mobs = { {
				id = 3,
				position = Vec.new(),
				extra = true,
			} },
		})
		local sample = {
			id = 1,
			position = Vec.new(),
		}
		rejects({
			seq = 1,
			mobs = table.create(41, sample),
		})
		rejects({
			seq = 1,
			mobs = { {
				position = Vec.new(),
			} },
		})
		assert(not pcall(serializer.decode, fast, buffer.create(5)))
	end)
	test("generated row loops reject sparse tails and preserve finite overflow fallback", function()
		local fast = codecOf(schema.Full)
		local row = {
			id = 1,
			position = Vec.new(1e25, 0, 0),
		}
		local frame = {
			seq = 1,
			mobs = { row },
		}
		local data = serializer.encode(fast, frame)
		assert(serializer.decode(fast, data).mobs[1].position.X == row.position.X)
		for _, bad in { math.huge, 0 / 0 } do
			buffer.writef32(data, 4, bad)
			assert(not pcall(serializer.decode, fast, data))
		end
		for _, count in { 0, 1, 3, 17, 39 } do
			local rows: any = table.create(count, row)
			rows[count + 2] = row
			assert(not pcall(serializer.encode, fast, {
				seq = 1,
				mobs = rows,
			}))
			rows[count + 2] = nil
			rows.extra = row
			assert(not pcall(serializer.encode, fast, {
				seq = 1,
				mobs = rows,
			}))
		end
	end)
	test("vector sums preserve finite overflow and reject late invalid components", function()
		local fast = codecOf(schema.Full)
		local indexed = codecOf(schema.Indexed)
		local positions = table.create(40, Vec.new(2e38, 0, 0))
		local raw = serializer.encode(indexed, {
			seq = 1,
			positions = positions,
		})
		assert(serializer.decode(indexed, raw).positions[40].X == positions[40].X)
		buffer.writef32(raw, 12 * 39 + 8, math.huge)
		assert(not pcall(serializer.decode, indexed, raw))
		local row = {
			id = 1,
			position = Vec.new(2e38, 0, 0),
		}
		local frame = {
			seq = 1,
			mobs = { row, row, {
				id = 2,
				position = Vec.new(-2e38, 0, 0),
			} },
		}
		local data = serializer.encode(fast, frame)
		assert(buffer.tostring(data) == buffer.tostring(serializer.encode(schema.Full, frame)))
		assert(serializer.decode(fast, data).mobs[3].position.X == frame.mobs[3].position.X)
		for _, bad in { 0 / 0, math.huge, -math.huge } do
			frame.mobs[3].position = Vec.new(0, 0, bad)
			assert(not pcall(serializer.encode, fast, frame))
			buffer.writef32(data, buffer.len(data) - 8, bad)
			assert(not pcall(serializer.decode, fast, data))
		end
	end)
	test("generated field counts match encoded size", function()
		local fast = codecOf(schema.Full)
		local total = 0
		local byteCount = fast.measure(
			{
				seq = 1,
				mobs = { {
					id = 2,
					position = Vec.new(),
				} },
			},
			"Full",
			function(_: string, cost: number)
				total += cost
			end
		)
		assert(total == byteCount and byteCount == 20)
	end)
	test("compiled boolean preserves false", function()
		local codec = codecOf(schema.Ready)
		assert(serializer.decode(codec, serializer.encode(codec, {
			compact = false,
		})).compact == false)
	end)

	-- Only the transport is mocked. Each peer independently binds its own codecs.
	local outbound = {
		direction = "serverToClient",
	}
	local lossy = {
		direction = "serverToClient",
		unreliable = true,
	}
	local tiny = serializer.struct({
		seq = serializer.u32,
		flag = serializer.bool,
	})
	local events = {
		Full = Network.event(1, schema.Full, lossy),
		Compact = Network.event(2, schema.Compact, lossy),
		Tiny = Network.event(3, tiny, outbound),
		Ready = Network.event(4, schema.Ready, {
			direction = "clientToServer",
		}),
		Label = Network.event(255, serializer.string(32), outbound), -- ordinary codec and extended ID
	}
	local function peer(server: boolean, opts: any)
		local out: { buffer } = {}
		local receive: any
		local net = Network.create("Generated", events, opts, function(_: string, _: string, _: number, callback: any)
			receive = callback
			return {
				server = server,
				isPlayer = function(player: any)
					return player == "Kai"
				end,
				send = function(_: unknown, data: buffer)
					table.insert(out, data)
				end,
				dispatch = function<Args...>(callback: (Args...) -> (), ...: Args...)
					callback(...)
				end,
				close = function() end,
			}
		end)
		return net, out, receive
	end
	test("interleaved short IDs validate every header and preserve batch boundaries", function()
		local receive: any
		local receiver = Network.create("Interleaved", {
			A = Network.event(1, tiny, outbound),
			B = Network.event(2, tiny, outbound),
			U = Network.event(3, tiny, lossy),
			Up = Network.event(4, tiny, {
				direction = "clientToServer",
			}),
		}, {
			compiled = compiled,
			sync = true,
		}, function(_: string, _: string, _: number, callback: any)
			receive = callback
			return {
				server = false,
			}
		end)
		local trace = {}
		for _, name in { "A", "B" } do
			receiver[name]:OnClient(function(value: any)
				table.insert(trace, name .. value.seq)
			end)
			receiver[name]:OnClientBatch(function(rows: any)
				table.insert(trace, "#" .. #rows)
			end)
		end
		local packet = buffer.create(60)
		for i, id in { 1, 1, 2, 1, 1, 1, 2, 2, 1, 2 } do
			buffer.writeu8(packet, (i - 1) * 6, id)
			buffer.writeu32(packet, (i - 1) * 6 + 2, i)
		end
		for _, id in { 0, 3, 4, 255 } do
			buffer.writeu8(packet, 54, id)
			receive(nil, packet, false)
		end
		buffer.writeu8(packet, 54, 2)
		buffer.writeu8(packet, 55, 2)
		receive(nil, packet, false)
		assert(#trace == 0 and receiver:Stats().A.received == 0)
		buffer.writeu8(packet, 55, 1)
		receive(nil, packet, false)
		assert(table.concat(trace, ",") == "A1,A2,#2,B3,#1,A4,A5,A6,#3,B7,B8,#2,A9,#1,B10,#1")
		assert(receiver:Stats().A.receivedBytes == 30 and receiver:Stats().B.received == 4)
	end)
	test("array fast path rejects malformed frames and falls back for batches", function()
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local seen = {}
		receiver.Full:OnClient(function(value: any)
			table.insert(seen, value.seq)
		end)
		local firstPacket = string.char(1) .. buffer.tostring(serializer.encode(schema.Full, {
			seq = 1,
			mobs = {},
		}))
		local packet = string.char(1) .. buffer.tostring(serializer.encode(schema.Full, {
			seq = 2,
			mobs = { {
				id = 1,
				position = Vec.new(),
			} },
		}))
		for _, data in { firstPacket:sub(1, 1), firstPacket:sub(1, 2), packet:sub(1, -2), firstPacket .. packet:sub(1, -2), packet .. string.char(0) } do
			receive(nil, buffer.fromstring(data), true)
		end
		receive(nil, buffer.fromstring(packet), false)
		assert(#seen == 0)
		receive(nil, buffer.fromstring(packet), true)
		receive(nil, buffer.fromstring(firstPacket .. packet), true)
		assert(table.concat(seen, ",") == "2,1,2")
	end)
	test("predicted rows reject an invalid final flag before delivery", function()
		local opts = {
			compiled = compiled,
			fusion = "predict",
			trustedSend = true,
		}
		local sender, out = peer(true, opts)
		local receiver, _, receive = peer(false, {
			compiled = compiled,
			fusion = "predict",
		})
		local seen = {}
		receiver.Tiny:OnClient(function(value: any)
			table.insert(seen, value.seq)
		end)
		local values = {}
		for i = 1, 20 do
			values[i] = {
				seq = 100 + i,
				flag = i % 2 == 0,
			}
		end
		sender.Tiny:FireClientMany("Kai", values)
		assert(#out == 1 and buffer.len(out[1]) == 28)
		buffer.writeu8(out[1], 27, 2)
		receive(nil, out[1], false)
		assert(#seen == 0 and receiver:Stats().Tiny.received == 0)
		buffer.writeu8(out[1], 27, 1)
		receive(nil, out[1], false)
		assert(#seen == 20 and seen[1] == 101 and seen[20] == 120)
	end)
	test("mixed field listeners handle changes and late flags atomically", function()
		local receive: any
		local receiver = Network.create("MixedFields", {
			A = Network.event(1, tiny, outbound),
			B = Network.event(2, tiny, outbound),
		}, {
			compiled = compiled,
			sync = true,
		}, function(_: string, _: string, _: number, receiveCallback: any)
			receive = receiveCallback
			return {
				server = false,
			}
		end)
		local seen, batches = {}, {}
		local subscription: any
		subscription = receiver.A:OnClientFields(function(flag: boolean, seq: number)
			table.insert(seen, seq)
			if seq == 1 then
				subscription:Disconnect()
				receiver.A:OnClient(function(value: any)
					table.insert(seen, value.seq)
				end)
				receiver.A:OnClientBatch(function(rows: any)
					table.insert(batches, #rows)
				end)
			end
		end)
		receiver.B:OnClientFields(function(_: boolean, seq: number)
			table.insert(seen, -seq)
		end)
		local packet = buffer.create(60)
		for i = 1, 10 do
			buffer.writeu8(packet, (i - 1) * 6, if i % 3 == 0 then 2 else 1)
			buffer.writeu32(packet, (i - 1) * 6 + 2, i)
		end
		buffer.writeu8(packet, 55, 2)
		receive(nil, packet, false)
		assert(#seen == 0)
		buffer.writeu8(packet, 55, 1)
		receive(nil, packet, false)
		assert(table.concat(seen, ",") == "1,2,-3,4,5,-6,7,8,-9,10")
		assert(table.concat(batches, ",") == "2,2,2,1")
	end)
	test("sync delivery resumes after errors, resets, and subscription changes", function()
		local receiver, _, receive = peer(false, {
			compiled = compiled,
			sync = true,
		})
		local seen = {}
		local subscription: any
		subscription = receiver.Tiny:OnClient(function(value: any)
			table.insert(seen, value.seq)
			if value.seq == 2 then
				error("expected run failure")
			end
			if value.seq == 6 then
				receiver:ResetStats()
				subscription:Disconnect()
				receiver.Tiny:OnClient(function(row: any)
					table.insert(seen, -row.seq)
				end)
			end
		end)
		local packet = buffer.create(120)
		for i = 1, 20 do
			buffer.writeu8(packet, (i - 1) * 6, 3)
			buffer.writeu32(packet, (i - 1) * 6 + 2, i)
		end
		receive(nil, packet, false)
		assert(#seen == 20 and seen[2] == 2 and seen[3] == 3 and seen[7] == -7 and seen[20] == -20)
		assert(receiver:Stats().Tiny.received == 14)
	end)
	test("prediction recovers immediately after repeated misses", function()
		local sender, out = peer(true, {
			compiled = compiled,
			fusion = "predict",
			trustedSend = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
			fusion = "predict",
		})
		local seen = {}
		receiver.Tiny:OnClient(function(value: any)
			table.insert(seen, value.seq)
		end)
		local list = {}
		for i = 1, 20 do
			list[i] = {
				seq = i,
				flag = false,
			}
		end
		for j = 1, 5 do
			list[20].seq = if j == 5 then 20 else 25
			sender.Tiny:FireClientMany("Kai", list)
			assert(buffer.len(out[j]) == (if j == 5 then 28 else 104))
			receive(nil, out[j], false)
		end
		assert(#seen == 100 and seen[80] == 25 and seen[100] == 20)
	end)
	test("mixed positional dispatch resumes exactly once after nested failure", function()
		local receive: any
		local receiver = Network.create("MixedResume", {
			A = Network.event(1, tiny, outbound),
			B = Network.event(2, tiny, outbound),
		}, {
			compiled = compiled,
			sync = true,
		}, function(_: string, _: string, _: number, receiveCallback: any)
			receive = receiveCallback
			return {
				server = false,
			}
		end)
		local function frame(base: number)
			local data = buffer.create(120)
			for i = 1, 20 do
				buffer.writeu8(data, 6 * i - 6, if i % 2 == 1 then 1 else 2)
				buffer.writeu32(data, 6 * i - 4, base + i)
			end
			return data
		end
		local seen = {}
		local handle: any
		handle = receiver.A:OnClientFields(function(_: boolean, id: number)
			table.insert(seen, id)
			if id == 3 then
				receive(nil, frame(100), false)
				error("expected failure after nested receive")
			end
			if id == 9 then
				handle:Disconnect()
				receiver.A:OnClient(function(value: any)
					table.insert(seen, -value.seq)
				end)
			end
		end)
		receiver.B:OnClientFields(function(_: boolean, id: number)
			table.insert(seen, id)
		end)
		local data = frame(0)
		buffer.writeu8(data, 115, 2)
		receive(nil, data, false)
		assert(#seen == 0)
		receive(nil, frame(0), false)
		assert(#seen == 40 and receiver:Stats().A.received == 20 and receiver:Stats().B.received == 20)
		for i = 1, 20 do
			assert(seen[3 + i] == 100 + i)
			assert(seen[if i <= 3 then i else i + 20] == (if i > 9 and i % 2 == 1 then -i else i))
		end
	end)
	test("predicted positions keep exact unsigned boundaries", function()
		local receiver, _, receive = peer(false, {
			compiled = compiled,
			sync = true,
			fusion = "predict",
		})
		local seen = {}
		receiver.Tiny:OnClientFields(function(flag: boolean, id: number)
			table.insert(seen, if flag then id else -1)
		end)
		for _, first in { 0, 4294967276, 4294967277 } do
			local data = buffer.create(28)
			buffer.writeu8(data, 1, 3)
			buffer.writeu16(data, 2, 32768 + 20)
			buffer.writeu32(data, 4, first)
			buffer.fill(data, 8, 1)
			receive(nil, data, false)
		end
		assert(#seen == 40 and seen[1] == 0 and seen[20] == 19 and seen[40] == 4294967295)
	end)
	test("positional counters survive nested delivery, reset and disconnect", function()
		local values = {}
		for i = 1, 24 do
			values[i] = {
				seq = i,
				flag = i % 2 == 0,
			}
		end
		for _, mode in { "dense", "predict" } do
			local sender, out = peer(true, {
				compiled = compiled,
				fusion = mode,
				trustedSend = true,
			})
			local receiver, _, receive = peer(false, {
				compiled = compiled,
				fusion = mode,
				sync = true,
			})
			sender.Tiny:FireClientMany("Kai", values)
			local seen = {}
			local subscription = receiver.Tiny:OnClientFields(function(_: boolean, id: number)
				table.insert(seen, receiver:Stats().Tiny.received)
				if #seen == 2 then
					receive(nil, out[1], false)
				end
				if id == 12 and #seen == 14 then
					receiver:ResetStats()
				end
			end)
			receive(nil, out[1], false)
			subscription:Disconnect()
			assert(#seen == 48 and seen[14] == 14 and seen[15] == 1 and seen[48] == 34)
			assert(receiver:Stats().Tiny.receivedBytes == 170)
			receiver.Tiny:OnClientFields(function() end)
			receive(nil, out[1], false)
			assert(receiver:Stats().Tiny.received == 58)
		end
	end)
	test("fused frames validate silently and resume after listener replacement", function()
		local values = {}
		for i = 1, 21 do
			values[i] = {
				seq = 100 + i,
				flag = i % 2 == 0,
			}
		end
		for _, mode in { "dense", "predict" } do
			local sender, out = peer(true, {
				compiled = compiled,
				fusion = mode,
				trustedSend = true,
			})
			local receiver, _, receive = peer(false, {
				compiled = compiled,
				fusion = mode,
				sync = true,
			})
			sender.Tiny:FireClientMany("Kai", values)
			local packet = out[1]
			local bad = buffer.fromstring(buffer.tostring(packet))
			buffer.writeu8(bad, if mode == "predict" then 28 else 104, 2)
			receive(nil, bad, false)
			assert(receiver:Stats().Tiny.received == 0)
			receive(nil, packet, false)
			assert(receiver:Stats().Tiny.receivedBytes == 105)
			local seen = {}
			local subscription: any
			subscription = receiver.Tiny:OnClientFields(function(flag: boolean, seq: number)
				table.insert(seen, seq)
				if seq == 103 then
					subscription:Disconnect()
					receiver.Tiny:OnClient(function(row: any)
						table.insert(seen, -row.seq)
					end)
				end
			end)
			receive(nil, bad, false)
			assert(#seen == 0)
			receive(nil, packet, false)
			assert(#seen == 21 and seen[3] == 103 and seen[4] == -104 and seen[21] == -121)
			assert(receiver:Stats().Tiny.received == 42)
		end
	end)
	test("positional runs resume once after a throwing callback", function()
		local values = {}
		for i = 1, 24 do
			values[i] = {
				seq = i,
				flag = i % 2 == 0,
			}
		end
		for _, mode in { "dense", "predict" } do
			local sender, out = peer(true, {
				compiled = compiled,
				fusion = mode,
				trustedSend = true,
			})
			local receiver, _, receive = peer(false, {
				compiled = compiled,
				fusion = mode,
				sync = true,
			})
			local seen = {}
			receiver.Tiny:OnClientFields(function(flag: boolean, seq: number)
				table.insert(seen, seq)
				if seq == 6 then
					error("expected positional failure")
				end
				if seq == 11 then
					receiver:ResetStats()
				end
			end)
			sender.Tiny:FireClientMany("Kai", values)
			receive(nil, out[1], false)
			assert(#seen == 24 and receiver:Stats().Tiny.received == 13)
			for i = 1, 24 do
				assert(seen[i] == i)
			end
		end
	end)
	test("mixed streaming retains row identity and resumes after callback failure", function()
		local receive: any
		local receiver = Network.create("StreamMixed", {
			A = Network.event(1, tiny, outbound),
			B = Network.event(2, tiny, outbound),
		}, {
			compiled = compiled,
			sync = true,
		}, function(_: string, _: string, _: number, receiveCallback: any)
			receive = receiveCallback
			return {
				server = false,
			}
		end)
		local packet = buffer.create(66)
		for i = 1, 11 do
			buffer.writeu8(packet, (i - 1) * 6, if i % 3 == 0 then 2 else 1)
			buffer.writeu32(packet, (i - 1) * 6 + 2, i)
		end
		local seen, batches = {}, {}
		receiver.A:OnClient(function(row: any)
			table.insert(seen, row)
			if row.seq == 1 then
				buffer.fill(packet, 0, 0)
				receiver.A:OnClientBatch(function(rows: any)
					table.insert(batches, rows)
				end)
				error("expected mixed callback failure")
			end
		end)
		receiver.B:OnClient(function(row: any)
			table.insert(seen, row)
		end)
		receive(nil, packet, false)
		assert(#seen == 11 and seen[11].seq == 11 and #batches == 4)
		assert(batches[1][1] == seen[1] and batches[1][2] == seen[2])
		assert(receiver:Stats().A.receivedBytes == 40 and receiver:Stats().B.received == 3)
	end)
	test("predicted blocks reject every invalid lane and isolate recursive delivery", function()
		local sender, out = peer(true, {
			compiled = compiled,
			fusion = "predict",
			trustedSend = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
			fusion = "predict",
			sync = true,
		})
		local values = {}
		for i = 1, 23 do
			values[i] = {
				seq = i,
				flag = i % 2 == 0,
			}
		end
		sender.Tiny:FireClientMany("Kai", values)
		local packet = out[1]
		local seen, batches = {}, {}
		local nested = false
		receiver.Tiny:OnClient(function(row: any)
			table.insert(seen, row)
			if row.seq == 2 and not nested then
				nested = true
				receive(nil, packet, false)
				receiver.Tiny:OnClientBatch(function(rows: any)
					table.insert(batches, rows)
				end)
			end
		end)
		for i = 1, 23 do
			local bad = buffer.fromstring(buffer.tostring(packet))
			buffer.writeu8(bad, 7 + i, if i % 2 == 0 then 2 else 255)
			receive(nil, bad, false)
		end
		assert(#seen == 0 and receiver:Stats().Tiny.received == 0)
		receive(nil, packet, false)
		assert(#seen == 46 and seen[3].seq == 1 and seen[26].seq == 3)
		assert(#batches == 1 and #batches[1] == 23 and batches[1][1] == seen[1] and batches[1][2] == seen[2])
		assert(seen[1] ~= seen[3] and receiver:Stats().Tiny.receivedBytes == 230)
	end)
	test("compiled runs with extended IDs preserve ordering and reject bad tails atomically", function()
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local trace: { string } = {}
		receiver.Tiny:OnClient(function(value: any)
			table.insert(trace, tostring(value.seq))
		end)
		receiver.Tiny:OnClientBatch(function(rows: any)
			table.insert(trace, "batch" .. #rows)
		end)
		receiver.Label:OnClient(function(value: string)
			table.insert(trace, value)
		end)
		for i = 1, 5 do
			if i == 3 then
				sender.Label:FireClient("Kai", "split")
			end
			sender.Tiny:FireClient("Kai", {
				seq = i,
				flag = true,
			})
		end
		sender:Flush()
		assert(#out == 1)
		local data = out[1]
		local size = buffer.len(data)
		local bad = buffer.fromstring(buffer.tostring(data))
		buffer.writeu8(bad, size - 5, 2)
		receive(nil, bad, false)
		receive(nil, buffer.fromstring(buffer.tostring(data):sub(1, -2)), false)
		assert(#trace == 0 and receiver:Stats().Tiny.received == 0)
		receive(nil, data, false)
		assert(table.concat(trace, ",") == "1,2,batch2,split,3,4,5,batch3")
		assert(receiver:Stats().Tiny.receivedBytes == 25)
	end)
	test("single generated records validate flags, direction and reliability before dispatch", function()
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local seen = 0
		receiver.Tiny:OnClient(function(value: any)
			assert(value.seq == 9 and value.flag)
			seen += 1
		end)
		receiver.Tiny:OnClientBatch(function(value: any)
			assert(#value == 1 and value[1].seq == 9)
			seen += 1
		end)
		local packet = buffer.create(6)
		buffer.writeu8(packet, 0, 3)
		buffer.writeu32(packet, 2, 9)
		buffer.writeu8(packet, 1, 2)
		receive(nil, packet, false)
		buffer.writeu8(packet, 1, 1)
		receive(nil, packet, true)
		local server, _, up = peer(true, {
			compiled = compiled,
		})
		up("Kai", packet, false)
		assert(seen == 0 and server:Stats().Tiny.received == 0)
		receive(nil, packet, false)
		assert(seen == 2 and receiver:Stats().Tiny.receivedBytes == 5)
	end)
	test("unobserved records validate before accounting and short groups keep their boundaries", function()
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local pair = { {
			seq = 1,
			flag = true,
		}, {
			seq = 2,
			flag = false,
		} }
		sender.Tiny:FireClientMany("Kai", pair)
		sender:Flush()
		receive(nil, out[1], false)
		buffer.writeu8(out[1], 7, 2)
		receive(nil, out[1], false)
		assert(receiver:Stats().Tiny.received == 2 and receiver:Stats().Tiny.receivedBytes == 10)
		local counts = {}
		receiver.Tiny:OnClientBatch(function(rows: any)
			table.insert(counts, #rows)
		end)
		sender.Tiny:FireClientMany("Kai", pair)
		sender.Label:FireClient("Kai", "x")
		sender.Tiny:FireClientMany("Kai", pair)
		sender:Flush()
		receive(nil, out[2], false)
		assert(table.concat(counts, ",") == "2,2")
	end)
	test("failed strict bulk append does not publish partial rows or corrupt a shared prefix", function()
		local data: any = {}
		local sender = Network.create("Bulk", events, {
			compiled = compiled,
			batch = true,
		}, function()
			return {
				server = true,
				players = function()
					return { "Kai", "Mae" }
				end,
				isPlayer = function()
					return true
				end,
				send = function(peer: any, packet: buffer)
					data[peer] = packet
				end,
			}
		end)
		local good = {
			flag = true,
			seq = 20,
		}
		sender.Tiny:FireAll(good)
		assert(not pcall(sender.Tiny.FireClientMany, sender.Tiny, "Kai", { good, {
			seq = -1,
			flag = true,
		} }))
		sender.Tiny:FireClientMany("Kai", { good, good })
		sender:Flush()
		assert(buffer.len(data.Kai) == 18 and buffer.len(data.Mae) == 6 and sender:Stats().Tiny.sent == 4)
		for i = 0, 2 do
			assert(buffer.readu32(data.Kai, 6 * i + 2) == 20)
		end
	end)
	test("synchronous run dispatch isolates failures and refreshes listeners and counters", function()
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
			sync = true,
		})
		local first: any
		local seen = {}
		first = receiver.Tiny:OnClient(function(value: any)
			table.insert(seen, value.seq)
			first:Disconnect()
			receiver:ResetStats()
			receiver.Tiny:OnClient(function(row: any)
				table.insert(seen, row.seq)
			end)
			error("expected callback failure in sync dispatch test")
		end)
		sender.Tiny:FireClientMany("Kai", { {
			seq = 1,
			flag = true,
		}, {
			seq = 2,
			flag = false,
		}, {
			seq = 3,
			flag = true,
		} })
		sender:Flush()
		receive(nil, out[1], false)
		assert(table.concat(seen, ",") == "1,2,3" and receiver:Stats().Tiny.received == 2)
	end)
	test("adaptive queues preserve contents as each recipient changes frame size", function()
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
			adaptive = true,
		})
		for frame, count in { 1, 5, 5, 1, 160, 200, 1 } do
			for i = 1, count do
				sender.Tiny:FireClient("Kai", {
					seq = i,
					flag = true,
				})
			end
			sender:Flush()
			local data = out[frame]
			assert(buffer.len(data) == 6 * count)
			for i = 1, count do
				assert(buffer.readu32(data, 6 * (i - 1) + 2) == i)
			end
		end
	end)
	test("server type checks are local, explicit and keep the receiver strict", function()
		local function open(server: boolean, options: any)
			local output: { buffer } = {}
			local receive: any
			local function typed(codec: any, id: number)
				return Network.event(id, codec, {
					direction = "serverToClient",
					serverChecks = "types",
				})
			end
			local network = Network.create(
				"Types",
				{
					Full = typed(schema.Full, 1),
					Tiny = typed(tiny, 2),
					Packed = typed(schema.Packed, 3),
					Strict = Network.event(4, tiny, {
						direction = "serverToClient",
						serverChecks = "strict",
					}),
				},
				options,
				function(_: unknown, _: unknown, _: unknown, callback: any)
					receive = callback
					return {
						server = server,
						isPlayer = function()
							return true
						end,
						send = function(_: unknown, packet: buffer)
							table.insert(output, packet)
						end,
						dispatch = function(callback: any, value: any)
							callback(value)
						end,
					}
				end
			)
			return network, output, receive
		end
		assert(not pcall(Network.event, 1, tiny, {
			direction = "clientToServer",
			serverChecks = "types",
		}))
		assert(not pcall(Network.event, 1, tiny, {
			direction = "serverToClient",
			serverChecks = "bad",
		}))
		local sender, out = open(true, {
			compiled = compiled,
			trustedSend = true,
		})
		local receiver, _, accept = open(false, {
			compiled = compiled,
		})
		local count = 0
		receiver.Full:OnClient(function(value: any)
			count += 1
			assert(value.mobs[1].id == 7)
		end)
		local modes = sender:Describe().events
		assert(modes[1].validation == "types" and modes[2].validation == "types")
		assert(modes[3].validation == "checked" and modes[4].validation == "checked")
		assert(receiver:Describe().events[1].validation == "receive")
		local value: any = {
			seq = 1,
			mobs = { {
				id = 7,
				position = Vec.new(),
				extra = true,
			} },
		}
		sender.Full:FireClient("Kai", value)
		accept(nil, out[1], false)
		assert(count == 1)
		buffer.writef32(out[1], 5, math.huge)
		accept(nil, out[1], false)
		assert(count == 1)
		for _, bad in { "7", false } do
			value.mobs[1].id = bad
			assert(not pcall(sender.Full.FireClient, sender.Full, "Kai", value))
		end
		assert(not pcall(sender.Tiny.FireClient, sender.Tiny, "Kai", {
			seq = 1,
			flag = 1,
		}))
		assert(not pcall(sender.Strict.FireClient, sender.Strict, "Kai", {
			seq = -1,
			flag = true,
		}))
		local overflowRow = {
			id = 1,
			position = Vec.new(),
		}
		value.mobs = table.create(41, overflowRow)
		assert(not pcall(sender.Full.FireClient, sender.Full, "Kai", value) and #out == 1)
		for _, options in
			{ {}, {
				compiled = compiled,
				profile = true,
			}, {
				compiled = compiled,
				batch = true,
				shareRepeats = true,
			} }
		do
			local strict = open(true, options)
			assert(strict:Describe().events[1].validation == "checked")
		end
		local batched, frames = open(true, {
			compiled = compiled,
			batch = true,
		})
		batched.Tiny:FireClient("Kai", {
			seq = 2,
			flag = false,
		})
		assert(not pcall(batched.Tiny.FireClient, batched.Tiny, "Kai", {
			seq = 9,
			flag = "no",
		}))
		batched.Tiny:FireClient("Kai", {
			seq = 4,
			flag = true,
		})
		batched:Flush()
		assert(#frames == 1 and buffer.len(frames[1]) == 12)
		assert(buffer.readu32(frames[1], 8) == 4)
	end)
	test("packed endpoints and rounding", function()
		local codec = serializer.packedVector3(1 / 16)
		for _, pair in { { Vec.new(-64, -32, -64), 0 }, { Vec.new(63.9375, 31.9375, 63.9375), 4294967295 } } do
			local bytes = serializer.encode(codec, pair[1])
			assert(buffer.readu32(bytes, 0) == pair[2] and serializer.decode(codec, bytes) == pair[1])
		end
		assert(serializer.decode(codec, serializer.encode(codec, Vec.new(-1 / 32, 1 / 32, 0))) == Vec.new(-1 / 16, 1 / 16, 0))
		for _, player in { Vec.new(64, 0, 0), Vec.new(0, 32, 0), Vec.new(0, 0, -65), Vec.new(0, 0 / 0, 0) } do
			assert(not pcall(serializer.encode, codec, player))
		end
		assert(not pcall(serializer.packedVector3, 0))
		assert(not pcall(serializer.fixedArray, serializer.string(4), 2))
		assert(not pcall(serializer.fixedArray, serializer.u8, 0))
	end)
	test("compiled fixed arrays validate all rows and agree with ordinary peers", function()
		assert(serializer.bind(serializer.u8, compiled) == serializer.u8)
		for _, key in { "Packed", "Indexed" } do
			local plain = schema[key]
			local bound = serializer.bind(plain, compiled)
			local positions = {}
			for i = 1, 40 do
				positions[i] = Vec.new(i, math.sin(i), -i)
			end
			local value = {
				seq = 45,
				positions = positions,
			}
			local x, y = serializer.encode(plain, value), serializer.encode(bound, value)
			assert(buffer.tostring(x) == buffer.tostring(y) and buffer.len(y) == (if key == "Packed" then 164 else 484))
			local decoded = serializer.decode(bound, x)
			assert(decoded.seq == 45 and #decoded.positions == 40)
			for i = 1, 40 do
				local delta = positions[i] - decoded.positions[i]
				assert(math.abs(delta.Y) <= (if key == "Packed" then 1 / 32 else 0) and delta.X == 0 and delta.Z == 0)
			end
			assert(not pcall(serializer.decode, bound, buffer.create(buffer.len(y) - 1)))
			positions[40] = Vec.new(0, 0 / 0, 0)
			assert(not pcall(serializer.encode, bound, value))
			positions[40] = nil
			assert(not pcall(serializer.encode, bound, value) and not pcall(serializer.encode, plain, value))
			positions[40] = Vec.new()
			positions.tag = true
			assert(not pcall(serializer.encode, bound, value) and not pcall(serializer.encode, plain, value))
		end
	end)
	test("fixed arrays have no length prefix in the profiler", function()
		local sender = Network.create("Test", {
			Packed = Network.event(1, schema.Packed, lossy),
		}, {
			compiled = compiled,
			profile = true,
		}, function()
			return {
				server = true,
				isPlayer = function()
					return true
				end,
				send = function() end,
			}
		end)
		sender.Packed:FireClient("Kai", {
			seq = 1,
			positions = table.create(40, Vec.new()),
		})
		local stats = sender:Stats().Packed
		assert(stats.sentBytes == 164 and stats.fields["Packed.positions[]"] == 160 and stats.fields["Packed.seq"] == 4)
		assert(stats.fields["Packed.positions.length"] == nil)
	end)
	test("Describe returns a detached map of active settings", function()
		local sender = peer(true, {
			compiled = compiled,
			trustedSend = true,
		})
		local description = sender:Describe()
		assert(description.side == "server" and description.network == "Generated" and description.events[1].name == "Full")
		assert(description.events[1].validation == "unchecked" and description.events[3].bulkLimit == 1365)
		assert(description.events[4].validation == "receive" and description.events[5].headerBytes == 3 and description.events[5].bulkLimit == 0)
		description.events[1].name = "Renamed"
		assert(sender:Describe().events[1].name == "Full")
	end)
	test("checked bulk sends are atomic, ordered and byte identical", function()
		local values = { {
			seq = 1,
			flag = true,
		}, {
			seq = 2,
			flag = false,
		}, {
			seq = 3,
			flag = true,
		} }
		for _, opts in
			{ {}, {
				compiled = compiled,
			}, {
				compiled = compiled,
				batch = true,
			} }
		do
			local sender, out = peer(true, opts)
			local receiver, _, receive = peer(false, opts)
			local received = 0
			receiver.Tiny:OnClient(function(value: any)
				received += 1
				assert(value.seq == received)
			end)
			sender.Tiny:FireClientMany("Kai", {})
			for _, bad in
				{ { values[1], {
					seq = -1,
					flag = true,
				} }, {
					values[1],
					tag = true,
				}, {
					[2] = values[1],
				}, table.create(1366, values[1]) }
			do
				assert(not pcall(function()
					sender.Tiny:FireClientMany("Kai", bad)
				end))
			end
			assert(not pcall(function()
				sender.Full:FireClientMany("Kai", {})
			end))
			assert(not pcall(function()
				sender.Tiny:FireClientMany("Absent", values)
			end))
			assert(#out == 0 and sender:Stats().Tiny.sent == 0)
			sender.Tiny:FireClientMany("Kai", values)
			sender:Flush()
			assert(#out == 1 and buffer.len(out[1]) == 18)
			local ref, frames = peer(true, {
				batch = true,
			})
			for _, value in values do
				ref.Tiny:FireClient("Kai", value)
			end
			ref:Flush()
			assert(buffer.tostring(out[1]) == buffer.tostring(frames[1]))
			receive(nil, out[1], false)
			assert(received == 3 and sender:Stats().Tiny.sentBytes == 15)
		end
	end)
	test("bulk client sends retain checks even with trustedSend", function()
		local client, out = peer(false, {
			compiled = compiled,
			batch = true,
			trustedSend = true,
		})
		local server, _, receive = peer(true, {
			compiled = compiled,
		})
		local count = 0
		server.Ready:OnServer(function(player: any, value: any)
			count += 1
			assert(player == "Kai" and value.compact == (count == 2))
		end)
		client.Ready:Fire({
			compact = false,
		})
		assert(not pcall(function()
			client.Ready:FireMany({ {
				compact = true,
			}, {
				compact = 0,
			} })
		end))
		client.Ready:FireMany({ {
			compact = true,
		}, {
			compact = false,
		} })
		client:Flush()
		receive("Kai", out[1], false)
		assert(count == 3)
	end)
	local repeatOpts = {
		compiled = compiled,
		batch = true,
		shareRepeats = true,
		sync = true,
	}
	test("repeated checked sends detect in-place edits and preserve order", function()
		local sender, out = peer(false, repeatOpts)
		local receiver, _, receive = peer(true, repeatOpts)
		local seq = {}
		receiver.Ready:OnServer(function(player: any, value: any)
			assert(player == "Kai")
			table.insert(seq, value.compact)
		end)
		local value = {
			compact = false,
		}
		sender.Ready:Fire(value)
		sender.Ready:Fire(value)
		value.compact = true
		sender.Ready:Fire(value)
		sender:Flush()
		assert(#out == 2 and buffer.readu8(out[1], 0) == 0 and buffer.readu16(out[1], 1) == 2)
		for _, packet in out do
			receive("Kai", packet, false)
		end
		assert(#seq == 3 and seq[1] == false and seq[2] == false and seq[3] == true)
		assert(receiver:Stats().Ready.receivedBytes == 3 and sender:Stats().Ready.sent == 3)
	end)
	test("references are per sender and only follow a validated run", function()
		local sender, out = peer(false, repeatOpts)
		local receiver, _, receive = peer(true, repeatOpts)
		local value = table.freeze({
			compact = true,
		})
		for _ = 1, 65 do
			sender.Ready:Fire(value)
			sender.Ready:Fire(value)
			sender:Flush()
		end
		assert(buffer.readu8(out[1], 3) == 4 and buffer.readu8(out[2], 3) == 0 and buffer.readu8(out[65], 3) == 4)
		local calls = 0
		receiver.Ready:OnServerBatch(function(_: unknown, values: any)
			assert(#values == 2 and values[1].compact and table.isfrozen(values[1]))
			calls += 1
		end)
		receive("Kai", out[2], false)
		receive("Kai", out[1], true)
		local bad = buffer.fromstring(buffer.tostring(out[1]))
		buffer.writeu8(bad, 4, 7)
		receive("Kai", bad, false)
		receive("Kai", out[2], false)
		assert(calls == 0)
		receive("Kai", out[1], false)
		receive("Mae", out[2], false)
		assert(calls == 1)
		for i = 2, 64 do
			receive("Kai", out[i], false)
		end
		receive("Kai", out[2], false)
		assert(calls == 64)
		receive("Kai", out[65], false)
		assert(calls == 65)
	end)
	test("shared sends cap counts, validate mutations and reject corrupt runs", function()
		local sender, out = peer(true, repeatOpts)
		local receiver, _, receive = peer(false, repeatOpts)
		local value = {
			flag = true,
			seq = 1,
		}
		for _ = 1, 1025 do
			sender.Tiny:FireClient("Kai", value)
		end
		sender:Flush()
		assert(#out == 2 and buffer.readu16(out[1], 1) == 1024)
		for _, count in { 0, 1, 1025, 65535 } do
			local bad = buffer.fromstring(buffer.tostring(out[1]))
			buffer.writeu16(bad, 1, count)
			receive(nil, bad, false)
		end
		assert(receiver:Stats().Tiny.received == 0)
		receive(nil, out[1], false)
		receive(nil, out[2], false)
		assert(receiver:Stats().Tiny.received == 1025)
		assert(not pcall(peer, true, {
			shareRepeats = true,
		}))
		assert(not pcall(peer, true, {
			shareRepeats = true,
			batch = true,
			trustedSend = true,
			compiled = compiled,
		}))
	end)
	test("shared cache never trusts shallow freezes", function()
		local codec = schema.Full
		local events = {
			Test = Network.event(1, codec, outbound),
		}
		local sent = {}
		local sender = Network.create("Cache", events, repeatOpts, function()
			return {
				server = true,
				isPlayer = function()
					return true
				end,
				send = function(_: unknown, packet: buffer)
					table.insert(sent, packet)
				end,
			}
		end)
		local row = {
			id = 1,
			position = Vec.new(),
		}
		local frame = table.freeze({
			seq = 0,
			mobs = table.freeze({ row }),
		})
		sender.Test:FireClient("Kai", frame)
		row.id = 2
		sender.Test:FireClient("Kai", frame)
		row.id = -1
		assert(not pcall(function()
			sender.Test:FireClient("Kai", frame)
		end))
		sender:Flush()
		assert(#sent == 1 and buffer.len(sent[1]) == 42 and buffer.readu16(sent[1], 3) == 1 and buffer.readu16(sent[1], 24) == 2)
	end)
	local function burst(sender: any, count: number)
		for i = 1, count do
			sender.Tiny:FireClient("Kai", {
				seq = i,
				flag = i % 2 == 0,
			})
		end
		sender:Flush()
	end
	local row = {
		id = 65535,
		position = Vec.new(-2.125, 0.5, 1.75),
	}
	test("batch observers preserve mixed wire order and reject partial frames", function()
		for _, settings in
			{ {
				batch = true,
			}, {
				batch = true,
				compiled = compiled,
			} }
		do
			local sender, out = peer(true, settings)
			local receiver, _, receive = peer(false, settings)
			local trace: { string } = {}
			local rows = { {
				seq = 1,
				flag = true,
			}, {
				seq = 2,
				flag = false,
			} }
			local connection = receiver.Tiny:OnClientBatch(function(values: any)
				table.insert(trace, tostring(#values) .. "/" .. values[1].seq)
			end)
			receiver.Label:OnClientBatch(function(values: any)
				table.insert(trace, values[1])
			end)
			sender.Tiny:FireClientMany("Kai", rows)
			sender.Label:FireClient("Kai", "separator")
			sender.Tiny:FireClient("Kai", {
				seq = 3,
				flag = true,
			})
			sender:Flush()
			receive(nil, buffer.fromstring(buffer.tostring(out[1]):sub(1, -2)), false)
			assert(#trace == 0)
			receive(nil, out[1], false)
			assert(table.concat(trace, ",") == "2/1,separator,1/3")
			burst(sender, 100)
			receive(nil, out[2], false)
			assert(trace[4] == "100/1" and receiver:Stats().Tiny.received == 103 and receiver:Stats().Tiny.receivedBytes == 515)
			connection:Disconnect()
			receive(nil, out[2], false)
			assert(#trace == 4)
		end
	end)
	test("batch and ordinary listeners coexist and preserve sender", function()
		local opts = {
			compiled = compiled,
		}
		local sender, out = peer(false, opts)
		local receiver, _, receive = peer(true, opts)
		local calls, observed = 0, 0
		receiver.Ready:OnServer(function()
			calls += 1
		end)
		receiver.Ready:OnServerBatch(function(player: any, values: any)
			assert(player == "Kai" and #values == 2 and values[1].compact and not values[2].compact)
			observed += 1
		end)
		assert(not pcall(function()
			receiver.Ready:OnClientBatch(function() end)
		end))
		sender.Ready:FireMany({ {
			compact = true,
		}, {
			compact = false,
		} })
		receive("Kai", out[1], false)
		assert(calls == 2 and observed == 1)
		receiver:Destroy()
		receive("Kai", out[1], false)
		assert(calls == 2 and observed == 1)
	end)
	test("finite vectors whose squared length overflows stay valid", function()
		local sender, out = peer(true, {
			compiled = compiled,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local position = Vec.new(1e30, -1e25, 0)
		local seen = false
		receiver.Full:OnClient(function(frame: any)
			seen = frame.mobs[1].position == position
		end)
		sender.Full:FireClient("Kai", {
			seq = 1,
			mobs = { {
				id = 1,
				position = position,
			} },
		})
		receive(nil, out[1], true)
		assert(seen)
		seen = false
		buffer.writef32(out[1], 5, 0 / 0)
		receive(nil, out[1], true)
		assert(not seen and receiver:Stats().Full.received == 1)
	end)
	test("compiled sends match ordinary bytes for every snapshot length", function()
		local function snapshots(opts: any)
			local sender, out = peer(true, opts)
			for count = 0, 40 do
				local data = {
					seq = count,
					mobs = table.create(count, row),
				}
				sender.Full:FireClient("Kai", data)
				sender.Compact:FireClient("Kai", data)
			end
			assert(#out == 82)
			return out
		end
		local reference = snapshots({})
		for _, trusted in { false, true } do
			local actual = snapshots({
				compiled = compiled,
				trustedSend = trusted,
			})
			for i, packet in reference do
				assert(buffer.tostring(packet) == buffer.tostring(actual[i]))
			end
		end
	end)
	test("invalid first writes leave no empty batch or phantom stats", function()
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
		})
		local function reject(event: any, value: any)
			assert(not pcall(function()
				event:FireClient("Kai", value)
			end))
		end
		reject(sender.Tiny, {
			seq = -1,
			flag = false,
		})
		reject(sender.Tiny, {
			seq = 1.5,
			flag = false,
		})
		reject(sender.Tiny, {
			seq = 2 ^ 32,
			flag = false,
		})
		reject(sender.Tiny, {
			seq = 1,
			flag = 1,
		})
		reject(sender.Compact, {
			seq = 2,
			mobs = { {
				id = 1,
				position = Vec.new(330, 0, 0),
			} },
		})
		reject(sender.Full, {
			seq = 2,
			mobs = {
				[1] = row,
				[3] = row,
			},
		})
		reject(sender.Full, {
			seq = 2,
			mobs = {
				row,
				tag = "extra",
			},
		})
		reject(sender.Full, {
			seq = 2,
			mobs = { {
				id = 1,
				position = Vec.new(0 / 0, 0, 0),
			} },
		})
		reject(sender.Full, {
			seq = 2,
			mobs = { setmetatable({
				id = 1,
			}, {
				__index = row,
			}) },
		})
		sender:Flush()
		assert(#out == 0)
		for _, stats in sender:Stats() do
			assert(stats.sent == 0 and stats.sentBytes == 0)
		end
		sender.Tiny:FireClient("Kai", {
			seq = 2 ^ 32 - 1,
			flag = true,
		})
		sender:Flush()
		assert(#out == 1 and buffer.readu32(out[1], 2) == 2 ^ 32 - 1)
	end)
	test("trusted send remains server-only and bounds array length", function()
		local sender, out = peer(true, {
			compiled = compiled,
			trustedSend = true,
		})
		assert(not pcall(function()
			sender.Full:FireClient("Kai", {
				seq = 1,
				mobs = table.create(41, row),
			})
		end))
		assert(#out == 0)
		local client = peer(false, {
			compiled = compiled,
			trustedSend = true,
		})
		assert(not pcall(function()
			client.Ready:Fire({
				compact = "wrong",
			})
		end))
	end)
	test("compiled lists validate once and share the resulting snapshot", function()
		local peers = { "Kai", "Mae", "Iris" }
		local sends = {}
		local sender = Network.create("List", events, {
			compiled = compiled,
		}, function()
			return {
				server = true,
				isPlayer = function(player: any)
					return table.find(peers, player) ~= nil
				end,
				send = function(_: unknown, packet: buffer)
					table.insert(sends, packet)
				end,
			}
		end)
		local frame = {
			seq = 1,
			mobs = { row },
		}
		sender.Full:FireList(peers, frame)
		assert(#sends == 3 and sends[1] == sends[2] and sends[2] == sends[3])
		assert(sender:Stats().Full.sent == 3 and sender:Stats().Full.sentBytes == 60)
	end)
	test("mixed generated and ordinary events preserve order across peers", function()
		for _, trusted in { false, true } do
			local sender, out = peer(true, {
				compiled = compiled,
				batch = true,
				trustedSend = trusted,
			})
			sender.Tiny:FireClient("Kai", {
				seq = 1,
				flag = false,
			})
			sender.Label:FireClient("Kai", "two")
			sender.Tiny:FireClient("Kai", {
				seq = 3,
				flag = true,
			})
			sender:Flush()
			assert(#out == 1)
			for _, opts in
				{ {}, {
					compiled = compiled,
				} }
			do
				local receiver, _, receive = peer(false, opts)
				local order: { string } = {}
				receiver.Tiny:OnClient(function(value: any)
					assert(value.flag == (value.seq == 3))
					table.insert(order, tostring(value.seq))
				end)
				receiver.Label:OnClient(function(value: string)
					table.insert(order, value)
				end)
				receive(nil, out[1], false)
				assert(table.concat(order, ",") == "1,two,3")
			end
		end
	end)
	test("checked write failure leaves earlier and later events intact", function()
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local seen: { number } = {}
		receiver.Full:OnClient(function(value: any)
			table.insert(seen, value.seq)
		end)
		sender.Full:FireClient("Kai", {
			seq = 1,
			mobs = { row },
		})
		for _, bad in
			{ {
				id = -1,
				position = row.position,
			}, {
				id = 2,
				position = row.position,
				extra = true,
			} }
		do
			assert(not pcall(function()
				sender.Full:FireClient("Kai", {
					seq = 2,
					mobs = { row, bad },
				})
			end))
		end
		sender.Full:FireClient("Kai", {
			seq = 3,
			mobs = {},
		})
		sender:Flush()
		assert(#out == 1 and sender:Stats().Full.sent == 2)
		receive(nil, out[1], true)
		assert(#seen == 2 and seen[1] == 1 and seen[2] == 3)
	end)
	test("trusted sends leave inbound validation and direction checks active", function()
		local server, out, receive = peer(true, {
			compiled = compiled,
			trustedSend = true,
		})
		local client, up = peer(false, {
			compiled = compiled,
			batch = true,
			trustedSend = true,
		})
		local calls = 0
		server.Ready:OnServer(function(player: string, value: any)
			assert(player == "Kai" and value.compact == (calls == 0))
			calls += 1
		end)
		assert(not pcall(function()
			client.Tiny:Fire({
				seq = 1,
				flag = false,
			})
		end))
		assert(not pcall(function()
			server.Ready:FireClient("Kai", {
				compact = true,
			})
		end))
		assert(not pcall(function()
			server.Tiny:FireClient("absent", {
				seq = 1,
				flag = true,
			})
		end))
		assert(#out == 0)
		client.Ready:Fire({
			compact = true,
		})
		client.Ready:Fire({
			compact = false,
		})
		client:Flush()
		local invalid = buffer.fromstring(buffer.tostring(up[1]))
		buffer.writeu8(invalid, buffer.len(invalid) - 1, 2) -- invalid trailing boolean
		receive("Kai", invalid, false)
		assert(calls == 0 and server:Stats().Ready.received == 0)
		receive("Kai", up[1], false)
		assert(calls == 2)
	end)
	test("a malformed fixed batch delivers nothing and does not poison the next frame", function()
		codecOf(tiny)
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
			trustedSend = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local calls = 0
		receiver.Tiny:OnClient(function(value: any)
			calls += 1
			assert(value.seq == calls and value.flag == (calls % 2 == 0))
		end)
		burst(sender, 100)
		assert(#out == 1 and buffer.len(out[1]) == 600)
		local invalid = buffer.fromstring(buffer.tostring(out[1]))
		buffer.writeu8(invalid, 595, 2) -- last record's flag, after its event ID
		receive(nil, invalid, false)
		receive(nil, buffer.fromstring(string.sub(buffer.tostring(out[1]), 1, -2)), false)
		receive(nil, out[1], true)
		assert(calls == 0 and receiver:Stats().Tiny.received == 0)
		receive(nil, out[1], false)
		assert(calls == 100 and receiver:Stats().Tiny.receivedBytes == 500)
	end)
	test("compiled profile totals and reset work on both peers", function()
		local opts = {
			compiled = compiled,
			profile = true,
			batch = true,
			trustedSend = true,
		}
		local sender, out = peer(true, opts)
		local receiver, _, receive = peer(false, opts)
		for i = 1, 2 do
			burst(sender, 4)
			receive(nil, out[i], false)
			local sent, got = sender:Stats().Tiny, receiver:Stats().Tiny
			assert(sent.sent == 4 and sent.sentBytes == 20 and sent.fields["Tiny.seq"] == 16)
			assert(got.received == 4 and got.receivedBytes == 20 and got.fields["Tiny.flag"] == 4)
			sender:ResetStats()
			receiver:ResetStats()
		end
	end)
	test("fixed batch respects listener replacement and destroy during dispatch", function()
		local sender, out = peer(true, {
			compiled = compiled,
			batch = true,
			trustedSend = true,
		})
		local receiver, _, receive = peer(false, {
			compiled = compiled,
		})
		local seen: { string } = {}
		local first: any
		first = receiver.Tiny:OnClient(function(value: any)
			table.insert(seen, "first" .. value.seq)
			first:Disconnect()
			receiver.Tiny:OnClient(function(nextValue: any)
				table.insert(seen, "new" .. nextValue.seq)
				receiver:Destroy()
			end)
		end)
		burst(sender, 5)
		receive(nil, out[1], false)
		receive(nil, out[1], false)
		assert(table.concat(seen, ",") == "first1,new2")
		sender:Destroy()
		assert(not pcall(function()
			sender.Tiny:FireClient("Kai", {
				seq = 1,
				flag = false,
			})
		end))
	end)
end
