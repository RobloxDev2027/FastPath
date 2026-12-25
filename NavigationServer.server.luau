--!strict
--!native
--!optimize 2

local RS = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

assert(RunService:IsServer(), "NavigationServer only works on server")

local FastPath = require(RS:WaitForChild("FastPath"))
local Network = require(RS:WaitForChild("Network"))

local Path = workspace:WaitForChild("Path")
local Destination = Path:WaitForChild("Second") :: BasePart

local PATH_ID = 1
local CELL_SIZE = 2
local PADDING = 100
local AGENT_RADIUS = 1
local AGENT_HEIGHT = 5

local MAX_CELLS = 131072
local MAX_EXPANSIONS = 131072
local MAX_POINTS = Network.GetLimits().MaxPoints

local BUILD_BUDGET = 0.003
local SEARCH_BUDGET = 2
local REQUEST_INTERVAL = 0.2
local MAX_QUEUE_SIZE = 128
local QUEUE_MASK = MAX_QUEUE_SIZE - 1

local DEBUG = false
local GRID_MAX_AGE = 30
local cachedAt = 0

type Request = {
	Player: Player,
	Id: number,
	Started: number
}

local queue: {[number]: Request} = {}
local pending: {[Player]: Request} = {}
local lastRequest: {[Player]: number} = {}

local queueHead = 1
local queueTail = 0
local processing = false
local destroyed = false

local cachedGrid: any = nil
local cachedOrigin: Vector3? = nil
local cachedWidth = 0
local cachedHeight = 0

local geometryRevision = 0
local cachedRevision = -1

local stats = {
	Requests = 0,
	Responses = 0,
	Failed = 0,
	Pings = 0,
	GridBuilds = 0,
	CacheHits = 0,
	Expanded = 0,
	Blocked = 0,
	Cells = 0,
	BuildTime = 0,
	SearchTime = 0,
	NetworkTime = 0
}

local probe = Instance.new("Part")
probe.Name = "FastPathCollisionProbe"
probe.Anchored = true
probe.CanCollide = false
probe.CanTouch = false
probe.CanQuery = false
probe.CastShadow = false
probe.Transparency = 1
probe.Parent = workspace

local function Finite(position: Vector3): boolean
	return math.abs(position.X) < math.huge and math.abs(position.Y) < math.huge and math.abs(position.Z) < math.huge
end

local function IsConnected(player: Player): boolean
	return not destroyed and player.Parent == Players
end

local function Contains(position: Vector3): boolean
	local origin = cachedOrigin

	if not origin then
		return false
	end

	local x = position.X - origin.X
	local z = position.Z - origin.Z

	return x >= 0 and z >= 0 and x < cachedWidth * CELL_SIZE and z < cachedHeight * CELL_SIZE
end

local function InvalidateGrid()
	geometryRevision += 1
end

local function CreateOverlapParams(): OverlapParams
	local excluded: {Instance} = {
		Destination,
		probe
	}

	local first = Path:FindFirstChild("First")
	local baseplate = workspace:FindFirstChild("Baseplate")

	if first then
		excluded[#excluded + 1] = first
	end

	if baseplate then
		excluded[#excluded + 1] = baseplate
	end

	for _, player in Players:GetPlayers() do
		local character = player.Character

		if character then
			excluded[#excluded + 1] = character
		end
	end

	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = excluded
	params.RespectCanCollide = true
	params.MaxParts = 1

	return params
end

local function BuildGrid(a: Vector3, b: Vector3): (any, string?)
	local started = os.clock()
	local revision = geometryRevision
	local groundY = b.Y - Destination.Size.Y * 0.5

	local minX = math.floor((math.min(a.X, b.X) - PADDING) / CELL_SIZE) * CELL_SIZE
	local minZ = math.floor((math.min(a.Z, b.Z) - PADDING) / CELL_SIZE) * CELL_SIZE

	local maxX = math.max(a.X, b.X) + PADDING
	local maxZ = math.max(a.Z, b.Z) + PADDING

	local width = math.ceil((maxX - minX) / CELL_SIZE)
	local height = math.ceil((maxZ - minZ) / CELL_SIZE)
	local cells = width * height

	if cells <= 0 or cells > MAX_CELLS then
		return nil, "grid_capacity"
	end

	local origin = Vector3.new(minX, groundY, minZ)
	local grid = FastPath.new(width, height, CELL_SIZE, origin)
	local params = CreateOverlapParams()

	local clearance = 0.25
	local scanHeight = AGENT_HEIGHT - clearance
	local scanWidth = CELL_SIZE + AGENT_RADIUS * 2
	local querySize = Vector3.new(scanWidth, scanHeight, scanWidth)
	local centerY = groundY + clearance + scanHeight * 0.5

	probe.Size = querySize

	local blocked = 0
	local scanned = 0
	local deadline = os.clock() + BUILD_BUDGET

	for z = 0, height - 1 do
		local worldZ = minZ + (z + 0.5) * CELL_SIZE

		for x = 0, width - 1 do
			local worldX = minX + (x + 0.5) * CELL_SIZE
			local center = Vector3.new(worldX, centerY, worldZ)

			local candidates = workspace:GetPartBoundsInBox(CFrame.new(center), querySize, params)

			if #candidates > 0 then
				probe.Position = center

				if #workspace:GetPartsInPart(probe, params) > 0 then
					grid:SetCell(x, z, true)
					blocked += 1
				end
			end

			scanned += 1

			if scanned % 32 == 0 then
				if destroyed then
					return nil, "destroyed"
				end

				if revision ~= geometryRevision then
					return nil, "geometry_changed"
				end

				if os.clock() >= deadline then
					RunService.Heartbeat:Wait()

					if destroyed then
						return nil, "destroyed"
					end

					deadline = os.clock() + BUILD_BUDGET
				end
			end
		end
	end

	if destroyed or revision ~= geometryRevision then
		return nil, "geometry_changed"
	end

	cachedGrid = grid
	cachedOrigin = origin
	cachedWidth = width
	cachedHeight = height
	cachedRevision = revision
	cachedAt = os.clock()

	stats.GridBuilds += 1
	stats.Cells = cells
	stats.Blocked = blocked
	stats.BuildTime = (os.clock() - started) * 1000

	if DEBUG then
		print("========== FASTPATH GRID ==========")
		print("Grid:", width, "x", height)
		print("Cells:", cells)
		print("Blocked:", blocked)
		print(string.format("Build: %.3f ms", stats.BuildTime))
		print(string.format("Grid buffers: %.2f KiB", (cells * 21 + math.ceil(cells / 8)) / 1024))
		print("===================================")
	end

	return grid, nil
end

local function GetGrid(a: Vector3, b: Vector3): (any, string?)
	if cachedGrid and cachedRevision == geometryRevision and os.clock() - cachedAt < GRID_MAX_AGE and Contains(a) and Contains(b) then
		stats.CacheHits += 1
		return cachedGrid, nil
	end

	return BuildGrid(a, b)
end

local function ValidatePath(points: {Vector3}): boolean
	local overlap = CreateOverlapParams()
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = overlap.FilterDescendantsInstances
	params.RespectCanCollide = true
	local height = AGENT_HEIGHT - 0.25
	local size = Vector3.new(AGENT_RADIUS * 2 + 0.25, height, AGENT_RADIUS * 2 + 0.25)
	local offset = Vector3.new(0, 0.25 + height * 0.5, 0)
	probe.Size = size

	for i, point in points do
		if not Finite(point) then return false end
		local center = point + offset
		probe.Position = center
		if #workspace:GetPartsInPart(probe, overlap) > 0 then return false end
		if i < #points then
			local delta = points[i + 1] - point
			if delta.Magnitude > 0.001 and workspace:Blockcast(CFrame.new(center), size, delta, params) then return false end
		end
	end

	return true
end

local function SendFailure(player: Player, id: number, reason: string)
	stats.Failed += 1

	if not IsConnected(player) then
		return
	end

	local accepted = Network.Remove(player, PATH_ID, id)

	if accepted then
		stats.Responses += 1
	else
		warn("[FastPath] Failure response rejected:", player.Name, id)
	end

	if DEBUG then
		warn("[FastPath]", player.Name, reason)
	end
end

local function ProcessRequest(request: Request)
	local player = request.Player
	local id = request.Id

	if not IsConnected(player) then
		return
	end

	local character = player.Character

	if not character then
		SendFailure(player, id, "missing_character")
		return
	end

	local root = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")

	if not root or not root:IsA("BasePart") or not humanoid or humanoid.Health <= 0 then
		SendFailure(player, id, "invalid_character")
		return
	end

	local startPosition = root.Position
	local endPosition = Destination.Position

	if not Finite(startPosition) or not Finite(endPosition) then
		SendFailure(player, id, "invalid_position")
		return
	end

	local floorY = endPosition.Y - Destination.Size.Y * 0.5
	local direct = {Vector3.new(startPosition.X, floorY, startPosition.Z), Vector3.new(endPosition.X, floorY, endPosition.Z)}
	if ValidatePath(direct) then
		if Network.Send(player, PATH_ID, id, direct) then
			stats.Responses += 1
		else
			SendFailure(player, id, "snapshot_rejected")
		end
		return
	end
	local started = os.clock()
	local grid, gridReason = GetGrid(startPosition, endPosition)
	local origin = cachedOrigin

	if not grid or not origin then
		SendFailure(player, id, gridReason or "grid_failed")
		return
	end

	if not IsConnected(player) or player.Character ~= character then
		SendFailure(player, id, "character_changed")
		return
	end

	startPosition = root.Position
	endPosition = Destination.Position

	if not Contains(startPosition) or not Contains(endPosition) then
		SendFailure(player, id, "outside_grid")
		return
	end

	local groundY = origin.Y
	local a = Vector3.new(startPosition.X, groundY, startPosition.Z)
	local b = Vector3.new(endPosition.X, groundY, endPosition.Z)

	local revision = geometryRevision
	local searchStarted = os.clock()

	local result, reason = grid:FindPathAsync(a, b, SEARCH_BUDGET, MAX_EXPANSIONS, function()
		return destroyed or player.Parent ~= Players or player.Character ~= character or geometryRevision ~= revision or (Destination.Position - endPosition).Magnitude > 0.5
	end)

	stats.SearchTime = (os.clock() - searchStarted) * 1000

	if not IsConnected(player) then
		return
	end

	if player.Character ~= character or geometryRevision ~= revision or (Destination.Position - endPosition).Magnitude > 0.5 then
		SendFailure(player, id, "navigation_changed")
		return
	end

	if not result then
		SendFailure(player, id, reason or "search_failed")
		return
	end

	local points: {Vector3} = result.Waypoints
	if #points > 0 then
		-- Preserve cell-center turns; connect exact endpoints inside their free cells.
		if (points[1] - a).Magnitude > 0.001 then table.insert(points, 1, a) end
		if (points[#points] - b).Magnitude > 0.001 then points[#points + 1] = b end
	end
	if #points > 2 then
		local smooth: {Vector3} = {points[1]}
		local i = 1
		while i < #points do
			local chosen = i + 1
			for j = math.min(#points, i + 8), i + 2, -1 do
				if ValidatePath({points[i], points[j]}) then
					chosen = j
					break
				end
			end
			smooth[#smooth + 1] = points[chosen]
			i = chosen
		end
		points = smooth
	end
	local count = #points

	if count == 0 or count > MAX_POINTS then
		SendFailure(player, id, "waypoint_capacity")
		return
	end

	if not ValidatePath(points) then
		InvalidateGrid()
		SendFailure(player, id, "blocked_route_rebuild_required")
		return
	end

	local networkStarted = os.clock()
	if DEBUG then print("[SERVER] Sending snapshot:", player.Name, id, #points) end
	local accepted = Network.Send(player, PATH_ID, id, points)
	if DEBUG then print("[SERVER] Snapshot accepted:", accepted) end

	stats.NetworkTime = (os.clock() - networkStarted) * 1000

	if not accepted then
		SendFailure(player, id, "snapshot_rejected")
		return
	end

	stats.Responses += 1
	stats.Expanded += result.Expanded

	if DEBUG then
		local distance = 0

		for i = 2, count do
			distance += (points[i] - points[i - 1]).Magnitude
		end

		print(string.format(
			"[FastPath] %s | ID: %d | Search: %.3f ms | Encode/Send: %.3f ms | Processing: %.3f ms | Total: %.3f ms | Nodes: %d | Points: %d | Distance: %.2f",
			player.Name,
			id,
			stats.SearchTime,
			stats.NetworkTime,
			(os.clock() - started) * 1000,
			(os.clock() - request.Started) * 1000,
			result.Expanded,
			count,
			distance
			))
	end
end

local function ProcessQueue()
	if processing or destroyed then
		return
	end

	processing = true

	task.defer(function()
		while queueHead <= queueTail and not destroyed do
			local slot = bit32.band(queueHead - 1, QUEUE_MASK) + 1
			local request = queue[slot]
			queue[slot] = nil
			queueHead += 1

			local player = request.Player

			if pending[player] == request then
				pending[player] = nil

				if IsConnected(player) then
					local success, err = pcall(ProcessRequest, request)

					if not success then
						warn("[FastPath] Processing error:", err)
						SendFailure(player, request.Id, "internal_error")
					end
				end
			end

			if queueHead <= queueTail then
				RunService.Heartbeat:Wait()
			end
		end

		table.clear(queue)

		queueHead = 1
		queueTail = 0
		processing = false
	end)
end

local requestConnection = Network.OnRequest(function(player: Player, id: number)
	if DEBUG then print("[SERVER] Path request received:", player.Name, id) end
	if not IsConnected(player) then
		return
	end

	stats.Requests += 1

	local now = os.clock()

	if now - (lastRequest[player] or -math.huge) < REQUEST_INTERVAL then
		SendFailure(player, id, "rate_limited")
		return
	end

	lastRequest[player] = now

	local previous = pending[player]

	if previous then
		SendFailure(player, previous.Id, "superseded")

		previous.Id = id
		previous.Started = now

		return
	end

	if queueTail - queueHead + 1 >= MAX_QUEUE_SIZE then
		SendFailure(player, id, "queue_full")
		return
	end

	local request: Request = {
		Player = player,
		Id = id,
		Started = now
	}

	queueTail += 1
	queue[bit32.band(queueTail - 1, QUEUE_MASK) + 1] = request
	pending[player] = request

	ProcessQueue()
end)

local pingConnection = Network.OnPing(function(player: Player, id: number)
	if DEBUG then print("[SERVER] Ping received:", player.Name, id) end

	if not IsConnected(player) then return end
	stats.Pings += 1
	local accepted = Network.Pong(player, id)

	if DEBUG or not accepted then print("[SERVER] Pong sent:", accepted) end
end)

local readyConnection = Network.OnReady(function(player: Player)
	print("[SERVER] Client ready:", player.Name)
end)

local removingConnection = Players.PlayerRemoving:Connect(function(player: Player)
	pending[player] = nil
	lastRequest[player] = nil
end)

local destinationConnection = Destination:GetPropertyChangedSignal("Position"):Connect(function()
	local origin = cachedOrigin

	if origin and math.abs(Destination.Position.Y - Destination.Size.Y * 0.5 - origin.Y) > 0.125 then
		InvalidateGrid()
	end
end)

local sizeConnection = Destination:GetPropertyChangedSignal("Size"):Connect(InvalidateGrid)

local obstacles = workspace
local obstacleConnections: {RBXScriptConnection} = {}
local trackedObstacles: {[BasePart]: {RBXScriptConnection}} = {}

local function UntrackObstacle(part: BasePart)
	local connections = trackedObstacles[part]

	if not connections then
		return
	end

	for _, connection in connections do
		connection:Disconnect()
	end

	trackedObstacles[part] = nil
end

local function TrackObstacle(instance: Instance)
	if not instance:IsA("BasePart") or trackedObstacles[instance] or instance == probe or instance == Destination or instance == Path:FindFirstChild("First") or instance == workspace:FindFirstChild("Baseplate") or not instance.Anchored then
		return
	end

	trackedObstacles[instance] = {
		instance:GetPropertyChangedSignal("CFrame"):Connect(InvalidateGrid),
		instance:GetPropertyChangedSignal("Size"):Connect(InvalidateGrid),
		instance:GetPropertyChangedSignal("CanCollide"):Connect(InvalidateGrid),
		instance:GetPropertyChangedSignal("CanQuery"):Connect(InvalidateGrid)
	}
end

if obstacles then
	for _, instance in obstacles:GetDescendants() do
		TrackObstacle(instance)
	end

	obstacleConnections[#obstacleConnections + 1] = obstacles.DescendantAdded:Connect(function(instance)
		TrackObstacle(instance)
		if instance:IsA("BasePart") and trackedObstacles[instance] then InvalidateGrid() end
	end)

	obstacleConnections[#obstacleConnections + 1] = obstacles.DescendantRemoving:Connect(function(instance)
		if instance:IsA("BasePart") and trackedObstacles[instance] then
			UntrackObstacle(instance)
			InvalidateGrid()
		end
	end)
end

script.Destroying:Connect(function()
	destroyed = true

	requestConnection:Disconnect()
	pingConnection:Disconnect()
	readyConnection:Disconnect()
	removingConnection:Disconnect()
	destinationConnection:Disconnect()
	sizeConnection:Disconnect()

	for _, connection in obstacleConnections do
		connection:Disconnect()
	end

	for _, connections in trackedObstacles do
		for _, connection in connections do
			connection:Disconnect()
		end
	end

	table.clear(obstacleConnections)
	table.clear(trackedObstacles)
	table.clear(pending)
	table.clear(lastRequest)

	cachedGrid = nil
	cachedOrigin = nil

	probe:Destroy()
end)

print("[FastPath] NavigationServer v0.2.6 initialized")
print("[FastPath] Request route active")
print("[FastPath] Ping/Pong routes active")
print("[FastPath] Snapshot route active")
print("[FastPath] Waiting for clients")