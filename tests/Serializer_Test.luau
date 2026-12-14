--!strict
-- The same contract runs with native Vector3 in Studio and injected Vector3 in Lune.
type Register = (string, () -> ()) -> ()

local function rejects(callback: () -> (), path: string?)
	local ok, reason = pcall(callback)
	assert(not ok, "Expected the operation to fail")
	if path then
		assert(string.find(tostring(reason), path, 1, true), `Expected {path} in {reason}`)
	end
end

local function equal(actual: any, expected: any)
	assert(actual == expected, `Expected {expected}, got {actual}`)
end

return function(register: Register, serializer: any, Vec: any, native: boolean?)
	register("Variable-length integers reject overflow and redundant high bytes", function()
		for _, codec in { serializer.varint, serializer.zigzag } do
			for _, bytes in { "\128\0", "\255\255\255\255\16", "\128\128\128\128\128" } do
				rejects(function()
					serializer.decode(codec, buffer.fromstring(bytes))
				end)
			end
		end
		assert(serializer.decode(serializer.varint, buffer.fromstring("\255\255\255\255\15")) == 4294967295)
		assert(serializer.decode(serializer.zigzag, buffer.fromstring("\255\255\255\255\15")) == -2147483648)
	end)

	register("Maps and arrays reject entries that would disappear on decode", function()
		local map = serializer.map(serializer.u8, serializer.bool, 2)
		rejects(function()
			serializer.decode(map, buffer.fromstring("\2\0\7\0\7\1"))
		end)
		rejects(function()
			serializer.decode(serializer.array(serializer.optional(serializer.u8), 2), buffer.fromstring("\1\0\0"))
		end)
		rejects(function()
			serializer.decode(serializer.map(serializer.u8, serializer.optional(serializer.u8), 1), buffer.fromstring("\1\0\1\0"))
		end)
	end)

	register("Bit flags require distinct names and zero unused bits", function()
		rejects(function()
			serializer.bitflags({ "active", "active" })
		end)
		local flags = serializer.bitflags({ "active" })
		rejects(function()
			serializer.decode(flags, buffer.fromstring("\2"))
		end)
		assert(serializer.decode(flags, buffer.fromstring("\1")).active)
	end)

	local function test(name: string, run: () -> ())
		register("Serializer / " .. name, run)
	end

	-- Test signed and unsigned endpoints as well as their encoded widths.
	local function integer(name: string, codec: any, width: number, minimum: number, maximum: number)
		test(name .. " preserves both endpoints", function()
			for _, value in { minimum, 0, maximum } do
				local data = serializer.encode(codec, value)
				equal(buffer.len(data), width)
				equal(serializer.decode(codec, data), value)
			end
		end)

		-- Integer encoders should never silently wrap or truncate.
		test(name .. " rejects out-of-range and fractional values", function()
			for _, value in { minimum - 1, maximum + 1, 0.5 } do
				rejects(function()
					serializer.encode(codec, value)
				end)
			end
		end)
	end

	integer("u8", serializer.u8, 1, 0, 255)
	integer("u16", serializer.u16, 2, 0, 65535)
	integer("u32", serializer.u32, 4, 0, 4294967295)
	integer("i16", serializer.i16, 2, -32768, 32767)
	integer("i32", serializer.i32, 4, -2147483648, 2147483647)

	-- Choose a double that binary32 cannot represent exactly.
	test("floating point widths preserve their declared precision", function()
		local data = serializer.encode(serializer.f32, -42.125)
		local precise = 1 + 2 ^ -40
		local wide = serializer.encode(serializer.f64, precise)
		equal(buffer.len(data), 4)
		equal(buffer.len(wide), 8)
		equal(serializer.decode(serializer.f32, data), -42.125)
		equal(serializer.decode(serializer.f64, wide), precise)
	end)

	-- A false field is present and must not be mistaken for nil.
	test("a false field survives a struct round trip", function()
		local codec = serializer.struct({
			active = serializer.bool,
			visible = serializer.bool,
		})
		local row = serializer.decode(codec, serializer.encode(codec, {
			active = false,
			visible = true,
		}))
		equal(row.active, false)
		equal(row.visible, true)
	end)

	-- Keep the movement wire layout compatible across separate declarations.
	test("movement uses a sorted 14-byte layout", function()
		local send = serializer.struct({
			position = serializer.vector3,
			id = serializer.u16,
		})
		local receive = serializer.struct({
			id = serializer.u16,
			position = serializer.vector3,
		})
		local position = Vec.new(10.25, -6.5, 42)
		local data = serializer.encode(send, {
			id = 513,
			position = position,
		})
		equal(send.signature, receive.signature)
		equal(buffer.len(data), 14)
		equal(buffer.readu16(data, 0), 513)
		equal(buffer.readf32(data, 2), 10.25)
		equal(buffer.readf32(data, 6), -6.5)
		equal(buffer.readf32(data, 10), 42)
		local row = serializer.decode(receive, data)
		equal(row.id, 513)
		equal(row.position, position)
	end)

	-- Invalid field values need enough context for a caller to find them.
	test("a missing required field names its path", function()
		local codec = serializer.struct({
			id = serializer.u16,
			position = serializer.vector3,
		})
		rejects(function()
			serializer.encode(codec, {
				position = Vec.new(0, 0, 0),
			}, "Move")
		end, "Move.id")
	end)

	-- Undeclared fields must not disappear without an error.
	test("extra struct fields are rejected", function()
		local codec = serializer.struct({
			id = serializer.u16,
		})
		rejects(function()
			serializer.encode(codec, {
				id = 1,
				score = 5,
			})
		end)
	end)

	-- String limits apply to the bytes including embedded zeros.
	test("string size counts UTF-8 bytes and retains NULs", function()
		local codec = serializer.string(3)
		local value = "\u{00E9}\0"
		local data = serializer.encode(codec, value)
		equal(buffer.len(data), 5)
		equal(buffer.readu16(data, 0), 3)
		equal(serializer.decode(codec, data), value)
		rejects(function()
			serializer.encode(codec, value .. "!")
		end)
	end)

	-- Empty collections still carry their size prefix.
	test("empty arrays round trip with a zero count", function()
		local codec = serializer.array(serializer.u16, 2)
		local data = serializer.encode(codec, {})
		equal(buffer.len(data), 2)
		equal(buffer.readu16(data, 0), 0)
		equal(#serializer.decode(codec, data), 0)
	end)

	-- Check array limits in both directions using valid data from a larger schema.
	test("array bounds apply to both encode and decode", function()
		local rows = { 1, 2, 3 }
		local small = serializer.array(serializer.u8, 2)
		local data = serializer.encode(serializer.array(serializer.u8, 3), rows)
		rejects(function()
			serializer.encode(small, rows)
		end)
		rejects(function()
			serializer.decode(small, data)
		end)
	end)

	-- Offset operations are designed for adjacent data in one buffer.
	test("read and write preserve neighboring bytes and return the next offset", function()
		local codec = serializer.string(8)
		local data = buffer.create(10)
		buffer.fill(data, 0, 255)
		equal(codec.measure("cat"), 5)
		equal(codec.write(data, 2, "cat"), 7)
		local value, nextOffset = codec.read(data, 2)
		equal(value, "cat")
		equal(nextOffset, 7)
		equal(buffer.readu8(data, 1), 255)
		equal(buffer.readu8(data, 7), 255)
	end)

	-- The top-level decoder must consume exactly one record.
	test("short arrays distinguish the last valid count from overflow", function()
		local codec = serializer.shortArray(serializer.u8, 255)
		local values = table.create(255, 37)
		local data = serializer.encode(codec, values)
		equal(buffer.len(data), 256)
		equal(buffer.readu8(data, 0), 255)
		equal(serializer.decode(codec, data)[255], 37)
		values[256] = 1
		rejects(function()
			serializer.encode(codec, values)
		end)
	end)

	test("nested variable records reject every truncated prefix and trailing data", function()
		local codec = serializer.struct({
			items = serializer.shortArray(serializer.string(8), 4),
			id = serializer.u16,
		})
		local bytes = buffer.tostring(serializer.encode(codec, {
			id = 7,
			items = { "", "a\0b", "last" },
		}))
		for size = 0, #bytes - 1 do
			rejects(function()
				serializer.decode(codec, buffer.fromstring(string.sub(bytes, 1, size)))
			end)
		end
		rejects(function()
			serializer.decode(codec, buffer.fromstring(bytes .. "\0"))
		end, "trailing")
		equal(serializer.decode(codec, buffer.fromstring(bytes)).items[2], "a\0b")
	end)

	test("incomplete and trailing bytes fail decoding", function()
		local codec = serializer.struct({
			id = serializer.u16,
			score = serializer.u32,
		})
		for _, length in { 5, 7 } do
			rejects(function()
				serializer.decode(codec, buffer.create(length))
			end)
		end
	end)

	-- Prefixes and leaf fields together must explain all encoded bytes.
	test("the byte breakdown aggregates repeated paths", function()
		local codec = serializer.struct({
			id = serializer.u16,
			names = serializer.array(serializer.string(5), 2),
		})
		local sample = {
			id = 7,
			names = { "A", "Bee" },
		}
		local fields: { [string]: number } = {}
		local total = 0
		local size = codec.measure(sample, "Move", function(path: string, bytes: number)
			fields[path] = (fields[path] or 0) + bytes
			total += bytes
		end)
		equal(fields["Move.id"], 2)
		equal(fields["Move.names.length"], 2)
		equal(fields["Move.names[].length"], 4)
		equal(fields["Move.names[]"], 4)
		equal(total, 12)
		equal(size, total)
		equal(buffer.len(serializer.encode(codec, sample)), size)
	end)

	-- Compact positions cost six bytes with at most half a step of rounding error.
	test("quantized movement stays within the declared precision", function()
		local codec = serializer.quantizedVector3(0.01)
		local position = Vec.new(11.234, -78.128, 0.006)
		local data = serializer.encode(codec, position)
		local decoded = serializer.decode(codec, data)
		equal(buffer.len(data), 6)
		assert(math.abs(decoded.X - position.X) <= 0.005)
		assert(math.abs(decoded.Y - position.Y) <= 0.005)
		assert(math.abs(decoded.Z - position.Z) <= 0.005)
	end)

	-- Coordinates must fit the configured cell range.
	test("quantized movement rejects overflow", function()
		local codec = serializer.quantizedVector3(0.01)
		rejects(function()
			serializer.encode(codec, Vec.new(328, 0, 0))
		end)
	end)

	test("flat arrays validate keys, values and overflow without extra passes", function()
		local codec = serializer.array(serializer.u16, 4)
		for _, invalid in
			{ {
				[1] = 2,
				[3] = 5,
			}, {
				[1] = 3,
				[0] = 6,
			}, {
				[1] = 3,
				label = 7,
			}, {
				[1] = 2.25,
			} }
		do
			rejects(function()
				serializer.encode(codec, invalid)
			end)
		end
		local values = { 3, 2, 1, 0 }
		local data = serializer.encode(codec, values)
		equal(buffer.len(data), 10)
		equal(table.concat(serializer.decode(codec, data), ","), "3,2,1,0")
	end)

	test("flat records preserve offsets, field checks and visitor labels during reentry", function()
		local codec = serializer.struct({
			a = serializer.bool,
			b = serializer.u16,
			c = serializer.f32,
		})
		local value = {
			a = false,
			b = 513,
			c = 3.5,
		}
		local paths = {}
		local bytes = codec.measure(value, "Outer", function(path: string, _: number)
			table.insert(paths, path)
			if path == "Outer.a" then
				codec.measure(value, "Inner")
			end
		end)
		equal(table.concat(paths, ","), "Outer.a,Outer.b,Outer.c")
		equal(bytes, 7)
		local data = buffer.create(10)
		buffer.fill(data, 0, 255)
		equal(codec.write(data, 2, value), 9)
		equal(buffer.readu8(data, 1), 255)
		equal(buffer.readu8(data, 9), 255)
		local result, at = codec.read(data, 2)
		equal(at, 9)
		equal(result.a, false)
		equal(result.b, value.b)
		equal(result.c, value.c)
		rejects(function()
			codec.measure({
				a = false,
				b = -1,
				c = 0,
			}, "Outer")
		end, "Outer.b")
		buffer.writeu8(data, 2, 2)
		rejects(function()
			codec.read(data, 2)
		end)
	end)

	test("zero-width and variable-width records retain their layouts", function()
		local empty = serializer.struct({})
		equal(buffer.len(serializer.encode(empty, {})), 0)
		equal(next(serializer.decode(empty, buffer.create(0))), nil)
		local mixed = serializer.struct({
			active = serializer.bool,
			ids = serializer.array(serializer.u16, 4),
			name = serializer.string(8),
		})
		local data = serializer.encode(mixed, {
			active = false,
			ids = { 42 },
			name = "Test",
		})
		equal(buffer.len(data), 11)
		local result = serializer.decode(mixed, data)
		equal(result.active, false)
		equal(result.ids[1], 42)
		equal(result.name, "Test")
	end)

	test("quantization checks signed half-step boundaries and non-finite coordinates", function()
		local codec = serializer.quantizedVector3(1)
		local value = Vec.new(-32768.25, 32767.25, -0.5)
		local result = serializer.decode(codec, serializer.encode(codec, value))
		equal(result.X, -32768)
		equal(result.Y, 32767)
		equal(result.Z, -1)
		for _, bad in { -32768.5, 32767.5, 0 / 0, math.huge, -math.huge } do
			rejects(function()
				serializer.encode(codec, Vec.new(bad, 0, 0))
			end)
		end
		local raw = buffer.create(12)
		buffer.writef32(raw, 4, 0 / 0)
		rejects(function()
			serializer.decode(serializer.vector3, raw)
		end)
	end)

	if native then
		test("native framing is independent of reentrant measurement and mutation", function()
			local codec = serializer.native(512)
			local sample = {
				id = 7,
			}
			local total = 0
			local data = serializer.encode(codec, sample, "Message", function(path: string, bytes: number)
				total += bytes
				if path == "Message.length" then
					sample.id = 8
					equal(serializer.decode(codec, serializer.encode(codec, sample)).id, 8)
				end
			end)
			equal(total, buffer.len(data))
			equal(buffer.readu16(data, 0) + 2, total)
			equal(serializer.decode(codec, data).id, 7)
			equal(serializer.decode(codec, serializer.encode(codec, sample)).id, 8)
			rejects(function()
				serializer.encode(codec, nil)
			end)
		end)

		-- Only Studio supplies the engine's general-purpose value serializer.
		test("native values retain vectors and respect their byte limit", function()
			local codec = serializer.native(512)
			local sample = {
				id = 7,
				position = Vec.new(1, 2, 3),
			}
			local data = serializer.encode(codec, sample)
			local row = serializer.decode(codec, data)
			equal(row.id, sample.id)
			equal(row.position, sample.position)
			equal(codec.measure(sample), buffer.len(data))
			rejects(function()
				serializer.encode(serializer.native(1), sample)
			end)
		end)
	end
end
