--!strict
-- Run from the server Command Bar in the test place during Play.
local Ion = require(game:GetService("ReplicatedStorage").Ion)
local cases = script.Parent.Cases
local function run()
	local count = 0
	local function register(name: string, fn: () -> ())
		local ok, problem = pcall(fn)
		if not ok then
			error(name .. "  " .. tostring(problem))
		end
		count += 1
	end
	require(cases.Serializer_Test)(register, Ion.Serializer, Vector3, true)
	require(cases.Network_Test)(register, Ion.Serializer, require(game:GetService("ReplicatedStorage").Ion.Network))
	local shared = game:GetService("ReplicatedStorage")
	local schemas = require(shared.Schema)(Ion.Serializer)
	require(cases.Compiled_Test)(register, Ion.Serializer, Vector3, schemas, require(shared.Compiled), require(shared.Ion.Network))
	return string.format("Ion and Serializer passed %d checks", count)
end
return run
