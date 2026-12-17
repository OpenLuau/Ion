--!strict
--!optimize 2

-- Standalone Ion v0.2 codec bundle (no networking, no remotes, no Heartbeat).
-- Built via serializer.project.json so Codecs, Cursor, Plan, Safety, SoA, and Delta
-- are sibling children under IonCodecs and relative requires resolve cleanly.

local Codecs = require("@self/Codecs")
local Delta = require("@self/Delta")
local Safety = require("@self/Safety")
local SoA = require("@self/SoA")

export type Limits = Safety.Limits
export type SoAOptions = SoA.SoAOptions
export type SoARowOptions = SoA.SoARowOptions
export type DeltaOptions = Delta.DeltaOptions
export type DeltaCodec<T> = Delta.DeltaCodec<T>

export type Codec<T> = {
	read _type: T,
	read kind: string,
	read signature: string,
	read fixedSize: number?,
}

export type function Infer(codec: type): type
	if codec:is("table") then
		local t = codec:readproperty(types.singleton("_type"))
		if t then
			return t
		end
	end
	return types.any
end

export type function InferStruct(fields: type): type
	if not fields:is("table") then
		error("Ion.struct expects a table of field codecs")
	end
	local out = types.newtable()
	for name, entry in fields:properties() do
		local c = entry.read
		local t = if c and c:is("table") then c:readproperty(types.singleton("_type")) else nil
		out:setproperty(name, t or types.any)
	end
	return out
end

export type function InferEnum(spec: type): type
	if spec:is("table") then
		local acc: type? = nil
		for key in spec:properties() do
			acc = if acc then types.unionof(acc, key) else key
		end
		if acc then
			return acc
		end
	end
	return types.string
end

export type function InferSoAColumns(codec: type): type
	if codec:is("table") then
		local row = codec:readproperty(types.singleton("_type"))
		if row and row:is("table") then
			local out = types.newtable()
			for name, entry in row:properties() do
				local ft = entry.read or types.any
				out:setproperty(name, types.newtable(nil, { index = types.number, readresult = ft, writeresult = ft }))
			end
			return out
		end
	end
	return types.any
end

local IonCodecs = {
	-- Limits & standalone codec API
	LIMITS = Safety.LIMITS,
	encode = Codecs.encode :: <C>(codec: C, value: Infer<C>, trusted: boolean?) -> buffer,
	decode = Codecs.decode :: <C>(codec: C, data: buffer, offset: number?) -> (Infer<C>, number),
	decodeSafe = Codecs.decodeSafe :: <C>(codec: C, data: buffer, limits: Limits?, offset: number?) -> (Infer<C>?, string?, number?),
	decodeEach = Codecs.decodeEach :: <C>(codec: C, data: buffer, fn: (number, any) -> (), offset: number?) -> (number, number),
	decodeEachSafe = Codecs.decodeEachSafe :: <C>(codec: C, data: buffer, fn: (number, any) -> (), limits: Limits?, offset: number?) -> (number?, string?, number?),
	bindDelta = Delta.bind,

	-- Primitives
	u8 = Codecs.u8 :: Codec<number>,
	u16 = Codecs.u16 :: Codec<number>,
	u32 = Codecs.u32 :: Codec<number>,
	i8 = Codecs.i8 :: Codec<number>,
	i16 = Codecs.i16 :: Codec<number>,
	i32 = Codecs.i32 :: Codec<number>,
	f16 = Codecs.f16 :: Codec<number>,
	f32 = Codecs.f32 :: Codec<number>,
	f64 = Codecs.f64 :: Codec<number>,
	bool = Codecs.bool :: Codec<boolean>,
	varint = Codecs.varint :: Codec<number>,
	zigzag = Codecs.zigzag :: Codec<number>,
	bits = Codecs.bits :: (width: number) -> Codec<number>,
	range = Codecs.range :: (lo: number, hi: number, step: number?) -> Codec<number>,
	enum = Codecs.enum :: <E>(spec: E) -> Codec<InferEnum<E>>,
	str = Codecs.str :: (maxBytes: number?) -> Codec<string>,
	bytes = Codecs.bytes :: (maxBytes: number?) -> Codec<buffer>,

	-- Roblox & domain compression codecs
	vec2 = Codecs.vec2 :: Codec<Vector2>,
	vec3 = Codecs.vec3 :: Codec<Vector3>,
	vec3f16 = Codecs.vec3f16 :: Codec<Vector3>,
	vec3Q = Codecs.vec3Q :: (step: number, packed: boolean?) -> Codec<Vector3>,
	color3 = Codecs.color3 :: Codec<Color3>,
	rot32 = Codecs.rot32 :: Codec<CFrame>,
	rot48 = Codecs.rot48 :: Codec<CFrame>,
	cframe = Codecs.cframe :: Codec<CFrame>,
	cframeQ = Codecs.cframeQ :: (posCodec: Codec<Vector3>, rotCodec: Codec<CFrame>?) -> Codec<CFrame>,

	-- Compositional combinators & high-level compression
	opt = Codecs.opt :: <C>(inner: C) -> Codec<Infer<C>?>,
	tagged = Codecs.tagged :: (variants: { [string]: any }, tagKey: string?) -> Codec<any>,
	struct = Codecs.struct :: <F>(fields: F) -> Codec<InferStruct<F>>,
	array = Codecs.array :: <C>(elem: C, maxCount: number?) -> Codec<{ Infer<C> }>,
	fixedArray = Codecs.fixedArray :: <C>(elem: C, count: number) -> Codec<{ Infer<C> }>,
	map = Codecs.map :: <K, V>(keyCodec: K, valCodec: V, maxEntries: number?) -> Codec<{ [Infer<K>]: Infer<V> }>,
	keyedArray = Codecs.keyedArray :: <C>(keyField: string, elem: C, maxCount: number?) -> Codec<{ Infer<C> }>,
	soa = SoA.soa :: <C>(structCodec: C, opts: SoARowOptions?) -> Codec<{ Infer<C> }>,
	soaColumns = SoA.soaColumns :: <C>(structCodec: C, opts: SoARowOptions?) -> Codec<InferSoAColumns<C>>,
	delta = Delta.delta :: <C>(codec: C, opts: DeltaOptions?) -> DeltaCodec<Infer<C>>,
}

return table.freeze(IonCodecs)
