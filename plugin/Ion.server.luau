--!strict
if not plugin then
	return
end
local Selection, RunService = game:GetService("Selection"), game:GetService("RunService")
local compiler, TrafficView, Traffic = require(script.Compiler), require(script.TrafficView), require(script.Traffic)
local button = plugin:CreateToolbar("Ion"):CreateButton("IonCompiler", "Inspect traffic or compile Ion schema", "", "Ion")
button.ClickableWhenViewportHidden = true
local widget = plugin:CreateDockWidgetPluginGuiAsync("Ion.v2", DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Float, false, false, 410, 600, 342, 396))
widget.Title = "Ion"

local rgb = Color3.fromRGB
local background, ink, secondary, blue, muted, amber = rgb(31, 33, 37), rgb(240, 241, 244), rgb(182, 189, 201), rgb(131, 184, 251), rgb(48, 51, 58), rgb(240, 196, 127)
local configure = TrafficView.configure
local shell = configure(Instance.new("Frame"), widget, {
	Size = UDim2.fromScale(1, 1),
	BackgroundColor3 = background,
	BorderSizePixel = 0,
})
local function page(name: string)
	return configure(Instance.new("Frame"), shell, {
		Name = name,
		Position = UDim2.fromOffset(0, 42),
		Size = UDim2.new(1, 0, 1, -42),
		BackgroundTransparency = 1,
	})
end
local root, trafficPage, inspecting, unloading = page("Compiler"), page("Inspector"), RunService:IsRunning(), false
local function tab(name: string, offset: number)
	return configure(Instance.new("TextButton"), shell, {
		Name = name,
		Text = name,
		Position = UDim2.new(1, offset, 0, 0),
		Size = UDim2.fromOffset(92, 39),
		Font = Enum.Font.BuilderSansBold,
		TextSize = 14,
		BorderSizePixel = 0,
		BackgroundTransparency = 1,
	})
end
local live, build = tab("Traffic", -193), tab("Compile", -101)
configure(Instance.new("Frame"), shell, {
	Size = UDim2.new(1, 0, 0, 1),
	Position = UDim2.fromOffset(0, 40),
	BorderSizePixel = 0,
	BackgroundColor3 = muted,
})
local underline = configure(Instance.new("Frame"), shell, {
	Size = UDim2.fromOffset(81, 2),
	BorderSizePixel = 0,
	BackgroundColor3 = blue,
})

local function label(parent: Instance, top: number, height: number, fontSize: number, color: Color3, overrides: { [string]: unknown }?): TextLabel
	local properties: { [string]: unknown } = {
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(16, top),
		Size = UDim2.new(1, -32, 0, height),
		Font = Enum.Font.BuilderSans,
		TextColor3 = color,
		TextSize = fontSize,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top,
		TextWrapped = true,
		Text = "",
	}
	if overrides then
		for key, value in overrides do
			properties[key] = value
		end
	end
	return configure(Instance.new("TextLabel"), parent, properties)
end
label(shell, 11, 24, 17, ink, {
	Size = UDim2.fromOffset(96, 24),
	Text = "Ion",
	Font = Enum.Font.BuilderSansBold,
})
label(root, 15, 18, 13, secondary, {
	Text = "Schema",
	Font = Enum.Font.BuilderSansBold,
})
local strictOnly = false
local mode = configure(Instance.new("TextButton"), root, {
	Name = "WriterMode",
	Text = "Writers · All",
	Position = UDim2.new(1, -158, 0, 5),
	Size = UDim2.fromOffset(142, 28),
	Font = Enum.Font.BuilderSansBold,
	TextSize = 13,
	BackgroundColor3 = muted,
	TextColor3 = ink,
}, 4)
local nameLbl = label(root, 36, 24, 17, ink, {
	TextWrapped = false,
	TextTruncate = Enum.TextTruncate.AtEnd,
	Font = Enum.Font.BuilderSansBold,
})
label(root, 64, 36, 13, secondary, {
	Text = "Preview runs code with plugin permissions. Only select schemas you trust.",
})
local hot = configure(Instance.new("TextBox"), root, {
	Name = "HotEvents",
	MultiLine = true,
	Text = "",
	PlaceholderText = "Hot events (optional)",
	TextColor3 = ink,
	PlaceholderColor3 = secondary,
	Position = UDim2.fromOffset(16, 107),
	Size = UDim2.new(1, -121, 0, 30),
	ClipsDescendants = true,
	TextTruncate = Enum.TextTruncate.AtEnd,
	ClearTextOnFocus = false,
	Font = Enum.Font.BuilderSans,
	TextSize = 13,
	BackgroundColor3 = muted,
	BorderSizePixel = 0,
})
local auto = configure(Instance.new("TextButton"), root, {
	Name = "AutoTune",
	Text = "Auto",
	Position = UDim2.new(1, -98, 0, 107),
	Size = UDim2.fromOffset(82, 30),
	Font = Enum.Font.BuilderSansBold,
	TextSize = 13,
	BackgroundColor3 = muted,
	TextColor3 = ink,
	BorderSizePixel = 0,
}, 4)
local status = label(root, 151, 22, 14, blue, {
	Name = "BuildStatus",
	Font = Enum.Font.BuilderSansBold,
	TextWrapped = false,
	TextTruncate = Enum.TextTruncate.AtEnd,
})
local panel = configure(Instance.new("ScrollingFrame"), root, {
	Position = UDim2.fromOffset(0, 178),
	Size = UDim2.new(1, 0, 1, -238),
	AutomaticCanvasSize = Enum.AutomaticSize.Y,
	CanvasSize = UDim2.new(),
	ScrollBarThickness = 4,
	BackgroundColor3 = muted,
	BorderSizePixel = 0,
})
local summary = label(panel, 12, 0, 14, ink, {
	Name = "CompilerReport",
	AutomaticSize = Enum.AutomaticSize.Y,
	LineHeight = 1.15,
})
local function action(text: string, right: boolean)
	return configure(Instance.new("TextButton"), root, {
		Name = text,
		Text = text,
		Font = Enum.Font.BuilderSansBold,
		TextSize = 14,
		Size = UDim2.new(0.5, -21, 0, 34),
		Position = UDim2.new(if right then 0.5 else 0, if right then 5 else 16, 1, -47),
	}, 4)
end
local previewBtn, writeBtn, busy, plan: compiler.Plan?, schema: ModuleScript? = action("Preview", false), action("Write Compiled", true), false, nil, nil

local function show(message: string, color: Color3, title: string?)
	status.Text = title or (if plan then plan.coverage elseif busy then "Working…" elseif schema then "Ready to preview" else "Setup")
	status.TextColor3 = if color == amber then amber else blue
	auto.Interactable = not busy and schema ~= nil
	auto.Text = if hot.Text == "auto" then "Auto on" else "Auto"
	auto.TextColor3 = if hot.Text == "auto" then blue else ink
	summary.Text, summary.TextColor3, panel.CanvasPosition = message .. "\n", color, Vector2.zero
	local canWrite = not busy and plan and plan.canWrite
	hot.TextEditable, mode.Interactable, previewBtn.Interactable, writeBtn.Interactable = auto.Interactable, auto.Interactable, auto.Interactable, canWrite == true
	previewBtn.BackgroundColor3, previewBtn.TextColor3 = if previewBtn.Interactable and not canWrite then blue else muted, if previewBtn.Interactable and not canWrite then background else secondary
	writeBtn.BackgroundColor3, writeBtn.TextColor3 = if canWrite then blue else muted, if canWrite then background else secondary
end

local function refresh()
	if not widget.Enabled or inspecting or unloading then
		plan, schema = nil, nil
		return
	end
	if not RunService:IsEdit() then
		plan, schema, nameLbl.Text = nil, nil, "Playtest running"
		show("Stop the playtest before compiling.", secondary, "Compilation unavailable")
		return
	end
	local selection = Selection:Get()
	local selectedObject = selection[1]
	schema, plan = if #selection == 1 and selectedObject:IsA("ModuleScript") and selectedObject.Name ~= "Compiled" then selectedObject else nil, nil
	nameLbl.Text = if schema then schema:GetFullName() else "Select a schema"
	if schema then
		show("Preview to check layouts and payload sizes.\n\nFor frequent events, enter names like Tick,Move or paste a Traffic report. Auto tunes writers using the schema’s sample frames.", secondary)
	else
		show("Select one schema ModuleScript in Explorer. Choose the factory that defines your events, rather than its generated Compiled module.", secondary, "Select a schema")
	end
end
local manualEvents = ""
hot:GetPropertyChangedSignal("Text"):Connect(function()
	if busy then
		return
	end
	plan = nil
	local pasted = ("\n" .. hot.Text .. "\n"):match("\n%-%-hot=([^\r\n]+)")
	if pasted and hot.Text:find("\n", 1, true) then
		hot.Text = "--hot=" .. pasted
		return
	end
	if hot.Text == "auto" then
		show("Auto compares writers using sample frames returned by the schema. Preview runs the comparison. Select Auto again to restore your list.", secondary, "Auto tuning")
	else
		manualEvents = hot.Text
		show("Preview to rebuild with these options. Use comma-separated names or paste a Traffic report.", secondary, "Options changed")
	end
end)
auto.Activated:Connect(function()
	if auto.Interactable then
		hot.Text = if hot.Text == "auto" then manualEvents else "auto"
	end
end)
local function run(commit: boolean)
	local selected, previousPlan, requested = schema, plan, hot.Text
	if busy or not selected or (commit and not previousPlan) then
		return
	end
	busy, plan = true, nil
	show(if commit then "Writing Compiled…" else "Checking schema…", secondary)
	local ok, result = pcall(function(): compiler.Plan?
		if commit and previousPlan then
			compiler.write(previousPlan)
		else
			return compiler.preview(selected, strictOnly, hot.Text)
		end
		return nil
	end)
	busy = false
	if unloading then
		return
	end
	if schema ~= selected or hot.Text ~= requested then
		refresh()
	elseif not ok then
		show(tostring(result), amber, if commit then "Write failed" else "Preview failed")
	elseif commit then
		show("Compiled is ready. Pass the bindings to Ion.create on both sides.\n\nImmediate sends\n{ compiled = require(script.Parent.Compiled) }\n\nBatched sends\nIon.batched(require(script.Parent.Compiled))", ink, "Saved · Compiled")
	elseif result then
		plan = result
		show(result.report, ink, result.coverage)
	end
end
mode.Activated:Connect(function()
	if busy then
		return
	end
	plan, strictOnly = nil, not strictOnly
	mode.Text, mode.TextColor3 = if strictOnly then "Writers · Strict only" else "Writers · All", if strictOnly then blue else ink
	show(if strictOnly then "Smaller build. Server sends stay strict. Preview to see the size." else "Include strict, type-only and trusted writers. Preview to see the size.", secondary)
end)
previewBtn.Activated:Connect(function()
	run(false)
end)
writeBtn.Activated:Connect(function()
	run(true)
end)

local view: {
	render: (TrafficView.Report) -> (),
	destroy: () -> (),
}?, paused, includeFields, generation, delayed: thread? = nil, false, true, 0, nil
local function empty(status: string): TrafficView.Report
	return {
		side = "Studio",
		status = status,
		history = {},
		events = {},
		sendRate = 0,
		receiveRate = 0,
		msgRate = 0,
	}
end

local function schedule()
	generation += 1
	if delayed then
		task.cancel(delayed)
		delayed = nil
	end
	if unloading or not widget.Enabled or not inspecting then
		return
	end
	if not view then
		view = TrafficView.mount(trafficPage, function(actionName, enabled)
			if actionName == "fields" then
				includeFields = enabled
				return
			elseif actionName == "pause" then
				paused = enabled
			else
				Traffic.reset()
				if view then
					view.render(empty(if paused then "Resume to start a new sample." else "Sampling…"))
				end
			end
			schedule()
		end)
	end
	local currentView = view
	if not currentView then
		return
	end
	if not RunService:IsRunning() then
		currentView.render(empty(if RunService:IsEdit() then "Start Play to measure traffic." else "Resume Play to measure traffic."))
		return
	end
	if paused then
		return
	end
	Traffic.rebase()
	local token = generation
	local function tick()
		if token ~= generation then
			return
		end
		delayed = nil
		local ok, report = pcall(Traffic.sample, includeFields)
		if token ~= generation then
			return
		end
		currentView.render(if ok then report else empty("Could not read traffic. " .. tostring(report)))
		delayed = task.delay(1, tick)
	end
	delayed = task.defer(tick)
end

local selConn: RBXScriptConnection? = nil
local function switch(trafficActive: boolean)
	inspecting = trafficActive
	root.Visible, trafficPage.Visible = not trafficActive, trafficActive
	underline.Position = UDim2.new(1, if trafficActive then -188 else -96, 0, 39)
	live.TextColor3, build.TextColor3 = if trafficActive then blue else secondary, if trafficActive then secondary else blue
	if selConn then
		selConn:Disconnect()
		selConn = nil
	end
	if widget.Enabled and not trafficActive then
		selConn = Selection.SelectionChanged:Connect(refresh)
	end
	refresh()
	schedule()
end
live.Activated:Connect(function()
	if not inspecting then
		switch(true)
	end
end)
build.Activated:Connect(function()
	if inspecting then
		switch(false)
	end
end)
button.Click:Connect(function()
	widget.Enabled = not widget.Enabled
end)
widget:GetPropertyChangedSignal("Enabled"):Connect(function()
	button:SetActive(widget.Enabled)
	switch(inspecting)
end)
local wasEditing = RunService:IsEdit()
local stConn = RunService:GetPropertyChangedSignal("RunState"):Connect(function()
	local editing = RunService:IsEdit()
	if editing ~= wasEditing then
		wasEditing = editing
		Traffic.reset()
		-- A paused sample or a frozen report belongs to its play session.
		if view then
			view.destroy()
			view = nil
		end
		paused, includeFields = false, true
		switch(not editing)
	else
		schedule()
	end
end)
plugin.Unloading:Connect(function()
	unloading = true
	stConn:Disconnect()
	if selConn then
		selConn:Disconnect()
	end
	schedule()
	if view then
		view.destroy()
	end
end)
button:SetActive(widget.Enabled)
switch(inspecting)
