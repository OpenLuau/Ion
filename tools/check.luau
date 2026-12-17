--!strict
-- Portable Ion v0.2 test runner (Lune).
-- Run with: lune run tools/check
-- Or run individual suites with Luau: luau --codegen -O2 tests/runtime_check.luau

local fs = require("@lune/fs")
local process = require("@lune/process")

local requireTypes = process.env.CI == "true" or process.env.CI == "1"
for _, arg in process.args do
	if arg == "--require-types" then
		requireTypes = true
	elseif arg ~= "--" then
		error(`Unknown argument for tools/check.luau: {arg}`, 0)
	end
end

local function run(program: string, args: { string }): string
	local res = process.exec(program, args)
	if #res.stdout > 0 then
		print(res.stdout)
	end
	if #res.stderr > 0 then
		warn(res.stderr)
	end
	assert(res.ok, `{program} {table.concat(args, " ")} failed with code {res.code}`)
	return res.stdout
end

local function runQuiet(program: string, args: { string }): string
	local res = process.exec(program, args)
	if not res.ok then
		if #res.stdout > 0 then
			print(res.stdout)
		end
		if #res.stderr > 0 then
			warn(res.stderr)
		end
		error(`{program} {table.concat(args, " ")} failed with code {res.code}`, 0)
	end
	return res.stdout
end

local function hasTool(program: string, args: { string }): boolean
	local ok, res = pcall(process.exec, program, args)
	return ok and (res :: any).ok == true
end

local function findGlobalTypes(): string?
	local envDefs = process.env.LUAU_LSP_DEFS
	if envDefs ~= nil and #envDefs > 0 and fs.isFile(envDefs) then
		return envDefs
	end
	if fs.isFile("globalTypes.d.luau") then
		return "globalTypes.d.luau"
	end
	local home = process.env.HOME
	if home == nil or #home == 0 then
		return nil
	end
	local sertRoot = `{home}/.cache/sert/luau-lsp`
	if fs.isDir(sertRoot) then
		local entries = fs.readDir(sertRoot)
		table.sort(entries)
		for i = #entries, 1, -1 do
			local candidate = `{sertRoot}/{entries[i]}/globalTypes.d.luau`
			if fs.isFile(candidate) then
				return candidate
			end
		end
	end
	local zedDefs = `{home}/.local/share/zed/extensions/work/luau/globalTypes.RobloxScriptSecurity.d.luau`
	if fs.isFile(zedDefs) then
		return zedDefs
	end
	return nil
end

run("luau", { "-O2", "tests/runtime_check.luau" })
run("luau", { "--codegen", "-O2", "tests/runtime_check.luau" })

-- Generate AOT modules silently and verify 100% bit-for-bit wire parity against runtime
local aotSrc = runQuiet("luau", { "--codegen", "-O2", "tests/aot_parity.luau", "-a", "--emit-net" })
local deltaSrc = runQuiet("luau", { "--codegen", "-O2", "tests/aot_parity.luau", "-a", "--emit-delta" })
local bigSrc = runQuiet("luau", { "--codegen", "-O2", "tests/aot_parity.luau", "-a", "--emit-big" })
local tmpPath = "bench/.cache/gen/aot_parity_tmp.luau"
local deltaTmpPath = "bench/.cache/gen/aot_parity_delta_tmp.luau"
local bigTmpPath = "bench/.cache/gen/aot_parity_big_tmp.luau"
fs.writeDir("bench/.cache/gen")
fs.writeFile(tmpPath, aotSrc)
fs.writeFile(deltaTmpPath, deltaSrc)
fs.writeFile(bigTmpPath, bigSrc)
local ok, err = pcall(function()
	run("luau", {
		"--codegen",
		"-O2",
		"tests/aot_parity.luau",
		"-a",
		"../bench/.cache/gen/aot_parity_tmp",
		"../bench/.cache/gen/aot_parity_delta_tmp",
		"../bench/.cache/gen/aot_parity_big_tmp",
	})
end)
for _, p in { tmpPath, deltaTmpPath, bigTmpPath } do
	if fs.isFile(p) then
		fs.removeFile(p)
	end
end
assert(ok, tostring(err))

-- Verify standalone serializer bundle loads cleanly and matches src/init.luau's codec subset
do
	local stageDir = "bench/.cache/gen/serializer_check"
	local runnerPath = "bench/.cache/gen/serializer_check_runner.luau"
	if fs.isDir(stageDir) then
		fs.removeDir(stageDir)
	end
	fs.writeDir(stageDir)
	fs.writeFile(`{stageDir}/init.luau`, fs.readFile("serializer/init.luau"))
	for _, modName in { "Codecs", "Cursor", "Plan", "Safety", "SoA", "Delta" } do
		fs.writeFile(`{stageDir}/{modName}.luau`, fs.readFile(`src/{modName}.luau`))
	end
	fs.writeFile(
		runnerPath,
		[[--!strict
local Ion = require("../../../src")
local IonCodecs = require("./serializer_check")

local NETWORK_ONLY: { [string]: boolean } = {
	toServer = true,
	toClient = true,
	rpc = true,
	net = true,
	frameCodec = true,
	createOutbox = true,
	createPool = true,
	attachWorker = true,
	inst = true,
}

for k, v in IonCodecs :: { [string]: any } do
	assert(not NETWORK_ONLY[k], `serializer/init.luau unexpectedly exported network key "{k}"`)
	local srcVal = (Ion :: any)[k]
	assert(srcVal ~= nil, `serializer/init.luau exported unknown key "{k}" missing from src/init.luau`)
	assert(type(v) == type(srcVal), `serializer/init.luau key "{k}" type mismatch ({type(v)} vs {type(srcVal)})`)
end

for k in Ion :: { [string]: any } do
	if not NETWORK_ONLY[k] then
		assert((IonCodecs :: any)[k] ~= nil, `serializer/init.luau missing codec export "{k}" from src/init.luau`)
	end
end

for _, reqKey in { "LIMITS", "encode", "decode", "decodeSafe", "decodeEach", "decodeEachSafe", "bindDelta", "soa", "soaColumns", "delta" } do
	assert((IonCodecs :: any)[reqKey] ~= nil, `serializer/init.luau missing required export "{reqKey}"`)
end

local Row = IonCodecs.struct({ id = IonCodecs.u16, flag = IonCodecs.bool })
local Cols = IonCodecs.soaColumns(Row, { max = 8 })
local colBuf = IonCodecs.encode(Cols, { id = { 1, 2 }, flag = { true, false } })
local decCols, colErr = IonCodecs.decodeSafe(Cols, colBuf)
assert(colErr == nil and decCols ~= nil and decCols.id[2] == 2 and decCols.flag[1] == true, "serializer soaColumns smoke failed")

local seen = 0
local eachN, eachErr = IonCodecs.decodeEachSafe(IonCodecs.array(Row, 8), IonCodecs.encode(IonCodecs.array(Row, 8), { { id = 7, flag = true } }), function(_i, r)
	seen += r.id
end)
assert(eachErr == nil and eachN == 1 and seen == 7, "serializer decodeEachSafe smoke failed")

local D = IonCodecs.bindDelta(IonCodecs.delta(Row), nil)
local dBuf = D:encode({ id = 1, flag = false }, { id = 1, flag = true })
local patched, dErr = D:decodeSafe({ id = 1, flag = false }, dBuf)
assert(dErr == nil and patched ~= nil and patched.flag == true, "serializer bindDelta smoke failed")
print("Verified standalone serializer runtime exports (serializer/init.luau)")
]]
	)
	local serOk, serErr = pcall(function()
		run("luau", { "-O2", runnerPath })
	end)
	if fs.isFile(runnerPath) then
		fs.removeFile(runnerPath)
	end
	if fs.isDir(stageDir) then
		fs.removeDir(stageDir)
	end
	assert(serOk, tostring(serErr))
end

-- Verify checked-in fixture matches Ion v0.2 AOT CLI output
run("lune", { "run", "tools/ion", "check", "tests/fixtures/Schema.luau", "-o", "tests/fixtures/Compiled.luau" })

-- Static Luau New Solver type contract checks (mandatory under --require-types or CI=true/1)
if hasTool("rojo", { "--version" }) and hasTool("luau-lsp", { "--version" }) then
	local defs = findGlobalTypes()
	if defs ~= nil then
		local smPath = "bench/.cache/gen/tests_sourcemap.json"
		runQuiet("rojo", { "sourcemap", "tests.project.json", "-o", smPath })
		local typeOk, typeErr = pcall(function()
			run("luau-lsp", {
				"analyze",
				"--flag:LuauSolverV2=true",
				"--sourcemap",
				smPath,
				`--definitions={defs}`,
				"tests/TypeContracts.luau",
			})
		end)
		if fs.isFile(smPath) then
			fs.removeFile(smPath)
		end
		assert(typeOk, tostring(typeErr))
		print("Verified Luau New Solver type contracts (tests/TypeContracts.luau)")

		local serSmPath = "bench/.cache/gen/serializer_sourcemap.json"
		runQuiet("rojo", { "sourcemap", "serializer.project.json", "-o", serSmPath })
		local serTypeOk, serTypeErr = pcall(function()
			run("luau-lsp", {
				"analyze",
				"--flag:LuauSolverV2=true",
				"--sourcemap",
				serSmPath,
				`--definitions={defs}`,
				"serializer/init.luau",
			})
		end)
		if fs.isFile(serSmPath) then
			fs.removeFile(serSmPath)
		end
		assert(serTypeOk, tostring(serTypeErr))
		print("Verified Luau New Solver serializer contracts (serializer/init.luau)")
	else
		local msg = "Skipping luau-lsp analyze (set LUAU_LSP_DEFS to Roblox globalTypes.d.luau to enable)"
		if requireTypes then
			error(`--require-types / CI failed: {msg}`, 0)
		end
		print(msg)
	end
else
	local msg = "Skipping luau-lsp analyze (rojo or luau-lsp not installed)"
	if requireTypes then
		error(`--require-types / CI failed: {msg}`, 0)
	end
	print(msg)
end

print("All Ion v0.2 portable checks passed.")
