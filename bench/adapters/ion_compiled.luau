--!strict
--!optimize 2

-- Ion v0.2 (Optional Wire-Identical AOT Compiled) adapter.

local Types = require("./types")
local ionBase = require("./ion")

local buildPair = (ionBase :: any)._buildPair
local buildParetoNet = (ionBase :: any)._buildParetoNet
local codecs = (ionBase :: any)._codecs
local Ion = codecs.Ion

local compiledCache: any = nil
local function getCompiled(): any
	if compiledCache == nil then
		compiledCache = require("../.cache/gen/ion_v02_compiled")
	end
	return compiledCache
end

local compiledUploadCache: any = nil
local function getCompiledUpload(): any
	if compiledUploadCache == nil then
		compiledUploadCache = require("../.cache/gen/ion_v02_compiled_upload")
	end
	return compiledUploadCache
end

local compiledDownloadCache: any = nil
local function getCompiledDownload(): any
	if compiledDownloadCache == nil then
		compiledDownloadCache = require("../.cache/gen/ion_v02_compiled_download")
	end
	return compiledDownloadCache
end

local compiledMany128UploadCache: any = nil
local function getCompiledMany128Upload(): any
	if compiledMany128UploadCache == nil then
		compiledMany128UploadCache = require("../.cache/gen/ion_v02_compiled_many128_upload")
	end
	return compiledMany128UploadCache
end

local compiledMany128DownloadCache: any = nil
local function getCompiledMany128Download(): any
	if compiledMany128DownloadCache == nil then
		compiledMany128DownloadCache = require("../.cache/gen/ion_v02_compiled_many128_download")
	end
	return compiledMany128DownloadCache
end

local boundSnapDeltaCache: any = nil
local function getBoundSnapDelta(): any
	if boundSnapDeltaCache == nil then
		boundSnapDeltaCache = Ion.bindDelta(codecs.SnapshotDelta, getCompiled())
	end
	return boundSnapDeltaCache
end

local adapter: Types.Adapter = {
	manifest = {
		name = "ion_compiled",
		version = "0.2.0-aot",
		trackA = true,
		trackB = true,
		compiled = true,
		validation = "server-inbound-atomic",
		ownership = "independent",
		capabilities = {
			unreliable = true,
			rpc = true,
			broadcast = true,
			soa = true,
			delta = true,
			quantized = true,
			maxFrameBytes = 65536,
		},
	},
	createPair = function(direction: Types.Direction, playerCount: number?, suite: string?)
		local mod: any
		if suite == "many128" then
			mod = if direction == "upload" then getCompiledMany128Upload() else getCompiledMany128Download()
		else
			mod = if direction == "upload" then getCompiledUpload() else getCompiledDownload()
		end
		return buildPair(direction, playerCount, mod, suite)
	end,
	paretoVariants = {
		{
			id = "ion_v02_aot",
			label = "Ion v0.2 (AOT)",
			setup = function(workload: string)
				if workload == "entity_snapshot_100" then
					local compiled = getCompiled()
					if compiled[codecs.SnapshotArr.signature] ~= nil then
						local net = buildParetoNet(codecs.SnapshotArr, false, compiled)
						local boundSnapDelta = getBoundSnapDelta()
						return {
							encode = net.encode,
							decode = net.decode,
							decodeView = net.decodeView,
							encodeDelta = function(base: any, cur: any): buffer
								return net.encodeDeltaBuf(boundSnapDelta:encode(base, cur))
							end,
							decodeDelta = function(base: any, b: buffer): any
								local val, err = boundSnapDelta:decodeSafe(base, net.decodeDeltaBuf(b))
								if err ~= nil then
									error(err, 0)
								end
								return val
							end,
							destroy = net.destroy,
						}
					end
				elseif workload == "mtu_900_unreliable" then
					local compiled = getCompiled()
					if compiled[codecs.MtuArr.signature] ~= nil then
						local net = buildParetoNet(codecs.MtuArr, true, compiled)
						return {
							encode = net.encode,
							decode = net.decode,
							meta = { entitiesIn900B = 69 },
							destroy = net.destroy,
						}
					end
				end
				return nil
			end,
		},
		{
			id = "ion_v02_aot_soa",
			label = "Ion v0.2 (AOT SoA)",
			setup = function(workload: string)
				if workload == "entity_snapshot_100" then
					local compiled = getCompiled()
					if compiled[codecs.SnapshotSoA.signature] ~= nil then
						local net = buildParetoNet(codecs.SnapshotSoA, false, compiled)
						local boundSnapDelta = getBoundSnapDelta()
						return {
							encode = net.encode,
							decode = net.decode,
							decodeView = net.decodeView,
							encodeDelta = function(base: any, cur: any): buffer
								return net.encodeDeltaBuf(boundSnapDelta:encode(base, cur))
							end,
							decodeDelta = function(base: any, b: buffer): any
								local val, err = boundSnapDelta:decodeSafe(base, net.decodeDeltaBuf(b))
								if err ~= nil then
									error(err, 0)
								end
								return val
							end,
							destroy = net.destroy,
						}
					end
				elseif workload == "mtu_900_unreliable" then
					local compiled = getCompiled()
					if compiled[codecs.MtuSoA.signature] ~= nil then
						local net = buildParetoNet(codecs.MtuSoA, true, compiled)
						return {
							encode = net.encode,
							decode = net.decode,
							meta = { entitiesIn900B = 76 },
							destroy = net.destroy,
						}
					end
				end
				return nil
			end,
		},
		{
			id = "ion_v02_aot_soa_cols",
			label = "Ion v0.2 (AOT SoA Cols)",
			setup = function(workload: string)
				if workload == "entity_snapshot_100" then
					local compiled = getCompiled()
					if compiled[codecs.SnapshotSoACols.signature] ~= nil then
						local net = buildParetoNet(codecs.SnapshotSoACols, false, compiled)
						return {
							prepare = codecs.snapRowsToCols,
							normalizeDecoded = codecs.snapColsToRows,
							encode = net.encode,
							decode = net.decode,
							destroy = net.destroy,
						}
					end
				end
				return nil
			end,
		},
	},
}

return adapter
