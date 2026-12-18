--!strict
--!optimize 2

-- Roblox transport bridge for Ion v0.2.
-- Uses distinct "ion/0.2|" handshake prefix (never collides with v0.1's "ion2|").

local Dispatch = require("./Dispatch")

local Transport = {}

export type ParallelTransportOpts = {
	onParallelReceive: (Player?, unknown, boolean) -> (),
	hasReliable: boolean,
	hasUnreliable: boolean,
}

export type Bridge = {
	server: boolean,
	players: () -> { Player },
	isPlayer: (player: any) -> boolean,
	activePeers: { [any]: boolean }?,
	send: (player: Player?, data: buffer, unreliable: boolean) -> (),
	sendParallel: ((player: Player?, data: buffer, unreliable: boolean) -> ())?,
	sendRefs: ((player: Player?, data: buffer, refs: { any }) -> ())?,
	wake: (() -> ())?,
	onLeave: ((callback: (Player) -> ()) -> ())?,
	dispatch: ((callback: (...any) -> (), ...any) -> ())?,
	close: () -> (),
}

function Transport.open(name: string, signature: string, timeout: number, receive: (Player?, unknown, boolean) -> (), onFrame: (() -> ())?, parallelOpts: ParallelTransportOpts?, onRefs: ((Player?, unknown, unknown) -> ())?): Bridge
	local handleRefs = onRefs :: (Player?, unknown, unknown) -> () -- only called when onRefs was given
	local RunService = game:GetService("RunService")
	local Storage = game:GetService("ReplicatedStorage")
	local Players = game:GetService("Players")

	local isServer = RunService:IsServer()
	local folderName = "Ion_" .. name
	local connections: { RBXScriptConnection } = {}
	local function disconnectAll()
		for i = 1, #connections do
			connections[i]:Disconnect()
		end
		table.clear(connections)
	end
	local rootInst: Folder? = nil
	local reliableInst: RemoteEvent? = nil
	local unreliableInst: UnreliableRemoteEvent? = nil
	local parReliable: RemoteEvent? = nil
	local parUnreliable: UnreliableRemoteEvent? = nil
	local activePeers: { [any]: boolean }? = nil

	if isServer then
		if Storage:FindFirstChild(folderName) then
			error(`Ion: network "{name}" is already open`, 3)
		end
		local setupOk, setupErr = pcall(function()
			local peers: { [any]: boolean } = {}
			for _, p in Players:GetPlayers() do
				peers[p] = true
			end
			table.insert(
				connections,
				Players.PlayerAdded:Connect(function(player)
					peers[player] = true
				end)
			)
			table.insert(
				connections,
				Players.PlayerRemoving:Connect(function(player)
					peers[player] = nil
				end)
			)
			activePeers = peers
			local r = Instance.new("Folder")
			r.Name = folderName
			r:SetAttribute("Schema", signature)
			rootInst = r
			local rel = Instance.new("RemoteEvent")
			rel.Name = "Reliable"
			rel.Parent = r
			reliableInst = rel
			local unrel = Instance.new("UnreliableRemoteEvent")
			unrel.Name = "Unreliable"
			unrel.Parent = r
			unreliableInst = unrel
			table.insert(
				connections,
				rel.OnServerEvent:Connect(if onRefs == nil
					then function(player, data)
						receive(player, data, false)
					end
					else function(player, data, refs)
						if refs == nil then
							receive(player, data, false)
						else
							handleRefs(player, data, refs)
						end
					end)
			)
			table.insert(
				connections,
				unrel.OnServerEvent:Connect(function(player, data)
					receive(player, data, true)
				end)
			)
			if parallelOpts ~= nil then
				local onPar = parallelOpts.onParallelReceive
				if parallelOpts.hasReliable then
					local pr = Instance.new("RemoteEvent")
					pr.Name = "ParallelReliable"
					pr.Parent = r
					parReliable = pr
					table.insert(
						connections,
						pr.OnServerEvent:Connect(function(player, data)
							onPar(player, data, false)
						end)
					)
				end
				if parallelOpts.hasUnreliable then
					local pu = Instance.new("UnreliableRemoteEvent")
					pu.Name = "ParallelUnreliable"
					pu.Parent = r
					parUnreliable = pu
					table.insert(
						connections,
						pu.OnServerEvent:Connect(function(player, data)
							onPar(player, data, true)
						end)
					)
				end
			end
			r.Parent = Storage
		end)
		if not setupOk then
			disconnectAll()
			if rootInst ~= nil then
				(rootInst :: Folder):Destroy()
			end
			error(setupErr, 0)
		end
	else
		local deadline = os.clock() + timeout
		local function waitFor(parent: Instance, child: string): Instance
			local found = parent:FindFirstChild(child) or parent:WaitForChild(child, math.max(0, deadline - os.clock()))
			if not found then
				error(`Ion: timed out waiting for {child} on network "{name}"`, 3)
			end
			return found
		end
		local container = waitFor(Storage, folderName)
		assert(container:IsA("Folder"), `Ion: invalid network folder for "{name}"`)
		local ord = waitFor(container, "Reliable")
		local lossy = waitFor(container, "Unreliable")
		assert(ord:IsA("RemoteEvent") and lossy:IsA("UnreliableRemoteEvent"), `Ion: invalid remotes for "{name}"`)
		local remoteSig = container:GetAttribute("Schema")
		if remoteSig ~= signature then
			error(`Ion: schema mismatch on network "{name}" (deploy client and server together)`, 3)
		end
		if parallelOpts ~= nil then
			if parallelOpts.hasReliable then
				local pr = waitFor(container, "ParallelReliable")
				assert(pr:IsA("RemoteEvent"), `Ion: invalid ParallelReliable remote for "{name}"`)
				parReliable = pr
			end
			if parallelOpts.hasUnreliable then
				local pu = waitFor(container, "ParallelUnreliable")
				assert(pu:IsA("UnreliableRemoteEvent"), `Ion: invalid ParallelUnreliable remote for "{name}"`)
				parUnreliable = pu
			end
		end
		rootInst = container
		reliableInst = ord
		unreliableInst = lossy
		local connOk, connErr = pcall(function()
			table.insert(
				connections,
				ord.OnClientEvent:Connect(if onRefs == nil
					then function(data)
						receive(nil, data, false)
					end
					else function(data, refs)
						if refs == nil then
							receive(nil, data, false)
						else
							handleRefs(nil, data, refs)
						end
					end)
			)
			table.insert(
				connections,
				lossy.OnClientEvent:Connect(function(data)
					receive(nil, data, true)
				end)
			)
			if parallelOpts ~= nil then
				local onPar = parallelOpts.onParallelReceive
				if parReliable ~= nil then
					table.insert(
						connections,
						parReliable.OnClientEvent:Connect(function(data)
							onPar(nil, data, false)
						end)
					)
				end
				if parUnreliable ~= nil then
					table.insert(
						connections,
						parUnreliable.OnClientEvent:Connect(function(data)
							onPar(nil, data, true)
						end)
					)
				end
			end
		end)
		if not connOk then
			disconnectAll()
			error(connErr, 0)
		end
	end

	local root = rootInst :: Folder
	local reliable = reliableInst :: RemoteEvent
	local unreliable = unreliableInst :: UnreliableRemoteEvent

	local heartbeat: RBXScriptConnection? = nil
	local pending = false
	local function onHeartbeat()
		if pending then
			pending = false
			if onFrame then
				onFrame()
			end
		elseif heartbeat then
			heartbeat:Disconnect()
			heartbeat = nil
		end
	end

	local function wake()
		pending = true
		if not heartbeat then
			heartbeat = RunService.Heartbeat:Connect(onHeartbeat)
		end
	end

	return {
		server = isServer,
		wake = if onFrame then wake else nil,
		activePeers = activePeers,
		players = function()
			return Players:GetPlayers()
		end,
		isPlayer = function(player: any): boolean
			return typeof(player) == "Instance" and (player :: Instance):IsA("Player") and (player :: Instance).Parent == Players
		end,
		send = function(player: Player?, data: buffer, lossy: boolean)
			if lossy then
				if not isServer then
					unreliable:FireServer(data)
				elseif player ~= nil then
					unreliable:FireClient(player, data)
				else
					unreliable:FireAllClients(data)
				end
			elseif not isServer then
				reliable:FireServer(data)
			elseif player ~= nil then
				reliable:FireClient(player, data)
			else
				reliable:FireAllClients(data)
			end
		end,
		sendParallel = if parallelOpts ~= nil
			then function(player: Player?, data: buffer, lossy: boolean)
				if lossy and parUnreliable ~= nil then
					if not isServer then
						parUnreliable:FireServer(data)
					elseif player ~= nil then
						parUnreliable:FireClient(player, data)
					else
						parUnreliable:FireAllClients(data)
					end
				elseif not lossy and parReliable ~= nil then
					if not isServer then
						parReliable:FireServer(data)
					elseif player ~= nil then
						parReliable:FireClient(player, data)
					else
						parReliable:FireAllClients(data)
					end
				end
			end
			else nil,
		-- Entries the receiver cannot see arrive as nil; the other positions are unchanged
		sendRefs = if onRefs ~= nil
			then function(player: Player?, data: buffer, refs: { any })
				if not isServer then
					reliable:FireServer(data, refs)
				elseif player ~= nil then
					reliable:FireClient(player, data, refs)
				else
					reliable:FireAllClients(data, refs)
				end
			end
			else nil,
		onLeave = function(callback: (Player) -> ())
			table.insert(
				connections,
				Players.PlayerRemoving:Connect(function(player)
					callback(player)
				end)
			)
		end,
		dispatch = Dispatch,
		close = function()
			if heartbeat then
				heartbeat:Disconnect()
				heartbeat = nil
			end
			for _, conn in connections do
				conn:Disconnect()
			end
			table.clear(connections)
			if isServer then
				root:Destroy()
			end
		end,
	}
end

return table.freeze(Transport)
