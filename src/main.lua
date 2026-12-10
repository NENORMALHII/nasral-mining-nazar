--[[ ultra-fast — dirt only, maximum blocks per second.

Kept: dirt mining, auto sell (Dirt), auto rejoin, auto load slot, debug console.
Dropped on purpose: loot pickup, ore/mushroom/forge logic, planner, multi-mine,
anti-afk, settings file, everything else. Tune `Config` below.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TeleportService = game:GetService("TeleportService")
local UserInputService = game:GetService("UserInputService")

local Config = {
    -- Measured on Dirt in world 0 (2026-12-10): the server needs about 0.04 s
    -- between the claim and the completion, and another ~0.04 s between the
    -- completion and the next claim - a new claim replaces the player's lock, so
    -- a completion still in flight is dropped. 0.045 + 0.04 ran 93 blocks in a
    -- row with no refusals, while 0.035/0.04 and 0.045/0.03 lost 30-50%. There
    -- is no separate per-second budget: a steady ~10 blocks/s is clean.
    claimSettle = 0.04,
    completeWait = 0.04,
    inflightCool = 0.3,
    verifyAfter = 0.6,
    coolTime = 1.0,

    -- A scan of the whole dirt index costs ~10 ms, so one scan fills a queue of
    -- the nearest reachable blocks and the loop mines them back to back.
    batchSize = 8,
    reachMargin = 4,
    defaultReach = 21,
    teleportWait = 0.12,
    reindexEvery = 20,

    dirt = "Dirt",
    mineName = "Mine",
    blockEvent = "BlockEvent",
    minedEvent = "BlockMinedEvent",
    pickaxeRemote = "UpdatePickaxe",
    liquidTypes = { Lava = true, Oil = true },

    sellRemote = "SellResourceFunction",
    surfaceRemote = "TeleportToSurfaceFunction",
    surfaceY = 7960,
    -- Selling is a surface trip (~4 s of no mining), so it is amortised: a trip
    -- every `sellEvery` mined blocks, or earlier when the backpack passes
    -- `sellFill`. Dirt drops are light (a few units per block), so a trip every
    -- 600 blocks mostly sells ~100 Dirt and costs more than it gains.
    sellEvery = 2500,
    sellFill = 0.85,
    sellCount = 100000,

    rejoinDelay = 2,
    rejoinAttachTries = 60,

    autoloadEvent = "LoadGameEvent",
    autoloadLoadedAttr = "FullyLoaded",
    autoloadProfileAttr = "Profile",
    autoloadDelay = 1,
    autoloadTries = 10,
}

local State = {
    farm = false,
    autosell = true,
    rejoin = true,
    autoload = true,
    slot = 1,
}

local Stats = { mined = 0, fails = 0, soldAt = 0, startedAt = os.clock() }
local Busy = false
local Cooldown = {}

-- Forward declarations: the UI callbacks and the status line are defined before
-- these modules, so they have to exist as locals first.
local Inventory
local AutoLoad = { busy = false }

---------------------------------------------------------------------------
-- Log + debug console
---------------------------------------------------------------------------

local Log = { lines = {} }

local Console = { gui = nil, list = nil, count = 0, visible = true }

local function parentGui()
    local ok, coreGui = pcall(function()
        return game:GetService("CoreGui")
    end)
    if ok and coreGui then
        return coreGui
    end
    return Players.LocalPlayer:WaitForChild("PlayerGui")
end

function Console.create()
    local gui = Instance.new("ScreenGui")
    gui.Name = "uf-console"
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.Parent = parentGui()

    local frame = Instance.new("Frame")
    frame.Name = "frame"
    frame.AnchorPoint = Vector2.new(0, 1)
    frame.Position = UDim2.fromOffset(10, -10)
    frame.Size = UDim2.fromOffset(640, 300)
    frame.BackgroundColor3 = Color3.fromRGB(10, 10, 14)
    frame.BackgroundTransparency = 0.15
    frame.BorderSizePixel = 0
    frame.Parent = gui

    local stroke = Instance.new("UIStroke")
    stroke.Color = Color3.fromRGB(60, 60, 80)
    stroke.Parent = frame

    local list = Instance.new("ScrollingFrame")
    list.Name = "list"
    list.Position = UDim2.fromOffset(6, 6)
    list.Size = UDim2.new(1, -12, 1, -12)
    list.BackgroundTransparency = 1
    list.BorderSizePixel = 0
    list.ScrollBarThickness = 4
    list.CanvasSize = UDim2.new()
    list.Parent = frame

    local layout = Instance.new("UIListLayout")
    layout.Padding = UDim.new(0, 1)
    layout.Parent = list

    Console.gui = gui
    Console.list = list
end

local function addLine(level, text)
    level = level or "info"
    local line = ("[%s] %s"):format(os.date("%H:%M:%S"), tostring(text))
    table.insert(Log.lines, line)
    if #Log.lines > 400 then
        table.remove(Log.lines, 1)
    end
    print("[uf] " .. tostring(text))

    local list = Console.list
    if not list then
        return
    end

    local label = Instance.new("TextLabel")
    label.BackgroundTransparency = 1
    label.Size = UDim2.new(1, -4, 0, 14)
    label.Font = Enum.Font.Code
    label.TextSize = 12
    label.TextXAlignment = Enum.TextXAlignment.Left
    label.TextColor3 = level == "warn" and Color3.fromRGB(255, 170, 80)
        or level == "error" and Color3.fromRGB(255, 90, 90)
        or Color3.fromRGB(190, 220, 190)
    label.Text = line
    label.Parent = list

    Console.count += 1
    if Console.count > 400 then
        local first = list:FindFirstChildOfClass("TextLabel")
        if first then
            first:Destroy()
        end
        Console.count -= 1
    end

    local absolute = list.AbsoluteCanvasSize.Y
    list.CanvasSize = UDim2.fromOffset(0, absolute)
    list.CanvasPosition = Vector2.new(0, math.max(0, absolute - list.AbsoluteWindowSize.Y))
end

local function logInfo(text)
    addLine("info", text)
end

local function logWarn(text)
    addLine("warn", text)
end

---------------------------------------------------------------------------
-- Single instance
---------------------------------------------------------------------------

local Session = { stopped = false, gui = nil }

do
    local shared = _G
    if type(getgenv) == "function" then
        local ok, env = pcall(getgenv)
        if ok and type(env) == "table" then
            shared = env
        end
    end

    local previous = shared.UltraFast
    if previous and previous ~= Session then
        previous.stopped = true
        for _, field in ipairs({ "gui", "consoleGui" }) do
            local gui = previous[field]
            if gui then
                pcall(function()
                    gui:Destroy()
                end)
            end
        end
        print("[uf] previous instance stopped")
    end

    shared.UltraFast = Session
end

---------------------------------------------------------------------------
-- Tiny UI
---------------------------------------------------------------------------

local Ui = { frame = nil, status = nil, buttons = {} }

local function makeButton(parent, text, callback)
    local button = Instance.new("TextButton")
    button.Size = UDim2.new(1, -8, 0, 22)
    button.BackgroundColor3 = Color3.fromRGB(38, 38, 48)
    button.BorderSizePixel = 0
    button.Font = Enum.Font.Code
    button.TextSize = 12
    button.TextColor3 = Color3.fromRGB(220, 220, 230)
    button.Text = text
    button.Parent = parent
    button.MouseButton1Click:Connect(callback)
    return button
end

local function toggleFarm()
    if State.farm then
        State.farm = false
        logInfo("farm off")
    else
        State.farm = true
        logInfo("farm on")
        StartFarm()
    end
end

local function setSlot(slot)
    State.slot = slot
    logInfo("autoload slot " .. slot)
    if State.autoload then
        AutoLoad.fire()
    end
end

function Ui.create()
    local gui = Instance.new("ScreenGui")
    gui.Name = "ultra-fast"
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.Parent = parentGui()

    local frame = Instance.new("Frame")
    frame.Name = "panel"
    frame.Position = UDim2.fromOffset(10, 10)
    frame.Size = UDim2.fromOffset(260, 214)
    frame.BackgroundColor3 = Color3.fromRGB(14, 14, 20)
    frame.BackgroundTransparency = 0.1
    frame.BorderSizePixel = 0
    frame.Active = true
    frame.Parent = gui

    local stroke = Instance.new("UIStroke")
    stroke.Color = Color3.fromRGB(70, 70, 95)
    stroke.Parent = frame

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, 0, 0, 26)
    title.BackgroundColor3 = Color3.fromRGB(24, 24, 34)
    title.BorderSizePixel = 0
    title.Font = Enum.Font.Code
    title.TextSize = 13
    title.TextColor3 = Color3.fromRGB(150, 255, 150)
    title.Text = "  ultra-fast | dirt only"
    title.Parent = frame

    local dragging = false
    local dragStart, startPos

    title.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then
            dragging = true
            dragStart = input.Position
            startPos = frame.Position
        end
    end)

    UserInputService.InputChanged:Connect(function(input)
        if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
            local delta = input.Position - dragStart
            frame.Position = UDim2.fromOffset(startPos.X.Offset + delta.X, startPos.Y.Offset + delta.Y)
        end
    end)

    UserInputService.InputEnded:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then
            dragging = false
        end
    end)

    Ui.status = Instance.new("TextLabel")
    Ui.status.Position = UDim2.fromOffset(8, 30)
    Ui.status.Size = UDim2.new(1, -16, 0, 58)
    Ui.status.BackgroundTransparency = 1
    Ui.status.Font = Enum.Font.Code
    Ui.status.TextSize = 12
    Ui.status.TextXAlignment = Enum.TextXAlignment.Left
    Ui.status.TextYAlignment = Enum.TextYAlignment.Top
    Ui.status.TextColor3 = Color3.fromRGB(180, 200, 255)
    Ui.status.Text = "starting..."
    Ui.status.Parent = frame

    local list = Instance.new("Frame")
    list.Position = UDim2.fromOffset(4, 92)
    list.Size = UDim2.new(1, -8, 1, -96)
    list.BackgroundTransparency = 1
    list.Parent = frame

    local layout = Instance.new("UIListLayout")
    layout.Padding = UDim.new(0, 3)
    layout.Parent = list

    makeButton(list, "Farm (F1)", toggleFarm):SetAttribute("state", State.farm)
    makeButton(list, "Autosell", function()
        State.autosell = not State.autosell
        logInfo("autosell " .. (State.autosell and "on" or "off"))
    end)
    makeButton(list, "Auto rejoin", function()
        State.rejoin = not State.rejoin
        logInfo("rejoin " .. (State.rejoin and "on" or "off"))
    end)
    makeButton(list, "Sell now (F2)", function()
        task.spawn(SellDirt)
    end)
    makeButton(list, "Slot 1 | 2 | 3", function()
        setSlot(State.slot % 3 + 1)
    end)

    local hint = Instance.new("TextLabel")
    hint.Size = UDim2.new(1, -8, 0, 14)
    hint.BackgroundTransparency = 1
    hint.Font = Enum.Font.Code
    hint.TextSize = 11
    hint.TextColor3 = Color3.fromRGB(120, 120, 140)
    hint.Text = "F1 farm  F2 sell  RightCtrl console"
    hint.Parent = list

    Ui.frame = frame
    Session.gui = gui
    Session.consoleGui = Console.gui
end

local function refreshStatus()
    local used, capacity = Inventory.usage()
    local elapsed = math.max(os.clock() - Stats.startedAt, 0.001)
    local rate = State.farm and (Stats.mined / elapsed) or 0

    Ui.status.Text = ("%s  %.1f b/s\nmined %d  fails %d\ninv %s/%s"):format(
        State.farm and "FARM" or "idle",
        rate,
        Stats.mined,
        Stats.fails,
        tostring(used or "?"),
        tostring(capacity or "?")
    )
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- Block names are the cell coordinates, but the separator format differs per
-- mine ("244,0,-9" in one world, "244, 0, -9" in another). Normalise for the
-- liquid-neighbour lookup; the remote payloads use the name verbatim.
local function cellCoords(name)
    local x, y, z = name:match("^(-?%d+)%s*,%s*(-?%d+)%s*,%s*(-?%d+)$")
    if not x then
        return nil
    end
    return tonumber(x), tonumber(y), tonumber(z)
end

local function cellKey(name)
    local x, y, z = cellCoords(name)
    if not x then
        return nil
    end
    return ("%d,%d,%d"):format(x, y, z)
end

local function isPickaxe(tool)
    if not tool:IsA("Tool") then
        return false
    end
    if tool:FindFirstChild(Config.pickaxeRemote) then
        return true
    end
    local name = tool.Name:lower()
    return name:find("pick") ~= nil and name:find("axe") == nil
end

local function heldPickaxe(character)
    if not character then
        return nil
    end
    local tool = character:FindFirstChildWhichIsA("Tool")
    if tool and isPickaxe(tool) then
        return tool
    end
    return nil
end

local function equipPickaxe(character)
    local held = heldPickaxe(character)
    if held then
        return held
    end

    local humanoid = character and character:FindFirstChildOfClass("Humanoid")
    local backpack = Players.LocalPlayer:FindFirstChild("Backpack")
    if not humanoid or not backpack then
        return nil
    end

    for _, item in ipairs(backpack:GetChildren()) do
        if isPickaxe(item) then
            pcall(function()
                humanoid:EquipTool(item)
            end)
            return item
        end
    end

    return nil
end

local function reach()
    local tool = heldPickaxe(Players.LocalPlayer.Character)
    local value = tool and tool:FindFirstChild("MaxDistance")

    if value and type(value.Value) == "number" then
        return math.max(6, value.Value - Config.reachMargin)
    end

    return Config.defaultReach
end

---------------------------------------------------------------------------
-- Inventory (InventoriesClient)
---------------------------------------------------------------------------

Inventory = { client = nil, lastTry = 0, cached = nil, cachedAt = 0 }

function Inventory.getClient()
    if Inventory.client then
        return Inventory.client
    end
    if os.clock() - Inventory.lastTry < 5 then
        return nil
    end
    Inventory.lastTry = os.clock()

    local ok, client = pcall(function()
        local loader = require(ReplicatedStorage.Modules.PlayerScriptLoader)
        local scripts = loader:WaitForPlayerScripts()
        return require(scripts.Modules.InventoriesClient)
    end)

    if ok and type(client) == "table" then
        Inventory.client = client
        logInfo("inventory ready")
        return client
    end

    return nil
end

function Inventory.get()
    local client = Inventory.getClient()
    if not client then
        return nil
    end

    local now = os.clock()
    if Inventory.cached and now - Inventory.cachedAt < 0.25 then
        return Inventory.cached
    end

    local ok, inventory = pcall(client.GetInventory, client)
    if not ok then
        return nil
    end

    Inventory.cached = inventory
    Inventory.cachedAt = now
    return inventory
end

function Inventory.invalidate()
    Inventory.cached = nil
    Inventory.cachedAt = 0
end

function Inventory.usage()
    local inventory = Inventory.get()
    if inventory and type(inventory.CurrentSize) == "number" and type(inventory.MaxSize) == "number" then
        return inventory.CurrentSize, inventory.MaxSize
    end
    return nil
end

function Inventory.count(name)
    local inventory = Inventory.get()
    local resources = inventory and inventory.Resources
    local value = resources and resources[name]
    return type(value) == "number" and value or 0
end

---------------------------------------------------------------------------
-- Dirt index
---------------------------------------------------------------------------

local Mine = { parts = {}, liquids = {}, indexedAt = 0 }

local function mineModel()
    return workspace:FindFirstChild(Config.mineName)
end

function Mine.index()
    local mine = mineModel()
    if not mine then
        return 0
    end

    local me = Players.LocalPlayer.Name
    local world = tostring(Players.LocalPlayer:GetAttribute("WorldId"))
    local parts, liquids = {}, {}
    local count = 0

    for _, part in ipairs(mine:GetChildren()) do
        if part:IsA("BasePart") and part:GetAttribute("MinePosition") then
            local typeValue = part:FindFirstChild("Type")
            local dug = part:FindFirstChild("Dug")

            if typeValue and tostring(part:GetAttribute("WorldId")) == world then
                if Config.liquidTypes[typeValue.Value] then
                    local key = cellKey(part.Name)
                    if key then
                        liquids[key] = true
                    end
                elseif typeValue.Value == Config.dirt and (not dug or dug.Value == "" or dug.Value == me) then
                    count += 1
                    parts[count] = part
                end
            end
        end
    end

    Mine.parts = parts
    Mine.liquids = liquids
    Mine.indexedAt = os.clock()
    logInfo(("index: %d dirt blocks"):format(count))
    return count
end

-- Dirt beside lava/oil floods the mine and can kill the character. The block
-- name is its cell coordinate ("x,y,z"), so the six neighbours are name math.
local neighbourOffsets = {
    { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 },
}

local function besideLiquid(part)
    local x, y, z = cellCoords(part.Name)
    if not x then
        return false
    end

    for _, offset in ipairs(neighbourOffsets) do
        if Mine.liquids[("%d,%d,%d"):format(x + offset[1], y + offset[2], z + offset[3])] then
            return true
        end
    end

    return false
end

---------------------------------------------------------------------------
-- Mining
---------------------------------------------------------------------------

local BlockEvent, MinedEvent

local function remotes()
    if not (BlockEvent and BlockEvent.Parent) then
        BlockEvent = ReplicatedStorage:FindFirstChild(Config.blockEvent)
    end
    if not (MinedEvent and MinedEvent.Parent) then
        MinedEvent = ReplicatedStorage:FindFirstChild(Config.minedEvent)
    end
    return BlockEvent, MinedEvent
end

-- `MinePosition` is the cell ("x,y,z"): a string in most mines, a Vector3 in
-- some. The official client claims with `block.Name` but completes and
-- releases with `Util:vec3_tostring(MinePosition)`, so both forms are needed.
local function cellString(block)
    local position = block:GetAttribute("MinePosition")

    if typeof(position) == "Vector3" then
        return ("%d,%d,%d"):format(position.X, position.Y, position.Z)
    end

    if type(position) == "string" then
        local x, y, z = position:match("^(-?%d+)%s*,%s*(-?%d+)%s*,%s*(-?%d+)$")
        if x then
            return ("%d,%d,%d"):format(tonumber(x), tonumber(y), tonumber(z))
        end
    end

    return block.Name
end

-- Fire and forget: claim with the instance name, complete with the cell string
-- and let the next block wait out the two ~0.04 s windows the server needs. The
-- block is gone ~0.11 s later, which the farm's `watch` sweep verifies.
--
-- Do not spin on the clock to shave the frame rounding off these waits: a busy
-- loop starves the remote flush and the claims stop registering (measured: 47
-- blocks, then every completion refused).
local function mine(block)
    local blockEvent, minedEvent = remotes()
    if not blockEvent or not minedEvent then
        return false
    end

    blockEvent:FireServer(block.Name, { dug = true })
    task.wait(Config.claimSettle)
    minedEvent:FireServer({ blockName = cellString(block) })
    task.wait(Config.completeWait)

    return true
end

-- One pass over the dirt index costs ~10 ms on a full mine, so a scan fills a
-- whole queue of the nearest reachable blocks instead of one per block.
local function fillQueue(queue, character)
    local root = character.PrimaryPart
    if not root then
        return 0
    end

    local limit = reach()
    local maxDistance = limit * limit
    local now = os.clock()
    local origin = root.Position
    local found = {}

    for _, block in ipairs(Mine.parts) do
        local blockedUntil = Cooldown[block.Name]

        if block.Parent and (not blockedUntil or blockedUntil <= now) then
            local delta = block.Position - origin
            local distance = delta.X * delta.X + delta.Y * delta.Y + delta.Z * delta.Z

            if distance <= maxDistance and not besideLiquid(block) then
                found[#found + 1] = { block = block, distance = distance }
            end
        end
    end

    table.sort(found, function(a, b)
        return a.distance < b.distance
    end)

    local count = math.min(#found, Config.batchSize)

    for i = 1, count do
        queue[i] = found[i].block
    end

    for i = #queue, count + 1, -1 do
        queue[i] = nil
    end

    return count
end

-- Nearest dirt ignoring the reach limit: the teleport target.
local function nearestAny(character)
    local root = character.PrimaryPart
    if not root then
        return nil
    end

    local now = os.clock()
    local origin = root.Position
    local best, bestDistance

    for _, block in ipairs(Mine.parts) do
        local blockedUntil = Cooldown[block.Name]

        if block.Parent and (not blockedUntil or blockedUntil <= now) and not besideLiquid(block) then
            local delta = block.Position - origin
            local distance = delta.X * delta.X + delta.Y * delta.Y + delta.Z * delta.Z

            if not bestDistance or distance < bestDistance then
                best, bestDistance = block, distance
            end
        end
    end

    return best
end

local function teleport(root, block)
    root.AssemblyLinearVelocity = Vector3.zero
    root.AssemblyAngularVelocity = Vector3.zero
    root.CFrame = CFrame.new(block.Position + Vector3.new(0, 4.5, 0))
end

function StartFarm()
    if State.farm and Session.farmRunning then
        return
    end

    State.farm = true
    Session.farmRunning = true
    if Stats.mined == 0 then
        Stats.startedAt = os.clock()
    end

    task.spawn(function()
        logInfo("farm on")

        local queue = {}
        local watch = {}
        local lastReport = 0

        -- Every mine() is fire-and-forget, so a sweep checks that the block
        -- actually disappeared. One that is still standing after `verifyAfter`
        -- was refused: count the miss and cool the block down.
        local function sweep(now)
            for i = #watch, 1, -1 do
                local entry = watch[i]

                if not entry.block.Parent then
                    table.remove(watch, i)
                    Stats.mined += 1
                elseif now - entry.at > Config.verifyAfter then
                    table.remove(watch, i)
                    Stats.fails += 1
                    Cooldown[entry.block.Name] = now + Config.coolTime
                    logWarn(("miss %s"):format(entry.block.Name))
                end
            end
        end

        while State.farm and not Session.stopped do
            if Busy then
                task.wait(0.05)
                continue
            end

            local character = Players.LocalPlayer.Character
            local root = character and character.PrimaryPart

            if not root then
                task.wait(0.2)
                continue
            end

            local humanoid = character:FindFirstChildOfClass("Humanoid")
            if humanoid and humanoid.Health <= 0 then
                task.wait(0.2)
                continue
            end

            local now = os.clock()
            sweep(now)

            if now - Mine.indexedAt > Config.reindexEvery or #Mine.parts == 0 then
                Mine.index()
                queue = {}
            end

            if #queue == 0 and fillQueue(queue, character) == 0 then
                local target = nearestAny(character)

                if target then
                    teleport(root, target)
                    Mine.lastPos = target.Position
                    task.wait(Config.teleportWait)
                else
                    task.wait(0.2)
                    Mine.index()
                end

                continue
            end

            local block = table.remove(queue, 1)

            if not block or not block.Parent then
                continue
            end

            if not heldPickaxe(character) then
                equipPickaxe(character)
            end

            Mine.lastPos = block.Position
            local ok = mine(block)
            Cooldown[block.Name] = os.clock() + Config.inflightCool

            if ok then
                table.insert(watch, { block = block, at = os.clock() })
            else
                Stats.fails += 1
                task.wait(0.1)
            end

            now = os.clock()
            if now - lastReport >= 5 then
                lastReport = now
                local elapsed = math.max(now - Stats.startedAt, 0.001)
                logInfo(("mined %d fails %d (%.1f/s)"):format(
                    Stats.mined, Stats.fails, Stats.mined / elapsed))
            end
        end

        Session.farmRunning = false
        logInfo("farm off")
    end)
end

---------------------------------------------------------------------------
-- Auto sell (Dirt only)
---------------------------------------------------------------------------

function SellDirt()
    if Busy or not State.autosell then
        return
    end

    Busy = true
    Inventory.invalidate()

    local count = Inventory.count(Config.dirt)
    local returnTo = Mine.lastPos
    logInfo(("autosell: %d Dirt, surfacing"):format(count))

    local remote = ReplicatedStorage:FindFirstChild(Config.surfaceRemote)
    if remote then
        pcall(function()
            remote:InvokeServer()
        end)
    end

    local started = os.clock()
    while os.clock() - started < 3 do
        local root = Players.LocalPlayer.Character and Players.LocalPlayer.Character.PrimaryPart
        if root and root.Position.Y > Config.surfaceY then
            break
        end
        task.wait(0.05)
    end

    task.wait(0.4)
    Inventory.invalidate()

    if count > 0 then
        local sellRemote = ReplicatedStorage:FindFirstChild(Config.sellRemote)

        if sellRemote then
            local ok, result = pcall(function()
                return sellRemote:InvokeServer(Config.dirt, math.min(count, Config.sellCount))
            end)
            logInfo(("sold Dirt x%d -> %s"):format(count, tostring(result)))
            if not ok then
                logWarn("sell failed: " .. tostring(result))
            end
        end
    else
        logWarn("autosell: no Dirt in inventory")
    end

    Inventory.invalidate()
    Stats.soldAt = Stats.mined

    -- Straight back to the block that was being mined; the farm loop would
    -- otherwise pick the nearest Dirt from the surface, which is a long trip.
    if returnTo then
        local root = Players.LocalPlayer.Character and Players.LocalPlayer.Character.PrimaryPart
        if root then
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
            root.CFrame = CFrame.new(returnTo + Vector3.new(0, 4.5, 0))
        end
    end

    Busy = false
end

---------------------------------------------------------------------------
-- Auto rejoin
---------------------------------------------------------------------------

local Rejoin = { busy = false, attached = false }

function Rejoin.teleport()
    if pcall(function()
        TeleportService:Teleport(game.PlaceId)
    end) then
        return true
    end

    return pcall(function()
        TeleportService:TeleportAsync(game.PlaceId, { Players.LocalPlayer })
    end)
end

function Rejoin.leave(reason)
    if Rejoin.busy then
        return
    end

    Rejoin.busy = true
    logWarn(("rejoin: %s, teleporting"):format(tostring(reason)))

    task.spawn(function()
        while State.rejoin and not Session.stopped do
            Rejoin.teleport()
            task.wait(Config.rejoinDelay)
        end
        Rejoin.busy = false
    end)
end

function Rejoin.watch()
    if Rejoin.attached then
        return
    end
    Rejoin.attached = true

    task.spawn(function()
        local ok, coreGui = pcall(function()
            return game:GetService("CoreGui")
        end)

        if not ok or not coreGui then
            Rejoin.attached = false
            return
        end

        local prompt
        for _ = 1, Config.rejoinAttachTries do
            prompt = coreGui:FindFirstChild("RobloxPromptGui")
            if prompt then
                break
            end
            task.wait(1)
        end

        local overlay = prompt and (prompt:FindFirstChild("promptOverlay") or prompt:WaitForChild("promptOverlay", 10))
        if not overlay then
            Rejoin.attached = false
            logWarn("rejoin: prompt overlay not found")
            return
        end

        overlay.ChildAdded:Connect(function(child)
            if child.Name == "ErrorPrompt" and State.rejoin then
                Rejoin.leave("disconnect prompt")
            end
        end)
    end)
end

---------------------------------------------------------------------------
-- Auto load slot
---------------------------------------------------------------------------

local function autoloadState()
    local player = Players.LocalPlayer
    local ok, loaded, profile = pcall(function()
        return player:GetAttribute(Config.autoloadLoadedAttr), player:GetAttribute(Config.autoloadProfileAttr)
    end)
    if not ok then
        return nil, nil
    end
    return loaded, profile
end

function AutoLoad.fire()
    return pcall(function()
        ReplicatedStorage:WaitForChild(Config.autoloadEvent, 5):FireServer(State.slot)
    end)
end

function AutoLoad.cleanup()
    pcall(function()
        local playerGui = Players.LocalPlayer:FindFirstChild("PlayerGui")

        if playerGui then
            for _, name in ipairs({ "Intro", "Darkness" }) do
                local gui = playerGui:FindFirstChild(name)
                if gui then
                    gui:Destroy()
                end
            end

            local loadingScreen = playerGui:FindFirstChild("LoadingScreen")
            local frame = loadingScreen and loadingScreen:FindFirstChild("Frame")
            if frame then
                frame.BackgroundTransparency = 1
            end
        end

        local camera = workspace.CurrentCamera
        if camera then
            camera.CameraType = Enum.CameraType.Custom
        end
    end)
end

function AutoLoad.watch()
    if AutoLoad.busy then
        return
    end

    AutoLoad.busy = true

    task.spawn(function()
        for _ = 1, Config.autoloadTries do
            if not State.autoload then
                break
            end

            local loaded, profile = autoloadState()
            if loaded == true then
                logInfo(("autoload: loaded, slot %s"):format(tostring(profile)))
                break
            end

            logInfo(("autoload: firing slot %d"):format(State.slot))
            if AutoLoad.fire() then
                AutoLoad.cleanup()
            end

            task.wait(Config.autoloadDelay)
        end

        AutoLoad.busy = false
    end)
end

---------------------------------------------------------------------------
-- Boot
---------------------------------------------------------------------------

Console.create()
logInfo("ultra-fast boot")

Ui.create()
logInfo(("ReplicatedStorage.Mine=%s"):format(tostring(mineModel() ~= nil)))

task.spawn(function()
    while not Session.stopped do
        local ok, err = pcall(refreshStatus)
        if not ok then
            logWarn("status: " .. tostring(err))
        end
        task.wait(0.5)
    end
end)

task.spawn(function()
    while not Session.stopped do
        local used, capacity = Inventory.usage()
        local dirt = Inventory.count(Config.dirt)
        local sinceSell = Stats.mined - Stats.soldAt
        local full = used and capacity and capacity > 0 and used >= capacity * Config.sellFill

        if State.autosell and not Busy and dirt > 0
            and (full or sinceSell >= Config.sellEvery)
        then
            SellDirt()
        end

        task.wait(1)
    end
end)

UserInputService.InputBegan:Connect(function(input, processed)
    if processed then
        return
    end

    if input.KeyCode == Enum.KeyCode.F1 then
        toggleFarm()
    elseif input.KeyCode == Enum.KeyCode.F2 then
        task.spawn(SellDirt)
    elseif input.KeyCode == Enum.KeyCode.RightControl then
        Console.visible = not Console.visible
        if Console.gui then
            Console.gui.Enabled = Console.visible
        end
    end
end)

if State.autoload then
    AutoLoad.watch()
end

if State.rejoin then
    Rejoin.watch()
end

wait(1)
StartFarm()
logInfo("ready: F1 farm, F2 sell, RightCtrl console")
