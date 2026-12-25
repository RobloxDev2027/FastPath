--!strict
--!native
--!optimize 2
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Binary = require(script:WaitForChild("Binary") :: ModuleScript)
local IS_SERVER = RunService:IsServer()
local NetStream = {} :: any
local VERSION = "6.2.0-beta.1"
local FOLDER = "__NetStreamV6"
local CLIENT = {} :: any

-- Configuration and counters
export type Priority = "Background" | "Normal" | "High" | "Urgent"
export type EventOptions = {
	Id: number, Schema: any, From: ("Client" | "Server")?, Priority: Priority?,
	Unreliable: boolean?, Immediate: boolean?, Inline: boolean?, LatestOnly: boolean?,
	MaxPerSecond: number?, Burst: number?,
}
export type RequestHandle = {read Cancel: (...any) -> boolean, read IsPending: (...any) -> boolean}
local defaults: any = table.freeze({
	MaxPendingRPC = 512,
	MaxPeerRPC = 32,
	MaxQueuedMessages = 512,
	MaxQueuedBytes = 262144,
	MaxGlobalQueuedMessages = 16384,
	MaxGlobalQueuedBytes = 8388608,
	MaxDispatchBytes = 8388608,
	MaxDispatchBacklog = 2048,
	MaxPeerBacklog = 512,
	MaxPacketBytes = 4096,
	MaxPacketsPerSecond = 240,
	MaxMessagesPerSecond = 30000,
	MaxBytesPerSecond = 2097152,
	MaxPacketsPerFlush = 16,
	MaxPeerBytesPerHeartbeat = 67108864,
	AdaptiveScheduling = true,
	EarlyFlush = false,
	Profile = false,
	WideRPC = false,
	MaxPacketsPerHeartbeat = 128,
	MaxBytesPerHeartbeat = 262144,
	DispatchMaxPerSlice = 128,
	DispatchSliceSeconds = 0.0005,
	DispatchSlicesPerHeartbeat = 4,
	CompactUInt = false,
	CompactBundles = false,
	GroupedPacking = true,
	CrossRouteBatching = true,
	DeferredDispatch = true,
	RequireServerPolicies = true,
})
local config = table.clone(defaults) :: any
local stats = {} :: any
for _, name in {
	"CompactBundlesSent", "CompactBundlesReceived", "FlatPackets", "BatchCallbacks", "CompactSent", "CompactReceived", "EarlyFlushes", "BroadcastReuses", "EncodeSeconds", "PeerBudgetStops", "RetryStops", "DeferredReliable", "PressureFrames",
	"CacheHits", "CacheMisses", "CacheEvictions", "QueueSeconds", "DecodeSeconds",
	"DispatchSeconds", "DispatchWaitSeconds", "DispatchTimed", "ReplayRejected",
	"Queued", "Rejected", "SentMessages", "SentBytes",
	"SentBatches", "SendFailures", "ReceivedMessages", "ReceivedBytes",
	"ReceivedBatches", "MalformedPackets", "RateLimitedPackets", "PolicyRejected",
	"DispatchDrops", "CallbackErrors", "YieldRejected", "DispatchSlices",
	"Dispatched", "DispatchPeak", "DisconnectedDrops", "GlobalQueueRejects",
	"DispatchByteDrops", "UnprotectedDrops", "CancelledQueuedMessages",
} do stats[name] = 0 end
local routes = {} :: {[number]: any}
local names = {} :: {[string]: any}
local buckets = {} :: {[any]: any}
local ingress = {} :: {[any]: any}
local peerBacklog = {} :: {[any]: number}
local jobs = {} :: {[number]: any}
local head, tail, waiting = 1, 0, 0
local queuedMessages, queuedBytes, dispatchBytes = 0, 0, 0
local running, destroyed, pumping, scheduled, starting = false, false, false, false, false
local slices = 0
local ownedFolder: Folder? = nil
local reliable: RemoteEvent? = nil
local unreliable: UnreliableRemoteEvent? = nil
local connections = {} :: {RBXScriptConnection}
local Route = {} :: any
Route.__index = Route
NetStream.Types = Binary.Types
local function integer(value: any): boolean return type(value) == "number" and math.isfinite(value) and value % 1 == 0 end
local function playerAlive(peer: any): boolean return not IS_SERVER or (typeof(peer) == "Instance" and peer:IsA("Player") and peer.Parent == Players) end
local function peerKey(peer: any): any return if IS_SERVER then peer else CLIENT end

-- Per-player queues
local function queue(): any return {items = {}, skips = 0, extra = 0, first = 1, last = 0, bytes = 0} end
local cursor: any = nil
local active, packets, bytesUsed = 0, 0, 0
stats.BudgetStops = 0
stats.PacingStops = 0
stats.TargetFlushes = 0
stats.BudgetBypasses = 0
stats.InlineDispatches = 0
stats.InlineFallbacks = 0
stats.DirectScalars = 0
stats.DirectBatches = 0
stats.PriorityBypasses = 0
stats.PacingBypasses = 0
stats.LatestReplaced = 0
stats.BundlesSent = 0
stats.BundlesReceived = 0
stats.PacketsSaved = 0
local ranks: any = table.freeze({Background = 1, Normal = 2, High = 3, Urgent = 4})
local BUNDLE, MAX_ROUTES, UINT_ONE, UINT_BUNDLE = 0xA6, 8, 0xA7, 0xA8
local function compactPacket(route: any, value: number): buffer
	local data = buffer.create(route.unit - 4)
	buffer.writeu8(data, 0, UINT_ONE)
	buffer.writeu16(data, 1, route.Id)
	buffer.writeu8(data, 3, route.flat.width)
	buffer.writebits(data, 32, route.flat.width, value)
	return data
end
local spare: {any} = {}
-- Credits survive empty queues and repeated immediate/targeted sends.
local frame, share = 0, math.huge
local windows: {[any]: any} = {}
local function remaining(key: any): number
	local w = windows[key]
	local used = if w and w.frame == frame then w.bytes else 0
	return math.min(share, config.MaxPeerBytesPerHeartbeat) - used
end
local function blocked(b: any): string
	b.retryFrame = frame
	stats.DeferredReliable += 1
	return "retry"
end
local function getBucket(key: any): any
	local b: any = table.remove(spare)
	if b then
		b.key = key
		b.retryFrame = nil
		b.preferUnreliable = false
	else
		b = {key = key, reliable = queue(), unreliable = queue(), preferUnreliable = false}
	end
	if cursor then
		b.next = cursor
		b.prev = cursor.prev
		b.prev.next = b
		cursor.prev = b
	else
		b.next = b
		b.prev = b
		cursor = b
	end
	active += 1
	buckets[key] = b
	return b
end
local function unlink(b: any)
	if b == cursor then cursor = if b.next == b then nil else b.next end
	b.prev.next = b.next
	b.next.prev = b.prev
	buckets[b.key] = nil
	active -= 1
	if #spare < 64 and b.reliable.last == 0 and b.unreliable.last == 0 and not b.large then
		b.key = nil
		b.next = nil
		b.prev = nil
		table.insert(spare, b)
	end
end
local function queueCount(q: any): number return q.last - q.first + 1 + q.extra end
local function remove(q: any, count: number)
	queuedMessages -= count
	for i = q.first, q.first + count - 1 do
		local item = q.items[i]
		queuedBytes -= item.bytes
		q.bytes -= item.bytes
		if q.latest and item.route.LatestOnly then q.latest[item.route] = nil end
		q.items[i] = nil
	end
	q.first += count
	if q.first > q.last then q.first = 1; q.last = 0; q.skips = 0; q.prioritized = false; q.bytes = 0
	elseif q.first > 512 and q.first > q.last / 2 then
		local pending = q.last - q.first + 1
		local items = q.items
		table.move(items, q.first, q.last, 1, items)
		for i = math.max(q.first, pending+1), q.last do items[i] = nil end
		q.first = 1; q.last = pending
	end
end
local function discardBucket(key: any)
	local bucket = buckets[key]
	if not bucket then return end
	local count = queueCount(bucket.reliable) + queueCount(bucket.unreliable)
	queuedMessages -= count
	queuedBytes -= bucket.reliable.bytes + bucket.unreliable.bytes
	stats.CancelledQueuedMessages += count
	unlink(bucket)
end
local function send(peer: any, data: buffer, lossy: boolean): boolean
	if destroyed or not playerAlive(peer) then return false end
	packets += 1
	local size = buffer.len(data)
	bytesUsed += size
	local key = peerKey(peer)
	local w = windows[key]
	if not w then w = {}; windows[key] = w end
	if w.frame ~= frame then w.frame = frame; w.bytes = 0 end
	w.bytes += size
	local remote = (if lossy then unreliable else reliable) :: any
	if remote == nil then return false end
	local ok = if IS_SERVER then pcall(remote.FireClient, remote, peer, data) else pcall(remote.FireServer, remote, data)
	if ok and config.CompactUInt and buffer.readu8(data,0) == UINT_ONE then stats.CompactSent += 1 end
	return ok
end

-- Request lifecycle
local pending: {[number]: any} = {}
local outstanding: {[any]: number} = {}
local serial = 0
local nextDeadline = math.huge
for _, k in {"PendingRPC","RPCSucceeded","RPCFailed","RPCTimeouts","RPCCancelled","RPCIgnored","RPCReplyDrops"} do stats[k] = 0 end
local function finish(id: number, status: string, ...: any): boolean
	local entry = pending[id]
	if not entry then return false end
	pending[id] = nil
	stats.PendingRPC -= 1
	local key = entry.key
	local left = outstanding[key] - 1
	outstanding[key] = if left > 0 then left else nil
	local b = buckets[key]
	if b and not entry.sent and not destroyed and status ~= "disconnected" then
		local q = b.reliable
		for i = q.first, q.last do
			local item = q.items[i]
			if item.route == entry.route and item.row[1] == id then
				queuedMessages -= 1
				queuedBytes -= item.bytes
				q.bytes -= item.bytes
				stats.CancelledQueuedMessages += 1
				if i < q.last then table.move(q.items, i + 1, q.last, i, q.items) end
				q.items[q.last] = nil
				q.last -= 1
				if q.last < q.first then q.first = 1; q.last = 0; q.skips = 0; q.prioritized = false end
				if queueCount(q) + queueCount(b.unreliable) == 0 then unlink(b) end
				break
			end
		end
	end
	if status == "ok" then stats.RPCSucceeded += 1
	elseif status == "cancelled" then stats.RPCCancelled += 1
	elseif status == "timeout" then stats.RPCTimeouts += 1
	else stats.RPCFailed += 1 end
	task.defer(entry.callback, status, ...)
	return true
end
local function sweep(reason: string?, key: any?)
	if stats.PendingRPC == 0 then return end
	local now = os.clock()
	if not reason and now < nextDeadline then return end
	local earliest = math.huge
	for id, entry in pending do
		if reason then
			if key == nil or key == entry.key then finish(id, reason) end
		elseif now >= entry.deadline then
			finish(id, "timeout")
		else
			earliest = math.min(earliest, entry.deadline)
		end
	end
	if not reason then nextDeadline = earliest end
end

-- Outbound scheduling
local function refill(route: any, stamp: number?): number
	local now = stamp or os.clock()
	route.credit = math.min(route.burst, route.credit + (now - route.updated) * route.rate)
	route.updated = now
	return route.credit
end
-- Rotate only one eligible item, keeping every other route in order.
local function selectReady(q: any): boolean
	local first, items = q.first, q.items
	local front = items[first].route
	local now = if IS_SERVER then 0 else os.clock()
	local paced = not IS_SERVER and front.rate and refill(front, now) < 1
	local oldest = not q.prioritized or q.skips >= 7
	if not paced and (oldest or front.rank == 4) then q.skips = 0; return true end
	local best, rank = first, if paced then 0 else front.rank
	for i = first + 1, q.last do
		local route = items[i].route
		if route.rank <= rank then continue end
		if not IS_SERVER and route.rate and refill(route, now) < 1 then continue end
		best, rank = i, route.rank
		if oldest or rank == 4 then break end
	end
	if rank == 0 then stats.PacingStops += 1; return false end
	if best == first then q.skips = 0; return true end
	local chosen = items[best]
	table.move(items, first, best-1, first+1, items)
	items[first] = chosen
	if paced then stats.PacingBypasses += 1 else stats.PriorityBypasses += 1 end
	q.skips = if oldest then 0 else q.skips+1
	return true
end

-- Reliable UInt downlink. Compact entries carry a complete UInt descriptor.
local function bundle(b: any, q: any, limit: number): boolean
	local items, first = q.items, q.first
	local rank = items[first].route.rank
	local compact = config.CompactBundles
	local prefix = if compact then 3 else 7
	local cap = math.min(MAX_ROUTES, config.MaxPeerBacklog, config.MaxMessagesPerSecond)
	local size, count = 2, 0
	local previous: any = nil
	for i = first, math.min(q.last, first + cap - 1) do
		local item = items[i]
		local route = item.route
		if route.internal or not route.schema.scalar or route.rank ~= rank or route == previous then break end
		if item.values and item.first ~= item.last then break end
		local bytes = route.unit - 8 + prefix
		if size+bytes > limit or size+bytes+(count+1)*152 > config.MaxDispatchBytes then break end
		size += bytes
		count += 1
		previous = route
	end
	if count < 2 then return false end
	local data = buffer.create(size)
	buffer.writeu8(data, 0, if compact then UINT_BUNDLE else BUNDLE)
	buffer.writeu8(data, 1, count)
	local offset = 2
	for i = first, first + count - 1 do
		local item = items[i]
		local route = item.route
		local width = route.schema.scalar.width
		buffer.writeu16(data, offset, route.Id)
		if not compact then buffer.writeu32(data, offset+2, route.schema.hash) end
		buffer.writeu8(data, offset+prefix-1, width)
		buffer.writebits(data, (offset+prefix)*8, width, if item.values then item.values[item.first] else item.row[1])
		offset += route.unit - 8 + prefix
	end
	if send(b.key, data, false) then
		stats.SentMessages += count
		stats.SentBytes += size
		stats.SentBatches += 1
		stats.BundlesSent += 1
		if compact then stats.CompactBundlesSent += 1 end
		stats.PacketsSaved += count - 1
	else
		stats.SendFailures += count
		blocked(b)
		return true
	end
	remove(q, count)
	b.preferUnreliable = true
	return true
end
local function sendBatch(b: any, lossy: boolean): string
	local q = if lossy then b.unreliable else b.reliable
	if q.first > q.last then return "empty" end
	if not lossy and b.retryFrame == frame then stats.RetryStops += 1; return "retry" end
	if q.first < q.last and (q.prioritized or (not IS_SERVER and q.items[q.first].route.rate)) and not selectReady(q) then return "paced" end
	local route = q.items[q.first].route
	local capacity = math.min(queueCount(q), Binary.MaxCount, route.batchLimit)
	if not IS_SERVER and route.rate then
		capacity = math.min(capacity, math.floor(refill(route)))
		if capacity == 0 then stats.PacingStops += 1; return "paced" end
	end
	local available = remaining(b.key)
	local item = q.items[q.first]
	local minimum = if route.compact then route.unit-4 else route.unit or item.bytes
	if available < minimum then stats.PeerBudgetStops += 1; return "budget" end
	local limit = math.min(available, config.MaxBytesPerHeartbeat - bytesUsed, config.MaxPacketBytes, if lossy then 900 else Binary.MaxBytes)
	if minimum > limit then return "budget" end
	if IS_SERVER and q.first < q.last and not lossy and config.CrossRouteBatching and route.schema.scalar
		and (not item.values or item.first == item.last) and bundle(b, q, limit) then return if b.retryFrame == frame then "retry" else "sent" end
	if item.values then
		local count = math.min(capacity, item.last-item.first+1, math.floor((limit-Binary.HeaderBytes)*8/route.flat.width))
		local started = if config.Profile then os.clock() else nil
		if route.compact and count < 1 then count = 1 end
		local data = if route.compact and count == 1 then compactPacket(route, item.values[item.first])
			elseif item.preset and item.first == 1 and count == item.last then item.preset.data else Binary.EncodeValues(route.schema, route.Id, item.values, item.first, count)
		if started then stats.EncodeSeconds += os.clock() - started end
		if send(b.key,data,lossy) then
			if not IS_SERVER and route.rate then route.credit -= count end
			stats.SentMessages += count
			stats.SentBytes += buffer.len(data)
			stats.SentBatches += 1
		else
			stats.SendFailures += count
			if not lossy then return blocked(b) end
		end
		if item.first+count > item.last then
			q.extra -= count-1
			queuedMessages -= count-1
			remove(q,1)
		else
			local bytes = count*route.unit
			item.first += count
			-- Release large consumed prefixes without retaining a whole source batch.
			if item.first > 512 and item.first > item.last / 2 then
				local left = item.last - item.first + 1
				item.values = table.move(item.values, item.first, item.last, 1, table.create(left))
				item.first = 1
				item.last = left
			end
			item.bytes -= bytes
			q.extra -= count
			q.bytes -= bytes
			queuedMessages -= count
			queuedBytes -= bytes
		end
		b.preferUnreliable = not lossy
		return "sent"
	end
	-- A complete shared singleton needs no temporary array of rows.
	local snapshot = item.row
	if (snapshot.packet or route.compact) and (capacity == 1 or q.first == q.last
		or q.items[q.first+1].route ~= route or q.items[q.first+1].values
		or (route.compact and limit < Binary.HeaderBytes + math.ceil(route.flat.width * 2 / 8))) then
		local packet = snapshot.packet
		if packet then
			stats.BroadcastReuses += 1
		else
			packet = compactPacket(route, snapshot[1])
			if snapshot.broadcast then snapshot.packet = packet end
		end
		if send(b.key, packet, lossy) then
			stats.SentMessages += 1
			stats.SentBytes += buffer.len(packet)
			stats.SentBatches += 1
		else
			stats.SendFailures += 1
			if not lossy then return blocked(b) end
		end
		remove(q,1)
		b.preferUnreliable = not lossy
		return "sent"
	end
	local rows: {any} = table.create(math.min(capacity, q.last-q.first+1))
	local bits, count = 0, 0
	for i = q.first, math.min(q.last, q.first + capacity - 1) do
		local entry = q.items[i]
		if entry.route ~= route or entry.values or bits + entry.row.bits > (limit - Binary.HeaderBytes) * 8 then break end
		count += 1
		bits += entry.row.bits
		rows[count] = entry.row
	end
	-- A broadcast row is private and immutable after preparation. Cache only
	-- complete singleton frames, never a per-peer batch or caller-owned buffer.
	local shared = if count == 1 and rows[1].broadcast then rows[1] else nil
	local ok, data = true, if shared and not route.compact then shared.packet else nil
	if data then
		stats.BroadcastReuses += 1
	else
		local started = if config.Profile then os.clock() else nil
		ok, data = pcall(Binary.Encode, route.schema, route.Id, rows, 1, count, config.GroupedPacking)
		if started then stats.EncodeSeconds += os.clock() - started end
		if shared and ok and not route.compact then shared.packet = data end
	end
	local delivered = ok and send(b.key, data, lossy)
	if delivered then
		if not IS_SERVER and route.rate then route.credit -= count end
		stats.SentMessages += count
		stats.SentBytes += buffer.len(data)
		stats.SentBatches += 1
	else
		if not ok then packets += 1 end
		stats.SendFailures += count
		if not lossy and not route.isRequest and not route.onDrain then
			return blocked(b)
		end
	end
	remove(q, count)
	local onDrain: ((any, boolean) -> ())? = route.onDrain
	if onDrain then onDrain(b.key, delivered) end
	if route.isRequest then
		for _, row in rows do
			local id = row[1]
			local entry = pending[id]
			if entry then
				entry.sent = true
				if not delivered then finish(id, "send_failed") end
			end
		end
	end
	b.preferUnreliable = not lossy
	return "sent"
end
-- Try both transports before declaring a peer blocked. A large reliable packet
-- must not prevent a smaller unreliable packet from fitting the remaining budget.
local function servicePeer(b: any): string
	local first = sendBatch(b, b.preferUnreliable)
	if first == "sent" then return first end
	local second = sendBatch(b, not b.preferUnreliable)
	if second == "sent" then
		if first == "budget" then stats.BudgetBypasses += 1 end
		return second
	end
	if first == "retry" or second == "retry" then return "retry" end
	if first == "budget" or second == "budget" then return "budget" end
	if first == "paced" or second == "paced" then return "paced" end
	return "empty"
end

local function drainQueues(target: any?)
	if stats.PendingRPC > 0 then sweep(nil, nil) end
	if not cursor then return end
	if target then
		local b = buckets[target]
		if not b then return end
		if not playerAlive(b.key) then discardBucket(b.key); return end
		stats.TargetFlushes += 1
		for _ = 1, config.MaxPacketsPerFlush do
			if packets >= config.MaxPacketsPerHeartbeat then stats.BudgetStops += 1; break end
			local status = servicePeer(b)
			if status == "budget" then stats.BudgetStops += 1 end
			if queueCount(b.reliable) + queueCount(b.unreliable) == 0 then unlink(b); break end
			if status ~= "sent" then break end
		end
		return
	end
	local visits = active * config.MaxPacketsPerFlush
	local idle = 0
	while cursor and visits > 0 do
		if packets >= config.MaxPacketsPerHeartbeat then stats.BudgetStops += 1; break end
		local b = cursor
		visits -= 1
		if not playerAlive(b.key) then
			discardBucket(b.key)
			idle = 0
		else
			local status = servicePeer(b)
			if status == "budget" then stats.BudgetStops += 1 end
			cursor = b.next
			if queueCount(b.reliable) + queueCount(b.unreliable) == 0 then
				unlink(b)
				idle = 0
			elseif status == "sent" then
				idle = 0
			else
				idle += 1
			end
			if active == 0 or idle >= active then break end
		end
	end
end
local function drain(target: any?)
	if not config.Profile then return drainQueues(target) end
	local start = os.clock()
	drainQueues(target)
	stats.QueueSeconds += os.clock() - start
end
local function flushPeer(peer: any): boolean
	if destroyed or not running then return false end
	local key = peerKey(peer)
	drain(key)
	return buckets[key] == nil
end
-- Coalesce a burst until the next deferred turn. At most one early drain per frame.
local earlyFrame = -1
local function earlyDrain(expected: number)
	if destroyed or frame ~= expected or not cursor then return end
	stats.EarlyFlushes += 1
	drain(nil)
end
local function considerFlush(q: any, rank: number)
	if earlyFrame == frame or packets >= config.MaxPacketsPerHeartbeat then return end
	local threshold = if active > 1 then config.MaxPacketBytes else math.min(config.MaxQueuedBytes, config.MaxPacketBytes * 2)
	if rank < 4 and q.bytes < threshold and queueCount(q) < config.MaxQueuedMessages * 0.75 then return end
	earlyFrame = frame
	task.defer(earlyDrain, frame)
end
local function queueRow(route: any, key: any, row: any, bytes: number, shared: any?): boolean
	if route.LatestOnly and buckets[key] then
		local b = buckets[key]
		local q = b.unreliable
		local item = q.latest and q.latest[route]
		if item then
			local delta = bytes - item.bytes
			if queuedBytes + delta > config.MaxGlobalQueuedBytes then stats.Rejected += 1; stats.GlobalQueueRejects += 1; return false end
			if q.bytes + b.reliable.bytes + delta > config.MaxQueuedBytes then stats.Rejected += 1; return false end
			item.row, item.bytes = row, bytes
			q.bytes += delta
			queuedBytes += delta
			stats.LatestReplaced += 1
			return true
		end
	end
	if queuedMessages >= config.MaxGlobalQueuedMessages or queuedBytes + bytes > config.MaxGlobalQueuedBytes then stats.Rejected += 1; stats.GlobalQueueRejects += 1; return false end
	local bucket = buckets[key]
	local full = bucket and queueCount(bucket.reliable) + queueCount(bucket.unreliable) >= config.MaxQueuedMessages
	local used = if bucket then bucket.reliable.bytes + bucket.unreliable.bytes else 0
	if full or used + bytes > config.MaxQueuedBytes then
		stats.Rejected += 1
		return false
	end
	bucket = bucket or getBucket(key)
	local q = if route.Unreliable then bucket.unreliable else bucket.reliable
	if route.rank ~= 2 then q.prioritized = true end
	if q.last >= 64 then bucket.large = true end
	q.last += 1
	local entry = shared or {route = route, row = row, bytes = bytes}
	q.items[q.last] = entry
	if route.LatestOnly then
		if not q.latest then q.latest = {} end
		q.latest[route] = entry
	end
	q.bytes += bytes
	stats.Queued += 1
	queuedMessages += 1; queuedBytes += bytes
	if config.EarlyFlush then considerFlush(q, route.rank) end
	return true
end
-- Keep consecutive fixed single-field events in one private array. The queue
-- still charges each message, including its conservative per-row header.
local function checkValue(f: any, v: any)
	if f.kind == "uint" then
		assert(type(v) == "number" and v >= 0 and v <= f.hi and v % 1 == 0, "Integer out of range")
	elseif f.kind == "bool" then
		assert(type(v) == "boolean", "Expected boolean")
	else
		assert(type(v) == "vector" and math.isfinite(v.X) and math.isfinite(v.Y) and math.isfinite(v.Z), "Invalid Vector3")
	end
end
-- Immutable input may reuse one encoded packet per route. Weak references let the
-- caller release a preset by dropping its last reference.
local cacheSlots: {any} = {}
local cacheCursor = 0
local cache: {[any]: any} = {}
local function validateBatch(field: any, values: any, n: number)
	local count = 0
	if field.kind == "uint" then
		local hi = field.hi
		for k,v in values do
			count += 1
			if k ~= count or type(v) ~= "number" or v < 0 or v > hi or v%1 ~= 0 then error("Invalid UInt array") end
		end
	elseif field.kind == "bool" then
		for k,v in values do
			count += 1
			if k ~= count or type(v) ~= "boolean" then error("Invalid Bool array") end
		end
	else
		for k,v in values do
			count += 1
			if k ~= count or type(v) ~= "vector" or not math.isfinite(v.X) or not math.isfinite(v.Y) or not math.isfinite(v.Z) then error("Invalid Vector3 array") end
		end
	end
	assert(count == n, "Expected dense array")
end
local function queueValues(route: any, key: any, value: any, batch: boolean, immediate: boolean?): boolean
	local n = 1
	local field = route.flat
	if batch then
		assert(type(value) == "table" and getmetatable(value) == nil, "Expected a plain array")
		n = #value
		assert(n >= 1 and n <= 8192, "Expected 1..8192 values")
	end
	local unit = route.unit
	local bytes = unit*n
	assert(unit <= (if route.Unreliable then math.min(config.MaxPacketBytes,900) else config.MaxPacketBytes), "Value exceeds packet size")
	if queuedMessages+n > config.MaxGlobalQueuedMessages or queuedBytes+bytes > config.MaxGlobalQueuedBytes then
		stats.Rejected += n
		stats.GlobalQueueRejects += n
		return false
	end
	local b = buckets[key]
	if n > config.MaxQueuedMessages or bytes > config.MaxQueuedBytes or (b and
		(queueCount(b.reliable)+queueCount(b.unreliable)+n > config.MaxQueuedMessages or b.reliable.bytes+b.unreliable.bytes+bytes > config.MaxQueuedBytes)) then
		stats.Rejected += n
		return false
	end
	local preset: any = nil
	if batch then
		local size = (if route.compact and n == 1 then 4 else Binary.HeaderBytes) + math.ceil(field.width*n/8)
		local direct = immediate and not b and n <= Binary.MaxCount and n <= route.batchLimit and packets < config.MaxPacketsPerHeartbeat
			and size <= remaining(key) and size <= config.MaxPacketBytes and (not route.Unreliable or size <= 900)
			and bytesUsed + size <= config.MaxBytesPerHeartbeat and (IS_SERVER or not route.rate or refill(route) >= n)
		if n <= Binary.MaxCount and size <= (if route.Unreliable then math.min(900, config.MaxPacketBytes) else config.MaxPacketBytes) and not (route.compact and n == 1) and table.isfrozen(value) then
			preset = cache[route]
			if not preset or preset.ref[1] ~= value then
				stats.CacheMisses += 1
				local encoded = Binary.EncodeCheckedValues(route.schema,route.Id,value,n)
				if not preset then
					cacheCursor = cacheCursor % 64 + 1
					local victim = cacheSlots[cacheCursor]
					if victim then cache[victim] = nil; stats.CacheEvictions += 1 end
					cacheSlots[cacheCursor] = route
				else stats.CacheEvictions += 1 end
				preset = {ref=setmetatable({value},{__mode="v"}), data=encoded}
				cache[route] = preset
			else stats.CacheHits += 1
			end
		end
		if direct then
			local data
			if route.compact and n == 1 then
				validateBatch(field, value, n)
				data = compactPacket(route, value[1])
			else
				data = if preset then preset.data else Binary.EncodeCheckedValues(route.schema, route.Id, value, n)
			end
			if not send(if IS_SERVER then key else nil, data, route.Unreliable) then stats.SendFailures += n; return false end
			if not IS_SERVER and route.rate then route.credit -= n end
			stats.DirectBatches += 1
			stats.SentMessages += n
			stats.SentBatches += 1
			stats.SentBytes += size
			return true
		end
		if not preset then validateBatch(field,value,n) end
	else
		checkValue(field,value)
	end
	b = b or getBucket(key)
	local q = if route.Unreliable then b.unreliable else b.reliable
	local item = q.items[q.last]
	if not preset and item and not item.preset and item.route == route and item.values and item.last+n <= Binary.MaxCount then
		q.extra += n
		if batch then table.move(value,1,n,item.last+1,item.values) else item.values[item.last+1] = value end
		item.last += n
		item.bytes += bytes
	else
		if route.rank ~= 2 then q.prioritized = true end
		if q.last >= 64 then b.large = true end
		q.last += 1
		q.extra += n-1
		q.items[q.last] = {route=route, preset=preset, values=if preset then value elseif batch then table.move(value,1,n,1,table.create(n)) else {value}, first=1, last=n, bytes=bytes}
	end
	q.bytes += bytes
	stats.Queued += n
	queuedMessages += n
	queuedBytes += bytes
	if config.EarlyFlush then considerFlush(q, route.rank) end
	return true
end
local function submitBatch(route: any, peer: any, values: any, immediate: boolean): boolean
	assert(running and not destroyed and routes[route.Id] == route and not route.inboundOnly and route.flat and not route.internal, "Expected single UInt, Bool or Vector3 event")
	assert(playerAlive(peer), "Invalid player")
	local flush = immediate or route.Immediate
	if not queueValues(route,peerKey(peer),values,true,flush) then return false end
	if flush and cursor then flushPeer(peer) end
	return true
end
function Route:FireBatchClient(peer: Player, values: {any}): boolean
	assert(IS_SERVER, "Server only")
	return submitBatch(self,peer,values,false)
end
function Route:FireBatchServer(values: {any}): boolean
	assert(not IS_SERVER, "Client only")
	return submitBatch(self,nil,values,false)
end
function Route:FireBatchClientNow(peer: Player, values: {any}): boolean
	assert(IS_SERVER, "Server only")
	return submitBatch(self,peer,values,true)
end
function Route:FireBatchServerNow(values: {any}): boolean
	assert(not IS_SERVER, "Client only")
	return submitBatch(self,nil,values,true)
end
local function enqueue(route: any, peer: any, immediate: boolean, ...: any): boolean
	assert(running and not destroyed and routes[route.Id] == route and not route.inboundOnly, "NetStream is stopped or route is invalid")
	assert(playerAlive(peer), "Invalid player")
	local limit = if route.Unreliable then math.min(config.MaxPacketBytes, 900) else config.MaxPacketBytes
	local key = peerKey(peer)
	local direct = (immediate or route.Immediate) and buckets[key] == nil
		and packets < config.MaxPacketsPerHeartbeat and (IS_SERVER or not route.rate or (route.schema.scalar ~= nil and refill(route) >= 1))
		and (if route.compact then route.unit-4 elseif route.schema.scalar then Binary.HeaderBytes + math.ceil(route.schema.scalar.width / 8) else limit) <= math.min(remaining(key), config.MaxBytesPerHeartbeat - bytesUsed)
	if direct and route.schema.scalar then
		assert(Binary.HeaderBytes + math.ceil(route.schema.scalar.width / 8) <= limit, "Message exceeds transport packet limit")
		local data
		if route.compact then
			assert(select("#", ...) == 1, "Expected one unsigned scalar")
			local value = ...
			checkValue(route.flat, value)
			data = compactPacket(route, value)
		else
			data = Binary.EncodeScalar(route.schema, route.Id, ...)
		end
		stats.DirectScalars += 1
		if send(peer, data, route.Unreliable) then
			if not IS_SERVER and route.rate then route.credit -= 1 end
			stats.SentMessages += 1; stats.SentBytes += buffer.len(data); stats.SentBatches += 1
			return true
		end
		stats.SendFailures += 1
		return false
	end
	if not direct and route.flat and not route.internal then
		assert(select("#", ...) == 1, "Expected one value")
		if not queueValues(route,key,(...),false) then return false end
		if immediate or route.Immediate then flushPeer(peer) end
		return true
	end
	-- Reject saturated queues before snapshotting potentially large buffers.
	if not direct and not route.LatestOnly then
		local existing = buckets[key]
		if existing and queueCount(existing.reliable) + queueCount(existing.unreliable) >= config.MaxQueuedMessages then stats.Rejected += 1; return false end
		if queuedMessages >= config.MaxGlobalQueuedMessages or queuedBytes + Binary.HeaderBytes > config.MaxGlobalQueuedBytes then stats.Rejected += 1; stats.GlobalQueueRejects += 1; return false end
	end
	local row = Binary.PrepareLimited(route.schema, limit, ...)
	local bytes = Binary.HeaderBytes + math.ceil(row.bits / 8)
	assert(bytes <= limit, "Message exceeds transport packet limit")
	-- No queue allocation or batch scan when an immediate send has no older work.
	if direct then
		local ok, data = pcall(Binary.Encode, route.schema, route.Id, {row}, 1, 1, config.GroupedPacking)
		if ok and send(peer, data, route.Unreliable) then
			stats.SentMessages += 1; stats.SentBytes += buffer.len(data); stats.SentBatches += 1
			return true
		end
		stats.SendFailures += 1
		return false
	end
	if not queueRow(route, key, row, bytes) then return false end
	if immediate or route.Immediate then flushPeer(peer) end
	return true
end

-- Events and broadcasts
function Route:FireServer(...: any): boolean assert(not IS_SERVER, "Client only"); return enqueue(self, nil, false, ...) end
function Route:FireServerNow(...: any): boolean assert(not IS_SERVER, "Client only"); return enqueue(self, nil, true, ...) end
function Route.FireClient(self: any, player: Player, ...: any): boolean
	assert(IS_SERVER, "Server only")
	local b = buckets[player]
	if b and self.flat and not self.Immediate and not self.internal then
		local q = if self.Unreliable then b.unreliable else b.reliable
		local item = q.items[q.last]
		local bytes: number = self.unit
		if item and item.route == self and item.values and not item.preset and item.last < Binary.MaxCount
			and queuedMessages < config.MaxGlobalQueuedMessages and queuedBytes + bytes <= config.MaxGlobalQueuedBytes
			and queueCount(b.reliable) + queueCount(b.unreliable) < config.MaxQueuedMessages
			and b.reliable.bytes + b.unreliable.bytes + bytes <= config.MaxQueuedBytes then
			assert(playerAlive(player) and select("#", ...) == 1 and not self.inboundOnly, "Invalid event")
			local v = ...
			checkValue(self.flat,v)
			item.last += 1
			item.values[item.last] = v
			item.bytes += bytes
			q.extra += 1
			q.bytes += bytes
			queuedMessages += 1
			queuedBytes += bytes
			stats.Queued += 1
			if config.EarlyFlush then considerFlush(q, self.rank) end
			return true
		end
	end
	return enqueue(self, player, false, ...)
end
function Route:FireClientNow(player: Player, ...: any): boolean assert(IS_SERVER, "Server only"); return enqueue(self, player, true, ...) end
local function broadcast(route: any, peers: {any}, except: any, ...: any): number
	assert(IS_SERVER and running and not destroyed and routes[route.Id] == route and not route.inboundOnly, "Invalid server broadcast")
	local accepted = 0
	local row, shared = nil :: any, nil :: any
	local bytes = 0
	for _, peer in peers do
		if peer == except or not playerAlive(peer) then continue end
		if route.Immediate then
			if enqueue(route, peer, false, ...) then accepted += 1 end
		else
			if not row then
				local limit = if route.Unreliable then math.min(config.MaxPacketBytes, 900) else config.MaxPacketBytes
				row = Binary.PrepareLimited(route.schema, limit, ...)
				row.broadcast = #peers > 1
				bytes = Binary.HeaderBytes + math.ceil(row.bits / 8)
				-- LatestOnly replacements mutate the queue entry and must stay per peer.
				if row.broadcast and not route.LatestOnly then shared = {route=route,row=row,bytes=bytes} end
			end
			if queueRow(route, peer, row, bytes, shared) then accepted += 1 end
		end
	end
	return accepted
end
function Route:FireAll(...: any): number
	assert(IS_SERVER, "Server only")
	return broadcast(self, Players:GetPlayers(), nil, ...)
end
function Route:FireExcept(peer: Player, ...: any): number
	assert(IS_SERVER and playerAlive(peer), "Expected live player")
	return broadcast(self, Players:GetPlayers(), peer, ...)
end
function Route:FireList(list: {Player}, ...: any): number
	assert(IS_SERVER and type(list) == "table" and getmetatable(list) == nil, "Expected player list")
	local seen: any = {}
	local peers: {any} = {}
	local count = #list
	for i in list do assert(integer(i) and i >= 1 and i <= count, "Expected dense array") end
	for i = 1, count do
		local peer = list[i]
		assert(playerAlive(peer), "Expected live player")
		if not seen[peer] then seen[peer] = true; table.insert(peers, peer) end
	end
	return broadcast(self, peers, nil, ...)
end
function Route:FireSet(set: {[Player]: boolean}, ...: any): number
	assert(IS_SERVER and type(set) == "table" and getmetatable(set) == nil, "Expected player set")
	local peers: {any} = {}
	for peer, include in set do
		assert(playerAlive(peer) and type(include) == "boolean", "Invalid player set")
		if include then table.insert(peers, peer) end
	end
	return broadcast(self, peers, nil, ...)
end

-- Listeners and inboxes
local inboxCleanup: {[any]: () -> ()} = {}
local function clearInbox(node: any)
	local cleanup = inboxCleanup[node]
	if cleanup then inboxCleanup[node] = nil; cleanup() end
end
local function disconnect(route: any, node: any)
	if not node.Connected then return end
	node.Connected = false
	clearInbox(node)
	if route.dispatchNext == node then route.dispatchNext = node.next end
	if node.prev then node.prev.next = node.next else route.first = node.next end
	if node.next then node.next.prev = node.prev else route.last = node.prev end
	node.prev, node.next, node.route, node.callback = nil, nil, nil, nil
end
function Route.Connect(self: any, callback: (...any) -> ()): any
	assert(not destroyed and routes[self.Id] == self and type(callback) == "function", "Invalid callback or route")
	assert(not self.first or not self.first.batch, "A batch listener owns this route")
	self.listenerEpoch += 1
	local node = {Connected = true, callback = callback, prev = self.last, next = nil, once = false, epoch = self.listenerEpoch} :: any
	if self.last then self.last.next = node else self.first = node end
	self.last = node
	function node:Disconnect() disconnect(self.route, self) end
	node.route = self
	return node
end
-- Client only. A single subscriber receives a frozen array per packet.
function Route.ConnectBatch(self: any, callback: ({any}) -> ()): any
	assert(not IS_SERVER and not self.first and not self.internal and self.flat and not self.outboundOnly,
		"ConnectBatch needs an unused client UInt, Bool or Vector3 receive route")
	local node = self:Connect(callback)
	node.batch = true
	return node
end
function Route:Once(callback: (...any) -> ()): any local node = self:Connect(callback); node.once = true; return node end
function Route.DisconnectAll(self: any)
	local node = self.first
	while node do
		local following = node.next
		disconnect(self, node)
		node = following
	end
	self.first = nil; self.last = nil
end
function Route:Inbox(capacity: number): any
	assert(integer(capacity) and capacity >= 1 and capacity <= 256 and not self.outboundOnly, "Invalid inbox")
	local messages: {any} = table.create(capacity)
	local first, size, dropped = 1, 0, 0
	local node = self:Connect(function(...)
		if size == capacity then
			first = first % capacity + 1
			size -= 1
			dropped += 1
		end
		messages[(first-1+size)%capacity+1] = table.pack(...)
		size += 1
	end)
	local api: any = {}
	function api:Poll(): any
		if not node.Connected or size == 0 then return nil end
		local row = messages[first]
		messages[first] = nil
		first = first % capacity + 1
		size -= 1
		return row
	end
	function api:Count(): number return size end
	function api:Dropped(): number return dropped end
	function api:Disconnect() node:Disconnect() end
	inboxCleanup[node] = function() table.clear(messages); size = 0 end
	return table.freeze(api)
end

-- Policy and dispatch
local function nonYielding(callback: any, ...: any): (boolean, any)
	local thread = coroutine.create(callback)
	local ok, result = coroutine.resume(thread, ...)
	if coroutine.status(thread) ~= "dead" then
		stats.YieldRejected += 1
		-- task.cancel handles Roblox-scheduled waits; close is a fallback for plain coroutine.yield.
		local cancelled = pcall(task.cancel, thread)
		if not cancelled and coroutine.status(thread) ~= "dead" then pcall(coroutine.close, thread) end
		return false, nil
	end
	return ok, result
end
-- Only private, synchronous state handlers run inside the dispatch job's pcall.
local stateHandlers: {[any]: (...any) -> ()} = {}
local function allow(route: any, player: any, row: any): boolean
	if not IS_SERVER then return true end
	if not playerAlive(player) or destroyed then return false end
	local policy = route.policy
	if stateHandlers[route] then return policy ~= nil and policy.Validate(player, row[1]) == true end
	if not policy then return not config.RequireServerPolicies end
	for pass = 1, 2 do
		local predicate = if pass == 1 then policy.Validate else policy.Authorize
		if predicate then
			local ok, result = nonYielding(predicate, player, table.unpack(row, 1, row.n))
			if not ok or result ~= true or destroyed or not playerAlive(player) then return false end
		end
	end
	return true
end
local function dispatch(route: any, player: any, row: any)
	if not playerAlive(player) then stats.DisconnectedDrops += 1; return end
	if not allow(route, player, row) then stats.PolicyRejected += 1; return end
	if row.batchNode then
		local node = row.batchNode
		if node.Connected then
			if not nonYielding(node.callback, row.values) then stats.CallbackErrors += 1 end
			stats.BatchCallbacks += 1
			stats.Dispatched += row.messages
		end
		return
	end
	local handler = stateHandlers[route]
	if handler then
		if IS_SERVER then handler(player, row[1]) else handler(table.unpack(row, 1, row.n)) end
		stats.Dispatched += 1
		return
	end
	local node = route.first
	-- A queued scalar predating a listener mode change cannot be passed as an array.
	if node and node.batch then return end
	local epoch = route.listenerEpoch
	while node and node.epoch <= epoch and not destroyed and playerAlive(player) do
		route.dispatchNext = node.next
		if node.Connected then
			local callback = node.callback
			if node.once then disconnect(route, node) end
			local ok = if IS_SERVER then nonYielding(callback, player, table.unpack(row, 1, row.n)) else nonYielding(callback, table.unpack(row, 1, row.n))
			if not ok then stats.CallbackErrors += 1 end
		end
		node = route.dispatchNext
	end
	route.dispatchNext = nil
	stats.Dispatched += 1
end
-- Every packet belongs to one peer. Discard all of its pending rows together.
local function removeJobs(peer: any)
	if not peerBacklog[peer] then return end
	local write = head
	for i = head, tail do
		local job = jobs[i]
		if job.player == peer then
			dispatchBytes -= job.charge
			local left = job.messages or 1
			stats.DisconnectedDrops += left
			waiting -= left
		else
			jobs[write] = job
			write += 1
		end
	end
	for i = write, tail do jobs[i] = nil end
	tail = write - 1
	if head > tail then head, tail = 1, 0 end
	peerBacklog[peer] = nil
end
local function pump(inlineCount: number?)
	if pumping or destroyed or head > tail then return end
	pumping = true
	local deadline = os.clock() + config.DispatchSliceSeconds
	local maximum = math.min(config.DispatchMaxPerSlice, inlineCount or config.DispatchMaxPerSlice)
	local ok, err = pcall(function()
		local count = 0
		while not destroyed and head <= tail and count < maximum do
			local job = jobs[head]
			local cost = if job.batchNode then job.messages else 1
			local final = true
			if job.index then
				job[1] = job.values[job.index]
				job.index += 1
				job.messages -= 1
				final = job.messages == 0
			end
			if final then jobs[head] = nil; head += 1 end
			count += cost
			waiting -= cost
			local key = peerKey(job.player)
			local n = (peerBacklog[key] or cost) - cost
			peerBacklog[key] = if n > 0 then n else nil
			-- FIFO: the last job owns the full packet charge. Release even on callback errors.
			local start = if job.arrived then os.clock() else nil
			local dispatched, dispatchError = pcall(dispatch, job.route, job.player, job)
			if start then
				stats.DispatchSeconds += os.clock() - start
				stats.DispatchWaitSeconds += start - job.arrived
				stats.DispatchTimed += 1
			end
			if not destroyed and final then dispatchBytes -= job.charge end
			if inlineCount then stats.InlineDispatches += 1 end
			if not dispatched then stats.CallbackErrors += 1; warn("[NetStreamV6] Dispatch job error:", dispatchError) end
			if os.clock() >= deadline then break end
		end
	end)
	pumping = false
	if head > tail then head = 1; tail = 0
	elseif head > 4096 and head > tail / 2 then
		local pending = tail - head + 1
		local compact = table.create(pending)
		for i = 1, pending do compact[i] = jobs[head + i - 1] end
		jobs = compact; head = 1; tail = pending
	end
	stats.DispatchSlices += 1
	if not ok then warn("[NetStreamV6] Dispatch error:", err) end
end
local function schedule()
	if destroyed or not config.DeferredDispatch or scheduled or pumping or head > tail or slices >= config.DispatchSlicesPerHeartbeat then return end
	scheduled = true
	task.defer(function()
		scheduled = false
		if destroyed or pumping or head > tail or slices >= config.DispatchSlicesPerHeartbeat then return end
		slices += 1
		pump()
		schedule()
	end)
end
local function tokenAllowed(route: any, peer: any, count: number): boolean
	if not IS_SERVER or not route.rate then return true end
	local now = os.clock()
	local state = route.tokens[peer]
	if not state then state = {tokens = route.burst, at = now}; route.tokens[peer] = state end
	state.tokens = math.min(route.burst, state.tokens + (now - state.at) * route.rate); state.at = now
	if state.tokens < count then return false end
	state.tokens -= count
	return true
end
local function admit(peer: any, data: buffer, lossy: boolean, key: any, rate: any, size: number, id: number, hash: number, count: number, width: number?, offset: number)
	local route = routes[id]
	if not route or (width and (route.internal or not route.schema.scalar or route.schema.scalar.width ~= width)) or route.outboundOnly or route.Unreliable ~= lossy or route.schema.hash ~= hash then stats.MalformedPackets += 1; return end
	rate.messages += count
	if rate.messages > config.MaxMessagesPerSecond then stats.RateLimitedPackets += 1; return end
	if waiting + count > config.MaxDispatchBacklog or (peerBacklog[key] or 0) + count > config.MaxPeerBacklog then stats.DispatchDrops += count; return end
	if not tokenAllowed(route, peer, count) then stats.RateLimitedPackets += 1; return end
	-- Default-deny before materializing untrusted argument rows. Policy predicates still run at dispatch.
	if IS_SERVER and config.RequireServerPolicies and not route.policy then stats.PolicyRejected += count; stats.UnprotectedDrops += count; return end
	-- Conservative accounting for encoded storage plus row/job overhead (not exact heap bytes).
	local charge = size + count * (128 + route.schema.count * 24)
	if dispatchBytes + charge > config.MaxDispatchBytes then stats.DispatchDrops += count; stats.DispatchByteDrops += count; return end
	-- Header, route, schema and counts have already passed admission.
	local single: any = nil
	local rows: any = nil
	local values: any = nil
	if width then
		single = {n = 1, buffer.readbits(data, offset*8, width)}
	elseif count == 1 and route.schema.scalar then
		local bits = route.schema.scalar.width
		offset = Binary.HeaderBytes * 8
		local pad = size * 8 - offset - bits
		if pad < 0 or pad >= 8 or (pad > 0 and buffer.readbits(data, offset + bits, pad) ~= 0) then
			stats.MalformedPackets += 1
			return
		end
		single = {n = 1, buffer.readbits(data, offset, bits)}
	else
		local start = if config.Profile then os.clock() else nil
		local flat = count > 1 and route.flat and not route.internal
		local valid, decoded
		if flat then valid, decoded = pcall(Binary.DecodeValues, route.schema, id, data)
		else valid, decoded = pcall(Binary.Decode, route.schema, id, data, config.GroupedPacking) end
		if start then stats.DecodeSeconds += os.clock() - start end
		if not valid then stats.MalformedPackets += 1; return end
		if flat then values = decoded; stats.FlatPackets += 1 else rows = decoded end
	end
	-- The entire packet has been decoded before any callbacks are queued.
	if not width or offset == 4 then stats.ReceivedBatches += 1 end
	if width and offset == 4 then stats.CompactReceived += 1 end
	stats.ReceivedBytes += size; stats.ReceivedMessages += count
	if not route.first and not stateHandlers[route] then return end
	dispatchBytes += charge
	if route.first and route.first.batch then
		local array = values or {if single then single[1] else rows[1][1]}
		single = {values=table.freeze(array), messages=count, batchNode=route.first}
	elseif values then
		-- Only one row is visible to the dispatcher. Callbacks get scalar arguments.
		single = {values=values, messages=count, index=1, n=1}
	end
	if route.Inline then
		-- One packet consumes a dispatch slice. Never jump the FIFO or reenter a handler.
		-- Preserve one deferred slice for a burst behind the first replies.
		local inlineLimit = math.max(1, config.DispatchSlicesPerHeartbeat - 1)
		if count == 1 and head > tail and not pumping and slices < inlineLimit then
			slices += 1
			stats.DispatchSlices += 1
			stats.InlineDispatches += 1
			pumping = true
			local success, err = pcall(dispatch, route, peer, single or rows[1])
			pumping = false
			if not destroyed then dispatchBytes -= charge end
			if not success then stats.CallbackErrors += 1; warn("[NetStreamV6] Inline dispatch error", err) end
			if head <= tail then schedule() end
			return
		end
		stats.InlineFallbacks += 1
	end
	local arrived = if config.Profile then os.clock() else nil
	local jobsNeeded = if single then 1 else count
	for i = 1, jobsNeeded do
		tail += 1
		-- Decoded rows are private. Only their positional values reach callbacks.
		local job = single or rows[i]
		job.route, job.player, job.arrived = route, peer, arrived
		job.charge = if i == jobsNeeded then charge else 0
		jobs[tail] = job
	end
	peerBacklog[key] = (peerBacklog[key] or 0) + count
	waiting += count
	stats.DispatchPeak = math.max(stats.DispatchPeak, waiting)
	schedule()
end

-- Verify all boundaries and padding before dispatching the first entry.
local function validBundle(data: buffer, size: number, count: number, prefix: number): boolean
	if count < 2 or count > MAX_ROUTES then return false end
	local pos = 2
	for _ = 1, count do
		if pos + prefix >= size then return false end
		local width = buffer.readu8(data, pos+prefix-1)
		local route = routes[buffer.readu16(data, pos)]
		if not route or route.internal or route.outboundOnly or route.Unreliable or not route.schema.scalar
			or width ~= route.schema.scalar.width or (prefix == 7 and buffer.readu32(data, pos+2) ~= route.schema.hash) then return false end
		local bytes = math.ceil(width/8)
		pos += prefix + bytes
		if pos > size then return false end
		local pad = bytes*8 - width
		if pad > 0 and buffer.readbits(data, pos*8-pad, pad) ~= 0 then return false end
	end
	return pos == size
end
local function receive(peer: any, data: any, lossy: boolean)
	if destroyed or not running or not playerAlive(peer) then return end
	local key = peerKey(peer)
	local now = os.clock()
	local rate = ingress[key]
	if not rate or now - rate.at >= 1 then rate = {at = now, packets = 0, bytes = 0, messages = 0}; ingress[key] = rate end
	local size = if typeof(data) == "buffer" then buffer.len(data) else 0
	rate.packets += 1; rate.bytes += size
	if rate.packets > config.MaxPacketsPerSecond or rate.bytes > config.MaxBytesPerSecond then stats.RateLimitedPackets += 1; return end
	local limit = if lossy then math.min(config.MaxPacketBytes, 900) else config.MaxPacketBytes
	if config.CompactUInt and size >= 5 and size <= 8 and buffer.readu8(data, 0) == UINT_ONE then
		local id, width = buffer.readu16(data,1), buffer.readu8(data,3)
		local route = routes[id]
		local pad = 8*(size-4) - width
		if not route or not route.compact or width ~= route.flat.width or pad < 0 or pad >= 8
			or (pad > 0 and buffer.readbits(data,32+width,pad) ~= 0) then stats.MalformedPackets += 1; return end
		admit(peer,data,lossy,key,rate,size,id,route.schema.hash,1,width,4)
		return
	end
	if size < Binary.HeaderBytes or size > limit then stats.MalformedPackets += 1; return end
	local tag = buffer.readu8(data,0)
	if not IS_SERVER and not lossy and (tag == BUNDLE or (tag == UINT_BUNDLE and config.CompactBundles)) then
		local count = buffer.readu8(data,1)
		local prefix = if tag == BUNDLE then 7 else 3
		if not validBundle(data,size,count,prefix) then stats.MalformedPackets += 1; return end
		-- Reserve a complete bundle before any callback, including reentrant inline listeners.
		rate.messages += count
		if rate.messages > config.MaxMessagesPerSecond then stats.RateLimitedPackets += 1; return end
		if waiting + count > config.MaxDispatchBacklog or (peerBacklog[key] or 0)+count > config.MaxPeerBacklog then
			stats.DispatchDrops += count
			return
		end
		if dispatchBytes+size+count*152 > config.MaxDispatchBytes then
			stats.DispatchDrops += count
			stats.DispatchByteDrops += count
			return
		end
		stats.BundlesReceived += 1
		if prefix == 3 then stats.CompactBundlesReceived += 1 end
		stats.ReceivedBatches += 1
		stats.ReceivedBytes += size
		stats.ReceivedMessages += count
		local arrived = if config.Profile then os.clock() else nil
		local pos, queued, inline = 2, 0, 0
		local canInline = head > tail and not pumping and slices < math.max(1,config.DispatchSlicesPerHeartbeat-1)
		for _=1,count do
			local route = routes[buffer.readu16(data,pos)]
			local width = route.schema.scalar.width
			local bytes = prefix+math.ceil(width/8)
			if route.first then
				local value = buffer.readbits(data,(pos+prefix)*8,width)
				local job: any = if route.first.batch then {batchNode=route.first, values=table.freeze({value}), messages=1} else {n=1,value}
				local charge = bytes+152+(if queued==0 then 2 else 0)
				job.route,job.arrived,job.charge = route,arrived,charge
				dispatchBytes += charge
				tail += 1
				jobs[tail] = job
				if route.Inline and canInline and inline==queued and inline < config.DispatchMaxPerSlice then inline += 1
				elseif route.Inline then stats.InlineFallbacks += 1 end
				queued += 1
			end
			pos += bytes
		end
		if queued > 0 then
			peerBacklog[key] = (peerBacklog[key] or 0)+queued
			waiting += queued
			stats.DispatchPeak = math.max(stats.DispatchPeak,waiting)
			if inline > 0 then slices += 1; pump(inline) end
			schedule()
		end
		return
	end
	local id, hash, count = Binary.TryHeader(data)
	if id == nil or hash == nil or count == nil then stats.MalformedPackets += 1; return end
	admit(peer, data, lossy, key, rate, size, id, hash, count, nil, 0)
end

-- Configuration and transport startup
function NetStream.Configure(options: any): any
	assert(not running and not starting and not destroyed and type(options) == "table" and getmetatable(options) == nil, "Configure before Start or Event")
	local nextConfig = table.clone(config)
	for key, value in options do
		local default = defaults[key]
		assert(default ~= nil and type(value) == type(default), "Invalid configuration option: " .. tostring(key))
		if type(value) == "number" then
			assert(math.isfinite(value) and value > 0 and value <= 9007199254740991, "Invalid configuration value")
			if key ~= "DispatchSliceSeconds" then assert(integer(value), "Expected integer configuration") end
		end
		nextConfig[key] = value
	end
	assert(nextConfig.MaxPacketBytes >= Binary.HeaderBytes and nextConfig.MaxPacketBytes <= Binary.MaxBytes, "Invalid packet limit")
	assert(nextConfig.MaxQueuedMessages <= 8192 and nextConfig.MaxQueuedBytes <= 8388608 and nextConfig.MaxDispatchBacklog <= 32768 and nextConfig.MaxPeerBacklog <= nextConfig.MaxDispatchBacklog, "Excessive queue limit")
	assert(nextConfig.MaxGlobalQueuedMessages <= 65536 and nextConfig.MaxGlobalQueuedBytes <= 67108864 and nextConfig.MaxDispatchBytes <= 67108864, "Excessive global memory budget")
	assert(nextConfig.MaxPacketsPerFlush <= 64 and nextConfig.DispatchMaxPerSlice <= 2048 and nextConfig.DispatchSlicesPerHeartbeat <= 8 and nextConfig.DispatchSliceSeconds <= 0.01, "Excessive scheduler limit")
	assert(nextConfig.MaxPacketsPerHeartbeat <= 65536 and nextConfig.MaxBytesPerHeartbeat >= nextConfig.MaxPacketBytes and nextConfig.MaxBytesPerHeartbeat <= 67108864, "Invalid heartbeat budget")
	assert(nextConfig.MaxPeerBytesPerHeartbeat >= nextConfig.MaxPacketBytes and nextConfig.MaxPeerBytesPerHeartbeat <= 67108864, "Peer budget must fit a packet")
	assert(nextConfig.MaxPeerRPC <= nextConfig.MaxPendingRPC and nextConfig.MaxPendingRPC <= 4096, "Invalid RPC limits")
	config = nextConfig
	return NetStream
end
local stateHooks: {(string, any) -> ()} = {}
for _, k in {"StateSnapshots","StateDeltas","StateAcks","StateResyncs","StateRetries","StateStale","StateGaps","StateBackpressure","StateBytesSaved"} do stats[k] = 0 end
local function startTransport()
	local folder: any
	if IS_SERVER then
		assert(not ReplicatedStorage:FindFirstChild(FOLDER), "Modern NetStream transport already exists")
		local created = Instance.new("Folder")
		ownedFolder = created
		folder = created; folder.Name = FOLDER
		local r = Instance.new("RemoteEvent"); r.Name = "Reliable"; r.Parent = folder; reliable = r
		local u = Instance.new("UnreliableRemoteEvent"); u.Name = "Unreliable"; u.Parent = folder; unreliable = u
	else
		folder = ReplicatedStorage:WaitForChild(FOLDER, 10)
		assert(folder and folder:IsA("Folder"), "Modern NetStream server not ready")
		local r = folder:WaitForChild("Reliable", 10); local u = folder:WaitForChild("Unreliable", 10)
		assert(r and r:IsA("RemoteEvent") and u and u:IsA("UnreliableRemoteEvent"), "Transport mismatch")
		reliable = r; unreliable = u
	end
	assert(not destroyed, "NetStream destroyed during startup")
	local r = reliable :: RemoteEvent
	local u = unreliable :: UnreliableRemoteEvent
	if IS_SERVER then
		connections[#connections + 1] = r.OnServerEvent:Connect(function(player, data) receive(player, data, false) end)
		connections[#connections + 1] = u.OnServerEvent:Connect(function(player, data) receive(player, data, true) end)
		connections[#connections + 1] = Players.PlayerRemoving:Connect(function(player)
			for _, hook in stateHooks do hook("remove", player) end
			sweep("disconnected", player)
			discardBucket(player); windows[player] = nil; ingress[player] = nil; removeJobs(player)
			for _, route in routes do route.tokens[player] = nil end
		end)
	else
		connections[#connections + 1] = r.OnClientEvent:Connect(function(data) receive(nil, data, false) end)
		connections[#connections + 1] = u.OnClientEvent:Connect(function(data) receive(nil, data, true) end)
	end
	connections[#connections + 1] = RunService.Heartbeat:Connect(function()
		if destroyed then return end
		packets, bytesUsed = 0, 0
		frame += 1
		share = math.huge
		if config.AdaptiveScheduling and active > 1 and queuedBytes > config.MaxBytesPerHeartbeat then
			-- Allow twice an even share for uneven loads. Never strand a full packet.
			share = math.max(config.MaxPacketBytes, math.ceil(2 * config.MaxBytesPerHeartbeat / active))
			stats.PressureFrames += 1
		end
		slices = if head <= tail then 1 else 0
		pump()
		if destroyed then return end
		if IS_SERVER and #stateHooks > 0 then
			local now = os.clock()
			for _, hook in stateHooks do hook("tick", now) end
		end
		drain(nil)
		schedule()
	end)
	running = true
	if IS_SERVER then folder.Parent = ReplicatedStorage end
end
function NetStream.Start(): any
	assert(not destroyed, "NetStream destroyed")
	if running then return NetStream end
	if starting then
		local deadline = os.clock() + 35
		while starting and not destroyed and os.clock() < deadline do task.wait() end
		assert(running and not destroyed, "NetStream startup failed")
		return NetStream
	end
	starting = true
	local ok, err = pcall(startTransport)
	starting = false
	if not ok then
		for _, connection in connections do connection:Disconnect() end
		table.clear(connections)
		if ownedFolder then ownedFolder:Destroy(); ownedFolder = nil end
		reliable = nil; unreliable = nil; running = false
		error(err, 2)
	end
	return NetStream
end

-- Event registration
local routeOptions = table.freeze({Priority = true, LatestOnly = true, Inline = true, From = true, Id = true, Schema = true, Unreliable = true, Immediate = true, MaxPerSecond = true, Burst = true}) :: any
function NetStream.Event(name: string, options: EventOptions): any
	assert(not destroyed and type(name) == "string" and #name > 0 and type(options) == "table" and getmetatable(options) == nil, "Event requires a name and options")
	for key in options :: any do assert(routeOptions[key], "Unknown route option: " .. tostring(key)) end
	local id = options.Id
	assert(integer(id) and id >= 1 and id <= 65535, "Explicit Id must be 1..65535")
	assert(options.Unreliable == nil or type(options.Unreliable) == "boolean", "Invalid reliability option")
	assert(options.Immediate == nil or type(options.Immediate) == "boolean", "Invalid immediate option")
	assert(options.Inline == nil or type(options.Inline) == "boolean", "Invalid Inline flag")
	local priority = if options.Priority == nil then "Normal" else options.Priority
	assert(type(priority) == "string" and ranks[priority], "Invalid Priority")
	assert(options.LatestOnly == nil or type(options.LatestOnly) == "boolean", "Invalid LatestOnly")
	assert(not options.LatestOnly or options.Unreliable == true, "LatestOnly requires an unreliable event")
	local from = options.From
	assert(from == nil or from == "Client" or from == "Server", "Invalid event direction")
	local schema = Binary.Compile(options.Schema)
	local rate = options.MaxPerSecond
	local burst = if options.Burst == nil then rate else options.Burst
	assert((rate == nil and burst == nil) or (rate ~= nil and burst ~= nil and integer(rate) and rate > 0 and rate <= 9007199254740991 and integer(burst) and burst > 0 and burst <= 9007199254740991), "Invalid route rate limit")
	NetStream.Start()
	local old = routes[id]
	if old then
		assert(not old.internal and old.From == from and old.Name == name
			and old.schema.signature == schema.signature and old.Unreliable == (options.Unreliable == true)
			and old.Immediate == (options.Immediate == true) and old.Inline == (options.Inline == true)
			and old.Priority == priority and old.LatestOnly == (options.LatestOnly == true)
			and old.rate == rate and old.burst == burst, "Conflicting route registration")
		return old
	end
	assert(not names[name], "Duplicate route name")
	local route: any = setmetatable({
		Name = name, Id = id, schema = schema,
		Unreliable = options.Unreliable == true, Immediate = options.Immediate == true,
		rate = rate, burst = burst, credit = burst, updated = os.clock(),
		batchLimit = math.min(config.MaxPeerBacklog, config.MaxMessagesPerSecond, if IS_SERVER then Binary.MaxCount else burst or Binary.MaxCount),
		tokens = setmetatable({}, {__mode = "k"}),
		first = nil, last = nil, listenerEpoch = 0,
	}, Route)
	route.Priority, route.rank = priority, ranks[priority]
	route.LatestOnly = options.LatestOnly == true
	local f = schema.fields[1]
	if not route.LatestOnly and schema.count == 1 and not f.optional and (f.kind == "uint" or f.kind == "bool" or f.kind == "vector") then
		route.flat = f
		route.unit = Binary.HeaderBytes + math.ceil(f.width/8)
	end
	route.compact = config.CompactUInt and route.flat ~= nil and schema.scalar ~= nil
	route.Inline = options.Inline == true
	route.From = from
	route.inboundOnly = from == (if IS_SERVER then "Client" else "Server")
	route.outboundOnly = from == (if IS_SERVER then "Server" else "Client")
	routes[id] = route; names[name] = route
	return route
end
function NetStream.Unreliable(name: string, options: any): any
	assert(type(options) == "table" and getmetatable(options) == nil, "Invalid route options")
	local copy = table.clone(options); copy.Unreliable = true; return NetStream.Event(name, copy)
end
function NetStream.SetServerPolicy(route: any, policy: any): any
	assert(IS_SERVER and not destroyed and type(route) == "table" and routes[route.Id] == route and type(policy) == "table" and getmetatable(policy) == nil, "Invalid server policy")
	assert(policy.Validate ~= nil or policy.Authorize ~= nil, "Policy must validate or authorize")
	for key, value in policy do assert((key == "Validate" or key == "Authorize") and type(value) == "function", "Invalid policy predicate") end
	route.policy = table.freeze(table.clone(policy)); return route
end

-- Remote calls
local function withId(spec: any): {any}
	local shape = Binary.Compile(spec)
	local minBytes = Binary.HeaderBytes + (if config.WideRPC then 8 else 4) + math.ceil(shape.minBits/8)
	assert(minBytes <= math.min(config.MaxPacketBytes, config.MaxQueuedBytes, config.MaxGlobalQueuedBytes), "RPC tuple cannot fit")
	local fields = table.clone(shape.fields)
	assert(#fields <= 63, "RPC allows 63 payload fields")
	table.insert(fields, 1, if config.WideRPC then Binary.Types.F64 else Binary.Types.U32)
	return fields
end
function NetStream.RPC(name: string, options: any): any
	assert(type(name) == "string" and #name > 0 and type(options) == "table" and getmetatable(options) == nil, "Invalid RPC")
	local valid: any = {Id=true, Request=true, Response=true, Timeout=true, MaxPerSecond=true, Burst=true}
	for k in options do assert(valid[k], "Unknown RPC option") end
	local base = options.Id
	local timeout = if options.Timeout == nil then 5 else options.Timeout
	assert(integer(base) and base >= 1 and base <= 65533, "RPC needs three consecutive IDs")
	assert(type(timeout) == "number" and timeout > 0 and timeout <= 120, "Invalid timeout")
	local input = withId(options.Request)
	local output = withId(options.Response)
	NetStream.Start()
	for i, suffix in {"",":result",":error"} do
		assert(not routes[base+i-1] and not names[name..suffix], "RPC route collision")
	end
	local maxId = if config.WideRPC then 9007199254740991 else 4294967295
	assert(config.MaxPacketBytes >= (if config.WideRPC then 16 else 12), "RPC identifier cannot fit")
	local request = NetStream.Event(name, {Id=base, Schema=input, MaxPerSecond=options.MaxPerSecond, Burst=options.Burst})
	local result = NetStream.Event(name..":result", {Id=base+1, Schema=output})
	local failure = NetStream.Event(name..":error", {Id=base+2, Schema=if config.WideRPC then Binary.Types.F64 else Binary.Types.U32})
	request.isRequest = true
	request.internal = true
	request.compact = false
	result.internal = true
	result.compact = false
	failure.internal = true
	failure.compact = false
	local rpc: any = {}
	local function matches(peer: any, id: number): boolean
		local entry = pending[id]
		if not entry or not entry.sent or entry.route ~= request or entry.key ~= peerKey(peer) then
			stats.RPCIgnored += 1
			return false
		end
		return true
	end
	local function reply(peer: any, id: number, status: string, ...: any)
		if not matches(peer, id) then return end
		if os.clock() >= pending[id].deadline then finish(id, "timeout")
		else finish(id, status, ...) end
	end
	if IS_SERVER then
		NetStream.SetServerPolicy(result, {Validate=matches})
		NetStream.SetServerPolicy(failure, {Validate=matches})
		result:Connect(function(peer, id, ...) reply(peer, id, "ok", ...) end)
		failure:Connect(function(peer, id) reply(peer, id, "remote_error") end)
	else
		result:Connect(function(id, ...) reply(nil, id, "ok", ...) end)
		failure:Connect(function(id) reply(nil, id, "remote_error") end)
	end
	local bound = false
	function rpc:Bind(handler: (...any) -> ...any, authorize: ((...any) -> boolean)?)
		assert(not bound and not destroyed and type(handler) == "function", "Invalid or duplicate handler")
		if IS_SERVER then
			assert(type(authorize) == "function", "Server RPC requires authorization")
			request.seen = setmetatable({}, {__mode="k"})
			NetStream.SetServerPolicy(request, {Authorize=function(peer: any, id: number, ...: any)
				if not integer(id) or id <= 0 or id > maxId then return false end
				local previous = request.seen[peer] or 0
				if id <= previous then stats.ReplayRejected += 1; return false end
				if (authorize :: (...any) -> boolean)(peer, ...) ~= true then return false end
				request.seen[peer] = id
				return true
			end})
		else assert(authorize == nil, "Authorization is server only") end
		bound = true
		local function callHandler(peer: any, ...: any)
			if IS_SERVER then return table.pack(handler(peer, ...)) end
			return table.pack(handler(...))
		end
		local function invoke(peer: any, id: number, ...: any)
			local ok, values = nonYielding(callHandler, peer, ...)
			if destroyed or not playerAlive(peer) then return end
			if ok then
				local encoded, accepted = pcall(enqueue, result, peer, false, id, table.unpack(values, 1, values.n))
				if encoded and accepted then return end
			end
			local sent, accepted = pcall(enqueue, failure, peer, false, id)
			if not sent or not accepted then stats.RPCReplyDrops += 1 end
		end
		if IS_SERVER then request:Connect(invoke)
		else request:Connect(function(id, ...) invoke(nil, id, ...) end) end
	end
	local function start(peer: any, callback: any, ...: any): (RequestHandle?, string?)
		assert(type(callback) == "function" and not destroyed and playerAlive(peer), "Invalid RPC call")
		local key = peerKey(peer)
		if stats.PendingRPC >= config.MaxPendingRPC or (outstanding[key] or 0) >= config.MaxPeerRPC then return nil, "busy" end
		if serial >= maxId then return nil, "exhausted" end
		local id = serial + 1
		if not enqueue(request, peer, false, id, ...) then return nil, "queue_full" end
		serial = id
		local deadline = os.clock() + timeout
		nextDeadline = math.min(nextDeadline, deadline)
		pending[id] = {route = request, key = key, callback = callback, deadline = deadline}
		stats.PendingRPC += 1
		outstanding[key] = (outstanding[key] or 0) + 1
		return table.freeze({Cancel=function() return finish(id, "cancelled") end, IsPending=function() return pending[id] ~= nil end}), nil
	end
	function rpc:RequestServer(callback: any, ...: any): (any, string?)
		assert(not IS_SERVER, "Client only")
		return start(nil, callback, ...)
	end
	function rpc:RequestClient(peer: Player, callback: any, ...: any): (any, string?)
		assert(IS_SERVER, "Server only")
		return start(peer, callback, ...)
	end
	return table.freeze(rpc)
end

-- State replication
function NetStream.State(name: string, options: any): any
	assert(type(name) == "string" and #name > 0 and type(options) == "table" and getmetatable(options) == nil, "Invalid state")
	for k in options do assert(k == "Id" or k == "Schema", "Unknown state option") end
	local id = options.Id
	assert(integer(id) and id >= 1 and id <= 65533, "State requires three consecutive IDs")
	local shape = Binary.Compile(options.Schema)
	local n = shape.count
	assert(n >= 1 and n <= 62, "State needs 1..62 required fields")
	local fullSpec: {any} = {Binary.Types.U32}
	local patchSpec: {any} = {Binary.Types.U32, Binary.Types.U32}
	for i, f in shape.fields do
		assert(not f.optional and f.kind ~= "buffer", "Use required immutable fields")
		fullSpec[i+1] = f
		patchSpec[i+2] = Binary.Types.Optional(f)
	end
	NetStream.Start()
	local stateLimit = math.min(config.MaxPacketBytes, config.MaxQueuedBytes, config.MaxGlobalQueuedBytes)
	assert(Binary.HeaderBytes + math.ceil((32 + shape.minBits)/8) <= stateLimit, "State cannot fit")
	for i, suffix in {"",":delta",":ack"} do
		assert(not routes[id+i-1] and not names[name..suffix], "State route collision")
	end
	local full = NetStream.Event(name, {Id=id, Schema=fullSpec})
	local delta = NetStream.Event(name..":delta", {Id=id+1, Schema=patchSpec})
	local ack = NetStream.Event(name..":ack", {Id=id+2, Schema=Binary.Types.U32, MaxPerSecond=60, Burst=60})
	full.internal = true
	full.compact = false
	delta.internal = true
	delta.compact = false
	ack.internal = true
	ack.compact = false
	full.outboundOnly = IS_SERVER
	delta.outboundOnly = IS_SERVER
	ack.outboundOnly = not IS_SERVER
	local records: {[any]: any} = {}
	local dirty: {[any]: any} = {}
	local api: any = {}
	local current: any = nil
	local version = 0
	local listener: any = nil
	local epoch = 0
	local function notify(expected: number, values: any, rev: number)
		if not destroyed and epoch == expected and listener and not nonYielding(listener, values, rev) then stats.CallbackErrors += 1 end
	end
	local function transmit(peer: any, r: any, now: number)
		local route = full
		local args = r.latest
		-- Only reuse private, validated immutable scalar tuples. Presence bits include false.
		local threshold = (math.ceil(args.bits / 8) - 1) * 8
		local bits = 64 + n
		if r.base and not r.force and not r.flight and bits <= threshold then
			local patch: any = nil
			for i = 1, n do
				local value = args[i+1]
				if value ~= r.base[i+1] then
					bits += Binary.FieldBits(shape.fields[i],value)
					if bits > threshold then break end
					if not patch then patch = table.create(n+2) end
					patch[i+2] = value
				end
			end
			if bits <= threshold then
				patch = patch or table.create(n+2)
				patch[1], patch[2] = r.base[1], args[1]
				patch.n = n+2
				patch.bits = bits
				route = delta
				args = patch
			end
		end
		if not queueRow(route, peer, args, Binary.HeaderBytes + math.ceil(args.bits/8)) then
			stats.StateBackpressure += 1
			r.due = now + 0.1
			return
		end
		if r.flight then stats.StateRetries += 1 end
		if route == full then stats.StateSnapshots += 1 else
			stats.StateDeltas += 1
			stats.StateBytesSaved += math.ceil(r.latest.bits/8) - math.ceil(args.bits/8)
		end
		r.queued = true
		r.flight = r.latest
		r.force = false
	end
	local function drained(peer: any, delivered: boolean)
		local r = records[peer]
		if not r then return end
		r.queued = false
		if delivered then r.sent = r.flight[1] end
		r.due = os.clock() + r.delay
		r.delay = math.min(8, r.delay * 2)
	end
	if IS_SERVER then
		full.onDrain = drained
		delta.onDrain = drained
		NetStream.SetServerPolicy(ack, {Validate=function(peer: any, rev: number)
			local r = records[peer]
			return r ~= nil and (rev == 0 or (not r.queued and r.sent == rev and r.flight ~= nil and r.flight[1] == rev))
		end})
		stateHandlers[ack] = function(peer: any, rev: number)
			local r = records[peer]
			if rev == 0 then
				local now = os.clock()
				if now < r.resyncAt then return end
				r.resyncAt = now + 1
				r.force = true
				r.due = 0
				dirty[peer] = r
				stats.StateResyncs += 1
				return
			end
			r.base = r.flight
			r.flight = nil
			r.delay = 1
			r.due = 0
			stats.StateAcks += 1
			if r.base == r.latest and not r.force then dirty[peer] = nil end
		end
	else
		local function apply(rev: number, base: number?, ...: any)
			if rev == 0 or (version ~= 0 and (rev == version or (rev - version) % 4294967296 >= 2147483648)) then
				stats.StateStale += 1
				if rev == version and rev > 0 then ack:FireServer(rev) end
				return
			end
			if base ~= nil and (not current or base ~= version) then
				stats.StateGaps += 1
				ack:FireServer(0)
				return
			end
			local values = table.pack(...) :: any
			if base ~= nil then
				for i = 1, n do
					if values[i] == nil then values[i] = current[i] end
				end
			end
			current = table.freeze(values)
			version = rev
			ack:FireServer(rev)
			if listener then task.defer(notify, epoch, current, rev) end
		end
		stateHandlers[full] = function(rev: number, ...: any) apply(rev, nil, ...) end
		stateHandlers[delta] = function(base: number, rev: number, ...: any) apply(rev, base, ...) end
	end
	function api:Set(peer: Player, ...: any): number
		assert(IS_SERVER and not destroyed and playerAlive(peer), "Expected active server player")
		local r = records[peer]
		if r and select("#", ...) == n then
			local latest = r.latest
			local same = true
			for i = 1, n do
				if latest[i+1] ~= select(i, ...) then same = false; break end
			end
			if same then return latest[1] end
		end
		local rev = if r then r.latest[1] % 4294967295 + 1 else 1
		local row = Binary.PrepareLimited(full.schema, stateLimit, rev, ...)
		if not r then
			r = {due=0, delay=1, resyncAt=0}
			records[peer] = r
		end
		r.latest = row
		dirty[peer] = r
		return rev
	end
	function api:Get(peer: Player?): (any, number)
		assert(not destroyed, "State destroyed")
		if not IS_SERVER then
			assert(peer == nil, "Client reads local state only")
			return current, version
		end
		assert(playerAlive(peer), "Expected player")
		local r = records[peer]
		if not r then return nil, 0 end
		return table.freeze(table.pack(table.unpack(r.latest, 2, n+1))), r.latest[1]
	end
	function api:OnChanged(callback: any)
		assert(not IS_SERVER and not destroyed and (callback == nil or type(callback) == "function"), "Invalid client listener")
		epoch += 1
		listener = callback
	end
	function api:Resync(): boolean
		assert(not IS_SERVER and not destroyed, "Client only")
		return ack:FireServer(0)
	end
	table.insert(stateHooks, function(action: string, value: any)
		if action == "tick" then
			for peer, r in dirty do
				if not r.queued and value >= r.due and playerAlive(peer) then transmit(peer, r, value) end
			end
		elseif action == "remove" then
			records[value] = nil
			dirty[value] = nil
		else
			table.clear(records)
			table.clear(dirty)
			listener = nil
			current = nil
		end
	end)
	return table.freeze(api)
end

-- Server-controlled UI
function NetStream.SecureUI(name: string, options: any): any
	assert(type(name) == "string" and #name > 0 and type(options) == "table" and getmetatable(options) == nil, "Invalid UI")
	for k in options do assert(k == "Id" or k == "Schema" or k == "Actions" or k == "MaxPerSecond", "Unknown UI option") end
	local id = options.Id
	local count = options.Actions
	local rate = if options.MaxPerSecond == nil then 12 else options.MaxPerSecond
	assert(integer(id) and id >= 1 and id <= 65532 and integer(count) and count >= 1 and count <= 65535, "Invalid UI IDs")
	assert(integer(rate) and rate >= 1 and rate <= 240, "Invalid UI rate")
	NetStream.Start()
	local commandType = Binary.Types.Range(1,count)
	local required = Binary.HeaderBytes + 8 + math.ceil(commandType.width/8)
	assert(not names[name..":action"] and not routes[id+3] and required <= math.min(config.MaxPacketBytes, config.MaxQueuedBytes, config.MaxGlobalQueuedBytes), "Invalid UI action route or packet limit")
	local view = NetStream.State(name, {Id=id, Schema=options.Schema})
	local action = NetStream.Event(name..":action", {Id=id+3, Schema={Binary.Types.U32,Binary.Types.U32,commandType}, From="Client", MaxPerSecond=rate})
	action.internal = true
	action.compact = false
	local api: any = {Get=view.Get, OnChanged=view.OnChanged, Resync=view.Resync, Set=view.Set}
	local serial = 0
	local bound = false
	local seen: any = setmetatable({}, {__mode="k"})
	function api:Bind(handler: (Player, number, number) -> (), authorize: (Player, number, any) -> boolean)
		assert(IS_SERVER and not destroyed and not bound and type(handler) == "function" and type(authorize) == "function", "Expected server handler and authorization")
		bound = true
		NetStream.SetServerPolicy(action, {Authorize=function(peer: Player, rev: number, seq: number, command: number)
			local values, latest = view:Get(peer)
			if not values or rev ~= latest or seq <= (seen[peer] or 0) then return false end
			if authorize(peer, command, values) ~= true then return false end
			local _, after = view:Get(peer)
			return rev == after
		end})
		action:Connect(function(peer, rev, seq, command)
			seen[peer] = seq
			handler(peer, command, rev)
		end)
	end
	function api:Submit(rev: number, command: number): boolean
		assert(not IS_SERVER and not destroyed, "Client only")
		local _, latest = view:Get()
		if latest == 0 or rev ~= latest or serial >= 4294967295 then return false end
		if not action:FireServer(rev, serial+1, command) then return false end
		serial += 1
		return true
	end
	return table.freeze(api)
end

-- Public controls and diagnostics
function NetStream.FlushTarget(player: Player?): boolean
	assert(not IS_SERVER or playerAlive(player), "Server FlushTarget requires a player")
	return flushPeer(player)
end
function NetStream.Flush(): boolean
	if destroyed or not running then return false end
	drain(nil)
	return cursor == nil
end
-- On-demand diagnostics avoid per-event timestamp or metrics allocations.
function NetStream.GetQueueStats(player: Player?): any
	assert((IS_SERVER and playerAlive(player)) or (not IS_SERVER and player == nil), "Expected a server player or no client argument")
	local result: any = {}
	local b = buckets[peerKey(player)]
	if not b then return result end
	for _, q in {b.reliable, b.unreliable} do
		for i = q.first, q.last do
			local item = q.items[i]
			local route = item.route
			local entry = result[route.Id]
			if not entry then
				entry = {Name = route.Name, Priority = route.Priority, Unreliable = route.Unreliable, Messages = 0, Bytes = 0}
				result[route.Id] = entry
			end
			entry.Messages += if item.values then item.last-item.first+1 else 1
			entry.Bytes += item.bytes
		end
	end
	return result
end
function NetStream.GetStats(): any
	local result: any = table.clone(stats); result.DispatchBacklog = waiting; result.DispatchJobs = tail - head + 1; result.QueuedMessages = queuedMessages; result.QueuedBytes = queuedBytes; result.DispatchEstimatedBytes = dispatchBytes
	result.ActivePeers = active
	result.WindowPackets = packets
	result.WindowBytes = bytesUsed
	result.PeerByteLimit = math.min(share, config.MaxPeerBytesPerHeartbeat)
	result.EncodedBytesPerMessage = stats.SentBytes / math.max(1, stats.SentMessages)
	if config.Profile then result.HeapKiB = gcinfo() end
	return result
end
function NetStream.ClearCache()
	Binary.ClearCache()
	table.clear(cache)
	table.clear(cacheSlots)
	cacheCursor = 0
end
function NetStream.GetConfig(): any return table.clone(config) end
function NetStream.GetVersion(): string return VERSION end
function NetStream.IsStarted(): boolean return running and not destroyed end
function NetStream.CreateCodec(spec: any, id: number?): any
	local schema = Binary.Compile(spec)
	local routeId = id or 1
	assert(integer(routeId) and routeId >= 1 and routeId <= 65535, "Invalid codec id")
	local codec = {}
	function codec.Encode(...: any): buffer
		if schema.scalar then return Binary.EncodeScalar(schema, routeId, ...) end
		return Binary.Encode(schema, routeId, {Binary.Prepare(schema, ...)}, 1, 1, config.GroupedPacking)
	end
	function codec.Decode(data: buffer)
		if schema.scalar then return Binary.DecodeScalar(schema,routeId,data) end
		local rows = Binary.Decode(schema, routeId, data, config.GroupedPacking)
		assert(#rows == 1, "Expected single encoded tuple")
		return table.unpack(rows[1], 1, rows[1].n)
	end
	function codec.TryDecode(data: buffer): (boolean, any)
		local ok, rows = pcall(Binary.Decode, schema, routeId, data, config.GroupedPacking)
		if not ok then return false, tostring(rows) end
		if #rows ~= 1 then return false, "Expected single encoded tuple" end
		return true, rows[1]
	end
	local field = schema.fields[1]
	if schema.count == 1 and not field.optional and (field.kind=="uint" or field.kind=="vector" or field.kind=="bool") then
		function codec.EncodeBatch(values: {any}): buffer
			return Binary.EncodeCheckedValues(schema,routeId,values,#values)
		end
		function codec.DecodeBatch(data: buffer): {any}
			return Binary.DecodeValues(schema,routeId,data)
		end
		function codec.TryDecodeBatch(data: buffer): (boolean, any)
			return pcall(Binary.DecodeValues,schema,routeId,data)
		end
	end
	return table.freeze(codec)
end

-- Shutdown
function NetStream.Destroy()
	if destroyed then return end
	destroyed = true; running = false
	for _, hook in stateHooks do hook("destroy", nil) end
	table.clear(stateHooks)
	table.clear(stateHandlers)
	sweep("destroyed", nil)
	for _, connection in connections do connection:Disconnect() end
	for _, route in routes do route:DisconnectAll() end
	table.clear(connections); table.clear(routes); table.clear(names); table.clear(buckets); table.clear(spare); table.clear(cacheSlots); table.clear(windows); table.clear(cache); table.clear(ingress); table.clear(peerBacklog); table.clear(jobs)
	head = 1; tail = 0
	cursor = nil
	active, packets, bytesUsed = 0, 0, 0
	queuedMessages = 0; queuedBytes = 0; dispatchBytes = 0; waiting = 0
	if ownedFolder then ownedFolder:Destroy(); ownedFolder = nil end
	reliable = nil; unreliable = nil
end
return table.freeze(NetStream)