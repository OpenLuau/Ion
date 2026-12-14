--!strict
--!native
--!optimize 2
local Serializer = {}
export type Visitor = (path: string, bytes: number) -> ()
export type Codec<T> = {
	read _ops: {
		check: (T, string?) -> (),
		put: (buffer, number, T) -> (),
		get: (buffer, number) -> T,
	}?,
	read byteCount: ((T, string?) -> number)?,
	read prepare: ((T, string?, Visitor?) -> buffer)?,
	read writeChecked: ((buffer, number, T, string?) -> number)?,
	read signature: string,
	read size: number?,
	read measure: (value: T, path: string?, visit: Visitor?) -> number,
	read write: (target: buffer, offset: number, value: T) -> number,
	read read: (data: buffer, offset: number) -> (T, number),
}
-- Heterogeneous fields share one runtime table. Keep the public codec generic.
export type Bindings = { [string]: (any) -> any }
type RuntimeCodec = Codec<any> & {
	read _meta: {
		kind: string,
	},
}
export type function InferStruct(schema: type)
	if not schema:is("table") then
		return types.any
	end
	local result = types.newtable()
	for key, property in schema:properties() do
		local codec = property.read
		local reader = codec and codec:is("table") and codec:readproperty(types.singleton("read"))
		local returns = reader and reader:is("function") and reader:returns().head
		if not returns or not returns[1] then
			error("Invalid codec for " .. tostring(key:value()))
		end
		result:setproperty(key, returns[1])
	end
	return result
end

export type function Columns(row: type)
	local columns = types.newtable()
	if row:is("table") then
		for name, field in row:properties() do
			local item = field.read
			if item then
				columns:setproperty(name, types.newtable(nil, {
					index = types.number,
					readresult = item,
					writeresult = item,
				}))
			end
		end
	end
	return columns
end

export type function Infer(codec: type)
	if codec:is("any") then
		return types.any
	end
	local reader = codec:is("table") and codec:readproperty(types.singleton("read"))
	local returns = reader and reader:is("function") and reader:returns().head
	if not returns or not returns[1] then
		error("Invalid codec")
	end
	return returns[1]
end

local MAX_F32, QSCALE, nativeVec = 3.4028234663852886e38, 16383 / 0.7071067811865476, typeof(vector.zero) == "Vector3"
local function fail(path: string?, message: string): never
	error("Serializer: " .. (path or "value") .. ": " .. message, 3)
end

local function checkLimit(length: number, hi: number?)
	assert(type(length) == "number" and length >= 0 and length <= (hi or 65535) and math.floor(length) == length, "Serializer: limit")
end
-- Validate heterogeneous schema entries once during construction.
local function checkCodec(codec: any): Codec<any>
	assert(type(codec) == "table" and type(codec.signature) == "string" and type(codec.measure) == "function" and type(codec.read) == "function" and type(codec.write) == "function", "Serializer: codec")
	return codec
end

local function makeVector(x: number, y: number, z: number): Vector3
	return Vector3.new(x, y, z)
end

local function writeUnsigned(data: buffer, i: number, width: number, value: number)
	if width == 1 then
		buffer.writeu8(data, i, value)
	elseif width == 2 then
		buffer.writeu16(data, i, value)
	else
		buffer.writeu32(data, i, value)
	end
end

local function readUnsigned(data: buffer, i: number, width: number): number
	return if width == 1 then buffer.readu8(data, i) elseif width == 2 then buffer.readu16(data, i) else buffer.readu32(data, i)
end

local function makeCodec(meta: { [string]: unknown }, signature: string, size: number?, measure: (any, string?, Visitor?) -> number, writer: (buffer, number, any) -> number, reader: (buffer, number) -> (any, number), extensions: { [string]: unknown }?): Codec<any>
	local codec: any = extensions or {}
	codec._meta, codec.signature, codec.size, codec.measure, codec.write, codec.read = table.freeze(meta), signature, size, measure, writer, reader
	return table.freeze(codec)
end

local function fixedCodec<T>(signature: string, width: number, checkValue: (T, string?) -> (), put: (buffer, number, T) -> (), get: (buffer, number) -> T, meta: { [string]: unknown }?): Codec<T>
	return makeCodec(meta or {
		kind = signature,
	}, signature, width, function(value: T, path: string?, visitor: Visitor?)
		checkValue(value, path)
		if visitor then
			visitor(path or "value", width)
		end
		return width
	end, function(data, offset, value)
		put(data, offset, value)
		return offset + width
	end, function(data, offset)
		return get(data, offset), offset + width
	end, {
		_ops = table.freeze({
			check = checkValue,
			put = put,
			get = get,
		}),
		writeChecked = function(data: buffer, offset: number, value: T, path: string?): number
			checkValue(value, path)
			put(data, offset, value)
			return offset + width
		end,
	})
end

local function integer(signature: string, width: number, lower: number, upper: number, put: (buffer, number, number) -> (), get: (buffer, number) -> number): Codec<number>
	local validate = if lower == 0
		then function(value: number, path: string?)
			if type(value) ~= "number" or bit32.band(value, upper) ~= value then
				fail(path, signature)
			end
		end
		else function(value: number, path: string?)
			if type(value) ~= "number" or value < lower or value > upper or math.floor(value) ~= value then
				fail(path, signature)
			end
		end
	return fixedCodec(signature, width, validate, put, get)
end

Serializer.u8 = integer("u8", 1, 0, 255, buffer.writeu8, buffer.readu8)
Serializer.u16 = integer("u16", 2, 0, 65535, buffer.writeu16, buffer.readu16)
Serializer.u32 = integer("u32", 4, 0, 4294967295, buffer.writeu32, buffer.readu32)
Serializer.i8 = integer("i8", 1, -128, 127, buffer.writei8, buffer.readi8)
Serializer.i16 = integer("i16", 2, -32768, 32767, buffer.writei16, buffer.readi16)
Serializer.i32 = integer("i32", 4, -2147483648, 2147483647, buffer.writei32, buffer.readi32)

local f32Codec: Codec<number> = fixedCodec("f32", 4, function(value, path)
	if type(value) ~= "number" or not (math.abs(value) <= MAX_F32) then
		fail(path, "f32")
	end
end, buffer.writef32, function(data, offset)
	local value = buffer.readf32(data, offset)
	if not (math.abs(value) <= MAX_F32) then
		fail(nil, "f32")
	end
	return value
end)
Serializer.f32 = f32Codec

local f64Codec: Codec<number> = fixedCodec("f64", 8, function(value, path)
	if type(value) ~= "number" or value - value ~= 0 then
		fail(path, "f64")
	end
end, buffer.writef64, function(data, offset)
	local value = buffer.readf64(data, offset)
	if value - value ~= 0 then
		fail(nil, "f64")
	end
	return value
end)
Serializer.f64 = f64Codec

local f16Codec: Codec<number> = fixedCodec("f16", 2, function(value, path)
	if type(value) ~= "number" or not (math.abs(value) <= 65504) then
		fail(path, "f16")
	end
end, function(data, offset, x)
	if x == 0 then
		buffer.writeu16(data, offset, if 1 / x < 0 then 0x8000 else 0)
		return
	end
	local sign, mantissa, exponent = if x < 0 then 0x8000 else 0, math.frexp(math.abs(x))
	exponent += 14
	buffer.writeu16(data, offset, if exponent <= 0 then bit32.bor(sign, math.min(math.floor(math.abs(x) * 16777216 + 0.5), 1023)) elseif exponent >= 31 then bit32.bor(sign, 0x7BFF) else bit32.bor(sign, bit32.lshift(exponent, 10), math.min(1023, math.floor((mantissa * 2 - 1) * 1024 + 0.5))))
end, function(data, offset)
	local bits = buffer.readu16(data, offset)
	local sign, exponent, mantissa = if bit32.band(bits, 0x8000) ~= 0 then -1 else 1, bit32.extract(bits, 10, 5), bit32.band(bits, 1023)
	if exponent == 31 then
		fail(nil, "f16")
	end
	return if exponent == 0 then sign * mantissa * (2 ^ -24) else sign * (1 + mantissa / 1024) * (2 ^ (exponent - 15))
end)
Serializer.f16 = f16Codec

local boolCodec: Codec<boolean> = fixedCodec("bool", 1, function(value, path)
	if type(value) ~= "boolean" then
		fail(path, "bool")
	end
end, function(data, offset, value)
	buffer.writeu8(data, offset, if value then 1 else 0)
end, function(data, offset)
	local value = buffer.readu8(data, offset)
	if value > 1 then
		fail(nil, "bool")
	end
	return value == 1
end)

Serializer.bool = boolCodec

local function checkVector(value: Vector3, path: string?)
	if nativeVec and type(value) == "vector" and vector.dot(value, value) < math.huge then
		return
	end
	if typeof(value) ~= "Vector3" or not (math.abs(value.X) <= MAX_F32 and math.abs(value.Y) <= MAX_F32 and math.abs(value.Z) <= MAX_F32) then
		fail(path, "Vector3")
	end
end
local vector3Codec: Codec<Vector3> = fixedCodec("vector3", 12, checkVector, function(data, offset, value)
	buffer.writef32(data, offset, value.X)
	buffer.writef32(data, offset + 4, value.Y)
	buffer.writef32(data, offset + 8, value.Z)
end, function(data, offset)
	local x, y, z = buffer.readf32(data, offset), buffer.readf32(data, offset + 4), buffer.readf32(data, offset + 8)
	local value = makeVector(x, y, z)

	if not (math.abs(x) <= MAX_F32 and math.abs(y) <= MAX_F32 and math.abs(z) <= MAX_F32) then
		fail(nil, "vec3")
	end
	return value
end)
Serializer.vector3 = vector3Codec

local vector2Codec: Codec<Vector2> = fixedCodec("vector2", 8, function(value, path)
	if typeof(value) ~= "Vector2" or not (math.abs(value.X) <= MAX_F32 and math.abs(value.Y) <= MAX_F32) then
		fail(path, "Vector2")
	end
end, function(data, offset, value)
	buffer.writef32(data, offset, value.X)
	buffer.writef32(data, offset + 4, value.Y)
end, function(data, offset)
	local x, y = buffer.readf32(data, offset), buffer.readf32(data, offset + 4)
	if not (math.abs(x) <= MAX_F32 and math.abs(y) <= MAX_F32) then
		fail(nil, "vec2")
	end
	return Vector2.new(x, y)
end)
Serializer.vector2 = vector2Codec

local color3Codec: Codec<Color3> = fixedCodec("color3", 3, function(value, path)
	if typeof(value) ~= "Color3" then
		fail(path, "Color3")
	end
end, function(data, offset, value: Color3)
	buffer.writeu8(data, offset, math.clamp(math.round(value.R * 255), 0, 255))
	buffer.writeu8(data, offset + 1, math.clamp(math.round(value.G * 255), 0, 255))
	buffer.writeu8(data, offset + 2, math.clamp(math.round(value.B * 255), 0, 255))
end, function(data, offset)
	return Color3.fromRGB(buffer.readu8(data, offset), buffer.readu8(data, offset + 1), buffer.readu8(data, offset + 2))
end)

Serializer.color3 = color3Codec

local function quantizedVector(step: number, pack: boolean): Codec<Vector3>
	local limit = if pack then 1024 else 32768
	assert(type(step) == "number" and step > 0 and step <= MAX_F32 / limit)
	local inverseStep = 1 / step
	local minY, maxY = if pack then -512.5 else -32768.5, if pack then 511.5 else 32767.5
	local minX, maxX = -limit - 0.5, limit - 0.5
	return fixedCodec(
		string.format(if pack then "pvec3(%.17g)" else "qvec3(%.17g)", step),
		if pack then 4 else 6,
		function(value: Vector3, path)
			if typeof(value) ~= "Vector3" then
				fail(path, "Vector3")
			end
			local x, y, z = value.X * inverseStep, value.Y * inverseStep, value.Z * inverseStep
			if not (x > minX and x < maxX and y > minY and y < maxY and z > minX and z < maxX) then
				fail(path, "qvec3")
			end
		end,
		if pack
			then function(data, offset, value: Vector3)
				buffer.writeu32(data, offset, (math.round(value.X * inverseStep) + 1024) + (math.round(value.Y * inverseStep) + 512) * 2048 + (math.round(value.Z * inverseStep) + 1024) * 2097152)
			end
			else function(data, offset, value: Vector3)
				buffer.writei16(data, offset, math.round(value.X * inverseStep))
				buffer.writei16(data, offset + 2, math.round(value.Y * inverseStep))
				buffer.writei16(data, offset + 4, math.round(value.Z * inverseStep))
			end,
		if pack
			then function(data, offset)
				local width = buffer.readu32(data, offset)
				return makeVector((bit32.band(width, 2047) - 1024) * step, (bit32.extract(width, 11, 10) - 512) * step, (bit32.rshift(width, 21) - 1024) * step)
			end
			else function(data, offset)
				return makeVector(buffer.readi16(data, offset) * step, buffer.readi16(data, offset + 2) * step, buffer.readi16(data, offset + 4) * step)
			end,
		{
			kind = if pack then "pvec3" else "qvec3",
			op = if pack then 12 else 11,
			arg = step,
		}
	)
end

function Serializer.quantizedVector3(step: number): Codec<Vector3>
	return quantizedVector(step, false)
end

function Serializer.packedVector3(step: number): Codec<Vector3>
	return quantizedVector(step, true)
end

-- Zero-allocation smallest-3 quaternion CFrame (18 bytes vs 48 bytes).
local cframeCodec: Codec<CFrame> = fixedCodec("cframe", 18, function(transform, path)
	if typeof(transform) ~= "CFrame" then
		fail(path, "CFrame")
	end
	checkVector(transform.Position, path)
end, function(data, offset, transform: CFrame)
	local position, axis, angle = transform.Position, transform:ToAxisAngle()
	local halfAngleSine = math.sin(angle * 0.5)
	buffer.writef32(data, offset, position.X)
	buffer.writef32(data, offset + 4, position.Y)
	buffer.writef32(data, offset + 8, position.Z)
	local qx, qy, qz, qw = axis.X * halfAngleSine, axis.Y * halfAngleSine, axis.Z * halfAngleSine, math.cos(angle * 0.5)
	local absX, absY, absZ, absW = math.abs(qx), math.abs(qy), math.abs(qz), math.abs(qw)
	local largestIndex, largest, c1, c2, c3
	if absX >= absY and absX >= absZ and absX >= absW then
		largestIndex, largest, c1, c2, c3 = 0, qx, qy, qz, qw
	elseif absY >= absZ and absY >= absW then
		largestIndex, largest, c1, c2, c3 = 1, qy, qx, qz, qw
	elseif absZ >= absW then
		largestIndex, largest, c1, c2, c3 = 2, qz, qx, qy, qw
	else
		largestIndex, largest, c1, c2, c3 = 3, qw, qx, qy, qz
	end
	local scale = if largest < 0 then -QSCALE else QSCALE
	buffer.writeu16(data, offset + 12, bit32.bor(bit32.lshift(bit32.band(largestIndex, 1), 15), math.clamp(math.round(c1 * scale), -16383, 16383) + 16384))
	buffer.writeu16(data, offset + 14, bit32.bor(bit32.lshift(bit32.rshift(largestIndex, 1), 15), math.clamp(math.round(c2 * scale), -16383, 16383) + 16384))
	buffer.writeu16(data, offset + 16, math.clamp(math.round(c3 * scale), -16383, 16383) + 16384)
end, function(data, offset)
	local x, y, z = buffer.readf32(data, offset), buffer.readf32(data, offset + 4), buffer.readf32(data, offset + 8)
	if not (math.abs(x) <= MAX_F32 and math.abs(y) <= MAX_F32 and math.abs(z) <= MAX_F32) then
		fail(nil, "cframe")
	end
	local w0, w1, w2 = buffer.readu16(data, offset + 12), buffer.readu16(data, offset + 14), buffer.readu16(data, offset + 16)
	local largestIndex = bit32.bor(bit32.rshift(w0, 15), bit32.lshift(bit32.rshift(w1, 15), 1))
	local first, second, third = (bit32.band(w0, 0x7FFF) - 16384) / QSCALE, (bit32.band(w1, 0x7FFF) - 16384) / QSCALE, (bit32.band(w2, 0x7FFF) - 16384) / QSCALE
	local largest = math.sqrt(math.max(0, 1 - (first * first + second * second + third * third)))
	return if largestIndex == 0 then CFrame.new(x, y, z, largest, first, second, third) elseif largestIndex == 1 then CFrame.new(x, y, z, first, largest, second, third) elseif largestIndex == 2 then CFrame.new(x, y, z, first, second, largest, third) else CFrame.new(x, y, z, first, second, third, largest)
end)

Serializer.cframe = cframeCodec

local function varintSize(value: number): number
	return if value < 128 then 1 elseif value < 16384 then 2 elseif value < 2097152 then 3 elseif value < 268435456 then 4 else 5
end

local function writeVarint(data: buffer, offset: number, value: number): number
	while value >= 128 do
		buffer.writeu8(data, offset, bit32.bor(bit32.band(value, 127), 128))
		offset += 1
		value = bit32.rshift(value, 7)
	end
	buffer.writeu8(data, offset, value)
	return offset + 1
end

local function readVarint(data: buffer, offset: number): (number, number)
	local result, shift, limit = 0, 0, buffer.len(data)
	for _ = 1, 5 do
		if offset >= limit then
			fail(nil, "varint")
		end
		local byte = buffer.readu8(data, offset)
		offset += 1
		-- A 32-bit integer has only four bits left in the fifth byte.
		if (shift == 28 and byte > 15) or (shift > 0 and byte == 0) then
			fail(nil, "invalid varint")
		end
		result += bit32.lshift(bit32.band(byte, 127), shift)
		if byte < 128 then
			return result, offset
		end
		shift += 7
	end
	error("Serializer: value: varint", 2)
end
local varintCodec: Codec<number> = makeCodec(
	{
		kind = "varint",
	},
	"varint",
	nil,
	function(value, path, visitor)
		if type(value) ~= "number" or bit32.band(value, 4294967295) ~= value then
			fail(path, "varint")
		end
		local width = varintSize(value)
		if visitor then
			visitor(path or "value", width)
		end
		return width
	end,
	writeVarint,
	readVarint
)
Serializer.varint = varintCodec

local zigzagCodec: Codec<number> = makeCodec(
	{
		kind = "zigzag",
	},
	"zigzag",
	nil,
	function(value, path, visitor)
		if type(value) ~= "number" or value < -2147483648 or value > 2147483647 or math.floor(value) ~= value then
			fail(path, "zigzag")
		end
		local width = varintSize(if value >= 0 then value * 2 else -value * 2 - 1)
		if visitor then
			visitor(path or "value", width)
		end
		return width
	end,
	function(data, path, value)
		return writeVarint(data, path, if value >= 0 then value * 2 else -value * 2 - 1)
	end,
	function(data, offset)
		local unsigned, nextOffset = readVarint(data, offset)
		return if bit32.band(unsigned, 1) == 0 then bit32.rshift(unsigned, 1) else -(bit32.rshift(unsigned, 1) + 1), nextOffset
	end
)

Serializer.zigzag = zigzagCodec

local function reportLength(length: number, max: number, path: string?, visitor: Visitor?): number
	if length > max then
		fail(path, `length {length} exceeds {max} bytes`)
	end
	if visitor then
		visitor((path or "value") .. ".length", 2)
		visitor(path or "value", length)
	end
	return length + 2
end

function Serializer.string(max: number): Codec<string>
	checkLimit(max)
	return makeCodec(
		{
			kind = "string",
			limit = max,
		},
		`string({max})`,
		nil,
		function(value, path, visitor)
			if type(value) ~= "string" then
				fail(path, "string")
			end
			return reportLength(#value, max, path, visitor)
		end,
		function(data, offset, value)
			buffer.writeu16(data, offset, #value)
			buffer.writestring(data, offset + 2, value)
			return offset + 2 + #value
		end,
		function(data, offset)
			local length = buffer.readu16(data, offset)
			if length > max then
				fail(nil, "string")
			end
			return buffer.readstring(data, offset + 2, length), offset + 2 + length
		end
	)
end

function Serializer.bytes(max: number): Codec<buffer>
	checkLimit(max)
	return makeCodec(
		{
			kind = "bytes",
			limit = max,
		},
		`bytes({max})`,
		nil,
		function(value, path, visitor)
			if typeof(value) ~= "buffer" then
				fail(path, "buffer")
			end
			return reportLength(buffer.len(value), max, path, visitor)
		end,
		function(data, offset, value)
			local length = buffer.len(value)
			buffer.writeu16(data, offset, length)
			buffer.copy(data, offset + 2, value, 0, length)
			return offset + 2 + length
		end,
		function(data, offset)
			local length = buffer.readu16(data, offset)
			if length > max or length > buffer.len(data) - offset - 2 then
				fail(nil, "bytes")
			end
			local output = buffer.create(length)
			buffer.copy(output, 0, data, offset + 2, length)
			return output, offset + 2 + length
		end
	)
end

function Serializer.bitarray(max: number): Codec<{ boolean }>
	checkLimit(max)
	return makeCodec(
		{
			kind = "bitarray",
			limit = max,
		},
		`bitarray({max})`,
		nil,
		function(array, path, visitor)
			if type(array) ~= "table" then
				fail(path, "array")
			end
			local length = #array
			if length > max then
				fail(path, "limit")
			end
			for i = 1, length do
				if type(array[i]) ~= "boolean" then
					fail(path, "bool")
				end
			end
			if next(array, if length == 0 then nil else length) ~= nil then
				fail(path, "keys")
			end
			local packed = bit32.rshift(length + 7, 3)
			if visitor then
				visitor((path or "value") .. ".length", 2)
				visitor((path or "value") .. "[]", packed)
			end
			return 2 + packed
		end,
		function(data, path, array)
			local length, i = #array, 1
			buffer.writeu16(data, path, length)
			path += 2
			while i <= length do
				local byte = 0
				for j = 0, math.min(7, length - i) do
					if array[i + j] then
						byte += bit32.lshift(1, j)
					end
				end
				buffer.writeu8(data, path, byte)
				path += 1
				i += 8
			end
			return path
		end,
		function(data, path)
			local length = buffer.readu16(data, path)
			path += 2
			if length > max or path + bit32.rshift(length + 7, 3) > buffer.len(data) then
				fail(nil, "bitarray")
			end
			local output, i = table.create(length), 1
			while i <= length do
				local byte = buffer.readu8(data, path)
				path += 1
				for j = 0, math.min(7, length - i) do
					output[i + j] = bit32.band(bit32.rshift(byte, j), 1) == 1
				end
				i += 8
			end
			return output, path
		end
	)
end

function Serializer.bitflags(names: { string }): Codec<{ [string]: boolean }>
	assert(type(names) == "table" and #names >= 1 and #names <= 32)
	local keys = table.clone(names)
	for index, key in next, keys do
		assert(type(index) == "number" and index % 1 == 0 and index >= 1 and index <= #keys and type(key) == "string", "Serializer: expected a list of flag names")
	end
	table.sort(keys)
	local width, allow: { [string]: boolean } = if #keys <= 8 then 1 elseif #keys <= 16 then 2 else 4, {}
	for _, key in keys do
		assert(type(key) == "string" and #key > 0 and not allow[key], "Serializer: expected distinct flag names")
		allow[key] = true
	end
	return fixedCodec(`bitflags({table.concat(keys, ",")})`, width, function(value, path)
		if type(value) ~= "table" then
			fail(path, "bitflags")
		end
		for key, fieldValue in next, value do
			if type(key) ~= "string" or not allow[key] or type(fieldValue) ~= "boolean" then
				fail(path, "flag")
			end
		end
	end, function(data, offset, value)
		local mask = 0
		for j = 1, #keys do
			if value[keys[j]] then
				mask += bit32.lshift(1, j - 1)
			end
		end
		writeUnsigned(data, offset, width, mask)
	end, function(data, offset)
		local mask, output = readUnsigned(data, offset, width), {}
		if mask >= 2 ^ #keys then
			fail(nil, "unused flag bits")
		end
		for j = 1, #keys do
			output[keys[j]] = bit32.band(bit32.rshift(mask, j - 1), 1) == 1
		end
		return output
	end, {
		kind = "bitflags",
		keys = keys,
		width = width,
	})
end

function Serializer.enum<T>(values: { T }): Codec<T>
	assert(type(values) == "table" and #values >= 1 and #values <= 65535)
	local width, list, map: { [T]: number }, parts: { string } = if #values > 255 then 2 else 1, table.clone(values), {}, {}
	for i, value in list do
		assert(map[value] == nil)
		map[value], parts[i] = i - 1, tostring(value)
	end
	return fixedCodec(`enum({table.concat(parts, ",")})`, width, function(value, path)
		if map[value] == nil then
			fail(path, "enum")
		end
	end, function(data, offset, value)
		writeUnsigned(data, offset, width, map[value])
	end, function(data, offset)
		local value = list[readUnsigned(data, offset, width) + 1]
		if value == nil then
			fail(nil, "enum")
		end
		return value
	end)
end

function Serializer.optional<C>(inner: C): Codec<Infer<C>?>
	local codec = checkCodec(inner)
	return makeCodec(
		{
			kind = "optional",
			inner = codec,
		},
		`optional({codec.signature})`,
		nil,
		function(value, path, visitor)
			if visitor then
				visitor((path or "value") .. ".present", 1)
			end
			return if value == nil then 1 else 1 + codec.measure(value, path, visitor)
		end,
		function(data, offset, value)
			if value == nil then
				buffer.writeu8(data, offset, 0)
				return offset + 1
			end
			buffer.writeu8(data, offset, 1)
			return codec.write(data, offset + 1, value)
		end,
		function(data, offset)
			local tag = buffer.readu8(data, offset)
			if tag == 0 then
				return nil, offset + 1
			elseif tag == 1 then
				return codec.read(data, offset + 1)
			end
			return fail(nil, "optional")
		end
	)
end

export type function Variants(schema: type)
	local result = types.never
	if schema:is("table") then
		for name, property in schema:properties() do
			local codec = property.read
			local reader = codec and codec:is("table") and codec:readproperty(types.singleton("read"))
			local returns = reader and reader:is("function") and reader:returns().head
			if not returns or not returns[1] then
				error("Invalid variant " .. tostring(name:value()))
			end
			result = types.unionof(result, returns[1])
		end
	end
	return result
end

function Serializer.union<T>(tag: string, schema: T): Codec<Variants<T>>
	assert(type(schema) == "table")
	local variants: { [string]: Codec<any> } = schema
	assert(type(tag) == "string" and #tag > 0 and type(variants) == "table")
	local names: { string } = {}
	for key, codec in next, variants do
		checkCodec(codec)
		table.insert(names, key)
	end
	assert(#names >= 1 and #names <= 255)
	table.sort(names)
	local byName: { [string]: number }, codecs: { Codec<any> }, parts: { string } = {}, {}, {}
	for i, key in names do
		byName[key], codecs[i], parts[i] = i - 1, variants[key], `{key}={variants[key].signature}`
	end
	return makeCodec(
		{
			kind = "union",
			tag = tag,
			names = names,
			codecs = codecs,
		},
		`union({tag}:{table.concat(parts, "|")})`,
		nil,
		function(value, path, visitor)
			if type(value) ~= "table" then
				fail(path, "union")
			end
			local variantIndex = byName[value[tag]]
			if not variantIndex then
				fail(path, "tag")
			end
			if visitor then
				visitor((path or "value") .. "." .. tag, 1)
			end
			return 1 + codecs[variantIndex + 1].measure(value, path, visitor)
		end,
		function(data, offset, value)
			local variantIndex = byName[value[tag]]
			buffer.writeu8(data, offset, variantIndex)
			return codecs[variantIndex + 1].write(data, offset + 1, value)
		end,
		function(data, offset)
			local codec = codecs[buffer.readu8(data, offset) + 1]
			if not codec then
				fail(nil, "union")
			end
			return codec.read(data, offset + 1)
		end
	)
end

function Serializer.map<K, V>(keys: K, values: V, max: number): Codec<{ [Infer<K>]: Infer<V> }>
	checkLimit(max)
	local keyCodec, valueCodec = checkCodec(keys), checkCodec(values)
	return makeCodec(
		{
			kind = "map",
			key = keyCodec,
			val = valueCodec,
			limit = max,
		},
		`map({max},{keyCodec.signature},{valueCodec.signature})`,
		nil,
		function(entries, path, visitor)
			if type(entries) ~= "table" then
				fail(path, "map")
			end
			local length, total = 0, 2
			if visitor then
				visitor((path or "value") .. ".length", 2)
			end
			for key, value in next, entries do
				length += 1
				if length > max then
					fail(path, "map")
				end
				total += keyCodec.measure(key, path, visitor) + valueCodec.measure(value, path, visitor)
			end
			return total
		end,
		function(data, offset, entries)
			local length, at = 0, offset + 2
			for key, value in next, entries do
				length += 1
				at = valueCodec.write(data, keyCodec.write(data, at, key), value)
			end
			buffer.writeu16(data, offset, length)
			return at
		end,
		function(data, offset)
			local length = buffer.readu16(data, offset)
			offset += 2
			if length > max then
				fail(nil, "map")
			end
			local output: { [Infer<K>]: Infer<V> } = {}
			for _ = 1, length do
				local key
				key, offset = keyCodec.read(data, offset)
				if key == nil or output[key] ~= nil then
					fail(nil, "invalid or duplicate map key")
				end
				local value
				value, offset = valueCodec.read(data, offset)
				if value == nil then
					fail(nil, "missing map value")
				end
				output[key] = value
			end
			return output, offset
		end
	)
end

local function array<C>(element: C, max: number, exact: boolean, short: boolean?): Codec<{ Infer<C> }>
	checkLimit(max)
	local elementCodec = checkCodec(element)
	assert(elementCodec.size ~= 0 and (not exact or elementCodec.size))
	local measure, writer, reader, operations = elementCodec.measure, elementCodec.write, elementCodec.read, elementCodec._ops
	local put, get = operations and operations.put, operations and operations.get
	local isBool, isVec, width, prefixSize = elementCodec == Serializer.bool, elementCodec == Serializer.vector3, elementCodec.size or 1, if exact then 0 elseif short then 1 else 2
	return makeCodec(
		{
			kind = "array",
			element = element,
			limit = max,
			exact = exact,
			short = short == true,
		},
		if exact then `fixedArray({max},{elementCodec.signature})` elseif short then `shortArray({max},{elementCodec.signature})` else `array({max},{elementCodec.signature})`,
		if exact then width * max else nil,
		function(items, path: string?, visitor: Visitor?)
			if type(items) ~= "table" then
				fail(path, "array")
			end
			local length, name = #items, path or "value"
			if exact and length ~= max then
				fail(path, `expected exactly {max}`)
			end
			if length > max then
				fail(path, `exceeds {max}`)
			end
			if visitor and not exact then
				visitor(name .. ".length", prefixSize)
			end
			if isBool and not visitor and getmetatable(items) == nil then
				if next(items, if length == 0 then nil else length) ~= nil then
					fail(path, "consecutive")
				end
				for index = 1, length do
					if type(items[index]) ~= "boolean" then
						fail(name .. "[]", "bool")
					end
				end
				return prefixSize + length
			end
			local checkItem = if operations then operations.check else nil
			local itemPath, count, total = name .. "[]", 0, prefixSize
			for key, item in next, items do
				count += 1
				if key ~= count or count > length then
					fail(path, "consecutive")
				end
				if checkItem and not visitor then
					checkItem(item, itemPath)
					total += width
					continue
				end
				total += measure(item, itemPath, visitor)
			end
			if length ~= count then
				fail(path, "holes")
			end
			return total
		end,
		function(data, offset, items)
			local length = #items
			if prefixSize > 0 then
				writeUnsigned(data, offset, prefixSize, length)
				offset += prefixSize
			end
			if isBool then
				local alignedEnd = length - length % 4
				for i = 1, alignedEnd, 4 do
					buffer.writeu32(data, offset, (if items[i] then 1 else 0) + (if items[i + 1] then 256 else 0) + (if items[i + 2] then 65536 else 0) + (if items[i + 3] then 16777216 else 0))
					offset += 4
				end
				for i = alignedEnd + 1, length do
					buffer.writeu8(data, offset, if items[i] then 1 else 0)
					offset += 1
				end
			elseif isVec then
				for i = 1, length do
					local value: any = items[i]
					buffer.writef32(data, offset, value.X)
					buffer.writef32(data, offset + 4, value.Y)
					buffer.writef32(data, offset + 8, value.Z)
					offset += 12
				end
			elseif put then
				for i = 1, length do
					put(data, offset, items[i])
					offset += width
				end
			else
				for i = 1, length do
					offset = writer(data, offset, items[i])
				end
			end
			return offset
		end,
		function(data, offset)
			local length = if exact then max else readUnsigned(data, offset, prefixSize)
			if length > max then
				fail(nil, "limit")
			end
			offset += prefixSize
			if length * width > buffer.len(data) - offset then
				fail(nil, "truncated")
			end
			local output: any = table.create(length)
			if isBool then
				local alignedEnd = length - length % 4
				for i = 1, alignedEnd, 4 do
					local word = buffer.readu32(data, offset)
					if bit32.band(word, 0xFEFEFEFE) ~= 0 then
						fail(nil, "bool")
					end
					output[i], output[i + 1], output[i + 2], output[i + 3] = bit32.band(word, 1) == 1, bit32.band(word, 256) ~= 0, bit32.band(word, 65536) ~= 0, bit32.band(word, 16777216) ~= 0
					offset += 4
				end
				for i = alignedEnd + 1, length do
					local byte = buffer.readu8(data, offset)
					if byte > 1 then
						fail(nil, "bool")
					end
					output[i] = byte == 1
					offset += 1
				end
			elseif get then
				for i = 1, length do
					output[i] = get(data, offset)
					offset += width
				end
			else
				for i = 1, length do
					output[i], offset = reader(data, offset)
					if output[i] == nil then
						fail(nil, "missing array item")
					end
				end
			end
			return output, offset
		end,
		{
			_shape = table.freeze({
				element = element,
				limit = max,
				exact = exact,
				prefix = prefixSize,
			}),
		}
	)
end

function Serializer.array<C>(element: C, limit: number): Codec<{ Infer<C> }>
	return array(element, limit, false)
end

function Serializer.shortArray<C>(element: C, limit: number): Codec<{ Infer<C> }>
	checkLimit(limit, 255)
	return array(element, limit, false, true)
end

function Serializer.fixedArray<C>(element: C, count: number): Codec<{ Infer<C> }>
	checkLimit(count)
	assert(count > 0)
	return array(element, count, true)
end

function Serializer.columns<T>(schema: T, max: number): Codec<Columns<InferStruct<T>>>
	checkLimit(max)
	assert(type(schema) == "table")
	local schemaFields: { [string]: RuntimeCodec } = schema
	local keys: { string }, codecs: { RuntimeCodec }, parts: { string }, stride = {}, {}, {}, 0
	for key, codec in next, schemaFields do
		assert(type(key) == "string" and #key > 0, "Serializer: expected a column name")
		checkCodec(codec)
		assert(codec.size and codec.size > 0, "Serializer: expected a fixed-width column")
		table.insert(keys, key)
	end
	assert(#keys > 0, "Serializer: expected at least one column")
	table.sort(keys)
	for i, key in keys do
		local codec = schemaFields[key]
		codecs[i] = codec
		stride += assert(codec.size)
		parts[i] = `{#key}:{key}={codec.signature}`
	end
	local prefixSize = if max <= 255 then 1 else 2
	return makeCodec(
		{
			kind = "columns",
			keys = keys,
			codecs = codecs,
			limit = max,
			short = prefixSize == 1,
			stride = stride,
		},
		"columns(" .. max .. "){" .. table.concat(parts, ",") .. "}",
		nil,
		function(cols, path, visitor)
			if type(cols) ~= "table" or getmetatable(cols) ~= nil then
				fail(path, "columns")
			end
			local count = 0
			for _ in next, cols do
				count += 1
			end
			if count ~= #keys then
				fail(path, "unexpected column count")
			end
			local length: number? = nil
			if visitor then
				visitor((path or "value") .. ".length", prefixSize)
			end
			for i, key in keys do
				local column = rawget(cols, key)
				if type(column) ~= "table" or getmetatable(column) ~= nil or next(column, if #column == 0 then nil else #column) ~= nil then
					fail(path, "expected dense column " .. key)
				end
				if length == nil then
					length = #column
					if #column > max then
						fail(path, "limit")
					end
				elseif #column ~= length then
					fail(path, "mismatch")
				end
				local codec = codecs[i]
				local checkValue = codec._ops and codec._ops.check
				if checkValue and not visitor then
					for j = 1, #column do
						checkValue(column[j], key)
					end
				else
					for j = 1, #column do
						codec.measure(column[j], (path or "value") .. "." .. key .. "[]", visitor)
					end
				end
			end
			return prefixSize + (length or 0) * stride
		end,
		function(data, offset, cols)
			local length = #cols[keys[1]]
			writeUnsigned(data, offset, prefixSize, length)
			offset += prefixSize
			for i, key in keys do
				local column, codec = cols[key], codecs[i]
				local put, width = codec._ops and codec._ops.put, codec.size or 0
				if put then
					for j = 1, length do
						put(data, offset, column[j])
						offset += width
					end
				else
					for j = 1, length do
						offset = codec.write(data, offset, column[j])
					end
				end
			end
			return offset
		end,
		function(data, offset)
			local length = readUnsigned(data, offset, prefixSize)
			offset += prefixSize
			if length > max or offset + length * stride > buffer.len(data) then
				fail(nil, "columns")
			end
			local output: any = {}
			for i, key in keys do
				local codec = codecs[i]
				local get, width, column = codec._ops and codec._ops.get, codec.size or 0, table.create(length)
				if get then
					for j = 1, length do
						column[j] = get(data, offset)
						offset += width
					end
				else
					for j = 1, length do
						column[j], offset = codec.read(data, offset)
					end
				end
				output[key] = column
			end
			return output, offset
		end
	)
end

local function record<T>(schema: T, project: boolean): Codec<InferStruct<T>>
	assert(type(schema) == "table")
	local schemaFields: { [string]: RuntimeCodec } = schema
	local fields: { [string]: RuntimeCodec }, keys: { string } = {}, {}
	for fieldName, codec in next, schemaFields do
		assert(type(fieldName) == "string" and #fieldName > 0)
		checkCodec(codec)
		fields[fieldName] = codec
		table.insert(keys, fieldName)
	end
	table.sort(keys)
	local fieldCount, parts: { string }, fieldCodecs: { RuntimeCodec }, checks: { (any, string?) -> () }, puts: { (buffer, number, any) -> () }, gets: { (buffer, number) -> any }, offsets: { number }, template: { [string]: unknown }, width: number?, flat = #keys, {}, {}, {}, {}, {}, {}, {}, 0, true
	for i, key in keys do
		local codec = fields[key]
		fieldCodecs[i], template[key], parts[i] = codec, false, `{#key}:{key}={codec.signature}`
		local operations = codec._ops
		if flat and operations and width and codec.size then
			offsets[i], checks[i], puts[i], gets[i] = width, operations.check, operations.put, operations.get
		else
			flat = false
		end
		width = if width and codec.size then width + codec.size else nil
	end
	local fixedWidth: number = width or 0
	table.freeze(template)
	local lastPath: string?, labels: { string } = nil, {}
	return makeCodec(
		{
			kind = "struct",
			keys = keys,
			fields = fields,
			project = project,
		},
		(if project then "pick{" else "struct{") .. table.concat(parts, ",") .. "}",
		width,
		function(value, path: string?, visitor: Visitor?)
			if type(value) ~= "table" then
				fail(path, "table")
			end
			local root = path or "value"
			if not project then
				for key in next, value do
					if type(key) ~= "string" or not fields[key] then
						fail(root .. "." .. tostring(key), "undeclared")
					end
				end
			end
			if lastPath ~= root then
				lastPath = root
				labels = {}
				for i = 1, fieldCount do
					labels[i] = root .. "." .. keys[i]
				end
			end
			local names, total = labels, 0
			for i = 1, fieldCount do
				local fieldValue = rawget(value, keys[i])
				if fieldValue == nil and fieldCodecs[i]._meta.kind ~= "optional" then
					fail(names[i], "missing")
				end
				if flat and not visitor then
					checks[i](fieldValue, names[i])
				else
					total += fieldCodecs[i].measure(fieldValue, names[i], visitor)
				end
			end
			return if flat and not visitor then fixedWidth else total
		end,
		function(data: buffer, offset: number, value): number
			if flat then
				for i = 1, fieldCount do
					puts[i](data, offset + offsets[i], value[keys[i]])
				end
				return offset + fixedWidth
			end
			for i = 1, fieldCount do
				offset = fieldCodecs[i].write(data, offset, value[keys[i]])
			end
			return offset
		end,
		function(data: buffer, offset: number): (any, number)
			local output = table.clone(template)
			if flat then
				for i = 1, fieldCount do
					output[keys[i]] = gets[i](data, offset + offsets[i])
				end
				return output, offset + fixedWidth
			end
			for i = 1, fieldCount do
				output[keys[i]], offset = fieldCodecs[i].read(data, offset)
			end
			return output, offset
		end,
		{
			_shape = table.freeze({
				fields = table.freeze(fields),
				project = project,
			}),
		}
	)
end

function Serializer.struct<T>(schema: T): Codec<InferStruct<T>>
	return record(schema, false)
end

function Serializer.pick<T>(schema: T): Codec<InferStruct<T>>
	return record(schema, true)
end

function Serializer.native(max: number): Codec<unknown>
	checkLimit(max)
	local service: any = game:GetService("SerializationService")
	local function encodeNative(value: unknown, path: string?, visitor: Visitor?): (buffer, number)
		if value == nil then
			fail(path, "nil")
		end
		local ok, raw = pcall(function()
			return service:SerializeValue(value)
		end)
		if not ok then
			fail(path, tostring(raw))
		end
		return raw, reportLength(buffer.len(raw), max, path, visitor)
	end
	return makeCodec(
		{
			kind = "native",
			limit = max,
		},
		`native({max})`,
		nil,
		function(value, path, visitor)
			local _, length = encodeNative(value, path, visitor)
			return length
		end,
		function(data, offset, value)
			local raw = encodeNative(value)
			local length = buffer.len(raw)
			buffer.writeu16(data, offset, length)
			buffer.copy(data, offset + 2, raw)
			return offset + 2 + length
		end,
		function(data, offset)
			local length = buffer.readu16(data, offset)
			if length > max or length > buffer.len(data) - offset - 2 then
				fail(nil, "native")
			end
			local raw = buffer.create(length)
			buffer.copy(raw, 0, data, offset + 2, length)
			local value: unknown = service:DeserializeValue(raw)
			if value == nil then
				fail(nil, "nil")
			end
			return value, offset + 2 + length
		end,
		{
			prepare = function(value: unknown, path: string?, visitor: Visitor?): buffer
				local raw, length = encodeNative(value, path, visitor)
				local encoded = buffer.create(length)
				buffer.writeu16(encoded, 0, length - 2)
				buffer.copy(encoded, 2, raw)
				return encoded
			end,
		}
	)
end

function Serializer.view(recordCodec: any): (buffer, number?) -> any
	checkCodec(recordCodec)
	if recordCodec.makeView then
		return recordCodec.makeView
	end
	local metadata = recordCodec._meta
	assert(metadata and metadata.kind == "struct")
	local offsets: { [string]: number }, position = {}, 0
	for _, key in metadata.keys do
		local codec = metadata.fields[key]
		offsets[key] = position
		if codec.size then
			position += codec.size
		else
			break
		end
	end
	return function(data: buffer, base: number?): any
		local source, at = data, base or 0
		local value: any = {
			_bind = function(nextBuffer: buffer, nextOffset: number)
				source, at = nextBuffer, nextOffset
			end,
		}
		for _, key in metadata.keys do
			local codec, offset = metadata.fields[key], offsets[key]
			if offset then
				value[key] = function()
					return (codec.read(source, at + offset))
				end
			end
		end
		return value
	end
end

function Serializer.bind<C>(source: C, compiled: Bindings): Codec<Infer<C>>
	local codec = checkCodec(source)
	local specialize = compiled[codec.signature]
	return if specialize then specialize(codec) else codec
end

function Serializer.encode<T>(codec: Codec<T>, value: T, path: string?, visit: Visitor?): buffer
	if codec.prepare then
		return codec.prepare(value, path, visit)
	end
	if not visit and codec.writeChecked then
		local length = codec.size or (codec.byteCount and codec.byteCount(value, path))
		if length then
			local encoded = buffer.create(length)
			if codec.writeChecked(encoded, 0, value, path) ~= length then
				fail(path, "size")
			end
			return encoded
		end
	end
	local length = codec.measure(value, path, visit)
	local encoded = buffer.create(length)
	if codec.write(encoded, 0, value) ~= length then
		fail(path, "size")
	end
	return encoded
end

function Serializer.decode<C>(
	codec: C & {
		read read: (buffer, number) -> (any, number),
	},
	data: buffer
): Infer<C>
	local value, endOffset = codec.read(data, 0)
	if endOffset ~= buffer.len(data) then
		fail(nil, "trailing")
	end
	return value
end
return table.freeze(Serializer)
