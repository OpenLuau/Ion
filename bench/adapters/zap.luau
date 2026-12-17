--!strict
--!optimize 2

-- Zap 0.6.29 generated bindings adapter.

local Types = require("./types")
local harness = require("../harness")
local workloads = require("../suites/workloads")

local factories = require("../.cache/libs/zap")

local ACTION_TO_ID = workloads.ACTION_TO_ID

local function customTypeof(v: any): string
	if type(v) == "vector" then
		return "Vector3"
	end
	return typeof(v)
end

local function loadPair(direction: Types.Direction, playerCount: number?, suite: string?)
	local env = harness.createMockEnv(playerCount)
	local upload = direction == "upload"
	local keyPrefix = (if suite == "many128" then "many_" else "") .. (if upload then "upload_" else "download_")
	local serverAPI = factories[keyPrefix .. "Server"](env.serverGame, env.Instance, env.task, nil, nil, {}, env.Vector3, env.CFrame, nil, env.Enum, customTypeof)
	local clientAPI = factories[keyPrefix .. "Client"](env.clientGame, env.Instance, env.task, nil, nil, {}, env.Vector3, env.CFrame, nil, env.Enum, customTypeof)
	return env, serverAPI, clientAPI, upload
end

local function createPair(direction: Types.Direction, playerCount: number?, suite: string?): Types.Pair
	local env, serverAPI, clientAPI, upload = loadPair(direction, playerCount, suite)
	local senderAPI = if upload then clientAPI else serverAPI
	local receiverAPI = if upload then serverAPI else clientAPI
	local playerToIdx: { [any]: number } = {}
	for i, p in env.players do
		playerToIdx[p] = i
	end

	return {
		send = function(event: string, value: any, playerIndex: number?)
			local ch = senderAPI[event]
			if upload then
				ch.Fire(value)
			else
				ch.Fire(env.players[playerIndex or 1], value)
			end
		end,
		broadcast = if not upload
			then function(event: string, value: any)
				senderAPI[event].FireAll(value)
			end
			else nil,
		on = function(event: string, fn: (any, number?) -> ()): () -> ()
			local ch = receiverAPI[event]
			if upload then
				ch.SetCallback(function(p: any, v: any)
					fn(v, playerToIdx[p] or 1)
				end)
			else
				ch.SetCallback(function(v: any)
					fn(v, 1)
				end)
			end
			return function()
				ch.SetCallback(function() end)
			end
		end,
		flush = function()
			senderAPI.SendEvents()
		end,
		deliver = function(): (number, number)
			return env.deliverAll(upload)
		end,
		deliverRaw = function(data: buffer)
			local rem = env.getReliable()
			pcall(function()
				rem.OnServerEvent:Fire(env.players[1], data, {})
			end)
		end,
		lastPackets = function(): { buffer }
			return env.rawPackets
		end,
		rpcHandle = function(fn: (number, number?) -> boolean)
			serverAPI.Lookup.SetCallback(function(p: any, req: number)
				return fn(req, playerToIdx[p] or 1)
			end)
			return function()
				serverAPI.Lookup.SetCallback(function()
					return false
				end)
			end
		end,
		rpcCall = function(req: number): boolean
			local res: boolean = false
			local co = coroutine.create(function()
				res = clientAPI.Lookup.Call(req)
			end)
			local ok, err = coroutine.resume(co)
			if not ok then
				error(err, 0)
			end
			env.clearPackets()
			clientAPI.SendEvents()
			env.deliverAll(true)
			env.clearPackets()
			serverAPI.SendEvents()
			env.deliverAll(false)
			return res
		end,
		destroy = function()
			env.destroy()
		end,
	}
end

local function toZapAction(rows: { any }): { any }
	local out = table.create(#rows)
	for i, e in rows do
		local c = table.clone(e)
		c.action = ACTION_TO_ID[e.action] or 0
		out[i] = c
	end
	return out
end

local adapter: Types.Adapter = {
	manifest = {
		name = "zap",
		version = "0.6.29",
		trackA = true,
		trackB = true,
		compiled = true,
		validation = "unchecked-write/checked-read",
		ownership = "independent",
		capabilities = {
			unreliable = true,
			rpc = true,
			broadcast = true,
			soa = false,
			delta = false,
			quantized = false,
			maxFrameBytes = 65536,
		},
	},
	createPair = createPair,
	paretoVariants = {
		{
			id = "zap",
			label = "Zap 0.6.29",
			setup = function(workload: string)
				if workload ~= "entity_snapshot_100" and workload ~= "mtu_900_unreliable" then
					return nil
				end
				local eventName = if workload == "entity_snapshot_100" then "Snapshot" else "MtuBatch"
				local env, serverAPI, clientAPI = loadPair("download", 1)
				local decoded: any = nil
				clientAPI[eventName].SetCallback(function(v: any)
					decoded = v
				end)
				local rem = if workload == "entity_snapshot_100" then env.getReliable() else env.getUnreliable()
				return {
					prepare = toZapAction,
					encode = function(input: any): buffer
						env.clearPackets()
						serverAPI[eventName].Fire(env.players[1], input)
						serverAPI.SendEvents()
						return env.rawPackets[1]
					end,
					decode = function(b: buffer): any
						decoded = nil
						local targetRem = env.getLastRemote() or rem
						targetRem.OnClientEvent:Fire(b, {})
						return decoded
					end,
					meta = if workload == "mtu_900_unreliable" then { entitiesIn900B = 52 } else nil,
					destroy = function()
						env.destroy()
					end,
				}
			end,
		},
	},
}

return adapter
