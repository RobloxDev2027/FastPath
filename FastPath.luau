--!strict
--!native
--!optimize 2
local RunService = game:GetService("RunService")
local FastPath = {}
FastPath.__index = FastPath
FastPath.Version = "0.2.6"
local INF = 4294967295
local function finiteVector(v: Vector3): boolean
    return math.abs(v.X) < math.huge and math.abs(v.Y) < math.huge and math.abs(v.Z) < math.huge
end
local function integer(n: number): boolean
    return n == math.floor(n) and n >= 0 and n < INF
end
function FastPath.new(width: number, height: number, cellSize: number, origin: Vector3)
    assert(integer(width) and integer(height) and width > 0 and height > 0 and width * height <= 1048576)
    assert(cellSize > 0 and cellSize < math.huge and finiteVector(origin))
    assert(finiteVector(origin + Vector3.new(width * cellSize, 0, height * cellSize)))
    local n = width * height
    return setmetatable({Width = width, Height = height, CellSize = cellSize, Origin = origin, Blocked = buffer.create(math.ceil(n / 8)), Costs = buffer.create(n), Revision = 0, Busy = false, G = buffer.create(n * 4), Parent = buffer.create(n * 4), Stamp = buffer.create(n * 4), Heap = buffer.create(n * 4), Position = buffer.create(n * 4), Generation = 0}, FastPath)
end
function FastPath.Index(self: any, x: number, z: number): number?
    if not integer(x) or not integer(z) or x >= self.Width or z >= self.Height then return nil end
    return z * self.Width + x
end
function FastPath.SetCell(self: any, x: number, z: number, blocked: boolean, cost: number?)
    local i = assert(self:Index(x, z))
    local c = cost or 1
    assert(integer(c) and c >= 1 and c <= 256)
    local offset = math.floor(i / 8)
    local old = buffer.readu8(self.Blocked, offset)
    local new = bit32.replace(old, if blocked then 1 else 0, i % 8, 1)
    if old ~= new or buffer.readu8(self.Costs, i) ~= c - 1 then
        buffer.writeu8(self.Blocked, offset, new)
        buffer.writeu8(self.Costs, i, c - 1)
        self.Revision += 1
    end
end
local function blocked(self: any, i: number): boolean
    return bit32.extract(buffer.readu8(self.Blocked, math.floor(i / 8)), i % 8, 1) == 1
end
function FastPath.WorldToCell(self: any, p: Vector3): (number, number)
    return math.floor((p.X - self.Origin.X) / self.CellSize), math.floor((p.Z - self.Origin.Z) / self.CellSize)
end
function FastPath.CellToWorld(self: any, i: number): Vector3
    return self.Origin + Vector3.new((i % self.Width + 0.5) * self.CellSize, 0, (math.floor(i / self.Width) + 0.5) * self.CellSize)
end
local function search(self: any, start: number, goal: number, budget: number, limit: number, cancelled: (() -> boolean)?): (any, string?)
    if blocked(self, start) or blocked(self, goal) then return nil, "blocked" end
    local revision = self.Revision
    self.Generation += 1
    if self.Generation >= INF then buffer.fill(self.Stamp, 0, 0); self.Generation = 1 end
    local generation = self.Generation
    local g, parent, stamp, heap, position = self.G, self.Parent, self.Stamp, self.Heap, self.Position
    local w = self.Width
    local gx, gz = goal % w, math.floor(goal / w)
    local count = 0
    local function score(i: number): number
        local dx, dz = math.abs(i % w - gx), math.abs(math.floor(i / w) - gz)
        local h = 10 * math.max(dx, dz) + 4 * math.min(dx, dz)
        return buffer.readu32(g, i * 4) + h, h
    end
    local function less(a: number, b: number): boolean
        local fa, ha = score(a)
        local fb, hb = score(b)
        return fa < fb or (fa == fb and ha < hb)
    end
    local function put(p: number, i: number)
        buffer.writeu32(heap, (p - 1) * 4, i)
        buffer.writeu32(position, i * 4, p)
    end
    local function at(p: number): number
        return buffer.readu32(heap, (p - 1) * 4)
    end
    local function up(p: number, i: number)
        while p > 1 do
            local q = math.floor(p / 2)
            local j = at(q)
            if not less(i, j) then break end
            put(p, j)
            p = q
        end
        put(p, i)
    end
    local function push(i: number, p: number)
        if p == 0 then count += 1; p = count end
        up(p, i)
    end
    local function pop(): number
        local root = at(1)
        local last = at(count)
        count -= 1
        if count > 0 then
            local p = 1
            while p * 2 <= count do
                local q = p * 2
                if q < count and less(at(q + 1), at(q)) then q += 1 end
                local j = at(q)
                if not less(j, last) then break end
                put(p, j)
                p = q
            end
            put(p, last)
        end
        buffer.writeu32(position, root * 4, 0)
        return root
    end
    buffer.writeu32(stamp, start * 4, generation)
    buffer.writeu32(g, start * 4, 0)
    buffer.writeu32(parent, start * 4, INF)
    push(start, 0)
    local deadline = os.clock() + budget
    local expanded = 0
    while count > 0 do
        if self.Revision ~= revision then return nil, "changed" end
        if cancelled and cancelled() then return nil, "cancelled" end
        if self.Revision ~= revision then return nil, "changed" end
        if expanded >= limit then return nil, "limit" end
        local i = pop()
        if i == goal then
            local points = {}
            local lastDX, lastDZ = 0, 0
            local traced = 0
            table.insert(points, self:CellToWorld(i))
            while i ~= start do
                local p = buffer.readu32(parent, i * 4)
                local dx, dz = p % w - i % w, math.floor(p / w) - math.floor(i / w)
                if traced > 0 and (dx ~= lastDX or dz ~= lastDZ) then table.insert(points, self:CellToWorld(i)) end
                traced += 1
                lastDX, lastDZ = dx, dz
                i = p
                if traced % 32 == 0 and os.clock() >= deadline then
                    RunService.Heartbeat:Wait()
                    deadline = os.clock() + budget
                    if cancelled and cancelled() then return nil, "cancelled" end
                    if self.Revision ~= revision then return nil, "changed" end
                end
            end
            if start ~= goal then table.insert(points, self:CellToWorld(start)) end
            for k = 1, math.floor(#points / 2) do points[k], points[#points-k+1] = points[#points-k+1], points[k] end
            return {Waypoints = points, Cost = buffer.readu32(g, goal * 4) / 10, Expanded = expanded, Revision = revision}, nil
        end
        expanded += 1
        local x, z = i % w, math.floor(i / w)
        local base = buffer.readu32(g, i * 4)
        for direction = 1, 8 do
            local dx = if direction == 1 or direction == 5 or direction == 7 then -1 elseif direction == 2 or direction == 6 or direction == 8 then 1 else 0
            local dz = if direction == 3 or direction == 5 or direction == 6 then -1 elseif direction == 4 or direction == 7 or direction == 8 then 1 else 0
            local nx, nz = x + dx, z + dz
            local diagonal = dx ~= 0 and dz ~= 0
            local j = -1
            if nx >= 0 and nx < w and nz >= 0 and nz < self.Height then
                if not diagonal or (not blocked(self, i + dx) and not blocked(self, i + dz * w)) then
                    j = i + dx + dz * w
                end
            end
            if j >= 0 and not blocked(self, j) then
                local offset = j * 4
                local seen = buffer.readu32(stamp, offset) == generation
                local candidate = base + (buffer.readu8(self.Costs, j) + 1) * (if diagonal then 14 else 10)
                if not seen or candidate < buffer.readu32(g, offset) then
                    local p = if seen then buffer.readu32(position, offset) else 0
                    buffer.writeu32(stamp, offset, generation)
                    buffer.writeu32(g, offset, candidate)
                    buffer.writeu32(parent, offset, i)
                    push(j, p)
                end
            end
        end
        if expanded % 32 == 0 and os.clock() >= deadline then
            RunService.Heartbeat:Wait()
            deadline = os.clock() + budget
        end
    end
    return nil, "unreachable"
end
function FastPath.FindPathAsync(self: any, from: Vector3, to: Vector3, budgetMs: number?, maxIterations: number?, cancelled: (() -> boolean)?): (any, string?)
    if self.Busy then return nil, "busy" end
    if not finiteVector(from) or not finiteVector(to) then return nil, "invalid_position" end
    local sx, sz = self:WorldToCell(from)
    local gx, gz = self:WorldToCell(to)
    local start, goal = self:Index(sx, sz), self:Index(gx, gz)
    if start == nil or goal == nil then return nil, "outside" end
    local budget = budgetMs or 1
    local limit = maxIterations or 100000
    assert(budget > 0 and budget < math.huge and integer(limit) and limit > 0)
    self.Busy = true
    local ok, result, reason = pcall(search, self, start, goal, budget / 1000, limit, cancelled)
    self.Busy = false
    if not ok then error(result, 2) end
    return result, reason
end
return FastPath