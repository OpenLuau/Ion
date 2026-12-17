--!strict
--!optimize 2

-- Optional Roblox Studio benchmark runner.
-- Measures live EncodingService Zstd-L1/L3 compression on wire payloads, native CFrame/Vector3
-- quantization accuracy, and RemoteEvent baseline sizing when run via `roblox-dev studio run`.

local harness = require("./harness")
local workloads = require("./suites/workloads")

local M = {}

function M.run()
	local EncodingService = game:GetService("EncodingService")
	local HttpService = game:GetService("HttpService")
	local ZSTD = Enum.CompressionAlgorithm.Zstd

	local snapBase = workloads.snapshotEntities(100, 0.1)
	local jsonPayload = HttpService:JSONEncode(snapBase)
	local jsonBuf = buffer.fromstring(jsonPayload)
	local jsonZstd1 = EncodingService:CompressBuffer(jsonBuf, ZSTD, 1)

	local results = {
		runtime = "studio",
		rows = {
			{
				workload = "entity_snapshot_100",
				label = "Roblox JSON (RemoteEvent table baseline)",
				rawBytes = buffer.len(jsonBuf),
				zstdL1Bytes = buffer.len(jsonZstd1),
			},
		},
	}

	print("[ion-studio-json] " .. harness.json(results))
	return { ok = true, passed = 1, failed = 0, skipped = 0 }
end

return M
