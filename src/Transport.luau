--!strict
-- The only layer touching Roblox replicated instances or RunService.
local RunService, Storage, Players = game:GetService("RunService"), game:GetService("ReplicatedStorage"), game:GetService("Players")

local function open(name: string, signature: string, timeout: number, receive: (Player?, unknown, boolean) -> (), onFrame: (() -> ())?, pooled: boolean?)
	local server, folderName, connections: { RBXScriptConnection } = RunService:IsServer(), "Ion_" .. name, {}
	local root: Folder, reliable: RemoteEvent, unreliable: UnreliableRemoteEvent
	if server then
		if Storage:FindFirstChild(folderName) then
			error("Ion: network already open: " .. name)
		end
		root = Instance.new("Folder")
		root.Name = folderName
		root:SetAttribute("Schema", signature)
		reliable = Instance.new("RemoteEvent")
		reliable.Name, reliable.Parent = "Reliable", root
		unreliable = Instance.new("UnreliableRemoteEvent")
		unreliable.Name, unreliable.Parent = "Unreliable", root
		table.insert(connections, reliable.OnServerEvent:Connect(function(player, data)
			receive(player, data, false)
		end))
		table.insert(connections, unreliable.OnServerEvent:Connect(function(player, data)
			receive(player, data, true)
		end))
		root.Parent = Storage
	else
		local deadline = os.clock() + timeout
		local function waitFor(parent: Instance, child: string): Instance
			local found = parent:FindFirstChild(child) or parent:WaitForChild(child, math.max(0, deadline - os.clock()))
			if not found then
				error(`Ion: missing {child} for {name}`)
			end
			return found
		end
		local container = waitFor(Storage, folderName)
		assert(container:IsA("Folder"), "Ion: invalid network folder")
		root = container
		local ordered = waitFor(root, "Reliable")
		local lossy = waitFor(root, "Unreliable")
		assert(ordered:IsA("RemoteEvent") and lossy:IsA("UnreliableRemoteEvent"), "Ion: invalid remotes")
		reliable, unreliable = ordered, lossy
		if root:GetAttribute("Schema") ~= signature then
			error(`Ion: schema mismatch for {name}`)
		end
		table.insert(connections, reliable.OnClientEvent:Connect(function(data)
			receive(nil, data, false)
		end))
		table.insert(connections, unreliable.OnClientEvent:Connect(function(data)
			receive(nil, data, true)
		end))
	end
	local heartbeat: RBXScriptConnection?, pending, probe: BindableEvent? = nil, false, nil
	local function tick()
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
			heartbeat = RunService.Heartbeat:Connect(tick)
		end
	end
	local function inspect(snapshot: (boolean) -> (number, unknown))
		if not RunService:IsStudio() then
			return
		end
		local parent: Instance = if server then game:GetService("ServerStorage") else Storage
		local folder = parent:FindFirstChild("__IonInspector")
		if not folder then
			local folderInstance = Instance.new("Folder")
			folderInstance.Name, folderInstance.Archivable = "__IonInspector", false
			folderInstance:SetAttribute("IonVersion", 1)
			folderInstance.Parent = parent
			folder = folderInstance
		end
		if not folder or not folder:IsA("Folder") or folder:GetAttribute("IonVersion") ~= 1 then
			return
		end
		local source = Instance.new("BindableEvent")
		source.Name, source.Archivable = name, false
		table.insert(connections, source.Event:Connect(function(sink: unknown, fields: unknown)
			if typeof(sink) == "Instance" and sink:IsA("BindableEvent") then
				local generation, stats = snapshot(fields == true)
				sink:Fire(source, generation, stats)
			end
		end))
		source.Parent = folder
		probe = source
	end
	return {
		server = server,
		inspect = inspect,
		wake = if onFrame then wake else nil,
		broadcastAtFlush = server,
		players = function()
			return Players:GetPlayers()
		end,
		isPlayer = function(player: unknown)
			return typeof(player) == "Instance" and player:IsA("Player") and player.Parent == Players
		end,
		send = function(player: Player?, data: buffer, lossy: boolean)
			if lossy then
				if not server then
					unreliable:FireServer(data)
				elseif player then
					unreliable:FireClient(player, data)
				else
					unreliable:FireAllClients(data)
				end
			elseif not server then
				reliable:FireServer(data)
			elseif player then
				reliable:FireClient(player, data)
			else
				reliable:FireAllClients(data)
			end
		end,
		onLeave = function(callback: (Player) -> ())
			table.insert(connections, Players.PlayerRemoving:Connect(function(player)
				callback(player)
			end))
		end,
		dispatch = if pooled then require(script.Parent.Dispatch) else task.spawn,
		close = function()
			if heartbeat then
				heartbeat:Disconnect()
			end
			for _, connection in connections do
				connection:Disconnect()
			end
			if probe then
				local folderInstance = probe.Parent
				probe:Destroy()
				if folderInstance and #folderInstance:GetChildren() == 0 then
					folderInstance:Destroy()
				end
			end
			if server then
				root:Destroy()
			end
		end,
	}
end
return table.freeze({
	open = open,
})
