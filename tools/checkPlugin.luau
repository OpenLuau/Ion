-- Mock editor, history, selection and widget controls for portable regression tests.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local roblox = require("@lune/roblox")
local function read(path)
	return fs.readFile(path .. ".luau")
end
local function load(source, env)
	return luau.load(source, {
		environment = env or {},
		injectGlobals = true,
	})()
end
local S = load(read("src/Serializer"), {
	Vector3 = roblox.Vector3,
})
local generate = load(read("tools/generator"))
local analyze = load(read("plugin/Analyze"))
local script = {
	Parent = {
		Serializer = S,
		Generator = generate,
		Analyze = analyze,
		Profile = load(read("plugin/Profile")),
	},
}
local model = {
	GetService = function(self, key)
		return self[key]
	end,
}
local concurrent = false
local currentRecording, commits, cancels, simulating = nil, 0, 0, false
model.ScriptEditorService = {
	GetEditorSource = function(_, m)
		return m.Draft or m.Source
	end,
	UpdateSourceAsync = function(_, m, f)
		local proposed = f(m.Source)
		if concurrent then
			m.Source ..= "-- edited"
			proposed = f(m.Source)
		end
		if proposed then
			m.Source = proposed
		end
	end,
}
model.RunService = {
	IsEdit = function()
		return not simulating
	end,
}
model.ChangeHistoryService = {
	TryBeginRecording = function()
		assert(not currentRecording)
		currentRecording = {}
		return currentRecording
	end,
	FinishRecording = function(_, id, status)
		assert(id == currentRecording)
		if status == "Commit" then
			commits += 1
		elseif status == "Cancel" then
			cancels += 1
		else
			error("status")
		end
		currentRecording = nil
	end,
}
local parent = setmetatable({}, {
	__index = {
		GetChildren = function(self)
			return self
		end,
	},
})
local Instance = {
	new = function(class)
		return setmetatable({
			ClassName = class,
			IsA = function(_, name)
				return name == class
			end,
			IsDescendantOf = function(self, root)
				return self.Parent == parent and root == model
			end,
			Destroy = function() end,
		}, {
			__newindex = function(t, k, v)
				rawset(t, k, v)
				if k == "Parent" then
					table.insert(v, t)
				end
			end,
		})
	end,
}
local compiler = load(read("plugin/Compiler"), {
	require = function(obj)
		if type(obj) == "table" and obj.Source then
			return load(obj.Source)
		end
		return obj
	end,
	script = script,
	game = model,
	Instance = Instance,
	Enum = {
		FinishRecordingOperation = {
			Commit = "Commit",
			Cancel = "Cancel",
		},
	},
})
local schema = Instance.new("ModuleScript")
schema.Name = "Schema"
schema.Source = read("tests/fixtures/Schema")
schema.Parent = parent
script.Parent.Autotune = load(read("plugin/Autotune"))
script.Parent.Network = load(read("src/Network"))
script.Parent.Tune = load(read("tools/tune"))
schema.Draft = [[return function(S)
    return {Tick=S.struct({seq=S.u32,flag=S.bool})},nil,{Tick={{seq=10,flag=true},{seq=11,flag=false}}}
end]]
local auto = compiler.preview(schema, false, "auto")
local decisions = script.Parent.Profile.restore(auto.source)
assert(auto.source == generate(S, load(schema.Draft), false, decisions) .. script.Parent.Profile.encode(decisions) .. "\n", "Auto output must support untimed CLI checks")
assert(auto.report:find("Trial frame") and auto.report:find("Tick") and auto.report:find("direct") and not auto.report:find("sized"))
do
	local N = script.Parent.Network
	local function fixture(B)
		return {
			Tick = B.struct({
				flag = B.bool,
				seq = B.u32,
			}),
		}
	end
	local tick = fixture(S).Tick
	for _, strictOnly in { true, false } do
		local compiled = load(generate(S, fixture, strictOnly, {
			Tick = 2,
		}))
		local frames = {}
		local tx = N.create("Sized", {
			Tick = N.event(1, tick, {
				direction = "serverToClient",
			}),
		}, {
			compiled = compiled,
			batch = true,
		}, function()
			return {
				server = true,
				isPlayer = function()
					return true
				end,
				send = function(_, b)
					table.insert(frames, b)
				end,
			}
		end)
		for i = 1, 100 do
			tx.Tick:FireClient(1, {
				flag = true,
				seq = i,
			})
			for _, invalid in
				{ {
					flag = false,
					seq = -1,
				}, {
					flag = 2,
					seq = i,
				}, {
					flag = true,
					seq = i,
					extra = 1,
				} }
			do
				assert(not pcall(tx.Tick.FireClient, tx.Tick, 1, invalid))
			end
		end
		tx:Flush()
		assert(#frames == 1 and buffer.len(frames[1]) == 600 and tx:Stats().Tick.sent == 100)
		for i = 1, 100 do
			local at = (i - 1) * 6
			assert(buffer.readu8(frames[1], at) == 1 and buffer.readu8(frames[1], at + 1) == 1)
			assert(buffer.readu32(frames[1], at + 2) == i)
		end
	end
end
schema.Draft = nil
local p = compiler.preview(schema)
print(p.report)
assert(#parent == 1 and p.canWrite and not p.target)
assert(p.source == generate(S, load(schema.Source)))
do
	local lean = compiler.preview(schema, true)
	assert(#lean.source < #p.source and lean.coverage:find("Strict only") and not lean.source:find("codec.writeTypes"))
	local bindings = load(lean.source, {
		Vector3 = roblox.Vector3,
	})
	local records = load(schema.Source)(S)
	local N = load(read("src/Network"))
	local net = N.create("StrictBuild", {
		Tiny = N.event(1, records.Tiny, {
			direction = "serverToClient",
		}),
		Types = N.event(2, records.Tiny, {
			direction = "serverToClient",
			serverChecks = "types",
		}),
	}, {
		compiled = bindings,
		trustedSend = true,
	}, function()
		return {
			server = true,
			isPlayer = function()
				return true
			end,
			send = function() end,
		}
	end)
	for _, entry in net:Describe().events do
		assert(entry.compiled and entry.validation == "checked")
		assert(not pcall(net[entry.name].FireClient, net[entry.name], "Kai", {
			seq = -1,
			flag = true,
		}))
	end
	local c = S.bind(records.Full, bindings)
	local frame = {
		seq = 15,
		mobs = { {
			id = 1,
			position = roblox.Vector3.new(),
		} },
	}
	assert(buffer.tostring(S.encode(c, frame)) == buffer.tostring(S.encode(records.Full, frame)))
end
assert(p.source == read("tests/fixtures/Compiled"):gsub("\r\n", "\n"), "run lune run tools/ion compile tests/fixtures/Schema.luau")
assert(p.report:find("save up to 240 B"))
compiler.write(p)
assert(commits == 1 and not currentRecording and #parent == 2)
assert(not compiler.preview(schema).canWrite)
local out = parent[2]
assert(out.Source == p.source)
local function rejects(f, fragment)
	local ok, err = pcall(f)
	assert(not ok and tostring(err):find(fragment, 1, true), tostring(err))
end
rejects(function()
	compiler.write(p)
end, "Output changed")
local function refresh()
	return compiler.preview(schema)
end
schema.Draft = schema.Source:gsub("count = 40", "count = 12")
local second = refresh()
assert(second.canWrite and second.target == out)
assert(second.source == generate(S, load(schema.Draft)))
schema.Draft = schema.Source
rejects(function()
	compiler.write(second)
end, "Schema changed")
schema.Draft = schema.Source:gsub("count = 40", "count = 12")
out.Draft = out.Source .. "-- preserved"
rejects(refresh, "pending editor changes")
out.Draft = nil
out.Source = "--mine"
rejects(refresh, "not an Ion output")
out.Source = p.source
concurrent = true
rejects(function()
	compiler.write(second)
end, "Compiled changed")
assert(commits == 1 and cancels == 1 and not currentRecording and out.Source == p.source .. "-- edited")
concurrent = false
out.Source = p.source
compiler.write(second)
assert(commits == 2 and out.Source == second.source and #parent == 2)
assert(not refresh().canWrite)
schema.Draft = "return function(S) return {Test=S.string(40)} end"
assert(not refresh().canWrite)
schema.Draft = "return function(S) return {Text=S.string(40), Row=S.struct({count=S.u32})} end"
assert(refresh().coverage:find("1/2"))
for name, message in
	{
		Missing = "Unknown event",
		Text = "Unsupported hot layout",
		["--hot=Row,"] = "Expected event names",
		["Row,,Text"] = "Expected event names",
	}
do
	rejects(function()
		compiler.preview(schema, false, name)
	end, message)
end
assert(compiler.preview(schema, false, " Row ").source == compiler.preview(schema, false, "--hot=Row").source)
simulating = true
rejects(refresh, "Stop playtesting")
simulating = false
local duplicate = Instance.new("ModuleScript")
duplicate.Name = "Compiled"
duplicate.Parent = parent
rejects(refresh, "one ModuleScript")
print("Plugin checks passed")

table.remove(parent)
schema.Draft = nil
schema.GetFullName = function()
	return "ReplicatedStorage.Schema"
end
local function event()
	local list = {}
	function list:Connect(f)
		self.fire = f
		return {
			Disconnect = function()
				self.fire = nil
			end,
		}
	end
	return list
end
local button = {
	Click = event(),
	SetActive = function(self, active)
		self.active = active
	end,
}
local toolbar = {
	CreateButton = function()
		return button
	end,
}
local enabled = event()
local widget = {
	Enabled = true,
	GetPropertyChangedSignal = function()
		return enabled
	end,
}
local plugin = {
	CreateToolbar = function()
		return toolbar
	end,
	CreateDockWidgetPluginGuiAsync = function()
		return widget
	end,
	Unloading = event(),
}
local current = {}
model.Selection = {
	Get = function()
		return current
	end,
	SelectionChanged = event(),
}
local state = event()
model.RunService.IsRunning = function()
	return simulating
end
model.RunService.GetPropertyChangedSignal = function(_, property)
	assert(property == "RunState")
	return state
end

local objects = {}
local ui = {
	new = function(class, owner)
		local v = {
			ClassName = class,
			Activated = event(),
			Parent = owner,
			Visible = true,
			Destroy = function(self)
				self.destroyed = true
			end,
		}
		local changed = event()
		v.GetPropertyChangedSignal = function()
			return changed
		end
		table.insert(objects, v)
		return v
	end,
}
local function find(name, class)
	for _, obj in objects do
		local ancestor = obj
		while ancestor and not ancestor.destroyed do
			ancestor = ancestor.Parent
		end
		if not ancestor and obj.ClassName == class and obj.Name == name then
			return obj
		end
	end
	error("Missing " .. class .. " " .. name)
end
local function click(name)
	find(name, "TextButton").Activated.fire()
end
local function visibleText(text)
	for _, obj in objects do
		if obj.ClassName == "TextLabel" and obj.Visible and obj.Text == text then
			local parent = obj.Parent
			while parent and not parent.destroyed and parent.Visible ~= false do
				parent = parent.Parent
			end
			if not parent then
				return true
			end
		end
	end
	return false
end

-- Drive a fake one-shot timer, keeping track of accidental duplicate schedules.
local pending
local function enqueue(f)
	assert(not pending, "more than one pending sample")
	pending = f
	return f
end
local scheduler = {
	defer = enqueue,
	delay = function(dt, f)
		assert(dt == 1)
		return enqueue(f)
	end,
	cancel = function(f)
		assert(f == pending)
		pending = nil
	end,
}
local function advance()
	local f = assert(pending, "no scheduled sample")
	pending = nil
	f()
end
local samples, resets, rebases, requested = 0, 0, 0, nil
local interrupt
local count = 1
local report = {
	side = "Client",
	status = "Live",
	hot = "Full,Tiny",
	sendRate = 0,
	receiveRate = 11320,
	msgRate = 20,
	history = { 6330, 11320 },
}
local traffic = {
	reset = function()
		resets += 1
	end,
	rebase = function()
		rebases += 1
	end,
	sample = function(fields)
		samples += 1
		requested = fields
		assert(widget.Enabled and simulating, "inactive sampler")
		report.events = table.create(count)
		for i = 1, count do
			report.events[i] = {
				name = "Arena.Full" .. i,
				settings = "Unreliable  /  compiled  /  batched",
				sendRate = 0,
				receiveRate = 11320,
				msgRate = 20,
				fields = { {
					name = "Full.mobs[].position",
					rate = 9600,
				} },
				advice = "Try quantizedVector3.",
			}
		end
		if interrupt then
			interrupt()
		end
		return report
	end,
}
local function controlsEnv()
	return {
		Instance = ui,
		Color3 = roblox.Color3,
		Enum = roblox.Enum,
		UDim = roblox.UDim,
		UDim2 = roblox.UDim2,
		Vector2 = roblox.Vector2,
	}
end
local view = load(read("plugin/TrafficView"), controlsEnv())
local env = controlsEnv()
env.plugin, env.game, env.script = plugin, model, {
	Compiler = compiler,
	TrafficView = view,
	Traffic = traffic,
}
env.require = function(v)
	return v
end
env.DockWidgetPluginGuiInfo = {
	new = function() end,
}
env.task = scheduler
load(read("plugin/Ion.server"), env)

local preview, write = find("Preview", "TextButton"), find("Write Compiled", "TextButton")
local summary = find("CompilerReport", "TextLabel")
local status = find("BuildStatus", "TextLabel")
assert(not preview.Interactable and not write.Interactable)
current = { out }
model.Selection.SelectionChanged.fire()
assert(not preview.Interactable and not write.Interactable)
current = { schema }
model.Selection.SelectionChanged.fire()
assert(preview.Interactable and not write.Interactable)
click("Preview")
assert(write.Interactable and status.Text:find("7/7"))
click("Write Compiled")
assert(not write.Interactable and summary.Text:find("Compiled is ready"))
click("Preview")
assert(not write.Interactable and summary.Text:find("up to date"))

click("WriterMode")
assert(not write.Interactable and summary.Text:find("Smaller build"))
click("Preview")
assert(write.Interactable and status.Text:find("Strict only"))
click("WriterMode")
assert(not write.Interactable)
click("Preview")
assert(not write.Interactable and status.Text:find("All writers"))
local hot = find("HotEvents", "TextBox")
local changed = hot:GetPropertyChangedSignal("Text")
hot.Text = "Missing"
changed.fire()
click("Preview")
assert(not write.Interactable and summary.Text:find("Unknown event Missing"))
hot.Text = "Tiny"
changed.fire()
click("AutoTune")
changed.fire()
assert(hot.Text == "auto" and status.Text == "Auto tuning")
click("Preview")
assert(not write.Interactable and summary.Text:find("Auto needs sample frames"))
click("AutoTune")
changed.fire()
assert(hot.Text == "Tiny")

hot.Text = "Ion | Server | Live\n--hot=Tiny,Full\nTiny | compiled"
hot:GetPropertyChangedSignal("Text").fire()
assert(hot.Text == "--hot=Tiny,Full")
changed.fire()
click("Preview")
assert(write.Interactable and summary.Text:find("compiled + sender", 1, true))
hot.Text = ""
hot:GetPropertyChangedSignal("Text").fire()
assert(not write.Interactable)
click("Traffic")
assert(not pending and samples == 0 and not model.Selection.SelectionChanged.fire)
assert(visibleText("Start Play to measure traffic."))
simulating = true
state.fire()
advance()
assert(samples == 1 and requested and visibleText("11.32 kB/s"))
assert(visibleText("Arena.Full1") and visibleText("Full.mobs[].position"))
assert(visibleText("Received  ·  20.0/s  ·  566 B/event  ·  100%"))
assert(visibleText("Try quantizedVector3."))
click("Report")
local exported = find("TrafficReport", "TextBox")
assert(exported.Visible and not visibleText("Arena.Full1") and exported.Text:find("566.0 B/event", 1, true))
assert(exported.Text:find("Full.mobs[].position", 1, true))
assert(exported.Text:find("--hot=Full,Tiny", 1, true))
local snapshot = exported.Text
advance()
assert(exported.Text == snapshot and exported.Visible)
click("Report")
assert(not exported.Visible and visibleText("Arena.Full1"))
local first = #objects
advance()
assert(#objects == first, "steady sample reallocated the view")
click("Fields on")
assert(not visibleText("Full.mobs[].position"))
advance()
assert(requested == false and #objects == first)
click("Pause")
assert(not pending and find("Pause", "TextButton").Text == "Resume")
local previous = resets
click("Reset")
assert(not pending and resets == previous + 1 and not visibleText("Arena.Full1"))
click("Pause")
click("Fields on")
advance()
assert(rebases >= 2 and visibleText("Full.mobs[].position"))
count = 13
advance()
assert(find("Show more", "TextButton").Visible and not visibleText("Arena.Full13"))
click("Show more")
assert(not find("Show more", "TextButton").Visible and visibleText("Arena.Full13"))
count = 1
advance()
assert(not visibleText("Arena.Full13") and visibleText("Arena.Full1"))
click("Compile")
assert(not pending and not preview.Interactable)
click("Traffic")
interrupt = function()
	button.Click.fire()
	enabled.fire()
end
advance()
assert(not pending and not button.active and not model.Selection.SelectionChanged.fire)
interrupt = nil
button.Click.fire()
enabled.fire()
advance()
assert(pending)
click("Report")
click("Pause")
assert(not pending and exported.Visible)
simulating = false
state.fire()
assert(not pending and model.Selection.SelectionChanged.fire)
simulating = true
state.fire()
advance()
assert(find("Pause", "TextButton").Text == "Pause")
assert(not find("TrafficReport", "TextBox").Visible)
local lastView = find("Traffic", "Frame")
plugin.Unloading.fire()
assert(not model.Selection.SelectionChanged.fire and not pending and not state.fire)
assert(lastView.destroyed)
print("Compiler UI and traffic lifecycle checks passed")

-- Live traffic sampling in the plugin.
local traffic = load(read("plugin/Traffic"), {
	game = model,
})
local source = {
	Name = "Arena",
}
local function sample(at, count, generation, fields, typesOnly, hits)
	local stats = {
		Full = {
			typesOnly = typesOnly,
			checked = not typesOnly,
			predictionHits = hits,
			sent = if hits then 20 else 0,
			sentBytes = 0,
			received = count,
			receivedBytes = count * 566,
			known = fields,
			compiled = true,
			vectors = {
				["Full.mobs[].position"] = true,
			},
			fields = {
				["Full.mobs[].position"] = count * 480,
				["Full.seq"] = count * 4,
			},
		},
	}
	return traffic._calculate("Client", {
		[source] = {
			at = at,
			generation = generation or 0,
			stats = stats,
		},
	}, fields)
end
assert(sample(1, 20, 0, true).status == "Sampling…")
local live = sample(3, 60, 0, true, true)
assert(live.events[1].settings:find("type checks", 1, true) and not live.events[1].settings:find("unchecked"))
assert(live.receiveRate == 11320 and live.msgRate == 20 and live.events[1].fields[1].rate == 9600)
assert(live.events[1].advice:find("4.80 kB/s", 1, true))
local idle = sample(4, 60, 0, true)
assert(idle.msgRate == 0 and #idle.events == 0 and idle.history[2] == 0)
assert(#sample(5, 80, 0, false).events[1].fields == 0)
assert(#sample(6, 100, 0, true).events[1].fields == 0)
assert(sample(7, 4, 1, true).status == "Sampling…")
for i = 1, 100 do
	live = sample(i + 7, 4 + i * 20, 1, true)
end
assert(#live.history == 60 and live.history[60] == 11320)
traffic.rebase()
assert(#sample(140, 9999, 1, true).history == 60)
traffic.reset()
assert(#sample(144, 10000, 1, true).history == 0)
assert(sample(145, 10000, 1, true, false, 15).events[1].settings:find("75% reused", 1, true))
do
	traffic.reset()
	local function observe(t, delta)
		local stats = {}
		for name, n in
			{
				Full = 65,
				Tiny = 15,
				Other = 15,
				Small = 5,
				Ignored = 1000,
				Long = 1000,
				Run = 1000,
			}
		do
			stats[name] = {
				sent = n * delta,
				received = 0,
				sentBytes = n * delta * 6,
				receivedBytes = 0,
				batch = true,
				direction = if name == "Ignored" then "clientToServer" else "serverToClient",
				id = if name == "Long" then 255 else 1,
				shareRepeats = name == "Run",
			}
		end
		return traffic._calculate("Server", {
			[source] = {
				at = t,
				generation = 1,
				stats = stats,
			},
		}, false)
	end
	assert(observe(1, 0).hot == "")
	assert(observe(2, 1).hot == "Full,Other")
	assert(observe(3, 1).hot == "Full,Other")
	traffic.reset()
	assert(observe(4, 1).hot == "")
end
print("Traffic deltas, reset, idle and history checks passed")

-- Check generated scalar floats and the canonical order for arrays anywhere
-- in a struct. Use nonzero offsets to exercise appends into partially full batches.
local function factory(B)
	local rows = B.array(B.struct({
		a = B.f32,
		id = B.u16,
		z = B.f64,
	}), 8)
	return {
		Middle = B.struct({
			a = B.u32,
			rows = rows,
			z = B.bool,
		}),
		Last = B.struct({
			a = B.u16,
			count = B.f32,
			rows = rows,
		}),
		Floats = B.struct({
			a = B.f32,
			z = B.f64,
		}),
		Dynamic = B.struct({
			a = rows,
			b = rows,
		}),
	}
end
local layouts = factory(S)
local code = generate(S, factory)
local bindings = load(code, {
	Vector3 = roblox.Vector3,
})
assert(bindings[layouts.Dynamic.signature] ~= nil)
for _, name in { "Middle", "Last", "Floats", "Dynamic" } do
	local base = layouts[name]
	local fast = bindings[base.signature](base)
	for n = 0, 8 do
		local rows = {}
		for i = 1, n do
			rows[i] = {
				a = i / 3,
				id = i,
				z = -i / 11,
			}
		end
		local value = if name == "Middle"
			then {
				a = 9,
				rows = rows,
				z = false,
			}
			elseif name == "Last" then {
				a = 9,
				count = 4.2,
				rows = rows,
			}
			elseif name == "Dynamic" then {
				a = rows,
				b = rows,
			}
			else {
				a = 1.2,
				z = -1.3,
			}
		local reference = S.encode(base, value)
		local width = fast.size or fast.byteCount(value, name)
		assert(width == buffer.len(reference))
		for _, writer in { fast.write, fast.writeChecked } do
			local b = buffer.create(width + 7)
			assert(writer(b, 7, value, name) == width + 7)
			assert(buffer.readstring(b, 7, width) == buffer.tostring(reference))
			local decoded, after = fast.read(b, 7)
			assert(after == width + 7 and buffer.tostring(S.encode(base, decoded)) == buffer.tostring(reference))
		end
	end
end
local floats = bindings[layouts.Floats.signature](layouts.Floats)
local forged = buffer.create(12)
buffer.writef32(forged, 0, 0 / 0)
assert(not pcall(floats.read, forged, 0))
assert(not pcall(floats.writeChecked, forged, 0, {
	a = 1e45,
	z = 1,
}, "Float"))
assert(not pcall(floats.writeChecked, forged, 0, {
	a = 0,
	z = math.huge,
}, "Float"))
print("Float and array-order code generation checks passed")

-- Primitive arrays have no row table. Fixed arrays also omit the count.
-- Check both sides of the write so a wrong prefix cannot corrupt a neighbour.
do
	local vec = roblox.Vector3.new
	local function arrayFactory(B)
		local packed = B.packedVector3(1 / 16)
		return {
			Ordered = B.struct({
				a = B.u16,
				items = B.fixedArray(packed, 3),
				z = B.u32,
			}),
			Flags = B.struct({
				items = B.fixedArray(B.bool, 2),
				z = B.i16,
			}),
			Records = B.struct({
				a = B.u8,
				items = B.fixedArray(B.struct({
					id = B.u16,
					p = packed,
				}), 2),
			}),
			Numbers = B.struct({
				a = B.bool,
				items = B.array(B.u16, 4),
				z = B.i32,
			}),
			Points = B.struct({
				items = B.array(packed, 3),
			}),
			Nested = B.struct({
				items = B.array(B.fixedArray(B.u8, 2), 4),
			}),
			Variable = B.struct({
				items = B.array(B.string(8), 2),
			}),
		}
	end
	local codecs = arrayFactory(S)
	local generated = load(generate(S, arrayFactory), {
		Vector3 = roblox.Vector3,
	})
	local function check(name, value, size)
		local plain = codecs[name]
		local fast = S.bind(plain, generated)
		assert(fast.writeChecked, name .. " should compile")
		local bytes = buffer.tostring(S.encode(plain, value))
		assert(#bytes == size and buffer.tostring(S.encode(fast, value)) == bytes)
		assert((fast.size or fast.byteCount(value, name)) == size)
		for _, write in { fast.write, fast.writeChecked } do
			local target = buffer.fromstring("START" .. string.rep("!", size) .. "END")
			assert(write(target, 5, value, name) == 5 + size)
			assert(buffer.tostring(target) == "START" .. bytes .. "END")
			local decoded, after = fast.read(target, 5)
			assert(after == 5 + size and buffer.tostring(S.encode(plain, decoded)) == bytes)
		end
		assert(not pcall(S.decode, fast, buffer.fromstring(bytes:sub(1, -2))))
		return fast
	end
	local lo, hi = vec(-64, -32, -64), vec(63.9375, 31.9375, 63.9375)
	local sample = {
		a = 513,
		items = { lo, vec(-1 / 32, 1 / 32, 0), hi },
		z = 4294967295,
	}
	local ordered = check("Ordered", sample, 18)
	local data = S.encode(ordered, sample)
	assert(buffer.readu32(data, 2) == 0 and buffer.readu32(data, 10) == 4294967295)
	assert(S.decode(ordered, data).items[2] == vec(-1 / 16, 1 / 16, 0))
	check("Flags", {
		items = { true, false },
		z = -32768,
	}, 4)
	check("Records", {
		a = 253,
		items = { {
			id = 1,
			p = lo,
		}, {
			id = 2,
			p = hi,
		} },
	}, 13)
	for n = 0, 4 do
		check("Numbers", {
			a = false,
			items = table.create(n, 65535),
			z = -1234,
		}, 7 + 2 * n)
	end
	check("Points", {
		items = {},
	}, 2)
	local points = check("Points", {
		items = sample.items,
	}, 14)
	local invalidCount = buffer.create(18)
	buffer.writeu16(invalidCount, 0, 4)
	assert(not pcall(points.read, invalidCount, 0))
	rejects(function()
		S.encode(points, {
			items = table.create(4, lo),
		})
	end, "exceeds 3")
	rejects(function()
		S.encode(ordered, {
			a = 1,
			items = { lo, hi },
			z = 2,
		})
	end, "exactly 3")
	for _, bad in { vec(-64 - 1 / 32, 0, 0), vec(0, 32 - 1 / 32, 0), vec(0, 0, 64), vec(0, 0 / 0, 0), vec(math.huge, 0, 0), false } do
		local value = {
			a = 1,
			items = { lo, hi, bad },
			z = 2,
		}
		rejects(function()
			S.encode(ordered, value, "Frame")
		end, "Frame.items[]")
		assert(not pcall(S.encode, points, {
			items = value.items,
		}))
	end
	local numbers = S.bind(codecs.Numbers, generated)
	for _, items in
		{ { -1 }, { 65536 }, { 1.25 }, { false }, {
			[2] = 1,
		}, {
			1,
			extra = 2,
		} }
	do
		assert(not pcall(S.encode, numbers, {
			a = true,
			items = items,
			z = 2,
		}))
	end
	for name, items in
		{
			Nested = { { 1, 2 }, { 3, 4 } },
			Variable = { "red", "blue" },
		}
	do
		local plain = codecs[name]
		local bound = S.bind(plain, generated)
		assert(generated[plain.signature] ~= nil and bound ~= plain)
		local bytes = S.encode(bound, {
			items = items,
		})
		assert(buffer.tostring(bytes) == buffer.tostring(S.encode(plain, {
			items = items,
		})))
		assert(buffer.tostring(S.encode(plain, S.decode(bound, bytes))) == buffer.tostring(bytes))
	end
end
print("Primitive arrays, fixed layouts, packed vectors and fallback checks passed")

do
	local function factory(B)
		return {
			Picked = B.struct({
				a = B.u16,
				rows = B.shortArray(B.pick({
					id = B.u16,
					active = B.bool,
				}), 255),
				z = B.u8,
			}),
			Root = B.pick({
				value = B.u16,
			}),
		}
	end
	local source, report = analyze(S, generate, factory)
	local generated = load(source, {
		Vector3 = roblox.Vector3,
	})
	local summary, count = report(generated)
	assert(count == 2 and summary:find("up to 769 B", 1, true))
	local codecs = factory(S)
	local fast = S.bind(codecs.Picked, generated)
	assert(fast.projects and fast.writeChecked)
	local row = {
		id = 65535,
		active = false,
		ignored = "local",
	}
	row.cycle = row
	for _, n in { 0, 1, 255 } do
		local value = {
			a = 13,
			rows = table.create(n, row),
			z = 42,
		}
		local bytes = S.encode(fast, value)
		assert(buffer.len(bytes) == 4 + 3 * n and buffer.readu8(bytes, 2) == n)
		assert(buffer.tostring(bytes) == buffer.tostring(S.encode(codecs.Picked, value)))
		local out = S.decode(fast, bytes)
		assert(#out.rows == n and out.a == 13 and out.z == 42)
		if n > 0 then
			assert(out.rows[n].id == 65535 and out.rows[n].active == false and not out.rows[n].ignored)
		end
	end
	assert(not pcall(S.shortArray, S.u8, 256))
	assert(not pcall(S.encode, S.struct({
		id = S.u16,
		active = S.bool,
	}), row))
	for _, rows in
		{ table.create(256, row), {
			[2] = row,
		}, {
			row,
			x = 1,
		}, { {
			active = true,
		} }, { {
			id = -1,
			active = true,
		} }, { {
			id = 0 / 0,
			active = true,
		} }, { {
			id = 65536,
			active = true,
		} }, { setmetatable({
			active = true,
		}, {
			__index = {
				id = 1,
			},
		}) } }
	do
		for _, codec in { fast, codecs.Picked } do
			assert(not pcall(S.encode, codec, {
				a = 0,
				rows = rows,
				z = 0,
			}))
		end
	end
	for _, codec in { S.shortArray(S.u8, 1), S.shortArray(S.u8, 3) } do
		assert(not pcall(S.decode, codec, buffer.fromstring(string.char(2, 42))))
	end
	assert(not pcall(S.decode, S.shortArray(S.u8, 1), buffer.fromstring(string.char(2, 42, 43))))
	local root = S.bind(codecs.Root, generated)
	assert(root.projects and S.decode(root, S.encode(root, {
		value = 12,
		ignored = true,
	})).value == 12)
	assert(not pcall(S.encode, root, {
		value = 1.2,
	}))
end
print("Projected records and short counts passed")
do
	local function wide(B)
		local row = B.struct({
			a = B.u8,
			b = B.u8,
			c = B.u8,
			d = B.u8,
			e = B.bool,
			f = B.u16,
		})
		return {
			Rows = B.struct({
				rows = B.array(row, 10),
			}),
			Single = row,
		}
	end
	local codecs = wide(S)
	local generated = load(generate(S, wide))
	for _, name in { "Rows", "Single" } do
		local c = S.bind(codecs[name], generated)
		local function payload(r)
			return if name == "Rows"
				then {
					rows = { r },
				}
				else r
		end
		local good = payload({
			a = 1,
			b = 2,
			c = 3,
			d = 4,
			e = false,
			f = 6,
		})
		assert(buffer.tostring(S.encode(c, good)) == buffer.tostring(S.encode(codecs[name], good)))
		for _, row in
			{ {
				a = 1,
				b = 2,
				c = 3,
				d = 4,
				e = false,
				f = 6,
				x = 0,
			}, {
				a = 1,
				b = 2,
				c = 3,
				d = 4,
				e = false,
				x = 6,
			}, {
				a = 1,
				b = 2,
				c = 3,
				d = 4,
				e = false,
				f = -1,
			}, setmetatable({
				a = 1,
				b = 2,
				c = 3,
				d = 4,
				e = false,
				x = 6,
			}, {
				__index = {
					f = 6,
				},
			}) }
		do
			assert(not pcall(S.encode, c, payload(row)))
		end
	end
end
print("Strict-only builds and wide record checks passed")
-- Compare every prediction against a fresh canonical encoding, including
-- failed writes and mutations of the same object after the predictor warms.
do
	local N = load(read("src/Network"))
	local function shapes(B)
		return {
			Closed = B.struct({
				seq = B.u32,
				rows = B.array(B.struct({
					id = B.u8,
					flag = B.bool,
				}), 40),
			}),
			Picked = B.pick({
				rows = B.shortArray(B.pick({
					id = B.u16,
				}), 40),
			}),
			Flags = B.struct({
				rows = B.fixedArray(B.bool, 4),
			}),
			Float = B.struct({
				rows = B.array(B.f32, 40),
			}),
		}
	end
	local codecs = shapes(S)
	for _, lean in { false, true } do
		local bindings = load(generate(S, shapes, lean))
		assert(not S.bind(codecs.Float, bindings).samePayload)
		for name, codec in codecs do
			if name == "Float" then
				continue
			end
			local schema = {
				Data = N.event(1, codec, {
					direction = "clientToServer",
				}),
			}
			local opts = {
				batch = true,
				compiled = bindings,
				shareRepeats = true,
				sync = true,
			}
			local frames, actual, expected = {}, {}, {}
			local deliver
			local function peer(server)
				return N.create("Feedback", schema, opts, function(_, _, _, receive)
					if server then
						deliver = receive
					end
					return {
						server = server,
						send = function(_, b)
							table.insert(frames, b)
						end,
					}
				end)
			end
			local tx, rx = peer(false), peer(true)
			rx.Data:OnServer(function(_, v)
				table.insert(actual, buffer.tostring(S.encode(codec, v)))
			end)
			local v = if name == "Flags"
				then {
					rows = { true, false, true, false },
				}
				elseif name == "Picked" then {
					rows = { {
						id = 1,
						localData = true,
					} },
				}
				else {
					rows = { {
						id = 1,
						flag = false,
					} },
					seq = 1,
				}
			local function send(count)
				for _ = 1, count do
					table.insert(expected, buffer.tostring(S.encode(codec, v)))
					tx.Data:Fire(v)
				end
				tx:Flush()
			end
			send(16)
			assert(tx:Stats().Data.predictionHits == 13)
			if name == "Closed" then
				v.rows[1].extra = true
				assert(not pcall(tx.Data.Fire, tx.Data, v))
				v.rows[1].extra = nil
				send(12)
				v.rows[1].id = 256
				assert(not pcall(tx.Data.Fire, tx.Data, v))
				v.rows[1].id = 7
				send(12)
				v.seq = 2
				send(12)
				v.rows[2] = {
					id = 1,
					flag = true,
				}
				send(12)
				v.rows[2].flag = nil
				assert(not pcall(tx.Data.Fire, tx.Data, v))
				v.rows[2] = nil
			elseif name == "Picked" then
				v.rows[1].localData = v
				send(3)
				assert(tx:Stats().Data.predictionHits == 16)
				v.rows[1].id = 7
			else
				v.rows[4] = true
			end
			send(16)
			assert(tx:Stats().Data.predictionMisses > 0)
			v.rows.extra = true
			assert(not pcall(tx.Data.Fire, tx.Data, v))
			v.rows.extra = nil
			for i = 1, 80 do
				if name == "Flags" then
					v.rows[4] = i % 2 == 0
				else
					v.rows[1].id = i
				end
				send(3)
			end
			local before = tx:Stats().Data.predictionHits
			send(48)
			assert(tx:Stats().Data.predictionHits >= before + 16, "failed to recover after backoff")
			for _, b in frames do
				deliver("Kai", b, false)
			end
			assert(#actual == #expected)
			for i, bytes in expected do
				assert(actual[i] == bytes, name .. " mismatch at " .. i)
			end
			tx:ResetStats()
			assert(tx:Stats().Data.predictionHits == 0 and tx:Stats().Data.predictionMisses == 0)
		end
	end
end
print("Adaptive repeat validation, mutation, cold misses and delivery passed")

do
	local N = load(read("src/Network"))
	local function shapes(B)
		return {
			Flags = B.struct({
				rows = B.array(B.bool, 1000),
			}),
			Counts = B.struct({
				rows = B.array(B.u16, 1000),
			}),
			Closed = B.struct({
				rows = B.array(B.struct({
					a = B.u8,
					b = B.bool,
				}), 100),
			}),
		}
	end
	local bindings = load(generate(S, shapes))
	for name, codec in shapes(S) do
		local c = S.bind(codec, bindings)
		local function check(rows, expected)
			local v = {
				rows = rows,
			}
			local prior = S.decode(c, S.encode(c, v))
			local uniform = if c.uniformValue then c.uniformValue(prior) else nil
			assert(uniform == expected)
			local function matches()
				return c.samePayload(v, prior, uniform)
			end
			assert(matches())
			for _, key in { false, 0, #rows + 2, "extra" } do
				rows[key] = false
				assert(not matches())
				rows[key] = nil
			end
			setmetatable(rows, {
				__len = function()
					return #prior.rows
				end,
			})
			assert(not matches())
			setmetatable(rows, nil)
			if #rows == 0 then
				return
			end
			local saved = rows[2]
			rows[2] = nil
			assert(not matches())
			rows[2] = saved
			if name == "Closed" then
				rows[1].a = nil
				rows[2].extra = 1
			else
				rows[#rows] = if name == "Flags" then not rows[#rows] else 7
			end
			assert(not matches())
		end
		check({}, nil)
		if name == "Closed" then
			check({ {
				a = 1,
				b = false,
			}, {
				a = 2,
				b = true,
			}, {
				a = 3,
				b = false,
			} }, nil)
			continue
		end
		if name == "Flags" then
			check({ false, false, false }, false)
			check({ true, true, true }, true)
			check({ true, false, true }, nil)
		else
			check({ 0, 0, 0 }, 0)
			check({ 0, 1, 0 }, nil)
		end
		local frames = {}
		local tx = N.create("Limits", {
			Data = N.event(1, codec, {
				direction = "clientToServer",
			}),
		}, {
			batch = true,
			compiled = bindings,
			shareRepeats = true,
			sync = true,
		}, function()
			return {
				server = false,
				send = function(_, b)
					table.insert(frames, b)
				end,
			}
		end)
		local v = {
			rows = table.create(1000, if name == "Flags" then false else 0),
		}
		local limit = math.min(1024, math.floor(1048576 / (1 + buffer.len(S.encode(c, v)))))
		for _ = 1, limit + 1 do
			tx.Data:Fire(v)
		end
		tx:Flush()
		assert(#frames == 2 and buffer.readu16(frames[1], 1) == limit)
		assert(buffer.readu8(frames[2], 0) == 1)
	end
end
print("Dense arrays, uniform predictions and repeat bounds passed")

do
	local N = load(read("src/Network"))
	simulating = false
	schema.Draft = schema.Source
	local factory = load(schema.Source)
	local records = factory(S)
	local function compare(lean, trust, checks)
		local plan = compiler.preview(schema, lean, "--hot=Full,Tiny,Indexed")
		local bindings = load(plan.source, {
			Vector3 = roblox.Vector3,
		})
		assert(not S.bind(records.Compact, bindings).bindChecked)
		local function event(id, c)
			return N.event(id, c, {
				direction = "serverToClient",
				serverChecks = checks,
			})
		end
		local sent = {}
		local net = N.create("Profiled", {
			Tiny = event(1, records.Tiny),
			Full = event(2, records.Full),
			Indexed = event(3, records.Indexed),
			Extended = event(255, records.Tiny),
			Cold = event(4, records.Compact),
		}, {
			compiled = bindings,
			batch = true,
			trustedSend = trust,
		}, function()
			return {
				server = true,
				isPlayer = function(v)
					return v == "Kai"
				end,
				close = function() end,
				send = function(_, b)
					table.insert(sent, buffer.tostring(b))
				end,
			}
		end)
		for _, e in net:Describe().events do
			assert(e.specialized == (e.id <= 3))
		end
		local v = {
			seq = 17,
			flag = true,
		}
		local frame = {
			seq = 2,
			mobs = { {
				id = 12,
				position = roblox.Vector3.new(1, 2, 3),
			} },
		}
		local slots = {
			seq = 7,
			positions = table.create(40, roblox.Vector3.new(3, 4, 5)),
		}
		local tiny = string.char(1) .. buffer.tostring(S.encode(records.Tiny, v))
		local full = string.char(2) .. buffer.tostring(S.encode(records.Full, frame))
		local indexed = string.char(3) .. buffer.tostring(S.encode(records.Indexed, slots))
		assert(not pcall(net.Tiny.FireClient, net.Full, "Kai", v))
		assert(not pcall(net.Tiny.FireClient, net.Tiny, "Absent", v))
		net.Tiny:FireClient("Kai", v)
		assert(not pcall(net.Full.FireClient, net.Full, "Kai", {
			seq = 1,
			mobs = table.create(41, frame.mobs[1]),
		}))
		if lean or checks == "strict" or not trust then
			assert(not pcall(net.Tiny.FireClient, net.Tiny, "Kai", {
				seq = -1,
				flag = true,
			}))
		end
		if checks == "types" then
			assert(not pcall(net.Tiny.FireClient, net.Tiny, "Kai", {
				seq = false,
				flag = true,
			}))
		end
		net.Full:FireClient("Kai", frame)
		net.Indexed:FireClient("Kai", slots)
		assert(not pcall(net.Tiny.FireClientMany, net.Tiny, "Kai", {
			v,
			extra = 1,
		}))
		net.Tiny:FireClientMany("Kai", { v, v })
		net:Flush()
		assert(#sent == 1 and sent[1] == tiny .. full .. indexed .. tiny .. tiny)
		assert(net:Stats().Tiny.sent == 3 and net:Stats().Full.sent == 1)
		net:ResetStats()
		net.Tiny:FireClient("Kai", v)
		net:Flush()
		assert(net:Stats().Tiny.sent == 1 and sent[2] == tiny)
		net:Destroy()
		assert(not pcall(net.Tiny.FireClient, net.Tiny, "Kai", v))
	end
	compare(false, false, nil)
	compare(false, true, nil)
	compare(false, true, "types")
	compare(true, true, nil)
	compare(false, true, "strict")
end
print("Profiled queue writers, strict fallback, bulk rollback and counter reset passed")

do
	local N = load(read("src/Network"))
	local function shapes(B)
		local row = B.struct({
			a = B.u8,
			b = B.u8,
			c = B.u8,
			d = B.u8,
			e = B.u8,
			f = B.u8,
			g = B.u8,
		})
		return {
			Row = row,
			Snap = B.struct({
				a = B.u8,
				rows = B.shortArray(row, 150),
				z = B.u8,
			}),
			Keys = B.struct({
				["end"] = B.u8,
				["local"] = B.u8,
				["function"] = B.u8,
				continueField = B.u8,
			}),
			KeywordArray = B.struct({
				["repeat"] = B.array(B.bool, 5),
			}),
		}
	end
	local normal = shapes(S)
	local generated = load(generate(S, shapes, false, {
		Snap = true,
		Row = true,
		Keys = true,
	}))
	local function verify(name, v)
		local plain = normal[name]
		local codec = S.bind(plain, generated)
		local ref = buffer.tostring(S.encode(plain, v))
		local b = buffer.fromstring("A" .. string.rep("!", #ref) .. "Z")
		assert(codec.write(b, 1, v) == 1 + #ref)
		assert(buffer.tostring(b) == "A" .. ref .. "Z")
		local decoded, after = codec.read(b, 1)
		assert(after == 1 + #ref and buffer.tostring(S.encode(plain, decoded)) == ref)
		return ref
	end
	verify("Keys", {
		["end"] = 255,
		["local"] = 0,
		["function"] = 128,
		continueField = 254,
	})
	verify("KeywordArray", {
		["repeat"] = { true, false },
	})
	for i = 0, 255 do
		verify("Row", {
			a = i,
			b = 255 - i,
			c = i,
			d = 255,
			e = 0,
			f = i,
			g = 255,
		})
	end
	local row = {
		a = 255,
		b = 255,
		c = 255,
		d = 255,
		e = 255,
		f = 255,
		g = 255,
	}
	local packed = S.bind(normal.Row, generated)
	for _, bad in { -1, 256, 1.5, math.huge, 0 / 0, "1", false } do
		local invalid = table.clone(row)
		invalid.c = bad
		assert(not pcall(S.encode, packed, invalid))
	end
	local wrapped = table.clone(row)
	wrapped.a, wrapped.b = 256, 7
	local typed = buffer.create(7)
	packed.writeTypes(typed, 0, wrapped)
	assert(buffer.readu8(typed, 0) == 0 and buffer.readu8(typed, 1) == 7)
	local payload = {
		a = 31,
		rows = table.create(100, row),
		z = 93,
	}
	local expected = string.char(1) .. verify("Snap", payload)
	local small = {
		a = 17,
		rows = {},
		z = 99,
	}
	local short = string.char(1) .. verify("Snap", small)
	local one = string.char(2) .. verify("Row", row)
	for _, trusted in { false, true } do
		local sent, wakes = {}, 0
		local opts = {
			batch = true,
			compiled = generated,
			trustedSend = trusted,
		}
		local spec = {
			direction = "serverToClient",
			unreliable = true,
		}
		local net = N.create(
			"Frame",
			{
				Snap = N.event(1, normal.Snap, spec),
				Row = N.event(2, normal.Row, spec),
			},
			opts,
			function()
				return {
					server = true,
					isPlayer = function()
						return true
					end,
					wake = function()
						wakes += 1
					end,
					send = function(_, b, lossy)
						assert(lossy)
						table.insert(sent, b)
					end,
				}
			end
		)
		net.Snap:FireClient("A", small)
		net:Flush()
		assert(wakes == 1 and buffer.tostring(sent[1]) == short)
		net.Snap:FireClient("A", payload)
		net.Row:FireClientMany("A", { row, row })
		net.Snap:FireClient("A", payload)
		net:Flush()
		assert(buffer.tostring(sent[2]) == expected .. one .. one and buffer.tostring(sent[3]) == expected)
		assert(not pcall(net.Snap.FireClient, net.Snap, "A", {
			a = 1,
			rows = table.create(150, row),
			z = 1,
		}))
		net:Flush()
		assert(#sent == 3 and buffer.tostring(sent[1]) == short)
		assert(net:Stats().Snap.sent == 3)
		assert(wakes == 3 and not pcall(net.Snap.FireClient, net.Snap, "A", {
			a = 1,
			rows = table.create(151, row),
			z = 1,
		}))
	end
end
print("Packed byte writes, decoded record keys, queue growth and rollover passed")

do
	local N = load(read("src/Network"))
	local records = load(read("tests/fixtures/Schema"))(S)
	local compiled = load(read("tests/fixtures/Compiled"), {
		Vector3 = roblox.Vector3,
	})
	local function peer(server, mode, trust, adaptive)
		local frames, deliver, wire = {}
		local net = N.create("Groups", {
			Tick = N.event(1, records.Tiny, {
				direction = "serverToClient",
			}),
			Mode = N.event(2, records.Mode, {
				direction = "serverToClient",
			}),
		}, {
			compiled = compiled,
			trustedSend = trust,
			sync = true,
			fusion = mode,
			batch = adaptive,
			adaptive = adaptive,
		}, function(_, sig, _, receive)
			wire = sig
			deliver = function(b)
				receive(nil, b, false)
			end
			return {
				server = server,
				isPlayer = function()
					return true
				end,
				send = function(_, b)
					table.insert(frames, b)
				end,
				close = function() end,
			}
		end)
		return net, frames, deliver, wire
	end
	local values = {}
	for i = 1, 100 do
		values[i] = {
			flag = i % 2 == 0,
			seq = i + 100,
		}
	end
	for _, mode in { "dense", "predict" } do
		for _, trust in { true, false } do
			local tx, frames, _, wire = peer(true, mode, trust)
			local rx, _, deliver, clientWire = peer(false, mode, false)
			assert(wire == clientWire)
			local seen = {}
			local stream = rx.Tick:OnClientFields(function(flag, seq)
				table.insert(seen, {
					flag = flag,
					seq = seq,
				})
			end)
			tx.Tick:FireClientMany(1, values)
			local b = frames[1]
			local pred = trust and mode == "predict"
			assert(buffer.len(b) == (if pred then 108 else 504))
			deliver(buffer.fromstring(buffer.readstring(b, 0, buffer.len(b) - 1)))
			local bad = buffer.fromstring(buffer.tostring(b))
			buffer.writeu8(bad, if pred then 107 else 499, 2)
			deliver(bad)
			if pred then
				bad = buffer.fromstring(buffer.tostring(b))
				buffer.writeu32(bad, 4, 4294967295)
				deliver(bad)
			end
			assert(#seen == 0 and rx:Stats().Tick.received == 0)
			deliver(b)
			assert(#seen == 100)
			for j, v in values do
				assert(seen[j].flag == v.flag and seen[j].seq == v.seq)
			end
			stream:Disconnect()
			local normal = {}
			rx.Tick:OnClient(function(v)
				table.insert(normal, v)
			end)
			deliver(b)
			for j, v in values do
				assert(normal[j].flag == v.flag and normal[j].seq == v.seq)
			end
			values[100].seq = 0
			tx.Tick:FireClientMany(1, values)
			assert(buffer.len(frames[2]) == 504)
			deliver(frames[2])
			assert(#normal == 200 and normal[200].seq == 0)
			values[100].seq = 200
			local invalid = table.clone(values)
			invalid.extra = true
			assert(not pcall(tx.Tick.FireClientMany, tx.Tick, 1, invalid))
			if not trust then
				invalid.extra = nil
				invalid[100] = {
					seq = -1,
					flag = true,
				}
				assert(not pcall(tx.Tick.FireClientMany, tx.Tick, 1, invalid))
			end
			assert(#frames == 2 and tx:Stats().Tick.sent == 200)
		end
	end
	local tx, frames = peer(true, nil, true, true)
	local rx, _, deliver = peer(false, nil, false, true)
	local seen = {}
	rx.Tick:OnClientFields(function(flag, seq)
		table.insert(seen, seq)
	end)
	rx.Mode:OnClient(function(v)
		table.insert(seen, v.mode)
	end)
	tx.Tick:FireClient(1, values[1])
	tx:Flush()
	tx.Tick:FireClient(1, values[2])
	tx.Mode:FireClient(1, {
		mode = 9,
	})
	tx.Tick:FireClient(1, values[3])
	tx:Flush()
	deliver(frames[1])
	deliver(frames[2])
	assert(table.concat(seen, ",") == "101,102,9,103")
	tx.Tick:FireClientMany(1, values)
	tx:Flush()
	buffer.writeu8(frames[3], 595, 3)
	deliver(frames[3])
	assert(#seen == 4)
end
print("Prediction fallback, dense frames, atomic field delivery and queue promotion passed")

do
	local function factory(B)
		return {
			Flags = B.struct({
				rows = B.array(B.bool, 35),
			}),
		}
	end
	local codec = factory(S).Flags
	local fast = load(generate(S, factory), {})[codec.signature](codec)
	for n = 0, 35 do
		local rows = {}
		for i = 1, n do
			rows[i] = i % 3 == 0
		end
		local b = S.encode(codec, {
			rows = rows,
		})
		local decoded = S.decode(fast, b).rows
		assert(#decoded == n)
		for i = 1, n do
			assert(decoded[i] == rows[i])
			buffer.writeu8(b, i + 1, if i % 2 == 0 then 2 else 255)
			assert(not pcall(S.decode, fast, b))
			buffer.writeu8(b, i + 1, if rows[i] then 1 else 0)
		end
	end
end
print("Boolean array lengths, tails and invalid bytes passed")

do
	local function factory(B)
		return {
			Entities = B.struct({
				rows = B.shortArray(B.struct({
					x = B.u16,
					active = B.bool,
				}), 100),
			}),
		}
	end
	local compiled = load(
		generate(S, factory, false, {
			Entities = true,
		}),
		{}
	)
	local N = load(read("src/Network"), {})
	local event = N.event(1, factory(S).Entities, {
		direction = "serverToClient",
	})
	local function peer(server)
		local frames, deliver = {}, nil
		local net = N.create("Columns", {
			Entities = event,
		}, {
			compiled = compiled,
			trustedSend = server,
		}, function(_, _, _, receive)
			deliver = function(data)
				receive(nil, data, false)
			end
			return {
				server = server,
				isPlayer = function()
					return true
				end,
				send = function(_, b)
					table.insert(frames, b)
				end,
				dispatch = function(cb, v)
					cb(v)
				end,
			}
		end)
		return net, frames, deliver
	end
	local tx, out = peer(true)
	local rx, _, deliver = peer(false)
	local seen = {}
	local conn = rx.Entities:OnClientColumns(function(v)
		table.insert(seen, v.rows)
	end)
	local rows = {}
	for i = 1, 100 do
		rows[i] = {
			x = i,
			active = i % 2 == 0,
		}
	end
	tx.Entities:FireClient(1, {
		rows = rows,
	})
	local b = out[1]
	local bad = buffer.fromstring(buffer.tostring(b))
	buffer.writeu8(bad, 299, 2)
	deliver(bad)
	assert(#seen == 0)
	deliver(b)
	assert(#seen == 1 and seen[1].x[100] == 100 and seen[1].active[99] == false)
	local normal = {}
	rx.Entities:OnClient(function(v)
		table.insert(normal, v)
	end)
	deliver(buffer.fromstring(buffer.tostring(b) .. buffer.tostring(b)))
	assert(#seen == 3 and #normal == 2 and normal[1].rows[2].x == seen[2].x[2])
	seen[2].x[2] = 0
	assert(seen[3].x[2] == 2 and normal[1].rows[2].x == 2)
	conn:Disconnect()
	deliver(b)
	assert(#normal == 3 and #seen == 3)
end
print("Column delivery, mixed fallback and invalid rows passed")
