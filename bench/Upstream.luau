-- Passed isolated module factories by tools/benchmark.py. No engine transport or frame waits.
return function(factories, upstream, upload, passes)
	local schema = factories.schema()
	local function spawn(callback, ...)
		local thread = if type(callback) == "thread" then callback else coroutine.create(callback)
		local ok, message = coroutine.resume(thread, ...)
		if not ok then
			error(message)
		end
		return thread
	end
	local scheduler = {
		spawn = spawn,
		defer = spawn,
	}
	local function ignore() end

	local player = {
		Parent = true,
	}
	local players = { player }
	local vectors = {
		new = vector.create,
		zero = vector.zero,
	}
	local function adapter(library, event, capture, listener)
		local field = if upstream == "Blink" then "Blink" .. event else event
		local function onServer(sender, value)
			assert(sender == player)
			listener(value)
		end
		local remote = {
			OnServerEvent = {
				Connect = ignore,
			},
			AttributeChanged = {
				Connect = ignore,
			},
		}
		remote.OnServerEvent = {
			Connect = function(_, callback)
				remote.receive = callback
			end,
		}
		remote.OnClientEvent = {
			Connect = function(_, callback)
				remote.deliver = callback
			end,
		}
		function remote:FireClient(player, payload)
			capture(payload)
		end
		function remote:FireServer(payload)
			capture(payload)
		end
		function remote:GetAttribute(key)
			return self[key]
		end
		function remote:SetAttribute(key, value)
			self[key] = value
		end
		function remote:IsA(name)
			return name == "RemoteEvent"
		end
		local function find(self, name)
			if name == "ZAP" then
				return self
			end
			if name:lower():find("unreliable") then
				return {
					OnServerEvent = {
						Connect = ignore,
					},
					OnClientEvent = {
						Connect = ignore,
					},
				}
			end
			return remote
		end
		local instance = {
			new = function(kind)
				return if kind == "RemoteEvent" then remote else find(nil, "unreliable")
			end,
		}
		local function environment(server)
			local services = {
				Players = {
					GetPlayers = function()
						return players
					end,
					PlayerAdded = {
						Connect = ignore,
					},
					PlayerRemoving = {
						Connect = ignore,
					},
				},
				ReplicatedStorage = {
					FindFirstChild = find,
					WaitForChild = find,
				},
				RunService = {
					IsServer = function()
						return server
					end,
					IsClient = function()
						return not server
					end,
					IsRunning = function()
						return true
					end,
					IsStudio = function()
						return false
					end,
					Heartbeat = {
						Connect = function(_, callback)
							if server then
								remote.serverStep = callback
							else
								remote.clientStep = callback
							end
						end,
					},
				},
			}
			return {
				GetService = function(_, key)
					return services[key]
				end,
			}
		end
		local server, client = environment(true), environment(false)
		local function flush()
			if upload then
				remote.clientStep(1 / 60 + 1e-8)
			else
				remote.serverStep(1 / 60 + 1e-8)
			end
		end
		-- Recreate the ModuleScript tree so the upstream require calls stay intact.
		local function tree(prefix, game)
			local root = {
				WaitForChild = find,
			}
			for key, factory in factories do
				if not key:match("^" .. prefix .. "/") then
					continue
				end
				local node = root
				for name in key:sub(#prefix + 2):gmatch("[^/.]+") do
					node[name] = node[name] or {
						Parent = node,
					}
					node = node[name]
				end
				node.factory = factory
			end
			local function load(node)
				if not node.loaded then
					node.loaded = true
					node.value = node.factory(game, instance, scheduler, node, load, {}, {
						new = vector.create,
					}, {})
				end
				return node.value
			end
			return root, load
		end
		if library == "Ion" then
			local network = factories.Network()
			local codec = schema(factories.Serializer(nil, nil, nil, nil, nil, nil, vectors))[field]
			local options = {
				batch = true,
				sync = true,
				shareRepeats = true,
				compiled = factories.compiled(nil, nil, nil, nil, nil, nil, vectors),
			}
			local function create(isServer)
				return network.create(
					"Upstream",
					{
						[event] = network.event(1, codec, {
							direction = if upload then "clientToServer" else "serverToClient",
						}),
					},
					options,
					function(_, _, _, receive)
						if isServer == upload then
							remote.deliver = function(data)
								receive(if upload then player else nil, data, false)
							end
						end
						return {
							server = isServer,
							isPlayer = function(player)
								return player.Parent == true
							end,
							send = function(_, data)
								capture(data)
							end,
							close = ignore,
							dispatch = spawn,
						}
					end
				)
			end
			local sender, receiver = create(not upload), create(upload)
			local channel = sender[event]
			local function drain()
				sender:Flush()
			end
			if upload then
				receiver[event]:OnServer(onServer)
				return channel:Sender(), drain, remote.deliver
			end
			receiver[event]:OnClient(listener)
			return function(value)
				channel:FireClient(player, value)
			end, drain, remote.deliver
		elseif library == "ByteNet" then
			-- Share the negotiated field order and ID in one VM. Use the package's packet and reader.
			local root, load = tree(library, server)
			root.replicated = {
				values = {
					loaded = true,
					value = {},
				},
			}
			local types = root.dataTypes
			local codec = schema({
				u8 = load(types.uint8)(),
				vector3 = load(types.vec3)(),
				bool = load(types.bool)(),
				string = load(types.string),
				struct = load(types.struct),
				array = load(types.array),
			})[field]
			local clientProcess = root.process.client.factory(client, instance, scheduler, root.process.client, load)
			root.process.client.loaded, root.process.client.value = true, clientProcess
			local constructor = root.packets.packet.factory(if upload then client else server, instance, scheduler, root.packets.packet, load)
			local packet = constructor({
				value = codec,
			}, 1)
			load(root.namespaces.packetIDs).set(1, packet)
			load(root.process.server).start()
			clientProcess.start()
			if upload then
				packet.listen(function(value, sender)
					onServer(sender, value)
				end)
				return packet.send, flush, function(data, refs)
					remote.receive(player, data, refs)
				end
			end
			packet.listen(listener)
			return function(value)
				packet.sendTo(value, player)
			end, flush, remote.deliver
		elseif library == "Packet" then
			local function channel(game)
				local root, load = tree(library, game)
				local packet = load(root)
				local codec = schema({
					u8 = packet.NumberU8,
					vector3 = packet.Vector3F32,
					bool = packet.Boolean8,
					string = function()
						return packet.String
					end,
					struct = function(fields)
						return fields
					end,
					array = function(element)
						return { element }
					end,
				})[field]
				return packet.new(event, codec)
			end
			local serverChannel, clientChannel = channel(server), channel(client)
			if upload then
				serverChannel.OnServerEvent:Connect(onServer)
				return function(value)
					clientChannel:Fire(value)
				end, flush, function(data, refs)
					remote.receive(player, data, refs)
				end, remote.serverStep
			end
			clientChannel.OnClientEvent:Connect(listener)
			return function(value)
				serverChannel:FireClient(player, value)
			end, flush, remote.deliver
		else
			local serverAPI = factories[library .. "Server"](server, instance, scheduler, nil, nil, {}, vectors)
			local clientAPI = factories[library .. "Client"](client, instance, scheduler, nil, nil, {}, vectors)
			local sender = if upload then clientAPI else serverAPI
			local receiver = if upload then serverAPI else clientAPI
			local channel = sender[event]
			local callback = if upload then onServer else listener
			if library == "Zap" then
				receiver[event].SetCallback(callback)
			else
				receiver[event].On(callback)
			end
			local drain = sender.StepReplication or sender.SendEvents
			if upload then
				return channel.Fire, drain, function(data, refs)
					remote.receive(player, data, refs)
				end
			end
			return function(value)
				channel.Fire(player, value)
			end, drain, remote.deliver
		end
	end
	local function equal(left, right)
		if left == right then
			return true
		end
		if type(left) ~= "table" or type(right) ~= "table" then
			return false
		end
		for key, value in left do
			if not equal(value, right[key]) then
				return false
			end
		end
		for key in right do
			if left[key] == nil then
				return false
			end
		end
		return true
	end
	local function trial(library, event)
		local packets, refs = {}, {}
		local count, expected = 0, nil
		local function capture(data)
			table.insert(packets, data)
		end
		local function listen(value)
			count += 1
			if expected then
				assert(equal(value, expected[count]), library .. " decoded the wrong " .. event .. " value at " .. count)
			end
		end
		local send, drain, deliver, serverStep = adapter(library, event, capture, listen)
		return function(inputs, verify)
			table.clear(packets)
			count = 0
			expected = if verify then inputs else nil
			if serverStep then
				serverStep(1 / 60)
			end
			local start = os.clock()
			for _, value in inputs do
				send(value)
			end
			drain()
			local middle = os.clock()
			for _, data in packets do
				deliver(data, refs)
			end
			local finish = os.clock()
			local bytes = 0
			for _, data in packets do
				bytes += buffer.len(data)
			end
			assert(bytes > 0, library .. " did not flush")
			if count ~= #inputs then
				assert(library == "Packet" and upload and bytes > 8000 and count == 0, library .. " incomplete delivery: " .. count)
			end
			return (middle - start) * 1e6, (finish - middle) * 1e6, bytes, count
		end
	end

	local libraries = { "Ion", "Blink", "Zap", "ByteNet", "Packet" }
	local variants = if upstream == "Blink" then { "static" } else { "static", "moving" }
	local events = if upstream == "Blink" then { "Entities", "Booleans" } else { "SingleValue", "Mixed", "Entities", "Booleans", "Strings", "Vectors" }
	local moving = if upstream == "Satset" then factories.variants(nil, nil, nil, nil, nil, nil, vectors) else nil
	local volume = if upstream == "Blink" then 1000 else 200
	for _, event in events do
		math.randomseed(0)
		local base = factories["payload/" .. event](nil, nil, nil, nil, nil, nil, vectors)
		for _, variant in variants do
			local runners = {}
			for _, name in libraries do
				runners[name] = trial(name, event)
			end
			for frame = 1, passes + 2 do
				local inputs = table.create(volume, base)
				if variant == "moving" then
					for slot = 1, volume do
						inputs[slot] = moving.make(event, base, frame, variant, slot)
					end
				end
				for offset = 1, #libraries do
					local name = libraries[1 + (offset + frame - 2) % #libraries]
					local send, receive, bytes, delivered = runners[name](inputs, frame <= 2)
					if frame > 2 then
						print(string.format("%s,%s,%s,%s,%s,%d,%d,%d,%d,%.6f,%.6f", upstream, if upload then "upload" else "download", event, variant, name, frame - 2, volume, delivered, bytes, send, receive))
					end
				end
			end
		end
	end
end
