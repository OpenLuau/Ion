--!strict
--!optimize 2
--!native

-- Hostile-input validation context and resource budgets.
-- Always enforced on inbound network frames before invoking any user callback.

local Safety = {}

export type Limits = {
	read maxBytes: number, -- maximum encoded frame or payload size in bytes
	read maxItems: number, -- maximum total elements across arrays, maps, and batches
	read maxStringBytes: number, -- maximum byte length allowed for any string or buffer field
	read maxDepth: number, -- maximum recursive nesting depth during decoding
	read exact: boolean, -- require decoding to consume every byte with no trailing data
}

export type SafeCtx = {
	len: number,
	maxBytes: number,
	maxItems: number,
	itemsLeft: number,
	maxStringBytes: number,
	maxDepth: number,
	depth: number,
	exact: boolean,
	noThrow: boolean?,
	err: string?,
}

Safety.LIMITS = table.freeze({
	NET = table.freeze({
		maxBytes = 65536,
		maxItems = 524288,
		maxStringBytes = 65535,
		maxDepth = 16,
		exact = true,
	}),
	UNRELIABLE = table.freeze({
		maxBytes = 960,
		maxItems = 7680,
		maxStringBytes = 950,
		maxDepth = 12,
		exact = true,
	}),
})

function Safety.newCtx(len: number, limits: Limits?): SafeCtx
	local lim = limits or Safety.LIMITS.NET
	return {
		len = len,
		maxBytes = lim.maxBytes,
		maxItems = lim.maxItems,
		itemsLeft = lim.maxItems,
		maxStringBytes = lim.maxStringBytes,
		maxDepth = lim.maxDepth,
		depth = 0,
		exact = lim.exact,
		noThrow = nil,
		err = nil,
	}
end

function Safety.checkBounds(ctx: SafeCtx, pos: number, need: number)
	if pos + need > ctx.len then
		error("buffer truncated", 0)
	end
end

function Safety.checkItems(ctx: SafeCtx, count: number, remBytes: number, minBitsPerItem: number)
	if count > ctx.itemsLeft then
		error("item budget exceeded", 0)
	end
	if minBitsPerItem > 0 and count * minBitsPerItem > remBytes * 8 then
		error("collection count exceeds remaining buffer", 0)
	end
	ctx.itemsLeft -= count
end

function Safety.enterDepth(ctx: SafeCtx)
	local d = ctx.depth + 1
	if d > ctx.maxDepth then
		error("nesting depth exceeded", 0)
	end
	ctx.depth = d
end

function Safety.leaveDepth(ctx: SafeCtx)
	ctx.depth -= 1
end

-- Reject non-zero unused high bits in a bit-packed header/mask byte or 32-bit word.
function Safety.checkZeroPadding(word: number, usedBits: number)
	if usedBits < 32 and bit32.rshift(word, usedBits) ~= 0 then
		error("non-zero padding bits", 0)
	end
end

return table.freeze(Safety)
