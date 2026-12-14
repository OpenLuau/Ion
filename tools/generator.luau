--!strict
-- Emit matching readers and writers for supported schema layouts.
type WriterMode = "checked" | "unchecked" | "types"
type Metadata = {
	kind: string,
	keys: { string },
	fields: { [string]: SchemaCodec },
	element: SchemaCodec,
	inner: SchemaCodec,
	codecs: { SchemaCodec },
	[string]: any,
}
type SchemaCodec = {
	signature: string,
	size: number?,
	_meta: Metadata,
}
local reserved: { [string]: boolean } = {}
for word in ("and break do else elseif end false for function if in local nil not or repeat return then true until while"):gmatch("%a+") do
	reserved[word] = true
end

local function fieldKey(name: string): string
	return if reserved[name] then `["{name}"]` else name
end

local function property(object: string, name: string): string
	return if reserved[name] or not name:match("^[%a_][%w_]*$") then `{object}[{string.format("%q", name)}]` else `{object}.{name}`
end

local function sorted<T>(items: { [string]: T }): { string }
	local keys = {}
	for key in items do
		table.insert(keys, key)
	end
	table.sort(keys)
	return keys
end

local function offsetExpr(base: string, offset: number): string
	return if offset == 0 then base else `{base} + {offset}`
end

local NUM: { [string]: { number } } = {
	u8 = { 0, 255 },
	u16 = { 0, 65535 },
	u32 = { 0, 4294967295 },
	i8 = { -128, 127 },
	i16 = { -32768, 32767 },
	i32 = { -2147483648, 2147483647 },
}
local function isPrim(metadata: Metadata): boolean
	if not metadata then
		return false
	end
	local kind = metadata.kind
	return NUM[kind] ~= nil or kind == "f32" or kind == "f64" or kind == "bool" or kind == "vector3" or kind == "vector2" or kind == "color3" or metadata.op == 11 or metadata.op == 12
end

return function(serializer: any, schema: (any) -> any, strictOnly: boolean?, hot: { [string]: boolean | number }?): string
	local schemas, specialized: { [string]: boolean | number } = schema(serializer), {}
	if hot then
		for name, enabled in hot do
			if enabled and schemas[name] then
				specialized[schemas[name].signature] = enabled
			end
		end
	end
	local lines: { string }, nextId = {}, 0
	local function emit(line: string)
		table.insert(lines, line)
	end
	local function temporary(prefix: string): string
		nextId += 1
		return prefix .. nextId
	end

	local function canCompile(codec: SchemaCodec): boolean
		local metadata = codec._meta
		if not metadata then
			return false
		end
		local kind = metadata.kind
		if isPrim(metadata) or kind == "string" or kind == "bytes" or kind == "bitarray" then
			return true
		elseif kind == "array" then
			return canCompile(metadata.element)
		elseif kind == "optional" then
			return canCompile(metadata.inner)
		elseif kind == "columns" then
			if #metadata.keys == 0 then
				return false
			end
			for i, name in metadata.keys do
				if not name:match("^[%a_][%w_]*$") or not isPrim(metadata.codecs[i]._meta) then
					return false
				end
			end
			return true
		elseif kind == "struct" then
			if #metadata.keys == 0 or #metadata.keys > 48 then
				return false
			end
			for _, name in metadata.keys do
				if not name:match("^[%a_][%w_]*$") or not canCompile(metadata.fields[name]) then
					return false
				end
			end
			return true
		end
		return false
	end
	local function isDiscrete(codec: SchemaCodec): boolean
		local metadata = codec._meta
		if not metadata then
			return false
		end
		if NUM[metadata.kind] or metadata.kind == "bool" then
			return true
		end
		if metadata.kind == "struct" then
			for _, kind in metadata.keys do
				if not isDiscrete(metadata.fields[kind]) then
					return false
				end
			end
			return true
		end
		return false
	end
	local function hasProject(codec: SchemaCodec): boolean
		local metadata = codec._meta
		if not metadata then
			return false
		end
		if metadata.project then
			return true
		end
		if metadata.kind == "array" then
			return hasProject(metadata.element)
		elseif metadata.kind == "optional" then
			return hasProject(metadata.inner)
		elseif metadata.kind == "struct" then
			for _, kind in metadata.keys do
				if hasProject(metadata.fields[kind]) then
					return true
				end
			end
		end
		return false
	end
	local function supportsTypes(codec: SchemaCodec): boolean
		local metadata = codec._meta
		if not metadata then
			return false
		end
		if metadata.op == 11 or metadata.op == 12 then
			return false
		end
		if metadata.kind == "array" then
			return supportsTypes(metadata.element)
		elseif metadata.kind == "columns" then
			for _, columnCodec in metadata.codecs do
				if not supportsTypes(columnCodec) then
					return false
				end
			end
		elseif metadata.kind == "struct" then
			for _, kind in metadata.keys do
				if not supportsTypes(metadata.fields[kind]) then
					return false
				end
			end
		end
		return true
	end
	local function hasVec3(codec: SchemaCodec): boolean
		local metadata = codec._meta
		if not metadata then
			return false
		end
		if metadata.kind == "vector3" then
			return true
		end
		if metadata.kind == "struct" then
			for _, kind in metadata.keys do
				if hasVec3(metadata.fields[kind]) then
					return true
				end
			end
		end
		return false
	end
	local function allPrimStruct(metadata: Metadata): boolean
		for _, fieldName in metadata.keys do
			if not isPrim(metadata.fields[fieldName]._meta) then
				return false
			end
		end
		return true
	end

	local function emitByteCount(codec: SchemaCodec, expression: string, outV: string, indent: string, reject: string)
		if codec.size then
			emit(`{indent}{outV} += {codec.size}`)
			return
		end
		local metadata = codec._meta
		if metadata.kind == "string" then
			emit(`{indent}if type({expression}) ~= "string" or #{expression} > {metadata.limit} then {reject} end; {outV} += 2 + #{expression}`)
		elseif metadata.kind == "bytes" then
			emit(`{indent}if typeof({expression}) ~= "buffer" or buffer.len({expression}) > {metadata.limit} then {reject} end; {outV} += 2 + buffer.len({expression})`)
		elseif metadata.kind == "bitarray" then
			emit(`{indent}if type({expression}) ~= "table" or #{expression} > {metadata.limit} then {reject} end; {outV} += 2 + bit32.rshift(#{expression} + 7, 3)`)
		elseif metadata.kind == "optional" then
			emit(`{indent}{outV} += 1; if {expression} ~= nil then`)
			emitByteCount(metadata.inner, expression, outV, indent .. "\t", reject)
			emit(`{indent}end`)
		elseif metadata.kind == "columns" then
			local prefix, lengthVar = if metadata.short then 1 else 2, temporary("n")
			emit(`{indent}if type({expression}) ~= "table" or type({property(expression, metadata.keys[1])}) ~= "table" then {reject} end; local {lengthVar} = #{property(expression, metadata.keys[1])}; if {lengthVar} > {metadata.limit} then {reject} end`)
			for i = 2, #metadata.keys do
				emit(`{indent}if type({property(expression, metadata.keys[i])}) ~= "table" or #{property(expression, metadata.keys[i])} ~= {lengthVar} then {reject} end`)
			end
			emit(`{indent}{outV} += {prefix} + {lengthVar} * {metadata.stride}`)
		elseif metadata.kind == "array" then
			local prefix = if metadata.exact then 0 elseif metadata.short then 1 else 2
			emit(`{indent}if type({expression}) ~= "table" or getmetatable({expression}) ~= nil or #{expression} > {metadata.limit} then {reject} end`)
			if metadata.element.size then
				emit(`{indent}{outV} += {prefix} + #{expression} * {metadata.element.size}`)
			else
				if prefix > 0 then
					emit(`{indent}{outV} += {prefix}`)
				end
				local indexVar = temporary("i")
				emit(`{indent}for {indexVar} = 1, #{expression} do`)
				local item = temporary("item")
				emit(`{indent}\tlocal {item} = {expression}[{indexVar}]`)
				emitByteCount(metadata.element, item, outV, indent .. "\t", reject)
				emit(`{indent}end`)
			end
		elseif metadata.kind == "struct" then
			emit(`{indent}if type({expression}) ~= "table" or getmetatable({expression}) ~= nil then {reject} end`)
			local fields = 0
			for _, key in metadata.keys do
				local fieldCodec = metadata.fields[key]
				if fieldCodec.size then
					fields += assert(fieldCodec.size)
				else
					local fieldValue = temporary("f")
					emit(`{indent}local {fieldValue} = {property(expression, key)}`)
					emitByteCount(fieldCodec, fieldValue, outV, indent, reject)
				end
			end
			if fields > 0 then
				emit(`{indent}{outV} += {fields}`)
			end
		end
	end

	local function emitWriteAt(codec: SchemaCodec, valueExpr: string, bVar: string, pVar: string, offset: number, indent: string, mode: WriterMode, reject: string, vecSum: string?)
		local metadata = codec._meta
		local kind, checked, typesOnly, position = metadata.kind, mode == "checked", mode == "types", offsetExpr(pVar, offset)
		local function guard(cond: string)
			if checked then
				emit(`{indent}if {cond} then {reject} end`)
			end
		end
		local bounds = NUM[kind]
		if bounds then
			if typesOnly then
				emit(`{indent}if type({valueExpr}) ~= "number" then error("Ion: number", 2) end`)
			elseif bounds[1] == 0 then
				guard(`type({valueExpr}) ~= "number" or bit32.band({valueExpr}, {bounds[2]}) ~= {valueExpr}`)
			else
				guard(`type({valueExpr}) ~= "number" or {valueExpr} < {bounds[1]} or {valueExpr} > {bounds[2]} or math.floor({valueExpr}) ~= {valueExpr}`)
			end
			emit(`{indent}buffer.write{kind}({bVar}, {position}, {valueExpr})`)
		elseif kind == "f32" then
			if typesOnly then
				emit(`{indent}if type({valueExpr}) ~= "number" then error("Ion: number", 2) end`)
			else
				guard(`type({valueExpr}) ~= "number" or not (math.abs({valueExpr}) <= MAX_F32)`)
			end
			emit(`{indent}buffer.writef32({bVar}, {position}, {valueExpr})`)
		elseif kind == "f64" then
			if typesOnly then
				emit(`{indent}if type({valueExpr}) ~= "number" then error("Ion: number", 2) end`)
			else
				guard(`type({valueExpr}) ~= "number" or {valueExpr} - {valueExpr} ~= 0`)
			end
			emit(`{indent}buffer.writef64({bVar}, {position}, {valueExpr})`)
		elseif kind == "bool" then
			if typesOnly then
				emit(`{indent}if type({valueExpr}) ~= "boolean" then error("Ion: boolean", 2) end`)
			else
				guard(`type({valueExpr}) ~= "boolean"`)
			end
			emit(`{indent}buffer.writeu8({bVar}, {position}, if {valueExpr} then 1 else 0)`)
		elseif kind == "vector3" then
			if typesOnly then
				emit(`{indent}if typeof({valueExpr}) ~= "Vector3" then error("Ion: Vector3", 2) end`)
			elseif checked then
				if vecSum then
					emit(`{indent}if nativeVec then if type({valueExpr}) ~= "vector" then {reject} end; {vecSum} += {valueExpr}`)
					emit(`{indent}elseif typeof({valueExpr}) ~= "Vector3" or not (math.abs({valueExpr}.X) <= MAX_F32 and math.abs({valueExpr}.Y) <= MAX_F32 and math.abs({valueExpr}.Z) <= MAX_F32) then {reject} end`)
				else
					emit(`{indent}if nativeVec then if type({valueExpr}) ~= "vector" or (not (vector.dot({valueExpr}, {valueExpr}) < math.huge) and not (math.abs({valueExpr}.X) <= MAX_F32 and math.abs({valueExpr}.Y) <= MAX_F32 and math.abs({valueExpr}.Z) <= MAX_F32)) then {reject} end`)
					emit(`{indent}elseif typeof({valueExpr}) ~= "Vector3" or not (math.abs({valueExpr}.X) <= MAX_F32 and math.abs({valueExpr}.Y) <= MAX_F32 and math.abs({valueExpr}.Z) <= MAX_F32) then {reject} end`)
				end
			end
			local vectorName = if not checked and not typesOnly then valueExpr else temporary("vc")
			if vectorName ~= valueExpr then
				emit(`{indent}local {vectorName}: Vector3 = {valueExpr}`)
			end
			emit(`{indent}buffer.writef32({bVar}, {position}, {vectorName}.X); buffer.writef32({bVar}, {offsetExpr(pVar, offset + 4)}, {vectorName}.Y); buffer.writef32({bVar}, {offsetExpr(pVar, offset + 8)}, {vectorName}.Z)`)
		elseif kind == "vector2" then
			if typesOnly then
				emit(`{indent}if typeof({valueExpr}) ~= "Vector2" then error("Ion: Vector2", 2) end`)
			else
				guard(`typeof({valueExpr}) ~= "Vector2" or not (math.abs({valueExpr}.X) <= MAX_F32 and math.abs({valueExpr}.Y) <= MAX_F32)`)
			end
			emit(`{indent}buffer.writef32({bVar}, {position}, {valueExpr}.X); buffer.writef32({bVar}, {offsetExpr(pVar, offset + 4)}, {valueExpr}.Y)`)
		elseif kind == "color3" then
			if typesOnly then
				emit(`{indent}if typeof({valueExpr}) ~= "Color3" then error("Ion: Color3", 2) end`)
			else
				guard(`typeof({valueExpr}) ~= "Color3"`)
			end
			emit(`{indent}buffer.writeu8({bVar}, {position}, math.clamp(math.round({valueExpr}.R * 255), 0, 255)); buffer.writeu8({bVar}, {offsetExpr(pVar, offset + 1)}, math.clamp(math.round({valueExpr}.G * 255), 0, 255)); buffer.writeu8({bVar}, {offsetExpr(pVar, offset + 2)}, math.clamp(math.round({valueExpr}.B * 255), 0, 255))`)
		elseif metadata.op == 11 then
			local inverseStep, qx, qy, qz = string.format("%.17g", 1 / metadata.arg), temporary("qx"), temporary("qy"), temporary("qz")
			guard(`typeof({valueExpr}) ~= "Vector3"`)
			emit(`{indent}local {qx}, {qy}, {qz} = math.round({valueExpr}.X * {inverseStep}), math.round({valueExpr}.Y * {inverseStep}), math.round({valueExpr}.Z * {inverseStep})`)
			guard(`not ({qx} >= -32768 and {qx} <= 32767 and {qy} >= -32768 and {qy} <= 32767 and {qz} >= -32768 and {qz} <= 32767)`)
			emit(`{indent}buffer.writei16({bVar}, {position}, {qx}); buffer.writei16({bVar}, {offsetExpr(pVar, offset + 2)}, {qy}); buffer.writei16({bVar}, {offsetExpr(pVar, offset + 4)}, {qz})`)
		elseif metadata.op == 12 then
			local inverseStep, qa, qb, qc = string.format("%.17g", 1 / metadata.arg), temporary("qa"), temporary("qb"), temporary("qc")
			guard(`typeof({valueExpr}) ~= "Vector3"`)
			emit(`{indent}local {qa}, {qb}, {qc} = math.round({valueExpr}.X * {inverseStep}) + 1024, math.round({valueExpr}.Y * {inverseStep}) + 512, math.round({valueExpr}.Z * {inverseStep}) + 1024`)
			guard(`not ({qa} >= 0 and {qa} < 2048 and {qb} >= 0 and {qb} < 1024 and {qc} >= 0 and {qc} < 2048)`)
			emit(`{indent}buffer.writeu32({bVar}, {position}, {qa} + {qb} * 2048 + {qc} * 2097152)`)
		end
	end

	local function emitWrite(codec: SchemaCodec, valueExpr: string, pVar: string, indent: string, mode: WriterMode, reject: string, vecSum: string?)
		local metadata = codec._meta
		local kind, checked, typesOnly = metadata.kind, mode == "checked", mode == "types"
		local function guard(cond: string)
			if checked then
				emit(`{indent}if {cond} then {reject} end`)
			end
		end
		if isPrim(metadata) then
			emitWriteAt(codec, valueExpr, "b", pVar, 0, indent, mode, reject, vecSum)
			emit(`{indent}{pVar} += {codec.size}`)
		elseif kind == "string" then
			if typesOnly then
				emit(`{indent}if type({valueExpr}) ~= "string" then error("Ion: string", 2) end`)
			else
				guard(`type({valueExpr}) ~= "string" or #{valueExpr} > {metadata.limit}`)
			end
			local length = temporary("sl")
			emit(`{indent}local {length} = #{valueExpr}; buffer.writeu16(b, {pVar}, {length}); buffer.writestring(b, {pVar} + 2, {valueExpr}); {pVar} += 2 + {length}`)
		elseif kind == "bytes" then
			guard(`typeof({valueExpr}) ~= "buffer" or buffer.len({valueExpr}) > {metadata.limit}`)
			local length = temporary("bl")
			emit(`{indent}local {length} = buffer.len({valueExpr}); buffer.writeu16(b, {pVar}, {length}); buffer.copy(b, {pVar} + 2, {valueExpr}, 0, {length}); {pVar} += 2 + {length}`)
		elseif kind == "bitarray" then
			guard(`type({valueExpr}) ~= "table" or getmetatable({valueExpr}) ~= nil or #{valueExpr} > {metadata.limit}`)
			local lengthVar, i = temporary("n"), temporary("i")
			emit(`{indent}local {lengthVar} = #{valueExpr}; buffer.writeu16(b, {pVar}, {lengthVar}); {pVar} += 2`)
			if checked then
				emit(`{indent}if next({valueExpr}, if {lengthVar} == 0 then nil else {lengthVar}) ~= nil then {reject} end`)
			end
			emit(`{indent}local {i} = 1; while {i} + 31 <= {lengthVar} do local w = 0; for bit = 0, 31 do local f = {valueExpr}[{i} + bit]; {if checked then `if type(f) ~= "boolean" then {reject} end; ` else ""}if f then w += bit32.lshift(1, bit) end end; buffer.writeu32(b, {pVar}, w); {pVar} += 4; {i} += 32 end`)
			emit(`{indent}while {i} <= {lengthVar} do local by = 0; for bit = 0, math.min(7, {lengthVar} - {i}) do local f = {valueExpr}[{i} + bit]; {if checked then `if type(f) ~= "boolean" then {reject} end; ` else ""}if f then by += bit32.lshift(1, bit) end end; buffer.writeu8(b, {pVar}, by); {pVar} += 1; {i} += 8 end`)
		elseif kind == "optional" then
			emit(`{indent}if {valueExpr} == nil then buffer.writeu8(b, {pVar}, 0); {pVar} += 1 else buffer.writeu8(b, {pVar}, 1); {pVar} += 1`)
			emitWrite(metadata.inner, valueExpr, pVar, indent .. "\t", mode, reject, vecSum)
			emit(`{indent}end`)
		elseif kind == "columns" then
			guard(`type({valueExpr}) ~= "table"`)
			if checked then
				local count = temporary("fields")
				emit(`{indent}if getmetatable({valueExpr}) ~= nil then {reject} end; local {count} = 0; for _ in {valueExpr} do {count} += 1 end; if {count} ~= {#metadata.keys} then {reject} end`)
			end
			local lengthVar = temporary("n")
			emit(`{indent}local {lengthVar} = #{property(valueExpr, metadata.keys[1])}`)
			guard(`{lengthVar} > {metadata.limit}`)
			emit(if metadata.short then `{indent}buffer.writeu8(b, {pVar}, {lengthVar}); {pVar} += 1` else `{indent}buffer.writeu16(b, {pVar}, {lengthVar}); {pVar} += 2`)
			for columnIndex, fieldName in metadata.keys do
				local columnCodec, column, indexVar = metadata.codecs[columnIndex], temporary("col"), temporary("i")
				emit(`{indent}local {column} = {property(valueExpr, fieldName)}`)
				if checked then
					emit(`{indent}if type({column}) ~= "table" or getmetatable({column}) ~= nil or #{column} ~= {lengthVar} or next({column}, if {lengthVar} == 0 then nil else {lengthVar}) ~= nil then {reject} end`)
				end
				local bSum = if checked and columnCodec._meta.kind == "vector3" then temporary("vs") else nil
				if bSum then
					emit(`{indent}local {bSum} = vector.create(0, 0, 0)`)
				end
				local vectorColumn = not checked and not typesOnly and (columnCodec._meta.kind == "vector3" or columnCodec._meta.op == 11 or columnCodec._meta.op == 12)
				local row = temporary("r")
				emit(`{indent}for {indexVar} = 1, {lengthVar} do local {row}{if vectorColumn then ": Vector3" else ""} = {column}[{indexVar}]`)
				emitWriteAt(columnCodec, row, "b", pVar, 0, indent .. "\t", mode, reject, bSum or vecSum)
				emit(`{indent}\t{pVar} += {columnCodec.size} end`)
				if bSum then
					emit(`{indent}if nativeVec and not (vector.dot({bSum}, {bSum}) < math.huge) then {reject} end`)
				end
			end
		elseif kind == "array" then
			guard(`type({valueExpr}) ~= "table" or getmetatable({valueExpr}) ~= nil`)
			local lengthVar = temporary("n")
			if metadata.exact then
				emit(`{indent}local {lengthVar} = {metadata.limit}`)
				if checked then
					guard(`#{valueExpr} ~= {lengthVar}`)
				else
					emit(`{indent}assert(#{valueExpr} == {lengthVar})`)
				end
			else
				emit(`{indent}local {lengthVar} = #{valueExpr}`)
				guard(`{lengthVar} > {metadata.limit}`)
				emit(if metadata.short then `{indent}buffer.writeu8(b, {pVar}, {lengthVar}); {pVar} += 1` else `{indent}buffer.writeu16(b, {pVar}, {lengthVar}); {pVar} += 2`)
			end
			if metadata.element._meta and metadata.element._meta.kind == "bool" and not typesOnly then
				if checked then
					emit(`{indent}if next({valueExpr}, if {lengthVar} == 0 then nil else {lengthVar}) ~= nil then {reject} end`)
				end
				local stop, i = temporary("st"), temporary("i")
				emit(`{indent}local {stop} = {lengthVar} - {lengthVar} % 4; for {i} = 1, {stop}, 4 do local b0, b1, b2, b3 = {valueExpr}[{i}], {valueExpr}[{i} + 1], {valueExpr}[{i} + 2], {valueExpr}[{i} + 3]`)
				if checked then
					emit(`{indent}\tif type(b0) ~= "boolean" or type(b1) ~= "boolean" or type(b2) ~= "boolean" or type(b3) ~= "boolean" then {reject} end`)
				end
				emit(`{indent}\tbuffer.writeu32(b, {pVar}, (if b0 then 1 else 0) + (if b1 then 256 else 0) + (if b2 then 65536 else 0) + (if b3 then 16777216 else 0)); {pVar} += 4 end`)
				emit(`{indent}for {i} = {stop} + 1, {lengthVar} do local bf = {valueExpr}[{i}]; {if checked then `if type(bf) ~= "boolean" then {reject} end; ` else ""}buffer.writeu8(b, {pVar}, if bf then 1 else 0); {pVar} += 1 end`)
			else
				local i, row, bSum = temporary("i"), temporary("r"), if checked and hasVec3(metadata.element) then temporary("vs") else nil
				if bSum then
					emit(`{indent}local {bSum} = vector.create(0, 0, 0)`)
				end
				if checked then
					emit(`{indent}if next({valueExpr}, if {lengthVar} == 0 then nil else {lengthVar}) ~= nil then {reject} end`)
				end
				local vectorColumn = not checked and not typesOnly and metadata.element._meta and (metadata.element._meta.kind == "vector3" or metadata.element._meta.op == 11 or metadata.element._meta.op == 12)
				emit(`{indent}for {i} = 1, {lengthVar} do local {row}{if vectorColumn then ": Vector3" else ""} = {valueExpr}[{i}]`)
				-- The element writer rejects nil already, except for optional elements.
				if checked and metadata.element._meta.kind == "optional" then
					emit(`{indent}\tif {row} == nil then {reject} end`)
				end
				emitWrite(metadata.element, row, pVar, indent .. "\t", mode, reject, bSum or vecSum)
				emit(`{indent}end`)
				if bSum then
					emit(`{indent}if nativeVec and not (vector.dot({bSum}, {bSum}) < math.huge) then {reject} end`)
				end
			end
		elseif kind == "struct" then
			if checked then
				if metadata.project then
					guard(`type({valueExpr}) ~= "table"`)
				else
					guard(`type({valueExpr}) ~= "table" or getmetatable({valueExpr}) ~= nil`)
					local hasOpt = false
					for _, fieldName in metadata.keys do
						if metadata.fields[fieldName]._meta and metadata.fields[fieldName]._meta.kind == "optional" then
							hasOpt = true
							break
						end
					end
					if #metadata.keys <= 3 or hasOpt then
						local conditions = {}
						for _, fieldName in metadata.keys do
							table.insert(conditions, `k ~= "{fieldName}"`)
						end
						emit(`{indent}for k in {valueExpr} do if {table.concat(conditions, " and ")} then {reject} end end`)
					else
						local keyCount = temporary("kc")
						emit(`{indent}local {keyCount} = 0; for _ in {valueExpr} do {keyCount} += 1 end; if {keyCount} ~= {#metadata.keys} then {reject} end`)
					end
				end
			end
			local offset, index = 0, 1
			local function flushOff()
				if offset > 0 then
					emit(`{indent}{pVar} += {offset}`)
					offset = 0
				end
			end
			while index <= #metadata.keys do
				local fieldName = metadata.keys[index]
				local fieldCodec = metadata.fields[fieldName]
				local fieldMeta = fieldCodec._meta
				if not checked and not typesOnly and fieldMeta and fieldMeta.kind == "u8" then
					local run = 1
					while index + run <= #metadata.keys and metadata.fields[metadata.keys[index + run]]._meta and metadata.fields[metadata.keys[index + run]]._meta.kind == "u8" and run < 4 do
						run += 1
					end
					if run == 4 then
						emit(`{indent}buffer.writeu32(b, {offsetExpr(pVar, offset)}, {property(valueExpr, metadata.keys[index])} + {property(valueExpr, metadata.keys[index + 1])} * 256 + {property(valueExpr, metadata.keys[index + 2])} * 65536 + {property(valueExpr, metadata.keys[index + 3])} * 16777216)`)
						offset += 4
						index += 4
						continue
					elseif run >= 2 then
						emit(`{indent}buffer.writeu16(b, {offsetExpr(pVar, offset)}, {property(valueExpr, metadata.keys[index])} + {property(valueExpr, metadata.keys[index + 1])} * 256)`)
						offset += 2
						index += 2
						continue
					end
				end
				local access = if (checked or typesOnly) and metadata.project then `rawget({valueExpr}, "{fieldName}")` else property(valueExpr, fieldName)
				if isPrim(fieldMeta) then
					local needLocal = checked or typesOnly or fieldMeta.kind == "vector3" or fieldMeta.kind == "vector2" or fieldMeta.kind == "color3" or fieldMeta.op == 11 or fieldMeta.op == 12
					if needLocal then
						local fieldValue = temporary("v")
						local valueType = if not checked and not typesOnly and (fieldMeta.kind == "vector3" or fieldMeta.op == 11 or fieldMeta.op == 12) then ": Vector3" else ""
						emit(`{indent}local {fieldValue}{valueType} = {access}`)
						emitWriteAt(fieldCodec, fieldValue, "b", pVar, offset, indent, mode, reject, vecSum)
					else
						emitWriteAt(fieldCodec, access, "b", pVar, offset, indent, mode, reject, vecSum)
					end
					offset += assert(fieldCodec.size)
				else
					flushOff()
					local fieldValue = temporary("v")
					emit(`{indent}local {fieldValue} = {access}`)
					emitWrite(fieldCodec, fieldValue, pVar, indent, mode, reject, vecSum)
				end
				index += 1
			end
			flushOff()
		end
	end

	local function emitReadAt(codec: SchemaCodec, pVar: string, offset: number, indent: string, vecSum: string?): string
		local metadata = codec._meta
		local kind, position = metadata.kind, offsetExpr(pVar, offset)
		if NUM[kind] then
			return `buffer.read{kind}(b, {position})`
		elseif kind == "f32" then
			return `rF32(b, {position})`
		elseif kind == "f64" then
			return `rF64(b, {position})`
		elseif kind == "bool" then
			local bufferVar = temporary("fl")
			emit(`{indent}local {bufferVar} = buffer.readu8(b, {position}); if {bufferVar} > 1 then error("invalid boolean") end`)
			return `{bufferVar} == 1`
		elseif kind == "vector3" then
			if vecSum then
				local value = temporary("vc")
				emit(`{indent}local {value} = vector.create(buffer.readf32(b, {position}), buffer.readf32(b, {offsetExpr(pVar, offset + 4)}), buffer.readf32(b, {offsetExpr(pVar, offset + 8)})); {vecSum} += {value}`)
				return value
			end
			return `rVec(b, {position})`
		elseif kind == "vector2" then
			return `Vector2.new(rF32(b, {position}), rF32(b, {offsetExpr(pVar, offset + 4)}))`
		elseif kind == "color3" then
			return `Color3.fromRGB(buffer.readu8(b, {position}), buffer.readu8(b, {offsetExpr(pVar, offset + 1)}), buffer.readu8(b, {offsetExpr(pVar, offset + 2)}))`
		elseif metadata.op == 11 then
			return `rQVec(b, {position}, {string.format("%.17g", metadata.arg)})`
		elseif metadata.op == 12 then
			return `rPVec(b, {position}, {string.format("%.17g", metadata.arg)})`
		end
		return "nil"
	end

	-- The caller advances the cursor once per record.
	local function emitReadStructExpr(metadata: Metadata, pVar: string, indent: string, vecSum: string?): string
		local parts, offset = {}, 0
		for _, fieldName in metadata.keys do
			local fieldCodec = metadata.fields[fieldName]
			table.insert(parts, `{fieldKey(fieldName)} = {emitReadAt(fieldCodec, pVar, offset, indent, vecSum)}`)
			offset += assert(fieldCodec.size)
		end
		return `\{ {table.concat(parts, ", ")} \}`
	end

	local function emitRead(codec: SchemaCodec, pVar: string, indent: string, vecSum: string?): string
		local metadata = codec._meta
		local kind = metadata.kind
		if isPrim(metadata) then
			local element, value = emitReadAt(codec, pVar, 0, indent, vecSum), temporary("v")
			emit(`{indent}local {value} = {element}; {pVar} += {codec.size}`)
			return value
		elseif kind == "string" then
			local length, value = temporary("sl"), temporary("s")
			emit(`{indent}local {length} = buffer.readu16(b, {pVar}); if {length} > {metadata.limit} then error("string") end; local {value} = buffer.readstring(b, {pVar} + 2, {length}); {pVar} += 2 + {length}`)
			return value
		elseif kind == "bytes" then
			local length, value = temporary("bl"), temporary("buf")
			emit(`{indent}local {length} = buffer.readu16(b, {pVar}); if {length} > {metadata.limit} or {pVar} + 2 + {length} > buffer.len(b) then error("bytes") end; local {value} = buffer.create({length}); buffer.copy({value}, 0, b, {pVar} + 2, {length}); {pVar} += 2 + {length}`)
			return value
		elseif kind == "bitarray" then
			local lengthVar, output, i = temporary("n"), temporary("ba"), temporary("i")
			emit(`{indent}local {lengthVar} = buffer.readu16(b, {pVar}); {pVar} += 2; if {lengthVar} > {metadata.limit} or {pVar} + bit32.rshift({lengthVar} + 7, 3) > buffer.len(b) then error("bitarray") end; local {output}, {i} = table.create({lengthVar}), 1`)
			emit(`{indent}while {i} + 31 <= {lengthVar} do local w = buffer.readu32(b, {pVar}); {pVar} += 4; for bit = 0, 31 do {output}[{i} + bit] = bit32.band(bit32.rshift(w, bit), 1) == 1 end; {i} += 32 end`)
			emit(`{indent}while {i} <= {lengthVar} do local by = buffer.readu8(b, {pVar}); {pVar} += 1; for bit = 0, math.min(7, {lengthVar} - {i}) do {output}[{i} + bit] = bit32.band(bit32.rshift(by, bit), 1) == 1 end; {i} += 8 end`)
			return output
		elseif kind == "optional" then
			local value, tag = temporary("opt"), temporary("tg")
			emit(`{indent}local {value}: any = nil; local {tag} = buffer.readu8(b, {pVar}); {pVar} += 1; if {tag} == 1 then`)
			local inner = emitRead(metadata.inner, pVar, indent .. "\t", vecSum)
			emit(`{indent}\t{value} = {inner}; elseif {tag} ~= 0 then error("optional") end`)
			return value
		elseif kind == "columns" then
			local lengthVar, parts = temporary("n"), {}
			emit(if metadata.short then `{indent}local {lengthVar} = buffer.readu8(b, {pVar}); {pVar} += 1` else `{indent}local {lengthVar} = buffer.readu16(b, {pVar}); {pVar} += 2`)
			emit(`{indent}if {lengthVar} > {metadata.limit} or {pVar} + {lengthVar} * {metadata.stride} > buffer.len(b) then error("columns") end`)
			for columnIndex, fieldName in metadata.keys do
				local columnCodec, column, indexVar = metadata.codecs[columnIndex], temporary("c"), temporary("i")
				emit(`{indent}local {column} = table.create({lengthVar})`)
				if columnCodec._meta.kind == "vector3" then
					local vectorSum = temporary("vs")
					emit(`{indent}if nativeVec then local {vectorSum} = vector.create(0, 0, 0); for {indexVar} = 1, {lengthVar} do local vc = vector.create(buffer.readf32(b, {pVar}), buffer.readf32(b, {pVar} + 4), buffer.readf32(b, {pVar} + 8)); {vectorSum} += vc; {column}[{indexVar}] = vc; {pVar} += 12 end; if not (vector.dot({vectorSum}, {vectorSum}) < math.huge) then return fallback.read(b, _start) end`)
					emit(`{indent}else for {indexVar} = 1, {lengthVar} do {column}[{indexVar}] = rVec(b, {pVar}); {pVar} += 12 end end`)
				else
					emit(`{indent}for {indexVar} = 1, {lengthVar} do`)
					local ce = emitReadAt(columnCodec, pVar, 0, indent .. "\t", nil)
					emit(`{indent}\t{column}[{indexVar}] = {ce}; {pVar} += {columnCodec.size} end`)
				end
				table.insert(parts, `{fieldKey(fieldName)} = {column}`)
			end
			return `\{ {table.concat(parts, ", ")} \}`
		elseif kind == "array" then
			local lengthVar, output = temporary("n"), temporary("arr")
			emit(if metadata.exact then `{indent}local {lengthVar} = {metadata.limit}` elseif metadata.short then `{indent}local {lengthVar} = buffer.readu8(b, {pVar}); {pVar} += 1` else `{indent}local {lengthVar} = buffer.readu16(b, {pVar}); {pVar} += 2`)
			emit(`{indent}if {lengthVar} > {metadata.limit} or {pVar} + {lengthVar} * {metadata.element.size or 1} > buffer.len(b) then error("array") end; local {output} = table.create({lengthVar})`)
			if metadata.element._meta and metadata.element._meta.kind == "bool" and metadata.limit >= 32 then
				local s4, i = temporary("s4"), temporary("i")
				emit(`{indent}local {s4} = {lengthVar} - {lengthVar} % 4; for {i} = 1, {s4}, 4 do`)
				emit(`{indent}\tlocal word = buffer.readu32(b, {pVar}); if bit32.band(word, 0xFEFEFEFE) ~= 0 then error("bool") end`)
				emit(`{indent}\t{output}[{i}], {output}[{i} + 1], {output}[{i} + 2], {output}[{i} + 3] = bit32.band(word, 1) ~= 0, bit32.band(word, 256) ~= 0, bit32.band(word, 65536) ~= 0, bit32.band(word, 16777216) ~= 0; {pVar} += 4 end`)
				emit(`{indent}for {i} = {s4} + 1, {lengthVar} do {output}[{i}] = rBool(b, {pVar}); {pVar} += 1 end`)
			else
				local i = temporary("i")
				if hasVec3(metadata.element) then
					local vectorSum = temporary("vs")
					emit(`{indent}if nativeVec then local {vectorSum} = vector.create(0, 0, 0); for {i} = 1, {lengthVar} do`)
					local eN = emitRead(metadata.element, pVar, indent .. "\t\t", vectorSum)
					emit(`{indent}\t\t{output}[{i}] = {eN} end; if not (vector.dot({vectorSum}, {vectorSum}) < math.huge) then return fallback.read(b, _start) end`)
					emit(`{indent}else for {i} = 1, {lengthVar} do`)
					local eS = emitRead(metadata.element, pVar, indent .. "\t\t", nil)
					emit(`{indent}\t\t{output}[{i}] = {eS} end end`)
				else
					emit(`{indent}for {i} = 1, {lengthVar} do`)
					local eE = emitRead(metadata.element, pVar, indent .. "\t", vecSum)
					if metadata.element._meta.kind == "optional" then
						emit(`{indent}\tif {eE} == nil then error("missing array item") end`)
					end
					emit(`{indent}\t{output}[{i}] = {eE} end`)
				end
			end
			return output
		elseif kind == "struct" then
			if allPrimStruct(metadata) then
				local expr, value = emitReadStructExpr(metadata, pVar, indent, vecSum), temporary("r")
				emit(`{indent}local {value} = {expr}; {pVar} += {codec.size}`)
				return value
			end
			local parts, offset = {}, 0
			local function flushOff()
				if offset > 0 then
					emit(`{indent}{pVar} += {offset}`)
					offset = 0
				end
			end
			for _, fieldName in metadata.keys do
				local fieldCodec = metadata.fields[fieldName]
				if isPrim(fieldCodec._meta) then
					local localValue = temporary("f")
					emit(`{indent}local {localValue} = {emitReadAt(fieldCodec, pVar, offset, indent, vecSum)}`)
					table.insert(parts, `{fieldKey(fieldName)} = {localValue}`)
					offset += assert(fieldCodec.size)
				else
					flushOff()
					table.insert(parts, `{fieldKey(fieldName)} = {emitRead(fieldCodec, pVar, indent, vecSum)}`)
				end
			end
			if offset > 0 then
				local value = temporary("r")
				emit(`{indent}local {value} = \{ {table.concat(parts, ", ")} \}; {pVar} += {offset}`)
				return value
			end
			return `\{ {table.concat(parts, ", ")} \}`
		end
		return "nil"
	end

	local generated: { [string]: boolean } = {}
	local function generate(codec: SchemaCodec)
		local metadata = codec._meta
		if generated[codec.signature] or not metadata or not canCompile(codec) then
			return
		end
		local kind = metadata.kind
		if kind == "array" then
			-- Keep mutable buffers and optional elements off the shared array path.
			local element = metadata.element._meta
			if not (isPrim(element) or element.kind == "string" or (element.kind == "struct" and allPrimStruct(element))) then
				return
			end
		elseif kind ~= "struct" and kind ~= "columns" and not NUM[kind] then
			return
		end
		generated[codec.signature] = true
		local valueType = if kind == "struct" then "Record" elseif NUM[kind] then "number" else "any"
		emit(string.format("compiled[%q] = function(fallback: any)", codec.signature))
		emit("\tlocal codec = table.clone(fallback); codec._compiled = true")
		if hasProject(codec) then
			emit("\tcodec.projects = true")
		end
		if specialized[codec.signature] then
			emit("\tcodec.hotSender = true")
		end

		local arrayKey: string?, arrayMeta: any, arrayPrefix, arraySuffix, fixedPrefix, oneArray, outerDiscrete = nil, nil, 0, 0, 0, metadata.kind == "struct", true
		if metadata.kind == "struct" then
			for _, key in metadata.keys do
				local fieldCodec = metadata.fields[key]
				if fieldCodec._meta and fieldCodec._meta.kind == "array" and fieldCodec._meta.element.size and not arrayKey then
					arrayKey, arrayMeta, arrayPrefix = key, fieldCodec._meta, fixedPrefix
				elseif fieldCodec.size then
					if not isDiscrete(fieldCodec) then
						outerDiscrete = false
					end
					if arrayKey then
						arraySuffix += assert(fieldCodec.size)
					else
						fixedPrefix += assert(fieldCodec.size)
					end
				else
					oneArray = false
				end
			end
		end
		local singleArray = arrayKey ~= nil and oneArray
		if not codec.size and metadata.kind == "columns" then
			local pfxB, readExpr = if metadata.short then 1 else 2, if metadata.short then "buffer.readu8" else "buffer.readu16"
			emit(`\tcodec.isFrame = function(b: buffer, bytes: number) return bytes >= {1 + pfxB} and bytes == {1 + pfxB} + {readExpr}(b, 1) * {metadata.stride} end`)
		elseif singleArray and not arrayMeta.exact then
			local pfxB, readExpr = if arrayMeta.short then 1 else 2, if arrayMeta.short then "buffer.readu8" else "buffer.readu16"
			emit(`\tcodec.isFrame = function(b: buffer, bytes: number) return bytes >= {1 + arrayPrefix + pfxB} and bytes == {1 + arrayPrefix + arraySuffix + pfxB} + {readExpr}(b, {1 + arrayPrefix}) * {arrayMeta.element.size} end`)
		end
		if not codec.size then
			emit("\tcodec.byteCount = function(v: " .. valueType .. ", path: string): number local n = 0")
			emitByteCount(codec, "v", "n", "\t\t", "return fallback.measure(v, path)")
			emit("\t\treturn n end")
		end
		if NUM[kind] then
			-- A scalar guard runs before the only store. It needs no rollback wrapper.
			emit("\tcodec.writeChecked = function(b: buffer, p: number, v: number, path: string): number")
			emitWriteAt(codec, "v", "b", "p", 0, "\t\t", "checked", "fallback.measure(v, path)", nil)
			emit(`\t\treturn p + {codec.size} end`)
		else
			emit("\tlocal function tryWrite(b: buffer, p: number, v: " .. valueType .. "): number?")
			emitWrite(codec, "v", "p", "\t\t", "checked", "return nil", nil)
			emit("\t\treturn p end")
			emit("\tcodec.writeChecked = function(b: buffer, p: number, v: " .. valueType .. ", path: string): number local a = tryWrite(b, p, v); if a then return a end; fallback.measure(v, path); return fallback.write(b, p, v) end")
		end
		if strictOnly then
			emit("\tcodec.strictOnly = true")
		else
			emit("\tcodec.write = function(b: buffer, p: number, v: " .. valueType .. "): number")
			emitWrite(codec, "v", "p", "\t\t", "unchecked", "", nil)
			emit("\t\treturn p end")
			if supportsTypes(codec) then
				emit("\tcodec.writeTypes = function(b: buffer, p: number, v: " .. valueType .. "): number")
				emitWrite(codec, "v", "p", "\t\t", "types", "", nil)
				emit("\t\treturn p end")
			end
		end
		emit("\tcodec.read = function(b: buffer, p: number): (any, number) local _start = p")
		if metadata.kind == "struct" and allPrimStruct(metadata) then
			emit(`\t\treturn {emitReadStructExpr(metadata, "p", "\t\t", nil)}, p + {codec.size} end`)
		else
			local resultExpr = emitRead(codec, "p", "\t\t", nil)
			emit(`\t\treturn {resultExpr}, p end`)
		end

		if NUM[metadata.kind] and codec.size then
			-- A mixed batch falls back to the normal decoder before any callbacks run.
			local packedByte = kind == "u8"
			emit(`\tcodec.readInteger = buffer.read{kind}`)
			emit("\tcodec.writeBulkChecked = function(b: buffer, p: number, values: {number}, count: number, id: number): boolean")
			emit("\t\tif rawget(values, count) == nil or next(values, count) ~= nil then return false end")
			emit("\t\tfor index = 1, count do local value = values[index]")
			if packedByte then
				emit("\t\t\tif type(value) ~= 'number' or bit32.band(value, 255) ~= value then return false end")
				emit("\t\t\tbuffer.writeu16(b, p, id + value * 256)")
			else
				emit("\t\t\tbuffer.writeu8(b, p, id)")
				emitWriteAt(codec, "value", "b", "p", 1, "\t\t\t", "checked", "return false", nil)
			end
			emit(`\t\t\tp += {codec.size + 1} end; return true end`)
			emit(`\tcodec.readBatch = function(b: buffer, id: number, n: number): \{number\}? local out, p = table.create(n, 0), 0; for i = 1, n do`)
			if packedByte then
				emit("\t\tlocal word = buffer.readu16(b, p); if bit32.band(word, 255) ~= id then return nil end; out[i] = bit32.rshift(word, 8)")
			else
				emit(`\t\tif buffer.readu8(b, p) ~= id then return nil end; out[i] = buffer.read{kind}(b, p + 1)`)
			end
			emit(`\t\tp += {codec.size + 1} end; return out end`)
		end
		if metadata.kind == "struct" and codec.size and not arrayKey then
			local stride, discrete, primitiveStruct = codec.size + 1, isDiscrete(codec), allPrimStruct(metadata)
			-- n bounds the rest of the frame. Reserving it per run is quadratic for grouped traffic.
			emit("\tcodec.readRun = function(b: buffer, id: number, n: number, p: number) local out = table.create(if p == 1 then n else math.min(8, n)); for i = 1, n do if buffer.readu8(b, p - 1) ~= id then return out, i - 1 end")
			if primitiveStruct then
				emit(`\t\tout[i] = {emitReadStructExpr(metadata, "p", "\t\t", nil)}; p += {stride} end; return out, n end`)
			else
				emit(`\t\tout[i] = {emitRead(codec, "p", "\t\t", nil)}; p += 1 end; return out, n end`)
			end
			if discrete then
				emit("\tcodec.readMixed = function(b: buffer, ids: { [number]: unknown }, n: number): {unknown}? local out, p = table.create(n * 2), 1; for i = 1, n * 2, 2 do local ch = ids[buffer.readu8(b, p - 1)]; if not ch then return nil end; out[i] = ch")
				emit(`\t\tout[i + 1] = {emitReadStructExpr(metadata, "p", "\t\t", nil)}; p += {stride} end; return out end`)
				emit("\tcodec.writeBulkChecked = function(b: buffer, at: number, vals: {Record}, n: number, id: number): boolean local i = 0; for k, v in vals do i += 1; if k ~= i or i > n then return false end; buffer.writeu8(b, at, id); local p = at + 1")
				emitWrite(codec, "v", "p", "\t\t", "checked", "return false", nil)
				emit(`\t\tat += {stride} end; return i == n end`)
				if not strictOnly then
					emit("\tcodec.writeBulk = function(b: buffer, at: number, vals: {Record}, n: number, id: number) local i = 0; for k, v in vals do i += 1; assert(k == i and i <= n); buffer.writeu8(b, at, id); local p = at + 1")
					emitWrite(codec, "v", "p", "\t\t", "unchecked", "", nil)
					emit(`\t\tat += {stride} end; assert(i == n) end`)
					emit("\tcodec.writeDense = function(b: buffer, vals: {Record}, n: number) local i, p = 0, 4; for k, v in vals do i += 1; assert(k == i and i <= n)")
					emitWrite(codec, "v", "p", "\t\t", "unchecked", "", nil)
					emit("\t\tend; assert(i == n) end")
					-- Inline fixed record writes in the bound sender.
					if (specialized[codec.signature] or (codec.size <= 16 and #metadata.keys <= 4)) and primitiveStruct then
						-- Keep strict checks inline for small records. Invalid values take the ordinary error path before bytes are committed.
						local function sender(checked: boolean)
							local binder = if checked then "bindChecked" else "bindHot"
							emit(`\tcodec.{binder} = function(state: SenderState, entry: SenderEntry, reserve: (SenderState, unknown, number, boolean) -> Batch, materializeBroadcast: (SenderState, boolean) -> (), broadcastKey: unknown)`)
							emit("\t\tlocal id: number, lossy: boolean, counter = entry.id, entry.lossy, entry.counter")
							emit("\t\tlocal isPlayer, queues = state.io.isPlayer, if lossy then state.unreliable else state.reliable")
							emit("\t\tlocal cachedPlayer: unknown, cachedBatch: Batch?, cachedGeneration = nil, nil, -1")
							if checked then
								emit("\t\tlocal slow = entry.FireClient")
							end
							emit("\t\tentry.FireClient = function(self: unknown, player: unknown, v: Record)")
							emit('\t\t\tif self ~= entry or state.closed or not isPlayer(player) then error("Ion: invalid send", 2) end')
							emit("\t\t\tlocal candidate: Batch? = if cachedGeneration == state.flushGen and cachedPlayer == player then cachedBatch else nil")
							emit("\t\t\tif not candidate then")
							emit("\t\t\t\tif queues[broadcastKey] then materializeBroadcast(state, lossy) end")
							emit("\t\t\t\tcandidate = queues[player]")
							emit("\t\t\tend")
							emit(`\t\t\tlocal batch = if not candidate or candidate.copies or candidate.bytes + {stride} > candidate.capacity then reserve(state, player, {stride}, lossy) else candidate\n\t\t\tcachedPlayer, cachedBatch, cachedGeneration = player, batch, state.flushGen\n\t\t\tlocal at: number, data: buffer = batch.bytes, batch.data\n\t\t\tbuffer.writeu8(data, at, id)`)
							if checked then
								emit("\t\t\tdo local b, p = data, at + 1")
								emitWrite(codec, "v", "p", "\t\t\t\t", "checked", "return slow(self, player, v)", nil)
								emit("\t\t\tend")
							else
								local headerOffset = 1
								for _, fieldName in metadata.keys do
									emitWriteAt(metadata.fields[fieldName], property("v", fieldName), "data", "at", headerOffset, "\t\t\t", "unchecked", "", nil)
									headerOffset += assert(metadata.fields[fieldName].size)
								end
							end
							emit(`\t\t\tbatch.bytes = at + {stride}\n\t\t\tcounter.sent += 1\n\t\t\tcounter.sentBytes += {codec.size}\n\t\tend\n\tend`)
						end
						sender(false)
						sender(true)
					end
				end
				emit("\tcodec.readDense = function(b: buffer, n: number) local out, p = table.create(n), 4; for i = 1, n do")
				local denseExpression = emitReadStructExpr(metadata, "p", "\t\t", nil)
				emit(`\t\tout[i] = {denseExpression}; p += {codec.size} end; return out end`)
				local fieldReads: { string }, fieldKeys: { string }, fieldChecks: { string }, offset, sequenceKey: string?, flagKey: string? = {}, {}, {}, 0, nil, nil
				for _, fieldName in metadata.keys do
					local fieldCodec = metadata.fields[fieldName]
					local fieldKind, position = fieldCodec._meta.kind, offsetExpr("p", offset)
					table.insert(fieldKeys, property("v", fieldName))
					if fieldKind == "bool" then
						flagKey = fieldName
						table.insert(fieldChecks, `buffer.readu8(b, {position}) > 1`)
						table.insert(fieldReads, `buffer.readu8(b, {position}) == 1`)
					else
						if fieldKind == "u32" then
							sequenceKey = fieldName
						end
						table.insert(fieldReads, `buffer.read{fieldKind}(b, {position})`)
					end
					offset += assert(fieldCodec.size)
				end
				emit(`\tcodec.unpackFields = function(v: Record) return {table.concat(fieldKeys, ", ")} end`)
				emit(`\tcodec.readFields = function(b: buffer, p: number) return {table.concat(fieldReads, ", ")} end`)
				emit(`\tcodec.scanFields = function(b: buffer, id: number, p: number, s: number, n: number) for i = 1, n do if id ~= 0 and buffer.readu8(b, p - 1) ~= id then return false end{if #fieldChecks > 0 then `; if {table.concat(fieldChecks, " or ")} then if id == 0 then return false else error("bool") end end` else ""}; p += s end; return true end`)
				if sequenceKey and flagKey and #metadata.keys == 2 then
					emit(`\tcodec.plausible = function(vs: \{Record\}, n: number) return {property("vs[n]", sequenceKey)} == {property("vs[1]", sequenceKey)} + n - 1 end`)
					emit(`\tcodec.predict = function(vs: \{Record\}, n: number): buffer? local f = {property("vs[1]", sequenceKey)}; if f + n - 1 > 4294967295 then return nil end; local b = buffer.create(8 + n); buffer.writeu32(b, 4, f); local i = 0; for k, v in vs do i += 1; if k ~= i or i > n or {property("v", sequenceKey)} ~= f + i - 1 then return nil end; buffer.writeu8(b, 7 + i, if {property("v", flagKey)} then 1 else 0) end; return if i == n then b else nil end`)
					emit(`\tcodec.predicted = function(s: number, f: boolean) return \{ {fieldKey(sequenceKey)} = s, {fieldKey(flagKey)} = f \} end`)
					emit(`\tcodec.predictedFields = function(s: number, f: boolean) return {if sequenceKey < flagKey then "s, f" else "f, s"} end`)
					emit(`\tcodec.readPredicted = function(b: buffer, f: number, n: number) local out = table.create(n); for i = 1, n do local fl = buffer.readu8(b, 7 + i); if fl > 1 then error("flag") end; out[i] = \{ {fieldKey(sequenceKey)} = f + i - 1, {fieldKey(flagKey)} = fl == 1 \} end; return out end`)
				end
			end
		end

		if metadata.kind == "array" and metadata.element._meta.kind == "string" then
			-- Compare mutable arrays against the previous decoded snapshot, never by identity.
			emit([[
	codec.samePayload = function(values: { unknown }, previous: { unknown }): boolean
		if type(values) ~= "table" or getmetatable(values) ~= nil then return false end
		local count = #previous
		if #values ~= count or next(values, if count == 0 then nil else count) ~= nil then return false end
		for index = 1, count do
			if values[index] ~= previous[index] then return false end
		end
		return true
	end]])
		elseif arrayKey and singleArray and outerDiscrete and isDiscrete(arrayMeta.element) then
			local scalar = arrayMeta.element._meta.kind ~= "struct"
			if scalar then
				emit(`\tcodec.uniformValue = function(old: Record): any local rs = {property("old", arrayKey)}; local f = rs[1]; for i = 2, #rs do if rs[i] ~= f then return nil end end; return f end`)
			end
			emit('\tcodec.samePayload = function(v: Record, old: Record, unif: unknown): boolean if type(v) ~= "table" or getmetatable(v) ~= nil then return false end')
			if not metadata.project then
				local checks = {}
				for _, fieldName in metadata.keys do
					table.insert(checks, `k ~= "{fieldName}"`)
				end
				emit(`\t\tfor k in v do if {table.concat(checks, " and ")} then return false end end`)
			end
			for _, fieldName in metadata.keys do
				if fieldName ~= arrayKey then
					emit(`\t\tif {property("v", fieldName)} ~= {property("old", fieldName)} then return false end`)
				end
			end
			emit(`\t\tlocal rs, pr = {property("v", arrayKey)}, {property("old", arrayKey)}; local n = #pr; if type(rs) ~= "table" or getmetatable(rs) ~= nil or #rs ~= n or next(rs, if n == 0 then nil else n) ~= nil then return false end`)
			if scalar then
				emit("\t\tif unif ~= nil then for i = 1, n do if rs[i] ~= unif then return false end end else for i = 1, n do if rs[i] ~= pr[i] then return false end end end; return true end")
			else
				local elementMeta = arrayMeta.element._meta
				local cmps = {}
				for _, fieldName in elementMeta.keys do
					table.insert(cmps, `{property("r", fieldName)} ~= {property("a", fieldName)}`)
				end
				if not elementMeta.project then
					emit("\t\tlocal kc = 0")
				end
				emit(`\t\tfor i = 1, n do local r, a = rs[i], pr[i]; if type(r) ~= "table" or getmetatable(r) ~= nil or {table.concat(cmps, " or ")} then return false end{if not elementMeta.project then "; for _ in r do kc += 1 end" else ""} end; return {if elementMeta.project then "true" else `kc == n * {#elementMeta.keys}`} end`)
			end
		end

		if arrayKey and singleArray and arrayMeta.element._meta.kind == "struct" and allPrimStruct(arrayMeta.element._meta) then
			local elementMeta, rowW, pfxB = arrayMeta.element._meta, arrayMeta.element.size, if arrayMeta.exact then 0 elseif arrayMeta.short then 1 else 2
			local rdLen = if arrayMeta.exact then tostring(arrayMeta.limit) elseif arrayMeta.short then "buffer.readu8(b, p)" else "buffer.readu16(b, p)"
			if #metadata.keys == 1 and isDiscrete(arrayMeta.element) then
				local decls: { string }, parts: { string }, sets: { string }, offset = {}, {}, {}, 0
				for i, fieldName in elementMeta.keys do
					local fieldKind, position = elementMeta.fields[fieldName]._meta.kind, offsetExpr("p", offset)
					table.insert(decls, `local c{i} = table.create(n)`)
					table.insert(parts, `{fieldKey(fieldName)} = c{i}`)
					table.insert(sets, `c{i}[i] = {if fieldKind == "bool" then `rBool(b, {position})` else `buffer.read{fieldKind}(b, {position})`}`)
					offset += elementMeta.fields[fieldName].size
				end
				emit(`\tcodec.readColumns = function(b: buffer, p: number) local n = {rdLen}; p += {pfxB}; assert(n <= {arrayMeta.limit} and p + n * {rowW} <= buffer.len(b)); {table.concat(decls, "; ")}; for i = 1, n do {table.concat(sets, "; ")}; p += {rowW} end; return \{ {fieldKey(arrayKey)} = \{ {table.concat(parts, ", ")} \} \}, p end`)
				local tsets = {}
				for i, fieldName in elementMeta.keys do
					table.insert(tsets, `c{i}[i] = {property("r", fieldName)}`)
				end
				emit(`\tcodec.toColumns = function(v: Record) local inp = {property("v", arrayKey)}; local n = #inp; {table.concat(decls, "; ")}; for i = 1, n do local r = inp[i]; {table.concat(tsets, "; ")} end; return \{ {fieldKey(arrayKey)} = \{ {table.concat(parts, ", ")} \} \} end`)
			end
			-- Views expose one flat record array and primitive fields. Do not
			-- overwrite a user field with one of the generated methods.
			for _, key in metadata.keys do
				if key ~= arrayKey and (not isPrim(metadata.fields[key]._meta) or key == "_bind" or key == arrayKey .. "_len" or key == arrayKey .. "_get") then
					emit("\treturn table.freeze(codec)\nend")
					return
				end
			end
			local start = arrayPrefix + pfxB
			local function lengthAt(base: string): string
				if arrayMeta.exact then
					return tostring(arrayMeta.limit)
				end
				local reader = if arrayMeta.short then "readu8" else "readu16"
				return `buffer.{reader}(b, {offsetExpr(base, arrayPrefix)})`
			end
			local function viewRead(field: SchemaCodec, base: string, offset: number): string
				if field._meta.kind == "bool" then
					return `rBool(b, {offsetExpr(base, offset)})`
				end
				return emitReadAt(field, base, offset, "", nil)
			end
			local function validate(field: SchemaCodec, base: string, offset: number, checks: { string })
				local kind = field._meta.kind
				if kind == "bool" or kind == "f32" or kind == "f64" then
					table.insert(checks, viewRead(field, base, offset))
				elseif kind == "vector3" or kind == "vector2" then
					for component = 0, assert(field.size) - 1, 4 do
						table.insert(checks, `rF32(b, {offsetExpr(base, offset + component)})`)
					end
				end
			end
			local reads, decoded, rowChecks, checks = {}, {}, {}, {}
			local offset = 0
			for _, key in elementMeta.keys do
				local field = elementMeta.fields[key]
				table.insert(reads, viewRead(field, "at", offset))
				table.insert(decoded, property("row", key))
				validate(field, "at", offset, rowChecks)
				offset += assert(field.size)
			end
			local getters, wrappers = {}, {}
			local suffix = false
			offset = 0
			for _, key in metadata.keys do
				if key == arrayKey then
					suffix, offset = true, 0
				else
					local field = metadata.fields[key]
					local accessor = property("view", key)
					local position = if suffix then `base + {start} + arrLen() * {rowW}` else "base"
					table.insert(getters, `{accessor} = function() return {viewRead(field, position, offset)} end`)
					table.insert(wrappers, `{accessor} = function() return {property("value", key)} end`)
					validate(field, if suffix then `stop - {arraySuffix}` else "p", offset, checks)
					offset += assert(field.size)
				end
			end
			emit(`\tcodec.validateView = function(b: buffer, p: number): (boolean, number)`)
			emit(`\t\tlocal n = {lengthAt("p")}; local stop = p + {start + arraySuffix} + n * {rowW}; if n > {arrayMeta.limit} or stop > buffer.len(b) then return false, p end`)
			if #checks > 0 then
				emit(`\t\t{table.concat(checks, "; ")}`)
			end
			if #rowChecks > 0 then
				emit(`\t\tfor at = p + {start}, stop - {arraySuffix + rowW}, {rowW} do {table.concat(rowChecks, "; ")} end`)
			end
			emit("\t\treturn true, stop end")
			emit("\tcodec.makeView = function(b: buffer, p: number?) local base = p or 0; local view: any = { _bind = function(data: buffer, at: number) b, base = data, at end }")
			emit(`\t\tlocal function arrLen(): number return {lengthAt("base")} end; view.{arrayKey}_len = arrLen`)
			emit(`\t\tview.{arrayKey}_get = function(i: number) assert(i >= 1 and i <= arrLen() and i % 1 == 0); local at = base + {start} + (i - 1) * {rowW}; return {table.concat(reads, ", ")} end`)
			for _, getter in getters do
				emit("\t\t" .. getter)
			end
			emit("\t\treturn view end")
			emit(`\tcodec.toView = function(value: Record) local rows = {property("value", arrayKey)}; local view: any = \{}`)
			emit(`\t\tview.{arrayKey}_len = function() return #rows end; view.{arrayKey}_get = function(i: number) local row = assert(rows[i]); return {table.concat(decoded, ", ")} end`)
			for _, wrapper in wrappers do
				emit("\t\t" .. wrapper)
			end
			emit("\t\treturn view end")
		end
		emit("\treturn table.freeze(codec)\nend")
	end

	for _, name in sorted(schemas) do
		generate(schemas[name])
	end
	local body = table.concat(lines, "\n")
	local header = { "--!strict", "--!native", "--!optimize 2", "-- Generated by Ion. Edit your schema and regenerate.", "local compiled: { [string]: (any) -> any } = {}" }
	if body:find("Record", 1, true) then
		table.insert(header, "type Record = { [string]: any }")
	end
	if body:find("cachedBatch", 1, true) then
		table.insert(header, "type Batch = { data: buffer, bytes: number, capacity: number, copies: number? }")
		table.insert(header, [[type SenderState = {
	io: { isPlayer: (unknown) -> boolean },
	closed: boolean,
	flushGen: number,
	reliable: { [unknown]: Batch },
	unreliable: { [unknown]: Batch },
}
type SenderEntry = {
	id: number,
	lossy: boolean,
	counter: { sent: number, sentBytes: number },
	FireClient: (unknown, unknown, Record) -> (),
}]])
	end
	if body:find("MAX_F32", 1, true) or body:find("rF32(", 1, true) or body:find("rVec(", 1, true) then
		table.insert(header, "local MAX_F32 = 3.4028234663852886e38")
	end
	if body:find("nativeVec", 1, true) then
		table.insert(header, 'local nativeVec = typeof(vector.zero) == "Vector3"')
	end
	if body:find("rBool(", 1, true) then
		table.insert(header, "local function rBool(b: buffer, i: number): boolean local v = buffer.readu8(b, i); if v > 1 then error('invalid boolean') end; return v == 1 end")
	end
	if body:find("rF32(", 1, true) then
		table.insert(header, "local function rF32(b: buffer, i: number): number local x = buffer.readf32(b, i); if not (math.abs(x) <= MAX_F32) then error('invalid f32') end; return x end")
	end
	if body:find("rF64(", 1, true) then
		table.insert(header, "local function rF64(b: buffer, i: number): number local x = buffer.readf64(b, i); if x - x ~= 0 then error('invalid f64') end; return x end")
	end
	if body:find("rVec(", 1, true) then
		table.insert(header, "local function rVec(b: buffer, i: number): Vector3 local x, y, z = buffer.readf32(b, i), buffer.readf32(b, i + 4), buffer.readf32(b, i + 8); if not (math.abs(x) <= MAX_F32 and math.abs(y) <= MAX_F32 and math.abs(z) <= MAX_F32) then error('invalid Vector3') end; return Vector3.new(x, y, z) end")
	end
	if body:find("rPVec(", 1, true) then
		table.insert(header, "local function rPVec(b: buffer, i: number, s: number): Vector3 local w = buffer.readu32(b, i); local x, y, z = (bit32.band(w, 2047) - 1024) * s, (bit32.extract(w, 11, 10) - 512) * s, (bit32.rshift(w, 21) - 1024) * s; return Vector3.new(x, y, z) end")
	end
	if body:find("rQVec(", 1, true) then
		table.insert(header, "local function rQVec(b: buffer, i: number, s: number): Vector3 local x, y, z = buffer.readi16(b, i) * s, buffer.readi16(b, i + 2) * s, buffer.readi16(b, i + 4) * s; return Vector3.new(x, y, z) end")
	end
	return table.concat(header, "\n") .. "\n" .. body .. "\nreturn table.freeze(compiled)\n"
end
