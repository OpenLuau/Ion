--!native
local actor = assert(script:GetActor())
local root = actor.Parent
local compute = require(root.Interest)
local completed = root.Completed
actor:BindToMessageParallel("Ion:Lab:Requests", function(batch, sender)
	assert(sender == root)
	debug.profilebegin("Ion.Actor.Interest")
	local checksum = compute(batch)
	debug.profileend()
	task.synchronize()
	completed:Fire(checksum)
end)
actor:SetAttribute("Ready", true)
