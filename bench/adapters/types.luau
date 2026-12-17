--!strict

-- Unified adapter contract for the Ion networking benchmark suite.
-- Every competitor, baseline, and Ion version implements this exact interface.

export type Capabilities = {
	unreliable: boolean,
	rpc: boolean,
	broadcast: boolean,
	soa: boolean,
	delta: boolean,
	quantized: boolean,
	maxFrameBytes: number?,
}

export type AdapterManifest = {
	name: string,
	version: string,
	trackA: boolean,
	trackB: boolean,
	compiled: boolean,
	validation: string,
	ownership: string,
	capabilities: Capabilities,
}

export type Direction = "upload" | "download"

export type Pair = {
	-- Send one value on the named channel (client->server for upload, server->client for download).
	send: (event: string, value: any, playerIndex: number?) -> (),
	-- Optional native batch send (e.g., Ion v0.2 Wire 254 batch opcode) for Track B bulk_batch_1000.
	sendMany: ((event: string, values: { any }, playerIndex: number?) -> ())?,
	-- Broadcast one value to all mock players (server->client only; optional fallback uses send loop).
	broadcast: ((event: string, value: any) -> ())?,
	-- Register a receiver callback on the named channel; returns disconnect function.
	on: (event: string, fn: (value: any, playerIndex: number?) -> ()) -> () -> (),
	-- Optional native batch receiver callback (receives array of decoded values).
	onBatch: ((event: string, fn: (values: { any }, playerIndex: number?) -> ()) -> () -> ())?,
	-- Flush sender queue into captured wire buffers.
	flush: () -> (),
	-- Deliver all captured wire buffers to receiver (returns raw buffer count and total wire bytes).
	deliver: () -> (number, number),
	-- Deliver a single raw buffer directly to the server receiver (for hostile-decode tests).
	deliverRaw: ((data: buffer) -> ())?,
	-- Return captured wire buffers from the last flush (for Zstd-L1 offline sizing / inspection).
	lastPackets: () -> { buffer },
	-- Optional RPC call/handle (client->server->client) for adapters with capabilities.rpc.
	rpcHandle: ((fn: (req: number, playerIndex: number?) -> boolean) -> () -> ())?,
	rpcCall: ((req: number) -> boolean)?,
	-- Tear down endpoints, remotes, and listeners.
	destroy: () -> (),
}

export type ParetoVariant = {
	id: string,
	label: string,
	-- Create a fresh encode/decode pair for one Track B workload.
	-- Returns encode(input) -> buffer, decode(buf) -> output, destroy?()
	setup: (workload: string, params: any?) -> {
		-- Optional one-time input conversion run outside timed loops (e.g., enum -> numeric id).
		prepare: ((input: any) -> any)?,
		-- Optional verification-only output normalization run outside timed loops.
		normalizeDecoded: ((output: any) -> any)?,
		encode: (input: any) -> buffer,
		decode: (data: buffer) -> any,
		-- Optional stateful delta encode/decode against a baseline
		encodeDelta: ((base: any, cur: any) -> buffer)?,
		decodeDelta: ((base: any, data: buffer) -> any)?,
		-- Optional zero-alloc streaming view decode (returns deterministic checksum over all rows)
		decodeView: ((data: buffer) -> number)?,
		-- Optional metadata (e.g., max entities fitting in <= 900B MTU)
		meta: { [string]: any }?,
		destroy: (() -> ())?,
	}?,
}

export type Adapter = {
	manifest: AdapterManifest,
	-- Create a matched-semantics endpoint pair for Track A / Track C / Contract / GC suites.
	-- playerCount defaults to 1 (used by fanout scenarios); suite selects "default" or "many128".
	createPair: (direction: Direction, playerCount: number?, suite: string?) -> Pair,
	-- Optional Track B (Compressed Networking Pareto) variants exposed by this adapter.
	paretoVariants: { ParetoVariant }?,
}

return {}
