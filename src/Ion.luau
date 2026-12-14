--!strict
-- Public API. Requiring this module never creates remotes.
local Serializer = require(script.Serializer)
local Network = require(script.Network)
local Transport = require(script.Transport)

export type Direction = "clientToServer" | "serverToClient"
export type Settings = {
	read unreliable: boolean?,
	read id: number?,
}
export type ClientSettings = Settings & {
	read serverChecks: ("strict" | "types")?,
}
export type Options = {
	read parallel: { [string]: { Actor } }?,
	read idWeights: { [string]: number }?,
	read adaptive: boolean?,
	read fusion: ("dense" | "predict")?,
	read pooled: boolean?,
	read sync: boolean?,
	read shareRepeats: boolean?,
	read profile: boolean?,
	read batch: boolean?,
	read timeout: number?,
	read trustedSend: boolean?,
	read inspect: boolean?,
	read compiled: Serializer.Bindings?,
}
export type Connection = {
	Disconnect: (self: Connection) -> (),
}
export type Channel<T> = {
	Sender: (self: Channel<T>) -> (T) -> (),
	Fire: (self: Channel<T>, value: T) -> (),
	FireClient: (self: Channel<T>, player: Player, value: T) -> (),
	FireMany: (self: Channel<T>, values: { T }) -> (),
	FireClientMany: (self: Channel<T>, player: Player, values: { T }) -> (),
	FireAll: (self: Channel<T>, value: T) -> (),
	FireExcept: (self: Channel<T>, player: Player, value: T) -> (),
	FireList: (self: Channel<T>, players: { Player }, value: T) -> (),
	OnClientView: (self: Channel<T>, handler: (view: any) -> ()) -> Connection,
	OnClientColumns: (self: Channel<T>, handler: (value: any) -> ()) -> Connection,
	OnClientFields: (self: Channel<T>, handler: (...any) -> ()) -> Connection,
	OnClientBatch: (self: Channel<T>, handler: (values: { T }) -> ()) -> Connection,
	OnServerBatch: (self: Channel<T>, handler: (player: Player, values: { T }) -> ()) -> Connection,
	OnServer: (self: Channel<T>, handler: (player: Player, value: T) -> ()) -> Connection,
	OnClient: (self: Channel<T>, handler: (value: T) -> ()) -> Connection,
	Connect: (self: Channel<T>, handler: (...any) -> ()) -> Connection,
}
export type QueryChannel<Req, Res> = {
	Invoke: (self: QueryChannel<Req, Res>, request: Req, timeout: number?) -> Res,
	OnInvoke: (self: QueryChannel<Req, Res>, handler: (player: Player, request: Req) -> Res) -> Connection,
}
export type Stats = {
	predictionHits: number,
	predictionMisses: number,
	sent: number,
	received: number,
	sentBytes: number,
	receivedBytes: number,
	fields: { [string]: number },
}
export type EventInfo = {
	name: string,
	id: number,
	direction: Direction,
	unreliable: boolean,
	signature: string,
	fixedBytes: number?,
	headerBytes: number,
	maxPayloadBytes: number,
	shareRepeats: boolean,
	specialized: boolean,
	compiled: boolean,
	validation: "receive" | "types" | "unchecked" | "checked",
	bulkLimit: number,
	parallelWorkers: number,
}
export type Controller = {
	Describe: (self: Controller) -> {
		network: string,
		side: "server" | "client",
		profile: boolean,
		batch: boolean,
		pooled: boolean,
		sync: boolean,
		events: { EventInfo },
	},
	Stats: (self: Controller) -> { [string]: Stats },
	ResetStats: (self: Controller) -> (),
	Flush: (self: Controller) -> (),
	Destroy: (self: Controller) -> (),
}
export type Spec<T> = {
	id: number?,
	codec: Serializer.Codec<T>,
	direction: Direction,
	unreliable: boolean,
	_methods: Channel<T>,
}
export type QuerySpec<Req, Res> = {
	id: number?,
	req: Serializer.Codec<Req>,
	res: Serializer.Codec<Res>,
	_methods: QueryChannel<Req, Res>,
}

export type function Channels(schema: type)
	if not schema:is("table") then
		error("Expected an Ion channel table")
	end
	local result = types.newtable()
	for name, entry in schema:properties() do
		local descriptor = entry.read
		local methods = descriptor and descriptor:is("table") and descriptor:readproperty(types.singleton("_methods"))
		if not methods then
			error("Expected Ion.toClient, Ion.toServer, or Ion.query at " .. tostring(name:value()))
		end
		result:setproperty(name, methods)
	end
	return result
end

local function toServer<T>(codec: Serializer.Codec<T>, settings: Settings?): Spec<T>
	return Network.event(if settings then settings.id else nil, codec, {
		direction = "clientToServer",
		unreliable = if settings then settings.unreliable else nil,
	})
end

local function toClient<T>(codec: Serializer.Codec<T>, settings: ClientSettings?): Spec<T>
	return Network.event(if settings then settings.id else nil, codec, {
		direction = "serverToClient",
		serverChecks = if settings then settings.serverChecks else nil,
		unreliable = if settings then settings.unreliable else nil,
	})
end

export type QuerySettings = {
	read id: number?,
}

local function query<Req, Res>(request: Serializer.Codec<Req>, response: Serializer.Codec<Res>, settings: QuerySettings?): QuerySpec<Req, Res>
	return Network.query(if settings then settings.id else nil, request, response)
end

export type Network<T> = Controller & Channels<T>

-- Common checked path for frequent small sends. Make batching explicit at setup.
local function batched(compiled: Serializer.Bindings): Options
	return {
		batch = true,
		compiled = compiled,
	}
end

local function create<T>(name: string, schema: T, options: Options?): Network<T>
	return Network.create(name, schema, options, Transport.open)
end

return table.freeze({
	Serializer = Serializer,
	toServer = toServer,
	toClient = toClient,
	query = query,
	create = create,
	batched = batched,
})
