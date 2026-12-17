--!strict
--!optimize 2

-- Canonical Layout Plan IR.
-- Single source of truth consumed by BOTH the zero-codegen runtime specializer (Codecs.luau)
-- and the optional AOT compiler (tools/generator.luau), guaranteeing 100% wire parity and
-- collision-free canonical schema signatures.

local Plan = {}

export type PrefixKind = "u8" | "u16" | "varint"

export type FieldSlot = {
	key: string,
	kind: "bit" | "opt_bool" | "opt" | "tagged" | "fixed" | "dyn",
	codec: any,
	inner: any?, -- unwrapped codec for opt
	bitPos: number,
	bitWidth: number,
	bitMask: number,
	byteOffset: number, -- offset from start of struct (includes headerBytes)
	byteSize: number,
}

export type StructPlan = {
	read kind: "struct",
	read signature: string,
	read keys: { string },
	read bitFields: { FieldSlot },
	read fixedFields: { FieldSlot },
	read dynFields: { FieldSlot },
	read headerBits: number,
	read headerBytes: number,
	read useHdrReg: boolean, -- true when headerBytes > 0 and headerBytes <= 4
	read fixedPrefixBytes: number, -- headerBytes + sum(fixedFields.byteSize)
	read fixedSize: number?, -- non-nil iff #dynFields == 0
	read allBitFields: { FieldSlot }, -- ordered bit slots (bool, opt_bool, small enum, bits, range, opt presence, tagged disc)
}

-- Canonical length-prefixed encoding of any string token to prevent signature collisions
-- (fixes Ion v0.1's Serializer.enum comma-separated collision bug).
function Plan.encodeToken(s: string): string
	return `{#s}:{s}`
end

function Plan.prefixForMax(maxCount: number?): (PrefixKind, number)
	if maxCount == nil then
		return "varint", 65535
	end
	if type(maxCount) ~= "number" or maxCount < 0 or maxCount > 65535 or math.floor(maxCount) ~= maxCount then
		error(`Ion: invalid max count {tostring(maxCount)} (expected integer in 0..65535)`, 3)
	end
	if maxCount <= 255 then
		return "u8", maxCount
	end
	return "u16", maxCount
end

function Plan.bitsForCount(count: number): number
	if count <= 1 then
		return 0
	end
	return 32 - bit32.countlz(count - 1)
end

-- Build canonical layout plan for a struct schema table { [string]: Codec }.
function Plan.struct(fields: { [string]: any }): StructPlan
	local keys: { string } = {}
	for k in fields do
		if type(k) ~= "string" or #k == 0 then
			error("Ion.struct: field keys must be non-empty strings", 3)
		end
		table.insert(keys, k)
	end
	table.sort(keys)

	local bitFields: { FieldSlot } = {}
	local fixedFields: { FieldSlot } = {}
	local dynFields: { FieldSlot } = {}

	local headerBits = 0
	local sigParts = table.create(#keys) :: { string }

	for i, k in keys do
		local c = fields[k]
		if type(c) ~= "table" or type(c.signature) ~= "string" or type(c.write) ~= "function" or type(c.writeChecked) ~= "function" or type(c.read) ~= "function" or type(c.readSafe) ~= "function" then
			error(`Ion.struct: field "{k}" must be a valid Ion codec (wire codec required)`, 3)
		end
		sigParts[i] = Plan.encodeToken(k) .. "=" .. c.signature

		local bw: number? = c.bitWidth
		if c.kind == "opt" then
			local inner = c.inner
			if inner.kind == "bool" then
				local bp = headerBits
				headerBits += 2
				local slot: FieldSlot = {
					key = k,
					kind = "opt_bool",
					codec = c,
					inner = inner,
					bitPos = bp,
					bitWidth = 2,
					bitMask = if bp < 32 then bit32.lshift(1, bp) else 0,
					byteOffset = 0,
					byteSize = 0,
				}
				table.insert(bitFields, slot)
			else
				local bp = headerBits
				headerBits += 1
				local slot: FieldSlot = {
					key = k,
					kind = "opt",
					codec = c,
					inner = inner,
					bitPos = bp,
					bitWidth = 1,
					bitMask = if bp < 32 then bit32.lshift(1, bp) else 0,
					byteOffset = 0,
					byteSize = 0,
				}
				table.insert(bitFields, slot)
				table.insert(dynFields, slot)
			end
		elseif c.kind == "tagged" and c.discBits ~= nil and c.discBits <= 8 then
			local bp = headerBits
			local db = c.discBits :: number
			headerBits += db
			local slot: FieldSlot = {
				key = k,
				kind = "tagged",
				codec = c,
				inner = nil,
				bitPos = bp,
				bitWidth = db,
				bitMask = if bp < 32 and db > 0 then bit32.lshift(1, bp) else 0,
				byteOffset = 0,
				byteSize = 0,
			}
			table.insert(bitFields, slot)
			table.insert(dynFields, slot)
		elseif bw ~= nil and bw > 0 and bw <= 16 and c.readBits ~= nil and c.writeBits ~= nil then
			local bp = headerBits
			headerBits += bw
			local slot: FieldSlot = {
				key = k,
				kind = "bit",
				codec = c,
				inner = nil,
				bitPos = bp,
				bitWidth = bw,
				bitMask = if bp < 32 then bit32.lshift(1, bp) else 0,
				byteOffset = 0,
				byteSize = 0,
			}
			table.insert(bitFields, slot)
		elseif c.fixedSize ~= nil then
			local slot: FieldSlot = {
				key = k,
				kind = "fixed",
				codec = c,
				inner = nil,
				bitPos = 0,
				bitWidth = 0,
				bitMask = 0,
				byteOffset = 0, -- filled after headerBytes known
				byteSize = c.fixedSize :: number,
			}
			table.insert(fixedFields, slot)
		else
			local slot: FieldSlot = {
				key = k,
				kind = "dyn",
				codec = c,
				inner = nil,
				bitPos = 0,
				bitWidth = 0,
				bitMask = 0,
				byteOffset = 0,
				byteSize = 0,
			}
			table.insert(dynFields, slot)
		end
	end

	local headerBytes = if headerBits > 0 then math.ceil(headerBits / 8) else 0
	local bytePos = headerBytes
	for _, slot in fixedFields do
		slot.byteOffset = bytePos
		bytePos += slot.byteSize
	end

	local fixedSize: number? = if #dynFields == 0 then bytePos else nil
	local signature = "struct(" .. table.concat(sigParts, ",") .. ")"

	table.freeze(bitFields)
	return table.freeze({
		kind = "struct" :: "struct",
		signature = signature,
		keys = table.freeze(keys),
		bitFields = bitFields,
		fixedFields = table.freeze(fixedFields),
		dynFields = table.freeze(dynFields),
		headerBits = headerBits,
		headerBytes = headerBytes,
		useHdrReg = headerBytes > 0 and headerBytes <= 4,
		fixedPrefixBytes = bytePos,
		fixedSize = fixedSize,
		allBitFields = bitFields,
	})
end

return table.freeze(Plan)
