-- Cross-platform entry point. tools/bundleCLI embeds the same repository modules
-- for standalone builds, where Lune cannot resolve filesystem requires.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local task = require("@lune/task")
local stdio = require("@lune/stdio")
local Vector3 = require("@lune/roblox").Vector3
local embedded = nil -- BUNDLE
local function evaluate(source, name)
	return luau.load(source, {
		debugName = name,
		environment = {
			Vector3 = Vector3,
		},
		injectGlobals = true,
	})()
end
local function dependency(path)
	if embedded then
		return evaluate(assert(embedded[path]), path)
	end
	return require(path)
end

local Profile = dependency("../plugin/Profile")
local usage = [=[Ion | Luau schema compiler
  ion init    [Schema.luau]                     Create a sample schema and compile it
  ion compile [Schema.luau] [-o Compiled.luau]  Generate a sibling ModuleScript
  ion watch   [Schema.luau] [-o Compiled.luau]  Compile now and on save
  ion check   [Schema.luau] [-o Compiled.luau]  Exit 1 for missing or stale output
  ion preview [Schema.luau]                     Show codec coverage without writing

  --hot=Tick,Move    Specialize named senders
  --auto             Tune on sample frames. Check reuses the saved decisions.
  --strict-only      Generate strict writers only
  -o, --output PATH  Set the output path (relative to the working directory)
  -h, --help         Show this help

Only compile trusted, self-contained schema factories. Watch monitors the input file.
]=]
local starter = [=[--!strict
return function(S: any)
    local events = {
        Tick = S.struct({seq = S.u32, flag = S.bool}),
    }
    -- Both the CLI and Studio plugin can tune from these synthetic samples.
    if not game or not game:GetService("RunService"):IsRunning() then
        local frame = table.create(100)
        for i=1,100 do frame[i] = {seq=i, flag=i%2==0} end
        return events, nil, {Tick=frame}
    end
    return events
end
]=]
local function parse(args)
	local mode = args[1]
	if not mode or mode == "--help" or mode == "-h" or mode == "help" then
		return
	end
	assert(({
		init = true,
		compile = true,
		check = true,
		watch = true,
		preview = true,
	})[mode], "Unknown command " .. mode .. ". See ion --help.")
	local o = {
		mode = mode,
		hot = {},
	}
	local i = 2
	while i <= #args do
		local arg = args[i]
		if arg == "-h" or arg == "--help" then
			return
		elseif arg == "--strict-only" then
			o.strict = true
		elseif arg == "--auto" then
			o.auto = true
		elseif arg:sub(1, 6) == "--hot=" then
			for name in Profile.parse(arg) do
				o.hot[name] = true
			end
		elseif arg == "-o" or arg == "--output" then
			i += 1
			assert(not o.output and args[i] and args[i] ~= "" and not args[i]:match("^%-"), "Supply one output path after " .. arg)
			o.output = args[i]
		elseif arg:sub(1, 1) == "-" then
			error("Unknown option " .. arg, 0)
		else
			assert(not o.input, "Expected one schema path. Use -o for the output.")
			o.input = arg
		end
		i += 1
	end
	assert(not (o.auto and next(o.hot)), "Choose --auto or --hot, not both.")
	o.input = o.input or "Schema.luau"
	o.output = o.output or (o.input:match("^(.*[/\\])") or "") .. "Compiled.luau"
	local function key(path)
		local full = path:gsub("\\", "/")
		if not full:match("^/") and not full:match("^%a:/") then
			full = process.cwd:gsub("\\", "/") .. full
		end
		local parts = {}
		for part in full:gmatch("[^/]+") do
			if part == ".." then
				table.remove(parts)
			elseif part ~= "." then
				table.insert(parts, part)
			end
		end
		local canonical = table.concat(parts, "/")
		return if process.os == "windows" then canonical:lower() else canonical
	end
	assert(key(o.input) ~= key(o.output), "Use separate schema and output files.")
	return o
end

local function read(path)
	return (fs.readFile(path):gsub("\r\n", "\n"))
end
local function publish(path, source, old)
	if old == source then
		print("Up to date  " .. path)
		return
	end
	assert(not old or Profile.isGenerated(old), "Refusing to overwrite a non-Ion file at " .. path)
	local temp = path .. ".ion-" .. tostring(math.random(1, 1000000000)) .. ".tmp"
	assert(not fs.isFile(temp), "Temporary file already exists")
	local ok, err = pcall(function()
		fs.writeFile(temp, source)
		if old then
			assert(read(path) == old, "Output changed while compiling. Retry.")
		end
		fs.move(temp, path, old ~= nil)
	end)
	if not ok then
		if fs.isFile(temp) then
			fs.removeFile(temp)
		end
		error(err, 0)
	end
	print("Generated   " .. path)
end

local function diagnostic(err)
	local message = tostring(err):gsub("^STANDALONE:%d+: ", "")
	stdio.ewrite("ion: " .. message .. "\n")
end

local function main()
	local o = parse(process.args)
	if not o then
		print(usage)
		return
	end
	local S = dependency("../src/Serializer")
	local generate = dependency("./generator")
	local analyze = dependency("../plugin/Analyze")
	if o.mode == "init" then
		assert(not fs.isFile(o.input) and not fs.isFile(o.output) and not fs.isDir(o.input) and not fs.isDir(o.output), "Init requires new schema and output paths.")
		fs.writeFile(o.input, starter)
		print("Created     " .. o.input)
	end
	local function compile(text)
		local factory = evaluate(text:gsub("^\239\187\191", ""), o.input)
		assert(type(factory) == "function", "Schema must return a function that accepts Serializer.")
		assert(not fs.isDir(o.output), "Expected an output file, got a directory: " .. o.output)
		local old = if fs.isFile(o.output) then read(o.output) else nil
		if o.mode == "check" and not old then
			error("Missing " .. o.output, 0)
		end
		local hot = o.hot
		if o.auto then
			if o.mode == "check" then
				hot = Profile.restore(old)
			else
				local records, _, samples = factory(S)
				local all = {}
				for name in records do
					all[name] = true
				end
				local function build(hints)
					return evaluate(generate(S, factory, o.strict, hints), "Ion candidate")
				end
				local auto = dependency("../plugin/Autotune")
				local report
				hot, report = auto(dependency("../src/Network"), dependency("./tune"), records, samples, build(nil), build(all))
				print(report)
			end
		end
		local source, report = analyze(S, generate, factory, o.strict, hot)
		local bindings = evaluate(source, o.output)
		local summary, count, total = report(bindings)
		if o.auto then
			source ..= Profile.encode(hot) .. "\n"
		end
		if o.mode == "preview" then
			local status = if old == source then "Up to date" elseif not old then "New output" elseif Profile.isGenerated(old) then "Update" else "Blocked: not generated by Ion"
			print(status .. "  " .. o.output)
			print((if o.strict then "Strict only" else "All writers") .. " · " .. #source .. " B source")
			print(summary)
		elseif o.mode == "check" then
			if old ~= source then
				error("Stale " .. o.output .. ". Recompile with the same options.", 0)
			end
			print("Verified    " .. o.output)
		else
			if count == 0 then
				print("No specialized layouts. All events use standard codecs.")
			end
			publish(o.output, source, old)
			print(string.format("%d/%d compiled · %d B source", count, total, #source))
		end
	end
	if o.mode ~= "watch" then
		if not fs.isFile(o.input) then
			error("Missing " .. o.input)
		end
		compile(read(o.input))
		return
	end
	print("Watching    " .. o.input .. " (Ctrl+C to stop)")
	local previous
	while true do
		local ok, source = pcall(read, o.input)
		if source ~= previous then
			previous = source
			if ok then
				local built, err = pcall(compile, source)
				if not built then
					diagnostic(err)
				end
			else
				stdio.ewrite("ion: waiting for " .. o.input .. "\n")
			end
		end
		task.wait(0.25)
	end
end
local ok, err = pcall(main)
if not ok then
	diagnostic(err)
	process.exit(1)
end
