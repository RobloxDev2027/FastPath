--!strict
--!native
--!optimize 2

local RS = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local F = require(RS.FastBuffer)
local N = require(RS.NetStream)
local T = N.Types

local Network = {}

local IS_SERVER = RunService:IsServer()
local IS_CLIENT = RunService:IsClient()

local MAX_ID = 4294967295
local MAX_POINTS = 256
local MAX_PACKET_SIZE = 1538

local QUANTIZATION = 0.125
local MIN_COORDINATE = -4096
local MAX_COORDINATE = 4095.875

local EMPTY = buffer.create(0)
local ZERO = Vector3.zero

local codec = F.codec(F.Types.Vector3Array(QUANTIZATION, 16, MAX_POINTS))

local SnapshotRoute = N.Event("FastPathSnapshot", {
	Id = 61000,
	From = "Server",
	Schema = {T.U32, T.U32, T.Bool, T.Vector3, T.Buffer},
	Priority = "High"
})

local ReadyRoute = N.Event("FastPathReady", {
	Id = 61001,
	From = "Client",
	Schema = {T.Bool},
	Priority = "High",
	Immediate = true,
	MaxPerSecond = 1,
	Burst = 2
})

local RequestRoute = N.Event("FastPathRequest", {
	Id = 61002,
	From = "Client",
	Schema = {T.U32},
	Priority = "High",
	Immediate = true,
	MaxPerSecond = 5,
	Burst = 2
})

local PingRoute = N.Event("FastPathPing", {
	Id = 61003,
	From = "Client",
	Schema = {T.U32},
	Priority = "Urgent",
	Immediate = true,
	MaxPerSecond = 10,
	Burst = 3
})

local PongRoute = N.Event("FastPathPong", {
	Id = 61004,
	From = "Server",
	Schema = {T.U32},
	Priority = "Urgent",
	Immediate = true
})

local function finite(v: Vector3): boolean
	return math.isfinite(v.X) and math.isfinite(v.Y) and math.isfinite(v.Z)
end

local function validId(n: number): boolean
	return type(n) == "number" and n >= 0 and n <= MAX_ID and n == math.floor(n)
end

local function validCoordinate(n: number): boolean
	return n >= MIN_COORDINATE and n <= MAX_COORDINATE
end

local function validRelative(v: Vector3): boolean
	return validCoordinate(v.X) and validCoordinate(v.Y) and validCoordinate(v.Z)
end

if IS_SERVER then
	N.SetServerPolicy(ReadyRoute, {
		Validate = function(_player: Player, ready: boolean): boolean
			return ready == true
		end
	})

	N.SetServerPolicy(RequestRoute, {
		Validate = function(_player: Player, requestId: number): boolean
			return validId(requestId)
		end
	})

	N.SetServerPolicy(PingRoute, {
		Validate = function(_player: Player, requestId: number): boolean
			return validId(requestId)
		end
	})

	print("[FastPath Network] Server policies registered")
end

local function Encode(points: {Vector3}): (Vector3?, buffer?)
	local count = #points

	if count == 0 or count > MAX_POINTS then
		return nil, nil
	end

	local origin = points[1]

	if typeof(origin) ~= "Vector3" or not finite(origin) then
		return nil, nil
	end

	local relative: {Vector3} = table.create(count)

	relative[1] = ZERO

	for i = 2, count do
		local point = points[i]

		if typeof(point) ~= "Vector3" or not finite(point) then
			return nil, nil
		end

		local delta = point - origin

		if not validRelative(delta) then
			return nil, nil
		end

		relative[i] = delta
	end

	local ok, packet = pcall(codec.encode, codec, relative)

	if not ok or typeof(packet) ~= "buffer" then
		return nil, nil
	end

	local length = buffer.len(packet)

	if length == 0 or length > MAX_PACKET_SIZE then
		return nil, nil
	end

	return origin, packet
end

local function Decode(origin: Vector3, packet: buffer): {Vector3}?
	if typeof(origin) ~= "Vector3" or not finite(origin) then
		return nil
	end

	if typeof(packet) ~= "buffer" then
		return nil
	end

	local length = buffer.len(packet)

	if length == 0 or length > MAX_PACKET_SIZE then
		return nil
	end

	local ok, points = pcall(codec.decode, codec, packet)

	if not ok or typeof(points) ~= "table" then
		return nil
	end

	local count = #points

	if count == 0 or count > MAX_POINTS then
		return nil
	end

	for i = 1, count do
		local point = points[i]

		if typeof(point) ~= "Vector3" or not validRelative(point) then
			return nil
		end

		local world = point + origin

		if not finite(world) then
			return nil
		end

		points[i] = world
	end

	return points
end

function Network.Send(player: Player, id: number, revision: number, points: {Vector3}): boolean
	if not IS_SERVER then return false end
	if not validId(id) or not validId(revision) then return false end

	local origin, packet = Encode(points)

	if not origin or not packet then
		warn("[FastPath Network] Snapshot encoding failed:", id, revision)
		return false
	end

	return SnapshotRoute:FireClient(player, id, revision, false, origin, packet)
end

function Network.SendAll(id: number, revision: number, points: {Vector3}): number
	if not IS_SERVER then return 0 end
	if not validId(id) or not validId(revision) then return 0 end

	local origin, packet = Encode(points)

	if not origin or not packet then
		return 0
	end

	return SnapshotRoute:FireAll(id, revision, false, origin, packet)
end

function Network.Remove(player: Player, id: number, revision: number): boolean
	if not IS_SERVER then return false end
	if not validId(id) or not validId(revision) then return false end

	return SnapshotRoute:FireClient(player, id, revision, true, ZERO, EMPTY)
end

function Network.RemoveAll(id: number, revision: number): number
	if not IS_SERVER then return 0 end
	if not validId(id) or not validId(revision) then return 0 end

	return SnapshotRoute:FireAll(id, revision, true, ZERO, EMPTY)
end

function Network.Listen(callback: (number, number, {Vector3}?) -> ())
	assert(IS_CLIENT, "Network.Listen only works on client")

	return SnapshotRoute:Connect(function(id: number, revision: number, removed: boolean, origin: Vector3, packet: buffer)
		if not validId(id) or not validId(revision) then
			return
		end

		if removed then
			callback(id, revision, nil)
			return
		end

		local points = Decode(origin, packet)

		if not points then
			warn("[FastPath Network] Snapshot decoding failed:", id, revision)
			callback(id, revision, nil)
			return
		end

		callback(id, revision, points)
	end)
end

function Network.Ready(): boolean
	if not IS_CLIENT then return false end

	return ReadyRoute:FireServer(true)
end

function Network.OnReady(callback: (Player) -> ())
	assert(IS_SERVER, "Network.OnReady only works on server")

	return ReadyRoute:Connect(function(player: Player, ready: boolean)
		if ready then
			callback(player)
		end
	end)
end

function Network.Request(requestId: number): boolean
	if not IS_CLIENT then return false end
	if not validId(requestId) then return false end

	return RequestRoute:FireServer(requestId)
end

function Network.OnRequest(callback: (Player, number) -> ())
	assert(IS_SERVER, "Network.OnRequest only works on server")

	return RequestRoute:Connect(function(player: Player, requestId: number)
		if not validId(requestId) then return end

		callback(player, requestId)
	end)
end

function Network.Ping(requestId: number): boolean
	if not IS_CLIENT then return false end
	if not validId(requestId) then return false end

	return PingRoute:FireServer(requestId)
end

function Network.Pong(player: Player, requestId: number): boolean
	if not IS_SERVER then return false end
	if not validId(requestId) then return false end

	return PongRoute:FireClient(player, requestId)
end

function Network.OnPing(callback: (Player, number) -> ())
	assert(IS_SERVER, "Network.OnPing only works on server")

	return PingRoute:Connect(function(player: Player, requestId: number)
		if not validId(requestId) then return end

		callback(player, requestId)
	end)
end

function Network.OnPong(callback: (number) -> ())
	assert(IS_CLIENT, "Network.OnPong only works on client")

	return PongRoute:Connect(function(requestId: number)
		if not validId(requestId) then return end

		callback(requestId)
	end)
end

function Network.GetLimits()
	return {
		MaxPoints = MAX_POINTS,
		MaxPacketSize = MAX_PACKET_SIZE,
		Quantization = QUANTIZATION,
		MinCoordinate = MIN_COORDINATE,
		MaxCoordinate = MAX_COORDINATE,
		MaxId = MAX_ID
	}
end

print("[FastPath Network] v0.2.4 initialized:", if IS_SERVER then "Server" else "Client")

return table.freeze(Network)
