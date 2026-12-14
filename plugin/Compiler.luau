--!strict
local Editor, History, RunService = game:GetService("ScriptEditorService"), game:GetService("ChangeHistoryService"), game:GetService("RunService")
local analyze, generate, serializer = require(script.Parent.Analyze), require(script.Parent.Generator), require(script.Parent.Serializer)
local Profile = require(script.Parent.Profile)
export type Plan = {
	read schema: ModuleScript,
	read parent: Instance,
	read input: string,
	read target: ModuleScript?,
	read previous: string?,
	read source: string,
	read report: string,
	read coverage: string,
	read canWrite: boolean,
}

-- Preview modules are temporary instances, outside the static Rojo tree.
local requirePreview = require
local function loadFresh(name: string, source: string): any
	local temporary = Instance.new("ModuleScript")
	temporary.Name = name
	local ok, result = pcall(function()
		temporary.Source = source
		return requirePreview(temporary)
	end)
	temporary:Destroy()
	if not ok then
		error(tostring(result), 0)
	end
	return result
end

local function dest(parent: Instance): (ModuleScript?, string?)
	local found: ModuleScript? = nil
	for _, child in parent:GetChildren() do
		if child.Name == "Compiled" then
			assert(not found and child:IsA("ModuleScript"), "Expected one ModuleScript named Compiled.")
			found = child
		end
	end
	if not found then
		return nil, nil
	end
	local current = Editor:GetEditorSource(found)
	assert(Profile.isGenerated(current), "Compiled is not an Ion output.")
	assert(current == found.Source, "Compiled has pending editor changes.")
	return found, current
end

local function preview(schema: ModuleScript, strictOnly: boolean?, profile: string?): Plan
	assert(RunService:IsEdit(), "Stop playtesting before compiling.")
	local parent = schema.Parent
	assert(parent and schema:IsDescendantOf(game) and schema.Name ~= "Compiled", "Select a schema in the place.")
	local target, previous = dest(parent)
	local input = Editor:GetEditorSource(schema)
	local factory: (any) -> (any, any, any) = loadFresh(schema.Name, input)
	assert(type(factory) == "function", "Select a module that returns a schema factory.")
	local hot: { [string]: boolean | number }, profileText, trial = {}, (profile or ""):match("^%s*(.-)%s*$") or "", ""
	if profileText == "auto" then
		local records, _, samples = factory(serializer)
		local all = {}
		for name in records do
			all[name] = true
		end
		local baseline, profiled = loadFresh("IonBaseline", generate(serializer, factory, strictOnly)), loadFresh("IonCandidate", generate(serializer, factory, strictOnly, all))
		local auto = require(script.Parent.Autotune)
		hot, trial = auto(require(script.Parent.Network), require(script.Parent.Tune), records, samples, baseline, profiled)
	else
		hot = Profile.parse(profileText)
	end
	local source, report = analyze(serializer, generate, factory, strictOnly, hot)
	if profileText == "auto" then
		source ..= Profile.encode(hot) .. "\n"
	end
	assert(Profile.isGenerated(source), "Unexpected generator output.")
	local _, count, total, details = report(loadFresh("IonPreview", source))
	local status = if count == 0 then "No supported layouts. Keep using the standard codecs." elseif previous == source then "Compiled is up to date." elseif target then "Write to update the existing Compiled module." else "Create Compiled next to this schema."
	return table.freeze({
		schema = schema,
		parent = parent,
		input = input,
		target = target,
		previous = previous,
		source = source,
		coverage = string.format("%d/%d compiled  ·  %.1f kB  ·  %s", count, total, #source / 1000, if strictOnly then "Strict only" else "All writers"),
		report = `{status}\n\n{trial}{details}`,
		canWrite = count > 0 and previous ~= source,
	})
end

local function write(plan: Plan)
	assert(RunService:IsEdit(), "Stop playtesting before compiling.")
	assert(plan.canWrite and Profile.isGenerated(plan.source), "Nothing to write.")
	assert(plan.schema.Parent == plan.parent and plan.schema:IsDescendantOf(game) and Editor:GetEditorSource(plan.schema) == plan.input, "Schema changed. Preview again.")
	local target, previous = dest(plan.parent)
	assert(target == plan.target and previous == plan.previous, "Output changed. Preview again.")
	local recording = History:TryBeginRecording("IonCompile", "Compile Ion schema")
	assert(recording, "Finish current edit, then retry.")
	local ok, failure = pcall(function()
		if target then
			local output = target
			local accepted = false
			Editor:UpdateSourceAsync(target, function(current: string): string?
				accepted = current == previous and output.Parent == plan.parent and output.Name == "Compiled" and plan.schema.Parent == plan.parent and Editor:GetEditorSource(plan.schema) == plan.input
				return if accepted then plan.source else nil
			end)
			assert(accepted, "Compiled changed while writing. Preview again.")
		else
			local output = Instance.new("ModuleScript")
			output.Name, output.Source, output.Parent = "Compiled", plan.source, plan.parent
		end
	end)
	History:FinishRecording(recording, if ok then Enum.FinishRecordingOperation.Commit else Enum.FinishRecordingOperation.Cancel)
	if not ok then
		error(tostring(failure), 0)
	end
end
return table.freeze({
	preview = preview,
	write = write,
})
