-- Native Luau. Each case owns its queues, subscriptions and transport counters.
return function(network, serializer, factory, compiled, passes)
	local codecs = factory(serializer)
	local items, flags, actions = {}, {}, {}
	for index = 1, 64 do
		items[index] = {
			id = index,
			amount = index + 1,
		}
		flags[index] = index % 3 == 0
		actions[index] = index
	end
	local cases = {}
	local function scenario(group, name, iterations, options, setup)
		local players = {}
		for index = 1, options.players or 1 do
			players[index] = {
				id = index,
			}
		end
		local first = players[1]
		local calls, bytes, received, checksum = 0, 0, 0, 0
		local serverReceive, clientReceive
		local function open(server)
			return function(_, _, _, receive)
				if server then
					serverReceive = receive
				else
					clientReceive = receive
				end
				return {
					server = server,
					broadcastAtFlush = server,
					players = function()
						return players
					end,
					isPlayer = function(player)
						return players[player.id] == player
					end,
					dispatch = function(callback, ...)
						if options.scheduled then
							assert(coroutine.resume(coroutine.create(callback), ...))
						else
							callback(...)
						end
					end,
					close = function() end,
					send = function(player, data, lossy)
						calls += 1
						local recipients = if server and not player then #players else 1
						bytes += buffer.len(data) * recipients
						if options.players then
							-- Server-side fan-out excludes client work.
							received += recipients
							checksum += if player then player.id else #players * (#players + 1) / 2
						elseif server then
							clientReceive(nil, data, lossy)
						else
							serverReceive(first, data, lossy)
						end
					end,
				}
			end
		end
		local function down(id, codec, unreliable)
			return network.event(id, codec, {
				direction = "serverToClient",
				unreliable = unreliable,
			})
		end
		local schema = {
			Action = network.event(1, codecs.Action, {
				direction = "clientToServer",
			}),
			Score = down(2, codecs.Score),
			Blob = down(9, serializer.bytes(32768)),
			Item = down(3, codecs.Item),
			Inventory = down(4, codecs.Inventory),
			Position = down(5, codecs.Position, true),
			Message = down(6, codecs.Message),
			Flags = down(7, codecs.Flags),
			Lookup = network.query(8, codecs.Item, codecs.Item),
			Wide = down(255, codecs.Score),
		}
		local settings = {
			compiled = if options.plain then nil else compiled,
			batch = not options.immediate,
			sync = not options.scheduled,
			shareRepeats = options.share,
		}
		local server = network.create("Traffic", schema, settings, open(true))
		local client = network.create("Traffic", schema, settings, open(false))
		local function consume(value)
			received += 1
			checksum += value
		end
		local step, expected, total = setup(server, client, first, players, consume)
		local minimumCalls = if options.idle then 0 else 1
		local function run(pass)
			calls, bytes, received, checksum = 0, 0, 0, 0
			local start = os.clock()
			for frame = 1, iterations do
				step(frame)
			end
			local elapsed = (os.clock() - start) * 1e6 / iterations
			assert(calls >= iterations * minimumCalls and received == iterations * expected and checksum == iterations * total, name .. " delivery mismatch " .. received .. "/" .. checksum)
			if pass > 0 then
				print(string.format("%s,%s,%d,%.6f,%.3f,%.3f", group, name, pass, elapsed, bytes / iterations, calls / iterations))
			end
		end
		table.insert(cases, run)
	end

	local function score(server, client, player, _, consume, immediate)
		client.Score:OnClient(consume)
		return function()
			server.Score:FireClient(player, 123)
			if not immediate then
				server:Flush()
			end
		end, 1, 123
	end
	scenario("Small", "Score immediate", 4000, {
		immediate = true,
	}, function(server, client, player, peers, consume)
		return score(server, client, player, peers, consume, true)
	end)
	scenario("Small", "Score queued", 4000, {}, score)
	scenario("Small", "Long ID", 4000, {}, function(server, client, player, _, consume)
		client.Wide:OnClient(consume)
		return function()
			server.Wide:FireClient(player, 123)
			server:Flush()
		end, 1, 123
	end)
	scenario("Small", "Three listeners", 3000, {}, function(server, client, player, _, consume)
		client.Score:OnClient(consume)
		client.Score:OnClient(consume)
		local step = score(server, client, player, nil, consume)
		return step, 3, 369
	end)
	scenario("Small", "Request and reply", 1500, {}, function(server, client, _, _, consume)
		server.Lookup:OnInvoke(function(_, request)
			return request
		end)
		return function()
			local result = client.Lookup:Invoke(items[1])
			consume(result.id + result.amount)
		end, 1, 3
	end)

	for _, count in { 8, 32, 100 } do
		scenario("Fanout", "Round update " .. count, 1000, {
			players = count,
		}, function(server)
			return function()
				server.Score:FireAll(42)
				server:Flush()
			end, count, count * (count + 1) / 2
		end)
	end
	scenario("Fanout", "Team of 16", 600, {
		players = 32,
	}, function(server, _, _, players)
		local team = table.move(players, 1, 16, 1, {})
		return function()
			server.Item:FireList(team, items[1])
			server:Flush()
		end, 16, 136
	end)
	scenario("Fanout", "Except sender", 500, {
		players = 32,
	}, function(server, _, player)
		return function()
			server.Score:FireExcept(player, 42)
			server:Flush()
		end, 31, 527
	end)
	scenario("Fanout", "Public then private", 500, {
		players = 32,
	}, function(server, _, player)
		return function()
			server.Score:FireAll(42)
			server.Item:FireClient(player, items[1])
			server:Flush()
		end, 32, 528
	end)
	scenario("Fanout", "32 personalized", 180, {
		players = 32,
	}, function(server, _, _, players)
		return function()
			for index, recipient in players do
				server.Item:FireClient(recipient, items[index])
			end
			server:Flush()
		end, 32, 528
	end)

	local function inventory(server, client, player, _, consume)
		client.Inventory:OnClient(function(rows)
			consume(#rows + rows[64].amount)
		end)
		return function()
			server.Inventory:FireClient(player, items)
			server:Flush()
		end, 1, 129
	end
	scenario("Payloads", "Inventory plain", 150, {
		plain = true,
	}, inventory)
	scenario("Payloads", "Inventory compiled", 400, {}, inventory)
	scenario("Payloads", "Flags plain", 400, {
		plain = true,
	}, function(server, client, player, _, consume)
		client.Flags:OnClient(function(values)
			consume(if values[3] then #values else 0)
		end)
		return function()
			server.Flags:FireClient(player, flags)
			server:Flush()
		end, 1, 64
	end)
	scenario("Payloads", "Movement unreliable", 300, {}, function(server, client, player, _, consume)
		client.Position:OnClient(function(value)
			consume(value.sequence + value.position.X)
		end)
		local value = {
			sequence = 0,
			position = vector.create(1, 2, 3),
		}
		return function()
			for index = 1, 16 do
				value.sequence = index
				server.Position:FireClient(player, value)
			end
			server:Flush()
		end, 16, 152
	end)
	scenario("Payloads", "Mixed chat and score", 300, {}, function(server, client, player, _, consume)
		client.Score:OnClient(consume)
		client.Message:OnClient(function(value)
			consume(value.author + #value.text)
		end)
		local message = {
			author = 2,
			text = "hello",
		}
		return function()
			for index = 1, 8 do
				server.Score:FireClient(player, index)
				server.Message:FireClient(player, message)
			end
			server:Flush()
		end, 16, 92
	end)
	for _, bulk in { false, true } do
		scenario("Bursts", if bulk then "Bulk actions" else "Individual actions", 400, {}, function(server, client, player, _, consume)
			server.Action:OnServer(function(sender, value)
				consume(if sender == player then value else 0)
			end)
			local send = client.Action:Sender()
			return function()
				if bulk then
					client.Action:FireMany(actions)
				else
					for _, value in actions do
						send(value)
					end
				end
				client:Flush()
			end, 64, 2080
		end)
	end
	scenario("Bursts", "Batch listener", 300, {}, function(server, client, player, _, consume)
		client.Item:OnClientBatch(function(rows)
			consume(#rows + rows[64].amount)
		end)
		return function()
			server.Item:FireClientMany(player, items)
			server:Flush()
		end, 1, 129
	end)
	for _, share in { false, true } do
		scenario("Bursts", if share then "Changing with sharing" else "Changing without sharing", 400, {
			share = share,
		}, function(server, client, player, _, consume)
			client.Item:OnClient(function(row)
				consume(row.id)
			end)
			return function()
				for index = 1, 16 do
					server.Item:FireClient(player, items[index])
				end
				server:Flush()
			end, 16, 136
		end)
	end
	scenario("Bursts", "Frozen repeat", 240, {
		share = true,
	}, function(server, client, player, _, consume)
		local item = table.freeze({
			id = 7,
			amount = 1,
		})
		client.Item:OnClient(function(row)
			consume(row.id)
		end)
		return function()
			for _ = 1, 64 do
				server.Item:FireClient(player, item)
			end
			server:Flush()
		end, 64, 448
	end)
	scenario("Bursts", "Unreliable overflow", 90, {}, function(server, client, player, _, consume)
		client.Position:OnClient(function(row)
			consume(row.sequence)
		end)
		local value = {
			sequence = 0,
			position = vector.zero,
		}
		return function()
			for index = 1, 128 do
				value.sequence = index
				server.Position:FireClient(player, value)
			end
			server:Flush()
		end, 128, 8256
	end)
	scenario("Payloads", "Join data 32 KiB", 50, {}, function(server, client, player, _, consume)
		local blob = buffer.create(32768)
		buffer.writeu8(blob, 32767, 42)
		client.Blob:OnClient(function(value)
			consume(buffer.readu8(value, 32767))
		end)
		return function()
			server.Blob:FireClient(player, blob)
			server:Flush()
		end, 1, 42
	end)
	scenario("Small", "Empty tick", 12000, {
		idle = true,
	}, function(server, client)
		return function()
			server:Flush()
			client:Flush()
		end, 0, 0
	end)
	scenario("Small", "No subscribers", 4000, {}, function(server, _, player)
		return function()
			server.Score:FireClient(player, 123)
			server:Flush()
		end, 0, 0
	end)
	scenario("Payloads", "Reliable overflow", 80, {}, function(server, client, player, _, consume)
		local value = {
			author = 7,
			text = string.rep("a", 256),
		}
		client.Message:OnClient(function(row)
			consume(row.author + #row.text)
		end)
		return function()
			for _ = 1, 40 do
				server.Message:FireClient(player, value)
			end
			server:Flush()
		end, 40, 10520
	end)
	scenario("Small", "Coroutine listener", 2000, {
		scheduled = true,
	}, score)
	scenario("Bursts", "Coroutine inventory", 180, {
		scheduled = true,
	}, function(server, client, player, _, consume)
		client.Item:OnClient(function(row)
			consume(row.id)
		end)
		return function()
			server.Item:FireClientMany(player, items)
			server:Flush()
		end, 64, 2080
	end)
	for pass = -1, passes do
		for offset = 1, #cases do
			cases[(offset + pass + 1) % #cases + 1](pass)
		end
	end
end
