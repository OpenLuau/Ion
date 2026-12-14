--!strict
-- Display-only traffic inspector view.
export type Event = {
	name: string,
	sendRate: number,
	receiveRate: number,
	msgRate: number,
	fields: {
		{
			name: string,
			rate: number,
		}
	},
	advice: string,
	settings: string?,
	signature: string?,
}
export type Report = {
	side: string,
	status: string,
	msgRate: number,
	sendRate: number,
	receiveRate: number,
	history: { number },
	events: { Event },
	read hot: string?,
}
type Callback = (action: string, enabled: boolean) -> ()

local rgb = Color3.fromRGB
local background, card, rail, ink, dim, green, blue, amber, accent = rgb(31, 33, 37), rgb(39, 42, 47), rgb(57, 61, 69), rgb(240, 241, 244), rgb(182, 189, 201), rgb(111, 214, 179), rgb(131, 184, 251), rgb(240, 196, 127), rgb(87, 152, 236)
local SAMPLES, PAGE = 60, 12

-- Property names are data here. Keep the concrete instance type at every call site.
local function configure<T>(object: T, parent: Instance, props: { [string]: unknown }, radius: number?): T
	local target: any = object
	for key, value in props do
		target[key] = value
	end
	if radius then
		Instance.new("UICorner", target).CornerRadius = UDim.new(0, radius)
	end
	target.Parent = parent
	return object
end

local function frame(parent: Instance, name: string, color: Color3, position: UDim2, size: UDim2, radius: number?): Frame
	return configure(Instance.new("Frame"), parent, {
		Name = name,
		Position = position,
		Size = size,
		BackgroundColor3 = color,
		BorderSizePixel = 0,
	}, radius)
end

local function label(parent: Instance, text: string, position: UDim2, size: UDim2, fontSize: number, color: Color3, bold: boolean?, right: boolean?): TextLabel
	return configure(Instance.new("TextLabel"), parent, {
		Name = if text == "" then "Value" else text,
		Position = position,
		Size = size,
		BackgroundTransparency = 1,
		Text = text,
		TextColor3 = color,
		TextSize = fontSize,
		Font = if bold then Enum.Font.BuilderSansBold else Enum.Font.BuilderSans,
		TextXAlignment = if right then Enum.TextXAlignment.Right else Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	})
end

local function button(parent: Instance, text: string, position: UDim2, size: UDim2): TextButton
	return configure(Instance.new("TextButton"), parent, {
		Name = text,
		Position = position,
		Size = size,
		Text = text,
		Font = Enum.Font.BuilderSansMedium,
		TextSize = 13,
		TextColor3 = ink,
		BackgroundColor3 = rail,
		BorderSizePixel = 0,
	}, 4)
end

local function setText(labelObject: TextLabel, text: string)
	if labelObject.Text ~= text then
		labelObject.Text = text
	end
end

local function rate(amount: number): string
	return if amount >= 1e6 then string.format("%.2f MB/s", amount / 1e6) elseif amount >= 1000 then string.format("%.2f kB/s", amount / 1000) elseif amount > 0 and amount < 1 then "<1 B/s" else string.format("%.0f B/s", amount)
end

local function messageRate(amount: number): string
	return if amount > 999 then string.format("%.1fk", amount / 1000) else string.format("%.1f", amount)
end

local function formatReport(report: Report, includeFields: boolean): string
	local lines = { `Ion | {report.side} | {report.status}`, "Payload only, excluding framing and engine compression.", string.format("Sent %.1f B/s | Received %.1f B/s | %.1f events/s", report.sendRate, report.receiveRate, report.msgRate) }
	if report.hot and report.hot ~= "" then
		table.insert(lines, "--hot=" .. report.hot)
	end
	for _, event in report.events do
		table.insert(lines, "")
		table.insert(lines, `{event.name} | {event.settings or ""}`)
		if event.signature then
			table.insert(lines, event.signature)
		end
		table.insert(lines, string.format("%.1f/s | %.1f B/event | sent %.1f B/s | received %.1f B/s", event.msgRate, (event.sendRate + event.receiveRate) / math.max(event.msgRate, 1e-9), event.sendRate, event.receiveRate))
		if includeFields then
			for _, item in event.fields do
				table.insert(lines, string.format("  %s %.1f B/s", item.name, item.rate))
			end
		end
		if event.advice ~= "" then
			table.insert(lines, event.advice)
		end
	end
	return table.concat(lines, "\n")
end

local function newCard(parent: ScrollingFrame, order: number)
	local root = frame(parent, "Event", card, UDim2.new(), UDim2.new(1, -4, 0, 56))
	root.LayoutOrder, root.AutomaticSize = order, Enum.AutomaticSize.Y
	local title, total = label(root, "", UDim2.fromOffset(12, 6), UDim2.new(1, -119, 0, 21), 15, ink, true), label(root, "", UDim2.new(1, -109, 0, 6), UDim2.fromOffset(97, 21), 14, ink, true, true)
	local meta, counts = label(root, "", UDim2.fromOffset(12, 27), UDim2.new(1, -24, 0, 17), 12, dim), label(root, "", UDim2.fromOffset(12, 45), UDim2.new(1, -24, 0, 17), 13, dim)
	local share = frame(frame(root, "Share", rail, UDim2.fromOffset(12, 68), UDim2.new(1, -24, 0, 2)), "Fill", accent, UDim2.new(), UDim2.new())
	local fields: {
		{
			name: TextLabel,
			value: TextLabel,
			fill: Frame,
			track: Frame,
		}
	} = {}
	local advice = label(root, "", UDim2.fromOffset(12, 78), UDim2.new(1, -24, 0, 0), 14, amber)
	advice.TextTruncate, advice.TextWrapped, advice.AutomaticSize, advice.TextYAlignment = Enum.TextTruncate.None, true, Enum.AutomaticSize.Y, Enum.TextYAlignment.Top
	configure(Instance.new("UIPadding"), root, {
		PaddingBottom = UDim.new(0, 12),
	})
	local function update(event: Event, totalBytes: number, showFields: boolean)
		local bandwidth = event.sendRate + event.receiveRate
		setText(title, event.name)
		setText(total, rate(bandwidth))
		setText(meta, event.settings or "Payload rate")
		local direction = if event.sendRate > 0 and event.receiveRate > 0 then "Both" elseif event.sendRate > 0 then "Sent" else "Received"

		local ratio = if totalBytes > 0 then math.clamp(bandwidth / totalBytes, 0, 1) else 0
		setText(counts, string.format("%s  ·  %s/s  ·  %d B/event  ·  %.0f%%", direction, messageRate(event.msgRate), if event.msgRate > 0 then math.round(bandwidth / event.msgRate) else 0, ratio * 100))
		if share.Size.X.Scale ~= ratio then
			share.Size = UDim2.fromScale(ratio, 1)
		end
		local count = if showFields then #event.fields else 0
		for i = 1, count do
			local item, row = event.fields[i], fields[i]
			if not row then
				local y = 77 + (i - 1) * 23
				local track = frame(root, "Proportion", rail, UDim2.new(1, -152, 0, y + 9), UDim2.fromOffset(51, 4))
				row = {
					name = label(root, "", UDim2.fromOffset(12, y), UDim2.new(1, -171, 0, 22), 13, dim),
					value = label(root, "", UDim2.new(1, -100, 0, y), UDim2.fromOffset(88, 22), 13, ink, false, true),
					track = track,
					fill = frame(track, "Field share", blue, UDim2.new(), UDim2.new()),
				}
				fields[i] = row
			end
			if not row.name.Visible then
				row.name.Visible, row.value.Visible = true, true
			end
			local progressBar = row.track
			if not progressBar.Visible then
				progressBar.Visible = true
			end
			local fraction = math.clamp(item.rate / math.max(bandwidth, 1e-9), 0, 1)
			if math.abs(row.fill.Size.X.Scale - fraction) > 1e-4 then
				row.fill.Size = UDim2.fromScale(fraction, 1)
			end
			setText(row.name, item.name)
			setText(row.value, rate(item.rate))
		end
		for i = count + 1, #fields do
			local fieldRow = fields[i]
			if fieldRow.name.Visible then
				fieldRow.name.Visible, fieldRow.value.Visible, fieldRow.track.Visible = false, false, false
			end
		end
		local top = if count > 0 then 84 + count * 23 else 79
		if advice.Position.Y.Offset ~= top then
			advice.Position = UDim2.fromOffset(12, top)
		end
		setText(advice, event.advice)
		if advice.Visible ~= (event.advice ~= "") then
			advice.Visible = event.advice ~= ""
		end
	end
	return {
		root = root,
		update = update,
	}
end

local function mount(parent: GuiObject, onAction: Callback?)
	local root = frame(parent, "Traffic", background, UDim2.new(), UDim2.fromScale(1, 1))
	local light = frame(root, "Status", dim, UDim2.fromOffset(14, 17), UDim2.fromOffset(7, 7), 4)
	local state = label(root, "", UDim2.fromOffset(28, 6), UDim2.new(1, -229, 0, 29), 13, ink, true)
	local pause, reset, export = button(root, "Pause", UDim2.new(1, -197, 0, 7), UDim2.fromOffset(62, 27)), button(root, "Reset", UDim2.new(1, -130, 0, 7), UDim2.fromOffset(54, 27)), button(root, "Report", UDim2.new(1, -71, 0, 7), UDim2.fromOffset(59, 27))
	local summary = frame(root, "Summary", background, UDim2.fromOffset(3, 42), UDim2.new(1, -6, 0, 139))
	local function metrics(i: number, name: string, color: Color3)
		label(summary, name, UDim2.new(i / 3, 11, 0, 7), UDim2.new(1 / 3, -12, 0, 16), 12, dim)
		return label(summary, "", UDim2.new(i / 3, 11, 0, 25), UDim2.new(1 / 3, -12, 0, 25), 17, color, true)
	end
	local sent, recv, freq = metrics(0, "Sent", ink), metrics(1, "Received", blue), metrics(2, "Events/s", ink)
	local plot = frame(summary, "Payload history", background, UDim2.fromOffset(12, 58), UDim2.new(1, -24, 0, 48))
	for _, y in { 0, 0.5, 1 } do
		frame(plot, "Guide", rail, UDim2.fromScale(0, y), UDim2.new(1, 0, 0, 1))
	end
	local bars: { Frame }, heights = {}, table.create(SAMPLES, 0)
	for i = 1, SAMPLES do
		local bar = frame(plot, "Sample", accent, UDim2.fromScale((i - 1) / SAMPLES, 1), UDim2.new(1 / SAMPLES, -1, 0, 0))
		bar.AnchorPoint = Vector2.new(0, 1)
		bars[i] = bar
	end
	label(summary, "Payload   ·   60 samples", UDim2.fromOffset(12, 111), UDim2.new(1, -135, 0, 19), 12, dim)
	local peak = label(summary, "", UDim2.new(1, -128, 0, 111), UDim2.fromOffset(116, 19), 12, dim, false, true)
	frame(root, "Divider", rail, UDim2.fromOffset(0, 181), UDim2.new(1, 0, 0, 1))
	local heading = label(root, "Events", UDim2.fromOffset(14, 188), UDim2.new(1, -140, 0, 29), 15, ink, true)
	local fields = button(root, "Fields on", UDim2.new(1, -93, 0, 189), UDim2.fromOffset(81, 26))
	fields.TextColor3 = blue
	local scroll: ScrollingFrame = configure(Instance.new("ScrollingFrame"), root, {
		Name = "Events",
		Position = UDim2.fromOffset(0, 223),
		Size = UDim2.new(1, 0, 1, -225),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		CanvasSize = UDim2.new(),
		ScrollBarThickness = 3,
		ScrollBarImageColor3 = dim,
		ScrollingDirection = Enum.ScrollingDirection.Y,
	})
	configure(Instance.new("UIListLayout"), scroll, {
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 2),
	})
	local empty = label(scroll, "", UDim2.new(), UDim2.new(1, -12, 0, 0), 14, dim)
	empty.TextTruncate, empty.TextWrapped, empty.AutomaticSize = Enum.TextTruncate.None, true, Enum.AutomaticSize.Y
	local more = button(scroll, "Show more", UDim2.new(), UDim2.new(1, -6, 0, 32))
	more.LayoutOrder, more.Visible = 2147483647, false
	local cards: {
		{
			root: Frame,
			update: (Event, number, boolean) -> (),
		}
	}, limit, paused, showF, current: Report?, expanded = {}, PAGE, false, true, nil, false
	local repRoot = frame(scroll, "Snapshot", background, UDim2.new(), UDim2.new(1, -5, 0, 0))
	repRoot.AutomaticSize, repRoot.Visible = Enum.AutomaticSize.Y, false
	local copy: TextBox = configure(Instance.new("TextBox"), repRoot, {
		Name = "TrafficReport",
		Position = UDim2.fromOffset(12, 0),
		Size = UDim2.new(1, -26, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundTransparency = 1,
		Font = Enum.Font.Code,
		TextSize = 14,
		ClearTextOnFocus = false,
		MultiLine = true,
		TextWrapped = true,
		TextColor3 = ink,
		Text = "",
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top,
		Visible = false,
	})
	local function render(report: Report)
		current = report
		local amount = #report.events
		local color = if paused then amber elseif report.status == "Live" then green else dim
		if light.BackgroundColor3 ~= color then
			light.BackgroundColor3 = color
		end
		export.Interactable = expanded or amount > 0 or (report.hot ~= nil and report.hot ~= "")
		export.TextColor3 = if export.Interactable then ink else dim
		setText(state, `{report.side}   ·   {if paused then "Paused" elseif amount == 0 then "Idle" else report.status}`)
		setText(sent, rate(report.sendRate))
		setText(recv, rate(report.receiveRate))
		setText(freq, messageRate(report.msgRate))
		local currentPeak, hist = 0, report.history
		for i = math.max(1, #hist - SAMPLES + 1), #hist do
			currentPeak = math.max(currentPeak, hist[i])
		end
		setText(peak, "Peak  " .. rate(currentPeak))
		for i = 1, SAMPLES do
			local sample = hist[#hist - SAMPLES + i] or 0
			local height = if currentPeak > 0 and sample > 0 then math.max(1, math.round(sample / currentPeak * 48)) else 0
			if heights[i] ~= height then
				heights[i] = height
				bars[i].Size = UDim2.new(1 / SAMPLES, -1, 0, height)
			end
		end
		if expanded then
			return
		end
		setText(heading, if amount == 0 then "Events" else "Events   ·   " .. amount)
		if empty.Visible ~= (amount == 0) then
			empty.Visible = amount == 0
		end
		if amount == 0 then
			local hint = if report.status == "Waiting for an Ion network" then "\nRequire your protocol on this side and check that inspect is enabled." elseif report.status == "No traffic this interval" then "\nSend an event on this side or wait for a message." else ""
			setText(empty, report.status .. hint)
		end
		for i = 1, math.min(amount, limit) do
			local row = cards[i] or newCard(scroll, i)
			cards[i] = row
			if not row.root.Visible then
				row.root.Visible = true
			end
			row.update(report.events[i], report.sendRate + report.receiveRate, showF)
		end
		for i = math.min(amount, limit) + 1, #cards do
			if cards[i].root.Visible then
				cards[i].root.Visible = false
			end
		end
		if more.Visible ~= (amount > limit) then
			more.Visible = amount > limit
		end
	end
	local function redraw()
		if current then
			render(current)
		end
	end
	local function closeReport()
		expanded = false
		heading.Size = UDim2.new(1, -140, 0, 29)
		copy.Visible, repRoot.Visible, fields.Visible, copy.Text, export.Text, scroll.CanvasPosition = false, false, true, "", "Report", Vector2.zero
		redraw()
	end
	export.Activated:Connect(function()
		if expanded then
			closeReport()
			return
		end
		if not current or not export.Interactable then
			return
		end
		expanded = true
		for _, eventCard in cards do
			eventCard.root.Visible = false
		end
		more.Visible, empty.Visible, fields.Visible, export.Text, heading.Size, scroll.CanvasPosition = false, false, false, "Back", UDim2.new(1, -20, 0, 29), Vector2.zero
		setText(heading, "Snapshot  ·  Select all to copy")
		copy.Text, copy.Visible, repRoot.Visible = formatReport(current, showF), true, true
	end)
	more.Activated:Connect(function()
		limit += PAGE
		redraw()
	end)
	pause.Activated:Connect(function()
		paused = not paused
		pause.Text, pause.TextColor3 = if paused then "Resume" else "Pause", if paused then amber else ink
		redraw()
		if onAction then
			onAction("pause", paused)
		end
	end)
	fields.Activated:Connect(function()
		showF = not showF
		fields.Text, fields.TextColor3 = if showF then "Fields on" else "Fields off", if showF then blue else dim
		redraw()
		if onAction then
			onAction("fields", showF)
		end
	end)
	reset.Activated:Connect(function()
		if expanded then
			closeReport()
		end
		limit, scroll.CanvasPosition = PAGE, Vector2.zero
		if onAction then
			onAction("reset", true)
		end
	end)
	return {
		render = render,
		destroy = function()
			root:Destroy()
		end,
	}
end
return table.freeze({
	configure = configure,
	mount = mount,
	formatReport = formatReport,
})
