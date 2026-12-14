local Players = game:GetService("Players")
local CoreGui = game:GetService("CoreGui")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer

-- Cleanup previous instance
if CoreGui:FindFirstChild("PartInspector") then
    CoreGui.PartInspector:Destroy()
end
if workspace:FindFirstChild("PartInspectorVisuals") then
    workspace.PartInspectorVisuals:Destroy()
end

-- ==========================================
-- VISUALS
-- ==========================================
local visualFolder = Instance.new("Folder")
visualFolder.Name = "PartInspectorVisuals"
visualFolder.Parent = workspace

local highlight = Instance.new("SelectionBox")
highlight.Color3 = Color3.fromRGB(80, 200, 255)
highlight.LineThickness = 0.04
highlight.SurfaceTransparency = 0.8
highlight.SurfaceColor3 = Color3.fromRGB(80, 200, 255)
highlight.Parent = visualFolder

-- ==========================================
-- GUI
-- ==========================================
local screenGui = Instance.new("ScreenGui")
screenGui.Name = "PartInspector"
screenGui.ResetOnSpawn = false
screenGui.IgnoreGuiInset = true
screenGui.Parent = CoreGui

local frame = Instance.new("Frame")
frame.Size = UDim2.new(0, 300, 0, 270)
frame.Position = UDim2.new(0.75, 0, 0.2, 0)
frame.BackgroundColor3 = Color3.fromRGB(20, 22, 24)
frame.BorderSizePixel = 0
frame.Parent = screenGui
Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 10)

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, 0, 0, 30)
title.BackgroundTransparency = 1
title.Text = "Part Inspector"
title.TextColor3 = Color3.fromRGB(255, 255, 255)
title.Font = Enum.Font.GothamBold
title.TextSize = 15
title.Parent = frame

local killBtn = Instance.new("TextButton")
killBtn.Size = UDim2.new(0, 48, 0, 20)
killBtn.Position = UDim2.new(1, -56, 0, 6)
killBtn.BackgroundColor3 = Color3.fromRGB(163, 62, 62)
killBtn.Text = "KILL"
killBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
killBtn.Font = Enum.Font.GothamBold
killBtn.TextSize = 11
killBtn.Parent = frame
Instance.new("UICorner", killBtn).CornerRadius = UDim.new(0, 5)

local modeBtn = Instance.new("TextButton")
modeBtn.Size = UDim2.new(0, 80, 0, 20)
modeBtn.Position = UDim2.new(0, 8, 0, 6)
modeBtn.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
modeBtn.Text = "Mode: Ray"
modeBtn.TextColor3 = Color3.fromRGB(200, 215, 230)
modeBtn.Font = Enum.Font.GothamSemibold
modeBtn.TextSize = 11
modeBtn.Parent = frame
Instance.new("UICorner", modeBtn).CornerRadius = UDim.new(0, 5)

local status = Instance.new("TextLabel")
status.Size = UDim2.new(1, -20, 0, 18)
status.Position = UDim2.new(0, 10, 0, 28)
status.BackgroundTransparency = 1
status.Text = "Status: Scanning"
status.TextColor3 = Color3.fromRGB(100, 200, 100)
status.Font = Enum.Font.Gotham
status.TextSize = 12
status.TextXAlignment = Enum.TextXAlignment.Left
status.Parent = frame

local info = Instance.new("TextLabel")
info.Size = UDim2.new(1, -20, 0, 170)
info.Position = UDim2.new(0, 10, 0, 50)
info.BackgroundTransparency = 1
info.Text = "No part under cursor"
info.TextColor3 = Color3.fromRGB(210, 215, 220)
info.Font = Enum.Font.Code
info.TextSize = 12
info.TextXAlignment = Enum.TextXAlignment.Left
info.TextYAlignment = Enum.TextYAlignment.Top
info.TextWrapped = true
info.Parent = frame

local legend = Instance.new("TextLabel")
legend.Size = UDim2.new(1, -20, 0, 45)
legend.Position = UDim2.new(0, 10, 1, -50)
legend.BackgroundTransparency = 1
legend.Text = "[Num 5] Toggle | [Num 6] Lock | [Num .] Mode\n[Num 4] Copy path | [PageUp] Log\n[Num 0] GUI snapshot | [End] KILL"
legend.TextColor3 = Color3.fromRGB(130, 140, 150)
legend.Font = Enum.Font.Gotham
legend.TextSize = 10
legend.TextXAlignment = Enum.TextXAlignment.Left
legend.TextWrapped = true
legend.Parent = frame

-- Custom drag
local conns = {}
do
    local dragging, dragStart, startPos
    table.insert(conns, frame.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then
            dragging, dragStart, startPos = true, input.Position, frame.Position
        end
    end))
    table.insert(conns, UserInputService.InputChanged:Connect(function(input)
        if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
            local d = input.Position - dragStart
            frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
        end
    end))
    table.insert(conns, UserInputService.InputEnded:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 then dragging = false end
    end))
end


-- ==========================================
-- INSTANCE LOGGER (log window)
-- ==========================================
local logBtn = Instance.new("TextButton")
logBtn.Size = UDim2.new(0, 40, 0, 20)
logBtn.Position = UDim2.new(1, -100, 0, 6)
logBtn.BackgroundColor3 = Color3.fromRGB(34, 66, 96)
logBtn.Text = "LOG"
logBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
logBtn.Font = Enum.Font.GothamBold
logBtn.TextSize = 11
logBtn.Parent = frame
Instance.new("UICorner", logBtn).CornerRadius = UDim.new(0, 5)

local logLines, logLabels, logCount = {}, {}, 0

local logWindow = Instance.new("Frame")
logWindow.Size = UDim2.new(0, 760, 0, 340)
logWindow.Position = UDim2.new(1, -780, 1, -420)
logWindow.BackgroundColor3 = Color3.fromRGB(16, 17, 19)
logWindow.BorderSizePixel = 0
logWindow.Active = true
logWindow.Draggable = true
logWindow.Visible = false
logWindow.Parent = screenGui
Instance.new("UICorner", logWindow).CornerRadius = UDim.new(0, 8)

local logTitle = Instance.new("TextLabel")
logTitle.Size = UDim2.new(1, -690, 0, 28)
logTitle.Position = UDim2.new(0, 10, 0, 0)
logTitle.BackgroundTransparency = 1
logTitle.Text = "Log [PgUp]"
logTitle.TextColor3 = Color3.fromRGB(255, 255, 255)
logTitle.Font = Enum.Font.GothamBold
logTitle.TextSize = 12
logTitle.TextXAlignment = Enum.TextXAlignment.Left
logTitle.Parent = logWindow

local function logWinButton(text, x, w, color)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, w, 0, 20)
    b.Position = UDim2.new(1, x, 0, 4)
    b.BackgroundColor3 = color
    b.Text = text
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Font = Enum.Font.GothamBold
    b.TextSize = 11
    b.Parent = logWindow
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 4)
    return b
end
local watchBtn = logWinButton("Watch: OFF", -222, 64, Color3.fromRGB(60, 60, 66))
local logSaveBtn = logWinButton("Save", -154, 46, Color3.fromRGB(34, 66, 96))
local logClearBtn = logWinButton("Clear", -104, 46, Color3.fromRGB(60, 60, 66))
local logHideBtn = logWinButton("Hide", -54, 46, Color3.fromRGB(100, 45, 45))

local logScroll = Instance.new("ScrollingFrame")
logScroll.Size = UDim2.new(1, -12, 1, -34)
logScroll.Position = UDim2.new(0, 6, 0, 28)
logScroll.BackgroundColor3 = Color3.fromRGB(10, 11, 12)
logScroll.BorderSizePixel = 0
logScroll.ScrollBarThickness = 5
logScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
logScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
logScroll.Parent = logWindow
local logLayout = Instance.new("UIListLayout")
logLayout.SortOrder = Enum.SortOrder.LayoutOrder
logLayout.Parent = logScroll

local LOG_COLORS = {
    info = Color3.fromRGB(200, 205, 210),
    ok = Color3.fromRGB(110, 230, 140),
    warn = Color3.fromRGB(255, 200, 90),
    err = Color3.fromRGB(255, 100, 100),
}

-- log("Category", "message", "info" | "ok" | "warn" | "err")
local function log(category, msg, level)
    level = level or "info"
    logCount = logCount + 1
    local line = string.format("[%s] [%s] %s", os.date("%H:%M:%S"), category, tostring(msg))
    if level == "warn" then line = line .. "  (WARN)" elseif level == "err" then line = line .. "  (ERROR)" end
    table.insert(logLines, line)
    if #logLines > 5000 then table.remove(logLines, 1) end
    if not logScroll.Parent then return end

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -8, 0, 0)
    lbl.AutomaticSize = Enum.AutomaticSize.Y
    lbl.BackgroundTransparency = 1
    lbl.Text = line
    lbl.TextColor3 = LOG_COLORS[level] or LOG_COLORS.info
    lbl.Font = Enum.Font.Code
    lbl.TextSize = 11
    lbl.TextWrapped = true
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.LayoutOrder = logCount
    lbl.Parent = logScroll
    table.insert(logLabels, lbl)
    if #logLabels > 250 then table.remove(logLabels, 1):Destroy() end

    -- Stay at the bottom unless you've scrolled up to read
    local atBottom = logScroll.CanvasPosition.Y >= logScroll.AbsoluteCanvasSize.Y - logScroll.AbsoluteWindowSize.Y - 40
    if atBottom then
        task.defer(function()
            if logScroll.Parent then logScroll.CanvasPosition = Vector2.new(0, logScroll.AbsoluteCanvasSize.Y) end
        end)
    end
end

-- Let the AIO hub (or any other script) send its process messages here
local function bridgeTables()
    local list = {_G, shared}
    if type(getgenv) == "function" then
        local ok, env = pcall(getgenv)
        if ok and type(env) == "table" then table.insert(list, env) end
    end
    return list
end
for _, env in ipairs(bridgeTables()) do
    pcall(function() rawset(env, "PartInspectorLog", log) end)
end

local function toggleLog() logWindow.Visible = not logWindow.Visible end
logBtn.MouseButton1Click:Connect(toggleLog)
logHideBtn.MouseButton1Click:Connect(function() logWindow.Visible = false end)
logClearBtn.MouseButton1Click:Connect(function()
    logLines = {}
    for _, l in ipairs(logLabels) do l:Destroy() end
    logLabels = {}
end)
logSaveBtn.MouseButton1Click:Connect(function()
    if type(writefile) ~= "function" then
        log("Logger", "Can't save: executor has no writefile", "err")
        return
    end
    local fileName = "InstanceLog_" .. os.date("%Y%m%d_%H%M%S") .. ".txt"
    local ok, err = pcall(function() writefile(fileName, table.concat(logLines, "\n")) end)
    if ok then log("Logger", "Saved to " .. fileName, "ok") else log("Logger", "Save failed: " .. tostring(err), "err") end
end)

log("Logger", "Instance Logger ready. Hub messages will appear here too.", "ok")

-- ==========================================
-- LOGIC
-- ==========================================
local enabled = true
local locked = false
local currentPart = nil

local function getPath(inst)
    local parts = {}
    while inst and inst ~= game do
        local name = inst.Name
        if name:match("^[%a_][%w_]*$") then
            table.insert(parts, 1, "." .. name)
        else
            table.insert(parts, 1, '["' .. name .. '"]')
        end
        inst = inst.Parent
    end
    local path = table.concat(parts)
    if path:sub(1, 1) == "." then path = path:sub(2) end
    return "game." .. path
end

local function fmtVec(v)
    return string.format("%.1f, %.1f, %.1f", v.X, v.Y, v.Z)
end

local deepMode = false

local function rayHit()
    local cam = workspace.CurrentCamera
    if not cam then return nil end
    local loc = UserInputService:GetMouseLocation()
    local ray = cam:ViewportPointToRay(loc.X, loc.Y)

    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    local ignore = {visualFolder}
    if player.Character then table.insert(ignore, player.Character) end
    params.FilterDescendantsInstances = ignore

    return workspace:Raycast(ray.Origin, ray.Direction * 1000, params)
end

-- Deep mode: finds parts the mouse ray can't hit (CanQuery off, like many crops)
-- by picking the part whose center is closest to the cursor on screen.
-- Every prompt in the game, kept current by events (no repeated full scans)
local promptRegistry = {}
for _, d in ipairs(workspace:GetDescendants()) do
    if d:IsA("ProximityPrompt") then promptRegistry[d] = true end
end
table.insert(conns, workspace.DescendantAdded:Connect(function(d)
    if d:IsA("ProximityPrompt") then promptRegistry[d] = true end
end))
table.insert(conns, workspace.DescendantRemoving:Connect(function(d)
    if promptRegistry[d] then promptRegistry[d] = nil end
end))

local partCache, lastCacheTime = {}, 0
local lastDeepTime, lastDeepResult = 0, nil

local function refreshCache()
    partCache = {}
    local cam = workspace.CurrentCamera
    local camPos = cam and cam.CFrame.Position or Vector3.zero
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("BasePart") and d.Size.Magnitude < 40 and (d.Position - camPos).Magnitude < 250
            and not d:IsDescendantOf(visualFolder) then
            table.insert(partCache, d)
        end
    end
    lastCacheTime = os.clock()
end

local function deepTarget()
    local now = os.clock()
    if now - lastDeepTime < 0.1 then return lastDeepResult end
    lastDeepTime = now
    if now - lastCacheTime > 5 then refreshCache() end

    local cam = workspace.CurrentCamera
    if not cam then return nil end
    local mouse = UserInputService:GetMouseLocation()
    local camPos = cam.CFrame.Position
    local char = player.Character

    -- Don't pick things behind the solid surface under the cursor
    local hit = rayHit()
    local maxDepth = hit and ((hit.Position - camPos).Magnitude + 6) or 400

    local best, bestScore = nil, math.huge
    for _, part in ipairs(partCache) do
        if part.Parent and part.Transparency < 1
            and part.Size.Magnitude < 40 -- skip floors / big terrain pieces
            and not (char and part:IsDescendantOf(char)) then
            local depth = (part.Position - camPos).Magnitude
            if depth < maxDepth then
                local sp, onScreen = cam:WorldToViewportPoint(part.Position)
                if onScreen then
                    local dist = (Vector2.new(sp.X, sp.Y) - mouse).Magnitude
                    if dist < 45 then
                        local score = dist + depth * 0.05
                        if score < bestScore then best, bestScore = part, score end
                    end
                end
            end
        end
    end

    lastDeepResult = best or (hit and hit.Instance)
    return lastDeepResult
end

local function getTarget()
    if deepMode then return deepTarget() end
    local result = rayHit()
    return result and result.Instance or nil
end

-- Prompts can live outside the plant model, so also search nearby
local promptCache, lastPromptScan = {}, 0
local function findPromptNear(pos, radius)
    local best, bestDist = nil, radius
    for pr in pairs(promptRegistry) do
        local p = pr.Parent
        local ppos = nil
        if p then
            if p:IsA("Attachment") then ppos = p.WorldPosition
            elseif p:IsA("BasePart") then ppos = p.Position
            elseif p:IsA("Model") then ppos = p:GetPivot().Position end
        end
        if ppos then
            local d = (ppos - pos).Magnitude
            if d < bestDist then best, bestDist = pr, d end
        end
    end
    return best
end

local function describe(part)
    if not part or not part.Parent then
        return "No part under cursor"
    end
    local lines = {
        "Name:     " .. part.Name,
        "Class:    " .. part.ClassName,
        "Parent:   " .. part.Parent.Name,
        "Position: " .. fmtVec(part.Position),
        "Size:     " .. fmtVec(part.Size),
        "Material: " .. tostring(part.Material):gsub("Enum.Material.", ""),
        "Color:    " .. string.format("%d, %d, %d", part.Color.R * 255, part.Color.G * 255, part.Color.B * 255),
        "Anchored: " .. tostring(part.Anchored) .. " | CanCollide: " .. tostring(part.CanCollide),
    }
    if not part.CanQuery then
        table.insert(lines, "CanQuery: false (mouse ray skips this)")
    end
    local model = part:FindFirstAncestorOfClass("Model")
    if model then
        table.insert(lines, "Model:    " .. model.Name)
    end
    -- Interaction prompt (e.g. "Harvest [E]") on this object
    local prompt = (model or part):FindFirstChildWhichIsA("ProximityPrompt", true)
        or findPromptNear(part.Position, 6)
    if prompt then
        table.insert(lines, string.format("Prompt:   %s - %s [%s]",
            prompt.ObjectText ~= "" and prompt.ObjectText or "?",
            prompt.ActionText ~= "" and prompt.ActionText or "?",
            prompt.KeyboardKeyCode.Name))
        table.insert(lines, "PromptIn: " .. (prompt.Parent and prompt.Parent:GetFullName() or "?"))
    else
        table.insert(lines, "Prompt:   none found (custom UI?)")
    end
    return table.concat(lines, "\n")
end

local lastTick, lastShown, lastTextTime = 0, nil, 0
table.insert(conns, RunService.Heartbeat:Connect(function()
    if not enabled then return end
    local now = os.clock()
    if now - lastTick < 0.05 then return end -- 20 updates a second is plenty
    lastTick = now
    if not locked then
        currentPart = getTarget()
    end
    if currentPart and not currentPart.Parent then currentPart = nil end
    if highlight.Adornee ~= currentPart then highlight.Adornee = currentPart end
    -- Rebuild the info text only when the target changes (or twice a second)
    if currentPart ~= lastShown or now - lastTextTime > 0.5 then
        info.Text = describe(currentPart)
        lastShown, lastTextTime = currentPart, now
    end
end))

local function updateStatus()
    if not enabled then
        status.Text = "Status: Off"
        status.TextColor3 = Color3.fromRGB(150, 150, 150)
        highlight.Adornee = nil
    elseif locked then
        status.Text = "Status: LOCKED"
        status.TextColor3 = Color3.fromRGB(255, 200, 80)
    else
        status.Text = "Status: Scanning"
        status.TextColor3 = Color3.fromRGB(100, 200, 100)
    end
end

-- Kill switch: disconnect everything and remove the GUI and highlight
-- ==========================================
-- WATCH: logs what changes around the selected object
--  * things added / removed in the folder that holds it (e.g. crops planted or harvested)
--  * every interaction prompt: text changes, enabled/disabled, and when it moves
-- ==========================================
local watchConns = {}
local watching = false

local function describeInst(i)
    local pos = nil
    if i:IsA("BasePart") then
        pos = i.Position
    elseif i:IsA("Model") then
        local ok, cf = pcall(function() return i:GetPivot() end)
        if ok then pos = cf.Position end
    end
    return string.format("%s '%s'%s", i.ClassName, i.Name, pos and (" at " .. fmtVec(pos)) or "")
end

local function promptWorldPos(pr)
    local p = pr.Parent
    if not p then return nil end
    if p:IsA("Attachment") then return p.WorldPosition end
    if p:IsA("BasePart") then return p.Position end
    if p:IsA("Model") then return p:GetPivot().Position end
    return nil
end

local function stopWatch()
    for _, c in ipairs(watchConns) do c:Disconnect() end
    watchConns = {}
    if watching then log("Watch", "Stopped watching", "warn") end
    watching = false
    watchBtn.Text = "Watch: OFF"
    watchBtn.BackgroundColor3 = Color3.fromRGB(60, 60, 66)
end

local function startWatch(target)
    stopWatch()
    if not target or not target.Parent then
        log("Watch", "Point at (or lock) an object first, then press Watch", "warn")
        return
    end
    local model = target:FindFirstAncestorOfClass("Model")
    local container = (model or target).Parent
    if not container or container == game then
        log("Watch", "Can't watch that object's container", "err")
        return
    end

    watching = true
    watchBtn.Text = "Watch: ON"
    watchBtn.BackgroundColor3 = Color3.fromRGB(41, 98, 77)
    log("Watch", string.format("Watching %s (%d children) for added / removed objects",
        container:GetFullName(), #container:GetChildren()), "ok")

    -- Things placed into / taken out of the container (planting, harvesting, regrowing)
    table.insert(watchConns, container.ChildAdded:Connect(function(c)
        task.defer(function() log("Watch", "+ Added " .. describeInst(c), "ok") end)
    end))
    table.insert(watchConns, container.ChildRemoved:Connect(function(c)
        log("Watch", "- Removed " .. c.ClassName .. " '" .. c.Name .. "'", "warn")
    end))
    -- Deeper changes inside the container (e.g. a crop swapping its growth-stage model)
    table.insert(watchConns, container.DescendantAdded:Connect(function(d)
        if d:IsA("Model") and d.Parent ~= container then
            task.defer(function() log("Watch", "  + inside " .. d.Parent.Name .. ": " .. describeInst(d)) end)
        end
    end))

    -- Prompts near you: poll every 0.25s. Enable/disable changes are grouped into one line,
    -- moves are logged at most once a second per prompt.
    local PROMPT_RANGE = 80
    local prompts, state, lastScan, lastPoll = {}, {}, 0, 0
    table.insert(watchConns, RunService.Heartbeat:Connect(function()
        local now = os.clock()
        if now - lastPoll < 0.25 then return end
        lastPoll = now

        local char = player.Character
        local myRoot = char and char:FindFirstChild("HumanoidRootPart")
        if not myRoot then return end

        local enabledGroup, disabledGroup = {}, {}
        local enabledCount, disabledCount = 0, 0
        for pr in pairs(promptRegistry) do
            local pos = pr.Parent and promptWorldPos(pr)
            if pos and (pos - myRoot.Position).Magnitude <= PROMPT_RANGE then
                local text = pr.ObjectText .. " - " .. pr.ActionText
                local old = state[pr]
                if not old then
                    state[pr] = {pos = pos, text = text, enabled = pr.Enabled, lastMoveLog = 0, moves = {}, quiet = false}
                else
                    if text ~= old.text then
                        log("Prompt", string.format("Text changed: '%s' -> '%s' at %s", old.text, text, fmtVec(pos)))
                    end
                    if pr.Enabled ~= old.enabled then
                        if pr.Enabled then
                            enabledGroup[text] = (enabledGroup[text] or 0) + 1
                            enabledCount = enabledCount + 1
                        else
                            disabledGroup[text] = (disabledGroup[text] or 0) + 1
                            disabledCount = disabledCount + 1
                        end
                    end
                    if old.pos and (pos - old.pos).Magnitude > 1 and not old.quiet and now - old.lastMoveLog > 1 then
                        -- Things that wander around (pets, NPCs) get muted after a few moves
                        table.insert(old.moves, now)
                        while old.moves[1] and now - old.moves[1] > 10 do table.remove(old.moves, 1) end
                        if #old.moves >= 4 then
                            old.quiet = true
                            log("Prompt", string.format("'%s' keeps moving, no longer logging its moves", text))
                        else
                            log("Prompt", string.format("'%s' moved to %s", text, fmtVec(pos)))
                        end
                        old.lastMoveLog = now
                    end
                    old.pos, old.text, old.enabled = pos, text, pr.Enabled
                end
            end
        end

        local function summary(group)
            local parts = {}
            for text, n in pairs(group) do table.insert(parts, text .. " x" .. n) end
            table.sort(parts)
            return table.concat(parts, ", ")
        end
        if enabledCount > 0 then
            log("Prompt", string.format("%d prompt(s) ENABLED: %s", enabledCount, summary(enabledGroup)), "ok")
        end
        if disabledCount > 0 then
            log("Prompt", string.format("%d prompt(s) DISABLED: %s", disabledCount, summary(disabledGroup)), "warn")
        end
    end))
end

watchBtn.MouseButton1Click:Connect(function()
    if watching then stopWatch() else startWatch(currentPart) end
end)

-- ==========================================
-- REMOTE SPY: logs every message the game sends to the server (FireServer / InvokeServer)
-- so the farm can later send the same messages directly, with no mouse.
-- ==========================================
local spying = false
local spyHooked = false
local remoteStats = {}      -- [remote] = {times = {...}, muted = bool}
local lastRemoteCalls = {}  -- most recent calls, newest last (for Copy)

local function serialize(v, depth)
    depth = depth or 0
    local t = typeof(v)
    if t == "string" then return string.format("%q", v)
    elseif t == "number" or t == "boolean" or t == "nil" then return tostring(v)
    elseif t == "Vector3" then return string.format("Vector3.new(%.2f, %.2f, %.2f)", v.X, v.Y, v.Z)
    elseif t == "Vector2" then return string.format("Vector2.new(%.2f, %.2f)", v.X, v.Y)
    elseif t == "CFrame" then
        local p = v.Position
        return string.format("CFrame.new(%.2f, %.2f, %.2f)", p.X, p.Y, p.Z)
    elseif t == "Color3" then return string.format("Color3.new(%.3f, %.3f, %.3f)", v.R, v.G, v.B)
    elseif t == "EnumItem" then return tostring(v)
    elseif t == "Instance" then
        local ok, path = pcall(getPath, v)
        return ok and path or ("<" .. v.ClassName .. " " .. v.Name .. ">")
    elseif t == "table" then
        if depth >= 3 then return "{...}" end
        local parts, n = {}, 0
        for k, val in pairs(v) do
            n = n + 1
            if n > 25 then table.insert(parts, "...") break end
            local key = (type(k) == "string" and k:match("^[%a_][%w_]*$")) and k or ("[" .. serialize(k, depth + 1) .. "]")
            table.insert(parts, key .. " = " .. serialize(val, depth + 1))
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    return "<" .. t .. ">"
end

local function argsToString(args, n)
    local out = {}
    for i = 1, n do table.insert(out, serialize(args[i])) end
    return table.concat(out, ", ")
end

local function logRemote(remote, method, args, n, callerName)
    if not spying or not remote.Parent then return end
    -- Mute remotes that fire constantly (movement, pings) so the useful ones stand out
    local st = remoteStats[remote]
    if not st then st = {times = {}, muted = false} remoteStats[remote] = st end
    if st.muted then return end
    local now = os.clock()
    table.insert(st.times, now)
    while st.times[1] and now - st.times[1] > 2 do table.remove(st.times, 1) end
    if #st.times > 6 then
        st.muted = true
        log("Remote", "Muted '" .. remote.Name .. "' (fires constantly)", "warn")
        return
    end

    local ok, path = pcall(getPath, remote)
    path = ok and path or remote.Name
    local argText = argsToString(args, n)
    local snippet = path .. ":" .. method .. "(" .. argText .. ")"
    table.insert(lastRemoteCalls, snippet)
    if #lastRemoteCalls > 50 then table.remove(lastRemoteCalls, 1) end
    log("Remote", string.format("%s %s%s\n    args: (%s)", method, path,
        callerName and ("  [from " .. callerName .. "]") or "", argText), "ok")
end

-- Try every way this executor might allow intercepting outgoing messages:
--   1) hookmetamethod(__namecall)   2) raw metatable edit of __namecall
--   3) hookfunction on FireServer / InvokeServer
local spyRestore = {}

local function onOutgoing(self, method, ...)
    if not spying then return end
    if type(checkcaller) == "function" and checkcaller() then return end
    if typeof(self) ~= "Instance" then return end
    local n = select("#", ...)
    local args = {...}
    local callerName = nil
    if type(getcallingscript) == "function" then
        local okS, scr = pcall(getcallingscript)
        if okS and scr then callerName = tostring(scr) end
    end
    task.defer(logRemote, self, method, args, n, callerName) -- never do slow work inside the hook
end

local function reportCapabilities()
    local name = "unknown"
    for _, fnName in ipairs({"identifyexecutor", "getexecutorname"}) do
        local f = rawget(getfenv(), fnName) or _G[fnName]
        if type(f) == "function" then
            local ok, r = pcall(f)
            if ok and r then name = tostring(r) break end
        end
    end
    local have = {}
    for _, fnName in ipairs({"hookmetamethod", "getnamecallmethod", "getrawmetatable", "setreadonly",
        "make_writeable", "hookfunction", "newcclosure", "checkcaller", "getconnections",
        "firesignal", "getgc", "decompile", "getscripts"}) do
        table.insert(have, fnName .. (type(getfenv()[fnName]) == "function" and " yes" or " no"))
    end
    log("Remote", "Executor: " .. name .. " | " .. table.concat(have, ", "), "warn")
end

-- Fallback when nothing can be hooked: list the game's remotes whose names look farm-related
local function listLikelyRemotes()
    local keywords = {"plant", "seed", "harvest", "crop", "farm", "garden", "sow", "tool", "use", "swing", "cut", "scythe", "action", "interact"}
    local found, all = {}, 0
    for _, root in ipairs({game:GetService("ReplicatedStorage"), workspace}) do
        for _, d in ipairs(root:GetDescendants()) do
            if d:IsA("RemoteEvent") or d:IsA("RemoteFunction") or d:IsA("UnreliableRemoteEvent") then
                all = all + 1
                local n = d.Name:lower()
                for _, k in ipairs(keywords) do
                    if n:find(k, 1, true) then
                        local ok, path = pcall(getPath, d)
                        table.insert(found, (ok and path or d.Name) .. " (" .. d.ClassName .. ")")
                        break
                    end
                end
            end
        end
    end
    log("Remote", string.format("Found %d remotes in the game; %d look farm-related:", all, #found), "warn")
    for i, line in ipairs(found) do
        if i > 40 then log("Remote", "...and more", "warn") break end
        log("Remote", "  " .. line)
    end
end

local function installSpy()
    if spyHooked then return true end
    local wrap = (type(newcclosure) == "function") and newcclosure or function(f) return f end
    local hasNamecall = type(getnamecallmethod) == "function"
    local hits = 0 -- counts every call that passes through our hook (used to prove the hook is real)

    local function namecallWorks()
        local before = hits
        pcall(function() return game:IsA("DataModel") end) -- a namecall made by us
        return hits > before
    end

    -- 1) hookmetamethod
    if hasNamecall and type(hookmetamethod) == "function" then
        local old
        local ok = pcall(function()
            old = hookmetamethod(game, "__namecall", wrap(function(self, ...)
                hits = hits + 1
                local m = getnamecallmethod()
                if m == "FireServer" or m == "InvokeServer" then onOutgoing(self, m, ...) end
                return old(self, ...)
            end))
        end)
        if ok and namecallWorks() then
            table.insert(spyRestore, function() hookmetamethod(game, "__namecall", old) end)
            spyHooked = true
            log("Remote", "Spy method: hookmetamethod (verified)", "ok")
            return true
        elseif ok and old then
            pcall(hookmetamethod, game, "__namecall", old)
        end
        log("Remote", "hookmetamethod didn't take effect", "warn")
    end

    -- 2) raw metatable edit
    if hasNamecall and type(getrawmetatable) == "function" then
        local mt, old, setRO
        local ok = pcall(function()
            mt = getrawmetatable(game)
            setRO = function(v)
                if type(setreadonly) == "function" then setreadonly(mt, v)
                elseif not v and type(make_writeable) == "function" then make_writeable(mt)
                elseif v and type(make_readonly) == "function" then make_readonly(mt) end
            end
            old = mt.__namecall
            setRO(false)
            mt.__namecall = wrap(function(self, ...)
                hits = hits + 1
                local m = getnamecallmethod()
                if m == "FireServer" or m == "InvokeServer" then onOutgoing(self, m, ...) end
                return old(self, ...)
            end)
            setRO(true)
        end)
        if ok and namecallWorks() then
            table.insert(spyRestore, function() setRO(false) mt.__namecall = old setRO(true) end)
            spyHooked = true
            log("Remote", "Spy method: raw metatable (verified)", "ok")
            return true
        elseif ok and mt and old then
            pcall(function() setRO(false) mt.__namecall = old setRO(true) end)
        end
        log("Remote", "Raw metatable edit didn't take effect (your executor gives a copy)", "warn")
    end

    -- 3) hookfunction on FireServer / InvokeServer
    if type(hookfunction) == "function" then
        local hooked = 0
        for _, spec in ipairs({{"RemoteEvent", "FireServer"}, {"RemoteFunction", "InvokeServer"}, {"UnreliableRemoteEvent", "FireServer"}}) do
            local className, method = spec[1], spec[2]
            local old
            local ok = pcall(function()
                local probe = Instance.new(className)
                old = hookfunction(probe[method], wrap(function(self, ...)
                    hits = hits + 1
                    onOutgoing(self, method, ...)
                    return old(self, ...)
                end))
                probe:Destroy()
            end)
            if ok and old then
                -- prove it: call FireServer on an unparented test remote (sends nothing)
                local before = hits
                pcall(function()
                    local test = Instance.new(className)
                    if method == "FireServer" then test:FireServer() end
                    test:Destroy()
                end)
                if method ~= "FireServer" or hits > before then
                    hooked = hooked + 1
                    table.insert(spyRestore, function() pcall(hookfunction, Instance.new(className)[method], old) end)
                else
                    pcall(hookfunction, Instance.new(className)[method], old)
                end
            end
        end
        if hooked > 0 then
            spyHooked = true
            log("Remote", "Spy method: hookfunction (" .. hooked .. " hooks, verified)", "ok")
            return true
        end
        log("Remote", "hookfunction didn't take effect", "warn")
    end

    log("Remote", "Your executor can't intercept outgoing messages with any of the 3 methods.", "err")
    reportCapabilities()
    listLikelyRemotes()
    return false
end

local function uninstallSpy()
    spying = false
    for _, undo in ipairs(spyRestore) do pcall(undo) end
    spyRestore = {}
    spyHooked = false
end

local spyBtn = logWinButton("Spy: OFF", -288, 62, Color3.fromRGB(60, 60, 66))
local copyBtn = logWinButton("Copy", -340, 48, Color3.fromRGB(34, 66, 96))
local listBtn = logWinButton("List", -392, 48, Color3.fromRGB(60, 60, 66))
listBtn.MouseButton1Click:Connect(function()
    reportCapabilities()
    listLikelyRemotes()
end)

spyBtn.MouseButton1Click:Connect(function()
    if spying then
        spying = false
        spyBtn.Text = "Spy: OFF"
        spyBtn.BackgroundColor3 = Color3.fromRGB(60, 60, 66)
        log("Remote", "Spy stopped", "warn")
    elseif installSpy() then
        spying = true
        remoteStats = {}
        spyBtn.Text = "Spy: ON"
        spyBtn.BackgroundColor3 = Color3.fromRGB(41, 98, 77)
        log("Remote", "Spy started. Now plant ONE seed and harvest ONE crop by hand.", "ok")
    end
end)

-- Copy the most recent remote calls as ready-to-run code
copyBtn.MouseButton1Click:Connect(function()
    if #lastRemoteCalls == 0 then
        log("Remote", "Nothing captured yet", "warn")
        return
    end
    local text = table.concat(lastRemoteCalls, "\n")
    if type(setclipboard) == "function" then
        setclipboard(text)
        log("Remote", "Copied the last " .. #lastRemoteCalls .. " remote call(s) to your clipboard", "ok")
    else
        log("Remote", "No setclipboard in your executor; use Save instead", "warn")
    end
end)

-- ==========================================
-- SCRIPT DUMP: decompiles the game's client scripts and saves the ones that deal with
-- planting / seeds / harvesting, so we can see how the game sends those to the server.
-- (For executors like Solara that can't intercept messages live.)
-- ==========================================
local dumping = false

local function safeName(s)
    return (s:gsub("[^%w%-_%.]", "_")):sub(1, 120)
end

local function listAllRemotes()
    local lines = {}
    local roots = {game:GetService("ReplicatedStorage"), workspace, player}
    for _, root in ipairs(roots) do
        for _, d in ipairs(root:GetDescendants()) do
            if d:IsA("RemoteEvent") or d:IsA("RemoteFunction") or d:IsA("UnreliableRemoteEvent") then
                local ok, path = pcall(getPath, d)
                table.insert(lines, (ok and path or d.Name) .. "  (" .. d.ClassName .. ")")
            end
        end
    end
    log("Dump", #lines .. " remote(s) in the game:", "ok")
    for _, l in ipairs(lines) do log("Dump", "  " .. l) end
    return lines
end

local function dumpScripts()
    if dumping then return end
    if type(decompile) ~= "function" then
        log("Dump", "Your executor has no decompile", "err")
        return
    end
    if type(writefile) ~= "function" then
        log("Dump", "Your executor has no writefile, can't save the dump", "err")
        return
    end
    dumping = true
    if type(makefolder) == "function" then pcall(makefolder, "FarmDump") end
    local folder = (type(isfolder) == "function" and select(2, pcall(isfolder, "FarmDump"))) and "FarmDump/" or "FarmDump_"

    local remotes = listAllRemotes()
    pcall(writefile, folder .. "_remotes.txt", table.concat(remotes, "\n"))

    -- Gather client scripts
    local candidates, seen = {}, {}
    local function add(s)
        if typeof(s) == "Instance" and (s:IsA("LocalScript") or s:IsA("ModuleScript")) and not seen[s] then
            seen[s] = true
            table.insert(candidates, s)
        end
    end
    if type(getscripts) == "function" then
        local ok, list = pcall(getscripts)
        if ok and type(list) == "table" then for _, s in ipairs(list) do add(s) end end
    end
    for _, root in ipairs({game:GetService("ReplicatedStorage"), player:FindFirstChild("PlayerScripts"),
        player:FindFirstChildOfClass("Backpack"), player.Character, game:GetService("StarterPlayer")}) do
        if root then
            for _, d in ipairs(root:GetDescendants()) do add(d) end
        end
    end

    log("Dump", "Decompiling " .. #candidates .. " client scripts, looking for farm / fishing / cooking code... (can take a minute)", "warn")
    task.spawn(function()
        local saved, failed, checked = 0, 0, 0
        local keywords = {"plant", "seed", "harvest", "garden", "crop", "scythe", "sow", "farm",
            "fish", "rod", "cast", "hook", "reel", "bait", "cook", "stir", "recipe", "ingredient", "stove", "minigame"}
        local netWords = {"fireserver", "invokeserver", "remote", "network", "packet", "bridge", "signal"}
        for i, scr in ipairs(candidates) do
            if not dumping then break end
            local ok, src = pcall(decompile, scr)
            checked = checked + 1
            if ok and type(src) == "string" and #src > 0 then
                local low = src:lower()
                local hits = {}
                for _, k in ipairs(keywords) do
                    if low:find(k, 1, true) then table.insert(hits, k) end
                end
                local net = false
                for _, k in ipairs(netWords) do
                    if low:find(k, 1, true) then net = true break end
                end
                -- Keep anything about farming, plus networking modules (that's where the one shared remote lives)
                local isNetModule = net and (low:find("fireserver", 1, true) or low:find("invokeserver", 1, true))
                if #hits > 0 or isNetModule then
                    local okP, path = pcall(getPath, scr)
                    path = okP and path or scr.Name
                    local okW = pcall(writefile, folder .. safeName(path) .. ".lua", "-- " .. path .. "\n" .. src)
                    if okW then
                        saved = saved + 1
                        log("Dump", string.format("Saved %s  [%s%s]", path, table.concat(hits, ", "),
                            isNetModule and ((#hits > 0 and ", " or "") .. "sends to server") or ""), "ok")
                    end
                end
            else
                failed = failed + 1
            end
            if i % 5 == 0 then task.wait() end -- keep the game responsive
        end
        log("Dump", string.format("Done: checked %d, saved %d, couldn't decompile %d. Files are in your executor's workspace folder (%s).",
            checked, saved, failed, folder), saved > 0 and "ok" or "warn")
        dumping = false
    end)
end

local dumpBtn = logWinButton("Dump", -444, 48, Color3.fromRGB(96, 66, 34))
dumpBtn.MouseButton1Click:Connect(dumpScripts)

-- ==========================================
-- MODULE SPY: logs the game's own network calls (RemoteManager + every Namespaces packet)
-- by wrapping the module functions. Works without hookmetamethod / hookfunction (Solara).
-- ==========================================
local modSpying = false
local modWrapped = {}     -- {tbl, key, old}
local modStats = {}       -- [label] = {times = {}, muted = bool}
local modReady = false

local function logModCall(label, args, n)
    if not modSpying then return end
    local st = modStats[label]
    if not st then st = {times = {}, muted = false} modStats[label] = st end
    if st.muted then return end
    local now = os.clock()
    table.insert(st.times, now)
    while st.times[1] and now - st.times[1] > 2 do table.remove(st.times, 1) end
    if #st.times > 8 then
        st.muted = true
        log("Mods", "Muted '" .. label .. "' (fires constantly)", "warn")
        return
    end
    local text = argsToString(args, n)
    table.insert(lastRemoteCalls, label .. "(" .. text .. ")")
    if #lastRemoteCalls > 50 then table.remove(lastRemoteCalls, 1) end
    log("Mods", label .. "\n    args: (" .. text .. ")", "ok")
end

local function wrapField(tbl, key, label)
    local old = rawget(tbl, key)
    if type(old) ~= "function" then return false end
    local f = function(...)
        if modSpying then
            local n = select("#", ...)
            local args = {...}
            task.defer(logModCall, label, args, n)
        end
        return old(...)
    end
    local ok = pcall(function() tbl[key] = f end)
    if ok and rawget(tbl, key) == f then
        table.insert(modWrapped, {tbl, key, old})
        return true
    end
    return false
end

local function installModSpy()
    if modReady then return true end
    local RS = game:GetService("ReplicatedStorage")
    local M = RS:FindFirstChild("Modules")
    if not M then log("Mods", "ReplicatedStorage.Modules not found", "err") return false end
    local wrapped, frozen = 0, 0

    -- 1) RemoteManager: every function on it (Fire, Invoke, ...)
    local rmScript = M:FindFirstChild("RemoteManager", true)
    if rmScript and rmScript:IsA("ModuleScript") then
        local ok, rm = pcall(require, rmScript)
        if ok and type(rm) == "table" then
            local names = {}
            for k, v in pairs(rm) do
                if type(v) == "function" then
                    table.insert(names, tostring(k))
                    if wrapField(rm, k, "RemoteManager." .. tostring(k)) then wrapped = wrapped + 1 else frozen = frozen + 1 end
                end
            end
            table.sort(names)
            log("Mods", "RemoteManager functions: " .. table.concat(names, ", "))
        else
            log("Mods", "Couldn't require RemoteManager: " .. tostring(rm), "err")
        end
    end

    -- 2) Namespaces: each module holds packets with :send / .send
    local ns = M:FindFirstChild("Namespaces")
    if ns then
        for _, mod in ipairs(ns:GetChildren()) do
            if mod:IsA("ModuleScript") then
                local ok, t = pcall(require, mod)
                if ok and type(t) == "table" then
                    local packets = {}
                    for pk, pv in pairs(t) do
                        if type(pv) == "table" then
                            table.insert(packets, tostring(pk))
                            for _, fn in ipairs({"send", "fire", "invoke", "Send", "Fire", "Invoke", "request", "call"}) do
                                if type(rawget(pv, fn)) == "function" then
                                    if wrapField(pv, fn, mod.Name .. "." .. tostring(pk) .. "." .. fn) then wrapped = wrapped + 1 else frozen = frozen + 1 end
                                end
                            end
                        elseif type(pv) == "function" then
                            if wrapField(t, pk, mod.Name .. "." .. tostring(pk)) then wrapped = wrapped + 1 else frozen = frozen + 1 end
                        end
                    end
                    table.sort(packets)
                    log("Mods", "Namespace " .. mod.Name .. ": " .. (#packets > 0 and table.concat(packets, ", ") or "(no packets)"))
                end
            end
        end
    else
        log("Mods", "Modules.Namespaces not found", "warn")
    end

    log("Mods", string.format("Module spy ready: %d function(s) wrapped%s", wrapped,
        frozen > 0 and (", " .. frozen .. " locked (frozen tables)") or ""), wrapped > 0 and "ok" or "err")
    modReady = wrapped > 0
    return modReady
end

local function uninstallModSpy()
    modSpying = false
    for _, w in ipairs(modWrapped) do pcall(function() w[1][w[2]] = w[3] end) end
    modWrapped = {}
    modReady = false
end

local modBtn = logWinButton("Mods: OFF", -512, 64, Color3.fromRGB(60, 60, 66))
modBtn.MouseButton1Click:Connect(function()
    if modSpying then
        modSpying = false
        modBtn.Text = "Mods: OFF"
        modBtn.BackgroundColor3 = Color3.fromRGB(60, 60, 66)
        log("Mods", "Module spy stopped", "warn")
    elseif installModSpy() then
        modSpying = true
        modStats = {}
        modBtn.Text = "Mods: ON"
        modBtn.BackgroundColor3 = Color3.fromRGB(41, 98, 77)
        log("Mods", "Module spy on. Now catch ONE fish and cook ONE recipe by hand, then press Save.", "ok")
    end
end)

-- ==========================================
-- GUI SNAPSHOT: saves every visible on-screen element (name, path, text, image, position, size)
-- so the hub can read the fishing bar, the stir needle and the ingredient keys.
-- [PageDown] = snapshot now | "GUI" button = snapshot in 3 seconds
-- ==========================================
local function guiVisible(o)
    local cur = o
    while cur and cur ~= game do
        if cur:IsA("GuiObject") and not cur.Visible then return false end
        if cur:IsA("LayerCollector") then return cur.Enabled end
        cur = cur.Parent
    end
    return true
end

local function c3(c) return string.format("%d,%d,%d", c.R * 255, c.G * 255, c.B * 255) end

-- Every BillboardGui / SurfaceGui in the world, kept current by events (no full scans)
local billboards = {}
for _, d in ipairs(workspace:GetDescendants()) do
    if d:IsA("BillboardGui") or d:IsA("SurfaceGui") then billboards[d] = true end
end
table.insert(conns, workspace.DescendantRemoving:Connect(function(d)
    if billboards[d] then billboards[d] = nil end
end))

local function snapshotGui(tag, quiet)
    local pg = player:FindFirstChild("PlayerGui")
    if not pg then log("GUI", "No PlayerGui", "err") return end
    local lines, texts, count = {}, {}, 0
    local function add(o)
        if not o:IsA("GuiObject") or not guiVisible(o) then return end
        count = count + 1
        local ok, path = pcall(getPath, o)
        local extra = {}
        if o:IsA("TextLabel") or o:IsA("TextButton") or o:IsA("TextBox") then
            if o.Text ~= "" then
                table.insert(extra, string.format("text=%q", o.Text))
                if #texts < 80 then table.insert(texts, o.Text:gsub("\n", " ") .. "   <- " .. o.Name) end
            end
            table.insert(extra, "textColor=" .. c3(o.TextColor3))
        end
        if o:IsA("ImageLabel") or o:IsA("ImageButton") then
            if o.Image ~= "" then table.insert(extra, "image=" .. o.Image) end
            table.insert(extra, "imageColor=" .. c3(o.ImageColor3))
        end
        table.insert(lines, string.format("%s  [%s]  absPos=%d,%d  absSize=%d,%d  pos=%s  size=%s  bg=%s/%.2f  rot=%.0f  z=%d  %s",
            ok and path or o.Name, o.ClassName, o.AbsolutePosition.X, o.AbsolutePosition.Y,
            o.AbsoluteSize.X, o.AbsoluteSize.Y, tostring(o.Position), tostring(o.Size),
            c3(o.BackgroundColor3), o.BackgroundTransparency, o.Rotation, o.ZIndex, table.concat(extra, " ")))
    end
    for i, d in ipairs(pg:GetDescendants()) do
        add(d)
        if i % 300 == 0 then task.wait() end -- spread the work over frames (no hitch)
    end

    -- 3D labels near you ("Click to hook it!", ingredient keys on the counter)
    local char = player.Character
    local root = char and char:FindFirstChild("HumanoidRootPart")
    local cam = workspace.CurrentCamera
    local near = cam and cam.CFrame.Position or (root and root.Position)
    local world = 0
    if near then
        for g in pairs(billboards) do
            if g.Parent and g.Enabled then
                local a = g.Adornee or g.Parent
                local pos = a and (a:IsA("BasePart") and a.Position or (a:IsA("Attachment") and a.WorldPosition))
                if pos and (pos - near).Magnitude < 80 then
                    for _, d in ipairs(g:GetDescendants()) do
                        if (d:IsA("TextLabel") or d:IsA("TextButton")) and d.Text ~= "" and guiVisible(d) then
                            world = world + 1
                            local ok, path = pcall(getPath, d)
                            table.insert(lines, string.format("WORLD %s  [%s]  text=%q  at %s", ok and path or d.Name, d.ClassName, d.Text, fmtVec(pos)))
                        end
                    end
                end
            end
        end
    end

    local fileName = "GuiSnap_" .. (tag and (tag .. "_") or "") .. os.date("%H%M%S") .. ".txt"
    local saved = false
    if type(writefile) == "function" then
        saved = pcall(writefile, fileName, table.concat(lines, "\n"))
    end
    log("GUI", string.format("Snapshot: %d visible element(s), %d world label(s)%s", count, world,
        saved and (" -> saved " .. fileName) or " (no writefile: lines below / use Save)"), "ok")
    if not quiet then for _, t in ipairs(texts) do log("GUI", "  " .. t) end end
    if not saved then for _, l in ipairs(lines) do log("GUI", l) end end
end

-- AUTO CAPTURE: just play. When a minigame text shows up (on screen or above the water),
-- it takes 3 snapshots 0.35s apart (so moving bars / needles can be compared), once per stage.
local autoSnap, autoSeen = false, {}
local AUTO_KEYS = {
    {"click to hook", "hook"},
    {"white bar", "fishbar"},
    {"you caught", "caught"},
    {"cookbook", "cookbook"},
    {"drag the ingredients", "ingredients"},
    {"keep the needle", "stir"},
    {"smells", "stirdone"},
    {"cook again", "result"},
    -- quests / NPC talk
    {"accept", "questaccept"},
    {"side quests", "questpanel"},
    {"quest board", "questboard"},
    {"turn in", "questturnin"},
    {"claim", "questclaim"},
    {"go back to", "questdone"},
    {"bienvenue", "npctalk"},
}
-- Event-driven: only labels whose text matches a keyword are kept (autoCand), and only
-- those few are checked for visibility. No scanning the whole GUI every frame.
local autoCand, autoConns = {}, {}
local function autoTagOf(text)
    local low = text:lower()
    for _, k in ipairs(AUTO_KEYS) do
        if low:find(k[1], 1, true) then return k[2] end
    end
    return nil
end
local function autoTrack(o)
    if not (o:IsA("TextLabel") or o:IsA("TextButton")) then return end
    autoCand[o] = autoTagOf(o.Text)
    table.insert(autoConns, o:GetPropertyChangedSignal("Text"):Connect(function()
        autoCand[o] = autoTagOf(o.Text)
    end))
end
local function autoStart()
    autoCand = {}
    local pg = player:FindFirstChild("PlayerGui")
    if pg then
        for i, d in ipairs(pg:GetDescendants()) do
            autoTrack(d)
            if i % 500 == 0 then task.wait() end
        end
        table.insert(autoConns, pg.DescendantAdded:Connect(autoTrack))
    end
    for g in pairs(billboards) do
        if g.Parent then for _, d in ipairs(g:GetDescendants()) do autoTrack(d) end end
    end
    table.insert(autoConns, workspace.DescendantAdded:Connect(function(d)
        if d:IsA("BillboardGui") or d:IsA("SurfaceGui") then
            billboards[d] = true
        elseif (d:IsA("TextLabel") or d:IsA("TextButton")) and d:FindFirstAncestorWhichIsA("LayerCollector") then
            autoTrack(d)
        end
    end))
end
local function autoStop()
    for _, c in ipairs(autoConns) do c:Disconnect() end
    autoConns, autoCand = {}, {}
end
-- billboards placed later still get registered while Auto is off
table.insert(conns, workspace.DescendantAdded:Connect(function(d)
    if d:IsA("BillboardGui") or d:IsA("SurfaceGui") then billboards[d] = true end
end))

local lastAuto = 0
table.insert(conns, RunService.Heartbeat:Connect(function()
    if not autoSnap then return end
    local now = os.clock()
    if now - lastAuto < 0.4 then return end
    lastAuto = now
    local found = {}
    for o, tag in pairs(autoCand) do
        if not o.Parent then
            autoCand[o] = nil
        elseif tag and not autoSeen[tag] and not found[tag] and guiVisible(o) then
            found[tag] = true
        end
    end
    for tag in pairs(found) do
        autoSeen[tag] = true
        log("GUI", "Auto: '" .. tag .. "' showed up, taking 3 snapshots", "warn")
        task.spawn(function()
            snapshotGui(tag .. "1")
            task.wait(0.35)
            snapshotGui(tag .. "2", true)
            task.wait(0.35)
            snapshotGui(tag .. "3", true)
        end)
    end
end))
local autoBtn = logWinButton("Auto: OFF", -672, 64, Color3.fromRGB(60, 60, 66))
autoBtn.MouseButton1Click:Connect(function()
    autoSnap = not autoSnap
    autoSeen = {}
    autoBtn.Text = autoSnap and "Auto: ON" or "Auto: OFF"
    autoBtn.BackgroundColor3 = autoSnap and Color3.fromRGB(41, 98, 77) or Color3.fromRGB(60, 60, 66)
    if autoSnap then task.spawn(autoStart) else autoStop() end
    log("GUI", autoSnap and "Auto capture on: each stage (fishing, cooking, quests) is captured once"
        or "Auto capture off", autoSnap and "ok" or "warn")
end)

local guiBtn = logWinButton("GUI", -556, 40, Color3.fromRGB(96, 66, 34))
guiBtn.MouseButton1Click:Connect(function()
    log("GUI", "Snapshot in 3 seconds... open the minigame now", "warn")
    task.delay(3, snapshotGui)
end)

-- ==========================================
-- META DUMP: saves the game's config modules (recipes, fish, rods...) as text
-- ==========================================
local function dumpValue(v, depth, seen)
    local t = typeof(v)
    if t ~= "table" then
        if t == "function" then return "<function>" end
        return serialize(v)
    end
    if seen[v] then return "<cycle>" end
    if depth >= 7 then return "{...}" end
    seen[v] = true
    local keys = {}
    for k in pairs(v) do table.insert(keys, k) end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local ind = string.rep("  ", depth + 1)
    local out = {}
    for i, k in ipairs(keys) do
        if i > 500 then table.insert(out, ind .. "...") break end
        table.insert(out, ind .. "[" .. serialize(k) .. "] = " .. dumpValue(v[k], depth + 1, seen))
    end
    seen[v] = nil
    return "{\n" .. table.concat(out, ",\n") .. "\n" .. string.rep("  ", depth) .. "}"
end

local function dumpMeta()
    if type(writefile) ~= "function" then log("Meta", "Your executor has no writefile", "err") return end
    local M = game:GetService("ReplicatedStorage"):FindFirstChild("Modules")
    local meta = M and M:FindFirstChild("Metadata")
    if not meta then log("Meta", "ReplicatedStorage.Modules.Metadata not found", "err") return end
    if type(makefolder) == "function" then pcall(makefolder, "GameMeta") end
    local folder = (type(isfolder) == "function" and select(2, pcall(isfolder, "GameMeta"))) and "GameMeta/" or "GameMeta_"
    task.spawn(function()
        local saved, failed = 0, 0
        for i, mod in ipairs(meta:GetDescendants()) do
            if mod:IsA("ModuleScript") then
                local ok, t = pcall(require, mod)
                if ok then
                    local okD, text = pcall(dumpValue, t, 0, {})
                    if okD and pcall(writefile, folder .. safeName(mod.Name) .. ".txt", "-- " .. mod:GetFullName() .. "\n" .. text) then
                        saved = saved + 1
                    else
                        failed = failed + 1
                    end
                else
                    failed = failed + 1
                end
            end
            if i % 5 == 0 then task.wait() end
        end
        log("Meta", string.format("Saved %d config module(s) to %s (%d failed)", saved, folder, failed), saved > 0 and "ok" or "warn")
    end)
end

local metaBtn = logWinButton("Meta", -606, 46, Color3.fromRGB(96, 66, 34))
metaBtn.MouseButton1Click:Connect(dumpMeta)

local function toggleMode()
    deepMode = not deepMode
    modeBtn.Text = deepMode and "Mode: Deep" or "Mode: Ray"
    modeBtn.BackgroundColor3 = deepMode and Color3.fromRGB(34, 80, 96) or Color3.fromRGB(34, 39, 46)
    lastDeepTime = 0
end
modeBtn.MouseButton1Click:Connect(toggleMode)

local function killAll()
    dumping = false
    stopWatch()
    uninstallSpy()
    uninstallModSpy()
    autoSnap = false
    autoStop()
    for _, env in ipairs(bridgeTables()) do
        pcall(function()
            if rawget(env, "PartInspectorLog") == log then rawset(env, "PartInspectorLog", nil) end
        end)
    end
    for _, c in ipairs(conns) do c:Disconnect() end
    conns = {}
    if screenGui then screenGui:Destroy() end
    if visualFolder then visualFolder:Destroy() end
end

killBtn.MouseButton1Click:Connect(killAll)

table.insert(conns, UserInputService.InputBegan:Connect(function(input, gp)
    if input.KeyCode == Enum.KeyCode.End then
        killAll()
        return
    end
    if input.KeyCode == Enum.KeyCode.PageUp and not UserInputService:GetFocusedTextBox() then
        toggleLog()
        return
    end
    if (input.KeyCode == Enum.KeyCode.KeypadZero or input.KeyCode == Enum.KeyCode.PageDown)
        and not UserInputService:GetFocusedTextBox() then
        snapshotGui()
        return
    end
    if gp then return end

    if input.KeyCode == Enum.KeyCode.KeypadPeriod then
        toggleMode()
    elseif input.KeyCode == Enum.KeyCode.KeypadFive then
        enabled = not enabled
        updateStatus()
    elseif input.KeyCode == Enum.KeyCode.KeypadSix then
        if currentPart then
            locked = not locked
            updateStatus()
            if locked then
                log("Inspect", "Locked: " .. getPath(currentPart) .. " | " .. describeInst(currentPart), "ok")
            end
        end
    elseif input.KeyCode == Enum.KeyCode.KeypadFour then
        if currentPart then
            local path = getPath(currentPart)
            if type(setclipboard) == "function" then
                setclipboard(path)
                status.Text = "Copied path!"
            else
                print(path)
                status.Text = "Printed path to console"
            end
            task.delay(1.2, function()
                if status.Parent then updateStatus() end
            end)
        end
    end
end))