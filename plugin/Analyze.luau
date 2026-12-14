--!strict
-- Capture maximum widths while the generator traces the factory.
type Codec = {
	read signature: string,
	read size: number?,
	read measure: (any) -> number,
}
type Records = { [string]: Codec }
type Est = {
	bytes: number?,
	red: number,
}
type Row = {
	name: string,
	sig: string,
	est: Est,
}
return function(serializer: any, generate: any, factory: any, strictOnly: boolean?, hot: { [string]: boolean | number }?)
	local rows: { Row }, estimates: { [Codec]: Est } = {}, {}
	local function estimate(codec: Codec): Est
		return estimates[codec] or {
			bytes = codec.size,
			red = if codec == serializer.vector3 then 6 else 0,
		}
	end
	local source = generate(serializer, function(builder: any)
		local traced = table.clone(builder)
		local function list(createCodec: (Codec, number) -> Codec)
			return function(element: Codec, limit: number)
				local codec, elementEstimate = createCodec(element, limit), estimate(element)
				estimates[codec] = {
					bytes = if elementEstimate.bytes then codec.measure({}) + limit * elementEstimate.bytes else nil,
					red = limit * elementEstimate.red,
				}
				return codec
			end
		end
		traced.array, traced.shortArray = list(builder.array), list(builder.shortArray)
		traced.fixedArray = function(element: Codec, count: number)
			local codec = builder.fixedArray(element, count)
			estimates[codec] = {
				bytes = codec.size,
				red = count * estimate(element).red,
			}
			return codec
		end
		local function record(createCodec: (Records) -> Codec)
			return function(fields: Records)
				local codec, bytes: number?, reduction = createCodec(fields), 0, 0
				for _, field in fields do
					local child = estimate(field)
					bytes = if bytes and child.bytes then bytes + child.bytes else nil
					reduction += child.red
				end
				estimates[codec] = {
					bytes = bytes,
					red = reduction,
				}
				return codec
			end
		end
		traced.struct, traced.pick = record(builder.struct), record(builder.pick)
		local events = factory(traced)
		assert(type(events) == "table" and next(events), "Return a non-empty table of named codecs.")
		for name, codec in events do
			assert(type(name) == "string" and type(codec) == "table" and type(codec.signature) == "string", "Return named codecs.")
			table.insert(rows, {
				name = name,
				sig = codec.signature,
				est = estimate(codec),
			})
		end
		return events
	end, strictOnly, hot)
	table.sort(rows, function(left: Row, right: Row)
		return left.name < right.name
	end)
	local selected = hot or {}
	local function report(bindings: { [string]: unknown }): (string, number, number, string)
		local lines, count, best: Row?, currentSelected: { [string]: boolean } = {}, 0, nil, {}
		local available: { [string]: string } = {}
		for _, row in rows do
			available[row.name] = row.sig
			if selected[row.name] then
				currentSelected[row.sig] = true
			end
		end
		for name in selected do
			local signature = available[name]
			if not signature then
				error("Unknown event " .. name .. ". Check the names in the schema.", 0)
			end
			if type(bindings[signature]) ~= "function" then
				error("Unsupported hot layout for " .. name .. ". Remove it from hot events.", 0)
			end
		end
		for _, row in rows do
			local ok, bytes = type(bindings[row.sig]) == "function", row.est.bytes
			if ok then
				count += 1
			end
			local size = if bytes then "up to " .. bytes .. " B" else "variable"
			if bytes and bytes > 957 then
				size ..= if bytes > 959 then "   ·   exceeds unreliable budget" else "   ·   use id < 255 for unreliable"
			end
			table.insert(lines, `{row.name}   ·   {if ok and currentSelected[row.sig] then "compiled + sender" elseif ok then "compiled" else "standard"}   ·   {size}`)
			if row.est.red > 0 and (not best or row.est.red > best.est.red) then
				best = row
			end
		end

		table.insert(lines, "\nPayload only. Add 1 byte for IDs up to 254 or 3 bytes for larger IDs. The unreliable limit is 960 bytes.")
		if best then
			table.insert(lines, `\n{best.name} could save up to {best.est.red} B per event with quantizedVector3.`)
		end
		local details = table.concat(lines, "\n")
		return `{count} of {#rows} eligible for compilation\n\n{details}`, count, #rows, details
	end
	return source, report
end
