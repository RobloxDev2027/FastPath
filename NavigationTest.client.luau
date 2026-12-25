--!strict
--!native
--!optimize 2

local RS = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

assert(RunService:IsClient(), "NavigationTest requires a LocalScript")

local Network = require(RS:WaitForChild("Network"))
local Player = Players.LocalPlayer
local RTT = script.Parent:WaitForChild("RTT") :: TextLabel

local Path = workspace:WaitForChild("Path")
local Destination = Path:WaitForChild("Second") :: BasePart

local PATH_ID = 1
local MAX_ID = 4294967295
local MAX_SAMPLES = 100
local MAX_SEGMENTS = 255

local UPDATE_INTERVAL = 0.1
local REQUEST_INTERVAL = 0.25
local PING_INTERVAL = 1
local RETRY_INTERVAL = 1
local REQUEST_TIMEOUT = 30
local PING_TIMEOUT = 5

local MOVEMENT_THRESHOLD = 1
local DESTINATION_THRESHOLD = 0.5

local LINE_COLOR = Color3.fromRGB(0, 255, 220)
local LINE_WIDTH = 0.25
local LINE_OFFSET = Vector3.new(0, 0.5, 0)

local COLOR_GOOD = Color3.fromRGB(80, 255, 140)
local COLOR_MEDIUM = Color3.fromRGB(255, 210, 80)
local COLOR_BAD = Color3.fromRGB(255, 80, 80)
local COLOR_DEFAULT = Color3.fromRGB(225, 230, 240)

type Statistics = {
	Samples: {number},
	Index: number,
	Count: number,
	Sum: number,
	Latest: number,
	Average: number,
	Minimum: number,
	Maximum: number,
	Received: number,
	Timeouts: number
}

local function NewStatistics(): Statistics
	return {
		Samples = table.create(MAX_SAMPLES),
		Index = 1,
		Count = 0,
		Sum = 0,
		Latest = 0,
		Average = 0,
		Minimum = 0,
		Maximum = 0,
		Received = 0,
		Timeouts = 0
	}
end

local networkStats = NewStatistics()
local navigationStats = NewStatistics()

local folder = Instance.new("Folder")
folder.Name = "FastPathClientLines"
folder.Parent = workspace

local segments: {Part} = {}
local activeSegments = 0
local activePath: {Vector3}? = nil
local nextValidation = 0
local VALIDATION_INTERVAL = 0.5

local requestId = 0
local pingId = 0

local pendingRequest: number? = nil
local pendingPing: number? = nil

local requestStarted = 0
local pingStarted = 0

local nextRequest = 0
local nextPing = 0
local nextReady = 0
local connected = false

local lastPosition: Vector3? = nil
local lastDestination: Vector3? = nil

local renderTime = 0
local pathDistance = 0
local waypointCount = 0

local pathRequests = 0
local pingRequests = 0
local rejectedRequests = 0
local failedPaths = 0

local destroyed = false
local status = "Initializing"
local lastText = ""

local function NextId(id: number): number
	return id % MAX_ID + 1
end

local function Record(stats: Statistics, milliseconds: number)
	local index = stats.Index
	local samples = stats.Samples
	local previous = samples[index] or 0

	stats.Sum += milliseconds - previous
	samples[index] = milliseconds

	stats.Count = math.min(stats.Count + 1, MAX_SAMPLES)
	stats.Index = index % MAX_SAMPLES + 1
	stats.Latest = milliseconds
	stats.Received += 1
	stats.Average = stats.Sum / stats.Count

	local minimum = math.huge
	local maximum = 0

	for i = 1, stats.Count do
		local value = samples[i]

		minimum = math.min(minimum, value)
		maximum = math.max(maximum, value)
	end

	stats.Minimum = minimum
	stats.Maximum = maximum
end

local function SetupUI()
	RTT.AnchorPoint = Vector2.zero
	RTT.Position = UDim2.fromOffset(16, 16)
	RTT.Size = UDim2.fromOffset(320, 410)
	RTT.BackgroundColor3 = Color3.fromRGB(15, 18, 24)
	RTT.BackgroundTransparency = 0.15
	RTT.BorderSizePixel = 0

	RTT.TextColor3 = COLOR_DEFAULT
	RTT.TextWrapped = false
	RTT.TextScaled = false
	RTT.TextSize = 14
	RTT.Font = Enum.Font.Code
	RTT.TextXAlignment = Enum.TextXAlignment.Left
	RTT.TextYAlignment = Enum.TextYAlignment.Top
	RTT.RichText = false

	local corner = RTT:FindFirstChildOfClass("UICorner") or Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = RTT

	local padding = RTT:FindFirstChildOfClass("UIPadding") or Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 12)
	padding.PaddingBottom = UDim.new(0, 12)
	padding.PaddingLeft = UDim.new(0, 12)
	padding.PaddingRight = UDim.new(0, 12)
	padding.Parent = RTT

	local stroke = RTT:FindFirstChildOfClass("UIStroke") or Instance.new("UIStroke")
	stroke.Color = LINE_COLOR
	stroke.Thickness = 1
	stroke.Transparency = 0.65
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Parent = RTT
end

local function UpdateUI()
	if destroyed then return end

	local text = string.format(
		"FASTPATH NAVIGATION v0.2.6\nStatus: %s\n\nNETWORK RTT\nCurrent: %.2f ms\nAverage: %.2f ms\nMin / Max: %.2f / %.2f ms\n\nNAVIGATION RTT\nCurrent: %.2f ms\nAverage: %.2f ms\nMin / Max: %.2f / %.2f ms\n\nRENDERING\nCPU time: %.3f ms\nWaypoints: %d\nSegments: %d / %d\nDistance: %.2f studs\n\nNETWORK STATISTICS\nPath responses: %d/%d\nPing responses: %d/%d\nPath timeouts: %d\nPing timeouts: %d\nRejected: %d | Failed: %d",
		status,
		networkStats.Latest,
		networkStats.Average,
		networkStats.Minimum,
		networkStats.Maximum,
		navigationStats.Latest,
		navigationStats.Average,
		navigationStats.Minimum,
		navigationStats.Maximum,
		renderTime,
		waypointCount,
		activeSegments,
		#segments,
		pathDistance,
		navigationStats.Received,
		pathRequests,
		networkStats.Received,
		pingRequests,
		navigationStats.Timeouts,
		networkStats.Timeouts,
		rejectedRequests,
		failedPaths
	)

	if text ~= lastText then
		lastText = text
		RTT.Text = text
	end

	local color = COLOR_DEFAULT

	if networkStats.Received > 0 then
		if networkStats.Latest <= 60 then
			color = COLOR_GOOD
		elseif networkStats.Latest <= 120 then
			color = COLOR_MEDIUM
		else
			color = COLOR_BAD
		end
	end

	if RTT.TextColor3 ~= color then
		RTT.TextColor3 = color
	end
end

local function CreateSegment(): Part
	local part = Instance.new("Part")

	part.Name = "NavigationLine"
	part.Anchored = true
	part.CanCollide = false
	part.CanTouch = false
	part.CanQuery = false
	part.CastShadow = false
	part.Material = Enum.Material.Neon
	part.Color = LINE_COLOR
	part.Transparency = 0
	part.TopSurface = Enum.SurfaceType.Smooth
	part.BottomSurface = Enum.SurfaceType.Smooth

	return part
end

local function ClearPath()
	activePath = nil
	for i = 1, activeSegments do
		segments[i].Parent = nil
	end

	activeSegments = 0
	waypointCount = 0
	pathDistance = 0
	renderTime = 0
end

local function Finite(point: Vector3): boolean
	return math.abs(point.X) < math.huge and math.abs(point.Y) < math.huge and math.abs(point.Z) < math.huge
end

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.RespectCanCollide = true
rayParams.IgnoreWater = true

local function IsPathClear(points: {Vector3}): boolean
	local excluded: {Instance} = {folder, Destination}
	local first = Path:FindFirstChild("First")
	local baseplate = workspace:FindFirstChild("Baseplate")

	if first then excluded[#excluded + 1] = first end
	if baseplate then excluded[#excluded + 1] = baseplate end

	for _, player in Players:GetPlayers() do
		local character = player.Character
		if character then excluded[#excluded + 1] = character end
	end

	rayParams.FilterDescendantsInstances = excluded

	for i = 2, #points do
		local a = points[i - 1] + LINE_OFFSET
		local b = points[i] + LINE_OFFSET
		local delta = b - a

		if delta.Magnitude > 0.001 then
			if workspace:Raycast(a, delta, rayParams) then
				return false
			end
		end
	end

	return true
end

local function DrawPath(points: {Vector3}): boolean
	local pointCount = #points

	if pointCount == 0 or pointCount > MAX_SEGMENTS + 1 then
		return false
	end

	for i = 1, pointCount do
		local point = points[i]

		if typeof(point) ~= "Vector3" or not Finite(point) then
			return false
		end
	end

	if not IsPathClear(points) then return false end

	local started = os.clock()
	local count = 0
	local distance = 0

	for i = 2, pointCount do
		local a = points[i - 1] + LINE_OFFSET
		local b = points[i] + LINE_OFFSET
		local length = (b - a).Magnitude

		if length > 0.001 then
			count += 1
			distance += length

			local segment = segments[count]

			if not segment then
				segment = CreateSegment()
				segments[count] = segment
			end

			local size = Vector3.new(LINE_WIDTH, LINE_WIDTH, length)
			local transform = CFrame.lookAt((a + b) * 0.5, b)

			if segment.Size ~= size then
				segment.Size = size
			end

			if segment.CFrame ~= transform then
				segment.CFrame = transform
			end

			segment.Transparency = 0
			if segment.Parent ~= folder then
				segment.Parent = folder
			end
		end
	end

	for i = count + 1, activeSegments do
		segments[i].Parent = nil
	end

	activeSegments = count
	waypointCount = pointCount
	pathDistance = distance
	renderTime = (os.clock() - started) * 1000
	activePath = points
	nextValidation = os.clock() + VALIDATION_INTERVAL

	return true
end

local function TrackEndpoint()
	local points = activePath
	if not points or #points < 2 or activeSegments == 0 then return end
	local character = Player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not root or not root:IsA("BasePart") then return end
	local a = Vector3.new(root.Position.X, points[1].Y, root.Position.Z) + LINE_OFFSET
	local b = points[2] + LINE_OFFSET
	local segment = segments[1]
	local delta = b - a
	local length = delta.Magnitude
	if length <= 0.001 then
		segment.Transparency = 1
		return
	end
	local transform = CFrame.lookAt((a + b) * 0.5, b)
	local size = Vector3.new(LINE_WIDTH, LINE_WIDTH, length)
	if segment.CFrame == transform and segment.Size == size and segment.Transparency == 0 then return end
	if workspace:Raycast(a, delta, rayParams) then
		segment.Transparency = 1
		lastPosition = nil
		return
	end
	segment.Size = size
	segment.CFrame = transform
	segment.Transparency = 0
end

local function RequestPath(position: Vector3, destination: Vector3)
	local now = os.clock()

	if destroyed or pendingRequest or now < nextRequest then
		return
	end

	requestId = NextId(requestId)
	pendingRequest = requestId
	requestStarted = now

	nextRequest = now + REQUEST_INTERVAL

	pathRequests += 1
	status = "Calculating path"

	local success, accepted = pcall(Network.Request, requestId)
	print("[FastPath] Path request:", requestId, "accepted:", success and accepted)

	if not success or not accepted then
		pendingRequest = nil
		lastPosition = nil
		lastDestination = nil

		nextRequest = now + RETRY_INTERVAL

		rejectedRequests += 1
		status = "Request rejected"

		if not success then
			warn("[FastPath] Request:", accepted)
		end

		return
	end

	lastPosition = position
	lastDestination = destination
end

local function SendPing()
	if destroyed or pendingPing then
		return
	end

	pingId = NextId(pingId)
	pendingPing = pingId
	pingStarted = os.clock()

	pingRequests += 1

	local success, accepted = pcall(Network.Ping, pingId)
	print("[FastPath] Ping:", pingId, "accepted:", success and accepted)

	if not success or not accepted then
		pendingPing = nil
		rejectedRequests += 1

		if not success then
			warn("[FastPath] Ping:", accepted)
		end
	end
end

local pathConnection = Network.Listen(function(id: number, revision: number, points: {Vector3}?)
	if destroyed or id ~= PATH_ID then
		return
	end

	if revision ~= pendingRequest then
		return
	end

	local milliseconds = (os.clock() - requestStarted) * 1000

	pendingRequest = nil

	Record(navigationStats, milliseconds)

	if points and DrawPath(points) then
		status = if #points == 1 then "Destination cell reached" else "Path active"
	else
		ClearPath()

		failedPaths += 1

		lastPosition = nil
		lastDestination = nil
		nextRequest = os.clock() + RETRY_INTERVAL

		status = if points then "Invalid or blocked path - retrying" else "No path - retrying"
	end

	UpdateUI()
end)

local pongConnection = Network.OnPong(function(id: number)
	if destroyed or id ~= pendingPing then
		return
	end

	local milliseconds = (os.clock() - pingStarted) * 1000

	pendingPing = nil
	connected = true
	print("[FastPath] Pong received:", id, milliseconds, "ms")
	if not pendingRequest and not activePath then status = "Server connected" end

	Record(networkStats, milliseconds)
	UpdateUI()
end)

local function ResetNavigation(newStatus: string)
	pendingRequest = nil
	lastPosition = nil
	lastDestination = nil

	nextRequest = 0

	ClearPath()

	status = newStatus

	UpdateUI()
end

local characterConnection = Player.CharacterAdded:Connect(function()
	ResetNavigation("Character respawned")
end)

local removingConnection = Player.CharacterRemoving:Connect(function()
	ResetNavigation("Waiting for character")
end)

local function Update()
	local now = os.clock()

	local points = activePath
	if points and now >= nextValidation then
		nextValidation = now + VALIDATION_INTERVAL

		if not IsPathClear(points) then
			ClearPath()
			lastPosition = nil
			lastDestination = nil
			nextRequest = now
			status = "Path blocked - recalculating"
		end
	end

	if pendingRequest and now - requestStarted >= REQUEST_TIMEOUT then
		pendingRequest = nil
		lastPosition = nil
		lastDestination = nil

		nextRequest = now + RETRY_INTERVAL

		ClearPath()
		navigationStats.Timeouts += 1
		status = "Navigation timeout"
	end

	if pendingPing and now - pingStarted >= PING_TIMEOUT then
		pendingPing = nil
		networkStats.Timeouts += 1
		connected = false
		ClearPath()
		lastPosition = nil
		lastDestination = nil
		status = "No server pong - retrying"
	end

	if not connected and now >= nextReady then
		nextReady = now + 2
		local ok, accepted = pcall(Network.Ready)
		print("[FastPath] Ready accepted:", ok and accepted)
	end

	if now >= nextPing then
		nextPing = now + PING_INTERVAL

		SendPing()
	end

	if not connected then
		status = "Waiting for server pong"
		return
	end

	local character = Player.Character

	if not character then
		status = "Waiting for character"
		return
	end

	local root = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")

	if not root or not root:IsA("BasePart") or not humanoid or humanoid.Health <= 0 then
		status = "Waiting for character"
		return
	end

	if pendingRequest or now < nextRequest then
		return
	end

	local position = root.Position
	local destination = Destination.Position

	local previousPosition = lastPosition
	local previousDestination = lastDestination

	local moved = previousPosition == nil
	local destinationMoved = previousDestination == nil

	if previousPosition then
		local dx = position.X - previousPosition.X
		local dz = position.Z - previousPosition.Z

		moved = dx * dx + dz * dz >= MOVEMENT_THRESHOLD * MOVEMENT_THRESHOLD
	end

	if previousDestination then
		local delta = destination - previousDestination

		destinationMoved = delta:Dot(delta) >= DESTINATION_THRESHOLD * DESTINATION_THRESHOLD
	end

	if moved or destinationMoved then
		RequestPath(position, destination)
	end
end

local renderConnection = RunService.PreRender:Connect(TrackEndpoint)

SetupUI()

status = "Connecting to server"
local parent = script.Parent
if parent:IsA("ScreenGui") then parent.ResetOnSpawn = false end

nextReady = os.clock() + 2
nextPing = os.clock() + 2

UpdateUI()

task.spawn(function()
	while not destroyed do
		Update()
		UpdateUI()

		task.wait(UPDATE_INTERVAL)
	end
end)

script.Destroying:Connect(function()
	destroyed = true

	renderConnection:Disconnect()
	pathConnection:Disconnect()
	pongConnection:Disconnect()
	characterConnection:Disconnect()
	removingConnection:Disconnect()

	for _, segment in segments do
		segment:Destroy()
	end

	table.clear(segments)
	table.clear(networkStats.Samples)
	table.clear(navigationStats.Samples)

	folder:Destroy()
end)

print("[FastPath] NavigationTest v0.2.6 initialized")