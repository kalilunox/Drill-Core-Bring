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
        State.LogLabel.Text = tostring(message)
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
    return tostring(value or ""):lower():gsub("[^%w]", "")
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

    if category == "ore" or category == "bar" or name:find("ore", 1, true) then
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
    State.Motion = snapshot
    return snapshot
end

local function restoreMotion(snapshot)
    snapshot = snapshot or State.Motion
    if not snapshot then return end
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

local function moveTo(position, generation)
    local character, humanoid, root = getCharacter()
    if not character or not root then return false, "Персонаж не готов" end

    local delta = position - root.Position
    local distance = delta.Magnitude
    local timeout = math.min(30, distance / math.max(100, State.Speed) + 5)
    local deadline = os.clock() + timeout

    while State.Running and State.Generation == generation and distance > 3 and os.clock() < deadline do
        if LocalPlayer.Character ~= character or not root.Parent then
            return false, "Персонаж сменился во время перемещения"
        end
        delta = position - root.Position
        distance = delta.Magnitude
        if distance <= 3 then break end
        local step = math.min(distance, math.max(100, State.Speed) * 0.05)
        local nextPosition = root.Position + delta.Unit * step
        pcall(function()
            root.CFrame = CFrame.lookAt(nextPosition, position)
            root.AssemblyLinearVelocity = Vector3.zero
            root.AssemblyAngularVelocity = Vector3.zero
        end)
        task.wait(0.05)
    end

    if not State.Running or State.Generation ~= generation then
        return false, "Остановлено"
    end
    return distance <= 6, distance <= 6 and nil or "Не удалось дойти до предмета"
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

-- UI
local gui = Instance.new("ScreenGui")
gui.Name = "DTEC_BringCollector"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.DisplayOrder = 9999
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = playerGui

local function make(className, parent, properties)
    local object = Instance.new(className)
    for key, value in pairs(properties or {}) do
        object[key] = value
    end
    object.Parent = parent
    return object
end

local main = make("Frame", gui, {
    Name = "Main",
    AnchorPoint = Vector2.new(0.5, 0.5),
    Position = UDim2.fromScale(0.5, 0.5),
    Size = UDim2.fromOffset(320, 495),
    BackgroundColor3 = Color3.fromRGB(18, 24, 31),
    BorderSizePixel = 0,
    Active = true,
})
make("UICorner", main, {CornerRadius = UDim.new(0, 10)})
make("UIStroke", main, {Color = Color3.fromRGB(58, 76, 91), Thickness = 1})

local camera = Workspace.CurrentCamera
local scale = make("UIScale", main, {Scale = 1})
if camera then
    scale.Scale = math.clamp(camera.ViewportSize.X / 390, 0.78, 1)
end

local header = make("Frame", main, {
    Name = "Header",
    Size = UDim2.new(1, 0, 0, 42),
    BackgroundColor3 = Color3.fromRGB(29, 42, 54),
    BorderSizePixel = 0,
    Active = true,
})
make("UICorner", header, {CornerRadius = UDim.new(0, 10)})
local title = make("TextLabel", header, {
    Size = UDim2.new(1, -64, 1, 0),
    Position = UDim2.fromOffset(12, 0),
    BackgroundTransparency = 1,
    Text = "DTEC  |  BRING & COLLECT",
    TextColor3 = Color3.fromRGB(230, 239, 247),
    TextSize = 14,
    Font = Enum.Font.GothamBold,
    TextXAlignment = Enum.TextXAlignment.Left,
})

local closeButton = make("TextButton", header, {
    Size = UDim2.fromOffset(34, 30),
    Position = UDim2.new(1, -40, 0, 6),
    BackgroundColor3 = Color3.fromRGB(150, 57, 57),
    Text = "×",
    TextColor3 = Color3.new(1, 1, 1),
    TextSize = 22,
    Font = Enum.Font.GothamBold,
    BorderSizePixel = 0,
})
make("UICorner", closeButton, {CornerRadius = UDim.new(0, 7)})

-- Touch / mouse drag for the header.
do
    local dragging = false
    local dragStart, startPosition
    header.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragStart = input.Position
            startPosition = main.Position
            input.Changed:Connect(function()
                if input.UserInputState == Enum.UserInputState.End then
                    dragging = false
                end
            end)
        end
    end)
    UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement
            or input.UserInputType == Enum.UserInputType.Touch) then
            local delta = input.Position - dragStart
            main.Position = UDim2.new(startPosition.X.Scale, startPosition.X.Offset + delta.X,
                startPosition.Y.Scale, startPosition.Y.Offset + delta.Y)
        end
    end)
end

local statusLabel = make("TextLabel", main, {
    Position = UDim2.fromOffset(10, 48),
    Size = UDim2.new(1, -20, 0, 38),
    BackgroundColor3 = Color3.fromRGB(27, 38, 48),
    Text = "Готово к запуску",
    TextColor3 = Color3.fromRGB(210, 224, 235),
    TextSize = 12,
    Font = Enum.Font.Gotham,
    TextWrapped = true,
    BorderSizePixel = 0,
})
make("UICorner", statusLabel, {CornerRadius = UDim.new(0, 6)})

local function setStatus(message)
    statusLabel.Text = tostring(message)
end

local settingsFrame = make("Frame", main, {
    Position = UDim2.fromOffset(10, 92),
    Size = UDim2.new(1, -20, 0, 68),
    BackgroundTransparency = 1,
})

local function makeSmallButton(parent, x, y, text, callback)
    local button = make("TextButton", parent, {
        Position = UDim2.fromOffset(x, y),
        Size = UDim2.fromOffset(42, 27),
        BackgroundColor3 = Color3.fromRGB(44, 61, 76),
        Text = text,
        TextColor3 = Color3.fromRGB(235, 242, 248),
        TextSize = 14,
        Font = Enum.Font.GothamBold,
        BorderSizePixel = 0,
    })
    make("UICorner", button, {CornerRadius = UDim.new(0, 5)})
    button.Activated:Connect(callback)
    return button
end

local speedLabel = make("TextLabel", settingsFrame, {
    Position = UDim2.fromOffset(2, 0),
    Size = UDim2.fromOffset(68, 27),
    BackgroundTransparency = 1,
    Text = "Скорость",
    TextColor3 = Color3.fromRGB(165, 184, 199),
    TextSize = 11,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
})
local speedValue = make("TextLabel", settingsFrame, {
    Position = UDim2.fromOffset(167, 0),
    Size = UDim2.fromOffset(62, 27),
    BackgroundTransparency = 1,
    Text = tostring(State.Speed),
    TextColor3 = Color3.fromRGB(235, 242, 248),
    TextSize = 12,
    Font = Enum.Font.GothamBold,
})
makeSmallButton(settingsFrame, 112, 0, "−", function()
    State.Speed = math.max(100, State.Speed - 100)
    speedValue.Text = tostring(State.Speed)
end)
makeSmallButton(settingsFrame, 242, 0, "+", function()
    State.Speed = math.min(1500, State.Speed + 100)
    speedValue.Text = tostring(State.Speed)
end)

local delayLabel = make("TextLabel", settingsFrame, {
    Position = UDim2.fromOffset(2, 36),
    Size = UDim2.fromOffset(68, 27),
    BackgroundTransparency = 1,
    Text = "Пауза",
    TextColor3 = Color3.fromRGB(165, 184, 199),
    TextSize = 11,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
})
local delayValue = make("TextLabel", settingsFrame, {
    Position = UDim2.fromOffset(167, 36),
    Size = UDim2.fromOffset(62, 27),
    BackgroundTransparency = 1,
    Text = string.format("%.2fs", State.Delay),
    TextColor3 = Color3.fromRGB(235, 242, 248),
    TextSize = 12,
    Font = Enum.Font.GothamBold,
})
makeSmallButton(settingsFrame, 112, 36, "−", function()
    State.Delay = math.max(0, State.Delay - 0.05)
    delayValue.Text = string.format("%.2fs", State.Delay)
end)
makeSmallButton(settingsFrame, 242, 36, "+", function()
    State.Delay = math.min(2, State.Delay + 0.05)
    delayValue.Text = string.format("%.2fs", State.Delay)
end)

local categoriesLabel = make("TextLabel", main, {
    Position = UDim2.fromOffset(12, 164),
    Size = UDim2.new(1, -24, 0, 22),
    BackgroundTransparency = 1,
    Text = "ФИЛЬТРЫ ПРЕДМЕТОВ",
    TextColor3 = Color3.fromRGB(165, 184, 199),
    TextSize = 11,
    Font = Enum.Font.GothamBold,
    TextXAlignment = Enum.TextXAlignment.Left,
})

local categoryFrame = make("Frame", main, {
    Position = UDim2.fromOffset(10, 188),
    Size = UDim2.new(1, -20, 0, 126),
    BackgroundColor3 = Color3.fromRGB(24, 34, 44),
    BorderSizePixel = 0,
})
make("UICorner", categoryFrame, {CornerRadius = UDim.new(0, 6)})

local categoryButtons = {}
local categoryNames = {"Shards", "Gear", "Valuables", "Ores", "Scrap", "Consumables", "Other", "Corpses", "Bounties"}
local categoryTitles = {
    Shards = "Осколки", Gear = "Снаряжение", Valuables = "Ценности", Ores = "Руды",
    Scrap = "Металлолом", Consumables = "Расходники", Other = "Прочее",
    Corpses = "Трупы", Bounties = "Награды",
}

local function refreshCategoryButton(name)
    local button = categoryButtons[name]
    if not button then return end
    local active = State.Categories[name]
    button.Text = (active and "✓ " or "○ ") .. categoryTitles[name]
    button.BackgroundColor3 = active and Color3.fromRGB(40, 91, 77) or Color3.fromRGB(43, 55, 67)
end

for index, name in ipairs(categoryNames) do
    local col = (index - 1) % 2
    local row = math.floor((index - 1) / 2)
    local button = make("TextButton", categoryFrame, {
        Position = UDim2.fromOffset(7 + col * 149, 7 + row * 37),
        Size = UDim2.fromOffset(142, 31),
        BackgroundColor3 = Color3.fromRGB(43, 55, 67),
        Text = "",
        TextColor3 = Color3.fromRGB(235, 242, 248),
        TextSize = 11,
        Font = Enum.Font.GothamMedium,
        BorderSizePixel = 0,
    })
    make("UICorner", button, {CornerRadius = UDim.new(0, 5)})
    categoryButtons[name] = button
    refreshCategoryButton(name)
    button.Activated:Connect(function()
        State.Categories[name] = not State.Categories[name]
        refreshCategoryButton(name)
    end)
end

local startButton = make("TextButton", main, {
    Position = UDim2.fromOffset(10, 322),
    Size = UDim2.new(0.5, -15, 0, 38),
    BackgroundColor3 = Color3.fromRGB(39, 130, 89),
    Text = "START",
    TextColor3 = Color3.new(1, 1, 1),
    TextSize = 14,
    Font = Enum.Font.GothamBold,
    BorderSizePixel = 0,
})
make("UICorner", startButton, {CornerRadius = UDim.new(0, 6)})

local stopButton = make("TextButton", main, {
    Position = UDim2.new(0.5, 5, 0, 322),
    Size = UDim2.new(0.5, -15, 0, 38),
    BackgroundColor3 = Color3.fromRGB(145, 57, 57),
    Text = "STOP",
    TextColor3 = Color3.new(1, 1, 1),
    TextSize = 14,
    Font = Enum.Font.GothamBold,
    BorderSizePixel = 0,
})
make("UICorner", stopButton, {CornerRadius = UDim.new(0, 6)})

local statsLabel = make("TextLabel", main, {
    Position = UDim2.fromOffset(12, 366),
    Size = UDim2.new(1, -24, 0, 22),
    BackgroundTransparency = 1,
    Text = "Поднято: 0  |  Ошибок: 0",
    TextColor3 = Color3.fromRGB(190, 207, 220),
    TextSize = 11,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
})

local logLabel = make("TextLabel", main, {
    Position = UDim2.fromOffset(10, 390),
    Size = UDim2.new(1, -20, 0, 92),
    BackgroundColor3 = Color3.fromRGB(24, 34, 44),
    Text = "Ожидание запуска",
    TextColor3 = Color3.fromRGB(165, 184, 199),
    TextSize = 10,
    Font = Enum.Font.Code,
    TextWrapped = true,
    TextYAlignment = Enum.TextYAlignment.Top,
    BorderSizePixel = 0,
})
make("UICorner", logLabel, {CornerRadius = UDim.new(0, 6)})
State.LogLabel = logLabel

local function refreshStats()
    statsLabel.Text = "Поднято: " .. tostring(State.Picked) .. "  |  Ошибок: " .. tostring(State.Failed)
end

local function stopCollector(reason)
    State.Running = false
    State.Generation = State.Generation + 1
    clearDragTarget()
    restoreMotion(State.Motion)
    setStatus(reason or "Остановлено")
    log(reason or "Остановлено")
end

local function processItem(entry, generation)
    local item = entry.Item
    if not itemStillInWorld(item) then return true end
    if isShopItem(item) then
        return false, "Пропуск магазина"
    end

    local motion, motionError = beginMotion()
    if not motion then return false, motionError end

    local ok, success, reason = pcall(function()
        local position = getItemPosition(item) or entry.Position
        if not position then return false, "Не удалось получить координаты" end

        pcall(function()
            LocalPlayer:RequestStreamAroundAsync(position, 0.5)
        end)

        local moved, moveError = moveTo(position + Vector3.new(0, 3, 0), generation)
        if not moved then return false, moveError end
        task.wait(0.12)
        if not State.Running or State.Generation ~= generation then return false, "Остановлено" end

        -- Some world drops are handled by CarryInventoryService, while sack
        -- loot is handled by the active Sack tool. Try the inventory service
        -- first; it returns false for objects that belong in the sack instead.
        local inventoryCollected, inventoryError = tryCarryInventory(item, generation)
        if inventoryCollected then return true end
        if not State.Running or State.Generation ~= generation then
            return false, "Остановлено"
        end

        if entry.Kind == "Gear" or entry.Kind == "Shards" then
            local collected, collectError = collectWithInteraction(item, generation)
            if collected then return true end
            return false, tostring(inventoryError or "") .. " | " .. tostring(collectError or "Interact не подтвердил подбор")
        end

        local collected, collectError = collectWithBag(item, generation)
        if collected then return true end
        return false, tostring(inventoryError or "") .. " | " .. tostring(collectError or "Мешок не подтвердил подбор")
    end)

    restoreMotion(motion)
    clearDragTarget()

    if not ok then return false, tostring(success) end
    return success == true, reason
end

local function startCollector()
    if State.Running then return end
    State.Generation = State.Generation + 1
    local generation = State.Generation
    State.Running = true
    log("Подключение игровых сервисов...")
    setStatus("Подключение ToolService и InteractionService")

    task.spawn(function()
        local bound, bindError = bindServices()
        if not bound then
            State.Running = false
            setStatus("Ошибка подключения сервисов")
            log(bindError)
            return
        end

        local bag = getBag()
        local sack, capacity = readSackCount()
        local _, _, root = getCharacter()
        local _, itemCount = scanItems()
        log("Сервисы OK | Items: " .. tostring(itemCount) .. " | мешок: " .. tostring(bag ~= nil)
            .. " | CarryInventory: " .. tostring(CarryInventoryService ~= nil)
            .. " | ToolController: " .. tostring(ToolController ~= nil)
            .. " | счётчик: " .. (sack and (tostring(sack) .. "/" .. tostring(capacity)) or "не найден")
            .. " | позиция: " .. tostring(root ~= nil))

        if not root then
            State.Running = false
            setStatus("Персонаж не готов")
            return
        end

        while State.Running and State.Generation == generation and not State.Closed do
            local entries, totalItems = scanItems()
            if #entries == 0 then
                setStatus("Нет подходящих предметов · объектов в Items: " .. tostring(totalItems))
                task.wait(0.8)
            else
                local entry = entries[1]
                local label = categoryTitles[entry.Kind] or entry.Kind
                setStatus("Подбор: " .. label .. " · " .. tostring(entry.Item.Name))

                local collected, reason = processItem(entry, generation)
                if collected then
                    State.Picked = State.Picked + 1
                    State.Processed[entry.Item] = true
                    refreshStats()
                    log("Подобрано: " .. tostring(entry.Item.Name))
                else
                    State.Failed = State.Failed + 1
                    State.RetryAt[entry.Item] = os.clock() + 8
                    refreshStats()
                    log("Не собрано: " .. tostring(entry.Item.Name) .. " | " .. tostring(reason or "нет подтверждения"))
                end

                local waitTime = State.Delay
                local deadline = os.clock() + waitTime
                while State.Running and State.Generation == generation and os.clock() < deadline do
                    task.wait(0.03)
                end
            end
        end
    end)
end

startButton.Activated:Connect(startCollector)
stopButton.Activated:Connect(function()
    stopCollector("Остановлено пользователем")
end)
closeButton.Activated:Connect(function()
    stopCollector("Меню закрыто")
    State.Closed = true
    if gui and gui.Parent then gui:Destroy() end
end)

gui.Destroying:Connect(function()
    State.Closed = true
    State.Running = false
    State.Generation = State.Generation + 1
    clearDragTarget()
    restoreMotion(State.Motion)
end)

log("Загружено | PlaceId " .. tostring(game.PlaceId) .. " | Нажми START")
