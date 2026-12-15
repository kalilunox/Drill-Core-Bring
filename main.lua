-- Drill to Earth's Core | Bring & Collect
-- Standalone client script for Arceus X. No external loadstring or remote code.
-- Uses the game's Knit ToolService / InteractionService pickup paths found in
-- naturallyalkaline/autofarm-everything (PlaceId 74507545904779).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local Workspace = game:GetService("Workspace")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then
    warn("[DTEC Bring] LocalPlayer is not ready")
    return
end

local EXPECTED_PLACE_IDS = {
    [74507545904779] = true, -- gameplay place
    [101906032112547] = true, -- lobby place
}

if not EXPECTED_PLACE_IDS[game.PlaceId] then
    warn("[DTEC Bring] PlaceId mismatch: " .. tostring(game.PlaceId))
end

-- Remove a previous copy of this script's UI.
local playerGui = LocalPlayer:WaitForChild("PlayerGui")
local oldGui = playerGui:FindFirstChild("DTEC_BringCollector")
if oldGui then
    oldGui:Destroy()
end

local State = {
    Running = false,
    Closed = false,
    Generation = 0,
    Speed = 700, -- studs per second
    Delay = 0.15,
    Picked = 0,
    Failed = 0,
    Categories = {
        Shards = true,
        Gear = true,
        Valuables = true,
        Ores = true,
        Scrap = true,
        Consumables = true,
        Other = true,
        Corpses = false,
        Bounties = false,
    },
    Processed = setmetatable({}, {__mode = "k"}),
    RetryAt = setmetatable({}, {__mode = "k"}),
    Motion = nil,
}

local Knit, ToolService, InteractionService, DragController
local CarryInventoryService, ToolController

local function log(message)
    local line = "[DTEC Bring] " .. tostring(message)
    warn(line)
    if State.LogLabel and State.LogLabel.Parent then
        State.LogLabel:Set(message)
    end
end

local function getKnit()
    if Knit then return Knit end
    local packages = ReplicatedStorage:WaitForChild("Packages", 25)
    if not packages then return nil, "ReplicatedStorage.Packages not found" end
    local module = packages:WaitForChild("Knit", 25)
    if not module then return nil, "Packages.Knit not found" end
    local ok, result = pcall(require, module)
    if not ok then return nil, "Knit require failed: " .. tostring(result) end
    Knit = result
    if type(Knit.OnStart) == "function" then
        local started, startError = pcall(function()
            Knit.OnStart():await()
        end)
        if not started then
            return nil, "Knit OnStart failed: " .. tostring(startError)
        end
    end
    return Knit
end

local function bindServices()
    local knit, reason = getKnit()
    if not knit then return false, reason end

    local ok1, tool = pcall(function() return knit.GetService("ToolService") end)
    local ok2, interaction = pcall(function() return knit.GetService("InteractionService") end)
    local ok3, drag = pcall(function() return knit.GetController("DragController") end)
    local ok4, carry = pcall(function() return knit.GetService("CarryInventoryService") end)
    local ok5, toolController = pcall(function() return knit.GetController("ToolController") end)

    if ok1 then ToolService = tool end
    if ok2 then InteractionService = interaction end
    if ok3 then DragController = drag end
    if ok4 then CarryInventoryService = carry end
    if ok5 then ToolController = toolController end

    if not ToolService then return false, "ToolService not available" end
    if not ToolService.Update or type(ToolService.Update.Fire) ~= "function" then
        return false, "ToolService.Update:Fire not available"
    end
    if not InteractionService then
        return false, "InteractionService not available"
    end
    return true
end

local function getCharacter()
    local character = LocalPlayer.Character
    if not character then return nil, nil, nil end
    local humanoid = character:FindFirstChildOfClass("Humanoid")
    local root = character:FindFirstChild("HumanoidRootPart") or character.PrimaryPart
        or character:FindFirstChild("Torso") or character:FindFirstChild("LowerTorso")
    return character, humanoid, root
end

local function getItemPosition(item)
    if not item then return nil end
    if item:IsA("Model") then
        return item:GetPivot().Position
    end
    if item:IsA("BasePart") then
        return item.Position
    end
    local part = item:FindFirstChildWhichIsA("BasePart", true)
    return part and part.Position or nil
end

local function normalized(value)
    return (tostring(value or ""):lower():gsub("[^%w]", ""))
end

local function hasTagSafe(instance, tag)
    local ok, result = pcall(function()
        return CollectionService:HasTag(instance, tag)
    end)
    return ok and result == true
end

local function isShopItem(item)
    local current = item
    for _ = 1, 16 do
        if not current then break end
        if hasTagSafe(current, "ShopItem") or hasTagSafe(current, "BuyPart") then
            return true
        end
        local name = normalized(current.Name)
        if name == "shop" or name:find("shop", 1, true)
            or name == "store" or name:find("store", 1, true)
            or name:find("vendor", 1, true)
            or name:find("tradingpost", 1, true)
            or name:find("merchant", 1, true) then
            return true
        end
        if current == Workspace then break end
        current = current.Parent
    end

    -- Some maps put the ShopItem tag on a child part rather than the root model.
    local ok, descendants = pcall(function() return item:GetDescendants() end)
    if ok then
        for _, child in ipairs(descendants) do
            if hasTagSafe(child, "ShopItem") or hasTagSafe(child, "BuyPart") then
                return true
            end
        end
    end
    return false
end

local function getItemCategoryAttribute(item)
    local rarity = item:GetAttribute("Rarity")
    local fields = {"DisplayCategory", "Category", "Class", "ItemType", "Type"}
    for _, field in ipairs(fields) do
        local raw = item:GetAttribute(field)
        if raw ~= nil and tostring(raw) ~= "" then
            local category = tostring(raw):lower()
            if rarity and category:sub(1, #tostring(rarity):lower() + 1) == tostring(rarity):lower() .. " " then
                category = category:sub(#tostring(rarity) + 2)
            end
            return normalized(category)
        end
    end
    return ""
end

local function getItemCategory(item)
    if not item or not item.Parent or not item:IsDescendantOf(Workspace) then return nil end
    if isShopItem(item) then return nil end

    local name = normalized(item.Name)
    local category = getItemCategoryAttribute(item)
    local itemId = normalized(item:GetAttribute("ItemId"))
    local identity = name .. " " .. itemId

    if name:find("ammo", 1, true) or category == "ammo" or category == "ammunition"
        or identity:find("ammunition", 1, true) then
        return nil
    end

    if item:GetAttribute("Bounty") == true
        or (tonumber(item:GetAttribute("BountyValue")) or 0) > 0
        or hasTagSafe(item, "Bounty") then
        return "Bounties"
    end

    if category == "corpse" or name:find("corpse", 1, true) or hasTagSafe(item, "Corpse") then
        return "Corpses"
    end

    if category == "ore" or category == "bar"
        or item.Name:lower():find("%f[%a]ore%f[%A]")
        or (name:find("ore$") and not name:find("core$") and not name:find("store$")
            and not name:find("more$") and not name:find("score$")) then
        return "Ores"
    end

    if identity:find("shard", 1, true) then
        return "Shards"
    end

    if category:find("armor", 1, true) or category:find("weapon", 1, true)
        or category == "tool" or category == "sword" or category == "pickaxe" or category == "gun"
        or name:find("armor", 1, true) or name:find("helmet", 1, true)
        or name:find("sword", 1, true) or name:find("pickaxe", 1, true)
        or name:find("rifle", 1, true) or name:find("shotgun", 1, true)
        or name:find("revolver", 1, true) then
        return "Gear"
    end

    if category == "consumable" or category == "consume"
        or name:find("potion", 1, true) or name:find("medkit", 1, true)
        or name:find("bandage", 1, true) then
        return "Consumables"
    end

    if category == "scrap" or name:find("scrap", 1, true) then
        return "Scrap"
    end

    local value = tonumber(item:GetAttribute("SellValue"))
        or tonumber(item:GetAttribute("SellPrice"))
        or tonumber(item:GetAttribute("CoinValue"))
        or tonumber(item:GetAttribute("Worth"))
        or tonumber(item:GetAttribute("Value")) or 0
    if category:find("valuable", 1, true) or value >= 1000 then
        return "Valuables"
    end

    return "Other"
end

local function resolveTaggedItem(instance, itemsFolder)
    if not instance then return nil end
    if itemsFolder and instance:IsDescendantOf(itemsFolder) then
        local current = instance
        while current.Parent and current.Parent ~= itemsFolder do
            current = current.Parent
        end
        return current
    end
    if instance:IsA("Model") then return instance end
    local model = instance:FindFirstAncestorOfClass("Model")
    return model or instance
end

local function scanItems()
    local found = {}
    local seen = {}
    local itemsFolder = Workspace:FindFirstChild("Items")

    if itemsFolder then
        for _, item in ipairs(itemsFolder:GetChildren()) do
            if not seen[item] then
                seen[item] = true
                local kind = getItemCategory(item)
                if kind and State.Categories[kind] and item.Parent and not State.Processed[item]
                    and os.clock() >= (State.RetryAt[item] or 0) then
                    local position = getItemPosition(item)
                    if position then
                        found[#found + 1] = {Item = item, Kind = kind, Position = position}
                    end
                end
            end
        end
    end

    -- Corpses and bounty drops can be tagged outside Workspace.Items.
    for _, tag in ipairs({"Corpse", "Bounty"}) do
        local ok, tagged = pcall(function() return CollectionService:GetTagged(tag) end)
        if ok then
            for _, instance in ipairs(tagged) do
                local item = resolveTaggedItem(instance, itemsFolder)
                if item and not seen[item] then
                    seen[item] = true
                    local kind = getItemCategory(item)
                    if kind and State.Categories[kind] and item.Parent and not State.Processed[item]
                        and os.clock() >= (State.RetryAt[item] or 0) then
                        local position = getItemPosition(item)
                        if position then
                            found[#found + 1] = {Item = item, Kind = kind, Position = position}
                        end
                    end
                end
            end
        end
    end

    local character, humanoid, root = getCharacter()
    if root then
        table.sort(found, function(a, b)
            return (a.Position - root.Position).Magnitude < (b.Position - root.Position).Magnitude
        end)
    end
    return found, itemsFolder and #itemsFolder:GetChildren() or 0
end

local function readSackCount()
    local gui = LocalPlayer:FindFirstChild("PlayerGui")
    if not gui then return nil, nil end
    local sack = gui:FindFirstChild("SackUI", true)
    local label = sack and sack:FindFirstChild("Quantity", true)

    if not label then
        for _, descendant in ipairs(gui:GetDescendants()) do
            if descendant.Name == "Quantity" and (descendant:IsA("TextLabel") or descendant:IsA("TextButton")) then
                label = descendant
                break
            end
        end
    end

    if not label or not (label:IsA("TextLabel") or label:IsA("TextButton")) then
        return nil, nil
    end
    local current, capacity = tostring(label.Text or ""):match("(%d+)%s*/%s*(%d+)")
    return tonumber(current), tonumber(capacity)
end

local function getBag()
    local character = LocalPlayer.Character
    local backpack = LocalPlayer:FindFirstChildOfClass("Backpack")
    for _, container in ipairs({character, backpack}) do
        if container then
            for _, tool in ipairs(container:GetChildren()) do
                if tool:IsA("Tool") then
                    local class = tostring(tool:GetAttribute("Class") or "")
                    local name = tostring(tool.Name or "")
                    if class == "ItemBag" or name == "ItemBag" or name == "Large_Sack"
                        or name:find("Sack", 1, true) or name:find("Bag", 1, true) then
                        return tool
                    end
                end
            end
        end
    end
    return nil
end

local function equipBag(generation)
    local bag = getBag()
    if not bag then
        return false, "Мешок не найден в инвентаре"
    end
    local character = LocalPlayer.Character
    if bag.Parent == character then return true end
    local ok, result = pcall(function()
        return ToolService:EquipTool(bag)
    end)
    if not ok then
        return false, "EquipTool: " .. tostring(result)
    end
    local deadline = os.clock() + 1.5
    while State.Running and State.Generation == generation and os.clock() < deadline do
        if bag.Parent == LocalPlayer.Character then return true end
        task.wait(0.06)
    end
    return bag.Parent == LocalPlayer.Character, "Не удалось экипировать мешок"
end

local function awaitResult(value, timeout, generation)
    if type(value) ~= "table" or type(value.andThen) ~= "function" then
        return true, value
    end
    local done, result = false, nil
    local ok, observer = pcall(function()
        return value:andThen(function(reply)
            done = true
            result = reply
        end)
    end)
    if not ok then return false, observer end
    if observer and type(observer.catch) == "function" then
        pcall(function()
            observer:catch(function(err)
                done = true
                result = err
            end)
        end)
    end
    local deadline = os.clock() + timeout
    while State.Running and State.Generation == generation and not done and os.clock() < deadline do
        task.wait(0.05)
    end
    return done, result
end

local function setDragTarget(item)
    if not DragController then
        local ok, controller = pcall(function()
            return Knit.GetController("DragController")
        end)
        if ok then DragController = controller end
    end
    if not DragController then return end
    pcall(function()
        DragController.Target = item
        if DragController.TargetChanged then
            DragController.TargetChanged:Fire(item)
        end
    end)
end

local function clearDragTarget()
    if not DragController and Knit then
        local ok, controller = pcall(function()
            return Knit.GetController("DragController")
        end)
        if ok then DragController = controller end
    end
    if DragController then
        pcall(function()
            DragController.Target = nil
            if DragController.TargetChanged then
                DragController.TargetChanged:Fire(nil)
            end
        end)
    end
end

-- DTEC v2: teleport
local function beginMotion()
    local character, humanoid, root = getCharacter()
    if not character or not root then return nil, "Персонаж или HumanoidRootPart не найден" end

    local snapshot = {
        Character = character,
        Humanoid = humanoid,
        PlatformStand = humanoid and humanoid.PlatformStand or false,
        Collisions = {},
    }

    if humanoid then humanoid.PlatformStand = true end
    for _, part in ipairs(character:GetDescendants()) do
        if part:IsA("BasePart") then
            snapshot.Collisions[part] = part.CanCollide
            part.CanCollide = false
        end
    end

    -- Персонаж "приколочен" к точке: не падает и не застревает в стенах.
    State.Hold = root.CFrame
    snapshot.HoldConnection = RunService.Heartbeat:Connect(function()
        local hold = State.Hold
        if hold and root.Parent then
            root.CFrame = hold
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
        end
    end)
    snapshot.NoclipConnection = RunService.Stepped:Connect(function()
        for part in pairs(snapshot.Collisions) do
            if part.Parent then part.CanCollide = false end
        end
    end)

    State.Motion = snapshot
    return snapshot
end

local function restoreMotion(snapshot)
    snapshot = snapshot or State.Motion
    if not snapshot then return end
    for _, key in ipairs({"HoldConnection", "NoclipConnection"}) do
        local connection = snapshot[key]
        if connection then
            pcall(function() connection:Disconnect() end)
            snapshot[key] = nil
        end
    end
    if State.Motion == snapshot then State.Hold = nil end
    for part, oldValue in pairs(snapshot.Collisions) do
        if part and part.Parent then
            pcall(function() part.CanCollide = oldValue end)
        end
    end
    if snapshot.Humanoid and snapshot.Humanoid.Parent then
        pcall(function() snapshot.Humanoid.PlatformStand = snapshot.PlatformStand end)
    end
    if State.Motion == snapshot then State.Motion = nil end
end

local function ensureMotion()
    local character = LocalPlayer.Character
    if State.Motion and State.Motion.Character ~= character then
        restoreMotion(State.Motion)
    end
    if State.Motion then return State.Motion end
    return beginMotion()
end

local function teleportHome()
    local home = State.Home
    local character, humanoid, root = getCharacter()
    if not home or not root then return false end
    State.Hold = State.Motion and home or nil
    pcall(function()
        root.CFrame = home
        root.AssemblyLinearVelocity = Vector3.zero
        root.AssemblyAngularVelocity = Vector3.zero
    end)
    return true
end

-- Мгновенный телепорт (без полёта)
local function moveTo(position, generation)
    local character, humanoid, root = getCharacter()
    if not character or not root then return false, "Персонаж не готов" end
    local target = CFrame.new(position)

    for _ = 1, 4 do
        if not State.Running or State.Generation ~= generation then
            return false, "Остановлено"
        end
        if LocalPlayer.Character ~= character or not root.Parent then
            return false, "Персонаж сменился во время телепорта"
        end
        if State.Motion then State.Hold = target end
        pcall(function()
            root.CFrame = target
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
        end)
        task.wait(0.1)
        if (root.Position - position).Magnitude <= 6 then return true end
    end
    return false, "Не удалось телепортироваться к предмету"
end

local function itemStillInWorld(item)
    return item and item.Parent ~= nil and item:IsDescendantOf(Workspace)
end

local function getActiveTool()
    if not ToolController and Knit then
        local ok, controller = pcall(function()
            return Knit.GetController("ToolController")
        end)
        if ok then ToolController = controller end
    end
    return ToolController and ToolController.ActiveTool or nil
end

local function readBagCount(activeTool)
    local count, capacity = readSackCount()
    if count ~= nil then return count, capacity end
    if activeTool then
        local size = tonumber(activeTool.Size)
        local countAttribute = activeTool.CountAttribute
        local tool = activeTool.Tool
        if tool and countAttribute then
            count = tonumber(tool:GetAttribute(countAttribute))
        end
        if count == nil then count = size end
        local cap = tonumber(activeTool.Capacity)
        if cap == nil and tool then cap = tonumber(tool:GetAttribute("Capacity")) end
        return count, cap
    end
    return nil, nil
end

local function tryCarryInventory(item, generation)
    if not CarryInventoryService then return false, "CarryInventoryService недоступен" end
    if not State.Running or State.Generation ~= generation or not itemStillInWorld(item) then
        return not itemStillInWorld(item), "Предмет уже исчез"
    end

    local beforeUsage
    local inventoryOk, inventoryResult = pcall(function()
        return CarryInventoryService:GetInventory()
    end)
    if inventoryOk then
        local done, result = awaitResult(inventoryResult, 1.0, generation)
        if done and type(result) == "table" then
            beforeUsage = tonumber(result.Usage)
            local cap = tonumber(result.Capacity)
            if beforeUsage and cap and beforeUsage >= cap then
                return false, "Инвентарь заполнен " .. beforeUsage .. "/" .. cap
            end
        end
    end

    local ok, result = pcall(function()
        return CarryInventoryService:Pickup(item)
    end)
    if not ok then return false, "CarryInventoryService:Pickup: " .. tostring(result) end
    local done, reply = awaitResult(result, 1.8, generation)
    if reply == true then return true end

    local deadline = os.clock() + 0.6
    while State.Running and State.Generation == generation and os.clock() < deadline do
        if not itemStillInWorld(item) then return true end
        if beforeUsage ~= nil then
            local checkOk, checkValue = pcall(function()
                return CarryInventoryService:GetInventory()
            end)
            if checkOk then
                local checkDone, data = awaitResult(checkValue, 0.6, generation)
                if checkDone and type(data) == "table" and tonumber(data.Usage)
                    and tonumber(data.Usage) > beforeUsage then
                    return true
                end
            end
        end
        task.wait(0.08)
    end
    return false, done and "CarryInventoryService отклонил предмет" or "CarryInventoryService не подтвердил подбор"
end

local function collectWithBag(item, generation)
    local equipped, equipReason = equipBag(generation)
    if not equipped then return false, equipReason end

    -- Verify the actual active sack controller, not just the Tool instance.
    local activeTool = getActiveTool()
    local controllerDeadline = os.clock() + 1.0
    while State.Running and State.Generation == generation and os.clock() < controllerDeadline do
        activeTool = getActiveTool()
        if activeTool and activeTool.IsSack then break end
        task.wait(0.05)
    end

    local before, capacity = readBagCount(activeTool)
    if before and capacity and before >= capacity then
        return false, "Мешок заполнен " .. before .. "/" .. capacity
    end
    if activeTool and activeTool.IsSack and activeTool.CanStoreTarget then
        local canStoreOk, canStore = pcall(function()
            return activeTool:CanStoreTarget(item)
        end)
        if canStoreOk and canStore == false then
            return false, "Этот предмет не принимается мешком"
        end
    end

    for attempt = 1, 2 do
        if not State.Running or State.Generation ~= generation or not itemStillInWorld(item) then
            return not itemStillInWorld(item), "Предмет уже исчез"
        end

        local fired = false
        activeTool = getActiveTool()
        if activeTool and activeTool.IsSack and activeTool.Execute
            and type(activeTool.Execute.Fire) == "function" then
            local fireOk = pcall(function()
                activeTool.Execute:Fire({"Pickup", item})
            end)
            fired = fireOk
        end
        if not fired then
            local fireOk, fireError = pcall(function()
                ToolService.Update:Fire({"Pickup", item})
            end)
            if not fireOk then return false, "Pickup remote: " .. tostring(fireError) end
        end

        local deadline = os.clock() + 1.6
        while State.Running and State.Generation == generation and os.clock() < deadline do
            local current = readBagCount(getActiveTool())
            if before and current and current > before then return true end
            if not itemStillInWorld(item) then return true end
            task.wait(0.08)
        end
    end

    local current, max = readBagCount(getActiveTool())
    if current and max and current >= max then
        return false, "Мешок заполнен " .. current .. "/" .. max
    end
    return false, "Сервер не подтвердил Pickup через мешок"
end

local function collectWithInteraction(item, generation)
    local beforeTools = 0
    local backpack = LocalPlayer:FindFirstChildOfClass("Backpack")
    local character = LocalPlayer.Character
    for _, container in ipairs({character, backpack}) do
        if container then
            for _, child in ipairs(container:GetChildren()) do
                if child:IsA("Tool") then beforeTools = beforeTools + 1 end
            end
        end
    end

    for attempt = 1, 2 do
        if not State.Running or State.Generation ~= generation or not itemStillInWorld(item) then
            return not itemStillInWorld(item), "Предмет уже исчез"
        end
        setDragTarget(item)
        local ok, reply = pcall(function()
            return InteractionService:Interact(item)
        end)
        if not ok then
            clearDragTarget()
            return false, "Interact: " .. tostring(reply)
        end
        awaitResult(reply, 1.2, generation)

        local deadline = os.clock() + 0.9
        while State.Running and State.Generation == generation and os.clock() < deadline do
            if not itemStillInWorld(item) then
                clearDragTarget()
                return true
            end
            local toolCount = 0
            for _, container in ipairs({LocalPlayer.Character, LocalPlayer:FindFirstChildOfClass("Backpack")}) do
                if container then
                    for _, child in ipairs(container:GetChildren()) do
                        if child:IsA("Tool") then toolCount = toolCount + 1 end
                    end
                end
            end
            if toolCount > beforeTools then
                clearDragTarget()
                return true
            end
            task.wait(0.08)
        end
    end
    clearDragTarget()
    return false, "Interact не подтвердил подбор"
end

-- Rayfield UI
local startCollector, stopCollector
local env = (getgenv and getgenv()) or _G
if env.DTEC_Cleanup then pcall(env.DTEC_Cleanup) end
local rayOk, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)
if not rayOk or not Rayfield then
    warn("[DTEC Bring] Rayfield не загрузился: " .. tostring(Rayfield))
    return
end
local Window = Rayfield:CreateWindow({
    Name = "DTEC | Bring & Collect",
    LoadingTitle = "Drill to Earth's Core",
    LoadingSubtitle = "Bring Collector",
    ConfigurationSaving = {Enabled = false},
    Discord = {Enabled = false},
    KeySystem = false,
})
local MainTab = Window:CreateTab("Главная", 4483362458)
local FilterTab = Window:CreateTab("Фильтры", 4483362458)
local SettingsTab = Window:CreateTab("Настройки", 4483362458)
local LogTab = Window:CreateTab("Логи", 4483362458)

local statusParagraph = MainTab:CreateParagraph({Title = "Статус", Content = "Готово к запуску"})
local statsParagraph = MainTab:CreateParagraph({Title = "Статистика", Content = "Поднято: 0 | Ошибок: 0"})
local logParagraph = LogTab:CreateParagraph({Title = "Последнее событие", Content = "Ожидание запуска"})

local function setStatus(message)
    pcall(function() statusParagraph:Set({Title = "Статус", Content = tostring(message)}) end)
end
local function refreshStats()
    pcall(function()
        statsParagraph:Set({Title = "Статистика", Content = "Поднято: " .. tostring(State.Picked) .. " | Ошибок: " .. tostring(State.Failed)})
    end)
end
State.LogLabel = {Parent = true, Set = function(_, value)
    pcall(function() logParagraph:Set({Title = "Последнее событие", Content = tostring(value)}) end)
end}

MainTab:CreateButton({Name = "START · Старт фарма (точка возврата = здесь)", Callback = function()
    if startCollector then startCollector() end
end})
MainTab:CreateButton({Name = "STOP · Остановить", Callback = function()
    if stopCollector then stopCollector("Остановлено пользователем") end
end})
MainTab:CreateLabel("Сбор предметов с исключением ShopItem")

local categoryTitles = {
    Shards="Осколки", Gear="Снаряжение", Valuables="Ценности",
    Ores="Руды", Scrap="Металлолом", Consumables="Расходники",
    Other="Прочее", Corpses="Трупы", Bounties="Награды"
}
for _, name in ipairs({"Shards", "Gear", "Valuables", "Ores", "Scrap", "Consumables", "Other", "Corpses", "Bounties"}) do
    local title = categoryTitles[name]
    FilterTab:CreateToggle({
        Name = title,
        CurrentValue = State.Categories[name],
        Flag = "DTEC_" .. name,
        Callback = function(value) State.Categories[name] = value end
    })
end

SettingsTab:CreateSlider({
    Name = "Скорость телепорта", Range = {100, 1500},
    Increment = 50, Suffix = " studs/s",
    CurrentValue = State.Speed, Flag = "DTEC_Speed",
    Callback = function(value) State.Speed = value end
})
SettingsTab:CreateSlider({
    Name = "Пауза между предметами", Range = {0, 2},
    Increment = 0.05, Suffix = " сек",
    CurrentValue = State.Delay, Flag = "DTEC_Delay",
    Callback = function(value) State.Delay = value end
})
SettingsTab:CreateButton({Name = "Закрыть меню", Callback = function()
    if stopCollector then stopCollector("Меню закрыто") end
    State.Closed = true
    pcall(function() Rayfield:Destroy() end)
end})

stopCollector = function(reason)
    local wasRunning = State.Running
    State.Running = false
    State.Generation = State.Generation + 1
    clearDragTarget()
    if wasRunning and State.Home and State.Motion then
        teleportHome()
        task.wait(0.25)
    end
    restoreMotion(State.Motion)
    setStatus(reason or "Остановлено")
    log(reason or "Остановлено")
end

env.DTEC_Cleanup = function()
    State.Closed = true
    State.Running = false
    State.Generation = State.Generation + 1
    pcall(restoreMotion, State.Motion)
    pcall(function() Rayfield:Destroy() end)
end

-- DTEC v3: продажа
State.AutoSell = true
State.SellPoint = nil
State.LastSellPicked = nil

local function textLooksLikeSell(text)
    text = tostring(text or "")
    return text:lower():find("sell", 1, true) ~= nil
        or text:find("прод", 1, true) ~= nil
        or text:find("Прод", 1, true) ~= nil
        or text:find("ПРОД", 1, true) ~= nil
end

local function instancePosition(instance)
    if not instance then return nil end
    if instance:IsA("Attachment") then return instance.WorldPosition end
    return getItemPosition(instance)
end

local function promptLooksLikeSell(prompt)
    if textLooksLikeSell(prompt.ActionText) or textLooksLikeSell(prompt.ObjectText)
        or textLooksLikeSell(prompt.Name) then
        return true
    end
    local current = prompt.Parent
    for _ = 1, 5 do
        if not current or current == Workspace then break end
        if textLooksLikeSell(current.Name) then return true end
        current = current.Parent
    end
    return false
end

local function collectSellPrompts()
    local list, seen = {}, {}
    local itemsFolder = Workspace:FindFirstChild("Items")
    local function add(prompt)
        if prompt and not seen[prompt] and prompt:IsA("ProximityPrompt")
            and not (itemsFolder and prompt:IsDescendantOf(itemsFolder)) then
            seen[prompt] = true
            list[#list + 1] = prompt
        end
    end
    for _, descendant in ipairs(Workspace:GetDescendants()) do
        if descendant:IsA("ProximityPrompt") and promptLooksLikeSell(descendant) then
            add(descendant)
        end
    end
    local okTags, tags = pcall(function() return CollectionService:GetAllTags() end)
    if okTags then
        for _, tag in ipairs(tags) do
            if textLooksLikeSell(tag) then
                local okTagged, tagged = pcall(function() return CollectionService:GetTagged(tag) end)
                if okTagged then
                    for _, instance in ipairs(tagged) do
                        if instance:IsA("ProximityPrompt") then
                            add(instance)
                        else
                            add(instance:FindFirstChildWhichIsA("ProximityPrompt", true))
                        end
                    end
                end
            end
        end
    end
    return list
end

local function promptScore(prompt)
    local text = (tostring(prompt.ActionText) .. " " .. tostring(prompt.ObjectText) .. " " .. prompt.Name):lower()
    if text:find("all", 1, true) or text:find("все", 1, true) then return 2 end
    return 1
end

local function findNearestSellPrompt(origin)
    local best, bestPosition, bestDistance
    for _, prompt in ipairs(collectSellPrompts()) do
        local position = instancePosition(prompt.Parent)
        if position then
            local distance = (position - origin).Magnitude
            if not bestDistance or distance < bestDistance then
                best, bestPosition, bestDistance = prompt, position, distance
            end
        end
    end
    return best, bestPosition
end

local function findSellPromptNear(center, radius)
    local best, bestScore, bestDistance
    for _, prompt in ipairs(collectSellPrompts()) do
        local position = instancePosition(prompt.Parent)
        if position then
            local distance = (position - center).Magnitude
            if distance <= radius then
                local score = promptScore(prompt)
                if not best or score > bestScore or (score == bestScore and distance < bestDistance) then
                    best, bestScore, bestDistance = prompt, score, distance
                end
            end
        end
    end
    return best
end

local function describePromptsNear(position, radius)
    local names = {}
    local itemsFolder = Workspace:FindFirstChild("Items")
    for _, descendant in ipairs(Workspace:GetDescendants()) do
        if descendant:IsA("ProximityPrompt") and not (itemsFolder and descendant:IsDescendantOf(itemsFolder)) then
            local p = instancePosition(descendant.Parent)
            if p and (p - position).Magnitude <= radius then
                names[#names + 1] = (descendant.Parent and descendant.Parent.Name or "?")
                    .. "/" .. tostring(descendant.ActionText) .. "/" .. descendant.Name
                if #names >= 8 then break end
            end
        end
    end
    return #names > 0 and table.concat(names, "; ") or "ничего"
end

local function getFill(generation)
    local count = readSackCount()
    local carry
    if CarryInventoryService then
        local ok, result = pcall(function() return CarryInventoryService:GetInventory() end)
        if ok then
            local done, data = awaitResult(result, 0.8, generation)
            if done and type(data) == "table" then carry = tonumber(data.Usage) end
        end
    end
    if count == nil and carry == nil then return nil end
    return (count or 0) + (carry or 0)
end

local function pressPrompt(prompt)
    if type(fireproximityprompt) ~= "function" then return false end
    pcall(function() prompt.HoldDuration = 0 end)
    return (pcall(function() fireproximityprompt(prompt) end))
end

local function interactModel(prompt)
    if not InteractionService then return false end
    local target = prompt:FindFirstAncestorOfClass("Model") or prompt.Parent
    local ok, reply = pcall(function() return InteractionService:Interact(target) end)
    if ok then awaitResult(reply, 1.2, State.Generation) end
    return ok
end

local function clickDetector(prompt)
    if type(fireclickdetector) ~= "function" then return false end
    local root = prompt:FindFirstAncestorOfClass("Model") or prompt.Parent
    local detector = root and root:FindFirstChildWhichIsA("ClickDetector", true)
    if not detector then return false end
    return (pcall(function() fireclickdetector(detector) end))
end

local function waitFreed(beforeFill, generation)
    local deadline = os.clock() + 2.5
    while State.Running and State.Generation == generation and os.clock() < deadline do
        task.wait(0.25)
        local fill = getFill(generation)
        if fill == nil then return true end -- счётчик не читается, проверить нельзя
        if beforeFill and fill < beforeFill then return true end
    end
    return false
end

-- Если продавец берёт по одному предмету, жмём ещё, пока инвентарь не опустеет
local function drain(method, prompt, generation)
    local last = getFill(generation)
    for _ = 1, 25 do
        if not (State.Running and State.Generation == generation) then return end
        if not last or last <= 0 then return end
        pcall(method, prompt)
        task.wait(0.5)
        local now = getFill(generation)
        if not now or now >= last then return end
        last = now
    end
end

local function sellEverything(generation)
    local _, _, root = getCharacter()
    if not root then return false, "Персонаж не готов" end

    local beforeFill = getFill(generation)
    local target
    if State.SellPoint then
        target = State.SellPoint.Position
    else
        local prompt, position = findNearestSellPrompt(root.Position)
        if not prompt or not position then
            return false, "место продажи не найдено (стань у продавца и нажми «Запомнить точку продажи»)"
        end
        target = position + Vector3.new(0, 3, 0)
    end

    pcall(function() LocalPlayer:RequestStreamAroundAsync(target, 1) end)
    local moved, moveError = moveTo(target, generation)
    if not moved then return false, moveError end
    task.wait(0.3)

    local prompt
    local deadline = os.clock() + 4
    while State.Running and State.Generation == generation and os.clock() < deadline do
        prompt = findSellPromptNear(target, 30)
        if prompt then break end
        task.wait(0.4)
    end
    if not State.Running or State.Generation ~= generation then return false, "Остановлено" end
    if not prompt then
        return false, "рядом нет промпта продажи · рядом есть: " .. describePromptsNear(target, 40)
    end

    local methods = {pressPrompt, interactModel, clickDetector}
    for _, method in ipairs(methods) do
        if not (State.Running and State.Generation == generation) then
            return false, "Остановлено"
        end
        if method(prompt) then
            if waitFreed(beforeFill, generation) then
                drain(method, prompt, generation)
                return true
            end
        end
    end
    return false, "продавец не принял предметы (счётчик не изменился)"
end

local function handleFull(generation)
    if not State.AutoSell then
        return "Инвентарь полон · вернулся на точку старта. Освободи место и нажми START"
    end
    if State.LastSellPicked ~= nil and State.LastSellPicked == State.Picked then
        return "Инвентарь снова полон сразу после продажи, ничего не подобрано. Остановлено"
    end
    setStatus("Инвентарь полон · иду продавать")
    local sold, reason = sellEverything(generation)
    if not State.Running or State.Generation ~= generation then return "Остановлено" end
    if not sold then
        return "Инвентарь полон, продать не удалось: " .. tostring(reason)
    end
    State.LastSellPicked = State.Picked
    log("Продано · возвращаюсь на точку фарма")
    teleportHome()
    task.wait(0.3)
    return nil
end

MainTab:CreateToggle({
    Name = "Авто-продажа при полном инвентаре",
    CurrentValue = true, Flag = "DTEC_AutoSell",
    Callback = function(value) State.AutoSell = value end
})
MainTab:CreateButton({Name = "Запомнить точку продажи (стой у продавца)", Callback = function()
    if State.Running then
        log("Останови фарм перед сохранением точки продажи")
        return
    end
    local _, _, root = getCharacter()
    if not root then log("Персонаж не готов") return end
    State.SellPoint = root.CFrame
    log("Точка продажи сохранена")
    pcall(function()
        Rayfield:Notify({Title = "DTEC Bring", Content = "Точка продажи сохранена", Duration = 3})
    end)
end})
MainTab:CreateButton({Name = "Сбросить точку продажи (искать автоматически)", Callback = function()
    State.SellPoint = nil
    log("Точка продажи сброшена")
end})
MainTab:CreateButton({Name = "Скан продажи (результат во вкладке Логи)", Callback = function()
    task.spawn(function()
        pcall(bindServices)
        local _, _, root = getCharacter()
        local lines = {}
        local prompts = collectSellPrompts()
        lines[#lines + 1] = "Промптов продажи: " .. tostring(#prompts)
            .. " | точка: " .. tostring(State.SellPoint ~= nil)
        for index, prompt in ipairs(prompts) do
            if index > 6 then break end
            local position = instancePosition(prompt.Parent)
            local distance = (root and position) and math.floor((root.Position - position).Magnitude) or -1
            lines[#lines + 1] = prompt:GetFullName() .. " [" .. tostring(prompt.ActionText) .. "] " .. tostring(distance) .. " studs"
        end
        local found = {}
        pcall(function()
            for label, service in pairs({
                ToolService = ToolService,
                InteractionService = InteractionService,
                CarryInventoryService = CarryInventoryService,
            }) do
                if type(service) == "table" then
                    for key in pairs(service) do
                        if type(key) == "string" and key:lower():find("sell", 1, true) then
                            found[#found + 1] = label .. "." .. key
                        end
                    end
                end
            end
        end)
        lines[#lines + 1] = "Методы sell: " .. (#found > 0 and table.concat(found, ", ") or "нет")
        for _, line in ipairs(lines) do warn("[DTEC Scan] " .. line) end
        log(table.concat(lines, "\n"))
    end)
end})

-- DTEC v2: проверка подбора, повтор попыток, возврат на точку при полном инвентаре
local function reasonIsFull(reason)
    return tostring(reason or ""):find("заполнен", 1, true) ~= nil
end

local function bagIsFull()
    local count, capacity = readSackCount()
    return count ~= nil and capacity ~= nil and capacity > 0 and count >= capacity
end

local function itemOnGround(item)
    if not itemStillInWorld(item) then return false end
    local character = LocalPlayer.Character
    if character and item:IsDescendantOf(character) then return false end
    return true
end

local function verifyCollected(item, beforeCount, generation)
    local deadline = os.clock() + 1.2
    while State.Running and State.Generation == generation and os.clock() < deadline do
        if not itemOnGround(item) then return true end
        local now = readSackCount()
        if beforeCount and now and now > beforeCount then return true end
        task.wait(0.06)
    end
    return not itemOnGround(item)
end

local function collectItem(entry, item, generation)
    local inventoryCollected, inventoryError = tryCarryInventory(item, generation)
    if inventoryCollected then return true end
    if not State.Running or State.Generation ~= generation then
        return false, "Остановлено"
    end

    local viaInteraction = entry.Kind == "Gear" or entry.Kind == "Shards"
    local collected, collectError
    if viaInteraction then
        collected, collectError = collectWithInteraction(item, generation)
    else
        collected, collectError = collectWithBag(item, generation)
    end
    if collected then return true end

    local text = tostring(inventoryError or "") .. " | " .. tostring(collectError or "нет подтверждения")
    local full
    if viaInteraction then
        full = reasonIsFull(inventoryError)
    else
        full = reasonIsFull(collectError) or bagIsFull()
    end
    return false, text, full
end

-- Возвращает: "ok" | "gone" | "full" | "stopped" | "fail", причина
local function processItem(entry, generation)
    local item = entry.Item
    if not itemOnGround(item) then return "gone" end
    if isShopItem(item) then return "fail", "Пропуск магазина" end

    local ok, status, reason = pcall(function()
        local lastReason = "нет подтверждения"
        for attempt = 1, 3 do
            if not State.Running or State.Generation ~= generation then
                return "stopped", "Остановлено"
            end
            if not itemOnGround(item) then
                if attempt > 1 then return "ok" end
                return "gone"
            end

            local position = getItemPosition(item) or entry.Position
            if not position then return "fail", "Не удалось получить координаты" end

            pcall(function()
                LocalPlayer:RequestStreamAroundAsync(position, 0.5)
            end)

            local moved, moveError = moveTo(position + Vector3.new(0, 3, 0), generation)
            if moved then
                task.wait(0.12)
                local beforeCount = readSackCount()
                local collected, collectError, full = collectItem(entry, item, generation)
                if collected then
                    -- К следующему предмету идём только после проверки, что этот собран
                    if verifyCollected(item, beforeCount, generation) then
                        return "ok"
                    end
                    lastReason = "Подбор не подтвердился проверкой"
                else
                    lastReason = tostring(collectError or "нет подтверждения")
                    if full then return "full", lastReason end
                end
            else
                lastReason = tostring(moveError or "Не удалось телепортироваться")
            end
            task.wait(0.25)
        end
        return "fail", lastReason
    end)

    if not ok then return "fail", tostring(status) end
    return status, reason
end

startCollector = function()
    if State.Running then return end

    -- Точка возврата = место, где нажали START
    local _, _, startRoot = getCharacter()
    if not startRoot then
        setStatus("Персонаж не готов")
        log("Персонаж не готов, нажми START ещё раз")
        return
    end
    State.Home = startRoot.CFrame

    State.Generation = State.Generation + 1
    local generation = State.Generation
    State.Running = true
    log("Точка возврата сохранена · подключение игровых сервисов...")
    setStatus("Подключение ToolService и InteractionService")

    task.spawn(function()
        local bound, bindError = bindServices()
        if not bound then
            State.Running = false
            setStatus("Ошибка подключения сервисов")
            log(bindError)
            return
        end
        if not State.Running or State.Generation ~= generation then return end

        local bag = getBag()
        local sack, capacity = readSackCount()
        local _, _, root = getCharacter()
        local _, itemCount = scanItems()
        log("Сервисы OK | Items: " .. tostring(itemCount) .. " | мешок: " .. tostring(bag ~= nil)
            .. " | CarryInventory: " .. tostring(CarryInventoryService ~= nil)
            .. " | ToolController: " .. tostring(ToolController ~= nil)
            .. " | счётчик: " .. (sack and (tostring(sack) .. "/" .. tostring(capacity)) or "не найден")
            .. " | позиция: " .. tostring(root ~= nil))

        local motion, motionError = ensureMotion()
        if not motion then
            State.Running = false
            setStatus("Персонаж не готов")
            log(motionError)
            return
        end

        local stopReason
        local okRun, runError = pcall(function()
            while State.Running and State.Generation == generation and not State.Closed do
                if not ensureMotion() then
                    setStatus("Жду персонажа...")
                    task.wait(1)
                else
                    local entries, totalItems = scanItems()
                    if #entries == 0 then
                        setStatus("Нет подходящих предметов · объектов в Items: " .. tostring(totalItems))
                        task.wait(0.8)
                    else
                        local entry = entries[1]
                        local label = categoryTitles[entry.Kind] or entry.Kind
                        setStatus("Подбор: " .. label .. " · " .. tostring(entry.Item.Name))

                        local result, reason = processItem(entry, generation)
                        if result == "ok" then
                            State.Picked = State.Picked + 1
                            State.Processed[entry.Item] = true
                            refreshStats()
                            log("Подобрано: " .. tostring(entry.Item.Name))
                        elseif result == "gone" then
                            State.Processed[entry.Item] = true
                        elseif result == "full" then
                            log("Полный инвентарь: " .. tostring(reason))
                            local sellMessage = handleFull(generation)
                            if sellMessage then
                                stopReason = sellMessage
                                break
                            end
                        elseif result == "stopped" then
                            -- цикл завершится по условию while
                        else
                            State.Failed = State.Failed + 1
                            State.RetryAt[entry.Item] = os.clock() + 8
                            refreshStats()
                            log("Не собрано: " .. tostring(entry.Item.Name) .. " | " .. tostring(reason or "нет подтверждения"))
                        end

                        local deadline = os.clock() + State.Delay
                        while State.Running and State.Generation == generation and os.clock() < deadline do
                            task.wait(0.03)
                        end
                    end
                end
            end
        end)
        if not okRun then
            stopReason = "Ошибка цикла: " .. tostring(runError)
        end

        -- Цикл закончился сам (полный инвентарь / ошибка), а не кнопкой STOP
        if State.Generation == generation then
            State.Running = false
            State.Generation = State.Generation + 1
            local endGeneration = State.Generation
            teleportHome()
            task.wait(0.25)
            if State.Generation == endGeneration then
                restoreMotion(State.Motion)
                clearDragTarget()
            end
        end
        if stopReason then
            setStatus(stopReason)
            log(stopReason)
        end
    end)
end

Rayfield:Notify({Title = "DTEC Bring", Content = "Rayfield меню загружено", Duration = 4})
log("Загружено | PlaceId " .. tostring(game.PlaceId) .. " | Нажми START")
