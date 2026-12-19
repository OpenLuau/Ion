--!strict
--!optimize 2

-- Opt-in Instance references (Ion.inst).
-- An Instance cannot be packed into a buffer, so the buffer holds its position in a reference
-- list that is sent beside the frame. Messages share the peer's normal batch and one list, so
-- they cost no extra remote calls and keep their order. Other channels are unaffected.

local Cursor = require("./Cursor")
local Plan = require("./Plan")
local Safety = require("./Safety")

type Writer = Cursor.Writer
type SafeCtx = Safety.SafeCtx

local MAX_REFS = 4096 -- per message

local Instances = {}
Instances.MAX_REFS = MAX_REFS

-- List being filled by the current send. Encoding never yields.
local outRefs: { any }? = nil
local outBase = 0
local outCount = 0

function Instances.beginWrite(refs: { any }, count: number)
	outRefs = refs
	outBase = count
	outCount = count
end

function Instances.endWrite(): number
	outRefs = nil
	return outCount
end

-- Received lists are keyed by frame, because a client listener that yields can interleave frames.
local frameRefs: { [buffer]: { any } } = setmetatable({}, { __mode = "k" }) :: any
local lastFrame: buffer? = nil
local lastRefs: { any }? = nil

function Instances.attach(frame: buffer, refs: { any }, cacheLast: boolean?)
	frameRefs[frame] = refs
	if cacheLast then
		lastFrame = frame
		lastRefs = refs
	end
end

function Instances.detach(frame: buffer)
	(frameRefs :: { [buffer]: { any }? })[frame] = nil
	if lastFrame == frame then
		lastFrame = nil
		lastRefs = nil
	end
end

function Instances.codec(className: string?): any
	if className ~= nil and (type(className) ~= "string" or className == "") then
		error("Ion.inst: expected a class name or nothing", 2)
	end
	local class = className or "Instance"
	local anyClass = class == "Instance"

	local function write(w: Writer, v: any)
		local refs = outRefs
		if refs == nil then
			error("Ion.inst can only be sent through an Ion.net event channel", 0)
		end
		local idx = 0
		if v ~= nil then
			idx = outCount
			if idx == 0 or refs[idx] ~= v then
				idx += 1
				if idx - outBase > MAX_REFS then
					error(`Ion.inst: more than {MAX_REFS} Instances in one message`, 0)
				end
				refs[idx] = v
				outCount = idx
			end
		end
		local p = w.pos
		local b = if p + 3 <= w.cap then w.buf else Cursor.ensure(w, 3)
		if idx < 255 then
			buffer.writeu8(b, p, idx)
			w.pos = p + 1
		else
			buffer.writeu8(b, p, 255)
			buffer.writeu16(b, p + 1, idx)
			w.pos = p + 3
		end
	end

	local function fail(ctx: SafeCtx, msg: string): (any, number)
		if ctx.noThrow then
			ctx.err = msg
			return nil, -1
		end
		error(msg, 0)
	end

	return table.freeze({
		kind = "inst",
		signature = `inst({Plan.encodeToken(class)})`,
		fixedSize = nil,
		minBits = 8,
		noThrowSafe = true,
		write = write,
		writeChecked = function(w: Writer, v: any)
			if v ~= nil and not (typeof(v) == "Instance" and (v :: Instance):IsA(class)) then
				error(`Ion.inst: expected {class}, got {if typeof(v) == "Instance" then v.ClassName else typeof(v)}`, 0)
			end
			write(w, v)
		end,
		read = function(b: buffer, pos: number): (any, number)
			local idx = buffer.readu8(b, pos)
			pos += 1
			if idx == 0 then
				return nil, pos
			elseif idx == 255 then
				idx = buffer.readu16(b, pos)
				pos += 2
			end
			local refs = if b == lastFrame then lastRefs else frameRefs[b]
			return if refs ~= nil then refs[idx] else nil, pos
		end,
		readSafe = function(b: buffer, pos: number, ctx: SafeCtx): (any, number)
			if pos + 1 > ctx.len then
				return fail(ctx, "buffer truncated")
			end
			local idx = buffer.readu8(b, pos)
			pos += 1
			if idx == 0 then
				return nil, pos
			elseif idx == 255 then
				if pos + 2 > ctx.len then
					return fail(ctx, "buffer truncated")
				end
				idx = buffer.readu16(b, pos)
				pos += 2
				if idx < 255 then
					return fail(ctx, "Ion.inst: non-canonical reference")
				elseif idx > MAX_REFS then
					return fail(ctx, `Ion.inst: reference index {idx} exceeds {MAX_REFS}`)
				end
			end
			local refs = if b == lastFrame then lastRefs else frameRefs[b]
			if refs == nil then
				return fail(ctx, "Ion.inst: frame has no references")
			end
			-- nil here means the Instance exists for the sender but not for us
			local v = refs[idx]
			if v ~= nil and (typeof(v) ~= "Instance" or not (anyClass or (v :: Instance):IsA(class))) then
				return fail(ctx, `Ion.inst: expected {class}`)
			end
			return v, pos
		end,
	})
end

-- True if a codec is, or contains, Ion.inst.
function Instances.contains(codec: any): boolean
	if type(codec) ~= "table" then
		return false
	end
	if codec.kind == "inst" then
		return true
	end
	if Instances.contains(codec.inner) or Instances.contains(codec.elem) or Instances.contains(codec.keyCodec) or Instances.contains(codec.valCodec) then
		return true
	end
	if codec.idxToCodec ~= nil then
		for _, variant in codec.idxToCodec do
			if Instances.contains(variant) then
				return true
			end
		end
	end
	if codec.kind == "struct" then
		for _, slot in codec._plan.dynFields do
			if Instances.contains(slot.codec) then
				return true
			end
		end
	end
	return false
end

return table.freeze(Instances)
