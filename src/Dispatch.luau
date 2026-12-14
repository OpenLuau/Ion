--!strict
-- Keep at most one idle coroutine worker for pooled async dispatch.
local idle: thread? = nil
local function call<Args...>(callback: (Args...) -> (), ...: Args...)
	callback(...)
	idle = coroutine.running()
end

local function worker()
	while true do
		call(coroutine.yield())
	end
end
return function<Args...>(callback: (Args...) -> (), ...: Args...)
	local cached = idle
	local workerThread: thread
	if cached and coroutine.status(cached) == "suspended" then
		workerThread = cached
		idle = nil
	else
		workerThread = coroutine.create(worker)
		coroutine.resume(workerThread)
	end
	task.spawn(workerThread, callback, ...)
end
