-- ==========================================
-- KILL SWITCH: every loop / delay / event of the hub goes through AIOHUB, so killing
-- the hub (KILL button or End) stops ALL of it at once. Running the hub again first
-- kills the copy that's already running.
-- ==========================================
if type(_G.AIO_HUB_KILL) == "function" then pcall(_G.AIO_HUB_KILL) end
do
    local T = task
    local H = {alive = true, conns = {}, threads = setmetatable({}, {__mode = "k"})}
    local function track(th) if type(th) == "thread" then H.threads[th] = true end return th end
    function H.spawn(f, ...) return track(T.spawn(f, ...)) end
    function H.defer(f, ...) return track(T.defer(f, ...)) end
    function H.delay(t, f, ...) return track(T.delay(t, f, ...)) end
    -- after a kill, any hub loop that wakes up just stops here for good
    function H.wait(t)
        local r = T.wait(t)
        if not H.alive then
            while true do coroutine.yield() end
        end
        return r
    end
    -- event connections: ignored once killed, and all disconnected by the kill
    function H.on(signal, fn)
        local c = signal:Connect(function(...)
            if H.alive then return fn(...) end
        end)
        table.insert(H.conns, c)
        return c
    end
    function H.shutdown()
        H.alive = false
        for _, c in ipairs(H.conns) do pcall(function() c:Disconnect() end) end
        H.conns = {}
        local me = coroutine.running()
        for th in pairs(H.threads) do
            if th ~= me then pcall(T.cancel, th) end
        end
        H.threads = setmetatable({}, {__mode = "k"})
    end
    AIOHUB = H
end

local Players = game:GetService("Players")
local CoreGui = game:GetService("CoreGui")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local HttpService = game:GetService("HttpService")
local PathfindingService = game:GetService("PathfindingService")

local player = Players.LocalPlayer

-- ==========================================
-- STORAGE SYSTEM
-- Everything is saved in its own folder inside your executor's workspace:
--   TempusAeternum/Macros/<name>.json
--   TempusAeternum/Keys/<name>.json
--   TempusAeternum/Clicker/<name>.json
--   TempusAeternum/Zones/<name>.json
-- Each folder also has an _index.json listing what's in it.
-- Old single-file saves (MacroRecorder_Saved.json etc.) are imported once.
-- ==========================================
local ROOT_FOLDER = "TempusAeternum"
local STORE_KINDS = {
    ["MacroRecorder_Saved.json"] = "Macros",
    ["AutoKeys_Presets.json"] = "Keys",
    ["MultiClicker_SavedSets.json"] = "Clicker",
    ["ZoneWalker_SavedAreas.json"] = "Zones",
    ["Presets"] = "Presets",
}
local writtenCache = {} -- path -> last JSON written, so unchanged entries aren't rewritten

local function fsOk(fn) return type(fn) == "function" end

local function ensureFolder(path)
    if not fsOk(makefolder) then return false end
    local exists = false
    if fsOk(isfolder) then
        local ok, res = pcall(isfolder, path)
        exists = ok and res
    end
    if not exists then pcall(makefolder, path) end
    if fsOk(isfolder) then
        local ok, res = pcall(isfolder, path)
        return ok and res
    end
    return true
end

local function safeFileName(name)
    local cleaned = tostring(name):gsub("[^%w%-_ ]", "_")
    cleaned = cleaned:gsub("^%s+", ""):gsub("%s+$", "")
    if cleaned == "" then cleaned = "unnamed" end
    return cleaned:sub(1, 60)
end

local function readJson(path)
    if not fsOk(readfile) then return nil end
    if fsOk(isfile) then
        local ok, exists = pcall(isfile, path)
        if ok and not exists then return nil end
    end
    local okRead, text = pcall(readfile, path)
    if not okRead or type(text) ~= "string" or text == "" then return nil end
    local okDecode, data = pcall(function() return HttpService:JSONDecode(text) end)
    if okDecode then return data end
    return nil
end

local function writeJson(path, tbl)
    if not fsOk(writefile) then return false, "executor has no writefile" end
    local okEncode, json = pcall(function() return HttpService:JSONEncode(tbl) end)
    if not okEncode then return false, "could not encode data" end
    if writtenCache[path] == json then return true end
    local okWrite, err = pcall(writefile, path, json)
    if not okWrite then return false, tostring(err) end
    if fsOk(readfile) then
        local okRead, back = pcall(readfile, path)
        if not okRead or type(back) ~= "string" or #back == 0 then
            return false, "file did not save (" .. path .. ")"
        end
    end
    writtenCache[path] = json
    return true
end

-- Load every entry of one kind -> {name = data}
local function loadStore(kind, legacyFile)
    local folder = ROOT_FOLDER .. "/" .. kind
    local result = {}
    local index = readJson(folder .. "/_index.json")
    if type(index) == "table" then
        for name, file in pairs(index) do
            local entry = readJson(folder .. "/" .. tostring(file))
            if type(entry) == "table" and entry.data ~= nil then result[name] = entry.data end
        end
    end
    -- pick up files that aren't in the index (e.g. copied in by hand)
    if fsOk(listfiles) then
        local ok, files = pcall(listfiles, folder)
        if ok and type(files) == "table" then
            for _, path in ipairs(files) do
                local base = tostring(path):match("([^/\\]+)%.json$")
                if base and base ~= "_index" then
                    local entry = readJson(folder .. "/" .. base .. ".json")
                    if type(entry) == "table" and entry.data ~= nil then
                        result[entry.name or base] = result[entry.name or base] or entry.data
                    end
                end
            end
        end
    end
    -- one-time import of the old single-file save
    if legacyFile and next(result) == nil then
        local old = readJson(legacyFile)
        if type(old) == "table" and next(old) ~= nil then
            for name, data in pairs(old) do result[name] = data end
            result.__needsMigration = true
        end
    end
    return result
end

-- Write the whole set for one kind: one file per entry, remove deleted ones
local function saveStore(kind, tbl)
    if not fsOk(writefile) then return false, "executor has no writefile" end
    local folder = ROOT_FOLDER .. "/" .. kind
    ensureFolder(ROOT_FOLDER)
    if not ensureFolder(folder) then return false, "could not create folder " .. folder end

    local oldIndex = readJson(folder .. "/_index.json")
    local index, used = {}, {}
    for name, data in pairs(tbl) do
        if name ~= "__needsMigration" then
            local file = safeFileName(name)
            local n = 2
            while used[file] do file = safeFileName(name) .. "_" .. n n = n + 1 end
            used[file] = true
            local ok, err = writeJson(folder .. "/" .. file .. ".json", {name = name, data = data})
            if not ok then return false, err end
            index[name] = file .. ".json"
        end
    end
    -- delete files of removed entries
    if type(oldIndex) == "table" then
        for name, file in pairs(oldIndex) do
            if index[name] == nil and fsOk(delfile) then
                pcall(delfile, folder .. "/" .. tostring(file))
                writtenCache[folder .. "/" .. tostring(file)] = nil
            end
        end
    end
    local ok, err = writeJson(folder .. "/_index.json", index)
    if not ok then return false, err end
    return true
end

-- Older code calls these with the old file names; they now go to the folders above
local function saveFile(fileName, tbl)
    local kind = STORE_KINDS[fileName]
    if kind then return saveStore(kind, tbl) end
    ensureFolder(ROOT_FOLDER)
    return writeJson(ROOT_FOLDER .. "/" .. fileName, tbl)
end

local function loadFile(fileName)
    local kind = STORE_KINDS[fileName]
    if kind then
        local data = loadStore(kind, fileName)
        if data.__needsMigration then
            data.__needsMigration = nil
            pcall(saveStore, kind, data)
        end
        return data
    end
    return readJson(ROOT_FOLDER .. "/" .. fileName) or readJson(fileName) or {}
end

local customZones = loadFile("ZoneWalker_SavedAreas.json")
local savedSets = loadFile("MultiClicker_SavedSets.json")

-- ==========================================
-- GUI INITIALIZATION
-- ==========================================
if CoreGui:FindFirstChild("AIO_UtilityHub") then 
    CoreGui.AIO_UtilityHub:Destroy() 
end
if workspace:FindFirstChild("ZoneWalkerVisuals") then 
    workspace.ZoneWalkerVisuals:Destroy() 
end

local visualFolder = Instance.new("Folder")
visualFolder.Name = "ZoneWalkerVisuals"
visualFolder.Parent = workspace

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "AIO_UtilityHub"
screenGui.ResetOnSpawn = false
screenGui.IgnoreGuiInset = true 
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling -- children always draw above their parent (fixes empty dropdown lists)
screenGui.Parent = CoreGui

local mainFrame = Instance.new("Frame")
mainFrame.Size = UDim2.new(0, 260, 0, 490) 
mainFrame.Position = UDim2.new(0.05, 0, 0.2, 0)
mainFrame.BackgroundColor3 = Color3.fromRGB(20, 22, 24)
mainFrame.BorderSizePixel = 0
mainFrame.Active = true
mainFrame.Draggable = true
mainFrame.Visible = false -- hidden until you open it with the Ctrl wheel
mainFrame.Parent = screenGui
Instance.new("UICorner", mainFrame).CornerRadius = UDim.new(0, 10)

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, 0, 0, 40)
title.BackgroundTransparency = 1
title.Text = "Tempus Aeternum"
title.TextColor3 = Color3.fromRGB(232, 198, 122)
title.Font = Enum.Font.Garamond
title.TextSize = 22
title.Parent = mainFrame

-- Short message in the title bar (save results etc.)
local notifyToken = 0
local function notify(text, isError)
    notifyToken = notifyToken + 1
    local token = notifyToken
    title.Text = text
    title.TextColor3 = isError and Color3.fromRGB(255, 110, 110) or Color3.fromRGB(110, 230, 140)
    AIOHUB.delay(2.5, function()
        if token == notifyToken and title.Parent then
            title.Text = "Tempus Aeternum"
            title.TextColor3 = Color3.fromRGB(232, 198, 122)
        end
    end)
end

local function saveWithNotice(fileName, tbl, what)
    local ok, err = saveFile(fileName, tbl)
    if ok then
        notify("Saved " .. what)
    else
        notify("Save failed: " .. err, true)
    end
    return ok
end

-- ==========================================
-- LOG BRIDGE: process messages go to the Part Inspector's log window
-- (run PartInspector.lua alongside this hub to see them)
-- ==========================================
local function findLogSink()
    local places = {_G, shared}
    if type(getgenv) == "function" then
        local ok, env = pcall(getgenv)
        if ok and type(env) == "table" then table.insert(places, 1, env) end
    end
    for _, env in ipairs(places) do
        local sink = env and rawget(env, "PartInspectorLog")
        if type(sink) == "function" then return sink end
    end
    return nil
end

-- ==========================================
-- SCHEDULER: only one feature drives your character at a time.
-- Farm passes, auto-buy trips and pet feeding take turns: each waits for the
-- free time (e.g. the farm's wait between passes) instead of overlapping.
-- Hunt pauses itself while another feature has the character.
-- ==========================================
local Scheduler = {owner = nil, since = 0, waiting = {}}
-- Every feature registers here so Presets can save / restore what's running:
--   Scheduler.features[name] = {get = fn -> bool, start = fn, stop = fn}
--   Scheduler.options[name]  = {get = fn -> table, set = fn(table)}
Scheduler.features = {}
Scheduler.options = {}
function Scheduler.busyFor(name)
    return Scheduler.owner ~= nil and Scheduler.owner ~= name
end
function Scheduler.acquire(name, timeout, onWait)
    local t0 = os.clock()
    Scheduler.waiting[name] = true
    -- a feature with priority (Santa presents) goes first: everyone else waits for it
    while (Scheduler.owner and Scheduler.owner ~= name)
        or (Scheduler.priority and Scheduler.priority ~= name and Scheduler.owner ~= name) do
        if onWait then pcall(onWait, Scheduler.owner) end
        if timeout and os.clock() - t0 > timeout then
            Scheduler.waiting[name] = nil
            return false
        end
        AIOHUB.wait(0.25)
    end
    Scheduler.waiting[name] = nil
    Scheduler.owner, Scheduler.since = name, os.clock()
    return true
end
function Scheduler.release(name)
    if Scheduler.owner == name then Scheduler.owner = nil end
end
-- Weapon durability (shared by Hunt and the boss fight).
-- Reads the tool's attributes (Durability / MaxDurability or similar); falls back to the
-- "Durability 5,813/6,000" text in the game's item tooltip. Returns current, max (or nil).
Scheduler.minDurability = 500
function Scheduler.durability(tool)
    if not tool then return nil end
    local cur, max
    for k, v in pairs(tool:GetAttributes()) do
        local key = k:lower()
        if key:find("dura") and type(v) == "number" then
            if key:find("max") then max = v else cur = cur or v end
        end
    end
    if cur then return cur, max end
    -- tooltip fallback: searching the UI is slow, so only every 2 seconds
    Scheduler.durCache = Scheduler.durCache or {}
    local c = Scheduler.durCache[tool]
    if c and os.clock() - c.t < 2 then return c.cur, c.max end
    Scheduler.durCache[tool] = {t = os.clock()}
    local pg = player:FindFirstChild("PlayerGui")
    if pg then
        for _, d in ipairs(pg:GetDescendants()) do
            if d:IsA("TextLabel") and d.Text:lower():find("durability") then
                local holder = d.Parent
                if holder then
                    for _, t in ipairs(holder:GetDescendants()) do
                        if t:IsA("TextLabel") then
                            local a, b = t.Text:gsub(",", ""):match("(%d+)%s*/%s*(%d+)")
                            if a then
                                Scheduler.durCache[tool] = {t = os.clock(), cur = tonumber(a), max = tonumber(b)}
                                return tonumber(a), tonumber(b)
                            end
                        end
                    end
                end
            end
        end
    end
    return nil
end

function Scheduler.othersWaiting(name)
    for n in pairs(Scheduler.waiting) do
        if n ~= name then return n end
    end
    return nil
end

local function log(category, msg, level)
    if AIOHUB.trace then pcall(AIOHUB.trace, "LOG", tostring(category) .. " [" .. tostring(level or "info") .. "] " .. tostring(msg)) end
    local sink = findLogSink()
    if sink then
        pcall(sink, category, tostring(msg), level or "info")
    end
end

local killBtn = Instance.new("TextButton")
killBtn.Size = UDim2.new(0, 30, 0, 26)
killBtn.AnchorPoint = Vector2.new(0.5, 1)
killBtn.Position = UDim2.new(0.5, 0, 1, -4)
killBtn.BackgroundTransparency = 1
killBtn.Text = "X"
killBtn.TextColor3 = Color3.fromRGB(214, 172, 96)
killBtn.Font = Enum.Font.GothamBlack
killBtn.TextSize = 20
killBtn.ZIndex = 10
killBtn.Parent = mainFrame
Instance.new("UICorner", killBtn).CornerRadius = UDim.new(0, 5)

-- ==========================================
-- TAB NAVIGATION
-- ==========================================
local tabContainer = Instance.new("Frame")
tabContainer.Size = UDim2.new(1, -20, 0, 30)
tabContainer.Position = UDim2.new(0, 10, 0, 40)
tabContainer.BackgroundTransparency = 1
tabContainer.Parent = mainFrame

local keysTab = Instance.new("TextButton")
keysTab.Size = UDim2.new(0.2, -3, 1, 0)
keysTab.BackgroundColor3 = Color3.fromRGB(50, 55, 60)
keysTab.Text = "Keys"
keysTab.TextColor3 = Color3.fromRGB(255, 255, 255)
keysTab.Font = Enum.Font.GothamBold
keysTab.TextSize = 11
keysTab.Parent = tabContainer
Instance.new("UICorner", keysTab).CornerRadius = UDim.new(0, 4)

local zoneTab = Instance.new("TextButton")
zoneTab.Size = UDim2.new(0.2, -3, 1, 0)
zoneTab.Position = UDim2.new(0.2, 1, 0, 0)
zoneTab.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
zoneTab.Text = "Zone"
zoneTab.TextColor3 = Color3.fromRGB(200, 200, 200)
zoneTab.Font = Enum.Font.GothamBold
zoneTab.TextSize = 11
zoneTab.Parent = tabContainer
Instance.new("UICorner", zoneTab).CornerRadius = UDim.new(0, 4)

local clickTab = Instance.new("TextButton")
clickTab.Size = UDim2.new(0.2, -3, 1, 0)
clickTab.Position = UDim2.new(0.4, 1, 0, 0)
clickTab.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
clickTab.Text = "Clicker"
clickTab.TextColor3 = Color3.fromRGB(200, 200, 200)
clickTab.Font = Enum.Font.GothamBold
clickTab.TextSize = 11
clickTab.Parent = tabContainer
Instance.new("UICorner", clickTab).CornerRadius = UDim.new(0, 4)

local macroTab = Instance.new("TextButton")
macroTab.Size = UDim2.new(0.2, -3, 1, 0)
macroTab.Position = UDim2.new(0.6, 1, 0, 0)
macroTab.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
macroTab.Text = "Macro"
macroTab.TextColor3 = Color3.fromRGB(200, 200, 200)
macroTab.Font = Enum.Font.GothamBold
macroTab.TextSize = 11
macroTab.Parent = tabContainer
Instance.new("UICorner", macroTab).CornerRadius = UDim.new(0, 4)

local farmTab = Instance.new("TextButton")
farmTab.Size = UDim2.new(0.2, -3, 1, 0)
farmTab.Position = UDim2.new(0.8, 2, 0, 0)
farmTab.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
farmTab.Text = "Farm"
farmTab.TextColor3 = Color3.fromRGB(200, 200, 200)
farmTab.Font = Enum.Font.GothamBold
farmTab.TextSize = 11
farmTab.Parent = tabContainer
Instance.new("UICorner", farmTab).CornerRadius = UDim.new(0, 4)

local keysFrame = Instance.new("Frame")
keysFrame.Size = UDim2.new(1, 0, 1, -70)
keysFrame.Position = UDim2.new(0, 0, 0, 40)
keysFrame.BackgroundTransparency = 1
keysFrame.Parent = mainFrame

local zoneFrame = Instance.new("Frame")
zoneFrame.Size = UDim2.new(1, 0, 1, -70)
zoneFrame.Position = UDim2.new(0, 0, 0, 40)
zoneFrame.BackgroundTransparency = 1
zoneFrame.Visible = false
zoneFrame.Parent = mainFrame

local clickerFrame = Instance.new("Frame")
clickerFrame.Size = UDim2.new(1, 0, 1, -70)
clickerFrame.Position = UDim2.new(0, 0, 0, 40)
clickerFrame.BackgroundTransparency = 1
clickerFrame.Visible = false
clickerFrame.Parent = mainFrame

local macroFrame = Instance.new("Frame")
macroFrame.Size = UDim2.new(1, 0, 1, -70)
macroFrame.Position = UDim2.new(0, 0, 0, 40)
macroFrame.BackgroundTransparency = 1
macroFrame.Visible = false
macroFrame.Parent = mainFrame

local farmFrame = Instance.new("Frame")
farmFrame.Size = UDim2.new(1, 0, 1, -70)
farmFrame.Position = UDim2.new(0, 0, 0, 40)
farmFrame.BackgroundTransparency = 1
farmFrame.Visible = false
farmFrame.Parent = mainFrame

-- Movement page (no tab button is shown; it's opened from the clock wheel)
local moveTab = Instance.new("TextButton")
moveTab.Visible = false
moveTab.Parent = tabContainer
local moveFrame = Instance.new("Frame")
moveFrame.Size = UDim2.new(1, 0, 1, -70)
moveFrame.Position = UDim2.new(0, 0, 0, 40)
moveFrame.BackgroundTransparency = 1
moveFrame.Visible = false
moveFrame.Parent = mainFrame

local tabs = {
    Move = {moveTab, moveFrame},
    Keys = {keysTab, keysFrame},
    Zone = {zoneTab, zoneFrame},
    Clicker = {clickTab, clickerFrame},
    Macro = {macroTab, macroFrame},
    Farm = {farmTab, farmFrame},
}

local function switchTab(selected)
    for name, pair in pairs(tabs) do
        local on = (name == selected)
        pair[2].Visible = on
        pair[1].BackgroundColor3 = on and Color3.fromRGB(50, 55, 60) or Color3.fromRGB(34, 39, 46)
        pair[1].TextColor3 = on and Color3.fromRGB(255, 255, 255) or Color3.fromRGB(200, 200, 200)
    end
end

for name, pair in pairs(tabs) do
    AIOHUB.on(pair[1].MouseButton1Click, function() switchTab(name) end)
end

-- NPC page (opened from the clock wheel): quests, fishing, cooking
do
    local t = Instance.new("TextButton")
    t.Visible = false
    t.Parent = tabContainer
    local f = Instance.new("Frame")
    f.Size = UDim2.new(1, 0, 1, -70)
    f.Position = UDim2.new(0, 0, 0, 40)
    f.BackgroundTransparency = 1
    f.Visible = false
    f.Parent = mainFrame
    tabs.NPC = {t, f}
end

-- ==========================================
-- [1] AUTO KEY PRESSER UI & LOGIC
-- ==========================================
-- Shared with other sections:
local keysRunning, startKeys, stopKeys
do
local keyInput = Instance.new("TextBox")
keyInput.Size = UDim2.new(0, 220, 0, 32)
keyInput.Position = UDim2.new(0.5, -110, 0, 5)
keyInput.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
keyInput.TextColor3 = Color3.fromRGB(255, 255, 255)
keyInput.Text = "1, C"
keyInput.Font = Enum.Font.Gotham
keyInput.TextSize = 13
keyInput.PlaceholderText = "Keys to press"
keyInput.Parent = keysFrame
Instance.new("UICorner", keyInput).CornerRadius = UDim.new(0, 6)

local preset1Btn = Instance.new("TextButton")
preset1Btn.Size = UDim2.new(0, 105, 0, 25)
preset1Btn.Position = UDim2.new(0.5, -110, 0, 42)
preset1Btn.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
preset1Btn.Text = "Preset: 1, C"
preset1Btn.TextColor3 = Color3.fromRGB(200, 215, 230)
preset1Btn.Font = Enum.Font.GothamSemibold
preset1Btn.TextSize = 11
preset1Btn.Parent = keysFrame
Instance.new("UICorner", preset1Btn).CornerRadius = UDim.new(0, 4)

local preset2Btn = Instance.new("TextButton")
preset2Btn.Size = UDim2.new(0, 105, 0, 25)
preset2Btn.Position = UDim2.new(0.5, 5, 0, 42)
preset2Btn.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
preset2Btn.Text = "Preset: 1, E"
preset2Btn.TextColor3 = Color3.fromRGB(200, 215, 230)
preset2Btn.Font = Enum.Font.GothamSemibold
preset2Btn.TextSize = 11
preset2Btn.Parent = keysFrame
Instance.new("UICorner", preset2Btn).CornerRadius = UDim.new(0, 4)

AIOHUB.on(preset1Btn.MouseButton1Click, function() keyInput.Text = "1, C" end)
AIOHUB.on(preset2Btn.MouseButton1Click, function() keyInput.Text = "1, E" end)

local keyStartBtn = Instance.new("TextButton")
keyStartBtn.Size = UDim2.new(0, 105, 0, 32)
keyStartBtn.Position = UDim2.new(0.5, -110, 0, 75)
keyStartBtn.BackgroundColor3 = Color3.fromRGB(46, 117, 89)
keyStartBtn.Text = "Start Keys"
keyStartBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
keyStartBtn.Font = Enum.Font.GothamBold
keyStartBtn.TextSize = 13
keyStartBtn.Parent = keysFrame
Instance.new("UICorner", keyStartBtn).CornerRadius = UDim.new(0, 6)

local keyStopBtn = Instance.new("TextButton")
keyStopBtn.Size = UDim2.new(0, 105, 0, 32)
keyStopBtn.Position = UDim2.new(0.5, 5, 0, 75)
keyStopBtn.BackgroundColor3 = Color3.fromRGB(163, 62, 62)
keyStopBtn.Text = "Stop Keys"
keyStopBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
keyStopBtn.Font = Enum.Font.GothamBold
keyStopBtn.TextSize = 13
keyStopBtn.Parent = keysFrame
Instance.new("UICorner", keyStopBtn).CornerRadius = UDim.new(0, 6)

local keyStatus = Instance.new("TextLabel")
keyStatus.Size = UDim2.new(1, 0, 0, 20)
keyStatus.Position = UDim2.new(0, 0, 0, 115)
keyStatus.BackgroundTransparency = 1
keyStatus.Text = "Status: Idle"
keyStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
keyStatus.Font = Enum.Font.Gotham
keyStatus.TextSize = 12
keyStatus.Parent = keysFrame

local savedKeyPresets = loadFile("AutoKeys_Presets.json")

local keyDropHeader = Instance.new("TextButton")
keyDropHeader.Size = UDim2.new(0, 220, 0, 30)
keyDropHeader.Position = UDim2.new(0.5, -110, 0, 140)
keyDropHeader.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
keyDropHeader.Text = "Select Saved Preset  ▼"
keyDropHeader.TextColor3 = Color3.fromRGB(200, 215, 230)
keyDropHeader.Font = Enum.Font.GothamSemibold
keyDropHeader.TextSize = 12
keyDropHeader.Parent = keysFrame
Instance.new("UICorner", keyDropHeader).CornerRadius = UDim.new(0, 6)

local keyDropContainer = Instance.new("ScrollingFrame")
keyDropContainer.Size = UDim2.new(0, 220, 0, 0)
keyDropContainer.Position = UDim2.new(0.5, -110, 0, 173)
keyDropContainer.BackgroundColor3 = Color3.fromRGB(18, 19, 20)
keyDropContainer.BorderSizePixel = 0
keyDropContainer.ZIndex = 5
keyDropContainer.AutomaticCanvasSize = Enum.AutomaticSize.Y
keyDropContainer.ScrollBarThickness = 4
keyDropContainer.Visible = false
keyDropContainer.Parent = keysFrame
Instance.new("UICorner", keyDropContainer).CornerRadius = UDim.new(0, 6)
local keyListLayout = Instance.new("UIListLayout")
keyListLayout.Padding = UDim.new(0, 3)
keyListLayout.Parent = keyDropContainer

local keySaveInput = Instance.new("TextBox")
keySaveInput.Size = UDim2.new(0, 135, 0, 30)
keySaveInput.Position = UDim2.new(0.5, -110, 0, 178)
keySaveInput.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
keySaveInput.TextColor3 = Color3.fromRGB(255, 255, 255)
keySaveInput.Text = ""
keySaveInput.PlaceholderText = "Preset name..."
keySaveInput.Font = Enum.Font.Gotham
keySaveInput.TextSize = 12
keySaveInput.ClearTextOnFocus = false
keySaveInput.Parent = keysFrame
Instance.new("UICorner", keySaveInput).CornerRadius = UDim.new(0, 6)

local keySaveBtn = Instance.new("TextButton")
keySaveBtn.Size = UDim2.new(0, 80, 0, 30)
keySaveBtn.Position = UDim2.new(0.5, 30, 0, 178)
keySaveBtn.BackgroundColor3 = Color3.fromRGB(34, 66, 96)
keySaveBtn.Text = "Save Keys"
keySaveBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
keySaveBtn.Font = Enum.Font.GothamBold
keySaveBtn.TextSize = 12
keySaveBtn.Parent = keysFrame
Instance.new("UICorner", keySaveBtn).CornerRadius = UDim.new(0, 6)

local keyDropOpen = false
local function closeKeyDrop()
    keyDropOpen = false
    keyDropHeader.Text = string.gsub(keyDropHeader.Text, "▲", "▼")
    keyDropContainer:TweenSize(UDim2.new(0, 220, 0, 0), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true,
        function() keyDropContainer.Visible = false end)
end

local function renderKeyDropdown()
    for _, c in ipairs(keyDropContainer:GetChildren()) do if c:IsA("Frame") then c:Destroy() end end
    for name, keysText in pairs(savedKeyPresets) do
        local row = Instance.new("Frame", keyDropContainer)
        row.Size, row.BackgroundTransparency = UDim2.new(1, 0, 0, 26), 1

        local sel = Instance.new("TextButton", row)
        sel.Size, sel.BackgroundColor3, sel.BorderSizePixel = UDim2.new(1, -30, 1, 0), Color3.fromRGB(28, 30, 31), 0
        sel.Text = "  " .. name .. "  (" .. tostring(keysText) .. ")"
        sel.TextColor3, sel.Font, sel.TextSize, sel.TextXAlignment = Color3.fromRGB(210, 210, 210), Enum.Font.Gotham, 11, Enum.TextXAlignment.Left
        Instance.new("UICorner", sel).CornerRadius = UDim.new(0, 4)

        local del = Instance.new("TextButton", row)
        del.Size, del.Position, del.BackgroundColor3, del.BorderSizePixel = UDim2.new(0, 26, 1, 0), UDim2.new(1, -26, 0, 0), Color3.fromRGB(50, 25, 25), 0
        del.Text, del.TextColor3, del.Font, del.TextSize = "✕", Color3.fromRGB(240, 100, 100), Enum.Font.GothamBold, 11
        Instance.new("UICorner", del).CornerRadius = UDim.new(0, 4)

        AIOHUB.on(sel.MouseButton1Click, function()
            keyInput.Text = tostring(keysText)
            keyDropHeader.Text = name .. "  ▲"
            closeKeyDrop()
        end)
        AIOHUB.on(del.MouseButton1Click, function()
            savedKeyPresets[name] = nil
            saveWithNotice("AutoKeys_Presets.json", savedKeyPresets, "(deleted)")
            if keyDropHeader.Text:find(name, 1, true) == 1 then keyDropHeader.Text = "Select Saved Preset  ▼" end
            renderKeyDropdown()
        end)
    end
end

AIOHUB.on(keyDropHeader.MouseButton1Click, function()
    if keyDropOpen then
        closeKeyDrop()
    else
        keyDropOpen = true
        keyDropContainer.Visible = true
        keyDropContainer:TweenSize(UDim2.new(0, 220, 0, 110), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true)
        keyDropHeader.Text = string.gsub(keyDropHeader.Text, "▼", "▲")
    end
end)

AIOHUB.on(keySaveBtn.MouseButton1Click, function()
    local name = keySaveInput.Text:gsub("^%s*(.-)%s*$", "%1")
    local keysText = keyInput.Text:gsub("^%s*(.-)%s*$", "%1")
    if name == "" then notify("Type a preset name first", true) return end
    if keysText == "" then notify("Type some keys first", true) return end
    savedKeyPresets[name] = keysText
    if saveWithNotice("AutoKeys_Presets.json", savedKeyPresets, "preset '" .. name .. "'") then
        keySaveInput.Text = ""
        keyDropHeader.Text = name .. "  ▼"
    end
    renderKeyDropdown()
end)

renderKeyDropdown()

local keysLegend = Instance.new("TextLabel")
keysLegend.Size = UDim2.new(1, 0, 0, 40)
keysLegend.Position = UDim2.new(0, 0, 0, 222)
keysLegend.BackgroundTransparency = 1
keysLegend.Text = "CONTROLS:\n[Numpad 1] - Toggle Auto Keys\n[Insert] - Stop Active | [End] / KILL - Remove"
keysLegend.TextColor3 = Color3.fromRGB(130, 140, 150)
keysLegend.Font = Enum.Font.Gotham
keysLegend.TextSize = 11
keysLegend.Parent = keysFrame

local NUMBER_MAP = { ["0"]="Zero", ["1"]="One", ["2"]="Two", ["3"]="Three", ["4"]="Four", ["5"]="Five", ["6"]="Six", ["7"]="Seven", ["8"]="Eight", ["9"]="Nine" }
local pressingThread = nil
keysRunning = false
local activeKeyCodes = {}

function stopKeys()
    if not keysRunning then return end
    keysRunning = false
    if pressingThread then task.cancel(pressingThread) pressingThread = nil end
    for _, k in ipairs(activeKeyCodes) do VirtualInputManager:SendKeyEvent(false, k, false, game) end
    activeKeyCodes = {}
    keyStatus.Text = "Status: Idle"
    keyStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
end

function startKeys()
    if keysRunning then return end
    local rawText = keyInput.Text
    local keyCodesToPress, validKeyNames = {}, {}
    
    for keyString in string.gmatch(rawText, "[^,%s]+") do
        local upperKey = string.upper(keyString)
        local displayKey = upperKey
        if NUMBER_MAP[upperKey] then upperKey = NUMBER_MAP[upperKey] end
        
        local success, keyCode = pcall(function() return Enum.KeyCode[upperKey] end)
        if success and keyCode then
            table.insert(keyCodesToPress, keyCode)
            table.insert(validKeyNames, displayKey)
        end
    end
    
    if #keyCodesToPress == 0 then
        keyStatus.Text = "Invalid KeyCodes!"
        keyStatus.TextColor3 = Color3.fromRGB(200, 80, 80)
        return
    end
    
    keysRunning = true
    activeKeyCodes = keyCodesToPress
    keyStatus.Text = "Pressing: " .. table.concat(validKeyNames, ", ")
    keyStatus.TextColor3 = Color3.fromRGB(100, 200, 100)
    
    pressingThread = AIOHUB.spawn(function()
        while keysRunning do
            for _, k in ipairs(keyCodesToPress) do VirtualInputManager:SendKeyEvent(true, k, false, game) end
            AIOHUB.wait(0.05)
            for _, k in ipairs(keyCodesToPress) do VirtualInputManager:SendKeyEvent(false, k, false, game) end
            AIOHUB.wait(0.05)
        end
    end)
end

AIOHUB.on(keyStartBtn.MouseButton1Click, startKeys)
AIOHUB.on(keyStopBtn.MouseButton1Click, stopKeys)

end -- section

-- ==========================================
-- [2] ZONE HUNTER UI & LOGIC (FOCUSED ORE TARGETING)
-- ==========================================
-- Shared with other sections:
local cornerA, cornerB, freeMode, getFeetPosition, isWalking, restoreJump, setSafeSpot, startZoneMover
local stopZoneMover, teleportMode, updateModeButton, updateZoneStatus, updateZoneVisuals
do
local zoneSpeed = Instance.new("TextBox")
zoneSpeed.Size = UDim2.new(0, 105, 0, 32)
zoneSpeed.Position = UDim2.new(0.5, -110, 0, 5)
zoneSpeed.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
zoneSpeed.TextColor3 = Color3.fromRGB(255, 255, 255)
zoneSpeed.Text = "20"
zoneSpeed.Font = Enum.Font.Gotham
zoneSpeed.TextSize = 13
zoneSpeed.PlaceholderText = "Speed"
zoneSpeed.Parent = zoneFrame
Instance.new("UICorner", zoneSpeed).CornerRadius = UDim.new(0, 6)

local zoneSetSpeedBtn = Instance.new("TextButton")
zoneSetSpeedBtn.Size = UDim2.new(0, 105, 0, 32)
zoneSetSpeedBtn.Position = UDim2.new(0.5, 5, 0, 5)
zoneSetSpeedBtn.BackgroundColor3 = Color3.fromRGB(34, 66, 96)
zoneSetSpeedBtn.Text = "Set Speed"
zoneSetSpeedBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
zoneSetSpeedBtn.Font = Enum.Font.GothamBold
zoneSetSpeedBtn.TextSize = 12
zoneSetSpeedBtn.Parent = zoneFrame
Instance.new("UICorner", zoneSetSpeedBtn).CornerRadius = UDim.new(0, 6)

AIOHUB.on(zoneSetSpeedBtn.MouseButton1Click, function()
    local char = player.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if hum then
        hum.WalkSpeed = tonumber(zoneSpeed.Text) or 16
    end
end)

local zoneWalkBtn = Instance.new("TextButton")
zoneWalkBtn.Size = UDim2.new(0, 220, 0, 38)
zoneWalkBtn.Position = UDim2.new(0.5, -110, 0, 45)
zoneWalkBtn.BackgroundColor3 = Color3.fromRGB(41, 98, 77)
zoneWalkBtn.Text = "Toggle Zone Hunter"
zoneWalkBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
zoneWalkBtn.Font = Enum.Font.GothamBold
zoneWalkBtn.TextSize = 14
zoneWalkBtn.Parent = zoneFrame
zoneWalkBtn:SetAttribute("Lever", "ZONE")
Instance.new("UICorner", zoneWalkBtn).CornerRadius = UDim.new(0, 6)

local zoneDropHeader = Instance.new("TextButton")
zoneDropHeader.Size = UDim2.new(0, 220, 0, 32)
zoneDropHeader.Position = UDim2.new(0.5, -110, 0, 90)
zoneDropHeader.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
zoneDropHeader.Text = "Select Saved Area  ▼"
zoneDropHeader.TextColor3 = Color3.fromRGB(200, 215, 230)
zoneDropHeader.Font = Enum.Font.GothamSemibold
zoneDropHeader.TextSize = 12
zoneDropHeader.Parent = zoneFrame
Instance.new("UICorner", zoneDropHeader).CornerRadius = UDim.new(0, 6)

local zoneDropContainer = Instance.new("ScrollingFrame")
zoneDropContainer.Size = UDim2.new(0, 220, 0, 0)
zoneDropContainer.Position = UDim2.new(0.5, -110, 0, 125)
zoneDropContainer.BackgroundColor3 = Color3.fromRGB(18, 19, 20)
zoneDropContainer.BorderSizePixel = 0
zoneDropContainer.ZIndex = 5
zoneDropContainer.AutomaticCanvasSize = Enum.AutomaticSize.Y
zoneDropContainer.ScrollBarThickness = 4
zoneDropContainer.Visible = false
zoneDropContainer.Parent = zoneFrame
Instance.new("UICorner", zoneDropContainer).CornerRadius = UDim.new(0, 6)
local zoneListLayout = Instance.new("UIListLayout")
zoneListLayout.Padding = UDim.new(0, 3)
zoneListLayout.Parent = zoneDropContainer

local zoneSaveInput = Instance.new("TextBox")
zoneSaveInput.Size = UDim2.new(0, 135, 0, 32)
zoneSaveInput.Position = UDim2.new(0.5, -110, 0, 130)
zoneSaveInput.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
zoneSaveInput.TextColor3 = Color3.fromRGB(255, 255, 255)
zoneSaveInput.Text = ""
zoneSaveInput.PlaceholderText = "Name new area..."
zoneSaveInput.Font = Enum.Font.Gotham
zoneSaveInput.TextSize = 12
zoneSaveInput.ClearTextOnFocus = false
zoneSaveInput.Parent = zoneFrame
Instance.new("UICorner", zoneSaveInput).CornerRadius = UDim.new(0, 6)

local zoneSaveBtn = Instance.new("TextButton")
zoneSaveBtn.Size = UDim2.new(0, 80, 0, 32)
zoneSaveBtn.Position = UDim2.new(0.5, 30, 0, 130)
zoneSaveBtn.BackgroundColor3 = Color3.fromRGB(34, 66, 96)
zoneSaveBtn.Text = "Save Area"
zoneSaveBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
zoneSaveBtn.Font = Enum.Font.GothamBold
zoneSaveBtn.TextSize = 12
zoneSaveBtn.Parent = zoneFrame
Instance.new("UICorner", zoneSaveBtn).CornerRadius = UDim.new(0, 6)

local zoneStatus = Instance.new("TextLabel")
zoneStatus.Size = UDim2.new(1, 0, 0, 20)
zoneStatus.Position = UDim2.new(0, 0, 0, 170)
zoneStatus.BackgroundTransparency = 1
zoneStatus.Text = "Status: Set Corners (7 & 8)"
zoneStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
zoneStatus.Font = Enum.Font.Gotham
zoneStatus.TextSize = 12
zoneStatus.Parent = zoneFrame

-- NEW: target model names (comma separated)
local zoneTargetInput = Instance.new("TextBox")
zoneTargetInput.Size = UDim2.new(0, 220, 0, 28)
zoneTargetInput.Position = UDim2.new(0.5, -110, 0, 194)
zoneTargetInput.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
zoneTargetInput.TextColor3 = Color3.fromRGB(255, 255, 255)
zoneTargetInput.Text = "Basalt, Stone, Boulder, Granite, Marble, Geode, Deepslate Boulder, Deepslate Pillar, Deepslate Rock"
zoneTargetInput.PlaceholderText = "Target model names..."
zoneTargetInput.Font = Enum.Font.Gotham
zoneTargetInput.TextSize = 12
zoneTargetInput.ClearTextOnFocus = false
zoneTargetInput.TextXAlignment = Enum.TextXAlignment.Left
zoneTargetInput.ClipsDescendants = true
zoneTargetInput.Parent = zoneFrame
Instance.new("UICorner", zoneTargetInput).CornerRadius = UDim.new(0, 6)

local zonePriorityInput = Instance.new("TextBox")
zonePriorityInput.Size = UDim2.new(0, 220, 0, 28)
zonePriorityInput.Position = UDim2.new(0.5, -110, 0, 226)
zonePriorityInput.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
zonePriorityInput.TextColor3 = Color3.fromRGB(255, 220, 120)
zonePriorityInput.Text = "Marble, Deepslate Pillar"
zonePriorityInput.PlaceholderText = "Priority names (go first)..."
zonePriorityInput.Font = Enum.Font.Gotham
zonePriorityInput.TextSize = 12
zonePriorityInput.TextXAlignment = Enum.TextXAlignment.Left
zonePriorityInput.ClearTextOnFocus = false
zonePriorityInput.ClipsDescendants = true
zonePriorityInput.Parent = zoneFrame
Instance.new("UICorner", zonePriorityInput).CornerRadius = UDim.new(0, 6)

teleportMode = false
freeMode = false
local safeEnabled = false
local safeSpot = nil

local function newZoneButton(text, x, y)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, 107, 0, 26)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(200, 215, 230)
    b.Font = Enum.Font.GothamSemibold
    b.TextSize = 11
    b.Parent = zoneFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end

local zoneModeBtn = newZoneButton("", -110, 258)
local zoneAreaBtn = newZoneButton("", 3, 258)
local zoneSafeBtn = newZoneButton("", -110, 290)
local zoneSpotBtn = newZoneButton("", 3, 290)

local function newZoneLabel(text, x, w, y)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0, w, 0, 26)
    l.Position = UDim2.new(0.5, x, 0, y)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(150, 160, 170)
    l.Font = Enum.Font.Gotham
    l.TextSize = 11
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.Parent = zoneFrame
    return l
end

local function newZoneBox(text, x, y)
    local b = Instance.new("TextBox")
    b.Size = UDim2.new(0, 50, 0, 26)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Text = text
    b.Font = Enum.Font.Gotham
    b.TextSize = 12
    b.ClearTextOnFocus = false
    b.Parent = zoneFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end

newZoneLabel("Low HP %", -110, 55, 322)
local zoneLowBox = newZoneBox("50", -55, 322)
newZoneLabel("Back at %", 5, 55, 322)
local zoneBackBox = newZoneBox("90", 60, 322)

-- MINING: equip the pickaxe and spam M1 while the hunter runs
local zoneMine = true
local zoneMineBtn = newZoneButton("", -110, 354)
newZoneLabel("Tool", 5, 30, 354)
local zoneToolBox = newZoneBox("Pickaxe", 35, 354)
zoneToolBox.Size = UDim2.new(0, 75, 0, 26)
zoneToolBox.ClipsDescendants = true
AIOHUB.on(zoneMineBtn.MouseButton1Click, function()
    zoneMine = not zoneMine
    zoneMineBtn.Text = zoneMine and "Mine: ON" or "Mine: OFF"
    zoneMineBtn.BackgroundColor3 = zoneMine and Color3.fromRGB(41, 98, 77) or Color3.fromRGB(34, 39, 46)
end)
zoneMineBtn.Text = "Mine: ON"
zoneMineBtn.BackgroundColor3 = Color3.fromRGB(41, 98, 77)

function updateModeButton()
    zoneModeBtn.Text = teleportMode and "Move: Teleport" or "Move: Walk"
    zoneModeBtn.BackgroundColor3 = teleportMode and Color3.fromRGB(96, 66, 34) or Color3.fromRGB(34, 39, 46)
    zoneAreaBtn.Text = freeMode and "Area: Free Roam" or "Area: Zone"
    zoneAreaBtn.BackgroundColor3 = freeMode and Color3.fromRGB(34, 80, 96) or Color3.fromRGB(34, 39, 46)
    zoneSafeBtn.Text = safeEnabled and "Safe: ON" or "Safe: OFF"
    zoneSafeBtn.BackgroundColor3 = safeEnabled and Color3.fromRGB(41, 98, 77) or Color3.fromRGB(34, 39, 46)
    zoneSpotBtn.Text = safeSpot and "Safe Spot: Set" or "Set Safe Spot"
end
updateModeButton()

AIOHUB.on(zoneModeBtn.MouseButton1Click, function()
    teleportMode = not teleportMode
    updateModeButton()
end)
AIOHUB.on(zoneAreaBtn.MouseButton1Click, function()
    freeMode = not freeMode
    updateModeButton()
end)
AIOHUB.on(zoneSafeBtn.MouseButton1Click, function()
    safeEnabled = not safeEnabled
    updateModeButton()
end)

-- UNDERWATER preset: the sea floor (Shipwreck, Reef Boulder, sunken stuff first, then corals); click again for land
AIOHUB.on(newZoneButton("Preset: Underwater", -110, 424).MouseButton1Click, function()
    if zoneTargetInput.Text:find("Shipwreck", 1, true) then
        zoneTargetInput.Text = "Basalt, Stone, Boulder, Granite, Marble, Geode, Deepslate Boulder, Deepslate Pillar, Deepslate Rock"
        zonePriorityInput.Text = "Marble, Deepslate Pillar"
        log("Zone", "Targets: land / cave", "ok")
    else
        zonePriorityInput.Text = "Shipwreck, Reef Boulder, Sunken Ruins, Sunken Anchor, Sunken Rowboat, Sunken Barrels"
        zoneTargetInput.Text = "Shipwreck, Reef Boulder, Sunken Ruins, Sunken Anchor, Sunken Rowboat, Sunken Barrels, Golden Coral Reef, Glow Coral Reef, Bubble Coral Reef, Fire Coral Reef, Staghorn Coral Reef, Fan Coral Reef, Brain Coral Reef, Sun Coral Reef, Pink Coral Reef"
        freeMode, teleportMode = true, true -- spread all over the sea: free roam + teleport
        updateModeButton()
        log("Zone", "Targets: underwater (Shipwreck > Reef Boulder > sunken > corals), Free Roam + Teleport", "ok")
    end
end)
local zoneLegend = Instance.new("TextLabel")
zoneLegend.Size = UDim2.new(1, 0, 0, 36)
zoneLegend.Position = UDim2.new(0, 0, 0, 384)
zoneLegend.BackgroundTransparency = 1
zoneLegend.Text = "[Num 7/8] Corner A/B   [Num 9] Hunter\n[Num 6] Walk/Teleport   [Num 3] Zone/Free\n[Num 2] Safe spot"
zoneLegend.TextColor3 = Color3.fromRGB(140, 175, 165)
zoneLegend.Font = Enum.Font.Gotham
zoneLegend.TextSize = 10
zoneLegend.LineHeight = 1.2
zoneLegend.TextWrapped = true
zoneLegend.Parent = zoneFrame

cornerA, cornerB = nil, nil
isWalking = false
local walkThread = nil
local zoneDropOpen = false

local visualBox = Instance.new("SelectionBox")
visualBox.Color3 = Color3.fromRGB(50, 255, 150)
visualBox.LineThickness = 0.05
visualBox.Parent = visualFolder
local areaPart = Instance.new("Part")
areaPart.Anchored, areaPart.CanCollide, areaPart.Transparency = true, false, 0.85
areaPart.Color, areaPart.Material = Color3.fromRGB(50, 255, 150), Enum.Material.ForceField
areaPart.Parent = visualFolder
visualBox.Adornee = areaPart

-- Ground position under the player's feet (raycast down, with a fallback offset)
function getFeetPosition()
    local char = player.Character
    local root = char and char:FindFirstChild("HumanoidRootPart")
    if not root then return nil end

    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = {char, visualFolder}
    local result = workspace:Raycast(root.Position, Vector3.new(0, -12, 0), params)
    if result then return result.Position end

    local hum = char:FindFirstChildOfClass("Humanoid")
    local offset = root.Size.Y / 2 + (hum and hum.HipHeight or 2)
    return root.Position - Vector3.new(0, offset, 0)
end

function setSafeSpot()
    local feet = getFeetPosition()
    if feet then
        safeSpot = feet + Vector3.new(0, 3, 0)
        updateModeButton()
    end
end
AIOHUB.on(zoneSpotBtn.MouseButton1Click, setSafeSpot)

function updateZoneVisuals()
    if not cornerA or not cornerB then areaPart.Size = Vector3.new(0,0,0) return end
    local minX, maxX = math.min(cornerA.X, cornerB.X), math.max(cornerA.X, cornerB.X)
    local minZ, maxZ = math.min(cornerA.Z, cornerB.Z), math.max(cornerA.Z, cornerB.Z)
    areaPart.Size = Vector3.new(maxX - minX, 6, maxZ - minZ)
    areaPart.Position = Vector3.new((minX + maxX)/2, math.min(cornerA.Y, cornerB.Y) + 3, (minZ + maxZ)/2) -- box starts at the feet and goes up
end

function updateZoneStatus()
    local t = "Set Corners (7 & 8)"
    if isWalking then t = "HUNTER ACTIVE" elseif freeMode then t = "Free Roam Ready" elseif cornerA and cornerB then t = "Ready to Hunt" elseif cornerA or cornerB then t = "Missing 1 Corner" end
    zoneStatus.Text = "Zone: " .. t
    zoneWalkBtn.BackgroundColor3 = isWalking and Color3.fromRGB(30, 120, 85) or Color3.fromRGB(41, 98, 77)
end

local function isPosInBounds(pos)
    if not cornerA or not cornerB then return false end
    local minX, maxX = math.min(cornerA.X, cornerB.X), math.max(cornerA.X, cornerB.X)
    local minZ, maxZ = math.min(cornerA.Z, cornerB.Z), math.max(cornerA.Z, cornerB.Z)
    return pos.X >= minX and pos.X <= maxX and pos.Z >= minZ and pos.Z <= maxZ
end

-- In free roam mode there are no borders
local function inBounds(pos)
    return freeMode or isPosInBounds(pos)
end

-- Target helpers (name-based model matching)
-- name -> its place in the list (1 = first), so the priority list is ordered
local function parseNames(text)
    local set, n = {}, 0
    for name in string.gmatch(text, "[^,]+") do
        local trimmed = name:match("^%s*(.-)%s*$"):lower()
        if trimmed ~= "" and not set[trimmed] then n = n + 1 set[trimmed] = n end
    end
    return set
end

-- Everything we may hunt: the target list plus the priority list
local function getTargetNames()
    local set = parseNames(zoneTargetInput.Text)
    for k in pairs(parseNames(zonePriorityInput.Text)) do set[k] = true end
    return set
end

local function getModelPos(model)
    local ok, cf = pcall(function() return model:GetBoundingBox() end)
    if ok and cf then return cf.Position end
    local part = model:FindFirstChildWhichIsA("BasePart", true)
    return part and part.Position
end

local function isTargetAlive(model)
    if not model or not model.Parent or not model:IsDescendantOf(workspace) then return false end
    -- broken = HP 0 (the rubble can stay visible for a moment: don't wait for it to fade)
    local hp = tonumber(model:GetAttribute("HP"))
    if (hp and hp <= 0) or model:GetAttribute("Dead") or model:GetAttribute("Broken") then return false end
    for _, d in ipairs(model:GetDescendants()) do
        if d:IsA("BasePart") and d.Transparency < 0.95 then return true end
    end
    return false
end

local function refreshGlobalTargets()
    local names = getTargetNames()
    local validTargets = {}
    for _, obj in ipairs(workspace:GetDescendants()) do
        if obj:IsA("Model") and names[obj.Name:lower()] and not Players:GetPlayerFromCharacter(obj) then
            table.insert(validTargets, obj)
        end
    end
    return validTargets
end

local function getZoneCenter()
    return Vector3.new(
        (math.min(cornerA.X, cornerB.X) + math.max(cornerA.X, cornerB.X)) / 2, 0,
        (math.min(cornerA.Z, cornerB.Z) + math.max(cornerA.Z, cornerB.Z)) / 2
    )
end

local function teleportTo(pos)
    local char = player.Character
    local root = char and char:FindFirstChild("HumanoidRootPart")
    if not root then return end
    root.AssemblyLinearVelocity = Vector3.zero
    root.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0))
end

-- Temporary jump boost so ledges don't block us (restored when the hunter stops)
local savedJump = nil
local retreatRoot, retreatCF = nil, nil -- set while floating at the safe spot
local function boostJump(hum)
    if savedJump and savedJump.hum == hum then return end
    savedJump = {hum = hum, power = hum.JumpPower, height = hum.JumpHeight}
    if hum.UseJumpPower then
        hum.JumpPower = math.max(hum.JumpPower, 65)
    else
        hum.JumpHeight = math.max(hum.JumpHeight, 10)
    end
end
function restoreJump(hum)
    pcall(function() hum:SetStateEnabled(Enum.HumanoidStateType.Swimming, true) end)
    if not savedJump then return end
    if savedJump.hum == hum then
        hum.JumpPower = savedJump.power
        hum.JumpHeight = savedJump.height
    end
    savedJump = nil
end

-- Another feature (Monarch Shards, presents, ...) has the character or is next in line:
-- the hunter and the pickaxe step aside until it's done. Returns who, or nil.
local function zonePausedBy()
    if Scheduler.owner and Scheduler.owner ~= "Zone" then return Scheduler.owner end
    if Scheduler.priority and Scheduler.priority ~= "Zone" then return Scheduler.priority end
    return nil
end

-- Keeps the pickaxe in hand and clicks M1 every 0.1s while the hunter runs.
-- Clicks a spot just in front of the character (it always faces the ore), never on the hub window.
local function zoneMineLoop()
    local lastEquip, warned = 0, false
    while isWalking do
        local char = player.Character
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        local root = char and char:FindFirstChild("HumanoidRootPart")
        if zoneMine and hum and root and hum.Health > 0 and not retreatRoot and not zonePausedBy() then
            local key = (zoneToolBox.Text:match("^%s*(.-)%s*$") or ""):lower()
            local held = char:FindFirstChildOfClass("Tool")
            local tool = held and key ~= "" and held.Name:lower():find(key, 1, true) and held or nil
            if not tool and key ~= "" and os.clock() - lastEquip > 0.5 then
                lastEquip = os.clock()
                local bp = player:FindFirstChildOfClass("Backpack")
                local found = nil
                for _, t in ipairs(bp and bp:GetChildren() or {}) do
                    if t:IsA("Tool") and t.Name:lower():find(key, 1, true) then found = t break end
                end
                if found then
                    hum:EquipTool(found)
                    log("Zone", "Equipped " .. found.Name, "ok")
                    warned = false
                elseif not warned then
                    warned = true
                    log("Zone", "No tool matching '" .. key .. "' to mine with", "err")
                end
            end
            if tool then
                pcall(function() tool:Activate() end)
                local cam = workspace.CurrentCamera
                if cam then
                    local sp, onScreen = cam:WorldToViewportPoint(root.Position + root.CFrame.LookVector * 4)
                    local ap, as = mainFrame.AbsolutePosition, mainFrame.AbsoluteSize
                    local onHub = mainFrame.Visible and sp.X >= ap.X and sp.X <= ap.X + as.X
                        and sp.Y >= ap.Y and sp.Y <= ap.Y + as.Y + 40
                    if onScreen and not onHub then
                        VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, true, game, 0)
                        AIOHUB.wait(0.03)
                        VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, false, game, 0)
                    end
                end
            end
        end
        AIOHUB.wait(0.1)
    end
end

function stopZoneMover()
    if not isWalking then return end
    isWalking = false
    if walkThread then task.cancel(walkThread) walkThread = nil end
    AIOHUB.zonePin = nil
    if AIOHUB.zonePinConn then AIOHUB.zonePinConn:Disconnect() AIOHUB.zonePinConn = nil end

    -- Stopped while floating at the safe spot: unfreeze and go back
    if retreatRoot then
        if retreatRoot.Parent then
            retreatRoot.Anchored = false
            if retreatCF then retreatRoot.CFrame = retreatCF end
        end
        retreatRoot, retreatCF = nil, nil
    end

    local char = player.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    local root = char and char:FindFirstChild("HumanoidRootPart")
    if hum and root then
        hum.WalkSpeed = 16
        hum.AutoRotate = true
        restoreJump(hum)
        hum:MoveTo(root.Position)
    end
    updateZoneStatus()
end

function startZoneMover()
    zoneSpeed:ReleaseFocus()
    zoneSaveInput:ReleaseFocus()
    zoneTargetInput:ReleaseFocus()
    if not freeMode and (not cornerA or not cornerB) then zoneStatus.Text = "Zone: Set Boundaries First!" return end

    isWalking = true
    AIOHUB.spawn(zoneMineLoop)
    -- Underwater mining: hold the character in place beside the ore (no floating up) and kill the swim animation
    AIOHUB.zonePin = nil
    if AIOHUB.zonePinConn then AIOHUB.zonePinConn:Disconnect() end
    AIOHUB.zonePinConn = AIOHUB.on(game:GetService("RunService").Heartbeat, function()
        if not isWalking then
            if AIOHUB.zonePinConn then AIOHUB.zonePinConn:Disconnect() AIOHUB.zonePinConn = nil end
            return
        end
        local pin = AIOHUB.zonePin
        if not pin or retreatRoot or zonePausedBy() then return end
        local char = player.Character
        local root = char and char:FindFirstChild("HumanoidRootPart")
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        if not root or not hum then return end
        root.AssemblyLinearVelocity = Vector3.zero
        if (root.Position - pin).Magnitude > 0.75 then
            root.CFrame = CFrame.new(pin) * (root.CFrame - root.CFrame.Position)
        end
        if hum:GetState() == Enum.HumanoidStateType.Swimming then
            hum:ChangeState(Enum.HumanoidStateType.Running)
        end
        local anim = hum:FindFirstChildOfClass("Animator")
        for _, tr in ipairs(anim and anim:GetPlayingAnimationTracks() or {}) do
            local id = (tr.Name .. " " .. (tr.Animation and (tr.Animation.Name .. " " .. tr.Animation.AnimationId) or "")):lower()
            if id:find("swim", 1, true) or id:find("float", 1, true) or id:find("tread", 1, true) then tr:Stop(0) end
        end
    end)
    local STOP_DIST = 4        -- how close to get to the ore (flat distance)
    local TARGET_TIMEOUT = 25  -- seconds before skipping a stuck target
    local BLACKLIST_TIME = 20  -- seconds a skipped target is ignored

    walkThread = AIOHUB.spawn(function()
        local path = PathfindingService:CreatePath({
            AgentRadius = 1.5,
            AgentHeight = 5,
            AgentCanJump = true,
            AgentCanClimb = true,
            WaypointSpacing = 3,
        })
        local waypoints, wpIndex, lastPathTime = nil, 1, 0
        local pathFails = 0
        local sidestepPos, sidestepUntil, sideDir = nil, 0, 1
        local lastBlockedAct = 0
        local pathTarget = nil

        local lastScanTime, cachedTargets = 0, {}
        local prioSet, hasPriority = {}, false
        local safeCooldownUntil = 0
        local currentTarget, targetSince = nil, 0
        local blacklist = {}

        local lastPos, lastStuckCheck, stuckCount, totalStuck = nil, 0, 0, 0

        -- Jump from the ground (hum.Jump alone gets ignored by some games)
        local function doJump(hum)
            hum.Jump = true
            if hum.FloorMaterial ~= Enum.Material.Air then
                hum:ChangeState(Enum.HumanoidStateType.Jumping)
            end
        end

        -- Always keep the character turned toward the ore
        local function faceTarget(root, pos)
            local look = Vector3.new(pos.X, root.Position.Y, pos.Z)
            if (look - root.Position).Magnitude > 0.5 then
                root.CFrame = CFrame.lookAt(root.Position, look)
            end
        end

        local function rayParams(extra)
            local params = RaycastParams.new()
            params.FilterType = Enum.RaycastFilterType.Exclude
            params.RespectCanCollide = true -- ignore non-solid parts like the ore itself
            local list = {visualFolder}
            if player.Character then table.insert(list, player.Character) end
            if extra then table.insert(list, extra) end
            params.FilterDescendantsInstances = list
            return params
        end

        -- Floor under a point (ignoring the ore itself), so we path to the ground and not into the ore
        local function groundAt(pos, ignore)
            local r = workspace:Raycast(pos + Vector3.new(0, 4, 0), Vector3.new(0, -60, 0), rayParams(ignore))
            return r and (r.Position + Vector3.new(0, 0.5, 0)) or pos
        end

        local function tryPath(fromPos, goal)
            local ok = pcall(function() path:ComputeAsync(fromPos, goal) end)
            if ok and path.Status == Enum.PathStatus.Success then
                waypoints = path:GetWaypoints()
                wpIndex = 2 -- waypoint 1 is our own position
                return true
            end
            return false
        end

        -- Try the ground under the ore first, then spots around it (nearest to us first)
        local function computePath(root, target, targetPos)
            lastPathTime = os.clock()
            if tryPath(root.Position, groundAt(targetPos, target)) then
                pathFails = 0
                return true
            end

            local ring = {}
            for i = 0, 5 do
                local a = math.rad(i * 60)
                local offset = Vector3.new(math.cos(a), 0, math.sin(a)) * 3
                table.insert(ring, groundAt(targetPos + offset, target))
            end
            table.sort(ring, function(x, y)
                return (x - root.Position).Magnitude < (y - root.Position).Magnitude
            end)
            for i = 1, math.min(#ring, 4) do
                if tryPath(root.Position, ring[i]) then
                    pathFails = 0
                    return true
                end
            end

            waypoints = nil
            pathFails = pathFails + 1
            return false
        end

        -- Straight-line fallback: low obstacle -> jump, wall -> report blocked
        local function probeObstacle(hum, root, goal, target)
            local dir = Vector3.new(goal.X - root.Position.X, 0, goal.Z - root.Position.Z)
            if dir.Magnitude < 0.1 then return false end
            dir = dir.Unit
            local params = rayParams(target)
            local low = workspace:Raycast(root.Position - Vector3.new(0, 2, 0), dir * 4, params)
            if low then
                local high = workspace:Raycast(root.Position + Vector3.new(0, 2, 0), dir * 4, params)
                if not high then
                    doJump(hum)
                    return false
                end
                return true
            end
            return false
        end

        local function walkToward(targetPos, target, hum, root)
            local now = os.clock()

            -- Recovering from a wall: sidestep for a moment
            if sidestepPos and now < sidestepUntil then
                hum:MoveTo(sidestepPos)
                return
            end

            -- Only (re)compute when we have no path or it's old; stuck handling can force it too
            local needPath = (not waypoints) or (now - lastPathTime > 8)
            local interval = waypoints and 0.6 or 2
            if needPath and now - lastPathTime > interval then
                computePath(root, target, targetPos)
            end

            local goal = targetPos
            local wp = waypoints and waypoints[wpIndex]
            if wp then
                goal = wp.Position
                if wp.Action == Enum.PathWaypointAction.Jump then doJump(hum) end
                local flatDist = Vector3.new(goal.X - root.Position.X, 0, goal.Z - root.Position.Z).Magnitude
                if flatDist < 3.5 and math.abs(goal.Y - root.Position.Y) < 6 then
                    wpIndex = wpIndex + 1
                end
            end

            -- Always watch for obstacles ahead: low step -> jump, wall -> new path or sidestep
            if probeObstacle(hum, root, goal, target) and now - lastBlockedAct > 1 then
                lastBlockedAct = now
                if wp then
                    waypoints = nil
                    lastPathTime = 0
                else
                    sidestepPos = root.Position + root.CFrame.RightVector * (8 * sideDir)
                    sidestepUntil = now + 0.8
                    sideDir = -sideDir
                end
            end
            hum:MoveTo(goal)

            -- Target is above us and close: jump up to it
            local flatToTarget = Vector3.new(targetPos.X - root.Position.X, 0, targetPos.Z - root.Position.Z).Magnitude
            if targetPos.Y - root.Position.Y > 3 and flatToTarget < 12 then
                doJump(hum)
            end
        end

        -- Low HP: teleport to the safe spot, float there frozen until healed, then return
        local function retreat(root, hum)
            log("Zone", string.format("HP low (%d/%d), retreating to safe spot", hum.Health, hum.MaxHealth), "warn")
            local backPct = math.clamp(tonumber(zoneBackBox.Text) or 90, 2, 100)
            local returnCF = root.CFrame
            local safePos = safeSpot or (returnCF.Position + Vector3.new(0, 150, 0))

            hum:MoveTo(root.Position)
            retreatRoot, retreatCF = root, returnCF
            root.AssemblyLinearVelocity = Vector3.zero
            root.CFrame = CFrame.new(safePos)
            root.Anchored = true

            local started = os.clock()
            local recovered = false
            while isWalking and root.Parent and hum.Health > 0 do
                local pct = hum.Health / hum.MaxHealth * 100
                zoneStatus.Text = string.format("Zone: SAFE - HP %d%% (back at %d%%)", math.floor(pct), math.floor(backPct))
                if pct >= backPct then recovered = true break end
                if os.clock() - started > 120 then break end -- HP isn't recovering, give up waiting
                AIOHUB.wait(0.25)
            end

            if root.Parent then
                root.Anchored = false
                root.CFrame = returnCF
                root.AssemblyLinearVelocity = Vector3.zero
            end
            retreatRoot, retreatCF = nil, nil
            return recovered
        end

        local pausedFor = nil
        while isWalking do
            local who = zonePausedBy()
            if who then
                -- step aside: stop walking and let the other feature drive
                if pausedFor ~= who then
                    pausedFor = who
                    log("Zone", "Paused while " .. tostring(who) .. " runs", "info")
                    local c = player.Character
                    local h = c and c:FindFirstChildOfClass("Humanoid")
                    local r = c and c:FindFirstChild("HumanoidRootPart")
                    if h and r then h:MoveTo(r.Position) h.AutoRotate = true end
                end
                zoneStatus.Text = "Zone: Paused for " .. tostring(who) .. "..."
                AIOHUB.wait(0.25)
            else
            if pausedFor then
                -- back to mining: fresh path, and the pause doesn't count toward the target timeout
                log("Zone", tostring(pausedFor) .. " done, back to mining", "ok")
                pausedFor = nil
                waypoints, lastPathTime, lastPos, stuckCount, totalStuck = nil, 0, nil, 0, 0
                sidestepUntil = 0
                targetSince = os.clock()
                lastScanTime = 0
            end
            local now = os.clock()
            if now - lastScanTime > 2 then
                cachedTargets = refreshGlobalTargets()
                prioSet = parseNames(zonePriorityInput.Text)
                hasPriority = false
                for _, t in ipairs(cachedTargets) do
                    if prioSet[t.Name:lower()] and (blacklist[t] or 0) < now and isTargetAlive(t) then
                        local tp = getModelPos(t)
                        if tp and inBounds(tp) then hasPriority = true break end
                    end
                end
                lastScanTime = now
            end

            local char = player.Character
            local myRoot = char and char:FindFirstChild("HumanoidRootPart")
            local myHum = char and char:FindFirstChildOfClass("Humanoid")

            if myRoot and myHum and myHum.Health > 0 then
                myHum.AutoRotate = false
                boostJump(myHum)

                -- Low HP check
                if safeEnabled and now > safeCooldownUntil and myHum.MaxHealth > 0 then
                    local lowPct = math.clamp(tonumber(zoneLowBox.Text) or 50, 1, 99)
                    if myHum.Health / myHum.MaxHealth * 100 < lowPct then
                        local recovered = retreat(myRoot, myHum)
                        safeCooldownUntil = os.clock() + (recovered and 3 or 15)
                        -- fresh start after coming back
                        waypoints, lastPathTime, lastPos, stuckCount = nil, 0, nil, 0
                        targetSince = os.clock()
                        now = os.clock()
                    end
                end
                -- Never swim (shallow rocks near the surface): stay on our feet / sink to the rock
                if myHum:GetStateEnabled(Enum.HumanoidStateType.Swimming) then
                    myHum:SetStateEnabled(Enum.HumanoidStateType.Swimming, false)
                end
                if myHum:GetState() == Enum.HumanoidStateType.Swimming then
                    myHum:ChangeState(Enum.HumanoidStateType.Running)
                end
                -- Out of zone: bring us back to the center
                if not freeMode and not isPosInBounds(myRoot.Position) then
                    local c = getZoneCenter()
                    myRoot.CFrame = CFrame.new(c.X, myRoot.Position.Y + 1, c.Z)
                    AIOHUB.wait(0.1)
                end

                -- Drop the current target if it's gone, out of bounds, or stuck
                if currentTarget then
                    local pos = isTargetAlive(currentTarget) and getModelPos(currentTarget)
                    if not pos or not inBounds(pos) then
                        currentTarget = nil
                        lastScanTime = 0 -- rescan now: go straight to the next one
                    elseif hasPriority and not prioSet[currentTarget.Name:lower()]
                        and Vector3.new(pos.X - myRoot.Position.X, 0, pos.Z - myRoot.Position.Z).Magnitude > STOP_DIST + 2 then
                        currentTarget = nil -- a priority ore showed up and we haven't started on this one
                    elseif now - targetSince > (freeMode and 60 or TARGET_TIMEOUT) then
                        log("Zone", "Skipping " .. currentTarget.Name .. " for a while (stuck or timed out)", "warn") blacklist[currentTarget] = now + BLACKLIST_TIME
                        currentTarget = nil
                    end
                end

                -- Pick the nearest new target only when we have none
                if not currentTarget then
                    local bestPrio, bestPrioDist = nil, math.huge
                    local bestAny, bestAnyDist = nil, math.huge
                    for _, target in ipairs(cachedTargets) do
                        if (blacklist[target] or 0) < now and isTargetAlive(target) then
                            local pos = getModelPos(target)
                            if pos and inBounds(pos) then
                                local dist = (myRoot.Position - pos).Magnitude
                                if prioSet[target.Name:lower()] then
                                    -- earlier in the priority list wins, then the nearest
                                    dist = dist + (prioSet[target.Name:lower()] - 1) * 100000
                                    if dist < bestPrioDist then bestPrio, bestPrioDist = target, dist end
                                elseif dist < bestAnyDist then
                                    bestAny, bestAnyDist = target, dist
                                end
                            end
                        end
                    end
                    currentTarget = bestPrio or bestAny -- priority ores always win
                    if currentTarget then log("Zone", "New target: " .. currentTarget.Name) end
                    targetSince = now
                end

                -- New target: throw away the old path
                if currentTarget ~= pathTarget then
                    pathTarget = currentTarget
                    waypoints = nil
                    lastPathTime = 0
                    pathFails = 0
                    sidestepUntil = 0
                    stuckCount, totalStuck = 0, 0
                end

                local moving = false
                AIOHUB.zonePin, AIOHUB.zoneFace = nil, nil

                if currentTarget then
                    local pos = getModelPos(currentTarget)
                    if pos then
                        if teleportMode then
                            zoneStatus.Text = "Zone: Teleport -> " .. currentTarget.Name
                            -- stand BESIDE the ore on its floor level (on top of big ones the swings miss)
                            -- (long ones like Shipwrecks: go to the NEAREST point of the hull, not a circle around the center)
                            local okB, bcf, bsize = pcall(function() return currentTarget:GetBoundingBox() end)
                            if not (okB and bcf and bsize) then bcf, bsize = CFrame.new(pos), Vector3.new(4, 4, 4) end
                            local floorY = bcf.Position.Y - bsize.Y / 2
                            local hx, hz = bsize.X / 2, bsize.Z / 2
                            local lp = bcf:PointToObjectSpace(myRoot.Position)
                            local cx, cz = math.clamp(lp.X, -hx, hx), math.clamp(lp.Z, -hz, hz)
                            local inside = math.abs(lp.X) < hx and math.abs(lp.Z) < hz
                            local nx, nz = lp.X - cx, lp.Z - cz
                            if inside then -- above/inside it: step out through the closest side
                                if hx - math.abs(lp.X) < hz - math.abs(lp.Z) then
                                    cx = (lp.X >= 0 and 1 or -1) * hx nx, nz = cx, 0
                                else
                                    cz = (lp.Z >= 0 and 1 or -1) * hz nx, nz = 0, cz
                                end
                            end
                            local edge = bcf:PointToWorldSpace(Vector3.new(cx, 0, cz))
                            local out = bcf:VectorToWorldSpace(Vector3.new(nx, 0, nz))
                            out = Vector3.new(out.X, 0, out.Z)
                            out = out.Magnitude > 0.01 and out.Unit or Vector3.new(1, 0, 0)
                            local stand = Vector3.new(edge.X, floorY, edge.Z) + out * 1.5
                            AIOHUB.zoneFace = Vector3.new(edge.X, myRoot.Position.Y, edge.Z)
                            local off = Vector3.new(myRoot.Position.X - stand.X, 0, myRoot.Position.Z - stand.Z).Magnitude
                            if inside or off > 3 or math.abs(myRoot.Position.Y - floorY) > 10 then
                                teleportTo(stand)
                            end
                            -- underwater preset on: stay pinned there (the water would float us up out of reach)
                            if zoneTargetInput.Text:find("Shipwreck", 1, true) then
                                AIOHUB.zonePin = stand + Vector3.new(0, 3, 0)
                            end
                        else
                            zoneStatus.Text = "Zone: Walking to " .. currentTarget.Name
                            local flat = Vector3.new(pos.X - myRoot.Position.X, 0, pos.Z - myRoot.Position.Z).Magnitude
                            if flat < STOP_DIST and math.abs(pos.Y - myRoot.Position.Y) < 8 then
                                myHum:MoveTo(myRoot.Position) -- arrived
                            else
                                moving = true
                                walkToward(pos, currentTarget, myHum, myRoot)
                            end
                        end
                    end
                else
                    zoneStatus.Text = "Zone: Waiting for ore..."
                    if freeMode or teleportMode then
                        myHum:MoveTo(myRoot.Position)
                    else
                        local c = getZoneCenter()
                        local centerPos = Vector3.new(c.X, myRoot.Position.Y, c.Z)
                        if (centerPos - myRoot.Position).Magnitude > 4 then
                            myHum:MoveTo(centerPos)
                        end
                    end
                end

                -- Always face the ore we're working on
                if currentTarget then
                    local facePos = AIOHUB.zoneFace or getModelPos(currentTarget)
                    if facePos then faceTarget(myRoot, facePos) end
                end

                -- Stuck handling, escalating: jump -> new path -> sidestep -> give up on this ore
                if now - lastStuckCheck > 0.5 then
                    if moving and lastPos and (myRoot.Position - lastPos).Magnitude < 0.8 then
                        stuckCount = stuckCount + 1
                        totalStuck = totalStuck + 1
                        doJump(myHum)
                        if stuckCount == 2 then
                            waypoints = nil
                            lastPathTime = 0
                        elseif stuckCount == 3 then
                            sidestepPos = myRoot.Position + myRoot.CFrame.RightVector * (8 * sideDir)
                            sidestepUntil = now + 1
                            sideDir = -sideDir
                        elseif stuckCount >= 4 then
                            stuckCount = 0
                        end
                        -- Unreachable: skip this ore for a while
                        if currentTarget and (totalStuck >= 12 or pathFails >= 3) then
                            log("Zone", "Skipping " .. currentTarget.Name .. " for a while (stuck or timed out)", "warn") blacklist[currentTarget] = now + BLACKLIST_TIME
                            currentTarget = nil
                            totalStuck, pathFails = 0, 0
                        end
                    else
                        stuckCount = 0
                    end
                    lastPos = myRoot.Position
                    lastStuckCheck = now
                end
            end
            AIOHUB.wait(0.1)
            end -- not paused
        end
    end)
    updateZoneStatus()
end

AIOHUB.on(zoneWalkBtn.MouseButton1Click, function()
    if isWalking then stopZoneMover() else startZoneMover() end
end)

local function renderZoneDropdown()
    for _, c in ipairs(zoneDropContainer:GetChildren()) do if c:IsA("Frame") then c:Destroy() end end
    for name, code in pairs(customZones) do
        local frame = Instance.new("Frame", zoneDropContainer)
        frame.Size, frame.BackgroundTransparency = UDim2.new(1, 0, 0, 26), 1
        
        local sel = Instance.new("TextButton", frame)
        sel.Size, sel.BackgroundColor3, sel.BorderSizePixel = UDim2.new(1, -30, 1, 0), Color3.fromRGB(28, 30, 31), 0
        sel.Text, sel.TextColor3, sel.Font, sel.TextSize, sel.TextXAlignment = "  "..name, Color3.fromRGB(210, 210, 210), Enum.Font.Gotham, 12, Enum.TextXAlignment.Left
        Instance.new("UICorner", sel).CornerRadius = UDim.new(0, 4)
        
        local del = Instance.new("TextButton", frame)
        del.Size, del.Position, del.BackgroundColor3, del.BorderSizePixel = UDim2.new(0, 26, 1, 0), UDim2.new(1, -26, 0, 0), Color3.fromRGB(50, 25, 25), 0
        del.Text, del.TextColor3, del.Font, del.TextSize = "✕", Color3.fromRGB(240, 100, 100), Enum.Font.GothamBold, 11
        Instance.new("UICorner", del).CornerRadius = UDim.new(0, 4)
        
        AIOHUB.on(sel.MouseButton1Click, function()
            local s = string.split(code, "|")
            local cA, cB = string.split(s[1], ","), string.split(s[2], ",")
            cornerA = Vector3.new(tonumber(cA[1]), tonumber(cA[2]), tonumber(cA[3]))
            cornerB = Vector3.new(tonumber(cB[1]), tonumber(cB[2]), tonumber(cB[3]))
            updateZoneVisuals() updateZoneStatus()
            zoneDropHeader.Text = name .. "  ▲"
            zoneDropOpen = false
            zoneDropContainer:TweenSize(UDim2.new(0, 220, 0, 0), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true, function() zoneDropContainer.Visible = false end)
        end)
        
        AIOHUB.on(del.MouseButton1Click, function()
            customZones[name] = nil
            saveWithNotice("ZoneWalker_SavedAreas.json", customZones, "(deleted)")
            if zoneDropHeader.Text == name .. "  ▲" then zoneDropHeader.Text = "Select Saved Area  ▼" cornerA, cornerB = nil, nil updateZoneVisuals() updateZoneStatus() end
            renderZoneDropdown()
        end)
    end
    zoneDropContainer.CanvasSize = UDim2.new(0, 0, 0, zoneListLayout.AbsoluteContentSize.Y)
end

AIOHUB.on(zoneDropHeader.MouseButton1Click, function()
    zoneDropOpen = not zoneDropOpen
    if zoneDropOpen then
        zoneDropContainer.Visible = true
        zoneDropContainer:TweenSize(UDim2.new(0, 220, 0, 110), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true)
        zoneDropHeader.Text = string.gsub(zoneDropHeader.Text, "▼", "▲")
    else
        zoneDropContainer:TweenSize(UDim2.new(0, 220, 0, 0), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true, function() zoneDropContainer.Visible = false end)
        zoneDropHeader.Text = string.gsub(zoneDropHeader.Text, "▲", "▼")
    end
end)

AIOHUB.on(zoneSaveBtn.MouseButton1Click, function()
    local name = zoneSaveInput.Text:gsub("^%s*(.-)%s*$", "%1")
    if name == "" then notify("Type a name first", true) return end
    if not cornerA or not cornerB then notify("Set both corners first (Numpad 7 / 8)", true) return end
    customZones[name] = string.format("%.1f,%.1f,%.1f|%.1f,%.1f,%.1f", cornerA.X, cornerA.Y, cornerA.Z, cornerB.X, cornerB.Y, cornerB.Z)
    saveWithNotice("ZoneWalker_SavedAreas.json", customZones, "area '" .. name .. "'")
    renderZoneDropdown()
    zoneSaveInput.Text = ""
    zoneStatus.Text = "Saved '" .. name .. "'"
end)
renderZoneDropdown()

end -- section

-- ==========================================
-- [3] MULTI-TARGET CLICKER UI & LOGIC
-- ==========================================
-- Shared with other sections:
local clickPoints, drawDots, isClicking, startClicker, stopClicker
do
local clickStatus = Instance.new("TextLabel")
clickStatus.Size = UDim2.new(1, 0, 0, 20)
clickStatus.Position = UDim2.new(0, 0, 0, 5)
clickStatus.BackgroundTransparency = 1
clickStatus.Text = "Points: 0 | Status: Idle"
clickStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
clickStatus.Font = Enum.Font.Gotham
clickStatus.TextSize = 12
clickStatus.Parent = clickerFrame

local clickToggleBtn = Instance.new("TextButton")
clickToggleBtn.Size = UDim2.new(0, 220, 0, 35)
clickToggleBtn.Position = UDim2.new(0.5, -110, 0, 30)
clickToggleBtn.BackgroundColor3 = Color3.fromRGB(41, 98, 77)
clickToggleBtn.Text = "Toggle Clicker (R-Ctrl)"
clickToggleBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
clickToggleBtn.Font = Enum.Font.GothamBold
clickToggleBtn.TextSize = 13
clickToggleBtn.Parent = clickerFrame
clickToggleBtn:SetAttribute("Lever", "CLICKER")
Instance.new("UICorner", clickToggleBtn).CornerRadius = UDim.new(0, 6)

local clickSpeed = Instance.new("TextBox")
clickSpeed.Size = UDim2.new(0, 105, 0, 32)
clickSpeed.Position = UDim2.new(0.5, -110, 0, 75)
clickSpeed.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
clickSpeed.TextColor3 = Color3.fromRGB(255, 255, 255)
clickSpeed.Text = "0.1"
clickSpeed.Font = Enum.Font.Gotham
clickSpeed.TextSize = 12
clickSpeed.PlaceholderText = "Delay (s)"
clickSpeed.Parent = clickerFrame
Instance.new("UICorner", clickSpeed).CornerRadius = UDim.new(0, 6)

local clickClearBtn = Instance.new("TextButton")
clickClearBtn.Size = UDim2.new(0, 105, 0, 32)
clickClearBtn.Position = UDim2.new(0.5, 5, 0, 75)
clickClearBtn.BackgroundColor3 = Color3.fromRGB(140, 50, 50)
clickClearBtn.Text = "Clear Points"
clickClearBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
clickClearBtn.Font = Enum.Font.GothamBold
clickClearBtn.TextSize = 12
clickClearBtn.Parent = clickerFrame
Instance.new("UICorner", clickClearBtn).CornerRadius = UDim.new(0, 6)

local clickDropHeader = Instance.new("TextButton")
clickDropHeader.Size = UDim2.new(0, 220, 0, 32)
clickDropHeader.Position = UDim2.new(0.5, -110, 0, 120)
clickDropHeader.BackgroundColor3 = Color3.fromRGB(34, 39, 46)
clickDropHeader.Text = "Select Saved Set  ▼"
clickDropHeader.TextColor3 = Color3.fromRGB(200, 215, 230)
clickDropHeader.Font = Enum.Font.GothamSemibold
clickDropHeader.TextSize = 12
clickDropHeader.Parent = clickerFrame
Instance.new("UICorner", clickDropHeader).CornerRadius = UDim.new(0, 6)

local clickDropContainer = Instance.new("ScrollingFrame")
clickDropContainer.Size = UDim2.new(0, 220, 0, 0)
clickDropContainer.Position = UDim2.new(0.5, -110, 0, 155)
clickDropContainer.BackgroundColor3 = Color3.fromRGB(18, 19, 20)
clickDropContainer.BorderSizePixel = 0
clickDropContainer.ZIndex = 5
clickDropContainer.AutomaticCanvasSize = Enum.AutomaticSize.Y
clickDropContainer.ScrollBarThickness = 4
clickDropContainer.Visible = false
clickDropContainer.Parent = clickerFrame
Instance.new("UICorner", clickDropContainer).CornerRadius = UDim.new(0, 6)
local clickListLayout = Instance.new("UIListLayout")
clickListLayout.Padding = UDim.new(0, 3)
clickListLayout.Parent = clickDropContainer

local clickSaveInput = Instance.new("TextBox")
clickSaveInput.Size = UDim2.new(0, 135, 0, 32)
clickSaveInput.Position = UDim2.new(0.5, -110, 0, 160)
clickSaveInput.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
clickSaveInput.TextColor3 = Color3.fromRGB(255, 255, 255)
clickSaveInput.Text = ""
clickSaveInput.PlaceholderText = "Preset Name..."
clickSaveInput.Font = Enum.Font.Gotham
clickSaveInput.TextSize = 12
clickSaveInput.ClearTextOnFocus = false
clickSaveInput.Parent = clickerFrame
Instance.new("UICorner", clickSaveInput).CornerRadius = UDim.new(0, 6)

local clickSaveBtn = Instance.new("TextButton")
clickSaveBtn.Size = UDim2.new(0, 80, 0, 32)
clickSaveBtn.Position = UDim2.new(0.5, 30, 0, 160)
clickSaveBtn.BackgroundColor3 = Color3.fromRGB(34, 66, 96)
clickSaveBtn.Text = "Save Set"
clickSaveBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
clickSaveBtn.Font = Enum.Font.GothamBold
clickSaveBtn.TextSize = 12
clickSaveBtn.Parent = clickerFrame
Instance.new("UICorner", clickSaveBtn).CornerRadius = UDim.new(0, 6)

local clickLegend = Instance.new("TextLabel")
clickLegend.Size = UDim2.new(1, 0, 0, 100)
clickLegend.Position = UDim2.new(0, 0, 0, 205)
clickLegend.BackgroundTransparency = 1
clickLegend.Text = "CONTROLS:\n[Right Shift] - Add target point\n[Right Ctrl] - FORCE Kill / Start\n\nPoints are clicked in numerical order."
clickLegend.TextColor3 = Color3.fromRGB(130, 140, 150)
clickLegend.Font = Enum.Font.Gotham
clickLegend.TextSize = 11
clickLegend.LineHeight = 1.3
clickLegend.Parent = clickerFrame

local dotFolder = Instance.new("Folder")
dotFolder.Name = "ClickPoints"
dotFolder.Parent = screenGui

clickPoints = {} 
isClicking = false
local clickThread = nil
local clickDropOpen = false

local function updateClickStatus()
    local mode = isClicking and "CLICKING" or "Idle"
    clickStatus.Text = string.format("Points: %d | Status: %s", #clickPoints, mode)
    clickStatus.TextColor3 = isClicking and Color3.fromRGB(100, 255, 100) or Color3.fromRGB(150, 150, 150)
    clickToggleBtn.BackgroundColor3 = isClicking and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
end

function drawDots()
    dotFolder:ClearAllChildren()
    for i, pt in ipairs(clickPoints) do
        local dot = Instance.new("Frame", dotFolder)
        dot.Size, dot.Position, dot.AnchorPoint = UDim2.new(0, 16, 0, 16), UDim2.new(0, pt.X, 0, pt.Y), Vector2.new(0.5, 0.5)
        dot.BackgroundColor3, dot.BorderSizePixel = Color3.fromRGB(255, 80, 80), 0
        Instance.new("UICorner", dot).CornerRadius = UDim.new(1, 0)
        local num = Instance.new("TextLabel", dot)
        num.Size, num.BackgroundTransparency, num.Text = UDim2.new(1, 0, 1, 0), 1, tostring(i)
        num.TextColor3, num.Font, num.TextSize = Color3.fromRGB(255, 255, 255), Enum.Font.GothamBold, 10
    end
    updateClickStatus()
end

function stopClicker()
    if not isClicking then return end
    isClicking = false
    if clickThread then task.cancel(clickThread) clickThread = nil end
    updateClickStatus()
end

function startClicker()
    if #clickPoints == 0 then return end
    isClicking = true
    clickThread = AIOHUB.spawn(function()
        while isClicking do
            local delayTime = tonumber(clickSpeed.Text) or 0.1
            for _, pt in ipairs(clickPoints) do
                if not isClicking then break end
                VirtualInputManager:SendMouseButtonEvent(pt.X, pt.Y, 0, true, game, 1)
                AIOHUB.wait(0.01)
                VirtualInputManager:SendMouseButtonEvent(pt.X, pt.Y, 0, false, game, 1)
                AIOHUB.wait(delayTime)
            end
        end
    end)
    updateClickStatus()
end

AIOHUB.on(clickToggleBtn.MouseButton1Click, function()
    if isClicking then stopClicker() else startClicker() end
end)

AIOHUB.on(clickClearBtn.MouseButton1Click, function()
    stopClicker()
    clickPoints = {} drawDots()
end)

local function renderClickDropdown()
    for _, c in ipairs(clickDropContainer:GetChildren()) do if c:IsA("Frame") then c:Destroy() end end
    for name, pData in pairs(savedSets) do
        local frame = Instance.new("Frame", clickDropContainer)
        frame.Size, frame.BackgroundTransparency = UDim2.new(1, 0, 0, 26), 1
        
        local sel = Instance.new("TextButton", frame)
        sel.Size, sel.BackgroundColor3, sel.BorderSizePixel = UDim2.new(1, -30, 1, 0), Color3.fromRGB(28, 30, 31), 0
        sel.Text, sel.TextColor3, sel.Font, sel.TextSize, sel.TextXAlignment = "  "..name.." ("..#pData.." pts)", Color3.fromRGB(210, 210, 210), Enum.Font.Gotham, 11, Enum.TextXAlignment.Left
        Instance.new("UICorner", sel).CornerRadius = UDim.new(0, 4)
        
        local del = Instance.new("TextButton", frame)
        del.Size, del.Position, del.BackgroundColor3, del.BorderSizePixel = UDim2.new(0, 26, 1, 0), UDim2.new(1, -26, 0, 0), Color3.fromRGB(50, 25, 25), 0
        del.Text, del.TextColor3, del.Font, del.TextSize = "✕", Color3.fromRGB(240, 100, 100), Enum.Font.GothamBold, 11
        Instance.new("UICorner", del).CornerRadius = UDim.new(0, 4)
        
        AIOHUB.on(sel.MouseButton1Click, function()
            clickPoints = {} for _, pt in ipairs(pData) do table.insert(clickPoints, {X=pt.X, Y=pt.Y}) end
            drawDots() clickDropHeader.Text = name .. "  ▲" clickDropOpen = false
            clickDropContainer:TweenSize(UDim2.new(0, 220, 0, 0), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true, function() clickDropContainer.Visible = false end)
        end)
        
        AIOHUB.on(del.MouseButton1Click, function()
            savedSets[name] = nil saveWithNotice("MultiClicker_SavedSets.json", savedSets, "(deleted)")
            if clickDropHeader.Text == name .. "  ▲" then clickDropHeader.Text = "Select Saved Set  ▼" clickPoints = {} drawDots() end
            renderClickDropdown()
        end)
    end
    clickDropContainer.CanvasSize = UDim2.new(0, 0, 0, clickListLayout.AbsoluteContentSize.Y)
end

AIOHUB.on(clickDropHeader.MouseButton1Click, function()
    clickDropOpen = not clickDropOpen
    if clickDropOpen then
        clickDropContainer.Visible = true
        clickDropContainer:TweenSize(UDim2.new(0, 220, 0, 110), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true)
        clickDropHeader.Text = string.gsub(clickDropHeader.Text, "▼", "▲")
    else
        clickDropContainer:TweenSize(UDim2.new(0, 220, 0, 0), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true, function() clickDropContainer.Visible = false end)
        clickDropHeader.Text = string.gsub(clickDropHeader.Text, "▲", "▼")
    end
end)

AIOHUB.on(clickSaveBtn.MouseButton1Click, function()
    local name = clickSaveInput.Text:gsub("^%s*(.-)%s*$", "%1")
    if name == "" then notify("Type a name first", true) return end
    if #clickPoints == 0 then notify("Add points first (Right Shift)", true) return end
    local copy = {}
    for _, pt in ipairs(clickPoints) do table.insert(copy, {X = pt.X, Y = pt.Y}) end
    savedSets[name] = copy
    saveWithNotice("MultiClicker_SavedSets.json", savedSets, "set '" .. name .. "'")
    renderClickDropdown() clickSaveInput.Text = "" clickDropHeader.Text = name .. "  ▼"
end)
renderClickDropdown()

end -- section

-- ==========================================
-- [4] MACRO RECORDER (keys, phantom clicks, movement, camera)
-- ==========================================
-- Shared with other sections:
local isOverHub, isPlaying, isRecording, loopMacro, macroCamera, macroMouse, macroMovement, phantom
local startPlayback, startRecording, stopPlayback, stopRecording, updateMacroButtons
do
local RunService = game:GetService("RunService")
local savedMacros = loadFile("MacroRecorder_Saved.json")

local function macroButton(text, x, y, w, color)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, w or 107, 0, 30)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = color or Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Font = Enum.Font.GothamBold
    b.TextSize = 12
    b.Parent = macroFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end

local macroStatus = Instance.new("TextLabel")
macroStatus.Size = UDim2.new(1, 0, 0, 20)
macroStatus.Position = UDim2.new(0, 0, 0, 5)
macroStatus.BackgroundTransparency = 1
macroStatus.Text = "Macro: Idle"
macroStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
macroStatus.Font = Enum.Font.Gotham
macroStatus.TextSize = 12
macroStatus.Parent = macroFrame

local macroRecBtn = macroButton("Record", -110, 30, 107, Color3.fromRGB(140, 50, 50))
local macroPlayBtn = macroButton("Play", 3, 30, 107, Color3.fromRGB(41, 98, 77))
macroRecBtn:SetAttribute("Lever", "RECORD")
macroPlayBtn:SetAttribute("Lever", "PLAYBACK")
local macroLoopBtn = macroButton("", -110, 68)
local macroMoveBtn = macroButton("", 3, 68)
local macroMouseBtn = macroButton("", -110, 102)
local macroCamBtn = macroButton("", 3, 102)
for _, b in ipairs({macroLoopBtn, macroMoveBtn, macroMouseBtn, macroCamBtn}) do
    b.Font = Enum.Font.GothamSemibold
    b.TextSize = 11
    b.TextColor3 = Color3.fromRGB(200, 215, 230)
end

local macroInfo = Instance.new("TextLabel")
macroInfo.Size = UDim2.new(1, 0, 0, 18)
macroInfo.Position = UDim2.new(0, 0, 0, 137)
macroInfo.BackgroundTransparency = 1
macroInfo.Text = "No macro loaded"
macroInfo.TextColor3 = Color3.fromRGB(130, 140, 150)
macroInfo.Font = Enum.Font.Gotham
macroInfo.TextSize = 11
macroInfo.Parent = macroFrame

local macroDropHeader = macroButton("Select Saved Macro  ▼", -110, 160, 220)
macroDropHeader.Font = Enum.Font.GothamSemibold
macroDropHeader.TextColor3 = Color3.fromRGB(200, 215, 230)

local macroDropContainer = Instance.new("ScrollingFrame")
macroDropContainer.Size = UDim2.new(0, 220, 0, 0)
macroDropContainer.Position = UDim2.new(0.5, -110, 0, 193)
macroDropContainer.BackgroundColor3 = Color3.fromRGB(18, 19, 20)
macroDropContainer.BorderSizePixel = 0
macroDropContainer.ZIndex = 5
macroDropContainer.AutomaticCanvasSize = Enum.AutomaticSize.Y
macroDropContainer.ScrollBarThickness = 4
macroDropContainer.Visible = false
macroDropContainer.Parent = macroFrame
Instance.new("UICorner", macroDropContainer).CornerRadius = UDim.new(0, 6)
local macroListLayout = Instance.new("UIListLayout")
macroListLayout.Padding = UDim.new(0, 3)
macroListLayout.Parent = macroDropContainer

local macroSaveInput = Instance.new("TextBox")
macroSaveInput.Size = UDim2.new(0, 135, 0, 30)
macroSaveInput.Position = UDim2.new(0.5, -110, 0, 198)
macroSaveInput.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
macroSaveInput.TextColor3 = Color3.fromRGB(255, 255, 255)
macroSaveInput.Text = ""
macroSaveInput.PlaceholderText = "Macro name..."
macroSaveInput.Font = Enum.Font.Gotham
macroSaveInput.TextSize = 12
macroSaveInput.ClearTextOnFocus = false
macroSaveInput.Parent = macroFrame
Instance.new("UICorner", macroSaveInput).CornerRadius = UDim.new(0, 6)

local macroSaveBtn = macroButton("Save", 30, 198, 80, Color3.fromRGB(34, 66, 96))

local macroReturnBtn = macroButton("", -110, 236)
macroReturnBtn.Font = Enum.Font.GothamSemibold
macroReturnBtn.TextSize = 11
macroReturnBtn.TextColor3 = Color3.fromRGB(200, 215, 230)

local macroWaitLabel = Instance.new("TextLabel")
macroWaitLabel.Size = UDim2.new(0, 60, 0, 30)
macroWaitLabel.Position = UDim2.new(0.5, 3, 0, 236)
macroWaitLabel.BackgroundTransparency = 1
macroWaitLabel.Text = "Loop wait (s)"
macroWaitLabel.TextColor3 = Color3.fromRGB(150, 160, 170)
macroWaitLabel.Font = Enum.Font.Gotham
macroWaitLabel.TextSize = 10
macroWaitLabel.TextXAlignment = Enum.TextXAlignment.Left
macroWaitLabel.Parent = macroFrame

local macroWaitBox = Instance.new("TextBox")
macroWaitBox.Size = UDim2.new(0, 45, 0, 30)
macroWaitBox.Position = UDim2.new(0.5, 65, 0, 236)
macroWaitBox.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
macroWaitBox.TextColor3 = Color3.fromRGB(255, 255, 255)
macroWaitBox.Text = "0"
macroWaitBox.Font = Enum.Font.Gotham
macroWaitBox.TextSize = 12
macroWaitBox.ClearTextOnFocus = false
macroWaitBox.Parent = macroFrame
Instance.new("UICorner", macroWaitBox).CornerRadius = UDim.new(0, 6)

local macroDragBtn = macroButton("", -110, 272, 220)
macroDragBtn.Font = Enum.Font.GothamSemibold
macroDragBtn.TextSize = 11
macroDragBtn.TextColor3 = Color3.fromRGB(200, 215, 230)

local macroLegend = Instance.new("TextLabel")
macroLegend.Size = UDim2.new(1, -10, 0, 100)
macroLegend.Position = UDim2.new(0, 5, 0, 308)
macroLegend.BackgroundTransparency = 1
macroLegend.Text = "CONTROLS:\n[Numpad +] Start / stop recording\n[Numpad -] Play / stop macro\n[Numpad *] Toggle loop\n\nRecords keys, mouse clicks, movement and camera.\nClicks on this hub are not recorded."
macroLegend.TextColor3 = Color3.fromRGB(130, 140, 150)
macroLegend.Font = Enum.Font.Gotham
macroLegend.TextSize = 11
macroLegend.LineHeight = 1.2
macroLegend.TextWrapped = true
macroLegend.Parent = macroFrame

-- Phantom cursor ring shown where replayed clicks land
phantom = Instance.new("Frame")
phantom.Size = UDim2.new(0, 18, 0, 18)
phantom.AnchorPoint = Vector2.new(0.5, 0.5)
phantom.BackgroundTransparency = 1
phantom.Visible = false
phantom.ZIndex = 10
phantom.Parent = screenGui
Instance.new("UICorner", phantom).CornerRadius = UDim.new(1, 0)
local phantomStroke = Instance.new("UIStroke")
phantomStroke.Color = Color3.fromRGB(255, 220, 80)
phantomStroke.Thickness = 2
phantomStroke.Parent = phantom

local currentMacro = nil -- {duration, events = {}, frames = {}}
isRecording, isPlaying = false, false
loopMacro, macroMovement, macroMouse, macroCamera = false, true, true, true
local macroReturn = true
local macroDrag = true
local recConns = {}
local playThread = nil
local heldKeys, heldMouse = {}, {}

local MOVE_KEYS = {
    W = true, A = true, S = true, D = true,
    Up = true, Down = true, Left = true, Right = true,
}
local IGNORE_KEYS = {
    End = true, Insert = true, RightShift = true, RightControl = true, LeftControl = true, Home = true, PageDown = true,
    KeypadZero = true, KeypadOne = true, KeypadTwo = true, KeypadThree = true,
    KeypadFour = true, KeypadFive = true, KeypadSix = true, KeypadSeven = true,
    KeypadEight = true, KeypadNine = true, KeypadPlus = true, KeypadMinus = true,
    KeypadMultiply = true,
}

local function cfToTable(cf) return {cf:GetComponents()} end
local function tableToCf(t) return CFrame.new(table.unpack(t)) end

function updateMacroButtons()
    macroLoopBtn.Text = loopMacro and "Loop: ON" or "Loop: OFF"
    macroMoveBtn.Text = macroMovement and "Movement: ON" or "Movement: OFF"
    macroMouseBtn.Text = macroMouse and "Mouse: ON" or "Mouse: OFF"
    macroCamBtn.Text = macroCamera and "Camera: ON" or "Camera: OFF"
    macroReturnBtn.Text = macroReturn and "Return to start: ON" or "Return to start: OFF"
    macroDragBtn.Text = macroDrag and "Mouse drags: ON" or "Mouse drags: OFF"
    macroRecBtn.Text = isRecording and "Stop Recording" or "Record"
    macroPlayBtn.Text = isPlaying and "Stop" or "Play"
    macroPlayBtn.BackgroundColor3 = isPlaying and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)

    if isRecording then
        macroStatus.Text = "Macro: RECORDING"
        macroStatus.TextColor3 = Color3.fromRGB(255, 90, 90)
    elseif isPlaying then
        macroStatus.Text = loopMacro and "Macro: PLAYING (loop)" or "Macro: PLAYING"
        macroStatus.TextColor3 = Color3.fromRGB(100, 220, 100)
    else
        macroStatus.Text = "Macro: Idle"
        macroStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
    end

    if currentMacro then
        macroInfo.Text = string.format("Length: %.1fs | Inputs: %d | Frames: %d",
            currentMacro.duration, #currentMacro.events, #currentMacro.frames)
    else
        macroInfo.Text = "No macro loaded"
    end
end

function isOverHub(pos)
    if not mainFrame.Visible then return false end
    local p, sz = mainFrame.AbsolutePosition, mainFrame.AbsoluteSize
    return pos.X >= p.X and pos.X <= p.X + sz.X and pos.Y >= p.Y and pos.Y <= p.Y + sz.Y
end

-- Teleport to where the macro's recording started
local function teleportToMacroStart(m)
    if not m or not m.frames or #m.frames == 0 then return end
    local char = player.Character
    local root = char and char:FindFirstChild("HumanoidRootPart")
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not root then return end
    if hum then hum:MoveTo(root.Position) end
    root.AssemblyLinearVelocity = Vector3.zero
    root.CFrame = tableToCf(m.frames[1].cf)
end

-- ---------- RECORDING ----------
function stopRecording()
    if not isRecording then return end
    isRecording = false
    for _, c in ipairs(recConns) do c:Disconnect() end
    recConns = {}
    if currentMacro then
        log("Macro", string.format("Recorded %.1fs, %d inputs, %d frames", currentMacro.duration, #currentMacro.events, #currentMacro.frames), "ok")
    end
    if macroReturn then teleportToMacroStart(currentMacro) end
    updateMacroButtons()
end

function startRecording()
    if isRecording or isPlaying then return end
    local char = player.Character
    if not (char and char:FindFirstChild("HumanoidRootPart")) then return end

    local rec = {duration = 0, events = {}, frames = {}}
    currentMacro = rec
    isRecording = true
    local t0 = os.clock()
    local skipUp = {}
    local heldBtns = {}
    local lastMoveT = -1

    local function onInput(input, down)
        local t = os.clock() - t0
        if input.UserInputType == Enum.UserInputType.Keyboard then
            local name = input.KeyCode.Name
            if IGNORE_KEYS[name] or input.KeyCode == Enum.KeyCode.Unknown then return end
            if UserInputService:GetFocusedTextBox() then return end -- typing in chat / textboxes
            table.insert(rec.events, {t = t, kind = "key", key = name, down = down})
        elseif input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.MouseButton2 then
            local btn = (input.UserInputType == Enum.UserInputType.MouseButton1) and 0 or 1
            local pos = UserInputService:GetMouseLocation()
            if down and isOverHub(pos) then skipUp[btn] = true return end
            if not down and skipUp[btn] then skipUp[btn] = nil return end
            heldBtns[btn] = down or nil
            table.insert(rec.events, {t = t, kind = "mouse", btn = btn, down = down, x = pos.X, y = pos.Y})
        end
    end

    table.insert(recConns, AIOHUB.on(UserInputService.InputBegan, function(input) onInput(input, true) end))
    table.insert(recConns, AIOHUB.on(UserInputService.InputEnded, function(input) onInput(input, false) end))

    -- Mouse drags: record the path while a mouse button is held (~40 samples/sec)
    table.insert(recConns, AIOHUB.on(UserInputService.InputChanged, function(input)
        if input.UserInputType ~= Enum.UserInputType.MouseMovement then return end
        if not next(heldBtns) then return end
        local t = os.clock() - t0
        if t - lastMoveT < 0.025 then return end
        lastMoveT = t
        local pos = UserInputService:GetMouseLocation()
        table.insert(rec.events, {t = t, kind = "move", x = pos.X, y = pos.Y})
    end))

    local lastSample = -1
    table.insert(recConns, AIOHUB.on(RunService.Heartbeat, function()
        local t = os.clock() - t0
        rec.duration = t
        if t - lastSample < 0.05 then return end
        lastSample = t
        local c = player.Character
        local root = c and c:FindFirstChild("HumanoidRootPart")
        local cam = workspace.CurrentCamera
        if root and cam then
            table.insert(rec.frames, {
                t = t,
                cf = cfToTable(root.CFrame),
                cam = cfToTable(root.CFrame:ToObjectSpace(cam.CFrame)),
            })
        end
        if math.floor(t * 4) ~= math.floor((t - 0.05) * 4) then
            macroInfo.Text = string.format("Recording... %.1fs | Inputs: %d", t, #rec.events)
        end
    end))

    updateMacroButtons()
end

-- ---------- PLAYBACK ----------
local function sampleFrames(frames, t, i)
    i = i or 1
    while i < #frames and frames[i + 1].t <= t do i = i + 1 end
    local a, b = frames[i], frames[math.min(i + 1, #frames)]
    local alpha = 0
    if b.t > a.t then alpha = math.clamp((t - a.t) / (b.t - a.t), 0, 1) end
    return tableToCf(a.cf):Lerp(tableToCf(b.cf), alpha), tableToCf(a.cam):Lerp(tableToCf(b.cam), alpha), i
end

local function releaseHeld()
    for keyName in pairs(heldKeys) do
        pcall(function() VirtualInputManager:SendKeyEvent(false, Enum.KeyCode[keyName], false, game) end)
    end
    heldKeys = {}
    for btn, pos in pairs(heldMouse) do
        VirtualInputManager:SendMouseButtonEvent(pos.X, pos.Y, btn, false, game, 0)
    end
    heldMouse = {}
end

local function fireEvent(ev)
    if ev.kind == "key" then
        if macroMovement and MOVE_KEYS[ev.key] then return end -- recorded path handles walking
        local ok, kc = pcall(function() return Enum.KeyCode[ev.key] end)
        if not ok or not kc then return end
        VirtualInputManager:SendKeyEvent(ev.down, kc, false, game)
        heldKeys[ev.key] = ev.down or nil
    elseif ev.kind == "move" and macroMouse and macroDrag then
        VirtualInputManager:SendMouseMoveEvent(ev.x, ev.y, game)
        phantom.Position = UDim2.new(0, ev.x, 0, ev.y)
        phantom.Visible = true
    elseif ev.kind == "mouse" and macroMouse then
        VirtualInputManager:SendMouseButtonEvent(ev.x, ev.y, ev.btn, ev.down, game, 0)
        heldMouse[ev.btn] = ev.down and Vector2.new(ev.x, ev.y) or nil
        phantom.Position = UDim2.new(0, ev.x, 0, ev.y)
        phantom.Visible = true
        phantom.BackgroundTransparency = ev.down and 0.6 or 1
        phantom.BackgroundColor3 = Color3.fromRGB(255, 220, 80)
    end
end

local function cleanupPlayback()
    isPlaying = false
    releaseHeld()
    phantom.Visible = false
    local cam = workspace.CurrentCamera
    local char = player.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    local root = char and char:FindFirstChild("HumanoidRootPart")
    if cam then
        cam.CameraType = Enum.CameraType.Custom
        if hum then cam.CameraSubject = hum end
    end
    if hum and root then
        hum.AutoRotate = true
        hum:MoveTo(root.Position)
    end
    updateMacroButtons()
end

function stopPlayback()
    if not isPlaying then return end
    if playThread and coroutine.running() ~= playThread then
        task.cancel(playThread)
    end
    playThread = nil
    cleanupPlayback()
end

function startPlayback()
    if isPlaying or isRecording then return end
    local m = currentMacro
    if not m or (#m.events == 0 and #m.frames == 0) then
        macroStatus.Text = "Macro: Nothing recorded"
        return
    end

    isPlaying = true
    updateMacroButtons()
    log("Macro", string.format("Playing (loop %s, movement %s, mouse %s, camera %s)",
        tostring(loopMacro), tostring(macroMovement), tostring(macroMouse), tostring(macroCamera)), "ok")

    playThread = AIOHUB.spawn(function()
        repeat
            local char = player.Character
            local root = char and char:FindFirstChild("HumanoidRootPart")
            local hum = char and char:FindFirstChildOfClass("Humanoid")
            local cam = workspace.CurrentCamera
            local frames = m.frames

            if root and hum then hum.AutoRotate = true end
            if macroCamera and cam and #frames > 0 then cam.CameraType = Enum.CameraType.Scriptable end

            -- Start where the recording started
            if macroMovement and root and #frames > 0 then
                local startCf = tableToCf(frames[1].cf)
                if (root.Position - startCf.Position).Magnitude > 6 then
                    root.AssemblyLinearVelocity = Vector3.zero
                    root.CFrame = startCf
                    AIOHUB.wait(0.15)
                end
            end

            local t0 = os.clock()
            local ei, fi, fiAhead = 1, 1, 1

            while isPlaying do
                local t = os.clock() - t0
                if t > m.duration then break end

                while ei <= #m.events and m.events[ei].t <= t do
                    fireEvent(m.events[ei])
                    ei = ei + 1
                end

                char = player.Character
                root = char and char:FindFirstChild("HumanoidRootPart")
                hum = char and char:FindFirstChildOfClass("Humanoid")

                if #frames > 0 and root and hum then
                    local nowCf, camRel
                    nowCf, camRel, fi = sampleFrames(frames, t, fi)

                    if macroMovement then
                        local aheadCf, _
                        aheadCf, _, fiAhead = sampleFrames(frames, t + 0.12, fiAhead)
                        local diff = nowCf.Position - root.Position
                        local flat = Vector3.new(diff.X, 0, diff.Z).Magnitude
                        if flat > 8 or math.abs(diff.Y) > 7 then
                            root.CFrame = nowCf -- drifted too far, snap back onto the path
                        elseif (aheadCf.Position - root.Position).Magnitude > 0.6 then
                            hum:MoveTo(aheadCf.Position)
                        else
                            hum:MoveTo(root.Position)
                            root.CFrame = CFrame.new(root.Position) * nowCf.Rotation
                        end
                    end

                    if macroCamera and cam then
                        cam.CFrame = CFrame.new(root.Position) * nowCf.Rotation * camRel
                    end
                end

                RunService.RenderStepped:Wait()
            end

            releaseHeld()

            if isPlaying and macroReturn then
                teleportToMacroStart(m)
                local c = workspace.CurrentCamera
                if c then c.CameraType = Enum.CameraType.Custom end
            end

            -- Wait between loops (e.g. for crops to grow)
            if isPlaying and loopMacro then
                local waitTime = math.max(tonumber(macroWaitBox.Text) or 0, 0)
                local waitEnd = os.clock() + waitTime
                while isPlaying and os.clock() < waitEnd do
                    macroStatus.Text = string.format("Macro: Next loop in %ds", math.ceil(waitEnd - os.clock()))
                    AIOHUB.wait(0.25)
                end
                updateMacroButtons()
            end
        until not (isPlaying and loopMacro)

        playThread = nil
        cleanupPlayback()
    end)
end

-- ---------- BUTTONS ----------
AIOHUB.on(macroRecBtn.MouseButton1Click, function()
    if isRecording then stopRecording() else startRecording() end
end)
AIOHUB.on(macroPlayBtn.MouseButton1Click, function()
    if isPlaying then stopPlayback() else startPlayback() end
end)
AIOHUB.on(macroLoopBtn.MouseButton1Click, function() loopMacro = not loopMacro updateMacroButtons() end)
AIOHUB.on(macroMoveBtn.MouseButton1Click, function() macroMovement = not macroMovement updateMacroButtons() end)
AIOHUB.on(macroMouseBtn.MouseButton1Click, function() macroMouse = not macroMouse updateMacroButtons() end)
AIOHUB.on(macroCamBtn.MouseButton1Click, function() macroCamera = not macroCamera updateMacroButtons() end)
AIOHUB.on(macroReturnBtn.MouseButton1Click, function() macroReturn = not macroReturn updateMacroButtons() end)
AIOHUB.on(macroDragBtn.MouseButton1Click, function() macroDrag = not macroDrag updateMacroButtons() end)

local macroDropOpen = false
local function closeMacroDrop()
    macroDropOpen = false
    macroDropHeader.Text = string.gsub(macroDropHeader.Text, "▲", "▼")
    macroDropContainer:TweenSize(UDim2.new(0, 220, 0, 0), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true,
        function() macroDropContainer.Visible = false end)
end

local function renderMacroDropdown()
    for _, c in ipairs(macroDropContainer:GetChildren()) do if c:IsA("Frame") then c:Destroy() end end
    for name, data in pairs(savedMacros) do
        local row = Instance.new("Frame", macroDropContainer)
        row.Size, row.BackgroundTransparency = UDim2.new(1, 0, 0, 26), 1

        local sel = Instance.new("TextButton", row)
        sel.Size, sel.BackgroundColor3, sel.BorderSizePixel = UDim2.new(1, -30, 1, 0), Color3.fromRGB(28, 30, 31), 0
        sel.Text = string.format("  %s (%.0fs)", name, tonumber(data.duration) or 0)
        sel.TextColor3, sel.Font, sel.TextSize, sel.TextXAlignment = Color3.fromRGB(210, 210, 210), Enum.Font.Gotham, 11, Enum.TextXAlignment.Left
        Instance.new("UICorner", sel).CornerRadius = UDim.new(0, 4)

        local del = Instance.new("TextButton", row)
        del.Size, del.Position, del.BackgroundColor3, del.BorderSizePixel = UDim2.new(0, 26, 1, 0), UDim2.new(1, -26, 0, 0), Color3.fromRGB(50, 25, 25), 0
        del.Text, del.TextColor3, del.Font, del.TextSize = "✕", Color3.fromRGB(240, 100, 100), Enum.Font.GothamBold, 11
        Instance.new("UICorner", del).CornerRadius = UDim.new(0, 4)

        AIOHUB.on(sel.MouseButton1Click, function()
            if isRecording or isPlaying then return end
            currentMacro = data
            macroDropHeader.Text = name .. "  ▲"
            updateMacroButtons()
            closeMacroDrop()
        end)
        AIOHUB.on(del.MouseButton1Click, function()
            savedMacros[name] = nil
            saveWithNotice("MacroRecorder_Saved.json", savedMacros, "(deleted)")
            if macroDropHeader.Text == name .. "  ▲" or macroDropHeader.Text == name .. "  ▼" then
                macroDropHeader.Text = "Select Saved Macro  ▼"
            end
            renderMacroDropdown()
        end)
    end
    macroDropContainer.CanvasSize = UDim2.new(0, 0, 0, macroListLayout.AbsoluteContentSize.Y)
end

AIOHUB.on(macroDropHeader.MouseButton1Click, function()
    if macroDropOpen then
        closeMacroDrop()
    else
        macroDropOpen = true
        macroDropContainer.Visible = true
        macroDropContainer:TweenSize(UDim2.new(0, 220, 0, 110), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.2, true)
        macroDropHeader.Text = string.gsub(macroDropHeader.Text, "▼", "▲")
    end
end)

AIOHUB.on(macroSaveBtn.MouseButton1Click, function()
    local name = macroSaveInput.Text:gsub("^%s*(.-)%s*$", "%1")
    if name == "" then notify("Type a name first", true) return end
    if not currentMacro then notify("Record a macro first", true) return end
    if isRecording then notify("Stop recording first", true) return end
    savedMacros[name] = currentMacro
    saveWithNotice("MacroRecorder_Saved.json", savedMacros, "macro '" .. name .. "'")
    renderMacroDropdown()
    macroSaveInput.Text = ""
    macroDropHeader.Text = name .. "  ▼"
    macroStatus.Text = "Saved '" .. name .. "'"
end)

updateMacroButtons()
renderMacroDropdown()

end -- section

-- ==========================================
-- [5] AUTO FARM (harvest ready crops, replant empty tiles)
-- ==========================================
-- Shared with other sections:
local farming, startFarm, stopFarm
local farmExtras = {} -- hooks + helpers shared with the Pets & Shop page
do
local GuiService = game:GetService("GuiService")
local RunService = game:GetService("RunService")

local function farmButton(text, x, y, w, color)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, w or 107, 0, 30)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = color or Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Font = Enum.Font.GothamBold
    b.TextSize = 12
    b.Parent = farmFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end

local function farmLabel(text, x, y, w)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0, w or 60, 0, 28)
    l.Position = UDim2.new(0.5, x, 0, y)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(150, 160, 170)
    l.Font = Enum.Font.Gotham
    l.TextSize = 11
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.Parent = farmFrame
    return l
end

local function farmBox(text, x, y, w)
    local b = Instance.new("TextBox")
    b.Size = UDim2.new(0, w, 0, 28)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Text = text
    b.Font = Enum.Font.Gotham
    b.TextSize = 12
    b.ClearTextOnFocus = false
    b.TextXAlignment = Enum.TextXAlignment.Left
    b.ClipsDescendants = true
    b.Parent = farmFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end

local farmStatus = Instance.new("TextLabel")
farmStatus.Size = UDim2.new(1, -10, 0, 20)
farmStatus.Position = UDim2.new(0, 5, 0, 5)
farmStatus.BackgroundTransparency = 1
farmStatus.Text = "Farm: Idle"
farmStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
farmStatus.Font = Enum.Font.Gotham
farmStatus.TextSize = 12
farmStatus.Parent = farmFrame

local farmStartBtn = farmButton("Start Farm", -110, 30, 220, Color3.fromRGB(41, 98, 77))
farmStartBtn:SetAttribute("Lever", "FARM")

farmLabel("Garden", -110, 70)
local farmGardenBox = farmBox("Garden 1, Garden 2, Garden 3", -50, 70, 160)
farmLabel("Crops", -110, 104)
local farmCropBox = farmBox("Midnight Pumpkin", -50, 104, 102)
farmExtras.SAME = {on = false, mem = {}, logged = false} -- replant each tile with the crop that was harvested from it
farmExtras.SAME.btn = farmButton("", 56, 104, 54)
farmExtras.SAME.btn.Size = UDim2.new(0, 54, 0, 28)
farmExtras.SAME.btn.TextSize = 10
farmExtras.SAME.btn.Font = Enum.Font.GothamSemibold
farmLabel("Grid", -110, 138)
local farmGridBox = farmBox("6x5", -50, 138, 50)
local farmWaitLabel = farmLabel("Max wait", 10, 138, 55)
local farmWaitBox = farmBox("60", 65, 138, 45)

local farmHarvestBtn = farmButton("", -110, 174)
local farmPlantBtn = farmButton("", 3, 174)
local farmMoveBtn = farmButton("", -110, 208)
farmLabel("Walk speed", 8, 209, 60)
local farmSpeedBox = farmBox("30", 70, 209, 40)
local farmFastBtn = farmButton("", -110, 242)
local farmStandBtn = farmButton("", 3, 242, 72)
farmExtras.STP = {} -- Stand: Teleport state + helpers (kept in a table: the script is at Lua's 200-local limit)
farmExtras.STP.btn = farmButton("", 78, 242, 32) -- Stand: Teleport speed, I..V
for _, b in ipairs({farmHarvestBtn, farmPlantBtn, farmMoveBtn, farmFastBtn, farmStandBtn, farmExtras.STP.btn}) do
    b.Font = Enum.Font.GothamSemibold
    b.TextSize = 11
    b.TextColor3 = Color3.fromRGB(200, 215, 230)
end
-- narrower Stand button: shrink the text to fit instead of cutting it off
farmStandBtn.TextScaled = true
do
    local lim = Instance.new("UITextSizeConstraint")
    lim.MaxTextSize = 11
    lim.Parent = farmStandBtn
    local pad = Instance.new("UIPadding")
    pad.PaddingLeft, pad.PaddingRight = UDim.new(0, 3), UDim.new(0, 3)
    pad.Parent = farmStandBtn
end

local farmLegend = Instance.new("TextLabel")
farmLabel("Harvest tool", -110, 278, 70)
local farmToolBox = farmBox("Scythe", -35, 278, 145)

farmLabel("Delay (s)", -110, 312, 85)
local farmDragDelayBox = farmBox("0.12", -20, 312, 50)
farmLabel("tile / message", 36, 312, 80)

local farmTimingBtn = farmButton("", -110, 346)
farmTimingBtn.Font = Enum.Font.GothamSemibold
farmTimingBtn.TextSize = 11
farmTimingBtn.TextColor3 = Color3.fromRGB(200, 215, 230)
farmLabel("Ready %", 8, 347, 60)
local farmReadyBox = farmBox("90", 70, 347, 40)

-- the top row holds the Farm / Pets & Shop / Events tabs, so the status sits at the bottom
farmStatus.Size = UDim2.new(1, -24, 0, 18)
farmStatus.Position = UDim2.new(0, 12, 0, 380)
farmStatus.TextXAlignment = Enum.TextXAlignment.Left
farmLegend.Size = UDim2.new(1, -24, 0, 18)
farmLegend.Position = UDim2.new(0, 12, 0, 399)
farmLegend.BackgroundTransparency = 1
farmLegend.Text = "[Numpad /] Start / stop. Smart timing: Max wait = fallback."
farmLegend.TextColor3 = Color3.fromRGB(130, 140, 150)
farmLegend.Font = Enum.Font.Gotham
farmLegend.TextSize = 10
farmLegend.LineHeight = 1.2
farmLegend.TextWrapped = true
farmLegend.TextYAlignment = Enum.TextYAlignment.Top
farmLegend.Parent = farmFrame


farming = false
local farmThread = nil
local farmHarvestMode = "Hand" -- "Hand" (Harvest prompts), "Remote" / "Scythe" (scythe swings) or "Off"
local farmPlantMode = "Remote" -- "Remote", "Drag", "Click" or "Off"
local farmTeleport = false
local farmFast = true
local farmStayMiddle = false -- true = stand in the middle of the garden instead of walking lines
farmExtras.STP.on = false -- true = teleport to 4 spots (one tile in from each corner) and collect from there
farmExtras.STP.speed = 1 -- Stand: Teleport speed multiplier, 1..5 (shown as I..V)
farmExtras.STP.ROMAN = {"I", "II", "III", "IV", "V"}
local farmSmartTiming = true -- true = start the next pass when crops are ready instead of a fixed wait
local farmGifts = true -- true = pick up Santa's presents ("Present from Santa - Pick up") while farming

local function updateFarmButtons()
    farmHarvestBtn.Text = "Harvest: " .. farmHarvestMode
    farmPlantBtn.Text = "Plant: " .. farmPlantMode
    farmMoveBtn.Text = farmTeleport and "Move: Teleport" or "Move: Walk"
    farmFastBtn.Text = farmFast and "Fast: ON" or "Fast: OFF"
    farmStandBtn.Text = farmExtras.STP.on and "Stand: Teleport" or (farmStayMiddle and "Stand: Middle" or "Stand: Walk lines")
    farmExtras.STP.btn.Text = farmExtras.STP.ROMAN[farmExtras.STP.speed] or "I"
    farmExtras.STP.btn.TextTransparency = farmExtras.STP.on and 0 or 0.6 -- only used by Stand: Teleport
    farmExtras.STP.btn.BackgroundColor3 = farmExtras.STP.on and Color3.fromRGB(41, 70, 98) or Color3.fromRGB(34, 39, 46)
    farmTimingBtn.Text = farmSmartTiming and "Timing: Smart" or "Timing: Fixed"
    farmExtras.SAME.btn.Text = farmExtras.SAME.on and "Same: ON" or "Same: OFF"
    farmExtras.SAME.btn.BackgroundColor3 = farmExtras.SAME.on and Color3.fromRGB(41, 98, 77) or Color3.fromRGB(34, 39, 46)
    farmExtras.SAME.btn.TextColor3 = Color3.fromRGB(200, 215, 230)
    if farmExtras.onGiftsChanged then pcall(farmExtras.onGiftsChanged) end
    farmWaitLabel.Text = farmSmartTiming and "Max wait" or "Wait (s)"
    farmReadyBox.TextTransparency = farmSmartTiming and 0 or 0.6
    farmStartBtn.Text = farming and "Stop Farm" or "Start Farm"
    farmStartBtn.BackgroundColor3 = farming and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    if not farming then
        farmStatus.Text = "Farm: Idle"
        farmStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
    end
end
-- the Quests page (another scope) reaches the farm through these
farmExtras.cropBox = farmCropBox
farmExtras.updateButtons = updateFarmButtons

local lastFarmStatus, lastFarmStatusTime = "", 0
local function setFarmStatus(text)
    if text ~= lastFarmStatus then lastFarmStatus, lastFarmStatusTime = text, os.clock() end
    farmStatus.Text = "Farm: " .. text
    farmStatus.TextColor3 = Color3.fromRGB(100, 220, 100)
end

local function parseList(text)
    local list = {}
    for name in string.gmatch(text, "[^,]+") do
        local trimmed = name:match("^%s*(.-)%s*$"):lower()
        if trimmed ~= "" then table.insert(list, trimmed) end
    end
    return list
end

local function getMyRoot()
    local char = player.Character
    return char and char:FindFirstChild("HumanoidRootPart"), char and char:FindFirstChildOfClass("Humanoid"), char
end

-- Nearest model with the garden name, and its floor (largest flat part)
local gardenCache = {} -- [lowercase name] = floor part

-- Your own farm (the model in World.Player that you own)
local function ownFarm()
    local world = workspace:FindFirstChild("World")
    local holder = world and world:FindFirstChild("Player")
    if not holder then return nil end
    for _, child in ipairs(holder:GetChildren()) do
        if child:GetAttribute("OwnerId") == player.UserId then return child end
    end
    return nil
end

-- Find a garden's floor by name. Other players have gardens with the same names,
-- so prefer gardens inside your farm, then the ones closest to your farm.
-- Your garden pens, straight from your farm's data: {index, floor CFrame}, sorted by index
local function myGardenPens()
    local farm = ownFarm()
    if not farm then return {} end
    local fc = nil
    pcall(function()
        fc = require(game:GetService("ReplicatedStorage"):WaitForChild("Modules"):WaitForChild("Metadata"):WaitForChild("FarmConfig", 3))
    end)
    local data = player:FindFirstChild("Data")
    local unlockedVal = data and data:FindFirstChild("UnlockedPens")
    local unlocked = unlockedVal and tonumber(unlockedVal.Value) or (fc and fc.StartingPens) or math.huge
    local pens = {}
    for _, child in ipairs(farm:GetDescendants()) do
        local idx, fcf = child:GetAttribute("PenIndex"), child:GetAttribute("Floor")
        if type(idx) == "number" and typeof(fcf) == "CFrame" and idx <= unlocked then
            local isGarden = true
            if fc and type(fc.IsGarden) == "function" then
                local ok, res = pcall(fc.IsGarden, idx)
                isGarden = ok and res and true or false
            end
            if isGarden then table.insert(pens, {index = idx, floor = fcf}) end
        end
    end
    table.sort(pens, function(x, y) return x.index < y.index end)
    return pens
end

-- Largest flat part sitting right on a pen's floor (or an invisible stand-in if there's none)
local proxyFloors = {}
local function floorPartAt(cf)
    local best, bestArea = nil, 0
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("BasePart") and d.Size.Y < 3 and d.Parent ~= visualFolder then
            local area = d.Size.X * d.Size.Z
            if area > 150 and area > bestArea and (d.Position - cf.Position).Magnitude < 6 then
                best, bestArea = d, area
            end
        end
    end
    if best then return best end
    local key = tostring(cf.Position)
    if not proxyFloors[key] or not proxyFloors[key].Parent then
        local p = Instance.new("Part")
        p.Name = "GardenStandIn"
        p.Anchored, p.CanCollide, p.CanQuery, p.CanTouch = true, false, false, false
        p.Transparency = 1
        p.Size = Vector3.new(44.9, 0.2, 30)
        p.CFrame = cf
        p.Parent = visualFolder
        proxyFloors[key] = p
    end
    return proxyFloors[key]
end

local function findGardenByName(name)
    name = (name or ""):match("^%s*(.-)%s*$"):lower()
    local root = getMyRoot()
    if not root or name == "" then return nil end
    local cached = gardenCache[name]
    if cached and cached.Parent then return cached end

    -- Every player has gardens with the same names. Your gardens are found through
    -- YOUR farm's pens (the game's own data), so another player's garden is never picked.
    local farm = ownFarm()
    if not farm then
        log("Farm", "Couldn't find your farm (World.Player has no farm with your OwnerId)", "err")
        return nil
    end
    local pens = myGardenPens()
    if #pens == 0 then
        log("Farm", "Your farm has no unlocked garden pens", "err")
        return nil
    end

    -- 1) a part with that name that sits on one of your pens
    local bestFloor, bestScore = nil, 20
    for _, d in ipairs(workspace:GetDescendants()) do
        if d.Name:lower() == name and (d:IsA("Model") or d:IsA("Folder") or d:IsA("BasePart")) then
            local floor, area = nil, 0
            local candidates = d:IsA("BasePart") and {d} or d:GetDescendants()
            for _, part in ipairs(candidates) do
                if part:IsA("BasePart") and part.Size.Y < 3 then
                    local a2 = part.Size.X * part.Size.Z
                    if a2 > area then floor, area = part, a2 end
                end
            end
            if floor then
                for _, pen in ipairs(pens) do
                    local dist = (floor.Position - pen.floor.Position).Magnitude
                    if dist < bestScore then bestFloor, bestScore = floor, dist end
                end
            end
        end
    end

    -- 2) "Garden N" = your N-th garden pen
    if not bestFloor then
        local n = tonumber(name:match("(%d+)%s*$"))
        local pen = n and pens[n]
        if pen then
            bestFloor = floorPartAt(pen.floor)
            log("Farm", string.format("'%s' -> your garden pen #%d (found from your farm data)", name, pen.index))
        else
            log("Farm", string.format("'%s' not found. You have %d unlocked garden(s): use Garden 1 to Garden %d", name, #pens, #pens), "err")
        end
    end
    gardenCache[name] = bestFloor
    return bestFloor
end

local function inFloor(floor, pos, margin)
    local lp = floor.CFrame:PointToObjectSpace(pos)
    return math.abs(lp.X) <= floor.Size.X / 2 + margin
        and math.abs(lp.Z) <= floor.Size.Z / 2 + margin
        and lp.Y > -3 and lp.Y < 15
end

local function promptPos(prompt)
    local p = prompt.Parent
    if not p then return nil end
    if p:IsA("Attachment") then return p.WorldPosition end
    if p:IsA("BasePart") then return p.Position end
    if p:IsA("Model") then return p:GetPivot().Position end
    return nil
end

local function getHarvestPrompts(floor)
    local list = {}
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("ProximityPrompt") and d.Enabled and d.ActionText:lower():find("harvest") then
            local pos = promptPos(d)
            if pos and inFloor(floor, pos, 2) then
                table.insert(list, {prompt = d, pos = pos})
            end
        end
    end
    return list
end

-- Crop models (and sprinklers) sitting on the garden floor
-- Model names learned to mean "something is planted here" (e.g. the seedling model)
local learnedPlantNames = {}
-- Tiles we clicked recently, so they aren't clicked again before the plant shows up
local recentlyPlanted = {}
local PLANT_MEMORY = 300 -- seconds

-- Garden index: every model sitting on the garden, with its position.
-- Built with ONE scan of the map, then kept current by listening for new objects,
-- instead of scanning the whole map several times every pass (that caused the lag).
local gardenIndex = {floors = {}, key = nil, models = {}, conn = nil}

local function indexAdd(m)
    if gardenIndex.models[m] or Players:GetPlayerFromCharacter(m) then return end
    local okP, pivot = pcall(function() return m:GetPivot() end)
    if not okP then return end
    local near = false
    for _, f in ipairs(gardenIndex.floors) do
        if inFloor(f, pivot.Position, 6) then near = true break end -- cheap pre-check
    end
    if not near then return end
    local ok, cf = pcall(function() return m:GetBoundingBox() end)
    if not ok or not cf then return end
    for _, f in ipairs(gardenIndex.floors) do
        if inFloor(f, cf.Position, 0.5) then
            gardenIndex.models[m] = cf.Position
            return
        end
    end
end

local function floorsKey(floors)
    local parts = {}
    for _, f in ipairs(floors) do table.insert(parts, f:GetFullName()) end
    table.sort(parts)
    return table.concat(parts, "|")
end

-- One scan of the map for all the gardens we farm, then kept current by events
local function buildGardenIndex(floors)
    local key = floorsKey(floors)
    if gardenIndex.key == key then return end
    if gardenIndex.conn then gardenIndex.conn:Disconnect() end
    gardenIndex.floors, gardenIndex.key, gardenIndex.models = floors, key, {}
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("Model") then indexAdd(d) end
    end
    gardenIndex.conn = AIOHUB.on(workspace.DescendantAdded, function(d)
        if d:IsA("Model") then
            AIOHUB.defer(function()
                if d.Parent and gardenIndex.key == key then indexAdd(d) end
            end)
        end
    end)
    local n = 0
    for _ in pairs(gardenIndex.models) do n = n + 1 end
    log("Farm", string.format("Indexed %d objects on %d garden(s) (one-time scan)", n, #floors), "ok")
end

local function clearGardenIndex()
    if gardenIndex.conn then gardenIndex.conn:Disconnect() end
    gardenIndex.floors, gardenIndex.key, gardenIndex.models, gardenIndex.conn = {}, nil, {}, nil
end

-- Live models on the garden: {model, position}
local function gardenModels()
    local list = {}
    for m, pos in pairs(gardenIndex.models) do
        if m.Parent then
            table.insert(list, {m, pos})
        else
            gardenIndex.models[m] = nil
        end
    end
    return list
end

local function getGardenObjects(floor, cropSet)
    local crops, occupied = {}, {}
    for _, entry in ipairs(gardenModels()) do
        local d, pos = entry[1], entry[2]
        if inFloor(floor, pos, 0.5) then
            local n = d.Name:lower()
            local par = d.Parent
            local nested = par and par:IsA("Model") and (cropSet[par.Name:lower()] or learnedPlantNames[par.Name:lower()])
            if not nested and (cropSet[n] or learnedPlantNames[n] or n:find("sprinkler")) then
                table.insert(occupied, pos)
                if cropSet[n] then table.insert(crops, {model = d, pos = pos}) end
            end
        end
    end
    return crops, occupied
end

local function getCells(floor)
    local c, r = farmGridBox.Text:match("(%d+)%s*[xX%*]%s*(%d+)")
    local cols, rows = tonumber(c) or 6, tonumber(r) or 5
    local sx, sz = floor.Size.X, floor.Size.Z
    local nx, nz = cols, rows
    if sx < sz then nx, nz = rows, cols end -- more columns along the longer side
    local cells = {}
    for i = 0, nx - 1 do
        for j = 0, nz - 1 do
            local lx = -sx / 2 + sx * (i + 0.5) / nx
            local lz = -sz / 2 + sz * (j + 0.5) / nz
            table.insert(cells, {
                pos = (floor.CFrame * CFrame.new(lx, floor.Size.Y / 2, lz)).Position,
                radius = math.min(sx / nx, sz / nz) * 0.45,
                label = string.format("(%d,%d)", i + 1, j + 1),
            })
        end
    end
    return cells
end

local function cellOccupied(cell, occupied)
    for _, pos in ipairs(occupied) do
        if Vector3.new(pos.X - cell.pos.X, 0, pos.Z - cell.pos.Z).Magnitude < cell.radius then
            return true
        end
    end
    return false
end

-- Count every model sitting on the garden, by name (used to learn the seedling's name)
local function countModelsOnFloor(floor)
    local counts = {}
    for _, entry in ipairs(gardenModels()) do
        if inFloor(floor, entry[2], 0.5) then
            local name = entry[1].Name
            counts[name] = (counts[name] or 0) + 1
        end
    end
    return counts
end

-- Any model name that increased on the garden counts as "planted" from now on
local function learnNewNames(floor, before, cropSet)
    local after = countModelsOnFloor(floor)
    local learned = {}
    for name, count in pairs(after) do
        local key = name:lower()
        if count > (before[name] or 0) and not cropSet[key] and not learnedPlantNames[key] then
            learnedPlantNames[key] = true
            table.insert(learned, string.format("'%s' (+%d)", name, count - (before[name] or 0)))
        end
    end
    if #learned > 0 then
        log("Plant", "Learned planted-tile objects: " .. table.concat(learned, ", ") .. " - these now count as occupied", "ok")
    end
end

-- Visit order: always go to the nearest remaining spot
local function orderByNearest(list, startPos)
    local ordered, remaining, cur = {}, {}, startPos
    for _, item in ipairs(list) do table.insert(remaining, item) end
    while #remaining > 0 do
        local bi, bd = 1, math.huge
        for i, item in ipairs(remaining) do
            local d = (item.pos - cur).Magnitude
            if d < bd then bi, bd = i, d end
        end
        cur = remaining[bi].pos
        table.insert(ordered, table.remove(remaining, bi))
    end
    return ordered
end

-- Visit order: column by column in a snake pattern (down one column, up the next),
-- starting from the end of the garden closest to you.
local function orderByGrid(list, floor, startPos)
    local c, r = farmGridBox.Text:match("(%d+)%s*[xX%*]%s*(%d+)")
    local cols = tonumber(c) or 6
    local sx, sz = floor.Size.X, floor.Size.Z
    local longIsX = sx >= sz
    local longSize = longIsX and sx or sz
    local colWidth = longSize / cols

    local function coords(pos)
        local lp = floor.CFrame:PointToObjectSpace(pos)
        local along = longIsX and lp.X or lp.Z   -- which column
        local across = longIsX and lp.Z or lp.X  -- position inside the column
        local col = math.clamp(math.floor((along + longSize / 2) / colWidth), 0, cols - 1)
        return col, across
    end

    -- Start from whichever side of the garden we're standing nearer to
    local startCol, startAcross = coords(startPos)
    local reverseCols = startCol > (cols - 1) / 2

    local items = {}
    for _, item in ipairs(list) do
        local col, across = coords(item.pos)
        local colOrder = reverseCols and (cols - 1 - col) or col
        table.insert(items, {item = item, colOrder = colOrder, across = across})
    end

    local firstDown = startAcross < 0
    table.sort(items, function(a, b)
        if a.colOrder ~= b.colOrder then return a.colOrder < b.colOrder end
        local down = (a.colOrder % 2 == 0) == firstDown
        if down then return a.across < b.across end
        return a.across > b.across
    end)

    local ordered = {}
    for _, x in ipairs(items) do table.insert(ordered, x.item) end
    return ordered
end

-- Delays shrink in fast mode
local function fwait(t)
    AIOHUB.wait(farmFast and t * 0.4 or t)
end

local function applyFarmSpeed(hum)
    local sp = tonumber(farmSpeedBox.Text)
    if sp and sp > 0 and hum.WalkSpeed ~= sp then hum.WalkSpeed = sp end
end

local function faceTo(pos)
    local root = getMyRoot()
    if root then
        local look = Vector3.new(pos.X, root.Position.Y, pos.Z)
        if (look - root.Position).Magnitude > 0.3 then
            root.CFrame = CFrame.lookAt(root.Position, look)
        end
    end
end

-- The farm, or whichever feature holds the character right now (pets, shop, gifts...), may walk
function farmExtras.canMove()
    return farming or (Scheduler.owner ~= nil and Scheduler.owner ~= "Farm")
end

local function farmMoveTo(pos, within, label)
    local root, hum = getMyRoot()
    if not root or not hum then
        log("Move", "No character to move", "err")
        return "nochar"
    end
    applyFarmSpeed(hum)
    if farmTeleport then
        root.AssemblyLinearVelocity = Vector3.zero
        root.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0))
        fwait(0.15)
        return "teleported"
    end
    local started = os.clock()
    local dist0 = (pos - root.Position).Magnitude
    local deadline = started + 1.5 + dist0 / math.max(hum.WalkSpeed, 8) * 1.5
    local lastPos, stuckFor = root.Position, 0
    while farmExtras.canMove() and os.clock() < deadline do
        local d = Vector3.new(pos.X - root.Position.X, 0, pos.Z - root.Position.Z).Magnitude
        if d <= within then
            hum:MoveTo(root.Position)
            return "arrived"
        end
        hum:MoveTo(pos)
        AIOHUB.wait(0.05)
        -- Not moving at all: jump to get over small bumps
        if (root.Position - lastPos).Magnitude < 0.05 then
            stuckFor = stuckFor + 0.05
            if stuckFor > 0.4 then hum.Jump = true stuckFor = 0 end
        else
            stuckFor = 0
        end
        lastPos = root.Position
    end
    if not farmExtras.canMove() then return "stopped" end
    local left = Vector3.new(pos.X - root.Position.X, 0, pos.Z - root.Position.Z).Magnitude
    log("Move", string.format("Walk to %s timed out after %.1fs (%.1f studs left), teleporting",
        label or "point", os.clock() - started, left), "warn")
    root.AssemblyLinearVelocity = Vector3.zero
    root.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0))
    AIOHUB.wait(0.15)
    return "teleported"
end

local function pressPromptKey(key, holdTime)
    VirtualInputManager:SendKeyEvent(true, key, false, game)
    AIOHUB.wait(holdTime)
    VirtualInputManager:SendKeyEvent(false, key, false, game)
end

local function triggerPrompt(prompt)
    if type(fireproximityprompt) == "function" then
        local ok = pcall(fireproximityprompt, prompt)
        if ok then return end
    end
    pressPromptKey(prompt.KeyboardKeyCode, prompt.HoldDuration + 0.15)
end

-- Names of every tool you have (for the log when something can't be found)
local function listToolNames()
    local names = {}
    local char = player.Character
    if char then
        for _, t in ipairs(char:GetChildren()) do
            if t:IsA("Tool") then table.insert(names, t.Name .. " (held)") end
        end
    end
    local bp = player:FindFirstChildOfClass("Backpack")
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") then table.insert(names, t.Name) end
        end
    end
    return #names > 0 and table.concat(names, ", ") or "(none)"
end

local function equipSeed(cropList)
    local root, hum, char = getMyRoot()
    if not hum then return nil end
    local function isSeed(tool)
        local n = tool.Name:lower()
        if not n:find("seed") then return false end
        if #cropList == 0 then return true end
        for _, c in ipairs(cropList) do
            if n:find(c, 1, true) then return true end
        end
        return false
    end
    for _, t in ipairs(char:GetChildren()) do
        if t:IsA("Tool") and isSeed(t) then return t end
    end
    local backpack = player:FindFirstChildOfClass("Backpack")
    if backpack then
        for _, t in ipairs(backpack:GetChildren()) do
            if t:IsA("Tool") and isSeed(t) then
                hum:EquipTool(t)
                AIOHUB.wait(0.3)
                log("Plant", "Equipped seeds: " .. t.Name, "ok")
                return t
            end
        end
    end
    log("Plant", "No seed tool found for '" .. table.concat(cropList, ", ") .. "'. Your tools: " .. listToolNames(), "warn")
    return nil
end

-- Screen areas a phantom click must never land on (hub, Inspector, game buttons/panels).
-- Collected once every 2 seconds instead of searching the UI on every frame.
local blockers, blockersTime = {}, -1

local function isShown(o, stopAt)
    local cur = o
    while cur and cur ~= stopAt do
        if cur:IsA("GuiObject") and not cur.Visible then return false end
        cur = cur.Parent
    end
    return true
end

local function rebuildBlockers()
    blockers = {}
    local function addRect(o, offsetY, name)
        local p, sz = o.AbsolutePosition, o.AbsoluteSize
        if sz.X > 0 and sz.Y > 0 then
            table.insert(blockers, {p.X, p.Y + offsetY, p.X + sz.X, p.Y + sz.Y + offsetY, name})
        end
    end
    if mainFrame.Visible then addRect(mainFrame, 0, "hub window") end
    local inspector = CoreGui:FindFirstChild("PartInspector")
    if inspector then
        for _, f in ipairs(inspector:GetChildren()) do
            if f:IsA("GuiObject") and f.Visible then addRect(f, 0, "Part Inspector window") end
        end
    end
    local inset = GuiService:GetGuiInset().Y
    local pg = player:FindFirstChildOfClass("PlayerGui")
    if pg then
        for _, sg in ipairs(pg:GetChildren()) do
            if sg:IsA("ScreenGui") and sg.Enabled then
                local off = sg.IgnoreGuiInset and 0 or inset
                for _, o in ipairs(sg:GetDescendants()) do
                    if o:IsA("GuiObject") and (o:IsA("GuiButton") or o.Active)
                        and o.BackgroundTransparency < 1 and isShown(o, sg) then
                        addRect(o, off, "game UI '" .. o.Name .. "'")
                    end
                end
            end
        end
    end
    blockersTime = os.clock()
end

local function screenBlocked(x, y)
    if os.clock() - blockersTime > 2 then rebuildBlockers() end
    for _, r in ipairs(blockers) do
        if x >= r[1] and x <= r[3] and y >= r[2] and y <= r[4] then return true, r[5] end
    end
    return false
end

-- Phantom click on a world position. Returns ok, and what happened (for the log)
local function clickWorld(pos)
    local cam = workspace.CurrentCamera
    if not cam then return false, "no camera" end
    local sp, onScreen = cam:WorldToViewportPoint(pos)
    if not onScreen then return false, "tile is off screen" end
    local blocked, why = screenBlocked(sp.X, sp.Y)
    if blocked then return false, "click would hit " .. why end
    VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, true, game, 0)
    AIOHUB.wait(0.05)
    VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, false, game, 0)
    phantom.Position = UDim2.new(0, sp.X, 0, sp.Y)
    phantom.BackgroundColor3 = Color3.fromRGB(120, 255, 120)
    phantom.BackgroundTransparency = 0.5
    phantom.Visible = true
    AIOHUB.delay(0.3, function() phantom.Visible = false end)
    return true, string.format("clicked at screen %d, %d", sp.X, sp.Y)
end

local notReady = {}

-- Equip a tool whose name contains the text (e.g. "Scythe")
local function equipToolByName(keyword)
    local root, hum, char = getMyRoot()
    if not hum or keyword == "" then return nil end
    local key = keyword:lower()
    for _, t in ipairs(char:GetChildren()) do
        if t:IsA("Tool") and t.Name:lower():find(key, 1, true) then return t end
    end
    local backpack = player:FindFirstChildOfClass("Backpack")
    if backpack then
        for _, t in ipairs(backpack:GetChildren()) do
            if t:IsA("Tool") and t.Name:lower():find(key, 1, true) then
                hum:EquipTool(t)
                AIOHUB.wait(0.3)
                log("Harvest", "Equipped " .. t.Name, "ok")
                return t
            end
        end
    end
    log("Harvest", "No tool matching '" .. keyword .. "'. Your tools: " .. listToolNames(), "err")
    return nil
end

-- The garden corner that's at the top of your screen (left one if two are level)
local function topCorner(floor)
    local cam = workspace.CurrentCamera
    local hx, hz = floor.Size.X / 2, floor.Size.Z / 2
    local corners = {}
    for _, sx in ipairs({-1, 1}) do
        for _, sz in ipairs({-1, 1}) do
            local w = (floor.CFrame * CFrame.new(sx * hx, floor.Size.Y / 2, sz * hz)).Position
            local sp = cam and cam:WorldToViewportPoint(w)
            table.insert(corners, {pos = w, x = sp and sp.X or 0, y = sp and sp.Y or 0})
        end
    end
    table.sort(corners, function(a, b) return a.y < b.y end)
    local a, b = corners[1], corners[2]
    return (a.x <= b.x) and a.pos or b.pos
end

-- Sweep path: the two ends of every column, snaking (down one column, up the next)
local function getSweepPath(floor, startPos, lineCount)
    local c, r = farmGridBox.Text:match("(%d+)%s*[xX%*]%s*(%d+)")
    local cols, rows = tonumber(c) or 6, tonumber(r) or 5
    if lineCount then cols = lineCount end
    local sx, sz = floor.Size.X, floor.Size.Z
    local longIsX = sx >= sz
    local longSize, shortSize = longIsX and sx or sz, longIsX and sz or sx
    local rowStep = shortSize / rows
    local endOffset = shortSize / 2 - rowStep / 2 -- centre of the first / last tile

    local function world(along, across)
        local lx, lz = along, across
        if not longIsX then lx, lz = across, along end
        return (floor.CFrame * CFrame.new(lx, floor.Size.Y / 2, lz)).Position
    end

    local lp = floor.CFrame:PointToObjectSpace(startPos)
    local startAlong = longIsX and lp.X or lp.Z
    local startAcross = longIsX and lp.Z or lp.X
    local reverseCols = startAlong > 0
    local down = startAcross < 0

    local path = {}
    for k = 0, cols - 1 do
        local col = reverseCols and (cols - 1 - k) or k
        local along = -longSize / 2 + longSize * (col + 0.5) / cols
        local a, b = -endOffset, endOffset
        if not down then a, b = b, a end
        table.insert(path, world(along, a))
        table.insert(path, world(along, b))
        down = not down
    end
    return path
end


-- Find an enabled "Harvest" prompt sitting at (or very near) a crop
local promptList, promptListTime = {}, 0
local function findHarvestPromptAt(pos, radius)
    if os.clock() - promptListTime > 5 then
        promptList = {}
        for _, d in ipairs(workspace:GetDescendants()) do
            if d:IsA("ProximityPrompt") then table.insert(promptList, d) end
        end
        promptListTime = os.clock()
    end
    local best, bestDist = nil, radius
    for _, d in ipairs(promptList) do
        if d.Parent and d.Enabled and d.ActionText:lower():find("harvest") then
            local ppos = promptPos(d)
            if ppos then
                local dist = Vector3.new(ppos.X - pos.X, 0, ppos.Z - pos.Z).Magnitude
                if dist < bestDist then best, bestDist = d, dist end
            end
        end
    end
    return best
end

-- Phantom M1 for swinging: clicks a spot just in front of the character
-- (never on the hub or game UI), so your real cursor isn't used.
-- Phantom M1 for swinging: clicks a spot just in front of the character
-- (never on the hub or game UI), so your real cursor isn't used.
local swingCount, swingFails, lastSwingBlock = 0, 0, ""
local function swingM1()
    local cam = workspace.CurrentCamera
    local root = getMyRoot()
    if not cam or not root then return end

    local candidates = {
        root.Position + root.CFrame.LookVector * 5,
        root.Position + root.CFrame.LookVector * 2,
        root.Position,
    }
    for _, worldPos in ipairs(candidates) do
        local sp, onScreen = cam:WorldToViewportPoint(worldPos)
        if onScreen then
            local blocked, why = screenBlocked(sp.X, sp.Y)
            if not blocked then
                VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, true, game, 0)
                AIOHUB.wait(0.03)
                VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, false, game, 0)
                swingCount = swingCount + 1
                return
            end
            lastSwingBlock = why
        else
            lastSwingBlock = "off screen"
        end
    end
    swingFails = swingFails + 1
end

-- Stand just outside the garden on the camera's side, so the whole grid is on screen
local function standForOverview(floor)
    local cam = workspace.CurrentCamera
    local root, hum = getMyRoot()
    if not cam or not root or not hum then return end
    local look = cam.CFrame.LookVector
    local flat = Vector3.new(look.X, 0, look.Z)
    if flat.Magnitude < 0.1 then flat = Vector3.new(0, 0, 1) end
    flat = flat.Unit
    local r, f = floor.CFrame.RightVector, floor.CFrame.LookVector
    local half = math.abs(flat:Dot(r)) * floor.Size.X / 2 + math.abs(flat:Dot(f)) * floor.Size.Z / 2
    local center = floor.Position + Vector3.new(0, floor.Size.Y / 2, 0)
    farmMoveTo(center - flat * (half + 3), 1.5, "drag spot")
    faceTo(center)
    hum:MoveTo(root.Position)
    AIOHUB.wait(0.4) -- let the camera settle
end

-- Hold M1 and glide across the empty tiles in snake order (phantom mouse).
-- Lifts over planted tiles and anything the drag can't reach.
-- Uses the "Drag delay" box: pause before pressing, on every tile, and before releasing,
-- so the game registers the first and last tile of each stroke too.
-- Returns how many tiles were dragged over, and the tiles it couldn't reach.
local function dragPlant(floor, cells, isEmpty)
    standForOverview(floor)
    local cam = workspace.CurrentCamera
    local root = getMyRoot()
    local order = orderByGrid(cells, floor, root and root.Position or cells[1].pos)
    local d = math.clamp(tonumber(farmDragDelayBox.Text) or 0.12, 0.02, 1)
    local pressed, last = false, nil
    local planted, rest = 0, {}

    local function showPhantom(p, down)
        phantom.Position = UDim2.new(0, p.X, 0, p.Y)
        phantom.BackgroundColor3 = Color3.fromRGB(120, 255, 120)
        phantom.BackgroundTransparency = down and 0.4 or 1
        phantom.Visible = true
    end
    local function press(p)
        VirtualInputManager:SendMouseMoveEvent(p.X, p.Y, game)
        AIOHUB.wait(d * 0.6)                   -- let the cursor land before pressing
        VirtualInputManager:SendMouseButtonEvent(p.X, p.Y, 0, true, game, 0)
        pressed, last = true, p
        showPhantom(p, true)
        AIOHUB.wait(d)                         -- hold on the first tile
    end
    local function release()
        if pressed and last then
            AIOHUB.wait(d)                     -- hold on the last tile before letting go
            VirtualInputManager:SendMouseButtonEvent(last.X, last.Y, 0, false, game, 0)
            showPhantom(last, false)
            AIOHUB.wait(0.05)
        end
        pressed = false
    end
    local function pointFor(cell)
        if not cam then return nil, "no camera" end
        local sp, onScreen = cam:WorldToViewportPoint(cell.pos)
        if not onScreen then return nil, "off screen" end
        local blocked, why = screenBlocked(sp.X, sp.Y)
        if blocked then return nil, why end
        return Vector2.new(sp.X, sp.Y)
    end

    local tileSpacing = 50
    do
        local total, n = 0, 0
        for i = 2, #order do
            local a, b = pointFor(order[i - 1]), pointFor(order[i])
            if a and b then
                local dd = (a - b).Magnitude
                if dd > 1 then total, n = total + dd, n + 1 end
            end
        end
        if n > 0 then tileSpacing = total / n end
    end

    local segments = 0
    for _, cell in ipairs(order) do
        if not farming then break end
        if isEmpty[cell] then
            local pt, why = pointFor(cell)
            if not pt then
                release()
                table.insert(rest, cell)
                log("Plant", "Drag can't reach tile " .. cell.label .. " (" .. why .. ")", "warn")
            else
                if not pressed then
                    press(pt)
                    segments = segments + 1
                else
                    -- Glide smoothly to this tile: moves every frame at a steady speed,
                    -- taking "Drag delay" seconds per tile, without stopping on each one
                    local from = last
                    local duration = d * math.max(1, (pt - from).Magnitude / math.max(tileSpacing, 1))
                    local t0 = os.clock()
                    local blockedMid = false
                    while true do
                        local a = math.min((os.clock() - t0) / duration, 1)
                        local p = from:Lerp(pt, a)
                        if screenBlocked(p.X, p.Y) then blockedMid = true break end
                        VirtualInputManager:SendMouseMoveEvent(p.X, p.Y, game)
                        showPhantom(p, true)
                        if a >= 1 then break end
                        RunService.RenderStepped:Wait()
                    end
                    if blockedMid then
                        release()
                        press(pt)
                        segments = segments + 1
                    else
                        last = pt
                    end
                end
                planted = planted + 1
                recentlyPlanted[cell.label] = os.clock()
                setFarmStatus(string.format("Dragging seeds (%d tiles)", planted))
            end
        else
            release() -- lift over planted tiles so they aren't clicked
        end
    end
    release()
    AIOHUB.delay(0.3, function() phantom.Visible = false end)
    log("Plant", string.format("Dragged over %d tiles in %d stroke(s), %.2fs delay", planted, segments, d), "ok")
    return planted, rest
end

-- ==========================================
-- REMOTE PLANTING: sends the game's own "GardenPlant" message (found in the game's
-- GardenPlacer script) for many tiles at once. No mouse, no camera.
-- ==========================================
local gameMods = nil -- nil = not tried yet, false = failed, table = loaded
local swingReadyAt, lastSwingSent = 0, 0
local serverCooldowns = 0

local function loadGameModules()
    if gameMods ~= nil then return gameMods or nil end
    local RS = game:GetService("ReplicatedStorage")
    local ok, res = pcall(function()
        local M = RS:WaitForChild("Modules", 5)
        local U = M:WaitForChild("Utility", 5)
        return {
            Remote = require(U:WaitForChild("RemoteManager", 5)),
            GardenData = require(U:WaitForChild("GardenData", 5)),
            FieldData = require(U:WaitForChild("FieldData", 5)),
            FarmConfig = require(M:WaitForChild("Metadata", 5):WaitForChild("FarmConfig", 5)),
        }
    end)
    if ok and type(res) == "table" and type(res.Remote) == "table" and type(res.Remote.Fire) == "function" then
        -- Extra modules for remote harvesting (optional: planting still works without them)
        local M = RS.Modules
        pcall(function() res.Tools = require(M.Namespaces:WaitForChild("Tools", 5)) end)
        pcall(function() res.ActionConfig = require(M.Metadata:WaitForChild("ActionConfig", 5)) end)
        pcall(function() res.ScytheConfig = require(M.Metadata:WaitForChild("ScytheConfig", 5)) end)
        pcall(function() res.VFX = require(M.Effects:WaitForChild("VFX", 5)) end)
        if res.Tools and res.Tools.Cooldown and type(res.Tools.Cooldown.listen) == "function" then
            pcall(res.Tools.Cooldown.listen, function(msg)
                if type(msg) == "table" and type(msg.Seconds) == "number" then
                    swingReadyAt = math.max(swingReadyAt, lastSwingSent + msg.Seconds + 0.03)
                    serverCooldowns = serverCooldowns + 1
                end
            end)
        end
        gameMods = res
        log("Plant", string.format("Loaded the game's farm modules (place reach: %s studs, %d tiles per garden)",
            tostring(res.FarmConfig.PlaceReach), res.GardenData.Cells()), "ok")
    else
        gameMods = false
        log("Plant", "Couldn't load the game's modules (your executor may block require): " .. tostring(res), "err")
    end
    return gameMods or nil
end

-- Your farm: the model in World.Player that you own
local function myFarmModel()
    local world = workspace:FindFirstChild("World")
    local holder = world and world:FindFirstChild("Player")
    if not holder then return nil end
    for _, child in ipairs(holder:GetChildren()) do
        if child:GetAttribute("OwnerId") == player.UserId then return child end
    end
    return nil
end

-- The garden pen (index + floor CFrame) that matches the garden we're farming
local function penForFloor(mods, floor)
    local farm = myFarmModel()
    if not farm then return nil, "your farm wasn't found" end
    local data = player:FindFirstChild("Data")
    local unlockedVal = data and data:FindFirstChild("UnlockedPens")
    local unlocked = unlockedVal and unlockedVal.Value or mods.FarmConfig.StartingPens
    local best, bestDist = nil, math.huge
    for _, child in ipairs(farm:GetChildren()) do
        local idx, fcf = child:GetAttribute("PenIndex"), child:GetAttribute("Floor")
        if idx and typeof(fcf) == "CFrame" and mods.FarmConfig.IsGarden(idx) and idx <= unlocked then
            local d = (fcf.Position - floor.Position).Magnitude
            if d < bestDist then best, bestDist = {index = idx, floor = fcf}, d end
        end
    end
    if not best then return nil, "no unlocked garden found in your farm" end
    return best
end

local function readGardenData(mods, penIndex)
    local data = player:FindFirstChild("Data")
    local fp = data and data:FindFirstChild("FieldPets")
    local ok, decoded = pcall(mods.FieldData.Decode, fp and fp.Value)
    if not ok or type(decoded) ~= "table" then return {} end
    return decoded[penIndex] or {}
end

-- One scythe swing sent straight to the server (same packet the game's ToolInput sends).
-- Waits for the game's own cooldown. Returns true if a swing was sent.
local lastSwingFailLog = 0
local function remoteSwing(mods, tool)
    if not (mods and mods.Tools and mods.Tools.Activate and mods.ActionConfig) then return false, "game modules missing" end
    local root, hum = getMyRoot()
    if not root or not hum or hum.Health <= 0 then return false, "no character / dead" end
    if tool.Parent ~= player.Character then return false, "scythe not equipped" end
    if player:GetAttribute("Talking") then return false, "in a dialogue" end
    local okK, kind = pcall(mods.ActionConfig.KindOf, tool)
    if not okK or not kind then return false, "game doesn't see the held tool as a scythe" end
    local now = os.clock()
    if now < swingReadyAt then return false, "cooldown" end
    local cd = 0.5
    pcall(function() cd = mods.ActionConfig.Cooldown(kind, tool) end)
    swingReadyAt = now + cd + 0.03
    lastSwingSent = now
    local falling = hum:GetState() == Enum.HumanoidStateType.Freefall and root.AssemblyLinearVelocity.Y < -0.5
    local okS, err = pcall(mods.Tools.Activate.send, {
        Action = "Use",
        Look = root.CFrame.LookVector,
        Air = falling and true or nil,
    })
    if not okS then
        log("Harvest", "Swing message failed: " .. tostring(err), "err")
        return false
    end
    -- play the swing animation like the game does (cosmetic)
    if mods.VFX and mods.ActionConfig.Kinds and mods.ActionConfig.Kinds[kind] then
        pcall(mods.VFX.Run, {Function = "Own", VFX = mods.ActionConfig.Kinds[kind].VFX,
            Player = player, Tool = tool.Name, Air = falling})
    end
    return true
end

-- Standing point in the middle of the garden
local function gardenMiddle(floor)
    return floor.Position + floor.CFrame.UpVector * (floor.Size.Y / 2)
end

-- STAND: TELEPORT
-- 4 spots, one tile in from each corner (the second-to-last tile before the corner),
-- placed symmetrically, so every tile is covered by the nearest spot.
-- Returned in a loop around the garden, starting at the corner closest to you.
function farmExtras.STP.corners(floor, startPos)
    local c, r = farmGridBox.Text:match("(%d+)%s*[xX%*]%s*(%d+)")
    local cols, rows = tonumber(c) or 6, tonumber(r) or 5
    local sx, sz = floor.Size.X, floor.Size.Z
    local longIsX = sx >= sz
    local longSize, shortSize = longIsX and sx or sz, longIsX and sz or sx
    local colW, rowW = longSize / cols, shortSize / rows
    local a = math.max(longSize / 2 - colW * 1.5, 0)   -- along the long side
    local b = math.max(shortSize / 2 - rowW * 1.5, 0)  -- along the short side
    local signs = {{-1, -1}, {1, -1}, {1, 1}, {-1, 1}} -- loop order around the rectangle
    local spots = {}
    for _, sg in ipairs(signs) do
        local along, across = sg[1] * a, sg[2] * b
        local lx, lz = longIsX and along or across, longIsX and across or along
        table.insert(spots, floor.CFrame:PointToWorldSpace(Vector3.new(lx, floor.Size.Y / 2, lz)))
    end
    -- start at the nearest corner, keep the loop order
    local first, bd = 1, math.huge
    for i, p in ipairs(spots) do
        local d = startPos and (p - startPos).Magnitude or 0
        if d < bd then first, bd = i, d end
    end
    local ordered = {}
    for k = 0, 3 do table.insert(ordered, spots[(first - 1 + k) % 4 + 1]) end
    return ordered
end

-- Index of the spot nearest to a position (flat distance)
function farmExtras.STP.nearest(spots, pos)
    local bi, bd = 1, math.huge
    for i, s in ipairs(spots) do
        local d = Vector3.new(s.X - pos.X, 0, s.Z - pos.Z).Magnitude
        if d < bd then bi, bd = i, d end
    end
    return bi
end

-- Stand: Teleport timings divided by the speed multiplier (never below `floor` seconds)
function farmExtras.STP.time(t, floor)
    return math.max(t / math.max(farmExtras.STP.speed, 1), floor or 0)
end

-- Instant teleport, then give the server a moment to see us there before collecting
function farmExtras.STP.tp(pos)
    local root = getMyRoot()
    if not root then return false end
    root.AssemblyLinearVelocity = Vector3.zero
    local yaw = root.CFrame - root.Position
    root.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0)) * yaw
    RunService.Heartbeat:Wait()
    local settle = farmExtras.STP.time(0.08)
    if settle > 0.02 then AIOHUB.wait(settle) end
    return true
end

-- Turn the character to face the nearest crop within reach (or the walking target if none)
local function aimAtCrop(floor, cropSet, radius, fallback)
    local root = getMyRoot()
    if not root then return end
    local crops = getGardenObjects(floor, cropSet)
    local best, bestDist = nil, (radius or 13) * 1.2
    for _, c in ipairs(crops) do
        local d = Vector3.new(c.pos.X - root.Position.X, 0, c.pos.Z - root.Position.Z).Magnitude
        if d > 0.5 and d < bestDist then best, bestDist = c.pos, d end
    end
    local target = best or fallback
    if target then
        local look = Vector3.new(target.X, root.Position.Y, target.Z)
        if (look - root.Position).Magnitude > 0.3 then
            root.CFrame = CFrame.lookAt(root.Position, look)
        end
    end
end

-- How many lines to walk so the scythe's slash radius covers the whole garden
local function sweepLinesFor(mods, floor)
    local radius = mods and mods.ScytheConfig and tonumber(mods.ScytheConfig.SlashRadius)
    if not radius or radius <= 0 then return nil, nil end
    local longSize = math.max(floor.Size.X, floor.Size.Z)
    return math.max(1, math.ceil(longSize / (radius * 1.5))), radius
end

-- SAME SEED MODE: remember which crop grows on every tile, so a harvested tile
-- is replanted with that same crop (needs its "<crop> Seed" in your backpack).
function farmExtras.SAME.hasSeed(name)
    local key = name:lower()
    for _, c in ipairs({player.Character, player:FindFirstChildOfClass("Backpack")}) do
        for _, t in ipairs(c and c:GetChildren() or {}) do
            local n = t.Name:lower()
            if t:IsA("Tool") and n:find("seed", 1, true) and n:find(key, 1, true) then return true end
        end
    end
    return false
end
-- a crop name stored in the game's tile data (string, or a table with a name-like field)
function farmExtras.SAME.entryName(entry)
    if type(entry) == "string" then return entry end
    if type(entry) ~= "table" then return nil end
    for _, k in ipairs({"Name", "Seed", "Crop", "Plant", "Item", "Type", "Kind", "Id", 1}) do
        if type(entry[k]) == "string" and entry[k] ~= "" then return entry[k] end
    end
    return nil
end
-- Called before harvesting: notes the crop on every planted tile of this garden
function farmExtras.SAME.remember(floor, cropSet)
    local S = farmExtras.SAME
    local mods = loadGameModules()
    if not mods then return end
    local pen = penForFloor(mods, floor)
    if not pen then return end
    local data = readGardenData(mods, pen.index)
    local mem = S.mem[pen.index] or {}
    S.mem[pen.index] = mem
    local models = {}
    for _, e in ipairs(gardenModels()) do
        if inFloor(floor, e[2], 0.5) then table.insert(models, e) end
    end
    local noted = 0
    for cell = 1, mods.GardenData.Cells() do
        local okAt, entry = pcall(mods.GardenData.At, data, cell)
        if okAt and entry then
            if not S.logged then
                S.logged = true
                local parts = {}
                if type(entry) == "table" then
                    for k, v in pairs(entry) do table.insert(parts, tostring(k) .. "=" .. tostring(v)) end
                end
                log("Plant", "Tile data looks like: " .. (type(entry) == "table" and ("{" .. table.concat(parts, ", ") .. "}") or tostring(entry)))
            end
            local okS, soil = pcall(mods.GardenData.Soil, cell)
            local spos = okS and pen.floor:PointToWorldSpace(soil) or nil
            -- 1) the model standing on the tile (that's the crop's own name)
            local name = nil
            if spos then
                local best, bd = nil, 3.5
                for _, e in ipairs(models) do
                    local d = Vector3.new(e[2].X - spos.X, 0, e[2].Z - spos.Z).Magnitude
                    local n = e[1].Name
                    if d < bd and not n:lower():find("sprinkler") and (cropSet[n:lower()] or S.hasSeed(n)) then best, bd = n, d end
                end
                name = best
            end
            -- 2) the name in the tile data
            if not name then
                local en = S.entryName(entry)
                if en and (cropSet[en:lower()] or S.hasSeed(en)) then name = en end
            end
            if name then
                if mem[cell] ~= name then noted = noted + 1 end
                mem[cell] = name
            end
        end
    end
    if noted > 0 then log("Plant", string.format("Same seed: noted the crop on %d tile(s) of garden #%d", noted, pen.index)) end
end

-- Returns true if it ran (even if nothing needed planting), false if Remote mode can't work
local function remotePlantPass(floor, cropList)
    local mods = loadGameModules()
    if not mods then return false end
    local pen, why = penForFloor(mods, floor)
    if not pen then
        log("Plant", "Remote planting: " .. why, "err")
        return false
    end

    -- Empty tiles, straight from the game's own garden data
    local penData = readGardenData(mods, pen.index)
    local empty = {}
    for cell = 1, mods.GardenData.Cells() do
        local okAt, entry = pcall(mods.GardenData.At, penData, cell)
        if okAt and not entry then table.insert(empty, cell) end
    end
    log("Plant", string.format("Garden #%d: %d of %d tiles empty", pen.index, #empty, mods.GardenData.Cells()))
    if #empty == 0 then return true end

    -- which seed goes on which tile: one group per seed
    local groups = {}
    if farmExtras.SAME.on then
        local mem = farmExtras.SAME.mem[pen.index] or {}
        local byName, order = {}, {}
        for _, cell in ipairs(empty) do
            local key = mem[cell] or "*"
            if not byName[key] then byName[key] = {} table.insert(order, key) end
            table.insert(byName[key], cell)
        end
        for _, key in ipairs(order) do
            if key ~= "*" then
                table.insert(groups, {list = {key:lower()}, cells = byName[key], label = key})
            elseif #cropList > 0 then
                table.insert(groups, {list = cropList, cells = byName[key], label = table.concat(cropList, ", ") .. " (new tiles)"})
            else
                log("Plant", #byName[key] .. " tile(s) have no remembered crop and the Crops box is empty, left empty", "warn")
            end
        end
    else
        groups = {{list = cropList, cells = empty, label = table.concat(cropList, ", ")}}
    end

    local reach = (tonumber(mods.FarmConfig.PlaceReach) or 20) * 0.85
    local delay = math.clamp(tonumber(farmDragDelayBox.Text) or 0.12, 0.1, 2)
    local sent, messages = 0, 0
    for _, grp in ipairs(groups) do
    local seed = farming and equipSeed(grp.list) or nil
    if not seed then
        if farming then
            setFarmStatus("No seeds for " .. grp.label)
            log("Plant", string.format("No %s seeds: %d tile(s) left empty", grp.label, #grp.cells), "warn")
        end
    else
    if farmExtras.SAME.on then log("Plant", string.format("Same seed: %d tile(s) of %s", #grp.cells, grp.label)) end
    local count = tonumber(seed:GetAttribute("Count")) or #grp.cells
    if count < #grp.cells then
        log("Plant", string.format("Only %d %s seeds, planting %d of %d tiles", count, grp.label, count, #grp.cells), "warn")
    end

    local pending = {}
    for i = 1, math.min(count, #grp.cells) do
        local cell = grp.cells[i]
        local okS, soil = pcall(mods.GardenData.Soil, cell)
        table.insert(pending, {cell = cell, pos = okS and pen.floor:PointToWorldSpace(soil) or pen.floor.Position})
    end

    local stalls = 0

    while #pending > 0 and farming do
        local root = getMyRoot()
        if not root then break end
        local inReach, rest = {}, {}
        for _, p in ipairs(pending) do
            if (p.pos - root.Position).Magnitude <= reach then table.insert(inReach, p) else table.insert(rest, p) end
        end

        if #inReach == 0 and farmExtras.STP.on then
            -- hop to the corner spot that reaches the most remaining tiles
            stalls = stalls + 1
            if stalls > 4 then
                log("Plant", "Couldn't reach the remaining tiles from any corner spot", "warn")
                break
            end
            local best, bestN = nil, 0
            for _, s in ipairs(farmExtras.STP.corners(floor, root.Position)) do
                local n = 0
                for _, p in ipairs(pending) do
                    if (p.pos - (s + Vector3.new(0, 3, 0))).Magnitude <= reach then n = n + 1 end
                end
                if n > bestN then best, bestN = s, n end
            end
            if best then farmExtras.STP.tp(best) else farmExtras.STP.tp(pending[1].pos) end
        elseif #inReach == 0 then
            if farmStayMiddle then
                log("Plant", #pending .. " tile(s) are out of reach from the middle, skipped (use Stand: Walk lines to reach them)", "warn")
                break
            end
            -- walk toward the next tile that's out of reach
            stalls = stalls + 1
            if stalls > 3 then
                log("Plant", "Couldn't get within reach of the remaining tiles", "warn")
                break
            end
            farmMoveTo(pending[1].pos, 2, "tile #" .. pending[1].cell)
        else
            stalls = 0
            for i = 1, #inReach, 48 do
                if not farming then break end
                local batch = {}
                for j = i, math.min(i + 47, #inReach) do
                    table.insert(batch, {pen.index, inReach[j].cell})
                end
                setFarmStatus(string.format("Planting (remote) %d/%d", sent + #batch, sent + #inReach + #rest))
                local okF, err = pcall(mods.Remote.Fire, "GardenPlant", seed.Name, batch)
                if not okF then
                    log("Plant", "GardenPlant message failed: " .. tostring(err), "err")
                    return false
                end
                sent, messages = sent + #batch, messages + 1
                AIOHUB.wait(delay)
            end
            pending = rest
        end
    end
    end -- seed found
    end -- groups

    -- Check what the server accepted
    AIOHUB.wait(1)
    local after = readGardenData(mods, pen.index)
    local stillEmpty = 0
    for _, cell in ipairs(empty) do
        local okAt, entry = pcall(mods.GardenData.At, after, cell)
        if okAt and not entry then stillEmpty = stillEmpty + 1 end
    end
    log("Plant", string.format("Remote: sent %d tiles in %d message(s) | %d now planted, %d still empty",
        sent, messages, #empty - stillEmpty, stillEmpty), stillEmpty == 0 and "ok" or "warn")
    return true
end

-- ==========================================
-- QUEST CROPS: one crop only, tile by tile (used by the Quests page for
-- "Harvest 5 Cranberries" etc.). Never touches the rest of the garden.
-- ==========================================
farmExtras.QF = {}
-- your unlocked gardens: mods, {{index, floor CFrame}, ...}
function farmExtras.QF.pens()
    local mods = loadGameModules()
    if not mods then return nil, {} end
    local farm = myFarmModel()
    local data = player:FindFirstChild("Data")
    local uv = data and data:FindFirstChild("UnlockedPens")
    local unlocked = uv and uv.Value or mods.FarmConfig.StartingPens
    local list = {}
    for _, child in ipairs(farm and farm:GetChildren() or {}) do
        local idx, fcf = child:GetAttribute("PenIndex"), child:GetAttribute("Floor")
        if idx and typeof(fcf) == "CFrame" and mods.FarmConfig.IsGarden(idx) and idx <= unlocked then
            table.insert(list, {index = idx, floor = fcf})
        end
    end
    table.sort(list, function(a, b) return a.index < b.index end)
    return mods, list
end
-- your pet pens (not gardens): mods, {{index, floor, area, entries}, ...}
function farmExtras.QF.petPens()
    local mods = loadGameModules()
    if not mods then return nil, {} end
    local farm = myFarmModel()
    local data = player:FindFirstChild("Data")
    local uv = data and data:FindFirstChild("UnlockedPens")
    local unlocked = uv and uv.Value or mods.FarmConfig.StartingPens
    local list = {}
    for _, child in ipairs(farm and farm:GetChildren() or {}) do
        local idx, fcf, area = child:GetAttribute("PenIndex"), child:GetAttribute("Floor"), child:GetAttribute("Area")
        if idx and typeof(fcf) == "CFrame" and typeof(area) == "Vector2" and not mods.FarmConfig.IsGarden(idx) and idx <= unlocked then
            table.insert(list, {index = idx, floor = fcf, area = area, entries = readGardenData(mods, idx)})
        end
    end
    table.sort(list, function(a, b) return a.index < b.index end)
    return mods, list
end
-- every tile of those gardens: {pen, cell, pos, name, ready, kind}
function farmExtras.QF.tiles(mods, pens)
    local now = workspace:GetServerTimeNow()
    local out = {}
    for _, pen in ipairs(pens) do
        local data = readGardenData(mods, pen.index)
        for cell = 1, mods.GardenData.Cells() do
            local okAt, entry = pcall(mods.GardenData.At, data, cell)
            local okS, soil = pcall(mods.GardenData.Soil, cell)
            local t = {pen = pen, cell = cell, pos = okS and pen.floor:PointToWorldSpace(soil) or pen.floor.Position}
            if okAt and entry then
                t.name = farmExtras.SAME.entryName(entry)
                if type(entry) == "table" then
                    t.kind = entry.Kind
                    local placed, grow = tonumber(entry.PlacedAt), tonumber(entry.GrowTime)
                    t.ready = (placed and grow and placed + grow <= now) and true or false
                end
            end
            table.insert(out, t)
        end
    end
    return out
end
-- harvest the crop growing on one tile (stand on it, fire its Harvest prompt)
function farmExtras.QF.harvest(tile)
    local _, hum = getMyRoot()
    if hum then hum:UnequipTools() end -- Harvest prompts are off while you hold a tool
    farmExtras.STP.tp(tile.pos)
    AIOHUB.wait(0.35)
    local visuals = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("Visuals")
    local gv = visuals and visuals:FindFirstChild("GardenView")
    local best, bd
    for _, d in ipairs((gv or workspace):GetDescendants()) do
        if d:IsA("ProximityPrompt") and d.Enabled and d.ActionText:lower():find("harvest", 1, true) then
            local p = promptPos(d)
            local dist = p and Vector3.new(p.X - tile.pos.X, 0, p.Z - tile.pos.Z).Magnitude
            if dist and dist < 4 and (not bd or dist < bd) then best, bd = d, dist end
        end
    end
    if not best then return false end
    if not (type(fireproximityprompt) == "function" and pcall(fireproximityprompt, best)) then
        pcall(function() best:InputHoldBegin() end)
        AIOHUB.wait((best.HoldDuration or 0) + 0.05)
        pcall(function() best:InputHoldEnd() end)
    end
    AIOHUB.wait(0.4)
    return true
end
-- plant one seed on each of these tiles (remote, from right next to each tile)
function farmExtras.QF.plant(mods, crop, tiles)
    -- exactly "<Crop> Seed" (so Pumpkin never picks Midnight Pumpkin Seed)
    local want = crop:lower() .. " seed"
    local seed
    local _, hum0, char0 = getMyRoot()
    for _, c in ipairs({char0, player:FindFirstChildOfClass("Backpack")}) do
        for _, tl in ipairs(c and c:GetChildren() or {}) do
            if not seed and tl:IsA("Tool") and tl.Name:lower() == want then seed = tl end
        end
    end
    if not seed then return 0, "no " .. crop .. " Seed in your bag" end
    if seed.Parent ~= char0 and hum0 then hum0:EquipTool(seed) AIOHUB.wait(0.3) end
    local sent = 0
    for _, t in ipairs(tiles) do
        farmExtras.STP.tp(t.pos)
        AIOHUB.wait(0.2)
        if pcall(mods.Remote.Fire, "GardenPlant", seed.Name, {{t.pen.index, t.cell}}) then sent = sent + 1 end
        AIOHUB.wait(0.15)
    end
    local _, hum = getMyRoot()
    if hum then hum:UnequipTools() end
    return sent
end

-- ==========================================
-- SANTA PRESENTS: pick up "Present from Santa" gifts while the farm runs.
-- Prompts are collected once, then new ones are caught by an event (cheap).
-- Grabbed at the start of every pass and during the wait between passes.
-- ==========================================
local GF = {prompts = {}, conn = nil, tried = {}, warned = {}, lastCheck = 0,
    WORDS = {"present", "gift"}, ACTIONS = {"pick", "collect", "claim", "open"},
    RETRY = 15} -- RETRY = seconds before retrying a present that didn't pick up

function GF.hasWord(text, words)
    text = (text or ""):lower()
    for _, w in ipairs(words) do
        if text:find(w, 1, true) then return true end
    end
    return false
end

function GF.isGiftPrompt(pr)
    if not pr:IsA("ProximityPrompt") then return false end
    if not GF.hasWord(pr.ActionText, GF.ACTIONS) then return false end
    -- never anything on a player (e.g. a "Gift" trade prompt)
    for _, plr in ipairs(Players:GetPlayers()) do
        if plr.Character and pr:IsDescendantOf(plr.Character) then return false end
    end
    if GF.hasWord(pr.ObjectText, GF.WORDS) then return true end
    local cur = pr.Parent
    for _ = 1, 4 do
        if not cur or cur == workspace then break end
        if GF.hasWord(cur.Name, GF.WORDS) then return true end
        cur = cur.Parent
    end
    return false
end

local function watchGifts()
    if GF.conn then return end
    GF.prompts, GF.tried, GF.warned = {}, {}, {}
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("ProximityPrompt") and GF.isGiftPrompt(d) then GF.prompts[d] = true end
    end
    GF.conn = AIOHUB.on(workspace.DescendantAdded, function(d)
        if d:IsA("ProximityPrompt") then
            AIOHUB.defer(function()
                if d.Parent and GF.isGiftPrompt(d) then GF.prompts[d] = true end
            end)
        end
    end)
end

local function unwatchGifts()
    if GF.conn then GF.conn:Disconnect() GF.conn = nil end
    GF.prompts, GF.tried, GF.warned = {}, {}, {}
end

local function readyGifts()
    local list = {}
    for pr in pairs(GF.prompts) do
        if not pr.Parent then
            GF.prompts[pr], GF.tried[pr], GF.warned[pr] = nil, nil, nil
        elseif pr.Enabled and (not GF.tried[pr] or os.clock() - GF.tried[pr] > GF.RETRY) then
            local pos = promptPos(pr)
            if pos then table.insert(list, {prompt = pr, pos = pos}) end
        end
    end
    return list
end

local function firePrompt(pr)
    if type(fireproximityprompt) == "function" and pcall(fireproximityprompt, pr) then return end
    pcall(function() pr:InputHoldBegin() end)
    AIOHUB.wait((pr.HoldDuration or 0) + 0.05)
    pcall(function() pr:InputHoldEnd() end)
end

-- Picks up every present that's showing, then goes back to where you were. Returns how many.
-- force = "Pick up now" from the Events page (runs even with the farm or Gifts off)
local function collectGifts(force)
    local function active() return farmGifts or force end
    if not force and not farmGifts then return 0 end
    local list = readyGifts()
    if #list == 0 then return 0 end
    local root, hum = getMyRoot()
    if not root or not hum then return 0 end
    local home = root.CFrame
    local got = 0
    hum:UnequipTools() -- prompts in this game turn off while you hold a tool
    AIOHUB.wait(0.2)
    log("Gifts", string.format("%d present(s) showing, picking up", #list))

    for i, item in ipairs(orderByNearest(list, root.Position)) do
        if not active() then break end
        local pr = item.prompt
        if pr.Parent and pr.Enabled then
            setFarmStatus(string.format("Picking up present %d/%d", i, #list))
            local r = getMyRoot()
            if not r then break end
            local reach = math.clamp((pr.MaxActivationDistance or 10) - 2, 2, 8)
            local flat = Vector3.new(item.pos.X - r.Position.X, 0, item.pos.Z - r.Position.Z)
            if farmTeleport or not farming or flat.Magnitude > 60 then
                -- stand a few studs from it (not inside it), on our side
                local side = flat.Magnitude > 0.1 and -flat.Unit * 3 or Vector3.new(3, 0, 0)
                r.AssemblyLinearVelocity = Vector3.zero
                r.CFrame = CFrame.new(item.pos + side + Vector3.new(0, 3, 0))
                AIOHUB.wait(0.35)
            else
                farmMoveTo(item.pos, reach, "present")
            end
            faceTo(item.pos)
            firePrompt(pr)
            AIOHUB.wait(0.6)
            if not pr.Parent or not pr.Enabled then
                got = got + 1
                GF.prompts[pr], GF.tried[pr], GF.warned[pr] = nil, nil, nil
                log("Gifts", "Picked up: " .. (pr.ObjectText ~= "" and pr.ObjectText or "present"), "ok")
            else
                GF.tried[pr] = os.clock()
                if not GF.warned[pr] then
                    GF.warned[pr] = true
                    log("Gifts", string.format("Present didn't pick up (retrying every %ds): %s", GF.RETRY, pr:GetFullName()), "warn")
                end
            end
        end
    end

    -- go back to where we were (only if the present was far)
    local r = getMyRoot()
    if active() and r and (r.Position - home.Position).Magnitude > 20 then
        r.AssemblyLinearVelocity = Vector3.zero
        r.CFrame = home
        AIOHUB.wait(0.3)
    end
    if not farming then updateFarmButtons() end -- back to "Farm: Idle"
    return got
end

-- Called from the wait loops: grabs a present as soon as one shows up,
-- but only if nothing else (shop, breeder, ...) has the character.
local function giftsDuringWait()
    if not farmGifts or os.clock() - GF.lastCheck < 1 then return end
    GF.lastCheck = os.clock()
    if #readyGifts() == 0 then return end
    -- presents come first: the running feature hands over at its next safe point
    -- (farm / pets / shop between their steps) and nothing new starts
    Scheduler.priority = "Gifts"
    local ok, err = pcall(function()
        if Scheduler.acquire("Gifts", 90) then
            local okC, errC = pcall(collectGifts)
            if not okC then log("Gifts", "Pickup failed: " .. tostring(errC), "err") end
            Scheduler.release("Gifts")
        else
            log("Gifts", "Present showing but " .. tostring(Scheduler.owner) .. " kept the character for 90s", "warn")
        end
    end)
    if Scheduler.priority == "Gifts" then Scheduler.priority = nil end
    if not ok then log("Gifts", tostring(err), "err") end
end
-- runs all the time (farm on or off): grabs a present when one shows up and the character is free
AIOHUB.spawn(function()
    AIOHUB.wait(3)
    if farmGifts then pcall(watchGifts) end
    while true do
        AIOHUB.wait(1)
        pcall(giftsDuringWait)
    end
end)

function stopFarm()
    if not farming then return end
    farming = false
    Scheduler.release("Farm")
    log("Farm", "Stopped", "warn")
    clearGardenIndex()
    gardenCache = {}
    if farmThread and coroutine.running() ~= farmThread then task.cancel(farmThread) end
    farmThread = nil
    local root, hum = getMyRoot()
    if root and hum then
        hum.WalkSpeed = 16
        hum.AutoRotate = true
        hum:MoveTo(root.Position)
    end
    phantom.Visible = false
    updateFarmButtons()
end

local function trimText(t)
    return (t:match("^%s*(.-)%s*$"))
end

-- One full pass: harvest, plant, wait. Everything is logged.
-- Harvest + plant one garden
local function runGardenPass(pass, floor, gardenName)
    local root, hum = getMyRoot()
    if not root or not hum then return end
    log("Farm", string.format("--- Pass %d: %s --- %.1f x %.1f studs | %.0f studs from you",
        pass, gardenName, floor.Size.X, floor.Size.Z, (floor.Position - root.Position).Magnitude))

    local cropList = parseList(farmCropBox.Text)
    local cropSet = {}
    for _, c in ipairs(cropList) do cropSet[c] = true end

    if farmStayMiddle and not farmExtras.STP.on then
        local mid = gardenMiddle(floor)
        local r0 = getMyRoot()
        if r0 and Vector3.new(r0.Position.X - mid.X, 0, r0.Position.Z - mid.Z).Magnitude > 2 then
            farmMoveTo(mid, 1.5, "garden middle")
        end
    end

    if farmExtras.SAME.on then pcall(farmExtras.SAME.remember, floor, cropSet) end
    local cropsBefore, occBefore = getGardenObjects(floor, cropSet)
    log("Farm", string.format("%d crops, %d occupied spots (crops + sprinklers)", #cropsBefore, #occBefore))
    if #cropsBefore == 0 then
        log("Farm", "No crops named '" .. table.concat(cropList, ", ") .. "' on this garden", "warn")
    end

    -- 1a) HARVEST WITH SCYTHE: sweep each column while swinging (phantom M1)
    if farmHarvestMode == "Scythe" or farmHarvestMode == "Remote" then
        local useRemote = false
        local mods = nil
        if farmHarvestMode == "Remote" then
            mods = loadGameModules()
            useRemote = mods ~= nil and mods.Tools ~= nil and mods.ActionConfig ~= nil
            if not useRemote then
                log("Harvest", "Remote swings unavailable (couldn't load the game's Tools module), using phantom M1", "warn")
            end
        end
        local keyword = trimText(farmToolBox.Text)
        local tool = equipToolByName(keyword)
        if not tool then
            setFarmStatus("Harvest tool not found")
            AIOHUB.wait(1)
        else
            swingCount, swingFails, lastSwingBlock = 0, 0, ""
            local swinging = true
            local aimRadius, currentGoal = 13, nil
            local _, harvestHum = getMyRoot()
            if harvestHum then harvestHum.AutoRotate = false end -- we turn the character ourselves
            local swingThread = AIOHUB.spawn(function()
                while swinging and farming do
                    if tool.Parent == player.Character then
                        aimAtCrop(floor, cropSet, aimRadius, currentGoal)
                        if useRemote then
                            if remoteSwing(mods, tool) then swingCount = swingCount + 1 end
                        else
                            swingM1()
                        end
                    end
                    AIOHUB.wait(useRemote and 0.05 or (farmFast and 0.15 or 0.3))
                end
            end)

            -- Always start cutting from the top of the garden
            local lines, radius = nil, nil
            local path = nil
            if useRemote then lines, radius = sweepLinesFor(mods, floor) end
            if radius then aimRadius = radius end

            if farmExtras.STP.on then
                -- Teleport to each corner spot and cut everything around it. No fixed pauses:
                -- remote swings fire the moment the game's cooldown allows.
                swinging = false
                task.cancel(swingThread)
                local t0 = os.clock()
                local startCount = #getGardenObjects(floor, cropSet)
                local spots = farmExtras.STP.corners(floor, root.Position)
                local swings = 0
                local function cropsAt(i)
                    local list = {}
                    for _, cr in ipairs(getGardenObjects(floor, cropSet)) do
                        if farmExtras.STP.nearest(spots, cr.pos) == i then table.insert(list, cr) end
                    end
                    return list
                end
                for i, spot in ipairs(spots) do
                    if not farming then break end
                    if #cropsAt(i) > 0 then
                        setFarmStatus(string.format("Teleport harvest: corner %d/4", i))
                        farmExtras.STP.tp(spot)
                        local tries, fails = 0, 0
                        while farming and tries < 16 do
                            local group = cropsAt(i)
                            if #group == 0 then break end
                            local r = getMyRoot()
                            if not r then break end
                            -- face the nearest crop of this corner
                            local tgt, td = group[1].pos, math.huge
                            for _, cr in ipairs(group) do
                                local d = (cr.pos - r.Position).Magnitude
                                if d < td then tgt, td = cr.pos, d end
                            end
                            faceTo(tgt)
                            if tool.Parent ~= player.Character then tool = equipToolByName(keyword) or tool end
                            if useRemote then
                                local sent, why = false, nil
                                local waitUntil = os.clock() + 3
                                while farming and os.clock() < waitUntil do
                                    sent, why = remoteSwing(mods, tool)
                                    if sent then break end
                                    if why == "scythe not equipped" then tool = equipToolByName(keyword) or tool end
                                    RunService.Heartbeat:Wait()
                                end
                                if sent then swings = swings + 1 fails = 0 else
                                    fails = fails + 1
                                    if fails >= 2 then log("Harvest", "Couldn't swing: " .. tostring(why), "warn") break end
                                end
                                -- wait out the cooldown (lets the server remove what we cut)
                                while farming and os.clock() < swingReadyAt do RunService.Heartbeat:Wait() end
                            else
                                swingM1()
                                swings = swings + 1
                                AIOHUB.wait(farmExtras.STP.time(0.12, 0.03))
                            end
                            tries = tries + 1
                        end
                    end
                end
                -- anything left (odd tile sizes): teleport right next to it
                local left = getGardenObjects(floor, cropSet)
                for _, cr in ipairs(left) do
                    if not farming or swings > 120 then break end
                    farmExtras.STP.tp(cr.pos + Vector3.new(2, 0, 0))
                    faceTo(cr.pos)
                    if useRemote then
                        while farming and not remoteSwing(mods, tool) and os.clock() < swingReadyAt + 1 do RunService.Heartbeat:Wait() end
                    else
                        swingM1()
                    end
                    swings = swings + 1
                end
                log("Harvest", string.format("Teleport harvest: %d swings in %.1fs | crops %d -> %d",
                    swings, os.clock() - t0, startCount, #getGardenObjects(floor, cropSet)), "ok")
                swingCount = swings
                path = {} -- skip the walking sweep below
            elseif useRemote and farmStayMiddle then
                -- Stand still in the middle, turn 90 degrees before every swing,
                -- and stop once several swings in a row cut nothing
                swinging = false
                task.cancel(swingThread)
                local hx, hz = floor.Size.X / 2, floor.Size.Z / 2
                local reachNeeded = math.sqrt(hx * hx + hz * hz)
                if radius and radius < reachNeeded then
                    log("Harvest", string.format("From the middle the scythe covers %.0f of %.0f studs; crops near the edges may stay (Stand: Walk lines covers everything)",
                        radius, reachNeeded), "warn")
                end
                local t0 = os.clock()
                local yaw, quiet, swings = 0, 0, 0
                local failedSwings = 0
                local lastCount = #getGardenObjects(floor, cropSet)
                local startCount = lastCount
                while farming and swings < 24 and quiet < 4 and lastCount > 0 do
                    local r = getMyRoot()
                    if not r then break end
                    if tool.Parent ~= player.Character then tool = equipToolByName(keyword) or tool end
                    r.CFrame = CFrame.new(r.Position) * CFrame.Angles(0, math.rad(yaw), 0)
                    yaw = (yaw + 90) % 360
                    local sent, why = false, nil
                    local waitUntil = os.clock() + 4
                    while farming and os.clock() < waitUntil do
                        sent, why = remoteSwing(mods, tool)
                        if sent then break end
                        if why == "scythe not equipped" then tool = equipToolByName(keyword) or tool end
                        AIOHUB.wait(0.05)
                    end
                    if not sent then
                        failedSwings = failedSwings + 1
                        log("Harvest", "Couldn't swing for 4s: " .. tostring(why), "warn")
                        if failedSwings >= 3 then
                            log("Harvest", "Giving up on this harvest after 3 failed swings", "err")
                            break
                        end
                    else
                        failedSwings = 0
                    end
                    swings = swings + 1
                    setFarmStatus(string.format("Harvesting from the middle (swing %d)", swings))
                    AIOHUB.wait(0.35)
                    local cnt = #getGardenObjects(floor, cropSet)
                    if cnt < lastCount then quiet = 0 else quiet = quiet + 1 end
                    lastCount = cnt
                end
                log("Harvest", string.format("Middle harvest: %d swings in %.1fs | crops %d -> %d | server cooldown msgs: %d",
                    swings, os.clock() - t0, startCount, lastCount, serverCooldowns), "ok")
                swingCount = swings
                path = {} -- skip the walking sweep below
            end
            path = path or getSweepPath(floor, topCorner(floor), lines)
            if lines and #path > 0 then
                log("Harvest", string.format("Scythe slash radius %.1f studs -> walking %d line(s)", radius, lines))
            end
            if #path > 0 then
                log("Harvest", string.format("Sweeping %d line(s) with %s (%s swings), starting from the top",
                    #path / 2, tool.Name, useRemote and "remote" or "phantom M1"))
            end
            local t0 = os.clock()
            local timeouts = 0
            for i, pos in ipairs(path) do
                if not farming then break end
                local col = math.ceil(i / 2)
                setFarmStatus(string.format("Sweeping column %d/%d", col, #path / 2))
                if tool.Parent ~= player.Character then
                    log("Harvest", tool.Name .. " was unequipped, re-equipping", "warn")
                    tool = equipToolByName(keyword) or tool
                end
                currentGoal = pos
                local res = farmMoveTo(pos, 1.5, string.format("column %d %s", col, i % 2 == 1 and "start" or "end"))
                if res == "teleported" and not farmTeleport then timeouts = timeouts + 1 end
            end

            swinging = false
            task.cancel(swingThread)
            local _, hum2 = getMyRoot()
            if hum2 then hum2.AutoRotate = true end
            fwait(0.4)

            local cropsAfter = getGardenObjects(floor, cropSet)
            log("Harvest", string.format("Sweep done in %.1fs | %d swings | crops on garden %d -> %d",
                os.clock() - t0, swingCount, #cropsBefore, #cropsAfter), "ok")
            if swingFails > 0 then
                log("Harvest", string.format("%d swings skipped, no clickable spot (last reason: %s)", swingFails, lastSwingBlock), "warn")
            end
            if swingCount == 0 then
                log("Harvest", "No swings were sent at all", "err")
            end
            if timeouts > 0 then
                log("Harvest", timeouts .. " sweep points couldn't be walked to", "warn")
            end
        end
    end

    -- 1b) HARVEST BY HAND: trigger every ready crop's "Harvest [E]" prompt directly (fast)
    if farming and farmHarvestMode == "Hand" then
        local _, hum0 = getMyRoot()
        if hum0 then hum0:UnequipTools() end -- the game turns Harvest prompts off while you hold a tool
        AIOHUB.wait(farmExtras.STP.on and farmExtras.STP.time(0.25, 0.08) or 0.25)

        local function readyPrompts()
            promptListTime = 0 -- force a fresh prompt list
            findHarvestPromptAt(Vector3.zero, 0)
            local list = {}
            for _, pr in ipairs(promptList) do
                if pr.Parent and pr.Enabled and pr.ActionText:lower():find("harvest") then
                    local pos = promptPos(pr)
                    if pos and inFloor(floor, pos, 2) then table.insert(list, {prompt = pr, pos = pos}) end
                end
            end
            return list
        end

        local function fire(pr)
            if type(fireproximityprompt) == "function" and pcall(fireproximityprompt, pr) then return end
            pcall(function() pr:InputHoldBegin() end)
            if pr.HoldDuration > 0 then AIOHUB.wait(pr.HoldDuration + 0.02) end
            pcall(function() pr:InputHoldEnd() end)
        end

        local t0 = os.clock()
        local before = #getGardenObjects(floor, cropSet)
        local ready = readyPrompts()
        log("Harvest", string.format("Hand harvest: %d ready crop(s) on this garden", #ready))

        if farmExtras.STP.on then
            -- Teleport to each corner spot (one tile in), fire every ready crop around it
            -- at once, wait only until they're collected, then hop to the next corner.
            local spots = farmExtras.STP.corners(floor, root.Position)
            local groups = {{}, {}, {}, {}}
            for _, item in ipairs(ready) do
                table.insert(groups[farmExtras.STP.nearest(spots, item.pos)], item)
            end
            local function allDone(group)
                for _, it in ipairs(group) do
                    if it.prompt.Parent and it.prompt.Enabled then return false end
                end
                return true
            end
            local done = 0
            for i, spot in ipairs(spots) do
                if not farming then break end
                local group = groups[i]
                if #group > 0 then
                    setFarmStatus(string.format("Teleport harvest: corner %d/4 (%d crops)", i, #group))
                    farmExtras.STP.tp(spot)
                    for _, it in ipairs(group) do
                        local pr = it.prompt
                        AIOHUB.spawn(function() fire(pr) end) -- all at once, no delay
                    end
                    -- enough time to collect everything here before moving on
                    local tw = os.clock()
                    local maxWait = farmExtras.STP.time(0.8, 0.2) -- moves on as soon as all are collected anyway
                    repeat RunService.Heartbeat:Wait() until allDone(group) or os.clock() - tw > maxWait
                    done = done + #group
                end
            end
            -- Anything still showing Harvest: teleport right next to it
            local left = readyPrompts()
            for _, item in ipairs(left) do
                if not farming then break end
                local pr = item.prompt
                if pr.Parent and pr.Enabled then
                    farmExtras.STP.tp(item.pos + Vector3.new(2, 0, 0))
                    fire(pr)
                    local tw = os.clock()
                    local maxWait = farmExtras.STP.time(0.4, 0.12)
                    repeat RunService.Heartbeat:Wait() until not (pr.Parent and pr.Enabled) or os.clock() - tw > maxWait
                end
            end
            ready = {} -- skip the normal rounds below
        end

        -- Round 1: trigger them all from where we stand
        for i, item in ipairs(orderByGrid(ready, floor, root.Position)) do
            if not farming then break end
            setFarmStatus(string.format("Harvesting by hand %d/%d", i, #ready))
            fire(item.prompt)
            AIOHUB.wait(farmFast and 0.03 or 0.08)
        end

        -- Round 2: anything still ready is probably out of range, walk next to it and try again
        if not farmExtras.STP.on then AIOHUB.wait(0.5) end
        local left = farmExtras.STP.on and {} or readyPrompts()
        if #left > 0 then
            log("Harvest", #left .. " crop(s) didn't harvest from a distance, walking to them")
            local r = getMyRoot()
            for i, item in ipairs(orderByGrid(left, floor, r and r.Position or left[1].pos)) do
                if not farming then break end
                if item.prompt.Parent and item.prompt.Enabled then
                    setFarmStatus(string.format("Harvesting by hand (close) %d/%d", i, #left))
                    local reach = math.clamp((item.prompt.MaxActivationDistance or 10) - 2, 2, 8)
                    farmMoveTo(item.pos, reach, "crop")
                    faceTo(item.pos)
                    fire(item.prompt)
                    AIOHUB.wait(farmFast and 0.05 or 0.12)
                end
            end
        end

        AIOHUB.wait(farmExtras.STP.on and farmExtras.STP.time(0.1, 0.03) or 0.4)
        local after = #getGardenObjects(floor, cropSet)
        local stillReady = #readyPrompts()
        log("Harvest", string.format("Hand harvest done in %.1fs | crops %d -> %d | %d still showing Harvest",
            os.clock() - t0, before, after, stillReady), stillReady == 0 and "ok" or "warn")
    end

    -- 2) PLANT
    if farming and farmPlantMode == "Remote" then
        if not remotePlantPass(floor, cropList) then
            log("Plant", "Remote planting unavailable, switching to Drag", "warn")
            farmPlantMode = "Drag"
            updateFarmButtons()
        end
    end
    if farming and (farmPlantMode == "Drag" or farmPlantMode == "Click") then
        local _, occupied = getGardenObjects(floor, cropSet)
        local cells = getCells(floor)
        local empty, labels, isEmpty = {}, {}, {}
        local remembered = 0
        local now = os.clock()
        for _, cell in ipairs(cells) do
            if cellOccupied(cell, occupied) then
                recentlyPlanted[cell.label] = nil -- we can see it now, no need to remember
            elseif recentlyPlanted[cell.label] and now - recentlyPlanted[cell.label] < PLANT_MEMORY then
                remembered = remembered + 1 -- planted by us recently, just not visible as a crop yet
            else
                isEmpty[cell] = true
                table.insert(empty, cell)
                table.insert(labels, cell.label)
            end
        end
        log("Plant", string.format("%d of %d tiles empty%s%s", #empty, #cells,
            remembered > 0 and string.format(" (%d skipped: planted recently)", remembered) or "",
            #empty > 0 and (": " .. table.concat(labels, " ")) or ""))
        local modelsBefore = countModelsOnFloor(floor)

        if #empty > 0 then
            local seed = equipSeed(cropList)
            if not seed then
                setFarmStatus("No seeds in backpack")
            else
                local clicked, skipped = 0, 0
                local leftovers = empty
                if farmPlantMode == "Drag" then
                    local dragged, rest = dragPlant(floor, cells, isEmpty)
                    clicked = dragged
                    -- Check which dragged tiles actually got planted
                    AIOHUB.wait(0.6)
                    learnNewNames(floor, modelsBefore, cropSet)
                    local _, occNow = getGardenObjects(floor, cropSet)
                    local unreachable = {}
                    for _, c in ipairs(rest) do unreachable[c] = true end
                    local missed, missedLabels = {}, {}
                    for _, c in ipairs(empty) do
                        if not unreachable[c] and not cellOccupied(c, occNow) then
                            table.insert(missed, c)
                            table.insert(missedLabels, c.label)
                            recentlyPlanted[c.label] = nil
                        end
                    end
                    leftovers = rest
                    for _, c in ipairs(missed) do table.insert(leftovers, c) end
                    if #missed > 0 then
                        log("Plant", string.format("%d dragged tile(s) didn't take: %s - clicking them",
                            #missed, table.concat(missedLabels, " ")), "warn")
                    end
                    if #rest > 0 then
                        log("Plant", #rest .. " tile(s) out of drag reach, clicking them one by one", "warn")
                    end
                end
                root = getMyRoot()
                local order = #leftovers > 0 and orderByGrid(leftovers, floor, root and root.Position or leftovers[1].pos) or {}
                for i, cell in ipairs(order) do
                    if not farming then break end
                    if seed.Parent ~= player.Character then
                        seed = equipSeed(cropList)
                        if not seed then
                            log("Plant", "Ran out of seeds", "warn")
                            setFarmStatus("Out of seeds")
                            break
                        end
                    end
                    setFarmStatus(string.format("Planting %d/%d", i, #order))

                    -- Stand next to the tile (not on it) so it's visible to click
                    root = getMyRoot()
                    if root then
                        local away = Vector3.new(root.Position.X - cell.pos.X, 0, root.Position.Z - cell.pos.Z)
                        local standPos = cell.pos
                        if away.Magnitude > 0.1 then standPos = cell.pos + away.Unit * 4 end
                        farmMoveTo(standPos, 1.5, "tile " .. cell.label)
                        faceTo(cell.pos)
                        AIOHUB.wait(math.clamp(tonumber(farmDragDelayBox.Text) or 0.12, 0.05, 1))
                        local ok, info = clickWorld(cell.pos)
                        if ok then
                            clicked = clicked + 1
                            recentlyPlanted[cell.label] = os.clock()
                        else
                            skipped = skipped + 1
                            log("Plant", "Tile " .. cell.label .. " not clicked: " .. info, "warn")
                        end
                        fwait(0.35)
                    end
                end

                -- Learn what a freshly planted tile looks like (new model names on the garden)
                fwait(0.5)
                learnNewNames(floor, modelsBefore, cropSet)

                -- Check which tiles actually got planted
                local _, occAfter = getGardenObjects(floor, cropSet)
                local still = {}
                for _, cell in ipairs(empty) do
                    if not cellOccupied(cell, occAfter) then table.insert(still, cell.label) end
                end
                log("Plant", string.format("Clicked %d tiles (%d skipped) | %d/%d now planted%s",
                    clicked, skipped, #empty - #still, #empty,
                    #still > 0 and (" | still empty: " .. table.concat(still, " ")) or ""),
                    #still == 0 and "ok" or "warn")
            end
        end
    end

end

-- SMART TIMING: instead of a fixed wait, watch the gardens' "Harvest" prompts and
-- start the next pass as soon as enough crops are ready (Max wait is the fallback).
-- Prompts are collected once, then new ones are picked up by an event, so this is cheap.
local lastGrowTime = nil -- seconds the last batch took to ripen (learned)
local function smartWait(pass, floors, maxWait)
    -- Watches EACH garden on its own: as soon as one garden's batch is ready
    -- (Ready % of what's planted there), the next pass starts and only harvests
    -- the gardens that are ready. No more waiting for every garden to catch up.
    local t0 = os.clock()
    local prompts, seen, floorOf = {}, {}, {}
    local function consider(d)
        if seen[d] or not d:IsA("ProximityPrompt") then return end
        local pos = promptPos(d)
        if not pos then return end
        for i, floor in ipairs(floors) do
            if inFloor(floor, pos, 2) then
                seen[d] = true
                floorOf[d] = i
                table.insert(prompts, d)
                return
            end
        end
    end
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("ProximityPrompt") then consider(d) end
    end
    local conn = AIOHUB.on(workspace.DescendantAdded, function(d)
        if d:IsA("ProximityPrompt") then AIOHUB.defer(consider, d) end
    end)

    -- what's planted in each garden
    local cropSet = {}
    for _, n in ipairs(parseList(farmCropBox.Text)) do cropSet[n] = true end
    local planted, targets = {}, {}
    local pct = math.clamp(tonumber(farmReadyBox.Text) or 90, 1, 100)
    local totalPlanted = 0
    for i, floor in ipairs(floors) do
        local _, occupied = getGardenObjects(floor, cropSet)
        planted[i] = #occupied > 0 and #occupied or #getCells(floor)
        targets[i] = math.max(1, math.ceil(planted[i] * pct / 100))
        totalPlanted = totalPlanted + planted[i]
    end
    local minWait = 1.5 -- let the server catch up after planting

    log("Farm", string.format("Pass %d finished (%d garden(s)). Smart wait: harvest each garden at %d%% ready, max %ds%s",
        pass, #floors, pct, maxWait, lastGrowTime and string.format(", last grow took %.0fs", lastGrowTime) or ""))

    local readyPer, lastPer, risePer = {}, {}, {}
    for i = 1, #floors do lastPer[i], risePer[i] = -1, os.clock() end
    local reason, readyFloors = "max wait reached", nil
    local totalReady = 0
    while farming do
        local elapsed = os.clock() - t0
        for i = 1, #floors do readyPer[i] = 0 end
        for k = #prompts, 1, -1 do
            local pr = prompts[k]
            if not pr.Parent then
                seen[pr] = nil
                floorOf[pr] = nil
                table.remove(prompts, k)
            elseif pr.Enabled and pr.ActionText:lower():find("harvest") then
                local i = floorOf[pr]
                if i then readyPer[i] = readyPer[i] + 1 end
            end
        end
        totalReady = 0
        local doneList, names = {}, {}
        for i = 1, #floors do
            totalReady = totalReady + readyPer[i]
            if readyPer[i] > lastPer[i] then risePer[i] = os.clock() end
            lastPer[i] = readyPer[i]
            local full = readyPer[i] >= targets[i]
            -- most of it ripened and nothing new for 6s (some tiles weren't planted)
            local stalled = readyPer[i] > 0 and readyPer[i] >= math.ceil(planted[i] * 0.5) and os.clock() - risePer[i] > 6
            if elapsed >= minWait and (full or stalled) then
                doneList[floors[i]] = true
                table.insert(names, string.format("#%d %d/%d", i, readyPer[i], planted[i]))
            end
        end
        if #names > 0 then
            readyFloors = doneList
            reason = "ready: garden " .. table.concat(names, ", ")
            break
        end
        if elapsed >= maxWait then break end

        local eta = ""
        if lastGrowTime and lastGrowTime > elapsed then
            eta = string.format(" | ~%ds", math.ceil(lastGrowTime - elapsed))
        end
        setFarmStatus(string.format("Waiting: %d/%d ready%s (max %ds)", totalReady, totalPlanted, eta, math.ceil(maxWait - elapsed)))
        giftsDuringWait()
        AIOHUB.wait(0.3)
    end
    conn:Disconnect()

    -- the next pass only visits the gardens that are ready (nil = all of them)
    farmExtras.readyFloors = readyFloors
    if farming then
        local took = os.clock() - t0
        if totalReady > 0 then lastGrowTime = took end
        log("Farm", string.format("Smart wait done after %.1fs: %s", took, reason), totalReady > 0 and "ok" or "warn")
    end
end

-- One full pass: every garden in the Garden box, then wait
local function runFarmPass(pass)
    local root, hum = getMyRoot()
    if not root or not hum then
        log("Farm", "No character yet, waiting", "warn")
        AIOHUB.wait(2)
        return
    end

    local names, floors, found = {}, {}, {}
    for name in string.gmatch(farmGardenBox.Text, "[^,]+") do
        local trimmed = trimText(name)
        if trimmed ~= "" then
            local floor = findGardenByName(trimmed)
            if floor then
                table.insert(names, trimmed)
                table.insert(floors, floor)
            else
                log("Farm", "Garden '" .. trimmed .. "' not found", "err")
            end
        end
    end
    if #floors == 0 then
        setFarmStatus("Garden not found")
        AIOHUB.wait(2)
        return
    end
    buildGardenIndex(floors)

    -- take the character (waits if the shop / breeder is mid-trip)
    Scheduler.acquire("Farm", nil, function(owner)
        setFarmStatus("Waiting for " .. owner .. " to finish")
    end)

    -- SANTA PRESENTS first (then back to where we were)
    if farming and farmGifts then
        local okG, errG = pcall(collectGifts)
        if not okG then log("Gifts", "Pickup failed: " .. tostring(errG), "err") end
    end

    local onlyReady = farmExtras.readyFloors
    farmExtras.readyFloors = nil
    -- someone with priority (pet droppings, presents) is waiting: hand the character over between gardens
    farmExtras.handOver = farmExtras.handOver or function()
        local p = Scheduler.priority
        if not p or p == "Farm" or Scheduler.owner ~= "Farm" then return end
        setFarmStatus("Letting " .. tostring(p) .. " go first")
        Scheduler.release("Farm")
        local t0 = os.clock()
        AIOHUB.wait(0.3)
        while farming and Scheduler.priority and Scheduler.priority ~= "Farm" and os.clock() - t0 < 90 do AIOHUB.wait(0.25) end
        Scheduler.acquire("Farm", nil)
    end
    for i, floor in ipairs(floors) do
        if not farming then break end
        farmExtras.handOver()
        if onlyReady and not onlyReady[floor] then
            -- this garden isn't ripe yet: skip it this pass
        else
        setFarmStatus(string.format("Going to %s (%d/%d)", names[i], i, #floors))
        -- Teleport to a garden that's far away (e.g. Garden 1 -> Garden 3) instead of walking there
        local r = getMyRoot()
        local farAway = math.max(floor.Size.X, floor.Size.Z) / 2 + 8
        if r and Vector3.new(r.Position.X - floor.Position.X, 0, r.Position.Z - floor.Position.Z).Magnitude > farAway then
            local corner = topCorner(floor)
            local inward = (floor.Position - corner) * Vector3.new(1, 0, 1)
            local spot = corner + (inward.Magnitude > 0 and inward.Unit * 4 or Vector3.zero)
            r.AssemblyLinearVelocity = Vector3.zero
            r.CFrame = CFrame.new(spot + Vector3.new(0, 3, 0))
            log("Farm", "Teleported to " .. names[i])
            AIOHUB.wait(0.4)
        end
        local ok, err = pcall(runGardenPass, pass, floor, names[i])
        if not ok then log("Farm", names[i] .. " failed: " .. tostring(err), "err") end
        end
    end

    -- PETS + SHOP (Pets & Shop page)
    if farming and farmExtras.beforeWait then
        local okX, errX = pcall(farmExtras.beforeWait)
        if not okX then log("Farm", "Pets/Shop step failed: " .. tostring(errX), "err") end
    end

    -- free time starts: others (shop, breeder, hunt) may use the character now
    Scheduler.release("Farm")

    -- WAIT
    local waitTime = math.max(tonumber(farmWaitBox.Text) or 60, 0)
    if farmSmartTiming and farmHarvestMode ~= "Off" then
        smartWait(pass, floors, waitTime)
        return
    end
    log("Farm", string.format("Pass %d finished (%d garden(s)), waiting %ds", pass, #floors, waitTime))
    local waitEnd = os.clock() + waitTime
    while farming and os.clock() < waitEnd do
        setFarmStatus(string.format("Next pass in %ds", math.ceil(waitEnd - os.clock())))
        giftsDuringWait()
        AIOHUB.wait(0.25)
    end
end

function startFarm()
    if farming then return end
    for _, box in ipairs({farmGardenBox, farmCropBox, farmGridBox, farmWaitBox, farmSpeedBox, farmToolBox, farmDragDelayBox, farmReadyBox}) do
        box:ReleaseFocus()
    end
    farming = true
    updateFarmButtons()
    watchGifts()
    log("Farm", string.format("Started | gifts: %s | harvest: %s | plant: %s | move: %s | fast: %s | speed: %s | grid: %s",
        farmGifts and "on" or "off", farmHarvestMode, farmPlantMode, farmTeleport and "teleport" or "walk",
        tostring(farmFast), farmSpeedBox.Text, farmGridBox.Text) ..
        (farmSmartTiming and (" | timing: smart " .. farmReadyBox.Text .. "%") or " | timing: fixed"), "ok")

    -- Watchdog: if the farm hasn't changed what it's doing for 30s, say so in the log
    lastFarmStatusTime = os.clock()
    AIOHUB.spawn(function()
        local warned = false
        while farming do
            AIOHUB.wait(5)
            local idle = os.clock() - lastFarmStatusTime
            if farming and idle > 30 and not lastFarmStatus:find("Next pass", 1, true) and not lastFarmStatus:find("Waiting:", 1, true) then
                if not warned then
                    log("Farm", string.format("No progress for %ds, stuck at: '%s'", math.floor(idle), lastFarmStatus), "err")
                    warned = true
                end
            else
                warned = false
            end
        end
    end)

    farmThread = AIOHUB.spawn(function()
        local pass = 0
        while farming do
            pass = pass + 1
            -- An error no longer silently kills the farm: it's logged and the next pass starts
            local ok, err = pcall(runFarmPass, pass)
            Scheduler.release("Farm")
            if not ok then
                log("Farm", "Pass " .. pass .. " crashed: " .. tostring(err), "err")
                setFarmStatus("Error, see log")
                AIOHUB.wait(2)
            end
        end
    end)
end

AIOHUB.on(farmStartBtn.MouseButton1Click, function()
    if farming then stopFarm() else startFarm() end
end)
AIOHUB.on(farmTimingBtn.MouseButton1Click, function()
    farmSmartTiming = not farmSmartTiming
    updateFarmButtons()
end)
AIOHUB.on(farmHarvestBtn.MouseButton1Click, function()
    if farmHarvestMode == "Hand" then farmHarvestMode = "Remote"
    elseif farmHarvestMode == "Remote" then farmHarvestMode = "Scythe"
    elseif farmHarvestMode == "Scythe" then farmHarvestMode = "Off"
    else farmHarvestMode = "Hand" end
    updateFarmButtons()
end)
AIOHUB.on(farmPlantBtn.MouseButton1Click, function()
    if farmPlantMode == "Remote" then farmPlantMode = "Drag"
    elseif farmPlantMode == "Drag" then farmPlantMode = "Click"
    elseif farmPlantMode == "Click" then farmPlantMode = "Off"
    else farmPlantMode = "Remote" end
    updateFarmButtons()
end)
AIOHUB.on(farmMoveBtn.MouseButton1Click, function() farmTeleport = not farmTeleport updateFarmButtons() end)
AIOHUB.on(farmFastBtn.MouseButton1Click, function() farmFast = not farmFast updateFarmButtons() end)
AIOHUB.on(farmExtras.SAME.btn.MouseButton1Click, function()
    farmExtras.SAME.on = not farmExtras.SAME.on
    updateFarmButtons()
    log("Plant", farmExtras.SAME.on and "Same seed ON: harvested tiles get the same crop back (Crops box = seed for brand-new empty tiles)" or "Same seed OFF: every tile gets the Crops box seed", "ok")
end)
AIOHUB.on(farmExtras.STP.btn.MouseButton1Click, function()
    farmExtras.STP.speed = farmExtras.STP.speed % 5 + 1 -- I -> II -> III -> IV -> V -> I
    updateFarmButtons()
end)
AIOHUB.on(farmStandBtn.MouseButton1Click, function()
    -- Walk lines -> Middle -> Teleport -> Walk lines
    if farmExtras.STP.on then farmExtras.STP.on, farmStayMiddle = false, false
    elseif farmStayMiddle then farmExtras.STP.on, farmStayMiddle = true, false
    else farmStayMiddle = true end
    updateFarmButtons()
end)
-- Gifts are switched from the Events page
farmExtras.giftsOn = function() return farmGifts end
farmExtras.setGifts = function(on)
    farmGifts = on and true or false
    if farmGifts then watchGifts() else unwatchGifts() end
    updateFarmButtons()
end
farmExtras.giftsSeen = function() return #readyGifts() end
-- "Pick up now": works with the farm stopped too (teleports to each present)
farmExtras.collectGiftsNow = function()
    local wasWatching = GF.conn ~= nil
    if Scheduler.owner == "Farm" then
        log("Gifts", "The farm is mid-pass, it picks presents up at the start of every pass")
        return 0
    end
    watchGifts()
    if not Scheduler.acquire("Gifts", 5) then
        log("Gifts", "Character is busy with " .. tostring(Scheduler.owner) .. ", try again", "warn")
        return 0
    end
    local ok, res = pcall(collectGifts, true)
    Scheduler.release("Gifts")
    if not wasWatching and not farmGifts then unwatchGifts() end
    if not ok then log("Gifts", "Pickup failed: " .. tostring(res), "err") return 0 end
    if res == 0 then log("Gifts", "No presents showing right now") end
    return res
end
updateFarmButtons()

farmExtras.ownFarm = ownFarm
farmExtras.getMyRoot = getMyRoot
farmExtras.farmMoveTo = farmMoveTo
farmExtras.promptPos = promptPos
farmExtras.setFarmStatus = setFarmStatus
farmExtras.statusLabel = farmStatus
farmExtras.isTeleport = function() return farmTeleport end
Scheduler.options.farm = {
    get = function()
        return {harvest = farmHarvestMode, plant = farmPlantMode, teleport = farmTeleport, fast = farmFast,
            middle = farmStayMiddle, standtp = farmExtras.STP.on, tpspeed = farmExtras.STP.speed, same = farmExtras.SAME.on, smart = farmSmartTiming, gifts = farmGifts}
    end,
    set = function(t)
        if type(t) ~= "table" then return end
        if t.harvest ~= nil then farmHarvestMode = t.harvest end
        if t.plant ~= nil then farmPlantMode = t.plant end
        if t.teleport ~= nil then farmTeleport = t.teleport end
        if t.fast ~= nil then farmFast = t.fast end
        if t.middle ~= nil then farmStayMiddle = t.middle end
        if t.standtp ~= nil then farmExtras.STP.on = t.standtp end
        if tonumber(t.tpspeed) then farmExtras.STP.speed = math.clamp(math.floor(tonumber(t.tpspeed)), 1, 5) end
        if t.smart ~= nil then farmSmartTiming = t.smart end
        if t.same ~= nil then farmExtras.SAME.on = t.same end
        if t.gifts ~= nil then farmGifts = t.gifts end
        updateFarmButtons()
    end,
}

end -- section

-- ==========================================
-- [5b] FARM PAGE 2: PETS & SHOP
-- Collects pet droppings in your pens and auto-buys chosen seeds / eggs.
-- ==========================================
-- Shared with other sections:
local autoBuying, stopAutoBuy, stopAutoBreed, stopHatch
do
local GuiService = game:GetService("GuiService")
local X = farmExtras

-- Farm / Pets & Shop / Events tabs are built further down (after the pages)

local page = Instance.new("ScrollingFrame") -- scrolls: Pets, Auto Buy and Auto Breeder
page.Size = UDim2.new(1, 0, 1, 0)
page.CanvasSize = UDim2.new(0, 0, 0, 1080)
page.ScrollBarThickness = 4
page.ScrollBarImageColor3 = Color3.fromRGB(214, 172, 96)
page.BackgroundColor3 = Color3.fromRGB(20, 22, 24)
page.BorderSizePixel = 0
page.Active = true
page.ZIndex = 10
page.Visible = false
page.Parent = farmFrame

local function pButton(text, x, y, w, h, color)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, w or 107, 0, h or 28)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = color or Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(200, 215, 230)
    b.Font = Enum.Font.GothamSemibold
    b.TextSize = 11
    b.ZIndex = 11
    b.Parent = page
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end
local function pLabel(text, x, y, w, h, size, center)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0, w or 60, 0, h or 28)
    l.Position = UDim2.new(0.5, x, 0, y)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(150, 160, 170)
    l.Font = Enum.Font.Gotham
    l.TextSize = size or 11
    l.TextWrapped = true
    l.TextXAlignment = center and Enum.TextXAlignment.Center or Enum.TextXAlignment.Left
    l.ZIndex = 11
    l.Parent = page
    return l
end
local function pBox(text, x, y, w, h)
    local b = Instance.new("TextBox")
    b.Size = UDim2.new(0, w or 50, 0, h or 26)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Font = Enum.Font.Gotham
    b.TextSize = 11
    b.ClearTextOnFocus = false
    b.ClipsDescendants = true
    b.ZIndex = 11
    b.Parent = page
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end
local function header(text, y)
    local l = pLabel(text, -110, y, 220, 18, 12, true)
    l.Font = Enum.Font.Garamond
    l.TextSize = 17
    l.TextColor3 = Color3.fromRGB(232, 198, 122)
    return l
end


-- PETS
header("Pet Droppings", 30)
local petToggle = pButton("", -110, 52, 107)
local petNowBtn = pButton("Collect now", 3, 52, 107)
pLabel("Match", -110, 84, 40, 26)
local petWordsBox = pBox("collect, poop, dropping, dung, gather, produce", -68, 84, 110, 26)
pLabel("Every (s)", 44, 84, 36, 26, 10)
local petEveryBox = pBox("30", 80, 84, 30, 26)
petWordsBox.TextXAlignment = Enum.TextXAlignment.Left
local petInfo = pLabel("Every 30s: pauses the farm, collects all droppings (3s), farm resumes.", -110, 112, 220, 26, 10)

-- SHOP
header("Auto Buy", 144)
local buyToggle = pButton("", -110, 166, 107)
local buyNowBtn = pButton("Buy now", 3, 166, 107)
local buyListBox = pBox("all", -110, 198, 220, 52)
buyListBox.PlaceholderText = "all / all eggs / all seeds / item names"
buyListBox.TextWrapped = true
buyListBox.MultiLine = true
buyListBox.TextXAlignment = Enum.TextXAlignment.Left
buyListBox.TextYAlignment = Enum.TextYAlignment.Top
pLabel("Check every (s)", -110, 256, 95, 26)
local buyEveryBox = pBox("20", -12, 256, 40, 26)
pLabel("Max each", 34, 256, 52, 26)
local buyMaxBox = pBox("99", 86, 256, 24, 26)
local exportBtn = pButton("Export shop code", -110, 288, 220, 26)
local buyInfo = pLabel("", -110, 318, 220, 66, 10)

-- BREEDER
header("Auto Breeder", 392)
local breedToggle = pButton("", -110, 414, 107)
local breedNowBtn = pButton("Feed now", 3, 414, 107)
pLabel("Food", -110, 446, 40, 26)
local breedFoodBox = pBox("auto", -68, 446, 178, 26)
breedFoodBox.TextXAlignment = Enum.TextXAlignment.Left
pLabel("Every (min)", -110, 478, 70, 26)
local breedEveryBox = pBox("15", -38, 478, 40, 26)
pLabel("Prompt", 10, 478, 44, 26)
local breedWordsBox = pBox("feed", 54, 478, 56, 26)
local exportPetBtn = pButton("Export pet code", -110, 510, 220, 26)
local breedInfo = pLabel("auto = the food you have the most of. Every pet gets that same food.", -110, 540, 220, 52, 10)
breedInfo.TextYAlignment = Enum.TextYAlignment.Top

-- HATCHERY
header("Hatchery", 598)
local hatchToggle = pButton("", -110, 620, 107)
local hatchNowBtn = pButton("Run now", 3, 620, 107)
pLabel("Pen", -110, 652, 30, 26)
local hatchPenBox = pBox("2", -80, 652, 30, 26)
pLabel("Eggs", -42, 652, 34, 26)
local hatchEggsBox = pBox("Basic Egg, Silver Egg", -6, 652, 116, 26)
hatchEggsBox.TextXAlignment = Enum.TextXAlignment.Left
pLabel("Pick up", -110, 684, 46, 26)
local hatchPickBox = pBox("pick up, pickup, take, store, grab, carry", -62, 684, 172, 26)
hatchPickBox.TextXAlignment = Enum.TextXAlignment.Left
local hatchInfo = pLabel("Places your eggs in the pen, hatches them, then puts the pets in your inventory.", -110, 714, 220, 60, 10)
hatchInfo.TextYAlignment = Enum.TextYAlignment.Top

-- MONARCH SHARDS
header("Monarch Shards", 782)
local shardToggle = pButton("", -110, 804, 107)
local shardNowBtn = pButton("Run now", 3, 804, 107)
local SH = {} -- boss settings (kept in a table to save locals)
local stopShardsFn = nil
pLabel("Boss", -110, 836, 34, 26)
SH.bossBox = pBox("Slate Monarch", -74, 836, 100, 26)
pLabel("Hover", 32, 836, 36, 26)
SH.hoverBox = pBox("3", 70, 836, 40, 26)
pLabel("Weapon", -110, 868, 50, 26)
SH.weaponBox = pBox("Crystal Sword", -58, 868, 98, 26)
pLabel("Min dur", 44, 868, 40, 26)
SH.minDurBox = pBox("500", 82, 868, 28, 26)
AIOHUB.on(SH.minDurBox.FocusLost, function()
    Scheduler.minDurability = tonumber(SH.minDurBox.Text) or 500
end)
SH.modeBtn = pButton("", -110, 900, 220, 26)
SH.shardsOnly = false -- true = only take shards (no altar, no boss)
local shardInfo = pLabel("Teleports to the altar, takes every Monarch Shard, places them, then fights the boss with your weapon (spams M1).", -110, 930, 220, 52, 10)
shardInfo.TextYAlignment = Enum.TextYAlignment.Top
function SH.refreshMode()
    SH.modeBtn.Text = SH.shardsOnly and "Mode: Shards only (no altar / boss)" or "Mode: Take + altar + fight boss"
end
SH.refreshMode()
AIOHUB.on(SH.modeBtn.MouseButton1Click, function()
    SH.shardsOnly = not SH.shardsOnly
    SH.refreshMode()
    log("Shards", SH.shardsOnly and "Mode: shards only" or "Mode: take, place, fight", "ok")
end)
Scheduler.options.shards = {
    get = function() return {shardsOnly = SH.shardsOnly} end,
    set = function(t) if t.shardsOnly ~= nil then SH.shardsOnly = t.shardsOnly SH.refreshMode() end end,
}

-- Hold the weapon and swing: the tool's own Activate + a real left click on the target
-- (the game reads the mouse). Never clicks on the hub window.
function SH.swing(tool, target)
    if tool then pcall(function() tool:Activate() end) end
    local cam = workspace.CurrentCamera
    if not cam then return end
    local vs = cam.ViewportSize
    local spots = {}
    if target then
        local sp, on = cam:WorldToViewportPoint(target)
        if on then table.insert(spots, Vector2.new(sp.X, sp.Y)) end
    end
    table.insert(spots, Vector2.new(vs.X / 2, vs.Y * 0.6))
    table.insert(spots, Vector2.new(vs.X * 0.75, vs.Y * 0.6))
    local inset = game:GetService("GuiService"):GetGuiInset()
    local p, sz = mainFrame.AbsolutePosition + inset, mainFrame.AbsoluteSize
    for _, pt in ipairs(spots) do
        local onHub = mainFrame.Visible and pt.X >= p.X - 4 and pt.X <= p.X + sz.X + 4 and pt.Y >= p.Y - 4 and pt.Y <= p.Y + sz.Y + 4
        if not onHub then
            VirtualInputManager:SendMouseButtonEvent(pt.X, pt.Y, 0, true, game, 0)
            AIOHUB.wait(0.03)
            VirtualInputManager:SendMouseButtonEvent(pt.X, pt.Y, 0, false, game, 0)
            return
        end
    end
end
buyInfo.TextYAlignment = Enum.TextYAlignment.Top

local petCollect = true
local breeding = false
local hatching = false
local shardRunning = false
local nextFeedAt = 0
autoBuying = false
local buyThread = nil

local function updatePageUI()
    petToggle.Text = petCollect and "Pets: ON" or "Pets: OFF"
    petToggle.BackgroundColor3 = petCollect and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    shardToggle.Text = shardRunning and "Shards: ON" or "Shards: OFF"
    shardToggle.BackgroundColor3 = shardRunning and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    hatchToggle.Text = hatching and "Hatchery: ON" or "Hatchery: OFF"
    hatchToggle.BackgroundColor3 = hatching and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    breedToggle.Text = breeding and "Breeder: ON" or "Breeder: OFF"
    breedToggle.BackgroundColor3 = breeding and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    buyToggle.Text = autoBuying and "Auto buy: ON" or "Auto buy: OFF"
    buyToggle.BackgroundColor3 = autoBuying and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
end

do -- FARM SUB-TABS + EVENTS PAGE (own scope keeps the local count down)
    -- Events page: seasonal pickups (Santa presents for now)
    local ev = Instance.new("ScrollingFrame")
    ev.Size = UDim2.new(1, 0, 1, 0)
    ev.CanvasSize = UDim2.new(0, 0, 0, 0)
    ev.AutomaticCanvasSize = Enum.AutomaticSize.Y
    ev.ScrollBarThickness = 4
    ev.ScrollBarImageColor3 = Color3.fromRGB(214, 172, 96)
    ev.BackgroundColor3 = Color3.fromRGB(20, 22, 24)
    ev.BorderSizePixel = 0
    ev.Active = true
    ev.ZIndex = 10
    ev.Visible = false
    ev.Parent = farmFrame
    local function onEv(o) o.Parent = ev return o end

    onEv(header("Santa Presents", 30))
    local giftToggle = onEv(pButton("", -110, 52, 107))
    local giftNowBtn = onEv(pButton("Pick up now", 3, 52, 107))
    local giftInfo = onEv(pLabel("Picks up every \"Present from Santa\" as soon as one shows up, then goes back to where you were. Works with the farm on or off (waits while another feature has your character).", -110, 86, 220, 66, 10))
    giftInfo.TextYAlignment = Enum.TextYAlignment.Top
    local giftSeen = onEv(pLabel("", -110, 156, 220, 18, 10))
    giftSeen.TextColor3 = Color3.fromRGB(232, 198, 122)

    local function updateEvents()
        local on = X.giftsOn and X.giftsOn()
        giftToggle.Text = on and "Gifts: ON" or "Gifts: OFF"
        giftToggle.BackgroundColor3 = on and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    end
    X.onGiftsChanged = updateEvents
    updateEvents()
    AIOHUB.on(giftToggle.MouseButton1Click, function()
        if X.setGifts then X.setGifts(not X.giftsOn()) end
    end)
    local picking = false
    AIOHUB.on(giftNowBtn.MouseButton1Click, function()
        if picking or not X.collectGiftsNow then return end
        picking = true
        giftNowBtn.Text = "Picking up..."
        AIOHUB.spawn(function()
            local n = X.collectGiftsNow()
            giftNowBtn.Text = n > 0 and ("Got " .. n .. "!") or "None showing"
            AIOHUB.wait(1.5)
            giftNowBtn.Text = "Pick up now"
            picking = false
        end)
    end)
    -- "presents showing" counter while the page is open
    AIOHUB.spawn(function()
        while true do
            AIOHUB.wait(1)
            if ev.Visible and X.giftsSeen then
                local ok, n = pcall(X.giftsSeen)
                giftSeen.Text = ok and ("Presents showing now: " .. n) or ""
            end
        end
    end)

    -- OPEN GIFTS: uses Christmas Gift / Golden Gift items from your hotbar
    onEv(header("Open Gifts", 184))
    local openToggle = onEv(pButton("", -110, 206, 107))
    local openNowBtn = onEv(pButton("Open now", 3, 206, 107))
    onEv(pLabel("Items", -110, 238, 40, 26))
    local openListBox = onEv(pBox("Christmas Gift, Golden Gift", -68, 238, 178, 26))
    openListBox.TextXAlignment = Enum.TextXAlignment.Left
    local openInfo = onEv(pLabel("Holds each gift and uses it until you have none left. Checks every few seconds when ON (waits while the farm or shop has your character).", -110, 268, 220, 52, 10))
    openInfo.TextYAlignment = Enum.TextYAlignment.Top

    local OG = {auto = false, busy = false, failedAt = {}}
    local function giftKeys()
        local list = {}
        for w in string.gmatch(openListBox.Text, "[^,]+") do
            local k = w:match("^%s*(.-)%s*$"):lower()
            if k ~= "" then table.insert(list, k) end
        end
        return list
    end
    local function stack(tool)
        for _, a in ipairs({"Amount", "Count", "Stack", "Quantity", "Qty"}) do
            local v = tonumber(tool:GetAttribute(a))
            if v then return v end
        end
        return tonumber(tool.Name:match("[xX](%d+)%s*$")) or 1
    end
    -- every gift tool you hold or carry for one keyword, and the total count
    local function giftTools(key)
        local found, total = {}, 0
        for _, c in ipairs({player.Character, player:FindFirstChildOfClass("Backpack")}) do
            if c then
                for _, t in ipairs(c:GetChildren()) do
                    if t:IsA("Tool") and t.Name:lower():find(key, 1, true) then
                        table.insert(found, t)
                        total = total + stack(t)
                    end
                end
            end
        end
        return found, total
    end
    local function anyGifts()
        for _, k in ipairs(giftKeys()) do
            if (not OG.failedAt[k] or os.clock() - OG.failedAt[k] > 60) and select(2, giftTools(k)) > 0 then
                return true
            end
        end
        return false
    end
    local function useOnce(tool)
        pcall(function() tool:Activate() end)
        AIOHUB.wait(0.15)
        -- some games read the mouse instead of Tool.Activated: a click does both
        local cam = workspace.CurrentCamera
        if cam then
            local c = cam.ViewportSize / 2
            VirtualInputManager:SendMouseButtonEvent(c.X, c.Y + 60, 0, true, game, 0)
            AIOHUB.wait(0.05)
            VirtualInputManager:SendMouseButtonEvent(c.X, c.Y + 60, 0, false, game, 0)
        end
    end

    -- Opens every gift; returns how many opened
    local function openGifts()
        local opened = 0
        for _, key in ipairs(giftKeys()) do
            local tries = 0
            while opened < 100 do
                local tools, before = giftTools(key)
                if before == 0 then break end
                local _, hum, char = X.getMyRoot()
                if not hum or hum.Health <= 0 then return opened end
                local tool = tools[1]
                if tool.Parent ~= char then
                    hum:EquipTool(tool)
                    AIOHUB.wait(0.35)
                end
                openInfo.Text = string.format("Opening %s (%d left)...", tool.Name, before)
                useOnce(tool)
                AIOHUB.wait(1.2) -- reward popup / server reply
                local _, after = giftTools(key)
                if after < before then
                    opened = opened + (before - after)
                    tries = 0
                    log("Gifts", string.format("Opened %s (%d left)", key, after), "ok")
                else
                    tries = tries + 1
                    if tries >= 3 then
                        OG.failedAt[key] = os.clock()
                        log("Gifts", string.format("Using '%s' didn't open it (tool: %s). Pausing it for 60s.", key, tool:GetFullName()), "warn")
                        break
                    end
                end
            end
        end
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        openInfo.Text = opened > 0 and ("Opened " .. opened .. " gift(s). Rewards are in your bag.") or "No gifts opened."
        return opened
    end

    local function runOpen(waitFor)
        if OG.busy then return 0 end
        if not Scheduler.acquire("OpenGifts", waitFor) then return 0 end
        OG.busy = true
        local ok, n = pcall(openGifts)
        OG.busy = false
        Scheduler.release("OpenGifts")
        if not ok then log("Gifts", "Opening failed: " .. tostring(n), "err") return 0 end
        return n
    end

    local function updateOpen()
        openToggle.Text = OG.auto and "Auto open: ON" or "Auto open: OFF"
        openToggle.BackgroundColor3 = OG.auto and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    end
    updateOpen()
    AIOHUB.on(openToggle.MouseButton1Click, function()
        OG.auto = not OG.auto
        OG.failedAt = {}
        updateOpen()
    end)
    AIOHUB.on(openNowBtn.MouseButton1Click, function()
        if OG.busy then return end
        OG.failedAt = {}
        openNowBtn.Text = "Opening..."
        AIOHUB.spawn(function()
            if Scheduler.busyFor("OpenGifts") then
                openInfo.Text = "Waiting for " .. tostring(Scheduler.owner) .. " to finish..."
            end
            local n = runOpen(30)
            openNowBtn.Text = n > 0 and ("Opened " .. n .. "!") or "None opened"
            AIOHUB.wait(1.5)
            openNowBtn.Text = "Open now"
        end)
    end)
    AIOHUB.spawn(function()
        while true do
            AIOHUB.wait(3)
            if OG.auto and not OG.busy and not Scheduler.busyFor("OpenGifts") and anyGifts() then
                runOpen(0)
            end
        end
    end)


    -- ==========================================
    -- FISH & COOK PAGE: plays the fishing and cooking minigames by reading the screen
    -- (Solara-friendly: no hooks, only the game's own GUI + phantom mouse / keys)
    -- ==========================================
    local FC = {fishing = false, cooking = false, RS = game:GetService("RunService")}
    FC.page = Instance.new("ScrollingFrame")
    FC.page.Size = UDim2.new(1, 0, 1, 0)
    FC.page.CanvasSize = UDim2.new(0, 0, 0, 0)
    FC.page.AutomaticCanvasSize = Enum.AutomaticSize.Y
    FC.page.ScrollBarThickness = 4
    FC.page.ScrollBarImageColor3 = Color3.fromRGB(214, 172, 96)
    FC.page.BackgroundColor3 = Color3.fromRGB(20, 22, 24)
    FC.page.BorderSizePixel = 0
    FC.page.Active = true
    FC.page.ZIndex = 10
    FC.page.Visible = false
    FC.page.Parent = tabs.NPC[2]
    farmExtras.FC = FC
    function FC.on(o) o.Parent = FC.page return o end

    FC.on(header("Auto Fishing", 30))
    FC.fishBtn = FC.on(pButton("", -110, 52, 107))
    FC.on(pLabel("Rod", 6, 52, 28, 28))
    FC.rodBox = FC.on(pBox("Rod", 35, 53, 75, 26))
    FC.on(pLabel("Cast hold (s)", -110, 84, 80, 26))
    FC.castBox = FC.on(pBox("0.8", -28, 84, 40, 26))
    FC.fishInfo = FC.on(pLabel("Stand at the water. Casts, hooks on \"Click to hook it!\", then holds / lets go of the mouse to keep the white bar on the fish.", -110, 114, 220, 52, 10))
    FC.fishInfo.TextYAlignment = Enum.TextYAlignment.Top

    FC.on(header("Auto Cooking", 176))
    FC.cookBtn = FC.on(pButton("", -110, 198, 107))
    FC.on(pLabel("Dishes", 6, 198, 40, 28))
    FC.dishBox = FC.on(pBox("10", 50, 199, 60, 26))
    FC.on(pLabel("Recipe", -110, 230, 45, 26))
    FC.recipeBox = FC.on(pBox("Golden Nocturnal Soup", -62, 230, 146, 26))
    FC.recipeBox.TextXAlignment = Enum.TextXAlignment.Left
    FC.dropBtn = FC.on(pButton("v", 86, 230, 24, 26))

    -- RECIPE DROPDOWN: every recipe you've learned, read from the game's cookbook
    FC.drop = Instance.new("ScrollingFrame")
    FC.drop.Size = UDim2.new(0, 220, 0, 0)
    FC.drop.Position = UDim2.new(0.5, -110, 0, 258)
    FC.drop.BackgroundColor3 = Color3.fromRGB(18, 19, 20)
    FC.drop.BorderSizePixel = 0
    FC.drop.ScrollBarThickness = 4
    FC.drop.AutomaticCanvasSize = Enum.AutomaticSize.Y
    FC.drop.CanvasSize = UDim2.new(0, 0, 0, 0)
    FC.drop.ZIndex = 30
    FC.drop.Visible = false
    FC.drop.Parent = FC.page
    Instance.new("UICorner", FC.drop).CornerRadius = UDim.new(0, 6)
    do
        local lay = Instance.new("UIListLayout")
        lay.Padding = UDim.new(0, 2)
        lay.SortOrder = Enum.SortOrder.LayoutOrder
        lay.Parent = FC.drop
    end
    FC.golden = false
    FC.recipeCache = {}

    -- names from CookGui.Page.Left.List (unlearned ones show "???" and are skipped)
    function FC.readRecipes()
        local mg = FC.mainGui()
        local list = mg and FC.find(mg, "CookGui.Page.Left.List")
        local found = {}
        for _, e in ipairs(list and list:GetChildren() or {}) do
            local nm = FC.find(e, "Entry.ItemName")
            local no = tonumber(e.Name:match("(%d+)$")) or 999
            if nm and nm.Text ~= "" and not nm.Text:find("%?%?") then
                table.insert(found, {name = nm.Text, no = no})
            end
        end
        if #found > 0 then
            table.sort(found, function(a, b) return a.no < b.no end)
            FC.recipeCache = found
        end
        return FC.recipeCache
    end

    function FC.dropItem(text, order, color, onClick)
        local b = Instance.new("TextButton")
        b.Size = UDim2.new(1, -6, 0, 22)
        b.BackgroundColor3 = color or Color3.fromRGB(28, 30, 31)
        b.BorderSizePixel = 0
        b.Text = "  " .. text
        b.TextColor3 = Color3.fromRGB(210, 215, 220)
        b.Font = Enum.Font.Gotham
        b.TextSize = 11
        b.TextXAlignment = Enum.TextXAlignment.Left
        b.TextTruncate = Enum.TextTruncate.AtEnd
        b.LayoutOrder = order
        b.ZIndex = 31
        b.Parent = FC.drop
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 4)
        AIOHUB.on(b.MouseButton1Click, onClick)
        return b
    end

    function FC.buildDrop()
        for _, c in ipairs(FC.drop:GetChildren()) do
            if c:IsA("TextButton") or c:IsA("TextLabel") then c:Destroy() end
        end
        FC.dropItem(FC.golden and "Golden version: ON  (click to switch)" or "Golden version: OFF  (click to switch)", 0,
            FC.golden and Color3.fromRGB(110, 84, 20) or Color3.fromRGB(45, 45, 50), function()
                FC.golden = not FC.golden
                FC.buildDrop()
            end)
        local recipes = FC.readRecipes()
        if #recipes == 0 then
            FC.dropItem("No recipes yet: open Florencia's cookbook once", 1, Color3.fromRGB(60, 35, 35), function() end)
        end
        local current = FC.recipeBox.Text:lower()
        for i, r in ipairs(recipes) do
            local full = (FC.golden and "Golden " or "") .. r.name
            local b = FC.dropItem(r.no .. ". " .. r.name, i + 1, nil, function()
                FC.recipeBox.Text = full
                FC.drop.Visible = false
                FC.dropBtn.Text = "v"
                log("Cook", "Recipe set to " .. full, "ok")
            end)
            if full:lower() == current then b.BackgroundColor3 = Color3.fromRGB(41, 98, 77) end
        end
        FC.drop.Size = UDim2.new(0, 220, 0, math.min(24 * (#recipes + 1) + 4, 200))
    end

    AIOHUB.on(FC.dropBtn.MouseButton1Click, function()
        FC.drop.Visible = not FC.drop.Visible
        FC.dropBtn.Text = FC.drop.Visible and "^" or "v"
        if FC.drop.Visible then
            FC.golden = FC.recipeBox.Text:lower():find("^%s*golden") ~= nil
            FC.buildDrop()
        end
    end)
    FC.cookInfo = FC.on(pLabel("Goes to Florencia's Stove, picks the recipe, presses each ingredient's key, holds Space to keep the needle in the green, then Cook again. Dishes 0 = until you run out.", -110, 262, 220, 66, 10))
    FC.cookInfo.TextYAlignment = Enum.TextYAlignment.Top

    -- ---------- helpers ----------
    function FC.mainGui()
        local pg = player:FindFirstChild("PlayerGui")
        return pg and pg:FindFirstChild("MainGui")
    end
    function FC.vis(o)
        local cur = o
        while cur and cur ~= game do
            if cur:IsA("GuiObject") and not cur.Visible then return false end
            if cur:IsA("LayerCollector") then return cur.Enabled end
            cur = cur.Parent
        end
        return o ~= nil
    end
    function FC.find(root, path)
        local cur = root
        for name in string.gmatch(path, "[^%.]+") do
            cur = cur and cur:FindFirstChild(name)
        end
        return cur
    end
    -- screen point of a GUI object's centre (AbsolutePosition leaves out the top bar)
    function FC.center(o)
        local inset = GuiService:GetGuiInset()
        return o.AbsolutePosition.X + o.AbsoluteSize.X / 2 + inset.X, o.AbsolutePosition.Y + o.AbsoluteSize.Y / 2 + inset.Y
    end
    function FC.overHub(x, y)
        if not mainFrame.Visible then return false end
        local inset = GuiService:GetGuiInset()
        local ap, as = mainFrame.AbsolutePosition, mainFrame.AbsoluteSize
        return x >= ap.X + inset.X and x <= ap.X + as.X + inset.X and y >= ap.Y + inset.Y - 40 and y <= ap.Y + as.Y + inset.Y + 40
    end
    function FC.click(x, y)
        local hid = FC.overHub(x, y)
        if hid then mainFrame.Visible = false AIOHUB.wait(0.05) end
        VirtualInputManager:SendMouseMoveEvent(x, y, game)
        VirtualInputManager:SendMouseButtonEvent(x, y, 0, true, game, 0)
        AIOHUB.wait(0.05)
        VirtualInputManager:SendMouseButtonEvent(x, y, 0, false, game, 0)
        if hid then AIOHUB.wait(0.05) mainFrame.Visible = true end
    end
    function FC.clickGui(o)
        if not o then return false end
        local x, y = FC.center(o)
        FC.click(x, y)
        return true
    end
    -- a spot on the 3D view (upper middle) that isn't under the hub, for fishing clicks
    function FC.fishPoint()
        local cam = workspace.CurrentCamera
        local v = cam and cam.ViewportSize or Vector2.new(1920, 1080)
        for _, fx in ipairs({0.5, 0.3, 0.7}) do
            local x, y = v.X * fx, v.Y * 0.32
            if not FC.overHub(x, y) then return x, y end
        end
        return v.X * 0.5, v.Y * 0.32
    end
    function FC.mouse(down)
        local x, y = FC.fishPoint()
        VirtualInputManager:SendMouseButtonEvent(x, y, 0, down, game, 0)
    end
    function FC.key(code, down)
        VirtualInputManager:SendKeyEvent(down, code, false, game)
    end
    function FC.fire(pr)
        if type(fireproximityprompt) == "function" and pcall(fireproximityprompt, pr) then return end
        pcall(function() pr:InputHoldBegin() end)
        AIOHUB.wait((pr.HoldDuration or 0) + 0.05)
        pcall(function() pr:InputHoldEnd() end)
    end
    function FC.equip(keyword)
        local _, hum, char = X.getMyRoot()
        if not hum or not char then return nil end
        local key = (keyword or ""):lower():match("^%s*(.-)%s*$")
        if key == "" then return nil end
        for _, t in ipairs(char:GetChildren()) do
            if t:IsA("Tool") and t.Name:lower():find(key, 1, true) then return t end
        end
        local bp = player:FindFirstChildOfClass("Backpack")
        for _, t in ipairs(bp and bp:GetChildren() or {}) do
            if t:IsA("Tool") and t.Name:lower():find(key, 1, true) then
                hum:EquipTool(t)
                AIOHUB.wait(0.3)
                return t
            end
        end
        return nil
    end

    -- ---------- FISHING ----------
    function FC.refreshFish()
        FC.fishBtn.Text = FC.fishing and "Fishing: ON" or "Fishing: OFF"
        FC.fishBtn.BackgroundColor3 = FC.fishing and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    end
    FC.dir = 1 -- +1 = holding the mouse moves the white bar right (learned if not)

    -- Keeps the white bar on the fish until the reel closes. Returns true if the reel was played.
    function FC.reel(reel)
        local track = reel:FindFirstChild("Track")
        local zone, fish = track and track:FindFirstChild("Zone"), track and track:FindFirstChild("Fish")
        if not (zone and fish) then return false end
        local held, lastZ, lastT = false, nil, os.clock()
        local wrongWay, heldSince, flipped = 0, 0, false
        local t0 = os.clock()
        while FC.fishing and FC.vis(reel) and os.clock() - t0 < 60 do
            local now = os.clock()
            local zc = zone.AbsolutePosition.X + zone.AbsoluteSize.X / 2
            local fcx = fish.AbsolutePosition.X + fish.AbsoluteSize.X / 2
            local dt = math.max(now - lastT, 1 / 120)
            local v = lastZ and (zc - lastZ) / dt or 0
            -- learn the direction: held for a while (past the bar's momentum), away from the
            -- track ends, and it still slides the other way for half a second -> flip.
            -- Once 2 fish came in without a flip, the direction is trusted and never flips again.
            local tx, tw = track.AbsolutePosition.X, track.AbsoluteSize.X
            local nearEdge = tw > 0 and (zc - tx < tw * 0.12 or tx + tw - zc < tw * 0.12)
            if not FC.dirSure and held and now - heldSince > 0.35 and not nearEdge and v * FC.dir < -40 then
                wrongWay = wrongWay + dt
                if wrongWay > 0.5 then
                    FC.dir = -FC.dir
                    wrongWay, flipped = 0, true
                    FC.goodReels = 0
                    log("Fish", "Holding moves the bar the other way, flipped", "warn")
                end
            elseif held then
                wrongWay = 0
            end
            local predicted = zc + v * 0.12
            local want = (fcx - predicted) * FC.dir > 0
            if want ~= held then
                held = want
                if held then heldSince = now end
                FC.mouse(held)
            end
            lastZ, lastT = zc, now
            FC.RS.Heartbeat:Wait()
        end
        if held then FC.mouse(false) end
        if not flipped then
            FC.goodReels = (FC.goodReels or 0) + 1
            if FC.goodReels >= 2 then FC.dirSure = true end
        end
        return true
    end

    -- a spot over open water near the Port (World.Map.Port), found by looking down for the sea
    function FC.seaSpot()
        if FC.sea then return FC.sea end
        local map = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("Map")
        local port = map and map:FindFirstChild("Port")
        local center = port and port:GetPivot().Position or Vector3.new(1362, 39, 13)
        local CS = game:GetService("CollectionService")
        local rp = RaycastParams.new()
        rp.FilterType = Enum.RaycastFilterType.Exclude
        rp.FilterDescendantsInstances = {player.Character}
        rp.IgnoreWater = false
        local waterFolder = workspace.World:FindFirstChild("Water")
        local function isWater(hit)
            if not hit then return false end
            if hit.Instance:IsA("Terrain") then return hit.Material == Enum.Material.Water end
            local cur = hit.Instance
            while cur and cur ~= workspace do
                if CS:HasTag(cur, "Water") or cur == waterFolder or cur.Name:lower():find("water", 1, true) then return true end
                cur = cur.Parent
            end
            return false
        end
        local function waterAt(p)
            local hit = workspace:Raycast(Vector3.new(p.X, center.Y + 60, p.Z), Vector3.new(0, -120, 0), rp)
            if not isWater(hit) then return nil end
            -- use the top of the water part (the ray can land inside it)
            local inst = hit.Instance
            if inst:IsA("BasePart") then
                local top = inst.Position.Y + inst.Size.Y / 2
                if top > hit.Position.Y and top - hit.Position.Y < 40 then return Vector3.new(hit.Position.X, top, hit.Position.Z) end
            end
            return hit.Position
        end
        for _, r in ipairs({25, 35, 45, 60}) do
            for i = 0, 15 do
                local a = i / 16 * math.pi * 2
                local dir = Vector3.new(math.cos(a), 0, math.sin(a))
                local surf = waterAt(center + dir * r)
                -- open water: the next 25 studs out are water too (room for the cast)
                if surf and waterAt(center + dir * (r + 15)) and waterAt(center + dir * (r + 25)) then
                    local pos = surf + Vector3.new(0, 7, 0) -- well above the water: "can't cast while in the water"
                    FC.sea = CFrame.lookAt(pos, pos + dir)
                    log("Fish", string.format("Sea spot found %d studs off the Port", r), "ok")
                    return FC.sea
                end
            end
        end
        log("Fish", "No open water found around the Port, fishing where you stand", "warn")
        return nil
    end
    -- keep the character floating at the sea spot while fishing (lets go when another feature takes over)
    function FC.hover(cf)
        if FC.hoverConn then FC.hoverConn:Disconnect() FC.hoverConn = nil end
        if not cf then return end
        FC.hoverConn = AIOHUB.on(game:GetService("RunService").Heartbeat, function()
            if not FC.fishing then FC.hoverConn:Disconnect() FC.hoverConn = nil return end
            if Scheduler.owner and Scheduler.owner ~= "Fishing" then return end
            local r = X.getMyRoot()
            if not r then return end
            r.AssemblyLinearVelocity = Vector3.zero
            r.AssemblyAngularVelocity = Vector3.zero
            local _, hum = X.getMyRoot()
            if hum and hum:GetState() == Enum.HumanoidStateType.Swimming and (FC.seaLift or 0) < 12 then
                FC.seaLift = (FC.seaLift or 0) + 2
                cf = cf + Vector3.new(0, 2, 0)
                FC.sea = cf
            end
            if (r.Position - cf.Position).Magnitude > 0.5 then r.CFrame = cf end
        end)
    end
    function FC.fishLoop()
        local home = nil
        local sea = FC.seaSpot()
        if sea then
            if FC.Q and FC.Q.inCave() then FC.Q.leaveCave() end
            local r = X.getMyRoot()
            if r then r.CFrame = sea end
            AIOHUB.wait(0.5)
            home = sea
            FC.hover(sea)
        end
        local caught, tries = 0, 0
        while FC.fishing do
            local mg = FC.mainGui()
            local fg = mg and mg:FindFirstChild("FishingGui")
            local root, hum = X.getMyRoot()
            if not (fg and root and hum and hum.Health > 0) then
                AIOHUB.wait(1)
            elseif Scheduler.acquire("Fishing", 0.1) then
                home = (FC.hoverConn and FC.sea) or home or root.CFrame -- the hover may have lifted the spot
                -- something moved us (gifts, farm...): go back to the fishing spot
                if (root.Position - home.Position).Magnitude > 8 then
                    root.AssemblyLinearVelocity = Vector3.zero
                    root.CFrame = home
                    AIOHUB.wait(0.5)
                end
                local rod = FC.equip(FC.rodBox.Text)
                if not rod then
                    FC.fishInfo.Text = "No tool matching '" .. FC.rodBox.Text .. "' (rod)."
                    Scheduler.release("Fishing")
                    AIOHUB.wait(3)
                else
                    -- cast: hold to charge, let go
                    tries = tries + 1
                    FC.fishInfo.Text = string.format("Casting... (caught %d)", caught)
                    FC.mouse(true)
                    AIOHUB.wait(math.clamp(tonumber(FC.castBox.Text) or 0.8, 0.05, 3))
                    FC.mouse(false)
                    -- wait for the bite
                    local hook = fg:FindFirstChild("Hook")
                    local reel = fg:FindFirstChild("Reel")
                    local t0, played = os.clock(), false
                    while FC.fishing and os.clock() - t0 < 40 do
                        hook = hook or fg:FindFirstChild("Hook")
                        reel = reel or fg:FindFirstChild("Reel")
                        if hook and FC.vis(hook) then
                            FC.fishInfo.Text = "Bite! Hooking..."
                            FC.mouse(true) AIOHUB.wait(0.05) FC.mouse(false)
                            AIOHUB.wait(0.15)
                        end
                        if reel and FC.vis(reel) then
                            FC.fishInfo.Text = string.format("Reeling... (caught %d)", caught)
                            played = FC.reel(reel)
                            break
                        end
                        AIOHUB.wait(0.05)
                    end
                    if played then
                        caught = caught + 1
                        log("Fish", "Reel finished (" .. caught .. " this session)", "ok")
                    elseif FC.fishing then
                        log("Fish", "No bite in 40s, casting again", "warn")
                    end
                    Scheduler.release("Fishing")
                    AIOHUB.wait(1.2) -- catch popup, and lets other features take a turn
                end
            else
                FC.fishInfo.Text = "Waiting for " .. tostring(Scheduler.owner) .. "..."
                AIOHUB.wait(0.5)
            end
        end
        FC.mouse(false)
        Scheduler.release("Fishing")
        FC.fishInfo.Text = string.format("Stopped. Caught %d fish.", caught)
    end

    AIOHUB.on(FC.fishBtn.MouseButton1Click, function() FC.toggleFish() end)
    function FC.toggleFish()
        FC.fishing = not FC.fishing
        FC.refreshFish()
        if FC.fishing then
            log("Fish", "Auto fishing on", "ok")
            AIOHUB.spawn(function()
                local ok, err = pcall(FC.fishLoop)
                if not ok then log("Fish", "Stopped: " .. tostring(err), "err") end
                FC.mouse(false)
                Scheduler.release("Fishing")
                FC.fishing = false
                FC.refreshFish()
            end)
        end
    end
    FC.refreshFish()

    -- ---------- COOKING ----------
    function FC.refreshCook()
        FC.cookBtn.Text = FC.cooking and "Cooking: ON" or "Cooking: OFF"
        FC.cookBtn.BackgroundColor3 = FC.cooking and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    end
    function FC.stovePrompt()
        for _, d in ipairs(workspace:GetDescendants()) do
            if d:IsA("ProximityPrompt") and d.ObjectText:lower():find("stove", 1, true) and d.ActionText:lower():find("cook", 1, true) then
                return d
            end
        end
        return nil
    end
    -- open the cookbook: go to the stove and use its "Cook" prompt
    function FC.openStove()
        local pr = FC.stove and FC.stove.Parent and FC.stove or FC.stovePrompt()
        FC.stove = pr
        if not pr then FC.cookInfo.Text = "Florencia's Stove not found (go near it once)." return false end
        local pos = X.promptPos and X.promptPos(pr)
        local root = X.getMyRoot()
        if pos and root and (root.Position - pos).Magnitude > math.max((pr.MaxActivationDistance or 10) - 2, 4) then
            local flat = Vector3.new(root.Position.X - pos.X, 0, root.Position.Z - pos.Z)
            local side = flat.Magnitude > 0.1 and flat.Unit * 3 or Vector3.new(3, 0, 0)
            root.AssemblyLinearVelocity = Vector3.zero
            root.CFrame = CFrame.new(pos + side + Vector3.new(0, 3, 0))
            AIOHUB.wait(0.5)
        end
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        FC.fire(pr)
        return true
    end
    -- pick the recipe in the open cookbook and press "Cook it!"
    function FC.pickRecipe(page)
        local want = FC.recipeBox.Text:lower():match("^%s*(.-)%s*$")
        local right = page:FindFirstChild("Right")
        local shown = right and right:FindFirstChild("ItemName")
        local base = want:gsub("^golden%s+", "")
        FC.noGold = FC.noGold or {}
        -- a plain recipe name also takes its Golden version (golden ingredients come first),
        -- unless we ran out of the golden ingredient for it ("Need 1 more Golden ...")
        local function shownIs()
            local t = shown and shown.Text:lower() or ""
            if want:find("^golden") then return t == want end
            return t == base or (t == "golden " .. base and not FC.noGold[base])
        end
        local function goldStar()
            for _, n in ipairs(right and right:GetChildren() or {}) do
                local gold = FC.find(n, "Row.GoldSlot.Gold")
                if gold and FC.vis(gold) then return gold end
            end
            return nil
        end
        if want ~= "" and not shownIs() then
            local list = FC.find(page, "Left.List")
            local entry = nil
            for _, e in ipairs(list and list:GetChildren() or {}) do
                local nm = FC.find(e, "Entry.ItemName")
                if nm and nm.Text:lower() == base then entry = e break end
            end
            if not entry then
                FC.cookInfo.Text = "Recipe '" .. FC.recipeBox.Text .. "' isn't in the cookbook (check the spelling, or learn it first)."
                FC.cookFail = "not in your cookbook / locked"
                return false
            end
            -- scroll it into view, then click it
            local rel = entry.AbsolutePosition.Y - list.AbsolutePosition.Y
            list.CanvasPosition = Vector2.new(0, math.max(0, list.CanvasPosition.Y + rel - list.AbsoluteSize.Y / 2))
            AIOHUB.wait(0.15)
            FC.clickGui(entry:FindFirstChild("Entry"))
            AIOHUB.wait(0.35)
            -- golden version: switch the gold star on the ingredient that has one
            if not shownIs() and want:find("^golden") and right then
                local gold = goldStar()
                if gold then FC.clickGui(gold) AIOHUB.wait(0.35) end
            end
            -- shows Golden but we're out of the golden ingredient: star off again (plain version)
            if not shownIs() and shown and shown.Text:lower() == "golden " .. base then
                local gold = goldStar()
                if gold then FC.clickGui(gold) AIOHUB.wait(0.35) end
            end
            if not shownIs() then
                FC.cookInfo.Text = "Couldn't select '" .. FC.recipeBox.Text .. "' (cookbook shows '" .. (shown and shown.Text or "?") .. "')."
                FC.cookFail = "couldn't select it (locked?)"
                return false
            end
        end
        if want ~= "" and not want:find("^golden") and not FC.noGold[base] and shown and shown.Text:lower() == base then
            local gold = goldStar()
            if gold then
                FC.clickGui(gold)
                AIOHUB.wait(0.35)
                if shown.Text:lower() ~= "golden " .. base then FC.clickGui(gold) AIOHUB.wait(0.35) end -- didn't turn golden: undo
            end
        end
        local cook = right and FC.find(right, "CookSlot.Cook")
        if not (cook and FC.vis(cook)) then FC.cookInfo.Text = "\"Cook it!\" button not found." FC.cookFail = "no Cook button (locked recipe?)" return false end
        FC.clickGui(cook)
        return true
    end
    -- the keys floating over the ingredients on the counter
    function FC.ingredientKeys()
        local keys = {}
        local vis = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("Visuals")
        for _, d in ipairs(vis and vis:GetDescendants() or {}) do
            if d:IsA("TextLabel") and d.Parent and d.Parent.Name == "CookingItemKey" and d.Text ~= "" then
                local g = d:FindFirstAncestorWhichIsA("LayerCollector")
                if not g or g.Enabled then table.insert(keys, d.Text:upper()) end
            end
        end
        return keys
    end
    function FC.checklistDone(work)
        local cl = work:FindFirstChild("Checklist")
        if not cl then return false end
        local any = false
        for _, row in ipairs(cl:GetChildren()) do
            local c = FC.find(row, "Row.Count")
            if c and FC.vis(c) then
                local a, b = c.Text:match("(%d+)%s*/%s*(%d+)")
                if a then
                    any = true
                    if tonumber(a) < tonumber(b) then return false end
                end
            end
        end
        return any
    end

    function FC.cookLoop()
        local made, idle, target = 0, 0, math.max(math.floor(tonumber(FC.dishBox.Text) or 10), 0)
        local spaceHeld, lastNy, lastT = false, nil, os.clock()
        local lastOpen, lastKey = 0, 0
        local function space(down)
            if spaceHeld ~= down then spaceHeld = down FC.key(Enum.KeyCode.Space, down) end
        end
        while FC.cooking do
            local mg = FC.mainGui()
            local work = mg and mg:FindFirstChild("WorkGui")
            local book = mg and FC.find(mg, "CookGui.Page")
            local step = work and work:FindFirstChild("Step")
            local stepText = (step and FC.vis(step)) and step.Text:lower() or ""
            local result = work and work:FindFirstChild("Result")
            local stirring = stepText:find("needle", 1, true) or stepText:find("stir", 1, true)
            if not stirring then space(false) lastNy = nil end

            if result and FC.vis(result) then
                -- finished dish
                idle = 0
                made = made + 1
                local grade = FC.find(result, "Grade")
                log("Cook", string.format("Dish %d done: %s", made, grade and grade.Text or "?"), "ok")
                local again = target == 0 or made < target
                FC.cookInfo.Text = string.format("Made %d%s. %s", made, target > 0 and ("/" .. target) or "", again and "Cooking again..." or "Done!")
                FC.clickGui(result:FindFirstChild(again and "Again" or "Done"))
                AIOHUB.wait(1)
                if not again then break end
                -- "Cook again" didn't start anything: out of ingredients
                local t0 = os.clock()
                while FC.cooking and os.clock() - t0 < 4 and FC.vis(result) do AIOHUB.wait(0.2) end
                if FC.vis(result) then
                    FC.cookInfo.Text = string.format("Made %d. Couldn't cook again (out of ingredients?).", made)
                    FC.clickGui(result:FindFirstChild("Done"))
                    break
                end
            elseif stirring then
                -- hold Space while the needle sits below the middle of the green, let go above it
                idle = 0
                local needle = work and FC.find(work, "Pace.Needle")
                local good = work and FC.find(work, "Pace.Track.Good")
                if needle and good then
                    local now = os.clock()
                    local ny = needle.AbsolutePosition.Y + needle.AbsoluteSize.Y / 2
                    local gy = good.AbsolutePosition.Y + good.AbsoluteSize.Y / 2
                    local dt = math.max(now - lastT, 1 / 120)
                    local v = lastNy and (ny - lastNy) / dt or 0
                    space(ny + v * 0.15 > gy) -- lower on screen = slower
                    lastNy, lastT = ny, now
                    local lbl = FC.find(work, "Progress.Bar.Label")
                    FC.cookInfo.Text = lbl and lbl.Text or "Stirring..."
                end
                FC.RS.Heartbeat:Wait()
            elseif stepText:find("ingredient", 1, true) or stepText:find("drag", 1, true) then
                idle = 0
                if not FC.checklistDone(work) and os.clock() - lastKey > 0.3 then
                    local keys = FC.ingredientKeys()
                    if #keys > 0 then
                        local ok, code = pcall(function() return Enum.KeyCode[keys[1]] end)
                        if ok and code then
                            FC.cookInfo.Text = "Adding ingredients (key " .. keys[1] .. ")..."
                            FC.key(code, true) AIOHUB.wait(0.05) FC.key(code, false)
                        end
                    end
                    lastKey = os.clock()
                end
                AIOHUB.wait(0.05)
            elseif stepText ~= "" then
                -- between stages ("Smells great...", animations): just wait
                AIOHUB.wait(0.1)
            elseif book and FC.vis(book) then
                idle = 0
                FC.cookInfo.Text = "Picking the recipe..."
                if not FC.pickRecipe(book) then break end
                local t0 = os.clock()
                while FC.cooking and os.clock() - t0 < 4 and FC.vis(book) do AIOHUB.wait(0.2) end
                if FC.vis(book) then
                    FC.cookInfo.Text = "Pressed Cook it! but nothing started (missing ingredients?)."
                    FC.clickGui(FC.find(book, "Close"))
                    break
                end
            else
                -- nothing open: go to the stove (once every few seconds)
                idle = idle + 1
                if os.clock() - lastOpen > 4 then
                    lastOpen = os.clock()
                    FC.cookInfo.Text = "Opening Florencia's Stove..."
                    if not FC.openStove() then break end
                end
                AIOHUB.wait(0.25)
            end
        end
        space(false)
        return made
    end

    AIOHUB.on(FC.cookBtn.MouseButton1Click, function() FC.toggleCook() end)
    -- the "Perfect! / Cook again / Done" page: press Done so it doesn't stay up
    function FC.closeResult()
        for _ = 1, 4 do
            local mg = FC.mainGui()
            local result = mg and FC.find(mg, "WorkGui.Result")
            if not (result and FC.vis(result)) then return end
            local done = result:FindFirstChild("Done")
            local hubWas = mainFrame.Visible
            mainFrame.Visible = false -- keep the hub from catching the click
            AIOHUB.wait(0.05)
            FC.clickGui(done)
            AIOHUB.wait(0.1)
            mainFrame.Visible = hubWas
            AIOHUB.wait(0.8)
        end
    end
    function FC.toggleCook()
        FC.cooking = not FC.cooking
        FC.refreshCook()
        if FC.cooking then
            AIOHUB.spawn(function()
                FC.cookInfo.Text = "Waiting for free time..."
                if Scheduler.acquire("Cooking", 120, function(owner) FC.cookInfo.Text = "Waiting for " .. tostring(owner) .. "..." end) then
                    log("Cook", "Auto cooking on: " .. FC.recipeBox.Text, "ok")
                    local ok, res = pcall(FC.cookLoop)
                    if not ok then
                        FC.cookInfo.Text = "Error: " .. tostring(res)
                        log("Cook", "Stopped: " .. tostring(res), "err")
                    end
                    FC.key(Enum.KeyCode.Space, false)
                    FC.closeResult()
                    Scheduler.release("Cooking")
                end
                FC.cooking = false
                FC.refreshCook()
            end)
        end
    end
    FC.refreshCook()

    -- NPC page: Quests sub-tab (filled in once the quest screens are captured) + Fish & Cook
    FC.quests = Instance.new("ScrollingFrame")
    FC.quests.Size = UDim2.new(1, 0, 1, 0)
    FC.quests.CanvasSize = UDim2.new(0, 0, 0, 0)
    FC.quests.AutomaticCanvasSize = Enum.AutomaticSize.Y
    FC.quests.ScrollBarThickness = 4
    FC.quests.BackgroundColor3 = Color3.fromRGB(20, 22, 24)
    FC.quests.BorderSizePixel = 0
    FC.quests.ZIndex = 10
    FC.quests.Visible = false
    FC.quests.Parent = tabs.NPC[2]
    -- ---------- QUESTS ----------
    -- Reads the game's Quests panel (MainGui.QuestGui), talks to NPCs through their "Talk" prompt,
    -- clicks through the dialogue (PlayerGui.Dialogue) and picks the quest choice.
    local Q = {on = false, busy = false, tried = {}, cant = {}}
    FC.Q = Q
    FC.Q = Q
    function Q.on_(o) o.Parent = FC.quests return o end
    Q.on_(header("NPC Quests", 30))
    Q.btn = Q.on_(pButton("", -110, 52, 107))
    Q.nowBtn = Q.on_(pButton("Check now", 3, 52, 107))
    Q.on_(pLabel("NPCs", -110, 84, 40, 26))
    Q.npcBox = Q.on_(pBox("Scarlet, Alicia, Juan, Mark, Nicole, Florencia", -68, 84, 178, 26))
    Q.npcBox.TextXAlignment = Enum.TextXAlignment.Left
    Q.friendOn = true
    Q.friendBtn = Q.on_(pButton("", -110, 114, 72))
    -- Quest Board: 0 off, 1 Easy, 2 Easy+Normal, 3 all
    Q.boardLvl, Q.boardTitles = 99, {} -- 99 = take any request (Easy/Normal/Hard...), 0 = off
    Q.boardBtn = Q.on_(pButton("", -36, 114, 72))
    -- Do tasks: fight / fish / cook / farm for the active quests
    Q.workOn = true
    Q.workBtn = Q.on_(pButton("", 38, 114, 72))
    Q.on_(pLabel("Extra", -110, 146, 40, 26))
    Q.pickBox = Q.on_(pBox("", -68, 146, 104, 26))
    Q.traceBtn = Q.on_(pButton("", 40, 146, 70))
    Q.pickBox.PlaceholderText = "more answer words (optional)"
    Q.pickBox.TextXAlignment = Enum.TextXAlignment.Left
    Q.info = Q.on_(pLabel("Side quests: \"Any jobs for me?\". Friendship: \"How are you?\" > \"Can I help you with anything?\". Finished ones: \"Here's what you asked for!\".", -110, 176, 220, 44, 10))
    Q.info.TextYAlignment = Enum.TextYAlignment.Top
    Q.on_(header("Active quests", 226))
    Q.list = Q.on_(pLabel("(open the game's Quests window once if this stays empty)", -110, 248, 220, 200, 10))
    Q.list.TextYAlignment = Enum.TextYAlignment.Top
    Q.list.RichText = true

    function Q.words(box)
        local out = {}
        for w in string.gmatch(box.Text, "[^,]+") do
            local t = w:match("^%s*(.-)%s*$"):lower()
            if t ~= "" then table.insert(out, t) end
        end
        return out
    end

    -- every quest in the Quests panel: {giver, title, done, total, tasks = {{what, count}}}
    function Q.read()
        local mg = FC.mainGui()
        local list = mg and FC.find(mg, "QuestGui.Panel.Window.List")
        local quests = {}
        -- walk the list top to bottom so each quest knows its section (Side / Bond / Friendship...)
        local kids = {}
        for _, k in ipairs(list and list:GetChildren() or {}) do
            if k:IsA("GuiObject") and (k.Name == "Quest" or k.Name == "Section") then table.insert(kids, k) end
        end
        table.sort(kids, function(a, b) return a.AbsolutePosition.Y < b.AbsolutePosition.Y end)
        local section = ""
        for _, qf in ipairs(kids) do
            if qf.Name == "Section" then
                local t = FC.find(qf, "Bar.Title")
                section = t and t.Text:lower() or ""
            elseif qf.Name == "Quest" then
                local c = FC.find(qf, "Body.Content")
                local giver = c and FC.find(c, "Top.Tag.Giver")
                local title = c and FC.find(c, "Top.Title")
                local sum = c and FC.find(c, "Top.Sum")
                if giver and title then
                    local a, b = (sum and sum.Text or ""):match("(%d+)%s*/%s*(%d+)")
                    local q = {giver = giver.Text, title = title.Text, done = tonumber(a) or 0, total = tonumber(b) or 0, tasks = {},
                        kind = (Q.boardTitles[title.Text] or section:find("board") or section:find("request")) and "board"
                            or ((section:find("friend") or section:find("bond")) and "friend" or "side")}
                    local tasks = c:FindFirstChild("Tasks")
                    for _, t in ipairs(tasks and tasks:GetChildren() or {}) do
                        local what, cnt = FC.find(t, "Bar.What"), FC.find(t, "Bar.Count")
                        if what and what.Text ~= "" then
                            local ct = cnt and cnt.Text or ""
                            local ca, cb = ct:gsub(",", ""):match("(%d+)%s*/%s*(%d+)")
                            -- "4/5", "Complete!", or "Return to Nicole!" once a Bring task has everything
                            local lc = ct:lower()
                            local fin = lc:find("complete", 1, true) ~= nil or lc:find("return", 1, true) ~= nil
                                or (ca and tonumber(ca) >= tonumber(cb))
                            table.insert(q.tasks, {what = what.Text, count = ct, done = fin and true or false,
                                left = (ca and not fin) and (tonumber(cb) - tonumber(ca)) or 0})
                        end
                    end
                    -- the header says "Done!" (instead of a/b) when it's ready to hand in
                    local allDone = #q.tasks > 0
                    for _, t in ipairs(q.tasks) do if not t.done then allDone = false end end
                    q.complete = (sum and sum.Text:lower():find("done", 1, true) ~= nil)
                        or (q.total > 0 and q.done >= q.total) or allDone
                    table.insert(quests, q)
                end
            end
        end
        return quests
    end

    function Q.show(quests)
        if #quests == 0 then return end
        local lines = {}
        for _, q in ipairs(quests) do
            table.insert(lines, string.format("<b>%s</b> [%s] - %s  %s", q.giver, q.kind, q.title,
                q.complete and '<font color="#7CFF8A">DONE</font>' or (q.done .. "/" .. q.total)))
            for _, t in ipairs(q.tasks) do
                table.insert(lines, "   " .. t.what .. "  " .. t.count)
            end
        end
        Q.list.Text = table.concat(lines, "\n")
    end

    -- the NPC's "Talk" prompt
    function Q.talkPrompt(name)
        local key = name:lower()
        local npcs = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("NPCs")
        for _, d in ipairs((npcs or workspace):GetDescendants()) do
            if d:IsA("ProximityPrompt") and d.ActionText:lower():find("talk", 1, true) and d.ObjectText:lower() == key then
                return d
            end
        end
        return nil
    end

    -- the mark over an NPC's head (QuestMark child that is visible): "offer" (! new quest), "active"
    -- (grey ?, already on it), "done" (their quest line is finished), "none", or nil if not loaded
    function Q.mark(name)
        local pr = Q.talkPrompt(name)
        local npcs = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("NPCs")
        local model = pr
        while model and model.Parent ~= npcs do model = model.Parent end
        local hrp = model and model:FindFirstChild("HumanoidRootPart")
        if not hrp then return nil end
        local link = hrp:FindFirstChild("OverheadLink")
        local oh = hrp:FindFirstChild("Overhead") or (link and link:IsA("ObjectValue") and link.Value)
        local qm = oh and oh:FindFirstChild("QuestMark")
        if not qm then return nil end
        for _, c in ipairs(qm:GetChildren()) do
            if c:IsA("GuiObject") and c.Visible then
                local n = c.Name:lower()
                -- "done" = their quest line is finished (nothing to hand in); "ready" = hand in
                return n
            end
        end
        return "none"
    end

    function Q.dialogue()
        local pg = player:FindFirstChild("PlayerGui")
        return pg and pg:FindFirstChild("Dialogue")
    end
    function Q.dialogueOpen()
        local d = Q.dialogue()
        local col = d and d:FindFirstChild("Column")
        return col and FC.vis(col) and col.AbsoluteSize.X > 0
    end
    -- the numbered choices ("#1 [\"Sure, what do you need?\"]"), in order
    function Q.choices()
        local d = Q.dialogue()
        local out = {}
        for _, o in ipairs(d and d:GetDescendants() or {}) do
            if (o:IsA("TextLabel") or o:IsA("TextButton")) and FC.vis(o) then
                local plain = o.Text:gsub("<[^>]->", "")
                local n = tonumber(plain:match("^%s*#(%d+)"))
                if n then out[n] = {obj = o, text = plain:lower()} end
            end
        end
        local list = {}
        for i = 1, 9 do if out[i] then out[i].n = i table.insert(list, out[i]) end end
        return list
    end
    -- Answer words, in order of preference. Never: food, gifts, picnic, small talk.
    Q.TURNIN = {"asked for", "here's what", "here is what", "here you go", "brought", "got everything", "all done", "deliver"}
    Q.ACCEPT = {"count on me", "need help", "leave it to me", "on it", "will do", "i'll do it", "you got it", "deal"}
    Q.SIDE = {"any jobs", "what do you need", "teach me", "errand", "need anything", "job for me"}
    Q.FRIEND = {"can i help", "help you with", "anything i can do"}
    Q.AVOID = {"food", "picnic", "what do you like", "job again", "fact", "who likes", "how does", "let's cook", "gift"}
    function Q.find(choices, words, used)
        for _, w in ipairs(words) do
            for _, c in ipairs(choices) do
                if c.text:find(w, 1, true) and not (used and used[c.text]) then
                    local bad = false
                    for _, a in ipairs(Q.AVOID) do if c.text:find(a, 1, true) then bad = true break end end
                    if not bad then return c end
                end
            end
        end
        return nil
    end
    -- opts: {side = want a side quest, friend = want a friendship quest}
    function Q.pick(choices, opts, used)
        local c
        if opts.words then
            for _, w in ipairs(opts.words) do
                for _, ch in ipairs(choices) do
                    if ch.text:find(w, 1, true) and not used[ch.text] then return ch, "task" end
                end
            end
        end
        c = Q.find(choices, Q.TURNIN) or Q.find(choices, Q.ACCEPT)
        if c then return c, "turnin/accept" end
        local extra = Q.words(Q.pickBox)
        if #extra > 0 then c = Q.find(choices, extra, used) if c then return c, "extra" end end
        if opts.side then c = Q.find(choices, Q.SIDE, used) if c then return c, "side" end end
        if opts.friend then
            c = Q.find(choices, Q.FRIEND, used)
            if c then return c, "friend" end
            -- friendship quests sit behind "How are you?"
            for _, ch in ipairs(choices) do
                if ch.text:find("how are you", 1, true) and not used[ch.text] then return ch, "smalltalk" end
            end
        end
        return nil
    end
    function Q.leaveChoice(choices)
        for _, w in ipairs({"bye", "later", "see you", "never mind", "nevermind"}) do
            for _, c in ipairs(choices) do
                if c.text:find(w, 1, true) then return c end
            end
        end
        return choices[#choices]
    end
    function Q.choose(c)
        -- each choice is AnswerN { Button (TextButton), Text (label) }: click the button when there is one
        local btn = c.obj.Parent and c.obj.Parent:FindFirstChild("Button")
        FC.clickGui(btn and btn:IsA("GuiButton") and btn.AbsoluteSize.X > 0 and btn or c.obj)
        AIOHUB.wait(0.5)
        -- still showing the same choices? press its number key instead
        local again = Q.choices()
        if #again > 0 and again[1].text == c.text then
            local codes = {"One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"}
            local ok, code = pcall(function() return Enum.KeyCode[codes[c.n]] end)
            if ok and code then FC.key(code, true) AIOHUB.wait(0.05) FC.key(code, false) end
            AIOHUB.wait(0.4)
        end
    end

    -- Talk to one NPC and get through the whole conversation. Returns what was picked (or nil).
    function Q.talk(name, opts)
        opts = opts or {}
        if not opts.noPrompt then -- (noPrompt: a dialogue the game opens by itself, e.g. at the picnic)
            local pr = Q.talkPrompt(name)
            if Q.inCave() then Q.leaveCave() AIOHUB.wait(1) pr = Q.talkPrompt(name) or pr end
            if not pr then log("Quest", "Couldn't find " .. name .. "'s Talk prompt", "warn") return nil end
            Q.goTo(pr)
            local _, hum = X.getMyRoot()
            if hum and not opts.keepTool then hum:UnequipTools() end
            if opts.equip and hum then hum:EquipTool(opts.equip) AIOHUB.wait(0.3) end
            FC.fire(pr)
        end
        local t0, picked, gone, seen = os.clock(), nil, 0, false
        local used, got = {}, {}
        while Q.on or Q.manual do
            if os.clock() - t0 > (opts.noPrompt and 60 or 30) then log("Quest", "Talking to " .. name .. " took too long, leaving", "warn") break end
            if not Q.dialogueOpen() then
                gone = gone + 1
                if gone > 8 and (seen or not opts.noPrompt or os.clock() - t0 > 20) then break end -- closed for ~1.2s: conversation over
                if opts.noPrompt and not seen then AIOHUB.wait(0.5) end
                AIOHUB.wait(0.15)
            else
                gone = 0
                seen = true
                local ch = Q.choices()
                if #ch > 0 then
                    local c, why = Q.pick(ch, opts, used)
                    if c then
                        used[c.text] = true
                        got[why] = true
                        picked = c.text
                        log("Quest", name .. ": " .. c.text .. "  (" .. why .. ")", "ok")
                        -- one quest of each kind per talk
                        if why == "side" then opts.side = false end
                        if why == "friend" then opts.friend = false end
                    else
                        c = Q.leaveChoice(ch)
                    end
                    Q.choose(c)
                else
                    -- "Click to continue"
                    local line = FC.find(Q.dialogue(), "Column.Line")
                    -- "(Reach ♥ 6 with Alicia.)": their next friendship quest needs more hearts
                    local lt = line and FC.TR.textOf(line) or ""
                    if lt:find("Reach") and lt:find("with") and lt:match("(%d+)") then got.gated = tonumber(lt:match("(%d+)")) end
                    if line then FC.clickGui(line) end
                    AIOHUB.wait(0.35)
                end
            end
        end
        return picked, got
    end

    -- ---------- PICNIC: "Want to have a picnic?" -> any place -> basket "Pick for me" -> "Let's Go!"
    -- -> Map pin "Picnic" -> the picnic chat -> PicnicPhotoGui "Lovely!" ----------
    function Q.guiFind(path)
        local pg = player:FindFirstChildOfClass("PlayerGui")
        local first, rest = path:match("^([^%.]+)%.?(.*)$")
        local g = pg and pg:FindFirstChild(first, true)
        if g and rest ~= "" then g = FC.find(g, rest) end
        if g and FC.vis(g) and g.AbsoluteSize.X > 0 then return g end
        return nil
    end
    function Q.waitGui(path, secs)
        local t0 = os.clock()
        while os.clock() - t0 < secs do
            local g = Q.guiFind(path)
            if g then return g end
            AIOHUB.wait(0.25)
        end
        return nil
    end
    function Q.picnic(name)
        Q.info.Text = "Picnic with " .. name .. "..."
        Q.talk(name, {words = {"want to have a picnic", "windmill hill", "sunny beach", "the pier", "flower meadow"}})
        -- the basket: let the game pick the food, then go
        if not Q.waitGui("PicnicBasketGui.Page", 6) then log("Quest", name .. ": no picnic right now", "info") return false end
        AIOHUB.wait(0.5)
        local pick = Q.guiFind("PicnicBasketGui.Page.Side.PickSlot.Pick")
        if pick then FC.clickGui(pick) AIOHUB.wait(0.8) end
        local go = Q.guiFind("PicnicBasketGui.Page.Side.GiveSlot.Give")
        if go then FC.clickGui(go) AIOHUB.wait(1.5) end
        if Q.guiFind("PicnicBasketGui.Page") then
            log("Quest", "Picnic: the basket window is still open (no food?)", "warn")
            local close = Q.guiFind("PicnicBasketGui.Page.Header.Close")
            if close then FC.clickGui(close) end
            return false
        end
        -- fly to the picnic spot on the map, then do the picnic chat
        AIOHUB.wait(1)
        Q.travel("Picnic")
        Q.talk(name, {noPrompt = true, words = {"what do you love", "what do you", "how", "tell me"}})
        local keep = Q.waitGui("PicnicPhotoGui.Card.KeepSlot.Keep", 10)
        if keep then FC.clickGui(keep) AIOHUB.wait(0.5) end
        log("Quest", "Picnic with " .. name .. " done", "ok")
        return true
    end

    -- ---------- QUEST BOARD (MainGui.QuestBoardGui.Page) ----------
    function Q.boardPage()
        local mg = FC.mainGui()
        local p = mg and FC.find(mg, "QuestBoardGui.Page")
        if p and FC.vis(p) and p.AbsoluteSize.X > 0 then return p end
        return nil
    end
    -- the board's prompt in the world (cached)
    function Q.boardPrompt()
        if Q.boardPr and Q.boardPr.Parent then return Q.boardPr end
        for _, d in ipairs(workspace:GetDescendants()) do
            if d:IsA("ProximityPrompt") then
                local s = (d.ObjectText .. " " .. d.ActionText .. " " .. d:GetFullName()):lower()
                if s:find("quest ?board") or (s:find("board", 1, true) and not s:find("leader", 1, true)) then
                    Q.boardPr = d
                    return d
                end
            end
        end
        return nil
    end
    -- walk/teleport next to a prompt
    function Q.goTo(pr)
        local pos = X.promptPos and X.promptPos(pr)
        local root = X.getMyRoot()
        if pos and root and (root.Position - pos).Magnitude > 8 then
            local flat = Vector3.new(root.Position.X - pos.X, 0, root.Position.Z - pos.Z)
            local side = flat.Magnitude > 0.1 and flat.Unit * 4 or Vector3.new(4, 0, 0)
            root.AssemblyLinearVelocity = Vector3.zero
            root.CFrame = CFrame.lookAt(pos + side + Vector3.new(0, 3, 0), pos)
            AIOHUB.wait(0.6)
        end
    end
    function Q.boardOpen()
        if Q.boardPage() then return Q.boardPage() end
        local pr = Q.boardPrompt()
        if not pr then log("Quest", "Couldn't find the Quest Board prompt (open the board once yourself)", "warn") return nil end
        Q.goTo(pr)
        FC.fire(pr)
        local t0 = os.clock()
        while os.clock() - t0 < 4 do
            AIOHUB.wait(0.2)
            local p = Q.boardPage()
            if p then AIOHUB.wait(0.4) return p end
        end
        log("Quest", "Quest Board didn't open", "warn")
        return nil
    end
    Q.DIFF = {easy = 1, normal = 2, hard = 3}
    -- the six notes: {poster, title, diff, crackles, hit}
    -- today's finished board requests, from Data.QuestBoard ({"Day":..,"List":[{"Id":..,"Done":..}]})
    function Q.boardDoneTitles()
        local out = {}
        pcall(function()
            local v = player.Data.QuestBoard.Value
            local data = game:GetService("HttpService"):JSONDecode(v)
            local cfg = Q.meta("QuestBoardConfig")
            local reqs = cfg and cfg.Requests or {}
            local doneIds = {}
            for _, e in ipairs(type(data.List) == "table" and data.List or {}) do
                if type(e) == "table" and (e.Done or e.Completed or e.Claimed or e.Finished or e.Turned) then doneIds[e.Id] = true end
            end
            for _, id in ipairs(type(data.Done) == "table" and data.Done or {}) do doneIds[id] = true end
            for k, r in pairs(reqs) do
                local id = type(r) == "table" and (r.Id or k) or k
                if doneIds[id] and type(r) == "table" and r.Title then out[r.Title] = true end
            end
        end)
        return out
    end
    function Q.boardNotes(page)
        local out = {}
        local notes = FC.find(page, "Board.Notes")
        for _, n in ipairs(notes and notes:GetChildren() or {}) do
            local paper, hit = n:FindFirstChild("Paper"), n:FindFirstChild("Hit")
            local title = paper and paper:FindFirstChild("Title")
            -- finished today: the note shows a "DONE" stamp, or the save data says so
            local done = false
            for _, d in ipairs(n:GetDescendants()) do
                if (d:IsA("TextLabel") or d:IsA("ImageLabel")) and FC.vis(d) then
                    local tx = d:IsA("TextLabel") and d.Text:upper() or ""
                    local nm = d.Name:lower()
                    if tx == "DONE" or tx == "DONE!" or ((nm:find("stamp") or nm == "done" or nm:find("check")) and d.Visible) then done = true break end
                end
            end
            if title and Q.boardDoneTitles()[title.Text] then done = true end
            if title and hit and FC.vis(n) and not done then
                local poster = paper:FindFirstChild("Poster")
                local chip = FC.find(paper, "Chip.Label")
                local reward = paper:FindFirstChild("Reward")
                local c = (reward and reward.Text or ""):match("C%$%s*([%d,]+)")
                table.insert(out, {title = title.Text, poster = poster and poster.Text or "",
                    diff = Q.DIFF[(chip and chip.Text or ""):lower()] or 3,
                    crackles = tonumber(((c or "0"):gsub(",", ""))) or 0, hit = hit})
                Q.boardTitles[title.Text] = true
            end
        end
        return out
    end
    -- open the board, take the best allowed request, close it. Returns true if one was taken.
    function Q.boardTake()
        local page = Q.boardOpen()
        if not page then return false end
        local best
        for _, n in ipairs(Q.boardNotes(page)) do
            Q.boardSkip = Q.boardSkip or {}
            local today = os.date("%Y%m%d")
            if n.diff <= Q.boardLvl and Q.boardSkip[n.title] ~= today and (not best or n.crackles > best.crackles) then best = n end
        end
        local took = false
        if best then
            FC.clickGui(best.hit)
            AIOHUB.wait(0.5)
            local take = FC.find(page, "Footer.TakeSlot.Take")
            if take and FC.vis(take) then
                FC.clickGui(take)
                AIOHUB.wait(1)
                for _, q in ipairs(Q.read()) do
                    if q.title == best.title then took = true end
                end
                if took then log("Quest", "Board: took " .. best.title .. " (" .. best.poster .. ")", "ok")
                else
                    Q.boardSkip[best.title] = os.date("%Y%m%d") -- "You already did that one today!": pick another next time
                    log("Quest", "Board: couldn't take " .. best.title .. " (done today?), will try another", "warn")
                end
            end
        else
            log("Quest", "Board: nothing at the chosen difficulty", "warn")
        end
        local close = Q.boardPage() and FC.find(page, "Header.Close")
        if close then FC.clickGui(close) AIOHUB.wait(0.3) end
        return took
    end

    -- ---------- MAP TRAVEL (MainGui.MapGui.Page.Panel.Pins.<Place>.Button) ----------
    -- Places: Farm, Sell, Seeds, Eggs, Fishing, Smithy, Cave, QuestBoard, Cooking, Enchanting,
    -- in the cave: CaveExit, Elevator, Cauldron; in the Deepslate: LiftDown, DeepExit
    function Q.inCave()
        return game:GetService("Lighting"):GetAttribute("InCave") and true or false
    end
    function Q.mapPage()
        local mg = FC.mainGui()
        local p = mg and FC.find(mg, "MapGui.Page")
        return p and FC.vis(p) and p.AbsoluteSize.X > 0 and p or nil
    end
    function Q.closeMap()
        if Q.mapPage() then
            local c = FC.find(Q.mapPage(), "Header.Close")
            if c then FC.clickGui(c) end
            AIOHUB.wait(0.4)
        end
        if player:GetAttribute("OpenPanel") == "Map" then player:SetAttribute("OpenPanel", nil) end
    end
    function Q.travel(place)
        -- the game's MapController travels on its own when the player attribute TravelTo is set
        if not player:GetAttribute("Travelling") then
            local r0 = X.getMyRoot()
            local from = r0 and r0.Position
            player:SetAttribute("TravelTo", place)
            local t0 = os.clock()
            local started = false
            while os.clock() - t0 < 1.5 do
                local r = X.getMyRoot()
                if player:GetAttribute("Travelling") or (from and r and (r.Position - from).Magnitude > 40) then started = true break end
                AIOHUB.wait(0.1)
            end
            if started then
                while os.clock() - t0 < 15 and player:GetAttribute("Travelling") do AIOHUB.wait(0.2) end
                AIOHUB.wait(1.2) -- let the area stream in
                log("Quest", "Travelled to " .. place, "ok")
                return true
            end
            if player:GetAttribute("TravelTo") == place then player:SetAttribute("TravelTo", nil) end
        end
        if not Q.mapPage() then
            player:SetAttribute("OpenPanel", "Map") -- same as the game's Map button
            local t0 = os.clock()
            while not Q.mapPage() and os.clock() - t0 < 3 do AIOHUB.wait(0.1) end
            AIOHUB.wait(0.8) -- page slides in
        end
        local page = Q.mapPage()
        local pin = page and FC.find(page, "Panel.Pins." .. place .. ".Button")
        if not (pin and FC.vis(pin) and pin.AbsoluteSize.X > 0) then
            Q.closeMap()
            return false
        end
        local lock = pin:FindFirstChild("Lock")
        if lock and lock:IsA("GuiObject") and lock.Visible then
            log("Quest", "Map: " .. place .. " is still locked", "warn")
            Q.closeMap()
            return false
        end
        local hubWas = mainFrame.Visible
        mainFrame.Visible = false -- don't let the hub catch the click
        AIOHUB.wait(0.05)
        FC.clickGui(pin)
        AIOHUB.wait(0.3)
        mainFrame.Visible = hubWas
        -- the game glides the character there; wait for it to land
        local t0 = os.clock()
        while os.clock() - t0 < 1.5 and not player:GetAttribute("Travelling") do AIOHUB.wait(0.1) end
        while os.clock() - t0 < 12 and player:GetAttribute("Travelling") do AIOHUB.wait(0.2) end
        AIOHUB.wait(1.2) -- let the area stream in
        if Q.mapPage() then Q.closeMap() return false end
        log("Quest", "Travelled to " .. place, "ok")
        return true
    end
    function Q.leaveCave()
        if not Q.inCave() then return true end
        if Q.travel("CaveExit") or Q.travel("DeepExit") then return true end
        log("Quest", "Couldn't leave the cave via the map", "warn")
        return false
    end
    -- Layer2 monsters live in the Deepslate (cave > elevator > down)
    Q.LAND = {["boar"] = true, ["giant boar"] = true, ["wild fowl"] = true}
    Q.DEEP = {["deep lurker"] = true, ["deepslate skeleton"] = true, ["great slate mole"] = true, ["lichen bat"] = true,
        ["slate crawler"] = true, ["slate monarch"] = true, ["slatling"] = true}
    -- in the Deepslate (cave layer 2)? Deepslate rocks / monsters around us
    function Q.isDeep()
        if not Q.inCave() then return false end
        local r = X.getMyRoot()
        if not r then return false end
        local ores = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("Ores")
        for _, m in ipairs(ores and ores:GetChildren() or {}) do
            local rt = tostring(m:GetAttribute("RockType") or m.Name):lower()
            if rt:find("deepslate", 1, true) then
                local ok, pv = pcall(m.GetPivot, m)
                if ok and (pv.Position - r.Position).Magnitude < 350 then return true end
            end
        end
        for _, m in ipairs(game:GetService("CollectionService"):GetTagged("Monster")) do
            if m:IsA("Model") and Q.DEEP[tostring(m:GetAttribute("Monster") or m.Name):lower()] then
                local ok, pv = pcall(m.GetPivot, m)
                if ok and (pv.Position - r.Position).Magnitude < 350 then return true end
            end
        end
        return false
    end
    function Q.goCave(deep)
        if not Q.inCave() then
            if not Q.travel("Cave") then log("Quest", "Couldn't reach the cave via the map", "warn") return false end
            AIOHUB.wait(1)
        end
        if deep and not Q.isDeep() then
            -- ride the elevator down: map to the Elevator, then its prompt
            if Q.travel("Elevator") then
                for _, d in ipairs(workspace:GetDescendants()) do
                    if d:IsA("ProximityPrompt") and d.Enabled then
                        local s = (d.ObjectText .. " " .. d.ActionText):lower()
                        if s:find("lift", 1, true) or s:find("elevator", 1, true) or s:find("down", 1, true) then
                            Q.goTo(d)
                            FC.fire(d)
                            AIOHUB.wait(4)
                            break
                        end
                    end
                end
            end
        end
        return true
    end

    -- ---------- FIGHTING (monsters are tagged "Monster", attrs Monster/Health/Dead) ----------
    function Q.alive(m)
        return m and m.Parent and not m:GetAttribute("Dead") and (tonumber(m:GetAttribute("Health")) or 1) > 0
    end
    function Q.monsterName(m) return tostring(m:GetAttribute("Monster") or m.Name) end
    -- nearest living monster whose name matches (want = nil: any monster)
    function Q.findMonster(want)
        local root = X.getMyRoot()
        local best, bd
        for _, m in ipairs(game:GetService("CollectionService"):GetTagged("Monster")) do
            if m:IsA("Model") and Q.alive(m) then
                local n = Q.monsterName(m):lower()
                -- "Defeat 15 monsters": animals (Boar, Giant Boar, Wild Fowl) don't count, only cave monsters
                local okName = (not want and not Q.LAND[n]) or n == want or n .. "s" == want or n .. "es" == want
                if okName then
                    local ok, cf = pcall(m.GetPivot, m)
                    if ok then
                        local d = root and (cf.Position - root.Position).Magnitude or 0
                        if not bd or d < bd then best, bd = m, d end
                    end
                end
            end
        end
        return best
    end
    function Q.weapon()
        local char = player.Character
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        if not hum then return nil end
        local held = char:FindFirstChildOfClass("Tool")
        if held and held.Name:lower():find("sword", 1, true) then return held end
        local bp = player:FindFirstChild("Backpack")
        local pref = SH.weaponBox and SH.weaponBox.Text:match("^%s*(.-)%s*$") or ""
        local tool = bp and pref ~= "" and bp:FindFirstChild(pref)
        if not tool and bp then
            for _, t in ipairs(bp:GetChildren()) do
                if t:IsA("Tool") and t.Name:lower():find("sword", 1, true) then tool = t break end
            end
        end
        if tool then hum:EquipTool(tool) AIOHUB.wait(0.2) return tool end
        return held
    end
    -- hover over a monster and swing until it dies
    function Q.fightOne(m)
        local stick = AIOHUB.on(game:GetService("RunService").Heartbeat, function()
            local r = X.getMyRoot()
            if not (r and m.Parent) then return end
            local ok, cf, size = pcall(m.GetBoundingBox, m)
            if not ok then return end
            r.AssemblyLinearVelocity = Vector3.zero
            r.AssemblyAngularVelocity = Vector3.zero
            r.CFrame = CFrame.new(cf.Position + Vector3.new(0, size.Y / 2 + 2.5, 0)) * (r.CFrame - r.CFrame.Position)
        end)
        local t0 = os.clock()
        while (Q.on or Q.manual) and Q.alive(m) and os.clock() - t0 < 25 do
            if Scheduler.priority and Scheduler.priority ~= "Quests" then break end
            local _, hum = X.getMyRoot()
            if not hum or hum.Health <= 0 then break end
            local tool = Q.weapon()
            local ok, cf = pcall(m.GetBoundingBox, m)
            SH.swing(tool, ok and cf.Position or nil)
            AIOHUB.wait(0.12)
        end
        stick:Disconnect()
        return not Q.alive(m)
    end
    -- cave monsters near us (or near the rock we're about to mine): kill them first
    function Q.clearMonsters(at, radius)
        if not Q.inCave() then return 0 end
        radius = radius or 45
        local killed = 0
        for _ = 1, 8 do
            if not (Q.on or Q.manual) then break end
            local r = X.getMyRoot()
            local best, bd
            for _, m in ipairs(game:GetService("CollectionService"):GetTagged("Monster")) do
                if m:IsA("Model") and Q.alive(m) and not Q.LAND[Q.monsterName(m):lower()] then
                    local ok, cf = pcall(m.GetPivot, m)
                    if ok then
                        local d = r and (cf.Position - r.Position).Magnitude or math.huge
                        local d2 = at and (cf.Position - at).Magnitude or math.huge
                        local dd = math.min(d, d2)
                        if dd < radius and (not bd or dd < bd) then best, bd = m, dd end
                    end
                end
            end
            if not best then break end
            Q.info.Text = "Clearing " .. Q.monsterName(best) .. " before mining..."
            if Q.fightOne(best) then killed = killed + 1 else break end
        end
        if killed > 0 then log("Quest", "Killed " .. killed .. " monster(s) near the rocks", "ok") end
        return killed
    end
    -- Defeat task: go where the monster lives, fight until the quest counter is full
    function Q.doDefeat(q, t)
        local name = t.what:match("^%s*[Dd]efeat%s+%d+%s+(.-)%s*$") or t.what:match("^%s*[Dd]efeat%s+(.-)%s*$") or ""
        local want = name:lower()
        if want == "" or want:find("monster", 1, true) then want = nil end
        local function inList(list)
            if not want then return false end
            return list[want] or list[(want:gsub("s$", ""))] or list[(want:gsub("es$", ""))] or list[(want:gsub("ies$", "y"))]
        end
        local land, deep = inList(Q.LAND), inList(Q.DEEP)
        if not Q.findMonster(want) then
            if land then
                Q.leaveCave()
            elseif not Q.goCave(deep) then
                return false
            end
            AIOHUB.wait(1)
        end
        Q.info.Text = "Fighting for " .. q.title .. ": " .. t.what
        local kills, miss = 0, 0
        while (Q.on or Q.manual) and miss < 3 do
            if Scheduler.priority and Scheduler.priority ~= "Quests" then break end
            -- stop once the quest panel says this task is done
            local done = false
            for _, q2 in ipairs(Q.read()) do
                if q2.title == q.title then
                    for _, t2 in ipairs(q2.tasks) do if t2.what == t.what and t2.done then done = true end end
                end
            end
            if done then break end
            local m = Q.findMonster(want)
            if m then
                miss = 0
                if Q.fightOne(m) then kills = kills + 1 end
                Q.info.Text = string.format("%s: %d down (%s)", t.what, kills, Q.monsterName(m))
            else
                miss = miss + 1
                AIOHUB.wait(2) -- a moment for one to pop in; otherwise come back later
            end
        end
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        -- none left (spawn timer): do other quests meanwhile, come back in 90s
        local st = Q.taskState(q, t)
        local left = st and not st.done
        if left then Q.tried["t:" .. q.title .. ":" .. t.what] = os.clock() + 90 end
        log("Quest", t.what .. ": " .. kills .. " defeated" .. (left and " - none left, doing other quests, back in 90s" or ""), kills > 0 and "ok" or "info")
        return kills > 0
    end

    -- ---------- CHOP: axe + trees ----------
    -- trees are Models named "...Tree" (e.g. Workspace...Tree, a Union inside)
    -- trees: CollectionService tag "ChoppableTree" (attrs TreeKind, HP, Hits; cave ones have CaveKind).
    -- Never your garden's fruit trees (they're under Visuals.GardenView / have a Crop attribute).
    function Q.trees(kind)
        if not kind and Q.treeList and os.clock() - Q.treeTime < 20 then return Q.treeList end
        local inCave = Q.inCave()
        local list = {}
        for _, d in ipairs(game:GetService("CollectionService"):GetTagged("ChoppableTree")) do
            local garden = d:GetAttribute("Crop") ~= nil or d:FindFirstAncestor("GardenView") ~= nil
            local caveTree = d:GetAttribute("CaveKind") ~= nil
            local tk = tostring(d:GetAttribute("TreeKind") or d.Name):lower()
            local okKind = kind and tk == kind or (not kind and caveTree == (inCave and true or false))
            if d.Parent and not garden and okKind then
                local ok, cf, size
                if d:IsA("Model") then ok, cf, size = pcall(d.GetBoundingBox, d)
                elseif d:IsA("BasePart") then ok, cf, size = true, d.CFrame, d.Size end
                if ok and cf then table.insert(list, {model = d, cf = cf, size = size}) end
            end
        end
        if not kind then Q.treeList, Q.treeTime = list, os.clock() end
        return list
    end
    function Q.treeKind(item)
        local low = item:lower()
        local tries = {low, (low:gsub("ies$", "y")), (low:gsub("es$", "")), (low:gsub("s$", ""))}
        for _, d in ipairs(game:GetService("CollectionService"):GetTagged("ChoppableTree")) do
            local tk = d:GetAttribute("TreeKind")
            if tk and not d:GetAttribute("Crop") and not d:FindFirstAncestor("GardenView") then
                for _, n in ipairs(tries) do
                    if tostring(tk):lower() == n then return n, d:GetAttribute("CaveKind") ~= nil end
                end
            end
        end
        return nil
    end
    function Q.axe()
        local _, hum, char = X.getMyRoot()
        local bp = player:FindFirstChildOfClass("Backpack")
        for _, c in ipairs({char, bp}) do
            for _, t in ipairs(c and c:GetChildren() or {}) do
                local n = t.Name:lower()
                if t:IsA("Tool") and n:find("axe", 1, true) and not n:find("pickaxe", 1, true) then
                    if t.Parent ~= char and hum then hum:EquipTool(t) AIOHUB.wait(0.3) end
                    return t
                end
            end
        end
        return nil
    end
    -- stand at the trunk of a tree, facing it
    function Q.standAtTree(tr)
        local r = X.getMyRoot()
        if not r then return false end
        local base = tr.cf.Position - Vector3.new(0, tr.size.Y / 2, 0)
        local flat = Vector3.new(r.Position.X - base.X, 0, r.Position.Z - base.Z)
        local dir = flat.Magnitude > 0.1 and flat.Unit or Vector3.new(1, 0, 0)
        local rad = tonumber(tr.model:GetAttribute("TreeRadius")) or 1
        local spot = base + dir * math.clamp(rad * 2 + 2, 2.5, 5) + Vector3.new(0, 3, 0)
        -- find the ground under the spot
        local rp = RaycastParams.new()
        rp.FilterDescendantsInstances = {player.Character, tr.model}
        rp.FilterType = Enum.RaycastFilterType.Exclude
        local hit = workspace:Raycast(spot + Vector3.new(0, 20, 0), Vector3.new(0, -60, 0), rp)
        if hit then spot = hit.Position + Vector3.new(0, 3, 0) end
        r.AssemblyLinearVelocity = Vector3.zero
        r.CFrame = CFrame.lookAt(spot, Vector3.new(base.X, spot.Y, base.Z))
        return true
    end
    function Q.taskState(q, t)
        for _, q2 in ipairs(Q.read()) do
            if q2.title == q.title then
                for _, t2 in ipairs(q2.tasks) do if t2.what == t.what then return t2 end end
            end
        end
        return nil
    end
    -- rocks: Workspace.World.Ores models (attrs RockType, HP, Hits, Place); cave ones sit at y > 300
    -- MiningConfig.Ores entry for "Diamonds" / "Gold Ore" / "gold"
    function Q.oreInfo(item)
        local mc = Q.meta("MiningConfig")
        if not (mc and item) then return nil end
        local low = item:lower():gsub("^%s+", ""):gsub("%s+$", "")
        local tries = {low, (low:gsub("ies$", "y")), (low:gsub("es$", "")), (low:gsub("s$", ""))}
        for _, o in pairs(mc.Ores or {}) do
            if type(o) == "table" and o.Name then
                for _, n in ipairs(tries) do
                    if tostring(o.Name):lower() == n or tostring(o.Item or ""):lower() == n then return o end
                end
            end
        end
        return nil
    end
    -- "epic+ ore" / "rare ore" -> its rank (nil = not a rarity)
    function Q.oreTier(item)
        local word = item:lower():match("^(%a+)%+?%s*ores?$") or item:lower():match("^(%a+)%+$")
        return word and Q.RANK[(word:gsub("^%l", string.upper))] or nil
    end
    -- rock type (lowercase) -> drop weight for that ore; its own "<Ore> Rock" counts most
    function Q.oreWeights(oreName)
        Q.owCache = Q.owCache or {}
        if Q.owCache[oreName] then return Q.owCache[oreName] end
        local mc = Q.meta("MiningConfig")
        local w = {}
        local tier = Q.oreTier(oreName)
        if tier then
            -- "epic+ ore": every ore of that rarity or better counts
            for _, r in pairs(mc and mc.Rocks or {}) do
                if type(r) == "table" and r.Name and type(r.Weights) == "table" then
                    local good, all = 0, 0
                    for k, v in pairs(r.Weights) do
                        local oi, n = Q.oreInfo(tostring(k)), tonumber(v) or 0
                        all = all + n
                        if oi and (Q.RANK[tostring(oi.Rarity)] or 0) >= tier then good = good + n end
                    end
                    if good > 0 then w[tostring(r.Name):lower()] = 100 * good / all end
                end
            end
            for _, o in pairs(mc and mc.Ores or {}) do
                if type(o) == "table" and o.Rock and (Q.RANK[tostring(o.Rarity)] or 0) >= tier then w[tostring(o.Rock):lower()] = 100 end
            end
            Q.owCache[oreName] = w
            return w
        end
        for _, r in pairs(mc and mc.Rocks or {}) do
            if type(r) == "table" and r.Name and type(r.Weights) == "table" then
                for k, v in pairs(r.Weights) do
                    if tostring(k):lower() == oreName then w[tostring(r.Name):lower()] = tonumber(v) or 0 end
                end
            end
        end
        local oi = Q.oreInfo(oreName)
        if oi and oi.Rock then w[tostring(oi.Rock):lower()] = 1000 end
        Q.owCache[oreName] = w
        return w
    end
    function Q.rocks(kind)
        local list = {}
        -- kind "ore:diamond" = rocks that drop it, the best odds only
        local oreName = kind and kind:sub(1, 4) == "ore:" and kind:sub(5) or nil
        local ow = oreName and Q.oreWeights(oreName)
        local ores = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("Ores")
        for _, m in ipairs(ores and ores:GetChildren() or {}) do
            local rt = tostring(m:GetAttribute("RockType") or m:GetAttribute("Ore") or m.Name):lower()
            local place = tostring(m:GetAttribute("Place") or ""):lower()
            -- kind "place:moss cave" = any rock in that part of the cave; nil = any rock
            local match = not kind or rt == kind or (kind:sub(1, 6) == "place:" and place == kind:sub(7))
            local wgt = 0
            if ow then
                wgt = ow[rt] or ow[tostring(m.Name):lower()] or 0
                -- already showing what's inside (mined halfway) and it's something else: skip it
                local inside = m:GetAttribute("Ore") or m:GetAttribute("Inside") or m:GetAttribute("Revealed")
                local tier = Q.oreTier(oreName)
                if tier then
                    local oi = type(inside) == "string" and Q.oreInfo(inside)
                    if oi then wgt = (Q.RANK[tostring(oi.Rarity)] or 0) >= tier and 100 or 0 end
                elseif type(inside) == "string" and inside:lower() ~= oreName and not inside:lower():find(oreName, 1, true) then wgt = 0 end
                match = wgt > 0
            end
            if m:IsA("Model") and match and (tonumber(m:GetAttribute("HP")) or 1) > 0 then
                local ok, cf, size = pcall(m.GetBoundingBox, m)
                if ok then table.insert(list, {model = m, cf = cf, size = size, w = wgt}) end
            end
        end
        if ow and #list > 0 then
            -- only the rocks with the best odds among what's around us
            local r = X.getMyRoot()
            local best = 0
            local function near(e) return not r or (e.cf.Position - r.Position).Magnitude < 600 end
            for _, e in ipairs(list) do
                if near(e) then best = math.max(best, e.w) end
            end
            local keep = {}
            for _, e in ipairs(list) do if e.w >= best * 0.4 and (best == 0 or near(e)) then table.insert(keep, e) end end
            list = keep
        end
        return list
    end
    function Q.rockKind(item)
        local raw = item:lower()
        local low = raw:gsub("%s+rocks?$", "")
        -- "Mossy Stones" -> mossy stone, "Basalt rocks" -> basalt
        local tries = {raw, (raw:gsub("s$", "")), low, (low:gsub("ies$", "y")), (low:gsub("es$", "")), (low:gsub("s$", ""))}
        local ores = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("Ores")
        for _, m in ipairs(ores and ores:GetChildren() or {}) do
            local rt = tostring(m:GetAttribute("RockType") or m:GetAttribute("Ore") or ""):lower()
            for _, n in ipairs(tries) do
                if rt ~= "" and rt == n then return n, m:GetPivot().Position.Y > 300 end
            end
        end
        -- "Break 8 Moss Cave rocks": any rock whose Place is that zone (Mossy Boulders, Basalt...)
        for _, m in ipairs(ores and ores:GetChildren() or {}) do
            local place = tostring(m:GetAttribute("Place") or ""):lower()
            if place ~= "" and (place == low or place == raw) then return "place:" .. place, m:GetPivot().Position.Y > 300 end
        end
        return nil
    end
    function Q.pickaxe()
        local _, hum, char = X.getMyRoot()
        local bp = player:FindFirstChildOfClass("Backpack")
        for _, c in ipairs({char, bp}) do
            for _, tl in ipairs(c and c:GetChildren() or {}) do
                if tl:IsA("Tool") and tl.Name:lower():find("pickaxe", 1, true) then
                    if tl.Parent ~= char and hum then hum:EquipTool(tl) AIOHUB.wait(0.3) end
                    return tl
                end
            end
        end
        return nil
    end
    function Q.doChop(q, t, kind, cave, rock)
        if cave then
            if not Q.inCave() and not Q.goCave(false) then return false end
            AIOHUB.wait(1)
        elseif Q.inCave() then Q.leaveCave() end
        local getTool = rock and Q.pickaxe or Q.axe
        local getList = function() return rock and Q.rocks(kind) or Q.trees(kind) end
        local giveUp = rock and 25 or 8 -- rocks take many hits (Geode HP 24)
        local axe = getTool()
        if not axe then log("Quest", (rock and "Break: no pickaxe" or "Chop: no axe") .. " in your bag", "warn") return false end
        local trees = getList()
        if #trees == 0 then log("Quest", (rock and "Break: no " .. tostring(kind) .. " rocks found" or "Chop: no trees found"), "warn") return false end
        Q.info.Text = (rock and "Breaking" or "Chopping") .. " for " .. q.title .. ": " .. t.what
        local bad, t0, hits = {}, os.clock(), 0
        Q.chopMoved = false
        while (Q.on or Q.manual) and os.clock() - t0 < 600 do
            if Scheduler.priority and Scheduler.priority ~= "Quests" then break end
            local st = Q.taskState(q, t)
            if not st or st.done then break end
            -- nearest tree we haven't given up on
            local r = X.getMyRoot()
            local best, bd
            for _, tr in ipairs(getList()) do
                if tr.model.Parent and not bad[tr.model] then
                    local d = r and (tr.cf.Position - r.Position).Magnitude or 0
                    if not bd or d < bd then best, bd = tr, d end
                end
            end
            if not best then bad = {} AIOHUB.wait(5) else
                if rock then Q.clearMonsters(best.cf.Position) end
                Q.standAtTree(best)
                AIOHUB.wait(0.3)
                local before, tt = st.count, os.clock()
                -- swing until the counter moves; give up on this tree after 12s without progress
                while (Q.on or Q.manual) and os.clock() - tt < giveUp do
                    if not best.model.Parent or (tonumber(best.model:GetAttribute("HP")) or 1) <= 0 then break end
                    axe = getTool() or axe
                    SH.swing(axe, best.cf.Position - Vector3.new(0, best.size.Y / 2 - 3, 0))
                    hits = hits + 1
                    AIOHUB.wait(0.2)
                    if hits % 3 == 0 then
                        local s2 = Q.taskState(q, t)
                        if not s2 or s2.done then break end
                        -- wood came in: this tree is down, go to the next one now
                        if s2.count ~= before then Q.chopMoved = true break end
                    end
                end
                bad[best.model] = true
            end
        end
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        local st = Q.taskState(q, t)
        log("Quest", t.what .. ": " .. (st and st.count or "done") .. (Q.chopMoved and "" or " (no progress)"), Q.chopMoved and "ok" or "warn")
        return Q.chopMoved or not st or st.done
    end

    -- ---------- REPAIR: the Anvil (prompt "Repair") ----------
    function Q.anvilWindow(q, t)
        if Q.inCave() then Q.leaveCave() end
        local pr
        for _, d in ipairs((workspace:FindFirstChild("World") or workspace):GetDescendants()) do
            if d:IsA("ProximityPrompt") and d.ActionText:lower():find("repair", 1, true) then pr = d break end
        end
        if not pr then log("Quest", "Repair: Anvil prompt not found", "warn") return false end
        Q.goTo(pr)
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        FC.fire(pr)
        AIOHUB.wait(1.5)
        -- note what window opened so the next update can drive it
        pcall(function()
            local pg = player:FindFirstChildOfClass("PlayerGui")
            local main = pg and pg:FindFirstChild("MainGui")
            for _, g in ipairs(main and main:GetChildren() or {}) do
                local gn = g.Name:lower()
                if g:IsA("GuiObject") and g.Visible and (gn:find("repair") or gn:find("anvil") or gn:find("smith")) then
                    local names = {}
                    for _, d in ipairs(g:GetDescendants()) do
                        if d:IsA("GuiButton") and d.Visible then table.insert(names, FC.TR.path(d) .. " \"" .. FC.TR.textOf(d):sub(1, 20) .. "\"") end
                        if #names > 25 then break end
                    end
                    log("Quest", "Repair window: " .. g.Name .. " buttons: " .. table.concat(names, ", "))
                end
            end
        end)
        local st = Q.taskState(q, t)
        local done = not st or st.done
        if not done then log("Quest", "Repair: opened the Anvil, but can't drive its window yet (see trace)", "warn") end
        return done
    end
    -- ---------- REPAIR (AnvilRepair remote) ----------
    -- tools live in Data.Swords/Axes/Pickaxes/Scythes (JSON {Id, Name, Durability}); a tool can only be repaired
    -- when worn, so use the cheapest one once (Wooden < Stone < Copper ...), then repair it with its material.
    function Q.anvilTools(kinds)
        local ac = Q.meta("AnvilConfig")
        if not ac then return {} end
        local tier = {}
        for i, m in pairs(ac.MaterialOrder or {}) do tier[m] = tonumber(i) end
        local out = {}
        for _, kind in ipairs(kinds) do
            local okJ, list = pcall(function()
                return game:GetService("HttpService"):JSONDecode(player.Data[ac.DataKeys[kind]].Value)
            end)
            for _, e in ipairs(okJ and type(list) == "table" and list or {}) do
                if type(e) == "table" and type(e.Id) == "string" and type(e.Name) == "string" then
                    local okM, max = pcall(ac.MaxDurability, kind, e.Name)
                    max = okM and tonumber(max) or 0
                    local pre = e.Name:match("^(%S+)")
                    local mat = ac.Materials and ac.Materials[pre]
                    if max > 0 and mat then
                        table.insert(out, {kind = kind, id = e.Id, name = e.Name, max = max, uses = tonumber(e.AnvilUses) or 0,
                            left = math.floor(tonumber(e.Durability) or max), tier = tier[pre] or 99, mat = mat.Name, matKind = mat.Kind})
                    end
                end
            end
        end
        table.sort(out, function(a, b) if a.tier ~= b.tier then return a.tier < b.tier end return a.left < b.left end)
        return out
    end
    function Q.toolLeft(tl)
        for _, e in ipairs(Q.anvilTools({tl.kind})) do if e.id == tl.id then return e.left, e.max end end
        return nil
    end
    -- hold that exact tool from the bag
    function Q.holdTool(tl)
        local _, hum, char = X.getMyRoot()
        local pick
        for _, c in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
            for _, x in ipairs(c and c:GetChildren() or {}) do
                if x:IsA("Tool") and x.Name == tl.name then
                    for _, a in ipairs({"Id", "ToolId", "ItemId"}) do if x:GetAttribute(a) == tl.id then return (x.Parent ~= char and hum and hum:EquipTool(x)) or x end end
                    pick = pick or x
                end
            end
        end
        if pick and hum and pick.Parent ~= char then hum:EquipTool(pick) AIOHUB.wait(0.3) end
        return pick
    end
    -- use the tool once (sword/scythe: hit a monster, axe: a tree, pickaxe: a rock) until it loses durability
    function Q.wearTool(tl)
        local start = Q.toolLeft(tl)
        if not start then return false end
        if Q.inCave() then Q.leaveCave() end
        local function targets()
            local out = {}
            if tl.kind == "Sword" or tl.kind == "Scythe" then
                local root = X.getMyRoot()
                local best, bd
                for _, m in ipairs(game:GetService("CollectionService"):GetTagged("Monster")) do
                    if m:IsA("Model") and Q.alive(m) then
                        local ok, cf = pcall(m.GetPivot, m)
                        if ok then
                            local d = root and (cf.Position - root.Position).Magnitude or 0
                            if not bd or d < bd then best, bd = m, d end
                        end
                    end
                end
                if best then table.insert(out, {monster = best}) end
            end
            if tl.kind == "Pickaxe" then for _, r in ipairs(Q.rocks()) do table.insert(out, r) break end end
            if tl.kind == "Axe" or tl.kind == "Scythe" or #out == 0 then for _, r in ipairs(Q.trees()) do table.insert(out, r) break end end
            return out
        end
        for _ = 1, 3 do
            local tg = targets()[1]
            if not tg then break end
            local tool = Q.holdTool(tl)
            if not tool then log("Quest", "Repair: " .. tl.name .. " isn't in your bag", "warn") return false end
            for _ = 1, 6 do
                local pos
                if tg.monster then
                    local ok, cf, size = pcall(tg.monster.GetBoundingBox, tg.monster)
                    if not ok then break end
                    local r = X.getMyRoot()
                    if r then r.AssemblyLinearVelocity = Vector3.zero r.CFrame = CFrame.new(cf.Position + Vector3.new(0, size.Y / 2 + 2.5, 0)) end
                    pos = cf.Position
                else
                    Q.standAtTree(tg)
                    pos = tg.cf.Position - Vector3.new(0, tg.size.Y / 2 - 3, 0)
                end
                AIOHUB.wait(0.2)
                SH.swing(Q.holdTool(tl) or tool, pos)
                AIOHUB.wait(0.5)
                local now = Q.toolLeft(tl)
                if now and now < start then
                    log("Quest", "Repair: used the " .. tl.name .. " once (" .. now .. "/" .. tl.max .. ")", "ok")
                    return true
                end
            end
        end
        log("Quest", "Repair: couldn't wear the " .. tl.name .. " (nothing to hit?)", "warn")
        return false
    end
    function Q.doRepair(q, t)
        local w = t.what:lower()
        local kinds = {}
        for _, k in ipairs({"Pickaxe", "Scythe", "Sword", "Axe"}) do
            local lk = k:lower()
            if w:find(lk, 1, true) and not (lk == "axe" and w:find("pickaxe", 1, true) and not w:gsub("pickaxe", ""):find("axe", 1, true)) then table.insert(kinds, k) end
        end
        if w:find("rod", 1, true) then log("Quest", "Repair: fishing rods can't go on the Anvil", "warn") return false end
        if #kinds == 0 then kinds = {"Sword", "Axe", "Pickaxe", "Scythe"} end
        Q.repairBad = Q.repairBad or {}
        local did = false
        for _ = 1, 6 do
            if not (Q.on or Q.manual) then break end
            local st = Q.taskState(q, t)
            if not st or st.done then break end
            -- cheapest tool we haven't failed on
            local tl
            for _, e in ipairs(Q.anvilTools(kinds)) do if not Q.repairBad[e.id] then tl = e break end end
            if not tl then log("Quest", "Repair: no tool to repair (" .. table.concat(kinds, "/") .. ")", "warn") break end
            Q.info.Text = "Repair for " .. q.title .. ": " .. tl.name
            if tl.left >= tl.max and not Q.wearTool(tl) then Q.repairBad[tl.id] = true else
                local _, hum = X.getMyRoot()
                if hum then hum:UnequipTools() end
                if Q.inCave() then Q.leaveCave() end
                local pr
                for _, d in ipairs((workspace:FindFirstChild("World") or workspace):GetDescendants()) do
                    if d:IsA("ProximityPrompt") and d.ActionText:lower():find("repair", 1, true) then pr = d break end
                end
                if not pr then log("Quest", "Repair: Anvil not found", "warn") return did end
                Q.goTo(pr)
                AIOHUB.wait(0.3)
                local mods = loadGameModules and loadGameModules()
                local rm = mods and mods.Remote
                if rm then pcall(rm.Fire, "AnvilRepair", tl.kind, tl.id, tl.mat) end
                AIOHUB.wait(1.2)
                local now = Q.toolLeft(tl)
                if now and now > tl.left or (Q.toolLeft(tl) or 0) >= tl.max then
                    log("Quest", "Repaired " .. tl.name .. " with " .. tl.mat, "ok")
                    did = true
                else
                    Q.repairBad[tl.id] = true
                    log("Quest", "Repair: " .. tl.name .. " didn't repair (need " .. tl.mat .. "? locked?)", "warn")
                end
            end
        end
        local st = Q.taskState(q, t)
        return did or not st or st.done
    end

    -- ---------- TOOL UPKEEP: repair worn tools at the Anvil, mine (cave > elevator) for the material ----------
    -- materials live in Data.Ores / Data.Materials (JSON name -> count)
    function Q.matCount(name, kind)
        local ok, t = pcall(function()
            return game:GetService("HttpService"):JSONDecode(player.Data[kind == "Ore" and "Ores" or "Materials"].Value)
        end)
        return ok and type(t) == "table" and math.floor(tonumber(t[name]) or 0) or 0
    end
    -- repair one tool at the Anvil; true if its durability went up
    function Q.anvilFix(tl)
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        if Q.inCave() then Q.leaveCave() end
        local pr
        for _, d in ipairs((workspace:FindFirstChild("World") or workspace):GetDescendants()) do
            if d:IsA("ProximityPrompt") and d.ActionText:lower():find("repair", 1, true) then pr = d break end
        end
        if not pr then log("Quest", "Upkeep: Anvil not found", "warn") return false end
        Q.goTo(pr)
        AIOHUB.wait(0.3)
        local mods = loadGameModules and loadGameModules()
        local rm = mods and mods.Remote
        if rm then pcall(rm.Fire, "AnvilRepair", tl.kind, tl.id, tl.mat) end
        AIOHUB.wait(1.2)
        local now = Q.toolLeft(tl)
        return now and now > tl.left or false
    end
    -- mine / chop until we have `want` of a material. Cave first, then the deep mine (elevator: better ores)
    function Q.mineFor(mat, mkind, want, secs)
        local t0 = os.clock()
        secs = secs or 600
        local function have() return Q.matCount(mat, mkind) end
        if have() >= want then return true end
        local wood = mat == "Wood"
        local key = mat:lower():gsub("%s+ore$", "")
        local function swingAt(tr, tool)
            if not wood then Q.clearMonsters(tr.cf.Position) tool = Q.pickaxe() or tool end
            Q.standAtTree(tr)
            AIOHUB.wait(0.2)
            local tt = os.clock()
            while (Q.on or Q.manual) and os.clock() - tt < 15 do
                if not tr.model.Parent or (tonumber(tr.model:GetAttribute("HP")) or 1) <= 0 then break end
                SH.swing(tool, tr.cf.Position - Vector3.new(0, tr.size.Y / 2 - 3, 0))
                AIOHUB.wait(0.2)
            end
        end
        if wood then
            if Q.inCave() then Q.leaveCave() end
            local bad = {}
            while (Q.on or Q.manual) and os.clock() - t0 < secs and have() < want do
                local axe = Q.axe()
                if not axe then log("Quest", "Upkeep: no axe for Wood", "warn") return false end
                local r, best, bd = X.getMyRoot(), nil, nil
                for _, tr in ipairs(Q.trees()) do
                    if tr.model.Parent and not bad[tr.model] then
                        local d = r and (tr.cf.Position - r.Position).Magnitude or 0
                        if not bd or d < bd then best, bd = tr, d end
                    end
                end
                if not best then bad = {} AIOHUB.wait(3) else swingAt(best, axe) bad[best.model] = true end
            end
            return have() >= want
        end
        local oi = Q.oreInfo(mat)
        local oreKind = oi and ("ore:" .. tostring(oi.Name):lower()) or nil
        local function caveRocks(any)
            local r = X.getMyRoot()
            local out = {}
            if oreKind and not any then
                for _, rk in ipairs(Q.rocks(oreKind)) do
                    if not r or (rk.cf.Position - r.Position).Magnitude < 600 then table.insert(out, rk) end
                end
                return out
            end
            for _, rk in ipairs(Q.rocks()) do
                local m = rk.model
                local tag = (m.Name .. " " .. tostring(m:GetAttribute("RockType") or "") .. " " .. tostring(m:GetAttribute("Ore") or "")
                    .. " " .. tostring(m:GetAttribute("Drop") or "")):lower()
                local near = not r or (rk.cf.Position - r.Position).Magnitude < 600
                if near and (any or mat == "Stone" or tag:find(key, 1, true)) then table.insert(out, rk) end
            end
            return out
        end
        local order = (oi and (Q.RANK[tostring(oi.Rarity)] or 0) >= 4) and {true, "any"} or {false, true, "any"}
        for _, deep in ipairs(order) do
            if not (Q.on or Q.manual) or os.clock() - t0 > secs then break end
            if not Q.goCave(deep and true or false) then break end
            AIOHUB.wait(2)
            local any = deep == "any" -- nothing with that name: mine everything down there (better stuff)
            if #caveRocks(any) > 0 then
                log("Quest", "Upkeep: mining for " .. mat .. " (" .. (deep and "deep mine" or "cave") .. ")", "info")
                local bad, lt = {}, os.clock()
                while (Q.on or Q.manual) and os.clock() - t0 < secs and os.clock() - lt < (any and 240 or 400) and have() < want do
                    if Scheduler.priority and Scheduler.priority ~= "Quests" then break end
                    local pick = Q.pickaxe()
                    if not pick then log("Quest", "Upkeep: no pickaxe", "warn") return false end
                    local r, best, bd = X.getMyRoot(), nil, nil
                    for _, rk in ipairs(caveRocks(any)) do
                        if not bad[rk.model] then
                            local d = r and (rk.cf.Position - r.Position).Magnitude or 0
                            if not bd or d < bd then best, bd = rk, d end
                        end
                    end
                    if not best then bad = {} AIOHUB.wait(3) else swingAt(best, pick) bad[best.model] = true end
                end
                if have() >= want then break end
            end
        end
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        log("Quest", "Upkeep: " .. mat .. " " .. have() .. "/" .. want, have() >= want and "ok" or "warn")
        return have() >= want
    end
    -- your best tool of each kind under 300 durability (or under half for small ones): repair it
    function Q.maintainTools()
        local ac = Q.meta("AnvilConfig")
        if not ac then return 0 end
        Q.fixBad = Q.fixBad or {}
        local best = {}
        for _, tl in ipairs(Q.anvilTools({"Pickaxe", "Axe", "Sword", "Scythe"})) do
            local b = best[tl.kind]
            if not b or tl.tier > b.tier then best[tl.kind] = tl end
        end
        local fixed = 0
        for _, kind in ipairs({"Pickaxe", "Axe", "Sword", "Scythe"}) do
            local tl = best[kind]
            if tl and (Q.on or Q.manual) and tl.left < math.min(300, tl.max * 0.5) and (Q.fixBad[tl.id] or 0) < os.clock() then
                local units = math.max(1, math.min(tonumber(ac.MaxUnits) or 4, math.ceil((tl.max - tl.left) / (tl.max * (tonumber(ac.UnitShare) or 0.25)))))
                Q.info.Text = "Upkeep: " .. tl.name .. " " .. tl.left .. "/" .. tl.max
                log("Quest", "Upkeep: " .. tl.name .. " at " .. tl.left .. "/" .. tl.max .. ", repairing with " .. tl.mat, "info")
                local ok = Q.matCount(tl.mat, tl.matKind) >= 1 and Q.anvilFix(tl)
                if not ok then
                    -- no material (or it didn't take): go get some, then try again
                    if Q.mineFor(tl.mat, tl.matKind, units) then
                        tl.left = Q.toolLeft(tl) or tl.left
                        ok = Q.anvilFix(tl)
                    end
                end
                if ok then
                    fixed = fixed + 1
                    log("Quest", "Upkeep: repaired " .. tl.name .. " (" .. tostring(Q.toolLeft(tl)) .. "/" .. tl.max .. ")", "ok")
                else
                    Q.fixBad[tl.id] = os.clock() + 1800
                    log("Quest", "Upkeep: couldn't repair " .. tl.name .. " (need " .. tl.mat .. " / XP?), retry in 30 min", "warn")
                end
            end
        end
        return fixed
    end

    -- ---------- EAT: hold a dish and hold the mouse (ToolInput: Food = "Eat", EatTime 1.6s) ----------
    function Q.foods(name)
        local out = {}
        local want = name and name:lower()
        local _, _, char = X.getMyRoot()
        for _, holder in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
            for _, tl in ipairs(holder and holder:GetChildren() or {}) do
                if tl:IsA("Tool") and tl:GetAttribute("ItemKind") == "Food" then
                    local n = tl.Name:lower()
                    if not want or n == want or n == want:gsub("s$", "") or n .. "s" == want then
                        table.insert(out, {tool = tl, rank = (Q.RANK[tostring(tl:GetAttribute("Rarity"))] or 0)
                            + (tl.Name:find("^Golden ") and 0.5 or 0) - (tl.Name:find("^Burnt ") and 5 or 0)})
                    end
                end
            end
        end
        table.sort(out, function(a, b) return a.rank < b.rank end) -- cheapest first: never waste the rare ones
        return out
    end
    function Q.eatTool(tool)
        local root, hum, char = X.getMyRoot()
        if not (root and hum) then return false end
        if tool.Parent ~= char then hum:EquipTool(tool) AIOHUB.wait(0.4) end
        local cam = workspace.CurrentCamera
        local sp = cam and cam:WorldToViewportPoint(root.Position + root.CFrame.LookVector * 6)
        local hubWas = mainFrame.Visible
        mainFrame.Visible = false
        pcall(function() tool:Activate() end)
        if sp then VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, true, game, 0) end
        AIOHUB.wait(2.4)
        if sp then VirtualInputManager:SendMouseButtonEvent(sp.X, sp.Y, 0, false, game, 0) end
        pcall(function() tool:Deactivate() end)
        mainFrame.Visible = hubWas
        AIOHUB.wait(0.6)
        return true
    end
    function Q.doEat(q, t)
        local what = (t.what:match("^%s*%a+%s+(.-)%s*$") or ""):gsub("^%d+%s+", "")
        local lw = what:lower()
        local generic = lw == "" or lw:find("dish", 1, true) or lw:find("food", 1, true) or lw:find("meal", 1, true)
            or lw:find("something", 1, true) or lw:find("^any")
        local name = nil
        if not generic then
            local k, b = Q.itemKind(what)
            name = k == "food" and b or what
        end
        for _ = 1, 3 do
            if not (Q.on or Q.manual) then break end
            local st = Q.taskState(q, t)
            if not st or st.done then return true end
            local f = Q.foods(name)[1]
            if not f then
                -- cook one: the named dish, or the cheapest thing we can make
                local dish = name
                if not dish then
                    local list = Q.bestCookable(1) or {}
                    for i = #list, 1, -1 do if not list[i].name:find("^Golden ") then dish = list[i].name break end end
                end
                if not dish then log("Quest", "Eat: no food in your bag and nothing to cook", "warn") return false end
                local miss, short, nk = Q.missingFor(dish, 1)
                if miss then return Q.fetchItem(q, t, miss, short, nk) end
                Q.info.Text = "Cooking " .. dish .. " to eat..."
                Q.cookDish(dish, 1)
                f = Q.foods(name or dish)[1]
                if not f then log("Quest", "Eat: couldn't cook " .. dish .. (FC.cookFail and (" (" .. FC.cookFail .. ")") or ""), "warn") return false end
            end
            Q.info.Text = "Eating " .. f.tool.Name .. " for " .. q.title
            log("Quest", "Eating " .. f.tool.Name .. " for " .. t.what, "info")
            Q.eatTool(f.tool)
        end
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        local st = Q.taskState(q, t)
        return not st or st.done
    end

    -- ---------- "Buy 3 things at Nicole's market": Christmas Market (Snowflakes only), cheapest item ----------
    function Q.doBuyMarket(q, t)
        local cfg = Q.meta("SantyShopConfig")
        local giver = q.giver ~= "" and q.giver or "Nicole"
        local page = Q.guiFind("MainGui.SantyShopGui.Page")
        if not page then
            Q.info.Text = "Opening " .. giver .. "'s market..."
            Q.talk(giver, {words = {"show me your market", "market"}})
            page = Q.waitGui("MainGui.SantyShopGui.Page", 6)
        end
        if not page then log("Quest", t.what .. ": the market didn't open", "warn") return false end
        local hubWas = mainFrame.Visible
        mainFrame.Visible = false -- don't let the hub catch the clicks
        local bad, bought = {}, 0
        for _ = 1, math.max(1, t.left or 1) + 4 do
            if not (Q.on or Q.manual) then break end
            local st = Q.taskState(q, t)
            if not st or st.done then break end
            -- cheapest card still in stock (prices from SantyShopConfig, all in Snowflakes)
            local list = FC.find(page, "Left.List")
            local best, bp
            for _, card in ipairs(list and list:GetChildren() or {}) do
                local info = cfg and cfg.Items and cfg.Items[card.Name]
                local price = info and tonumber(info.Price)
                local txt = ""
                for _, d in ipairs(card:GetDescendants()) do
                    if d:IsA("TextLabel") then txt = txt .. " " .. d.Text:lower() end
                end
                local soldOut = txt:find("all bought", 1, true) or txt:find("sold out", 1, true) or txt:find("0 left", 1, true)
                if price and not soldOut and not bad[card.Name] and (not bp or price < bp) then best, bp = card, price end
            end
            if not best then log("Quest", t.what .. ": nothing left to buy in the market", "warn") break end
            local target = FC.find(best, "Card") or best
            local rel = target.AbsolutePosition.Y - list.AbsolutePosition.Y
            pcall(function() list.CanvasPosition = Vector2.new(0, math.max(0, list.CanvasPosition.Y + rel - list.AbsoluteSize.Y / 2)) end)
            AIOHUB.wait(0.2)
            FC.clickGui(target)
            AIOHUB.wait(0.4)
            local buy = FC.find(page, "Side.BuySlot.Buy")
            if not (buy and FC.vis(buy)) then bad[best.Name] = true else
                FC.clickGui(buy)
                bought = bought + 1
                log("Quest", "Bought " .. best.Name .. " for " .. bp .. " Snowflakes (" .. t.what .. ")", "ok")
                AIOHUB.wait(1)
                local s2 = Q.taskState(q, t)
                if s2 and not s2.done and s2.count == st.count then bad[best.Name] = true end -- didn't count / couldn't afford
            end
        end
        mainFrame.Visible = hubWas
        local close = FC.find(page, "Header.Close") or Q.guiFind("MainGui.SantyShopGui.Close")
        if close then FC.clickGui(close) end
        AIOHUB.wait(0.3)
        if player:GetAttribute("OpenPanel") then pcall(function() player:SetAttribute("OpenPanel", nil) end) end
        local st = Q.taskState(q, t)
        return bought > 0 or not st or st.done
    end

    -- ---------- PET TASKS: "Collect 5 animal produce" / "Feed your pets 4 times" (both only work AT the farm) ----------
    function Q.goFarm()
        if Q.inCave() then Q.leaveCave() end
        local mods, pens = farmExtras.QF.petPens()
        local r = X.getMyRoot()
        local near = false
        for _, p in ipairs(pens or {}) do
            if r and p.floor and (p.floor.Position - r.Position).Magnitude < 150 then near = true end
        end
        if not near then Q.travel("Farm") AIOHUB.wait(1) end
        return mods, pens
    end
    -- droppings lying in your pens (of one kind, or all)
    function Q.dropCount(name)
        local ok, d = pcall(function() return game:GetService("HttpService"):JSONDecode(player.Data.PenDrops.Value) end)
        local n = 0
        for _, drops in pairs(ok and type(d) == "table" and type(d.Drops) == "table" and d.Drops or {}) do
            for _, e in ipairs(type(drops) == "table" and drops or {}) do
                if type(e) == "table" and (not name or e.Name == name) then n = n + 1 end
            end
        end
        return n
    end
    -- ---------- CRAFT: "Craft 3 items" / "Craft a Stone Pickaxe" at Poka's workbench (Smithy) ----------
    function Q.doCraft(q, t, item)
        local cfg = Q.meta("CraftingConfig")
        local mods = farmExtras.QF.petPens()
        if not (cfg and mods and mods.Remote) then return false end
        local data = player:FindFirstChild("Data")
        local money = data and data:FindFirstChild("Crackles") and tonumber(data.Crackles.Value) or 0
        local low = item:lower():gsub("^an?%s+", "")
        local any = low == "" or low:find("^items?$") ~= nil or low:find("^any") ~= nil
        local list = {}
        for _, r in ipairs(cfg.Recipes or {}) do
            local okK, known = pcall(cfg.Known, data, r)
            local cost = tonumber(r.Crackles) or 0
            local match
            -- "items": decorations only, so no wooden pickaxe/sword/scythe ends up being used instead of your good one
            if any then match = r.Kind == "Build" and cost <= 300
            else match = r.Name:lower() == low or r.Name:lower() == (low:gsub("s$", "")) end
            if match and (not okK or known) and cost <= money * 0.25 then
                local short = 0
                for _, nd in ipairs(r.Needs or {}) do
                    local have = (nd.Kind == "Ore" or nd.Kind == "Material") and Q.matCount(nd.Name, nd.Kind) or Q.bagCounts()[nd.Name] or 0
                    short = short + math.max(0, nd.Count - have)
                end
                table.insert(list, {r = r, cost = cost, short = short})
            end
        end
        table.sort(list, function(a, b) if a.short ~= b.short then return a.short < b.short end return a.cost < b.cost end)
        if #list == 0 then log("Quest", t.what .. ": no recipe you know and can afford", "warn") return false end
        local made, start = 0, (Q.taskState(q, t) or {}).count
        for i = 1, math.min(#list, 4) do
            local r = list[i].r
            for _ = 1, 10 do
                local st = Q.taskState(q, t)
                if not (Q.on or Q.manual) or not st or st.done then return true end
                local ready = true
                for _, nd in ipairs(r.Needs or {}) do
                    if nd.Kind == "Ore" or nd.Kind == "Material" then
                        if Q.matCount(nd.Name, nd.Kind) < nd.Count then
                            log("Quest", t.what .. ": getting " .. nd.Count .. " " .. nd.Name .. " for a " .. r.Name, "info")
                            ready = Q.mineFor(nd.Name, nd.Kind, nd.Count, 240) and ready
                        end
                    elseif (Q.bagCounts()[nd.Name] or 0) < nd.Count then ready = false end
                end
                if not ready then break end
                -- stand at the workbench
                local function bench()
                    for _, d in ipairs(workspace:GetDescendants()) do
                        if d:IsA("ProximityPrompt") and d.ObjectText == "Workbench" and d.ActionText == "Craft" then return d end
                    end
                end
                if Q.inCave() then Q.leaveCave() end
                local pr = bench()
                if not pr then Q.travel("Smithy") AIOHUB.wait(1) pr = bench() end
                if not pr then log("Quest", "Craft: couldn't find the workbench", "warn") return made > 0 end
                Q.info.Text = "Crafting " .. r.Name .. " for " .. q.title
                Q.goTo(pr)
                pcall(mods.Remote.Fire, "Craft", r.Name)
                AIOHUB.wait(2)
                local s2 = Q.taskState(q, t)
                if s2 and s2.count == st.count and not s2.done then
                    log("Quest", "Craft: " .. r.Name .. " didn't count, trying something else", "warn")
                    break
                end
                made = made + 1
                log("Quest", "Crafted " .. r.Name .. " for " .. q.title, "ok")
            end
        end
        local st = Q.taskState(q, t)
        return made > 0 or not st or st.done or st.count ~= start
    end
    function Q.doCollectProduce(q, t)
        Q.goFarm()
        Q.info.Text = "At the farm collecting animal produce for " .. q.title
        local before = (Q.taskState(q, t) or {}).count
        for _ = 1, 3 do
            local st = Q.taskState(q, t)
            if not (Q.on or Q.manual) or not st or st.done or Q.dropCount() == 0 then break end
            pcall(farmExtras.collectPets) -- message + hop to each dropping
            AIOHUB.wait(1)
        end
        local st = Q.taskState(q, t)
        local moved = not st or st.done or st.count ~= before
        if not moved then Q.cant["t:" .. q.title .. ":" .. t.what] = true end -- no drops coming: don't hold up other quests
        return moved
    end
    function Q.doFeedPets(q, t)
        local mods, pens = Q.goFarm()
        if not (mods and mods.Remote) then return false end
        local food, count = nil, 0
        pcall(function()
            local crops = game:GetService("HttpService"):JSONDecode(player.Data.Crops.Value)
            for n, c in pairs(crops) do c = tonumber(c) or 0 if c > count then food, count = n, c end end
        end)
        if not food then log("Quest", t.what .. ": no crops to feed with", "warn") return false end
        local fed = 0
        for _, p in ipairs(pens or {}) do
            for _, e in ipairs(p.entries or {}) do
                if not (Q.on or Q.manual) then break end
                local st = Q.taskState(q, t)
                if not st or st.done then return true end
                if type(e) == "table" and e.Kind == "Pet" and e.Id then
                    X.STP.tp(p.floor.Position + Vector3.new(0, 3, 0))
                    pcall(mods.Remote.Fire, "FeedPicked", p.index, {e.Id}, food, 1)
                    fed = fed + 1
                    AIOHUB.wait(0.8)
                end
            end
        end
        log("Quest", string.format("%s: fed %d pet(s) with %s", t.what, fed, food), fed > 0 and "ok" or "warn")
        local st = Q.taskState(q, t)
        return fed > 0 or not st or st.done
    end

    -- ---------- MISSING INGREDIENTS: get it first (fish it / grow it / cook it), then cook ----------
    -- plain = quest dish: only plain ingredients count (quests don't take the Golden version)
    function Q.missingFor(dish, n, plain)
        local cc = Q.meta("CookingConfig")
        local bag = Q.bagCounts()
        for _, r in pairs(cc and cc.Recipes or {}) do
            if type(r) == "table" and type(r.Name) == "string" and r.Name:lower() == dish:lower() and type(r.Needs) == "table" then
                for _, need in ipairs(r.Needs) do
                    local want = (tonumber(need.Count) or 1) * (n or 1)
                    local have = plain and (bag[need.Name] or 0) or math.max(bag[need.Name] or 0, bag["Golden " .. tostring(need.Name)] or 0)
                    if need.Kind == "Ore" or need.Kind == "Material" then have = math.max(have, Q.matCount(need.Name, need.Kind)) end
                    if have < want then return need.Name, want - have, need.Kind end
                end
            end
        end
        -- the game told us ("Need 1 more Bamboo Shoot")
        local cn = FC.cookNeed
        if cn and cn.dish:lower():gsub("^golden%s+", "") == dish:lower():gsub("^golden%s+", "") and os.clock() - cn.at < 1800 and (bag[cn.name] or 0) < cn.have + cn.n then
            return cn.name, cn.have + cn.n - (bag[cn.name] or 0)
        end
        return nil
    end
    function Q.fetchItem(q, t, name, short, nkind)
        local have = Q.bagCounts()[name] or 0
        local kind, base = Q.itemKind(name)
        local tt = {what = t.what, left = short, done = false}
        local ok
        if Q.produceSource(name) then
            -- Goat Milk, Duck Egg, Bamboo Shoot...: an animal drops it, no use fishing for it
            local placed, why = Q.doProduce(q, t, name)
            if not placed then Q.cant["t:" .. q.title .. ":" .. t.what] = true end
            return placed, why
        end
        if nkind == "Ore" or nkind == "Material" then
            ok = Q.mineFor(name, nkind, Q.matCount(name, nkind) + short)
            return ok
        elseif kind == "crop" then ok = Q.startHelper("farm", q, tt, base)
        elseif kind == "food" then ok = Q.startHelper("cook", q, tt, base)
        else
            -- fish / sea ingredient (or unknown): fish until it shows up in the bag
            kind = "fish"
            ok = Q.startHelper("fish", q, tt)
        end
        if ok and Q.helper then
            Q.helper.untilItem, Q.helper.untilCount = (kind ~= "fish" and base) or name, have + short
            log("Quest", "Need " .. short .. " more " .. name .. " for " .. t.what .. ": " .. (kind == "fish" and "fishing" or kind == "crop" and "growing" or "cooking") .. " until I have it", "info")
        end
        return ok
    end

    -- ---------- BREED: two of the same (not Mythic) in a pen, fed the food you have most of ----------
    function Q.lockPet(id)
        local ok, err = pcall(function()
            local il = require(game:GetService("ReplicatedStorage").Modules.Utility.ItemLocks)
            if not il.IsLocked("Pets", id) then il.Set("Pets", id, true) end
        end)
        log("Quest", ok and ("Locked the Prismatic baby (" .. id .. ")") or ("Couldn't lock pet " .. id .. ": " .. tostring(err)), ok and "ok" or "warn")
    end
    function Q.bagPets()
        local out = {}
        local _, _, char = X.getMyRoot()
        for _, c in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
            for _, tl in ipairs(c and c:GetChildren() or {}) do
                if tl:IsA("Tool") and tl:GetAttribute("Pet") and tl:GetAttribute("PetId") then out[tl:GetAttribute("PetId")] = tl end
            end
        end
        return out
    end
    function Q.doBreed(q, t)
        local mods, pens = farmExtras.QF.petPens()
        if not mods then return false, "mods" end
        local pc, bc = Q.meta("PetConfig"), Q.meta("BreedConfig")
        local now = workspace:GetServerTimeNow()
        local function okPet(e)
            if type(e) ~= "table" or e.Kind ~= "Pet" or not e.Id then return false end
            local sp = tostring(e.Name or "")
            local info = pc and pc.Pets and pc.Pets[sp]
            if (info and info.Rarity == "Mythic") or e.Rarity == "Mythic" then return false end
            if mods.FieldData and mods.FieldData.Growth then
                local okG, g = pcall(mods.FieldData.Growth, e, now)
                if okG and tonumber(g) and g < 1 then return false end -- babies can't breed
            end
            if bc and bc.Resting then
                local okR, r = pcall(bc.Resting, e, now)
                if okR and r then return false end
            end
            return true
        end
        -- 1) a pen that already has two of a kind
        local pen, pair
        for _, p in ipairs(pens) do
            local by = {}
            for _, e in ipairs(p.entries) do
                if okPet(e) then
                    by[e.Name] = by[e.Name] or {}
                    table.insert(by[e.Name], e)
                    if #by[e.Name] >= 2 and not pair then pen, pair = p, {by[e.Name][1], by[e.Name][2]} end
                end
            end
        end
        if not pair then
            log("Quest", t.what .. ": no pen has two of the same animal (not Mythic, grown up, not resting)", "warn")
            return false, "nopair"
        end
        -- 2) the food you have the most of (Data.Crops)
        local food, count = nil, 0
        pcall(function()
            local crops = game:GetService("HttpService"):JSONDecode(player.Data.Crops.Value)
            for n, c in pairs(crops) do c = tonumber(c) or 0 if c > count then food, count = n, c end end
        end)
        if not food then log("Quest", t.what .. ": no crops to feed with", "warn") return false, "nofood" end
        local before = {}
        for _, p in ipairs(pens) do for _, e in ipairs(p.entries) do if type(e) == "table" and e.Id then before[e.Id] = true end end end
        for id in pairs(Q.bagPets()) do before[id] = true end
        Q.info.Text = "Breeding two " .. pair[1].Name .. " with " .. food .. "..."
        log("Quest", string.format("%s: feeding two %s in pen %d with %s (you have %d)", t.what, pair[1].Name, pen.index, food, count), "ok")
        if Q.inCave() then Q.leaveCave() end
        X.STP.tp(pen.floor.Position + Vector3.new(0, 3, 0))
        pcall(mods.Remote.Fire, "FeedPicked", pen.index, {pair[1].Id, pair[2].Id}, food, 1)
        -- wait for the baby (in the pen, or in the bag when the pen is full)
        local baby, babyPen, babyTool
        local t0 = os.clock()
        while not baby and os.clock() - t0 < (tonumber(bc and bc.LoveTime) or 30) + 20 do
            AIOHUB.wait(2)
            local _, pens2 = farmExtras.QF.petPens()
            for _, p in ipairs(pens2) do
                for _, e in ipairs(p.entries) do
                    if type(e) == "table" and e.Kind == "Pet" and e.Id and not before[e.Id] then baby, babyPen = e, p.index end
                end
            end
            for id, tl in pairs(Q.bagPets()) do
                if not before[id] then baby, babyTool = {Id = id, Name = tl.Name, Mutation = tl:GetAttribute("Mutation")}, tl end
            end
        end
        if not baby then
            log("Quest", t.what .. ": no baby yet (fed, they may need another try later)", "warn")
            return false, "wait"
        end
        if babyPen then pcall(mods.Remote.Fire, "PickUpPet", babyPen, baby.Id) AIOHUB.wait(0.8) end
        local mut = tostring(baby.Mutation or "")
        log("Quest", "Baby " .. (mut ~= "" and (mut .. " ") or "") .. tostring(baby.Name) .. " is in your bag", "ok")
        if mut:lower():find("prism") or mut:lower():find("rainbow") then
            Q.lockPet(baby.Id)
        else
            Q.sellBaby(baby)
        end
        return true
    end
    -- sell the baby at Eino: only with "allow sell" in Extra, and only that one pet
    function Q.sellBaby(baby)
        if not Q.pickBox.Text:lower():find("allow sell", 1, true) then
            log("Quest", "Baby kept: type 'allow sell' in Extra to let the hub sell babies", "info")
            return
        end
        local tl = Q.bagPets()[baby.Id]
        if not tl then return end
        local _, hum = X.getMyRoot()
        if hum then hum:EquipTool(tl) AIOHUB.wait(0.3) end
        Q.travel("Sell")
        local pr = Q.talkPrompt("Eino")
        if pr then Q.goTo(pr) end
        player:SetAttribute("OpenPanel", "SellPetsHeld")
        AIOHUB.wait(1.5)
        -- record the window; the button gets driven in the next update
        pcall(function()
            local sg = player.PlayerGui:FindFirstChild("SellGui", true)
            local names = {}
            for _, d in ipairs(sg and sg:GetDescendants() or {}) do
                if d:IsA("GuiButton") and FC.vis(d) then table.insert(names, FC.TR.path(d) .. " \"" .. FC.TR.textOf(d):sub(1, 24) .. "\"") end
                if #names > 30 then break end
            end
            log("Quest", "Sell window (pets): " .. table.concat(names, ", "), "info")
        end)
        player:SetAttribute("OpenPanel", nil)
        if hum then hum:UnequipTools() end
        log("Quest", "Baby " .. tostring(baby.Name) .. " left in your bag (pet selling isn't wired yet, see trace)", "warn")
    end

    -- ---------- SELL: Eino at the Sell Shop ----------
    function Q.doSell(q, t)
        local key = "t:" .. q.title .. ":" .. t.what
        if not Q.pickBox.Text:lower():find("allow sell", 1, true) then
            Q.cant[key] = true
            Q.tried[key] = os.clock() + 1800
            log("Quest", "Skipping '" .. t.what .. "': selling is off (type 'allow sell' in Extra to let quests sell)", "warn")
            return false
        end
        Q.info.Text = "Selling for " .. q.title .. ": " .. t.what
        local before = Q.taskState(q, t)
        Q.talk("Eino", {words = {"sell", "yes", "sure", "deal", "confirm", "okay"}})
        AIOHUB.wait(1)
        local st = Q.taskState(q, t)
        local moved = not st or st.done or (before and st.count ~= before.count)
        log("Quest", t.what .. ": " .. (st and st.count or "done") .. (moved and "" or " (Eino's sell choice not found, check the trace)"), moved and "ok" or "warn")
        return moved
    end
    -- ---------- OPEN A PRESENT: use a Christmas Gift from the bag ----------
    function Q.doOpenGift(q, t)
        local _, hum, char = X.getMyRoot()
        local bp = player:FindFirstChildOfClass("Backpack")
        local gift
        for _, c in ipairs({char, bp}) do
            for _, tl in ipairs(c and c:GetChildren() or {}) do
                if tl:IsA("Tool") and tl:GetAttribute("GiftBox") then
                    if not gift or tl.Name:lower():find("christmas", 1, true) then gift = tl end
                end
            end
        end
        if not gift then log("Quest", "Open a present: no gift in your bag", "warn") return false end
        if gift.Parent ~= char and hum then hum:EquipTool(gift) AIOHUB.wait(0.4) end
        for _ = 1, 3 do
            SH.swing(gift)
            AIOHUB.wait(1.2)
            local st = Q.taskState(q, t)
            if not st or st.done then break end
        end
        AIOHUB.wait(1)
        -- the game may show a gift window: note what's on screen for the trace
        pcall(function()
            local pg = player:FindFirstChildOfClass("PlayerGui")
            for _, path in ipairs({"OverlayGui.ReleaseGift", "GiftPickerGui.Page"}) do
                local g = FC.find(pg, path)
                if g and g.Visible then
                    local names = {}
                    for _, d in ipairs(g:GetDescendants()) do
                        if d:IsA("GuiButton") and d.Visible then table.insert(names, FC.TR.path(d)) end
                    end
                    log("Quest", "Gift window open: " .. path .. " buttons: " .. table.concat(names, ", "))
                end
            end
        end)
        if hum then hum:UnequipTools() end
        local st = Q.taskState(q, t)
        return not st or st.done
    end

    -- ---------- HELPERS (fishing / cooking / farm run until the task's counter is full) ----------
    function Q.meta(name)
        local ok, m = pcall(function()
            return require(game:GetService("ReplicatedStorage").Modules.Metadata[name])
        end)
        return ok and type(m) == "table" and m or nil
    end
    -- what an item is: "fish", "crop" or "food" (by the game's config tables)
    function Q.itemKind(item)
        local low = item:lower()
        local tries = {low, (low:gsub("ies$", "y")), (low:gsub("es$", "")), (low:gsub("s$", ""))}
        -- the game's lists are arrays of {Name = "Cranberry", ...} (or keyed by name): find the real name
        local function key(tbl, n)
            if type(tbl) ~= "table" then return nil end
            for k, v in pairs(tbl) do
                if type(k) == "string" and k:lower() == n then return k end
                if type(v) == "table" and type(v.Name) == "string" and v.Name:lower() == n then return v.Name end
            end
            return nil
        end
        local fish, crops, cook = Q.meta("FishingConfig"), Q.meta("CropConfig"), Q.meta("CookingConfig")
        for _, n in ipairs(tries) do
            local k = fish and key(fish.Fish, n)
            if k then return "fish", k end
            k = crops and key(crops.Crops, n)
            if k then return "crop", k end
            k = cook and key(cook.Recipes, n)
            if k then return "food", k end
        end
        return nil, item
    end
    -- ---------- MEALS FOR FRIENDS (Friends panel "Meal: ready!") ----------
    -- BondConfig.Friends[key] (NPC model attr "Dialogue"), last meal time in Data.Bonds (BondConfig.Decode).Meal[key],
    -- ready again after BondConfig.MealEvery. Hold a dish + "Here, have some food!".
    Q.RANK = {Common = 1, Uncommon = 2, Rare = 3, Epic = 4, Legendary = 5, Mythic = 6, Event = 6}
    function Q.mealReady(gift)
        gift = gift or "Meal"
        local bc = Q.meta("BondConfig")
        if not bc then return {} end
        local data = player:FindFirstChild("Data")
        local bv = data and data:FindFirstChild("Bonds")
        local okD, bonds = pcall(bc.Decode, bv and bv.Value)
        if not okD or type(bonds) ~= "table" then bonds = {} end
        local meals = type(bonds[gift]) == "table" and bonds[gift] or {}
        local every = tonumber(bc[gift .. "Every"]) or 21600
        local now = workspace:GetServerTimeNow()
        local out = {}
        local npcs = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("NPCs")
        for _, m in ipairs(npcs and npcs:GetChildren() or {}) do
            local key = m:GetAttribute("Dialogue")
            if type(key) == "string" and bc.Friends and bc.Friends[key] and (tonumber(meals[key]) or 0) + every <= now then
                for _, d in ipairs(m:GetDescendants()) do
                    if d:IsA("ProximityPrompt") and d.ActionText:lower():find("talk", 1, true) then
                        table.insert(out, {name = d.ObjectText, key = key})
                        break
                    end
                end
            end
        end
        return out
    end
    -- what's in the bag: name -> count
    function Q.bagCounts()
        local c = {}
        local _, _, char = X.getMyRoot()
        for _, holder in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
            for _, tl in ipairs(holder and holder:GetChildren() or {}) do
                if tl:IsA("Tool") then c[tl.Name] = (c[tl.Name] or 0) + (tonumber(tl:GetAttribute("Count")) or 1) end
            end
        end
        return c
    end
    -- the rarest dish already in the bag (never burnt ones)
    function Q.bestFood()
        local best, br
        local _, _, char = X.getMyRoot()
        for _, holder in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
            for _, tl in ipairs(holder and holder:GetChildren() or {}) do
                if tl:IsA("Tool") and tl:GetAttribute("ItemKind") == "Food" and not tl.Name:find("^Burnt ") then
                    local r = (Q.RANK[tostring(tl:GetAttribute("Rarity"))] or 0) + (tl.Name:find("^Golden ") and 0.5 or 0)
                    if not br or r > br then best, br = tl, r end
                end
            end
        end
        return best, br or 0
    end
    -- the rarest dish you can cook from what's in the bag; golden version first (golden goods)
    function Q.bestCookable(n)
        local cc = Q.meta("CookingConfig")
        if not cc then return nil end
        local bag = Q.bagCounts()
        local goldRarity = {}
        for _, g in pairs(cc.GoldenDishes or {}) do
            if type(g) == "table" and g.Name then goldRarity[g.Name] = g.Rarity end
        end
        Q.cookBad = Q.cookBad or {}
        local list = {}
        for _, r in pairs(cc.Recipes or {}) do
            if type(r) == "table" and r.Name and type(r.Needs) == "table" then
                local enough, golden = true, false
                for _, need in ipairs(r.Needs) do
                    local want = (tonumber(need.Count) or 1) * n
                    if (bag[need.Name] or 0) < want then enough = false end
                    if (bag["Golden " .. tostring(need.Name)] or 0) >= want then golden = true end
                end
                if enough then
                    if golden and r.GoldenDish and not Q.cookBad[r.GoldenDish] then
                        table.insert(list, {name = r.GoldenDish, rank = (Q.RANK[goldRarity[r.GoldenDish] or r.Rarity] or 0) + 0.5})
                    end
                    if not Q.cookBad[r.Name] then table.insert(list, {name = r.Name, rank = Q.RANK[r.Rarity] or 0}) end
                end
            end
        end
        table.sort(list, function(a, b) return a.rank > b.rank end)
        return list
    end
    -- cook n of one dish at Florencia's stove; true if they came out
    function Q.cookDish(name, n)
        local function made() local b = Q.bagCounts() return (b[name] or 0) + (name:find("^Golden ") and 0 or (b["Golden " .. name] or 0)) end
        local before = made()
        FC.cookFail = nil
        FC.recipeBox.Text = name
        FC.dishBox.Text = tostring(n)
        if Q.inCave() then Q.leaveCave() end
        Q.travel("Cooking")
        if not FC.cooking then FC.toggleCook() end
        local t0 = os.clock()
        while FC.cooking and not FC.cookFail and os.clock() - t0 < 25 * n + 30 do AIOHUB.wait(1) end
        if FC.cooking then FC.toggleCook() end
        AIOHUB.wait(0.5)
        pcall(FC.closeResult)
        return made() > before
    end
    -- "Present: Would love one!": hold a Christmas Gift and pick "Here, this is for you!"
    -- friends on the island: {name, key, info = BondConfig.Friends[key]}
    function Q.friendList()
        local bc = Q.meta("BondConfig")
        local out = {}
        local npcs = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("NPCs")
        for _, m in ipairs(npcs and npcs:GetChildren() or {}) do
            local key = m:GetAttribute("Dialogue")
            if type(key) == "string" and bc and bc.Friends and bc.Friends[key] then
                for _, d in ipairs(m:GetDescendants()) do
                    if d:IsA("ProximityPrompt") and d.ActionText:lower():find("talk", 1, true) then
                        table.insert(out, {name = d.ObjectText, key = key, info = bc.Friends[key]})
                        break
                    end
                end
            end
        end
        return out
    end
    -- "Present: Would love one!": hold something they love (else like) and pick "Here, this is for you!"
    function Q.likedGift(info)
        if type(info) ~= "table" then return nil end
        local bag = {}
        local _, _, char = X.getMyRoot()
        for _, c in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
            for _, tl in ipairs(c and c:GetChildren() or {}) do
                if tl:IsA("Tool") and not tl:GetAttribute("Pet") then bag[tl.Name] = bag[tl.Name] or tl end
            end
        end
        for _, list in ipairs({info.Loves or {}, info.Likes or {}}) do
            for _, n in pairs(list) do
                -- the plain one first (keep golden ones), then golden
                local tl = bag[tostring(n)] or bag["Golden " .. tostring(n)]
                if tl then return tl, list == info.Loves and "loves" or "likes" end
            end
        end
        return nil
    end
    function Q.givePresents()
        local given = 0
        local byKey = {}
        for _, f in ipairs(Q.friendList()) do byKey[f.key] = f end
        Q.giftWarned = Q.giftWarned or {}
        for _, f in ipairs(Q.mealReady("Present")) do
            if not (Q.on or Q.manual) then break end
            local info = byKey[f.key] and byKey[f.key].info
            local gift, why = Q.likedGift(info)
            if not gift then
                if (Q.giftWarned[f.key] or 0) < os.clock() then
                    Q.giftWarned[f.key] = os.clock() + 1800
                    local wants = {}
                    for _, n in pairs((info and info.Loves) or {}) do table.insert(wants, tostring(n)) end
                    for _, n in pairs((info and info.Likes) or {}) do table.insert(wants, tostring(n)) end
                    log("Quest", "Present ready for " .. f.name .. ", but nothing they like in your bag (" .. table.concat(wants, ", ") .. ")", "warn")
                end
            else
                Q.info.Text = "Giving " .. gift.Name .. " to " .. f.name .. "..."
                local picked = Q.talk(f.name, {words = {"this is for you"}, keepTool = true, equip = gift})
                if picked and picked:lower():find("for you", 1, true) then
                    log("Quest", "Gave " .. gift.Name .. " to " .. f.name .. " (" .. why .. " it)", "ok")
                    given = given + 1
                end
            end
        end
        given = given + (Q.giveXmas() or 0)
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        return given
    end
    -- Christmas Gift / Golden Gift: each friend takes ONE of each per Christmas. Remembered per year in
    -- TempusAeternum/XmasGifts.json so it never offers twice.
    Q.XMAS_FILE = "TempusAeternum/XmasGifts.json"
    function Q.xmasLoad()
        if Q.xmas then return Q.xmas end
        Q.xmas = {}
        pcall(function()
            if isfile and isfile(Q.XMAS_FILE) then Q.xmas = game:GetService("HttpService"):JSONDecode(readfile(Q.XMAS_FILE)) or {} end
        end)
        return Q.xmas
    end
    function Q.xmasMark(year, key, gift)
        local x = Q.xmasLoad()
        x[year] = x[year] or {}
        x[year][key .. "|" .. gift] = os.time()
        pcall(function()
            if makefolder and not (isfolder and isfolder("TempusAeternum")) then makefolder("TempusAeternum") end
            writefile(Q.XMAS_FILE, game:GetService("HttpService"):JSONEncode(x))
        end)
    end
    function Q.giveXmas()
        local d = os.date("*t")
        if not (d.month == 12 or (d.month == 1 and d.day <= 10)) then return 0 end -- Christmas season only
        local year = tostring(d.month == 1 and d.year - 1 or d.year)
        local x = Q.xmasLoad()
        local done = x[year] or {}
        local given = 0
        for _, giftName in ipairs({"Christmas Gift", "Golden Gift"}) do
            for _, f in ipairs(Q.friendList()) do
                if not (Q.on or Q.manual) then return given end
                if not done[f.key .. "|" .. giftName] then
                    local tool
                    local _, _, char = X.getMyRoot()
                    for _, c in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
                        for _, tl in ipairs(c and c:GetChildren() or {}) do
                            if tl:IsA("Tool") and tl.Name == giftName then tool = tl end
                        end
                    end
                    if not tool then break end -- none of this kind left
                    Q.info.Text = "Giving a " .. giftName .. " to " .. f.name .. "..."
                    local picked = Q.talk(f.name, {words = {"for you", "merry", "this is for you"}, keepTool = true, equip = tool})
                    -- given, or they didn't ask (already got one this year): either way, don't offer again
                    Q.xmasMark(year, f.key, giftName)
                    done = Q.xmasLoad()[year] or {}
                    if picked and picked:lower():find("for you", 1, true) then
                        given = given + 1
                        log("Quest", "Gave a " .. giftName .. " to " .. f.name .. " (once per Christmas)", "ok")
                    else
                        log("Quest", f.name .. " didn't take a " .. giftName .. " (already has one this year?)", "info")
                    end
                end
            end
        end
        return given
    end
    function Q.giveMeals()
        local gp = Q.givePresents()
        local ready = Q.mealReady()
        if #ready == 0 then return gp end
        local food, rank = Q.bestFood()
        -- cook something rarer when the bag only has plain food (Mythic golden dishes first)
        local cands = Q.bestCookable(#ready) or {}
        if cands[1] and cands[1].rank > rank then
            for i = 1, math.min(3, #cands) do
                local c = cands[i]
                if c.rank <= rank then break end
                Q.info.Text = "Cooking " .. c.name .. " for " .. #ready .. " friend(s)..."
                log("Quest", "Meals ready for " .. #ready .. " friend(s): cooking " .. c.name, "ok")
                if Q.cookDish(c.name, #ready) then break end
                Q.cookBad[c.name] = true -- locked / couldn't make it: try the next one
                log("Quest", "Couldn't cook " .. c.name .. ", trying the next dish", "warn")
            end
            food, rank = Q.bestFood()
        end
        if not food then log("Quest", "Meals ready, but no dish to give (cook something first)", "warn") return 0 end
        local given = 0
        for _, f in ipairs(ready) do
            if not (Q.on or Q.manual) then break end
            local dish = Q.bestFood()
            if not dish then break end
            Q.info.Text = "Giving " .. dish.Name .. " to " .. f.name .. "..."
            local dishName = dish.Name
            Q.talk(f.name, {words = {"have some food", "this is for you"}, keepTool = true, equip = dish})
            log("Quest", "Gave " .. dishName .. " to " .. f.name, "ok")
            given = given + 1
        end
        local _, hum = X.getMyRoot()
        if hum then hum:UnequipTools() end
        return given
    end

    -- ---------- ANIMAL PRODUCE: put the right animal in a pen, let it drop, take it back ----------
    -- ProduceConfig.Items: {Name="Scute", From="Turtle"}, {Name="Golden Scute", From="Turtle", Mutation="Blessed"}
    Q.penPets = Q.penPets or {} -- pets the hub placed: {id, pen, name, quest, task}
    function Q.produceSource(item)
        local cfg = Q.meta("ProduceConfig")
        local low = item:lower()
        local tries = {low, (low:gsub("ies$", "y")), (low:gsub("es$", "")), (low:gsub("s$", ""))}
        for _, e in pairs(cfg and cfg.Items or {}) do
            if type(e) == "table" and type(e.Name) == "string" and e.From then
                for _, n in ipairs(tries) do
                    if e.Name:lower() == n then return e.From, e.Mutation, e.Name, tonumber(e.Every) end
                end
            end
        end
        return nil
    end
    -- a pet of that kind in your bag (tool Name = species, attr Mutation = "Blessed" or none)
    function Q.petTool(species, mutation)
        local _, _, char = X.getMyRoot()
        for _, c in ipairs({char, player:FindFirstChildOfClass("Backpack")}) do
            for _, tl in ipairs(c and c:GetChildren() or {}) do
                if tl:IsA("Tool") and tl:GetAttribute("Pet") and tl.Name:lower() == species:lower()
                    and (tl:GetAttribute("Mutation") or nil) == (mutation or nil) then return tl end
            end
        end
        return nil
    end
    -- is one already standing in a pen? (the pen's world model under Visuals.PenView)
    function Q.petInPen(species, mutation)
        local _, pens = farmExtras.QF.petPens()
        for _, pen in ipairs(pens) do
            for _, e in ipairs(pen.entries) do
                if type(e) == "table" and e.Kind == "Pet" then
                    local nm = tostring(e.Name or e.Pet or e.Species or ""):lower()
                    if nm == species:lower() and (e.Mutation or nil) == (mutation or nil) then return pen, e end
                end
            end
        end
        return nil
    end
    function Q.doProduce(q, t, item)
        local species, mutation, real, every = Q.produceSource(item)
        if not species then return false, "unknown" end
        local label = (mutation and (mutation .. " ") or "") .. species
        local key = "t:" .. q.title .. ":" .. t.what
        -- one is already lying in a pen: pick it up
        local lying = Q.dropCount(real)
        if lying > 0 then
            Q.goFarm()
            pcall(farmExtras.collectPets)
            AIOHUB.wait(1)
            if Q.dropCount(real) < lying then
                log("Quest", t.what .. ": picked up " .. real .. " from your pens", "ok")
                return true
            end
        end
        -- already placed by us, or by you: just wait for drops
        for _, pp in pairs(Q.penPets) do
            if pp.key == key then return false, "wait" end
        end
        if Q.petInPen(species, mutation) then
            log("Quest", t.what .. ": a " .. label .. " is already in a pen, waiting for its " .. real, "info")
            return false, "wait"
        end
        local tool = Q.petTool(species, mutation)
        if not tool then
            Q.tried[key] = os.clock() + 600
            log("Quest", t.what .. ": no " .. label .. " in your bag (it makes " .. real .. ")", "warn")
            return false, "nopet"
        end
        local mods, pens = farmExtras.QF.petPens()
        local cap = mods and tonumber(mods.FarmConfig.PenCapacity) or 10
        local pen
        for _, p in ipairs(pens) do if #p.entries < cap then pen = p break end end
        if not pen then
            Q.tried[key] = os.clock() + 300
            log("Quest", t.what .. ": every pen is full (" .. cap .. "/" .. cap .. "), no room for the " .. label, "warn")
            return false, "full"
        end
        if Q.inCave() then Q.leaveCave() end
        -- a free spot on the pen floor (local x/z, like the game's placer)
        local taken = {}
        for _, e in ipairs(pen.entries) do
            if type(e) == "table" and e.X and e.Z then table.insert(taken, Vector2.new(e.X, e.Z)) end
        end
        local spot
        local x = -pen.area.X + 1.5
        while not spot and x <= pen.area.X - 1.5 do
            local z = -pen.area.Y + 1.5
            while not spot and z <= pen.area.Y - 1.5 do
                local ok = true
                for _, tk in ipairs(taken) do if (tk - Vector2.new(x, z)).Magnitude < 3.5 then ok = false break end end
                if ok then spot = Vector2.new(x, z) end
                z = z + 3.5
            end
            x = x + 3.5
        end
        spot = spot or Vector2.new(0, 0)
        local id = tool:GetAttribute("PetId")
        local _, hum = X.getMyRoot()
        X.STP.tp(pen.floor:PointToWorldSpace(Vector3.new(spot.X, 0, spot.Y)) + Vector3.new(0, 0, 4))
        if hum and tool.Parent ~= player.Character then hum:EquipTool(tool) AIOHUB.wait(0.4) end
        local before = #pen.entries
        pcall(mods.Remote.Fire, "PlacePet", pen.index, spot.X, spot.Y)
        AIOHUB.wait(1)
        local _, pens2 = farmExtras.QF.petPens()
        local now = before
        for _, p in ipairs(pens2) do if p.index == pen.index then now = #p.entries end end
        if hum then hum:UnequipTools() end
        if now <= before then
            Q.tried[key] = os.clock() + 300
            log("Quest", t.what .. ": couldn't place the " .. label .. " in pen " .. pen.index, "warn")
            return false, "place"
        end
        table.insert(Q.penPets, {id = id, pen = pen.index, name = label, key = key, quest = q.title, task = t.what})
        Q.tried[key] = os.clock() + 60
        log("Quest", string.format("%s: put a %s in pen %d (drops %s every ~%ds), doing other quests meanwhile", t.what, label, pen.index, real, every or 0), "ok")
        return true
    end
    -- the task is done (or gone): animals the hub put out go back in your bag
    function Q.returnPets(quests)
        if #Q.penPets == 0 then return end
        local open = {}
        for _, q in ipairs(quests) do
            for _, t in ipairs(q.tasks) do
                if not t.done and not q.complete then open["t:" .. q.title .. ":" .. t.what] = true end
            end
        end
        local mods = farmExtras.QF.petPens()
        for i = #Q.penPets, 1, -1 do
            local pp = Q.penPets[i]
            if not open[pp.key] and mods then
                pcall(mods.Remote.Fire, "PickUpPet", pp.pen, pp.id)
                AIOHUB.wait(0.5)
                log("Quest", pp.task .. " done: " .. pp.name .. " back in your bag", "ok")
                table.remove(Q.penPets, i)
            end
        end
    end
    -- pet produce (Scute, Duck Egg, Milk...): a bag tool with Produce=true, or in ProduceConfig
    function Q.isProduce(item)
        local low = item:lower()
        local tries = {low, (low:gsub("ies$", "y")), (low:gsub("es$", "")), (low:gsub("s$", ""))}
        local bp = player:FindFirstChildOfClass("Backpack")
        for _, tl in ipairs(bp and bp:GetChildren() or {}) do
            for _, n in ipairs(tries) do
                if tl.Name:lower() == n and tl:GetAttribute("Produce") then return true end
            end
        end
        local cfg = Q.meta("ProduceConfig")
        local found = false
        local function walk(tb, depth)
            if found or depth > 3 or type(tb) ~= "table" then return end
            for k, v in pairs(tb) do
                local nm = type(k) == "string" and k or (type(v) == "table" and v.Name) or (type(v) == "string" and v)
                if type(nm) == "string" then
                    for _, n in ipairs(tries) do if nm:lower() == n then found = true return end end
                end
                walk(v, depth + 1)
            end
        end
        walk(cfg, 0)
        return found
    end
    function Q.stopHelper()
        local h = Q.helper
        if not h then return end
        Q.helper = nil
        if h.kind == "fish" and FC.fishing then FC.toggleFish() end
        if h.kind == "cook" then
            if FC.cooking then FC.toggleCook() end
            AIOHUB.wait(0.5)
            FC.closeResult()
        end
        if h.kind == "farm" then
            if farming then stopFarm() end
            -- put the farm settings back the way they were
            if h.savedCrops then farmExtras.cropBox.Text = h.savedCrops end
            if h.savedSame ~= nil then farmExtras.SAME.on = h.savedSame farmExtras.updateButtons() end
        end
        log("Quest", "Helper " .. h.kind .. " stopped (" .. h.task .. ")", "ok")
    end
    function Q.startHelper(kind, q, t, extra)
        if Q.helper then return true end
        if kind == "fish" then
            if Q.inCave() then Q.leaveCave() end -- fishing teleports to the sea by the Port itself
            if not FC.fishing then FC.toggleFish() end
        elseif kind == "cook" then
            FC.cookFail = nil
            if extra then FC.recipeBox.Text = extra end
            if t.left > 0 then FC.dishBox.Text = tostring(t.left) end
            if not Q.inCave() or Q.leaveCave() then Q.travel("Cooking") end
            if not FC.cooking then FC.toggleCook() end
        elseif kind == "farm" then
            if Q.inCave() then Q.leaveCave() end
            if not (extra and extra ~= "") then
                -- "any crop": the normal farm does it
                if not farming then startFarm() end
                Q.helper = {kind = kind, quest = q.title, task = t.what, since = os.clock()}
                log("Quest", "Farming (any crop) for " .. q.title, "ok")
                return true
            end
            -- one crop only: never runs the normal farm, never touches other crops
            if farming then stopFarm() AIOHUB.wait(0.5) end
            local h = {kind = "qfarm", quest = q.title, task = t.what, since = os.clock()}
            Q.helper = h
            local want = extra:lower()
            local planting = t.what:lower():match("^%s*plant") ~= nil
            log("Quest", "Growing only " .. extra .. " for " .. q.title .. " (" .. t.what .. ")", "ok")
            AIOHUB.spawn(function()
                local warned = false
                while Q.helper == h do
                    local ok, err = pcall(function()
                        local mods, pens = farmExtras.QF.pens()
                        if not mods or #pens == 0 then error("your gardens weren't found") end
                        local tiles = farmExtras.QF.tiles(mods, pens)
                        local mine, empty = {}, {}
                        for _, tl in ipairs(tiles) do
                            if tl.name and tl.name:lower() == want then table.insert(mine, tl)
                            elseif not tl.name then table.insert(empty, tl) end
                        end
                        -- 1) harvest the ones that are grown
                        local cut = {}
                        if not planting then
                            for _, tl in ipairs(mine) do
                                if Q.helper ~= h then return end
                                if tl.ready and farmExtras.QF.harvest(tl) then table.insert(cut, tl) end
                            end
                        end
                        -- 2) replant that seed on the same tiles, and on empty tiles if we have too few
                        local left = t.left or 1
                        if planting then
                            local st = Q.taskState(q, t) -- count now, not when the helper started
                            if not st or st.done then return end
                            left = st.left or left
                        end
                        local need = math.max(1, math.min(left, 8))
                        local plant = {}
                        for _, tl in ipairs(cut) do table.insert(plant, tl) end
                        local growing = #mine - #cut
                        for _, tl in ipairs(empty) do
                            if planting then
                                if #plant >= need then break end
                            elseif growing + #plant >= need then break end
                            table.insert(plant, tl)
                        end
                        -- 3) no room: harvest just enough grown crops of other kinds to free tiles
                        local short = planting and (need - #plant) or (need - growing - #plant)
                        local seed = farmExtras.SAME.hasSeed(extra)
                        if short > 0 and (planting or (#mine == 0 and seed)) then
                            h.noFree = h.noFree or {}
                            local freed, names = 0, {}
                            for _, tl in ipairs(tiles) do
                                if freed >= short or Q.helper ~= h then break end
                                local nm = tl.name and tl.name:lower()
                                -- no seed left: only that crop itself (harvesting it can give seeds back)
                                if nm and tl.ready and tl.kind ~= "Sprinkler" and not h.noFree[nm] and (nm == want or seed)
                                    and (planting or nm ~= want) and farmExtras.QF.harvest(tl) then
                                    freed = freed + 1
                                    names[tl.pen.index .. ":" .. tl.cell] = nm
                                end
                            end
                            if freed > 0 then
                                log("Quest", string.format("Gardens full: harvested %d crop(s) to make room for %s", freed, extra))
                                AIOHUB.wait(0.5)
                                -- only tiles that are really empty now (crops that grow back keep their tile)
                                for _, tl in ipairs(farmExtras.QF.tiles(mods, pens)) do
                                    local nm = names[tl.pen.index .. ":" .. tl.cell]
                                    if nm and not tl.name then table.insert(plant, tl)
                                    elseif nm then h.noFree[nm] = true end
                                end
                            elseif not seed and #plant == 0 and planting then
                                log("Quest", t.what .. ": no " .. extra .. " Seed left and none grown to harvest, doing other quests", "warn")
                                local key = "t:" .. q.title .. ":" .. t.what
                                Q.tried[key] = os.clock() + 1200
                                Q.cant[key] = true
                                Q.stopHelper()
                                return
                            elseif planting and not warned then
                                log("Quest", "Gardens full and nothing grown to clear for " .. extra .. ", waiting", "info")
                                warned = true
                            end
                        end
                        if #plant > 0 and Q.helper == h then
                            AIOHUB.wait(0.5)
                            local n, why = farmExtras.QF.plant(mods, extra, plant)
                            if planting then AIOHUB.wait(1.5) end -- let the quest count catch up
                            if why then
                                if not warned then log("Quest", "Can't plant " .. extra .. ": " .. why, "warn") warned = true end
                            else
                                log("Quest", string.format("%s: harvested %d, planted %d", extra, #cut, n))
                            end
                        elseif #mine == 0 and #empty == 0 and not warned then
                            log("Quest", "No empty tile for " .. extra .. " (gardens full, nothing grown yet), waiting", "warn")
                            warned = true
                        end
                    end)
                    if not ok then log("Quest", "Crop helper: " .. tostring(err), "err") end
                    AIOHUB.wait(3)
                end
            end)
            return true
        else
            return false
        end
        Q.helper = {kind = kind, quest = q.title, task = t.what, since = os.clock()}
        log("Quest", "Started " .. kind .. " for " .. q.title .. ": " .. t.what, "ok")
        return true
    end
    -- watches the quest panel and stops the helper once its task is done
    AIOHUB.spawn(function()
        while true do
            AIOHUB.wait(3)
            local h = Q.helper
            if h then
                local still, count = false, nil
                pcall(function()
                    for _, q in ipairs(Q.read()) do
                        if q.title == h.quest then
                            for _, t in ipairs(q.tasks) do
                                if t.what == h.task and not t.done then still, count = true, t.count end
                            end
                        end
                    end
                end)
                if count ~= h.count then h.count, h.moved = count, os.clock() end
                -- the recipe is locked / not learned: give up on it (doesn't hold up new quests)
                if h.kind == "cook" and FC.cookFail then
                    local key = "t:" .. h.quest .. ":" .. h.task
                    Q.tried[key] = os.clock() + 1800
                    Q.cant[key] = true
                    log("Quest", "Can't cook for " .. h.task .. ": " .. FC.cookFail, "warn")
                    FC.cookFail = nil
                    still = false
                end
                -- fetching an ingredient: done once it's in the bag (then the cook task runs again)
                if h.untilItem then
                    local c = Q.bagCounts()[h.untilItem] or 0
                    if c ~= h.lastC then h.lastC, h.moved = c, os.clock() end
                    if c >= h.untilCount then
                        log("Quest", "Got " .. h.untilItem .. " (" .. c .. "), back to " .. h.task, "ok")
                        Q.tried["t:" .. h.quest .. ":" .. h.task] = 0
                        still = false
                    end
                end
                -- cooking stopped on "Need N more X": go get X first
                if h.kind == "cook" and not h.untilItem and FC.cookNeed and FC.cookNeed.at > h.since then
                    log("Quest", "Cooking needs " .. FC.cookNeed.n .. " more " .. FC.cookNeed.name .. ", getting it", "info")
                    Q.tried["t:" .. h.quest .. ":" .. h.task] = os.clock() + 3
                    still = false
                end
                local stuck = os.clock() - (h.moved or h.since) > (h.untilItem and 900 or 300)
                if stuck then
                    -- no progress in 5 min (missing ingredients, wrong spot...): try again later
                    Q.tried["t:" .. h.quest .. ":" .. h.task] = os.clock() + 900
                    log("Quest", "No progress on " .. h.task .. " for 5 min, moving on", "warn")
                end
                -- gone from the panel / done / stuck / running over 20 min: stop
                if not still or stuck or os.clock() - h.since > (h.untilItem and 2400 or 1200) or not (Q.on and Q.workOn) then Q.stopHelper() end
            end
        end
    end)

    -- pick the first unfinished task we know how to do and do it
    function Q.work(quests)
        if Q.helper then return false end
        quests = Q.SV.order(quests)
        for _, q in ipairs(quests) do
            if not q.complete then
                for _, t in ipairs(q.tasks) do
                    local key = "t:" .. q.title .. ":" .. t.what
                    if not t.done and (Q.tried[key] or 0) < os.clock() then
                        Q.SV.current, Q.SV.currentSince = key, os.clock()
                        local w = t.what:lower()
                        local verb, rest = w:match("^%s*(%a+)%s+%d*%s*(.-)%s*$")
                        local ok, how = false, nil
                        if verb == "defeat" then
                            how = "fight"
                            ok = Q.doDefeat(q, t)
                        elseif verb == "sell" then
                            how = "sell"
                            ok = Q.doSell(q, t)
                        elseif verb == "open" and (w:find("present", 1, true) or w:find("gift", 1, true)) then
                            how = "gift"
                            ok = Q.doOpenGift(q, t)
                        elseif verb == "break" or verb == "mine" then
                            how = "chop"
                            local item = t.what:match("^%s*%a+%s+%d+%s+(.-)%s*$") or rest or ""
                            local li = item:lower()
                            local rk, rcave = nil, nil
                            if li == "ore" or li == "ores" or li == "rock" or li == "rocks" or li:find("^any") or li == "" then
                                -- "Mine 40 ore": go to the mines and mine everything there
                                rk, rcave = "any", true
                            elseif Q.oreTier(item) then
                                -- "Mine 15 Epic+ ore": best odds are in the deep mine
                                rk, rcave = "ore:" .. li, true
                                Q.goCave(Q.oreTier(item) >= 4)
                                AIOHUB.wait(2)
                            else
                                local oi = Q.oreInfo(item)
                                if oi and not Q.rockKind(item) then
                                    -- "Mine 3 Diamonds": rocks that drop it; Epic+ ores -> the deep mine (elevator)
                                    rk, rcave = "ore:" .. tostring(oi.Name):lower(), true
                                    local deep = (Q.RANK[tostring(oi.Rarity)] or 0) >= 4
                                    if not deep then
                                        Q.goCave(false)
                                        AIOHUB.wait(1.5)
                                        local r, near = X.getMyRoot(), 0
                                        for _, e in ipairs(Q.rocks(rk)) do
                                            if r and (e.cf.Position - r.Position).Magnitude < 600 then near = near + 1 end
                                        end
                                        deep = near == 0
                                    end
                                    if deep then
                                        log("Quest", t.what .. ": " .. tostring(oi.Rarity) .. " ore, going down the elevator", "info")
                                        Q.goCave(true)
                                        AIOHUB.wait(2)
                                    end
                                else rk, rcave = Q.rockKind(item) end
                            end
                            if not rk and not Q.inCave() then
                                -- cave rocks only load inside the cave: go look there
                                if Q.goCave(false) then AIOHUB.wait(2) rk, rcave = Q.rockKind(item) end
                            end
                            if rk then ok = Q.doChop(q, t, rk ~= "any" and rk or nil, rcave, true)
                            else how = nil log("Quest", "Couldn't find rocks called '" .. item .. "'", "warn") end
                        elseif verb == "pick" and w:find("present", 1, true) then
                            -- Santa's presents: the Gifts feature picks them up when he flies over
                            how = "gifts"
                            Q.cant[key] = true
                            Q.tried[key] = os.clock() + 600
                            log("Quest", t.what .. ": picked up when Santa flies over (Gifts: on), waiting", "info")
                        elseif verb == "collect" and (w:find("produce", 1, true) or w:find("egg", 1, true) or w:find("milk", 1, true)) then
                            -- drops can only be collected at the farm: go there and collect
                            how = "pets"
                            ok = Q.doCollectProduce(q, t)
                        elseif verb == "feed" and (w:find("pet", 1, true) or w:find("animal", 1, true)) then
                            how = "pets"
                            ok = Q.doFeedPets(q, t)
                        elseif verb == "craft" then
                            how = "craft"
                            ok = Q.doCraft(q, t, rest or "")
                            if not ok then Q.cant[key] = true end
                        elseif verb == "visit" then
                            how = "visit"
                            local place = (rest or ""):gsub("^the%s+", "")
                            if place:lower():find("cave", 1, true) then ok = Q.inCave() or Q.goCave(false)
                            else ok = Q.travel(place:gsub("^%l", string.upper)) end
                            AIOHUB.wait(2)
                        elseif verb == "buy" and (w:find("market", 1, true) or w:find("nicole", 1, true)) then
                            how = "buy"
                            ok = Q.doBuyMarket(q, t)
                        elseif verb == "eat" then
                            how = "eat"
                            ok = Q.doEat(q, t)
                        elseif verb == "repair" then
                            how = "repair"
                            ok = Q.doRepair(q, t)
                        elseif verb == "breed" then
                            how = "breed"
                            local bred, why = Q.doBreed(q, t)
                            ok = bred
                            if why == "nopair" or why == "nofood" then Q.cant[key] = true end
                        elseif verb == "chop" then
                            how = "chop"
                            ok = Q.doChop(q, t)
                        elseif verb == "catch" then
                            how = "fish"
                            ok = Q.startHelper("fish", q, t)
                        elseif verb == "cook" then
                            how = "cook"
                            -- "Cook Snowman Cocoa" / "Cook 3 Snowman Cocoas"
                            local dish = t.what:match("^%s*%a+%s+%d+%s+(.-)%s*$") or t.what:match("^%s*%a+%s+(.-)%s*$")
                            -- drop "plates of" / "bowls of" / "a" ..., then use the game's recipe name
                            dish = (dish or ""):gsub("^%a+%s+of%s+", ""):gsub("^an?%s+", "")
                            local fk, fname = Q.itemKind(dish)
                            if fk == "food" then dish = fname end
                            -- quests only take the plain dish: cook it with plain ingredients
                            FC.noGold = FC.noGold or {}
                            FC.noGold[dish:lower()] = true
                            local miss, short, nk = Q.missingFor(dish, math.max(1, t.left or 1), true)
                            if miss then ok = Q.fetchItem(q, t, miss, short, nk)
                            else ok = Q.startHelper("cook", q, t, dish) end
                        elseif verb == "harvest" or verb == "plant" then
                            how = "farm"
                            -- "Harvest 5 Cranberries" -> Cranberry (the game's crop name)
                            local crop = (rest or ""):gsub("%s+seeds?$", "")
                            if crop:find("any", 1, true) then crop = "any" end
                            local kind, base = Q.itemKind(crop)
                            local name = kind == "crop" and base or nil
                            local anyCrop = crop == "any" or crop == "crop" or crop == "crops" or crop == "seed" or crop == "seeds"
                            if anyCrop then name = nil end
                            if name or anyCrop then
                                ok = Q.startHelper("farm", q, t, name)
                            else
                                -- don't farm whatever is in the Crops box for a crop we couldn't name
                                log("Quest", "Couldn't match '" .. crop .. "' to a crop, skipping " .. t.what, "warn")
                            end
                        elseif verb == "bring" or verb == "have" or verb == "get" then
                            local item = t.what:match("^%s*%a+%s+%a*%s*%d+%s+(.-)%s*$") or rest or ""
                            local kind, base = Q.itemKind(item)
                            local tk, tcave = nil, nil
                            if not kind and (Q.produceSource(item) or Q.isProduce(item)) then
                                kind, how = "produce", "pets"
                                local placed, why = Q.doProduce(q, t, item)
                                ok = placed
                                -- no such animal / no room: don't hold up other quests over it
                                if not placed and why ~= "place" and why ~= "wait" then Q.cant[key] = true end
                            end
                            if not kind then
                                local oi = Q.oreInfo(item)
                                if oi then
                                    kind, how = "ore", "chop"
                                    local itemName = tostring(oi.Item or oi.Name)
                                    ok = Q.mineFor(itemName, "Ore", Q.matCount(itemName, "Ore") + math.max(1, t.left or 1), 600)
                                end
                            end
                            if not kind then tk, tcave = Q.treeKind(item) end
                            if tk then
                                kind, how = "tree", "chop"
                                ok = Q.doChop(q, t, tk, tcave)
                            end
                            how = (kind == "ore" and "chop") or kind or "?"
                            if kind == "fish" then ok = Q.startHelper("fish", q, t)
                            elseif kind == "crop" then ok = Q.startHelper("farm", q, t, base)
                            elseif kind == "food" then
                                FC.noGold = FC.noGold or {}
                                FC.noGold[base:lower()] = true
                                local miss, short, nk = Q.missingFor(base, math.max(1, t.left or 1), true)
                                if miss then ok = Q.fetchItem(q, t, miss, short, nk)
                                else ok = Q.startHelper("cook", q, t, base) end
                            end
                        end
                        if ok then return true end
                        -- can't do this one (yet): don't retry for a while
                        Q.tried[key] = math.max(Q.tried[key] or 0, os.clock() + (how == "fight" and 90 or how == "chop" and 20 or how and 300 or 1800))
                        if not how or how == "?" then
                            Q.cant[key] = true -- doesn't hold up taking new quests
                            log("Quest", "Can't auto-do: " .. t.what .. " (" .. q.giver .. ")", "warn")
                        end
                    end
                end
            end
        end
        return false
    end

    -- finished quests not handed in yet
    function Q.readyList(quests)
        local out = {}
        for _, q in ipairs(quests) do
            if q.complete and (Q.tried["in:" .. q.title] or 0) < os.clock() then table.insert(out, q) end
        end
        return out
    end
    -- unfinished tasks we know how to do (ones we can't auto-do don't count)
    function Q.pending(quests)
        local n = 0
        for _, q in ipairs(quests) do
            if not q.complete then
                for _, t in ipairs(q.tasks) do
                    -- only tasks it can work on right now hold up new quests; ones waiting on
                    -- something (monster respawns, animal drops) or that it can't do don't, so it
                    -- takes side/bond/board quests meanwhile and comes back to them
                    local key = "t:" .. q.title .. ":" .. t.what
                    if not t.done and not Q.cant[key] and (Q.tried[key] or 0) < os.clock() then n = n + 1 end
                end
            end
        end
        return n
    end

    function Q.pass()
        if Q.busy then return end
        Q.busy = true
        local quests = Q.read()
        Q.show(quests)
        pcall(Q.returnPets, quests)
        -- a helper (fishing/cooking/farm) is working on a task: leave the character alone
        -- unless something is ready to hand in (the loop stops the helper first then)
        if Q.helper then
            Q.info.Text = string.format("%s  %s for %s: %s", os.date("%H:%M:%S"), Q.helper.kind, Q.helper.quest, Q.helper.task)
            Q.busy = false
            return
        end
        local did = 0
        -- 1) hand in everything that's finished first
        for _, q in ipairs(Q.readyList(quests)) do
            if not (Q.on or Q.manual) then break end
            Q.info.Text = "Handing in " .. q.title .. " to " .. q.giver .. "..."
            Q.talk(q.giver, {})
            Q.tried["in:" .. q.title] = os.clock() + 60
            did = did + 1
        end
        for _, name in ipairs(Q.words(Q.npcBox)) do
            if not (Q.on or Q.manual) then break end
            local pretty = name:gsub("^%l", string.upper)
            if Q.mark(pretty) == "ready" and (Q.tried["in:" .. name] or 0) < os.clock() then
                Q.info.Text = "Handing in to " .. pretty .. "..."
                Q.talk(pretty, {})
                Q.tried["in:" .. name] = os.clock() + 60
                did = did + 1
            end
        end
        -- 1b) friends whose meal is ready: give them the rarest dish (cook it first if needed)
        if (Q.on or Q.manual) and Q.friendOn and (Q.tried.meal or 0) < os.clock() then
            Q.tried.meal = os.clock() + 300
            local okM, n = pcall(Q.giveMeals)
            if not okM then log("Quest", "Meals: " .. tostring(n), "err") elseif (n or 0) > 0 then did = did + 1 end
        end
        -- 1c) tool upkeep: repair worn tools (mine for the material if needed), every 10 min
        if (Q.on or Q.manual) and Q.workOn and (Q.tried.upkeep or 0) < os.clock() then
            Q.tried.upkeep = os.clock() + 600
            local okU, n = pcall(Q.maintainTools)
            if not okU then log("Quest", "Upkeep: " .. tostring(n), "err") elseif (n or 0) > 0 then did = did + 1 end
        end
        quests = Q.read()
        -- 2) work on unfinished tasks (fight in the cave, or hand off to fishing / cooking / farm)
        if (Q.on or Q.manual) and Q.workOn then
            if Q.work(quests) then did = did + 1 end
            quests = Q.read()
        end
        -- 3) only once every task we can do is finished: get new quests
        local left = Q.workOn and Q.pending(quests) or 0
        if left > 0 or Q.helper then
            Q.show(quests)
            Q.info.Text = string.format("%s  %d task(s) left before taking new quests%s", os.date("%H:%M:%S"), left,
                Q.helper and (" | " .. Q.helper.kind .. ": " .. Q.helper.task) or "")
            Q.busy = false
            return
        end
        local hasSide, hasFriend = {}, {}
        for _, q in ipairs(quests) do
            local g = q.giver:lower()
            if q.kind == "friend" then hasFriend[g] = true elseif q.kind == "side" then hasSide[g] = true end
        end
        for _, name in ipairs(Q.words(Q.npcBox)) do
            if not (Q.on or Q.manual) then break end
            local pretty = name:gsub("^%l", string.upper)
            -- the mark over their head: grey ? = already on their quest, ! = new one
            local mark = Q.mark(pretty)
            local wantSide = not hasSide[name] and mark ~= "active" and mark ~= "done" and (Q.tried["no:" .. name] or 0) < os.clock()
                and (mark == "offer" or (Q.tried["s:" .. name] or 0) < os.clock())
            local wantFriend = Q.friendOn and not hasFriend[name] and (Q.tried["f:" .. name] or 0) < os.clock()
                and (Q.tried["gate:" .. name] or 0) < os.clock()
            if wantSide or wantFriend then
                Q.info.Text = "Asking " .. pretty .. " for a quest..."
                local _, got = Q.talk(pretty, {side = wantSide, friend = wantFriend})
                got = got or {}
                -- nothing offered of a kind: leave that kind alone for 5 minutes
                if wantSide then Q.tried["s:" .. name] = os.clock() + (got.side and 30 or 300) end
                if wantFriend then Q.tried["f:" .. name] = os.clock() + (got.friend and 30 or 900) end
                -- asked, but no quest came of it ("I've taught you every recipe"): don't ask again for 30 min,
                -- whatever the ! over their head says
                if wantSide and got.side then
                    AIOHUB.wait(1)
                    local new = false
                    for _, q2 in ipairs(Q.read()) do if q2.kind == "side" and q2.giver:lower() == name then new = true end end
                    if not new then
                        Q.tried["no:" .. name] = os.clock() + 1800
                        log("Quest", pretty .. " has no new side quest right now, asking again in 30 min", "info")
                    end
                end
                did = did + 1
                -- friendship quest locked behind hearts: skip asking for a while, have a picnic instead (more hearts)
                if got.gated then
                    Q.tried["f:" .. name] = os.clock() + 3600
                    Q.tried["gate:" .. name] = os.clock() + 3600 -- (the supervisor's refresh doesn't clear this one)
                    log("Quest", pretty .. "'s next friendship quest needs ♥" .. got.gated .. ", having a picnic instead", "info")
                    if (Q.tried["pic:" .. name] or 0) < os.clock() then
                        Q.tried["pic:" .. name] = os.clock() + 3600
                        pcall(Q.picnic, pretty)
                    end
                end
            end
        end
        -- Quest Board: one request at a time
        if (Q.on or Q.manual) and Q.boardLvl > 0 and (Q.tried.board or 0) < os.clock() then
            local active = false
            for _, q in ipairs(Q.read()) do if q.kind == "board" then active = true end end
            if not active then
                Q.info.Text = "Checking the Quest Board..."
                local took = Q.boardTake()
                Q.tried.board = os.clock() + (took and 60 or 600)
                if took then did = did + 1 end
            end
        end
        quests = Q.read()
        Q.show(quests)
        Q.info.Text = string.format("%s  %d quest(s) active%s", os.date("%H:%M:%S"), #quests, did > 0 and (", talked to " .. did .. " NPC(s)") or "")
        Q.busy = false
    end


    -- ---------- SUPERVISOR: notices when quests stall, unsticks, learns which tasks keep failing ----------
    -- Signals: quest progress (counts in the panel), the character moving, the status text changing.
    -- Idle (no progress + not moving/doing anything) or a pass that hangs -> recover: penalise that task
    -- (backs off longer each time it fails), close windows, stop helpers, refresh and start something else.
    Q.SV = {fails = {}, wins = {}, lastProg = os.clock(), lastMove = os.clock(), lastInfo = os.clock(),
        busySince = nil, IDLE = 180, IDLE_HELPER = 420, HUNG = 480, recoveries = 0}
    function Q.SV.fingerprint(quests)
        local parts = {}
        for _, q in ipairs(quests or {}) do
            local c = {}
            for _, t in ipairs(q.tasks or {}) do table.insert(c, tostring(t.count) .. (t.done and "!" or "")) end
            table.insert(parts, q.title .. ":" .. table.concat(c, ","))
        end
        table.sort(parts)
        return table.concat(parts, "|")
    end
    -- tasks that keep failing go last; ones that worked recently first
    function Q.SV.order(quests)
        local function score(q, t)
            local k = "t:" .. q.title .. ":" .. t.what
            return (Q.SV.fails[k] or 0) * 10 - (Q.SV.wins[k] or 0)
        end
        local out = {}
        for i, q in ipairs(quests) do
            local cp = {}
            for k, v in pairs(q) do cp[k] = v end
            local tasks = {}
            for j, t in ipairs(q.tasks or {}) do tasks[j] = t end
            table.sort(tasks, function(a, b)
                local sa, sb = score(q, a), score(q, b)
                if sa ~= sb then return sa < sb end
                return false
            end)
            cp.tasks = tasks
            local best = math.huge
            for _, t in ipairs(tasks) do if not t.done then best = math.min(best, score(q, t)) end end
            cp._score, cp._i = best, i
            table.insert(out, cp)
        end
        table.sort(out, function(a, b) if a._score ~= b._score then return a._score < b._score end return a._i < b._i end)
        return out
    end
    function Q.SV.closeAll()
        pcall(function()
            if Q.dialogueOpen() then
                local c = Q.leaveChoice(Q.choices())
                if c then Q.choose(c) end
            end
        end)
        pcall(Q.closeMap)
        pcall(FC.closeResult)
        pcall(function()
            for _, g in ipairs({"SantyShopGui", "AnvilGui", "PicnicBasketGui", "CookGui", "QuestBoardGui"}) do
                local page = Q.guiFind("MainGui." .. g .. ".Page")
                local close = page and (FC.find(page, "Header.Close") or FC.find(page, "Close"))
                if close then FC.clickGui(close) AIOHUB.wait(0.2) end
            end
        end)
        if player:GetAttribute("OpenPanel") then pcall(function() player:SetAttribute("OpenPanel", nil) end) end
        local _, hum = X.getMyRoot()
        if hum then pcall(function() hum:UnequipTools() end) end
    end
    function Q.SV.recover(why)
        local SV = Q.SV
        SV.recoveries = SV.recoveries + 1
        local key = SV.current or (Q.helper and ("t:" .. Q.helper.quest .. ":" .. Q.helper.task))
        log("Quest", "Supervisor: " .. why .. (key and (" while on '" .. key:sub(3) .. "'") or "") .. " -> refreshing, trying another quest", "warn")
        if key then
            SV.fails[key] = (SV.fails[key] or 0) + 1
            local back = math.min(3600, 300 * 2 ^ (SV.fails[key] - 1)) -- 5, 10, 20, 40, 60 min
            Q.tried[key] = os.clock() + back
            Q.cant[key] = true -- doesn't hold up new quests meanwhile
        end
        pcall(Q.stopHelper)
        SV.closeAll()
        -- ask NPCs / the board again; other tasks get another go now
        for k in pairs(Q.tried) do
            local sk = tostring(k)
            if sk:sub(1, 2) == "s:" or sk:sub(1, 2) == "f:" or sk == "board" or sk:sub(1, 3) == "in:" then Q.tried[k] = 0
            elseif sk:sub(1, 2) == "t:" and sk ~= key and not SV.fails[sk] then Q.tried[k] = 0 end
        end
        if Scheduler.owner == "Quests" then Scheduler.release("Quests") end
        Q.busy = false
        SV.current, SV.lastProg, SV.lastMove, SV.lastInfo, SV.busySince = nil, os.clock(), os.clock(), os.clock(), nil
        if Q.on then Q.startLoop() end -- fresh loop (the old one may be stuck inside a step)
    end
    function Q.SV.start()
        local SV = Q.SV
        SV.gen = (SV.gen or 0) + 1
        local my = SV.gen
        SV.lastProg, SV.lastMove, SV.lastInfo = os.clock(), os.clock(), os.clock()
        AIOHUB.spawn(function()
            local lastFp, lastPos, lastText = nil, nil, nil
            while Q.on and SV.gen == my do
                AIOHUB.wait(5)
                local now = os.clock()
                -- progress?
                local okR, quests = pcall(Q.read)
                if okR then
                    local fp = SV.fingerprint(quests)
                    if lastFp and fp ~= lastFp then
                        SV.lastProg = now
                        if SV.current then
                            SV.wins[SV.current] = (SV.wins[SV.current] or 0) + 1
                            SV.fails[SV.current] = nil
                        end
                    end
                    lastFp = fp
                end
                -- moving / doing something?
                local r = X.getMyRoot()
                if r then
                    if lastPos and (r.Position - lastPos).Magnitude > 4 then SV.lastMove = now end
                    lastPos = r.Position
                end
                local txt = Q.info and Q.info.Text or ""
                if txt ~= lastText then SV.lastInfo = now lastText = txt end
                SV.busySince = Q.busy and (SV.busySince or now) or nil
                -- another feature has the character (shards, presents...): not our idle
                local others = Scheduler.owner and Scheduler.owner ~= "Quests" and Scheduler.owner ~= "Fishing" and Scheduler.owner ~= "Cooking"
                if others or not (Q.workOn) then SV.lastProg = math.max(SV.lastProg, now - 60) end
                local noProg = now - SV.lastProg
                local still = now - SV.lastMove > 60 and now - SV.lastInfo > 60
                if SV.busySince and now - SV.busySince > SV.HUNG and (now - SV.lastMove > 60 or now - SV.busySince > 1500) then
                    SV.recover("a step has been running for " .. math.floor(now - SV.busySince) .. "s")
                    lastFp = nil
                elseif Q.helper and noProg > SV.IDLE_HELPER then
                    SV.recover(Q.helper.kind .. " made no progress for " .. math.floor(noProg / 60) .. " min")
                    lastFp = nil
                elseif not Q.helper and not others and noProg > SV.IDLE and still then
                    SV.recover("idle " .. math.floor(noProg / 60) .. " min")
                    lastFp = nil
                end
            end
        end)
    end

    function Q.refresh()
        Q.friendBtn.Text = Q.friendOn and "Bond: ON" or "Bond: OFF"
        Q.boardBtn.Text = Q.boardLvl > 0 and "Board: ON" or "Board: OFF"
        Q.boardBtn.BackgroundColor3 = Q.boardLvl > 0 and Color3.fromRGB(96, 68, 34) or Color3.fromRGB(34, 39, 46)
        Q.workBtn.Text = Q.workOn and "Tasks: ON" or "Tasks: OFF"
        Q.workBtn.BackgroundColor3 = Q.workOn and Color3.fromRGB(60, 80, 130) or Color3.fromRGB(34, 39, 46)
        Q.friendBtn.BackgroundColor3 = Q.friendOn and Color3.fromRGB(110, 50, 80) or Color3.fromRGB(34, 39, 46)
        Q.btn.Text = Q.on and "Quests: ON" or "Quests: OFF"
        Q.btn.BackgroundColor3 = Q.on and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    end
    AIOHUB.on(Q.btn.MouseButton1Click, function()
        Q.on = not Q.on
        Q.refresh()
        if Q.on then
            log("Quest", "Auto quests on", "ok")
            Q.startLoop()
        end
    end)
    function Q.startLoop()
            if Q.loopThread then pcall(task.cancel, Q.loopThread) Q.loopThread = nil end
            Q.loopThread = AIOHUB.spawn(function()
                while Q.on do
                    -- something finished while a helper runs: stop it and go hand it in
                    if Q.helper and #Q.readyList(Q.read()) > 0 then
                        Q.stopHelper()
                        AIOHUB.wait(1.5)
                    end
                    local passStart = os.clock()
                    if Q.helper then
                        pcall(Q.pass) -- only refreshes the list while a helper runs
                    elseif Scheduler.acquire("Quests", 60, function(owner) Q.info.Text = "Waiting for " .. tostring(owner) .. "..." end) then
                        local ok, err = pcall(Q.pass)
                        if not ok then Q.busy = false log("Quest", "Error: " .. tostring(err), "err") end
                        Scheduler.release("Quests")
                    end
                    -- a pass that did something (took a while) -> next one right away;
                    -- otherwise wait up to 20s, but wake as soon as a quest is ready to hand in
                    local t0 = os.clock()
                    local idle = (Q.helper or os.clock() - passStart < 3) and 20 or 1
                    while Q.on and os.clock() - t0 < idle do
                        AIOHUB.wait(1)
                        local okR, ready = pcall(function() return #Q.readyList(Q.read()) end)
                        if okR and ready > 0 then break end
                    end
                end
            end)
            Q.SV.start()
    end
    AIOHUB.on(Q.friendBtn.MouseButton1Click, function()
        Q.friendOn = not Q.friendOn
        Q.refresh()
    end)
    AIOHUB.on(Q.workBtn.MouseButton1Click, function()
        Q.workOn = not Q.workOn
        if not Q.workOn then Q.stopHelper() end
        Q.refresh()
    end)
    -- cycles OFF > Easy > up to Normal > up to Hard
    AIOHUB.on(Q.boardBtn.MouseButton1Click, function()
        Q.boardLvl = Q.boardLvl > 0 and 0 or 99
        Q.tried.board = 0
        Q.refresh()
    end)
    AIOHUB.on(Q.nowBtn.MouseButton1Click, function()
        if Q.busy then return end
        AIOHUB.spawn(function()
            Q.manual = true
            if Scheduler.acquire("Quests", 30) then
                local ok, err = pcall(Q.pass)
                if not ok then Q.busy = false log("Quest", "Error: " .. tostring(err), "err") end
                Scheduler.release("Quests")
            end
            Q.manual = false
        end)
    end)
    Q.refresh()
    -- keep the list fresh while the page is open
    AIOHUB.spawn(function()
        while true do
            AIOHUB.wait(2)
            if FC.quests.Visible and not Q.busy then pcall(function() Q.show(Q.read()) end) end
        end
    end)
    -- ==========================================
    -- TRACE RECORDER: writes what you and the hub do to TempusAeternum/Trace/trace_<date>.txt
    -- (hub log lines, prompts you trigger, clicks + what was under the mouse, keys, tools,
    -- dialogue lines/choices, game pop-ups, and a state snapshot whenever something changes)
    -- ==========================================
    local TR = {on = true, buf = {}, all = {}, size = 0, part = 1, folder = "TempusAeternum/Trace", keep = 10}
    FC.TR = TR
    function TR.stamp() local t = tick() return os.date("%H:%M:%S", math.floor(t)) .. string.format(".%02d", math.floor((t % 1) * 100)) end
    function TR.add(kind, text)
        if not TR.on or not TR.file then return end
        local line = TR.stamp() .. "  " .. kind .. string.rep(" ", math.max(1, 7 - #kind)) .. tostring(text):gsub("[\r\n]+", " | ")
        table.insert(TR.buf, line)
    end
    AIOHUB.trace = function(kind, text) TR.add(kind, text) end
    function TR.newFile()
        if type(writefile) ~= "function" then return false end
        pcall(function() if type(makefolder) == "function" then makefolder("TempusAeternum") makefolder(TR.folder) end end)
        TR.session = TR.session or os.date("%Y%m%d_%H%M%S")
        TR.file = string.format("%s/trace_%s%s.txt", TR.folder, TR.session, TR.part > 1 and ("_part" .. TR.part) or "")
        TR.all, TR.size = {}, 0
        local head = "Tempus Aeternum trace  " .. os.date("%Y-%m-%d %H:%M:%S") .. "  place " .. tostring(game.PlaceId) .. "\n"
        pcall(writefile, TR.file, head)
        table.insert(TR.all, head)
        TR.size = #head
        -- keep only the newest sessions
        if type(listfiles) == "function" and type(delfile) == "function" then
            pcall(function()
                local files = {}
                for _, p in ipairs(listfiles(TR.folder)) do
                    if tostring(p):match("trace_[%d_]+%.txt$") then table.insert(files, tostring(p)) end
                end
                table.sort(files)
                for i = 1, #files - TR.keep do delfile(files[i]) end
            end)
        end
        return true
    end
    -- write buffered lines (appendfile when the executor has it, else rewrite the file)
    function TR.flush()
        if #TR.buf == 0 or not TR.file then return end
        local chunk = table.concat(TR.buf, "\n") .. "\n"
        TR.buf = {}
        if type(appendfile) == "function" and pcall(appendfile, TR.file, chunk) then
            TR.size = TR.size + #chunk
        else
            table.insert(TR.all, chunk)
            TR.size = TR.size + #chunk
            pcall(writefile, TR.file, table.concat(TR.all))
        end
        -- roll over to a new part at ~2 MB
        if TR.size > 2000000 then
            TR.part = TR.part + 1
            TR.newFile()
        end
    end
    -- full path of a GUI object, short
    function TR.path(o)
        local parts = {}
        local cur = o
        while cur and cur ~= game and not cur:IsA("PlayerGui") and not cur:IsA("CoreGui") and #parts < 8 do
            table.insert(parts, 1, cur.Name)
            cur = cur.Parent
        end
        return table.concat(parts, ".")
    end
    function TR.textOf(o)
        local t = (o:IsA("TextLabel") or o:IsA("TextButton") or o:IsA("TextBox")) and o.Text or ""
        if t == "" then
            for _, d in ipairs(o:GetDescendants()) do
                if (d:IsA("TextLabel") or d:IsA("TextButton")) and d.Text ~= "" and d.Visible then t = d.Text break end
            end
        end
        return (t:gsub("<[^>]->", ""))
    end
    -- state the hub cares about, one line; written when it changes (and every 30s anyway)
    function TR.state()
        local root = X.getMyRoot()
        local _, hum = X.getMyRoot()
        local pos = root and string.format("%d,%d,%d", math.floor(root.Position.X), math.floor(root.Position.Y), math.floor(root.Position.Z)) or "?"
        local qs = {}
        pcall(function()
            for _, q in ipairs(Q.read()) do
                local ts = {}
                for _, t in ipairs(q.tasks) do table.insert(ts, t.what .. " " .. t.count) end
                table.insert(qs, string.format("%s[%s]%s%s: %s", q.giver, q.kind, q.title, q.complete and " DONE" or "", table.concat(ts, "; ")))
            end
        end)
        local held = player.Character and player.Character:FindFirstChildOfClass("Tool")
        local core = string.format("cave=%s hp=%s tool=%s | quests=%s tasks=%s board=%s | helper=%s | farm=%s crops='%s' same=%s | fish=%s cook=%s recipe='%s' | sched=%s prio=%s",
            tostring(Q.inCave and Q.inCave()), hum and math.floor(hum.Health) or "?", held and held.Name or "-",
            tostring(Q.on), tostring(Q.workOn), tostring(Q.boardLvl),
            Q.helper and (Q.helper.kind .. ":" .. Q.helper.task) or "-",
            tostring(farming), farmExtras.cropBox.Text, tostring(farmExtras.SAME.on),
            tostring(FC.fishing), tostring(FC.cooking), FC.recipeBox.Text,
            tostring(Scheduler.owner), tostring(Scheduler.priority))
        return core, table.concat(qs, " || "), pos
    end
    -- what you do --------------------------------------------------
    AIOHUB.on(game:GetService("ProximityPromptService").PromptTriggered, function(pr, who)
        if who == player then TR.add("PROMPT", pr.ObjectText .. " - " .. pr.ActionText .. "  (" .. TR.path(pr.Parent) .. ")") end
    end)
    AIOHUB.on(UserInputService.InputBegan, function(input, gp)
        if not TR.on then return end
        if input.UserInputType == Enum.UserInputType.MouseButton1 then
            local p = input.Position
            local pg = player:FindFirstChildOfClass("PlayerGui")
            local hits = {}
            pcall(function()
                for _, o in ipairs(pg:GetGuiObjectsAtPosition(p.X, p.Y)) do
                    if o.Visible and (o:IsA("GuiButton") or (o:IsA("TextLabel") and o.Text ~= "")) then
                        table.insert(hits, TR.path(o) .. (TR.textOf(o) ~= "" and (" \"" .. TR.textOf(o):sub(1, 40) .. "\"") or ""))
                        if #hits >= 2 then break end
                    end
                end
            end)
            TR.add("CLICK", string.format("%d,%d %s", math.floor(p.X), math.floor(p.Y), #hits > 0 and table.concat(hits, " / ") or "(world)"))
        elseif input.UserInputType == Enum.UserInputType.Keyboard and not UserInputService:GetFocusedTextBox() then
            TR.add("KEY", input.KeyCode.Name .. (gp and " (ui)" or ""))
        end
    end)
    function TR.watchChar(char)
        AIOHUB.on(char.ChildAdded, function(c) if c:IsA("Tool") then TR.add("EQUIP", c.Name) end end)
        AIOHUB.on(char.ChildRemoved, function(c) if c:IsA("Tool") then TR.add("UNEQUIP", c.Name) end end)
        local hum = char:WaitForChild("Humanoid", 5)
        if hum then AIOHUB.on(hum.Died, function() TR.add("DIED", "character died") end) end
    end
    if player.Character then AIOHUB.spawn(TR.watchChar, player.Character) end
    AIOHUB.on(player.CharacterAdded, function(c) TR.add("SPAWN", "respawned") AIOHUB.spawn(TR.watchChar, c) end)
    -- game pop-ups ("New Quest: ...", "+5 Cranberry", "Quest complete") -------------
    function TR.watchPopups()
        local pg = player:FindFirstChildOfClass("PlayerGui")
        local ov = pg and pg:FindFirstChild("OverlayGui")
        local root = ov and ov:FindFirstChild("NotifyGui")
        if not root then return false end
        AIOHUB.on(root.DescendantAdded, function(d)
            if d:IsA("TextLabel") then
                AIOHUB.delay(0.2, function()
                    local t = d.Parent and d.Text:gsub("<[^>]->", "") or ""
                    if t ~= "" then TR.add("POPUP", t) end
                    local n, item = t:match("^Need (%d+) more (.-)%s*$")
                    if n and item:find("^Golden ") and FC.recipeBox then
                        FC.noGold = FC.noGold or {}
                        FC.noGold[(FC.recipeBox.Text:lower():match("^%s*(.-)%s*$") or ""):gsub("^golden%s+", "")] = true
                        n = nil -- not really missing: cook the plain version instead
                    end
                    if n and FC.recipeBox then
                        FC.cookNeed = {dish = FC.recipeBox.Text, name = item, n = tonumber(n), at = os.clock(),
                            have = (FC.Q and FC.Q.bagCounts and FC.Q.bagCounts()[item]) or 0}
                    end
                end)
            end
        end)
        return true
    end
    AIOHUB.spawn(function()
        for _ = 1, 30 do if TR.watchPopups() then return end AIOHUB.wait(2) end
    end)
    -- the writer: dialogue + state snapshots, flush every 2s ---------------------------
    AIOHUB.spawn(function()
        local lastLine, lastChoices, lastCore, lastQuests, lastFull = "", "", "", "", 0
        local lastPos = nil
        while true do
            AIOHUB.wait(0.5)
            if TR.on then
                if not TR.file then TR.newFile() end
                pcall(function()
                    -- dialogue
                    local d = Q.dialogue()
                    local open = Q.dialogueOpen()
                    if open then
                        local who = FC.find(d, "Column.Header.NpcName")
                        local line = FC.find(d, "Column.Line")
                        local lt = (who and who.Text or "?") .. ": " .. (line and line.Text:gsub("<[^>]->", "") or "")
                        if lt ~= lastLine then lastLine = lt TR.add("SAY", lt) end
                        local cs = {}
                        for _, c in ipairs(Q.choices()) do table.insert(cs, "#" .. c.n .. " " .. c.text) end
                        local ct = table.concat(cs, "  ")
                        if ct ~= lastChoices and ct ~= "" then lastChoices = ct TR.add("CHOICES", ct) end
                    elseif lastLine ~= "" then
                        lastLine, lastChoices = "", ""
                        TR.add("SAY", "(dialogue closed)")
                    end
                end)
                if os.clock() - (TR.lastState or 0) > 2 then
                    TR.lastState = os.clock()
                    local ok, core, quests, pos = pcall(TR.state)
                    if ok then
                        local full = os.clock() - lastFull > 30
                        if core ~= lastCore or full then lastCore = core TR.add("STATE", core .. "  pos=" .. pos) end
                        if quests ~= lastQuests or full then lastQuests = quests TR.add("QUESTS", quests) end
                        if full then lastFull = os.clock() end
                        lastPos = pos
                    end
                    TR.flush()
                end
            end
        end
    end)
    -- WORLD SCAN: lists what's in the game (prompts, tags, models, attributes, remotes, panels)
    -- and saves only what wasn't saved before -> TempusAeternum/Scan/new_<session>.txt
    -- (everything ever seen is kept in Scan/known.txt so the next scan skips it)
    TR.scanDir = "TempusAeternum/Scan"
    function TR.loadKnown()
        if TR.known then return end
        TR.known = {}
        pcall(function()
            if type(isfile) == "function" and not isfile(TR.scanDir .. "/known.txt") then return end
            for line in readfile(TR.scanDir .. "/known.txt"):gmatch("[^\n]+") do TR.known[line] = true end
        end)
    end
    function TR.scan(why)
        if type(writefile) ~= "function" then return 0 end
        pcall(function() makefolder("TempusAeternum") makefolder(TR.scanDir) end)
        TR.loadKnown()
        local found, order = {}, {}
        local function add(key, detail)
            if TR.known[key] or found[key] then return end
            found[key] = detail or ""
            table.insert(order, key)
        end
        local function short(n) return (tostring(n):gsub("%d+", "#")) end
        local function attrs(o)
            local list = {}
            for k, v in pairs(o:GetAttributes()) do
                local sv = tostring(v)
                table.insert(list, k .. "=" .. (#sv > 30 and sv:sub(1, 30) .. ".." or sv))
            end
            table.sort(list)
            return table.concat(list, " ")
        end
        local function where(o)
            local ok, p = pcall(function() return o:IsA("Model") and o:GetPivot().Position or o.Position end)
            return ok and string.format("@%d,%d,%d", math.floor(p.X), math.floor(p.Y), math.floor(p.Z)) or ""
        end
        local world = workspace:FindFirstChild("World") or workspace
        local myChar = player.Character
        for i, d in ipairs(world:GetDescendants()) do
            if i % 4000 == 0 then game:GetService("RunService").Heartbeat:Wait() end
            if not d.Parent or (myChar and d:IsDescendantOf(myChar)) then
            elseif d:IsA("ProximityPrompt") then
                add("PROMPT " .. short(d.ObjectText) .. " | " .. d.ActionText, TR.path(d.Parent) .. " " .. where(d.Parent:IsA("Attachment") and d.Parent.Parent or d.Parent) .. " hold=" .. d.HoldDuration)
            elseif d:IsA("Model") and not game:GetService("Players"):GetPlayerFromCharacter(d) then
                local parent = d.Parent and short(TR.path(d.Parent)) or "?"
                -- only top models (skip parts of a bigger model) unless they carry attributes
                local a = attrs(d)
                if d.Parent and (not d.Parent:IsA("Model") or a ~= "") then
                    add("MODEL " .. parent .. " > " .. short(d.Name), where(d) .. (a ~= "" and ("  " .. a) or ""))
                end
            elseif (d:IsA("BillboardGui") or d:IsA("SurfaceGui")) then
                for _, l in ipairs(d:GetDescendants()) do
                    if l:IsA("TextLabel") and l.Text ~= "" then
                        add("WORLDTEXT " .. short(TR.path(d.Parent)) .. " | " .. short(l.Text:gsub("<[^>]->", ""):sub(1, 40)), where(d.Parent))
                        break
                    end
                end
            end
        end
        local CS = game:GetService("CollectionService")
        for _, tag in ipairs(CS:GetAllTags()) do
            local list = CS:GetTagged(tag)
            if #list > 0 then
                local names = {}
                for i = 1, math.min(5, #list) do table.insert(names, list[i].Name) end
                add("TAG " .. tag, #list .. " e.g. " .. table.concat(names, ", ") .. "  " .. attrs(list[1]))
            end
        end
        for k, v in pairs(player:GetAttributes()) do add("PLAYERATTR " .. k, typeof(v) .. " = " .. tostring(v)) end
        for k, v in pairs(game:GetService("Lighting"):GetAttributes()) do add("LIGHTATTR " .. k, typeof(v) .. " = " .. tostring(v)) end
        for k, v in pairs(workspace:GetAttributes()) do add("WORLDATTR " .. k, typeof(v) .. " = " .. tostring(v)) end
        local data = player:FindFirstChild("Data")
        for _, c in ipairs(data and data:GetChildren() or {}) do
            local ok, v = pcall(function() return c.Value end)
            local sv = ok and tostring(v) or ""
            add("DATA " .. c.Name, c.ClassName .. " " .. (#sv > 60 and sv:sub(1, 60) .. ".." or sv))
        end
        for _, d in ipairs(game:GetService("ReplicatedStorage"):GetDescendants()) do
            if d:IsA("RemoteEvent") or d:IsA("RemoteFunction") or d:IsA("UnreliableRemoteEvent") or d:IsA("ModuleScript") then
                add(d.ClassName:upper() .. " " .. TR.path(d))
            end
        end
        local pg = player:FindFirstChildOfClass("PlayerGui")
        for _, g in ipairs(pg and pg:GetChildren() or {}) do
            add("GUI " .. g.Name)
            for _, c in ipairs(g:GetChildren()) do add("GUI " .. g.Name .. "." .. c.Name) end
        end
        for _, t in ipairs(player:FindFirstChildOfClass("Backpack") and player:FindFirstChildOfClass("Backpack"):GetChildren() or {}) do
            add("TOOL " .. t.Name, attrs(t))
        end
        if #order == 0 then return 0 end
        table.sort(order)
        local out = {"-- scan " .. os.date("%Y-%m-%d %H:%M:%S") .. " (" .. tostring(why) .. ") cave=" .. tostring(Q.inCave and Q.inCave()) .. ", " .. #order .. " new"}
        for _, k in ipairs(order) do
            table.insert(out, k .. (found[k] ~= "" and ("    " .. found[k]) or ""))
            TR.known[k] = true
        end
        local file = TR.scanDir .. "/new_" .. (TR.session or os.date("%Y%m%d_%H%M%S")) .. ".txt"
        TR.scanText = (TR.scanText or "") .. table.concat(out, "\n") .. "\n\n"
        pcall(writefile, file, TR.scanText)
        local all = {}
        for k in pairs(TR.known) do table.insert(all, k) end
        table.sort(all)
        pcall(writefile, TR.scanDir .. "/known.txt", table.concat(all, "\n"))
        TR.add("SCAN", #order .. " new thing(s) saved to " .. file)
        return #order
    end
    -- scan 15s after load, whenever you enter/leave the cave, and every 5 minutes
    AIOHUB.spawn(function()
        AIOHUB.wait(15)
        local lastCave, last = nil, 0
        while true do
            local cave = Q.inCave and Q.inCave()
            if TR.on and (cave ~= lastCave or os.clock() - last > 300) then
                lastCave, last = cave, os.clock()
                if cave ~= nil then AIOHUB.wait(4) end -- let the area load
                local ok, err = pcall(TR.scan, cave and "cave" or "overworld")
                if not ok then TR.add("SCAN", "failed: " .. tostring(err)) end
            end
            AIOHUB.wait(5)
        end
    end)
    function TR.refresh()
        Q.traceBtn.Text = TR.on and "Trace: ON" or "Trace: OFF"
        Q.traceBtn.BackgroundColor3 = TR.on and Color3.fromRGB(120, 90, 40) or Color3.fromRGB(34, 39, 46)
    end
    AIOHUB.on(Q.traceBtn.MouseButton1Click, function()
        TR.on = not TR.on
        if TR.on then TR.add("TRACE", "on") else TR.flush() end
        TR.refresh()
    end)
    TR.refresh()

    FC.npcTabs = {}
    function FC.showNpc(name)
        FC.quests.Visible = name == "Quests"
        FC.page.Visible = name == "Fish & Cook"
        for n, b in pairs(FC.npcTabs) do
            local on = n == name
            b.BackgroundColor3 = on and Color3.fromRGB(96, 68, 34) or Color3.fromRGB(34, 39, 46)
            b.TextColor3 = on and Color3.fromRGB(255, 225, 160) or Color3.fromRGB(170, 180, 190)
        end
    end
    for i, name in ipairs({"Quests", "Fish & Cook"}) do
        local b = Instance.new("TextButton")
        b.Size = UDim2.new(0.5, -10, 0, 20)
        b.Position = UDim2.new((i - 1) / 2, i == 1 and 7 or 3, 0, 4)
        b.Text = name
        b.Font = Enum.Font.GothamSemibold
        b.TextSize = 10
        b.ZIndex = 20
        b.Parent = tabs.NPC[2]
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 5)
        FC.npcTabs[name] = b
        AIOHUB.on(b.MouseButton1Click, function() FC.showNpc(name) end)
    end
    FC.showNpc("Fish & Cook")

    -- tab strip across the top of the Farm tab, above every page
    local subTabs = {}
    local function showSub(name)
        page.Visible = name == "Pets & Shop"
        ev.Visible = name == "Events"
        for n, b in pairs(subTabs) do
            local on = n == name
            b.BackgroundColor3 = on and Color3.fromRGB(96, 68, 34) or Color3.fromRGB(34, 39, 46)
            b.TextColor3 = on and Color3.fromRGB(255, 225, 160) or Color3.fromRGB(170, 180, 190)
        end
    end
    for i, name in ipairs({"Farm", "Pets & Shop", "Events"}) do
        local b = Instance.new("TextButton")
        b.Size = UDim2.new(1 / 3, -6, 0, 20)
        b.Position = UDim2.new((i - 1) / 3, 3 + (i == 1 and 4 or 0) - (i == 3 and 4 or 0), 0, 4)
        b.Text = name
        b.Font = Enum.Font.GothamSemibold
        b.TextSize = 10
        b.AutoButtonColor = true
        b.ZIndex = 20
        b.Parent = farmFrame
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 5)
        subTabs[name] = b
        AIOHUB.on(b.MouseButton1Click, function() showSub(name) end)
    end
    showSub("Farm")
    AIOHUB.on(farmFrame:GetPropertyChangedSignal("Visible"), function()
        if not farmFrame.Visible then showSub("Farm") end
    end)
end

local function words(box)
    local list = {}
    for w in string.gmatch(box.Text, "[^,]+") do
        local t = w:match("^%s*(.-)%s*$"):lower()
        if t ~= "" then table.insert(list, t) end
    end
    return list
end
local function matchesAny(text, list)
    text = text:lower()
    for _, w in ipairs(list) do
        if w == "*" or text:find(w, 1, true) then return true end
    end
    return false
end

-- ===== PET DROPPINGS =====
local noPetLogTime = 0
local collectPetsByPrompt
local shopModule -- defined further down (Auto Buy), used here too
local collectPets
function farmExtras.collectPets(remoteOnly) return collectPets(remoteOnly) end
collectPets = function(remoteOnly)
    -- remoteOnly = just send the collect message for every drop (no moving, no tool change),
    --              safe to run while the farm or anything else has the character
    -- Pet droppings live in your data: Data.PenDrops = {Drops = {[penIndex] = {{Id, Name, X, Z}, ...}}}
    -- Each one is collected with the game's own message, standing next to it:
    --   RemoteManager.Fire("ProduceAction", "Collect", penIndex, dropId)
    local rmX = shopModule("RemoteManager")
    if not (rmX and type(rmX.Fire) == "function") then return collectPetsByPrompt() end
    local function readDrops()
        local data = player:FindFirstChild("Data")
        local pd = data and data:FindFirstChild("PenDrops")
        if not pd or pd.Value == "" then return {} end
        local ok, t = pcall(function() return HttpService:JSONDecode(pd.Value) end)
        if not ok or type(t) ~= "table" or type(t.Drops) ~= "table" then return {} end
        return t.Drops
    end
    local farm = X.ownFarm and X.ownFarm()
    local floors = {}
    if farm then
        for _, child in ipairs(farm:GetChildren()) do
            local idx, fcf = child:GetAttribute("PenIndex"), child:GetAttribute("Floor")
            if idx and typeof(fcf) == "CFrame" then floors[idx] = fcf end
        end
    end

    local list = {}
    for penKey, drops in pairs(readDrops()) do
        local idx = tonumber(penKey)
        if idx and type(drops) == "table" then
            for _, d in ipairs(drops) do
                if type(d) == "table" and type(d.Id) == "string" then
                    local fcf = floors[idx]
                    local pos = fcf and (fcf * CFrame.new(tonumber(d.X) or 0, 0, tonumber(d.Z) or 0)).Position
                    table.insert(list, {pen = idx, id = d.Id, name = d.Name, pos = pos})
                end
            end
        end
    end

    if remoteOnly then
        local sent = 0
        for _, it in ipairs(list) do
            if pcall(rmX.Fire, "ProduceAction", "Collect", it.pen, it.id) then sent = sent + 1 end
        end
        if sent > 0 then
            petInfo.Text = string.format("Collected %d dropping(s) at %s (remote).", sent, os.date("%H:%M:%S"))
            if farmExtras.lastSent ~= sent then log("Pets", string.format("Sent collect for %d dropping(s)", sent), "ok") end
            farmExtras.lastSent = sent
        else
            petInfo.Text = "No droppings right now (" .. os.date("%H:%M:%S") .. ")."
        end
        return sent
    end

    -- the "Collect" prompts the game puts on each dropping (used together with the message)
    local collectPrompts = {}
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("ProximityPrompt") and (d.ActionText or ""):lower():find("collect", 1, true) then
            local par = d.Parent
            local pname = par and par.Name:lower() or ""
            if not pname:find("sprinkler") then table.insert(collectPrompts, d) end
        end
    end
    local function promptNear(pos, name)
        local best, bestD = nil, 9
        for _, pr in ipairs(collectPrompts) do
            if pr.Parent and pr.Enabled then
                local pp = X.promptPos(pr)
                if pp then
                    local d = (pp - pos).Magnitude
                    -- the prompt's title is the drop's name, e.g. "Unicorn Horn"
                    if name and (pr.ObjectText or "") == name then d = d - 3 end
                    if d < bestD then best, bestD = pr, d end
                end
            end
        end
        return best
    end

    -- No drop data found? Fall back to the "Collect" prompts lying around your farm.
    local usedPrompts = false
    if #list == 0 then
        local center = farm and farm:GetPivot().Position
        local r0 = X.getMyRoot()
        center = center or (r0 and r0.Position)
        for _, pr in ipairs(collectPrompts) do
            if pr.Enabled then
                local pp = X.promptPos(pr)
                -- skip anything that belongs to a pet
                local isPet = false
                local cur = pr.Parent
                for _ = 1, 6 do
                    if not cur or cur == workspace then break end
                    if cur:GetAttribute("PetId") or cur:GetAttribute("Pet") then isPet = true break end
                    cur = cur.Parent
                end
                if pp and not isPet and (not center or (pp - center).Magnitude < 220) then
                    table.insert(list, {pos = pp, name = pr.ObjectText, prompt = pr})
                end
            end
        end
        usedPrompts = true
        log("Pets", "No drop data found, using " .. #list .. " Collect prompt(s) near your farm", #list > 0 and "info" or "warn")
    end
    if #list == 0 then
        petInfo.Text = "No droppings to collect (" .. os.date("%H:%M:%S") .. ")."
        return 0
    end
    petInfo.Text = "Collecting " .. #list .. " dropping(s)..."

    -- 1) remotely: the game's collect message for every dropping in your data, no moving
    local sent = 0
    for _, it in ipairs(list) do
        if it.pen and it.id then
            pcall(rmX.Fire, "ProduceAction", "Collect", it.pen, it.id)
            sent = sent + 1
        end
    end
    if sent > 0 then AIOHUB.wait(1.5) end

    -- 2) whatever still lies in your pens (some drops, e.g. Golden Unicorn Horn, aren't in that
    --    data): press their own "Collect" prompt, first from where you stand (range boosted)
    local center = farm and farm:GetPivot().Position
    local function leftovers()
        local out = {}
        for _, pr in ipairs(collectPrompts) do
            if pr.Parent and pr.Enabled then
                local pp = X.promptPos(pr)
                local isPet = false
                local cur = pr.Parent
                for _ = 1, 6 do
                    if not cur or cur == workspace then break end
                    if cur:GetAttribute("PetId") or cur:GetAttribute("Pet") then isPet = true break end
                    cur = cur.Parent
                end
                if pp and not isPet and (not center or (pp - center).Magnitude < 220) then
                    table.insert(out, {prompt = pr, pos = pp})
                end
            end
        end
        return out
    end
    local function press(pr)
        pcall(function() pr.MaxActivationDistance = math.huge pr.RequiresLineOfSight = false end)
        if not (type(fireproximityprompt) == "function" and pcall(fireproximityprompt, pr)) then
            pcall(function() pr:InputHoldBegin() end)
            if pr.HoldDuration > 0 then AIOHUB.wait(pr.HoldDuration + 0.05) end
            pcall(function() pr:InputHoldEnd() end)
        end
    end
    local _, humX = X.getMyRoot()
    if humX then humX:UnequipTools() end -- Collect prompts hide while you hold a tool
    local rest = leftovers()
    local tried = #rest
    for _, it in ipairs(rest) do press(it.prompt) end
    if #rest > 0 then AIOHUB.wait(1) end

    -- 3) the server refused some from far away: a quick hop to just those, then back
    rest = leftovers()
    local fromHere = math.max(0, tried - #rest)
    local hopped = 0
    if #rest > 0 then
        local r0 = X.getMyRoot()
        local home = r0 and r0.CFrame
        for _, it in ipairs(rest) do
            if it.prompt.Parent and it.prompt.Enabled then
                local r = X.getMyRoot()
                if r then
                    r.AssemblyLinearVelocity = Vector3.zero
                    r.CFrame = CFrame.new(it.pos + Vector3.new(0, 3, 0))
                end
                AIOHUB.wait(0.12)
                press(it.prompt)
                hopped = hopped + 1
                AIOHUB.wait(0.1)
            end
        end
        local r = X.getMyRoot()
        if home and r then
            r.AssemblyLinearVelocity = Vector3.zero
            r.CFrame = home
        end
        AIOHUB.wait(0.5)
    end

    -- 4) the server only accepts a collect within ProduceConfig.Reach (20 studs) of the dropping: go stand
    --    next to the ones still in your data (their spot = pen floor + X/Z) and send it from there
    local far = {}
    for penKey, drops in pairs(readDrops()) do
        local fcf = floors[tonumber(penKey)]
        for _, d in ipairs(type(drops) == "table" and fcf and drops or {}) do
            if type(d) == "table" and type(d.Id) == "string" then
                table.insert(far, {pen = tonumber(penKey), id = d.Id, pos = (fcf * CFrame.new(tonumber(d.X) or 0, 0, tonumber(d.Z) or 0)).Position})
            end
        end
    end
    if #far > 0 then
        local r0 = X.getMyRoot()
        local home = r0 and r0.CFrame
        while #far > 0 do
            local spot = far[1].pos
            local r = X.getMyRoot()
            if not r then break end
            r.AssemblyLinearVelocity = Vector3.zero
            r.CFrame = CFrame.new(spot + Vector3.new(0, 3, 0))
            AIOHUB.wait(0.35) -- let the server see you there
            for i = #far, 1, -1 do
                if (far[i].pos - spot).Magnitude < 14 then
                    pcall(rmX.Fire, "ProduceAction", "Collect", far[i].pen, far[i].id)
                    hopped = hopped + 1
                    table.remove(far, i)
                    AIOHUB.wait(0.04)
                end
            end
            AIOHUB.wait(0.25)
        end
        local r = X.getMyRoot()
        if home and r then
            r.AssemblyLinearVelocity = Vector3.zero
            r.CFrame = home
        end
        AIOHUB.wait(0.5)
    end

    local still = #leftovers()
    local inData = 0
    for _, drops in pairs(readDrops()) do
        if type(drops) == "table" then inData = inData + #drops end
    end
    log("Pets", string.format("Droppings: %d by message, %d by prompt from here, %d by hop%s",
        sent, fromHere, hopped, (still + inData) > 0 and string.format(", %d still left", math.max(still, inData)) or ""),
        (still + inData) == 0 and "ok" or "warn")
    petInfo.Text = string.format("Last collect %s: %d by message, %d needed a hop, %d left.", os.date("%H:%M:%S"), sent, hopped, math.max(still, inData))
    do return sent + hopped end

    -- 2) nearest-first route through the pens
    local root = X.getMyRoot()
    local from = root and root.Position or Vector3.zero
    local done = 0
    local _, humX = X.getMyRoot()
    if humX then humX:UnequipTools() end -- prompts hide while you hold a tool
    while #list > 0 do
        local bi, bd = 1, math.huge
        for i, it in ipairs(list) do
            local d = it.pos and (it.pos - from).Magnitude or 0
            if d < bd then bi, bd = i, d end
        end
        local it = table.remove(list, bi)
        if X.setFarmStatus and farming then X.setFarmStatus("Collecting pet droppings " .. (done + 1)) end
        if it.pos then
            local r = X.getMyRoot()
            if r and (r.Position - it.pos).Magnitude > 6 then
                r.AssemblyLinearVelocity = Vector3.zero
                r.CFrame = CFrame.new(it.pos + Vector3.new(0, 3, 0))
                AIOHUB.wait(0.12)
            end
            from = it.pos
        end
        if it.pen and it.id then pcall(rmX.Fire, "ProduceAction", "Collect", it.pen, it.id) end
        -- also press the dropping's own "Collect" prompt (what you'd do with [E])
        local pr = it.prompt or (it.pos and promptNear(it.pos, it.name))
        if pr then
            if not (type(fireproximityprompt) == "function" and pcall(fireproximityprompt, pr)) then
                pcall(function() pr:InputHoldBegin() end)
                if pr.HoldDuration > 0 then AIOHUB.wait(pr.HoldDuration + 0.05) end
                pcall(function() pr:InputHoldEnd() end)
            end
        end
        done = done + 1
        AIOHUB.wait(0.15)
    end
    AIOHUB.wait(0.8)
    local left = 0
    for _, drops in pairs(readDrops()) do
        if type(drops) == "table" then left = left + #drops end
    end
    log("Pets", string.format("Collected %d pet dropping(s), %d left", done - math.min(left, done), left), left == 0 and "ok" or "warn")
    petInfo.Text = string.format("Last collect %s: %d dropping(s), %d left.", os.date("%H:%M:%S"), done, left)
    return done
end

function collectPetsByPrompt()
    local farm = X.ownFarm and X.ownFarm()
    local root = X.getMyRoot and X.getMyRoot()
    if not root then return 0 end
    local list = words(petWordsBox)
    local found = {}
    local function consider(d)
        if d:IsA("ProximityPrompt") and d.Enabled then
            local txt = (d.ActionText or "") .. " " .. (d.ObjectText or "")
            local low = txt:lower()
            local parentName = d.Parent and d.Parent.Name:lower() or ""
            local skip = low:find("harvest") or low:find("sprinkler") or parentName:find("sprinkler")
            if not skip then
                -- never touch the pets themselves (that would pick them up)
                local cur = d.Parent
                for _ = 1, 6 do
                    if not cur or cur == workspace then break end
                    if cur:GetAttribute("PetId") or cur:GetAttribute("Pet") then skip = true break end
                    cur = cur.Parent
                end
            end
            if not skip and d.Parent and d.Parent.Parent then
                -- also skip anything that lives inside a sprinkler model
                local anc = d:FindFirstAncestorWhichIsA("Model")
                if anc and anc.Name:lower():find("sprinkler") then skip = true end
            end
            if not skip and matchesAny(txt, list) then
                local pos = X.promptPos(d)
                if pos then table.insert(found, {prompt = d, pos = pos, label = txt}) end
            end
        end
    end
    if farm then
        for _, d in ipairs(farm:GetDescendants()) do consider(d) end
    end
    if #found == 0 then
        -- droppings may live outside your farm model: look near your farm instead
        local center = farm and farm:GetPivot().Position or root.Position
        for _, d in ipairs(workspace:GetDescendants()) do
            if d:IsA("ProximityPrompt") then
                local pos = X.promptPos(d)
                if pos and (pos - center).Magnitude < 160 then consider(d) end
            end
        end
    end
    if #found == 0 then
        if os.clock() - noPetLogTime > 60 then
            noPetLogTime = os.clock()
            log("Pets", "No pet droppings with a matching prompt found. Use the Part Inspector on one and add its prompt word to 'Match'.", "warn")
        end
        petInfo.Text = "Nothing to collect right now."
        return 0
    end

    -- nearest-first route
    local done, from = 0, root.Position
    local remaining = found
    while #remaining > 0 and farming ~= nil do
        local bi, bd = 1, math.huge
        for i, it in ipairs(remaining) do
            local d = (it.pos - from).Magnitude
            if d < bd then bi, bd = i, d end
        end
        local it = table.remove(remaining, bi)
        if it.prompt.Parent and it.prompt.Enabled then
            if X.setFarmStatus then X.setFarmStatus("Collecting pet droppings " .. (done + 1) .. "/" .. (#found)) end
            local reach = math.clamp((it.prompt.MaxActivationDistance or 10) - 2, 2, 8)
            local r = X.getMyRoot()
            if r and (r.Position - it.pos).Magnitude > reach then
                if X.isTeleport() or (r.Position - it.pos).Magnitude > 60 then
                    r.AssemblyLinearVelocity = Vector3.zero
                    r.CFrame = CFrame.new(it.pos + Vector3.new(0, 3, 0))
                    AIOHUB.wait(0.15)
                else
                    X.farmMoveTo(it.pos, reach, "pet dropping")
                end
            end
            if type(fireproximityprompt) == "function" and pcall(fireproximityprompt, it.prompt) then
                -- fired
            else
                pcall(function() it.prompt:InputHoldBegin() end)
                if it.prompt.HoldDuration > 0 then AIOHUB.wait(it.prompt.HoldDuration + 0.05) end
                pcall(function() it.prompt:InputHoldEnd() end)
            end
            done = done + 1
            from = it.pos
            AIOHUB.wait(0.08)
        end
    end
    log("Pets", "Collected " .. done .. " pet dropping(s)", "ok")
    petInfo.Text = "Last collect: " .. done .. " dropping(s) at " .. os.date("%H:%M:%S")
    return done
end

-- ===== AUTO BUY (sent straight to the server, no shop screen needed) =====
-- Found in the game's ShopPage code:
--   stock lives in ReplicatedStorage.SeedShopStock / EggShopStock (attributes Stock, Price, Night)
--   what you already bought this restock is the player attribute SeedShopBought / EggShopBought (JSON)
--   buying one = RemoteManager.Fire("BuySeed" / "BuyEgg", itemName), within 28 studs of the shop keeper
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SHOPS = {
    {kind = "Seed", folder = "SeedShopStock", bought = "SeedShopBought", remote = "BuySeed", keeper = "SeedKeeper"},
    {kind = "Egg", folder = "EggShopStock", bought = "EggShopBought", remote = "BuyEgg", keeper = "EggKeeper"},
}
local shopMods = {}
function shopModule(name)
    if shopMods[name] == nil then
        local ok, m = pcall(function()
            return require(ReplicatedStorage:WaitForChild("Modules"):WaitForChild("Utility"):WaitForChild(name, 3))
        end)
        shopMods[name] = ok and m or false
    end
    return shopMods[name] or nil
end

local function crackles()
    local data = player:FindFirstChild("Data")
    local c = data and data:FindFirstChild("Crackles")
    return c and tonumber(c.Value) or 0
end

local function boughtSoFar(shop, folder, itemName)
    local raw = player:GetAttribute(shop.bought)
    local ok, t = pcall(function() return HttpService:JSONDecode(raw) end)
    if not ok or type(t) ~= "table" or t.Period ~= folder:GetAttribute("Period") then return 0 end
    return tonumber(t[itemName]) or 0
end

local function isNight()
    local dn = shopModule("DayNight")
    if dn and type(dn.IsNight) == "function" then
        local ok, res = pcall(dn.IsNight)
        if ok then return res end
    end
    local h = game:GetService("Lighting").ClockTime
    return h < 6 or h >= 18
end

-- Find a wanted item in either shop (accepts "Midnight Pumpkin" or "Midnight Pumpkin Seed")
local function findItem(wanted)
    local w = wanted:lower()
    for _, shop in ipairs(SHOPS) do
        local folder = ReplicatedStorage:FindFirstChild(shop.folder)
        if folder then
            for _, entry in ipairs(folder:GetChildren()) do
                local n = entry.Name:lower()
                if n == w or n == w .. " seed" or n == w .. " egg" then return shop, folder, entry end
            end
        end
    end
    return nil
end

local function itemInfo(shop, folder, entry)
    local stock = tonumber(entry:GetAttribute("Stock")) or 0
    local left = math.max(0, stock - boughtSoFar(shop, folder, entry.Name))
    return {
        stock = stock,
        left = left,
        price = tonumber(entry:GetAttribute("Price")) or 0,
        nightOnly = entry:GetAttribute("Night") == true,
    }
end

local function keeperRoot(shop)
    local world = workspace:FindFirstChild("World")
    local npcs = world and world:FindFirstChild("NPCs")
    if not npcs then return nil end
    for _, npc in ipairs(npcs:GetChildren()) do
        if npc:GetAttribute("Dialogue") == shop.keeper then
            local hrp = npc:FindFirstChild("HumanoidRootPart")
            if hrp and hrp:IsA("BasePart") then return hrp end
        end
    end
    return nil
end

local buying = false
local function buyPass()
    if buying then return 0 end
    buying = true
    local rm = shopModule("RemoteManager")
    if not rm or type(rm.Fire) ~= "function" then
        buying = false
        log("Shop", "Couldn't load the game's RemoteManager", "err")
        buyInfo.Text = "Couldn't load the game's RemoteManager."
        return 0
    end
    local maxEach = math.max(tonumber(buyMaxBox.Text) or 5, 1)
    local report, plan = {}, {}
    local money = crackles()

    -- "all" / "all eggs" / "all seeds" = every item those shops sell
    local wantedList, quiet = {}, false
    for _, w in ipairs(words(buyListBox)) do
        local which = (w == "all" and "both") or (w == "all eggs" and "Egg") or (w == "all seeds" and "Seed") or nil
        if which then
            quiet = true
            for _, shop in ipairs(SHOPS) do
                if which == "both" or which == shop.kind then
                    local folder = ReplicatedStorage:FindFirstChild(shop.folder)
                    if folder then
                        for _, entry in ipairs(folder:GetChildren()) do table.insert(wantedList, entry.Name) end
                    end
                end
            end
        else
            table.insert(wantedList, w)
        end
    end
    -- most expensive first, so the best items get your money
    table.sort(wantedList, function(x, y)
        local _, _, ex = findItem(x)
        local _, _, ey = findItem(y)
        local px = ex and tonumber(ex:GetAttribute("Price")) or 0
        local py = ey and tonumber(ey:GetAttribute("Price")) or 0
        return px > py
    end)

    -- 1) work out what to buy, grouped by shop
    local seenItem = {}
    for _, wanted in ipairs(wantedList) do
        local shop, folder, entry = findItem(wanted)
        if entry and seenItem[entry] then
            shop = nil
            wanted = nil
        elseif entry then
            seenItem[entry] = true
        end
        if not wanted then
            -- duplicate, skip
        elseif not shop then
            table.insert(report, wanted .. ": not sold right now")
        else
            local info = itemInfo(shop, folder, entry)
            if info.stock <= 0 then
                if not quiet then table.insert(report, entry.Name .. ": no stock") end
            elseif info.left <= 0 then
                if not quiet then table.insert(report, entry.Name .. ": you bought them all") end
            elseif info.nightOnly and not isNight() then
                table.insert(report, entry.Name .. ": night only")
            else
                local canAfford = info.price > 0 and math.floor(money / info.price) or info.left
                local n = math.min(info.left, maxEach, canAfford)
                if n <= 0 then
                    table.insert(report, entry.Name .. ": need C$ " .. info.price)
                else
                    money = money - n * info.price
                    plan[shop] = plan[shop] or {}
                    table.insert(plan[shop], {entry = entry, folder = folder, count = n, before = info.left})
                end
            end
        end
    end

    -- 2) wait for free time, then go to each keeper, buy, come back
    if next(plan) ~= nil then
        buyInfo.Text = "Waiting for free time..."
        if not Scheduler.acquire("Shop", 180) then
            buying = false
            log("Shop", "Character was busy for 3 min, will try again next check", "warn")
            return 0
        end
    end
    local totalBought = 0
    local root = X.getMyRoot and X.getMyRoot()
    local homeCF = root and root.CFrame
    for shop, items in pairs(plan) do
        local keeper = keeperRoot(shop)
        local r = X.getMyRoot()
        if keeper and r and (keeper.Position - r.Position).Magnitude > 20 then
            local offset = keeper.CFrame.LookVector * 6
            r.AssemblyLinearVelocity = Vector3.zero
            r.CFrame = CFrame.lookAt(keeper.Position + offset + Vector3.new(0, 1, 0), keeper.Position)
            if X.setFarmStatus and farming then X.setFarmStatus("Buying at the " .. shop.kind:lower() .. " shop") end
            AIOHUB.wait(0.5)
        elseif not keeper then
            log("Shop", "Couldn't find the " .. shop.keeper .. " NPC, trying from here", "warn")
        end
        for _, it in ipairs(items) do
            for _ = 1, it.count do
                pcall(rm.Fire, shop.remote, it.entry.Name)
                AIOHUB.wait(0.12)
            end
        end
        AIOHUB.wait(1.2) -- let the server answer before checking
        for _, it in ipairs(items) do
            local after = itemInfo(shop, it.folder, it.entry).left
            local got = math.max(0, it.before - after)
            totalBought = totalBought + got
            table.insert(report, string.format("%s: bought %d/%d", it.entry.Name, got, it.count))
            if got == 0 then
                log("Shop", it.entry.Name .. ": purchase didn't go through (too far from keeper or not enough C$?)", "warn")
            end
        end
    end
    -- back to where we were
    if homeCF and next(plan) ~= nil then
        local r = X.getMyRoot()
        if r then
            r.AssemblyLinearVelocity = Vector3.zero
            r.CFrame = homeCF
        end
    end

    Scheduler.release("Shop")
    buyInfo.Text = os.date("%H:%M:%S") .. "  ·  C$ " .. crackles() .. "\n" .. table.concat(report, "\n")
    log("Shop", table.concat(report, " | "), totalBought > 0 and "ok" or "info")
    buying = false
    return totalBought
end

local function startAutoBuy()
    if autoBuying then return end
    autoBuying = true
    updatePageUI()
    log("Shop", "Auto buy on: " .. buyListBox.Text, "ok")
    buyThread = AIOHUB.spawn(function()
        while autoBuying do
            pcall(buyPass)
            Scheduler.release("Shop")
            buying = false
            local every = math.max(tonumber(buyEveryBox.Text) or 20, 3)
            local t0 = os.clock()
            while autoBuying and os.clock() - t0 < every do AIOHUB.wait(0.5) end
        end
    end)
end
function stopAutoBuy()
    if autoBuying then log("Shop", "Auto buy off") end
    autoBuying = false
    updatePageUI()
end

-- ===== Export the shop's code, so buying can be done directly (no shop screen needed) =====
local function exportCode(keywords, fileName, what, infoLabel)
    if type(decompile) ~= "function" then
        notify("Executor can't decompile", true)
        return
    end
    local out, count = {}, 0
    local roots = {game:GetService("ReplicatedStorage"), game:GetService("StarterPlayer"), game:GetService("StarterGui")}
    local ps = player:FindFirstChild("PlayerScripts")
    if ps then table.insert(roots, ps) end
    local pg = player:FindFirstChild("PlayerGui")
    if pg then table.insert(roots, pg) end
    local seen = {}
    for _, r in ipairs(roots) do
        for _, d in ipairs(r:GetDescendants()) do
            if (d:IsA("ModuleScript") or d:IsA("LocalScript")) and not seen[d] then
                local n = d.Name:lower()
                for _, k in ipairs(keywords) do
                    if n:find(k, 1, true) then
                        seen[d] = true
                        local ok, src = pcall(decompile, d)
                        table.insert(out, "-- ===== " .. d:GetFullName() .. " =====\n" .. (ok and tostring(src) or ("-- decompile failed: " .. tostring(src))))
                        count = count + 1
                        break
                    end
                end
            end
        end
    end
    local text = table.concat(out, "\n\n")
    if type(writefile) == "function" then
        pcall(function()
            if type(makefolder) == "function" then pcall(makefolder, "TempusAeternum") end
            writefile("TempusAeternum/" .. fileName, text)
        end)
    end
    if type(setclipboard) == "function" then pcall(setclipboard, text) end
    notify("Exported " .. count .. " " .. what .. " scripts")
    log("Export", "Exported " .. count .. " scripts to TempusAeternum/" .. fileName .. " (also copied)", "ok")
    infoLabel.Text = "Exported " .. count .. " scripts to\nTempusAeternum/" .. fileName .. "\n(also on your clipboard)"
end

-- ===== AUTO BREEDER =====
-- Feeds every pet in your pens the SAME food (the one you have the most of, or the one you typed),
-- by holding that food and using each pet's feed prompt.
local NOT_FOOD = {"sword", "scythe", "sprinkler", " seed", " egg", "watering", "shovel", "axe", "pickaxe", "fishing", "bucket"}
local function stackOf(tool)
    for _, a in ipairs({"Amount", "Count", "Stack", "Quantity", "Qty"}) do
        local v = tonumber(tool:GetAttribute(a))
        if v then return v end
    end
    local num = tonumber(tool.Name:match("[xX](%d+)%s*$"))
    return num or 1
end
local function baseName(tool)
    return (tool.Name:gsub("%s*[xX]%d+%s*$", ""))
end

local function pickFood()
    local want = breedFoodBox.Text:match("^%s*(.-)%s*$"):lower()
    local totals, sample = {}, {}
    local function scan(container)
        if not container then return end
        for _, t in ipairs(container:GetChildren()) do
            if t:IsA("Tool") then
                local n = baseName(t)
                local low = n:lower()
                local excluded = false
                for _, bad in ipairs(NOT_FOOD) do
                    if low:find(bad, 1, true) then excluded = true break end
                end
                if want ~= "" and want ~= "auto" then excluded = (low ~= want) end
                if not excluded then
                    totals[n] = (totals[n] or 0) + stackOf(t)
                    sample[n] = sample[n] or t
                end
            end
        end
    end
    scan(player.Character)
    scan(player:FindFirstChild("Backpack"))
    local best, bestCount = nil, 0
    for n, c in pairs(totals) do
        if c > bestCount then best, bestCount = n, c end
    end
    return best, bestCount, best and sample[best]
end

local function holdFood(name)
    local char = player.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hum then return nil end
    local held = char:FindFirstChildOfClass("Tool")
    if held and baseName(held) == name then return held end
    local bp = player:FindFirstChild("Backpack")
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") and baseName(t) == name then
                hum:EquipTool(t)
                AIOHUB.wait(0.25)
                return t
            end
        end
    end
    return nil
end

local function feedPrompts()
    local farm = X.ownFarm and X.ownFarm()
    local list = words(breedWordsBox)
    local found = {}
    local function consider(d)
        if d:IsA("ProximityPrompt") then
            local txt = ((d.ActionText or "") .. " " .. (d.ObjectText or "")):lower()
            if matchesAny(txt, list) then
                local pos = X.promptPos(d)
                if pos then table.insert(found, {prompt = d, pos = pos}) end
            end
        end
    end
    if farm then for _, d in ipairs(farm:GetDescendants()) do consider(d) end end
    if #found == 0 then
        local root = X.getMyRoot()
        local center = farm and farm:GetPivot().Position or (root and root.Position)
        if center then
            for _, d in ipairs(workspace:GetDescendants()) do
                if d:IsA("ProximityPrompt") then
                    local pos = X.promptPos(d)
                    if pos and (pos - center).Magnitude < 160 then consider(d) end
                end
            end
        end
    end
    return found
end

local function moveNear(pos, reach)
    local r = X.getMyRoot()
    if not r or (r.Position - pos).Magnitude <= reach then return end
    if X.isTeleport() or (r.Position - pos).Magnitude > 60 then
        r.AssemblyLinearVelocity = Vector3.zero
        r.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0))
        AIOHUB.wait(0.15)
    else
        X.farmMoveTo(pos, reach, "pet")
    end
end

local feedingNow = false
local function feedPets()
    -- The pen page's Feed button: RemoteManager.Fire("FeedPicked", penIndex, {petIds}, foodName, perPet)
    -- Pets already "in love" are skipped (BreedConfig.InLove), like the game does.
    if feedingNow then return 0 end
    feedingNow = true
    local RSv = game:GetService("ReplicatedStorage")
    local function meta(name)
        local ok, m = pcall(function() return require(RSv.Modules.Metadata:WaitForChild(name, 3)) end)
        return ok and m or nil
    end
    local rm = shopModule("RemoteManager")
    local fd = shopModule("FieldData")
    local breed = meta("BreedConfig")
    local fc = meta("FarmConfig")
    if not (rm and fd) then
        breedInfo.Text = "Couldn't load the game's modules."
        feedingNow = false
        return 0
    end

    -- your crops (food), from Data.Crops
    local data = player:FindFirstChild("Data")
    local cropsVal = data and data:FindFirstChild("Crops")
    local crops = {}
    if cropsVal and cropsVal.Value ~= "" then
        local ok, t = pcall(function() return HttpService:JSONDecode(cropsVal.Value) end)
        if ok and type(t) == "table" then
            for n, c in pairs(t) do
                c = math.floor(tonumber(c) or 0)
                if type(n) == "string" and c > 0 then crops[n] = c end
            end
        end
    end
    local want = breedFoodBox.Text:match("^%s*(.-)%s*$")
    local food, count = nil, 0
    if want == "" or want:lower() == "auto" then
        for n, c in pairs(crops) do
            if c > count then food, count = n, c end
        end
    else
        for n, c in pairs(crops) do
            if n:lower() == want:lower() then food, count = n, c end
        end
    end
    if not food then
        breedInfo.Text = os.date("%H:%M") .. "  No food crops in your inventory" ..
            ((want ~= "" and want:lower() ~= "auto") and (" named '" .. want .. "'") or "") .. "."
        log("Breeder", "No food to feed with", "warn")
        feedingNow = false
        return 0
    end

    -- hungry pets per pen (not already in love)
    local now = workspace:GetServerTimeNow()
    local fp = data and data:FindFirstChild("FieldPets")
    local okD, pens = pcall(fd.Decode, fp and fp.Value)
    if not okD or type(pens) ~= "table" then pens = {} end
    local plan, total = {}, 0
    for penIndex, list in pairs(pens) do
        local garden = fc and fc.IsGarden and fc.IsGarden(penIndex)
        if not garden and type(list) == "table" then
            local ids = {}
            for _, e in ipairs(list) do
                local inLove = breed and breed.InLove and select(2, pcall(breed.InLove, e, now)) == true
                if e.Kind == "Pet" and e.Id and not inLove and total < count then
                    table.insert(ids, e.Id)
                    total = total + 1
                end
            end
            if #ids > 0 then table.insert(plan, {pen = penIndex, ids = ids}) end
        end
    end
    if total == 0 then
        breedInfo.Text = os.date("%H:%M") .. "  No hungry pets (all in love or none in your pens)."
        feedingNow = false
        return 0
    end

    -- Remote only: the pen window's Feed message for every pen, no moving
    local function foodLeft()
        local v = data and data:FindFirstChild("Crops")
        if not v or v.Value == "" then return 0 end
        local ok, t = pcall(function() return HttpService:JSONDecode(v.Value) end)
        return ok and type(t) == "table" and math.floor(tonumber(t[food]) or 0) or 0
    end
    local before = foodLeft()
    for _, job in ipairs(plan) do
        pcall(rm.Fire, "FeedPicked", job.pen, job.ids, food, 1)
        AIOHUB.wait(0.2)
    end
    AIOHUB.wait(2)
    local used = math.max(0, before - foodLeft())
    breedInfo.Text = string.format("%s  Sent feed for %d pet(s) with %s remotely (%d pen(s)), %d %s used.\nNext feed at %s.",
        os.date("%H:%M"), total, food, #plan, used, food,
        os.date("%H:%M", os.time() + math.floor((tonumber(breedEveryBox.Text) or 15) * 60)))
    log("Breeder", string.format("Sent feed for %d pet(s) with %s remotely (%d used)", total, food, used), used > 0 and "ok" or "warn")
    feedingNow = false
    do return total end

    -- 2) stand in each pen and feed
    breedInfo.Text = "Waiting for free time..."
    if not Scheduler.acquire("Breeder", 300) then
        log("Breeder", "Character was busy for 5 min, trying again in a minute", "warn")
        nextFeedAt = os.clock() + 60
        feedingNow = false
        return 0
    end
    local root = X.getMyRoot()
    local home = root and root.CFrame
    local farm = X.ownFarm and X.ownFarm()
    for _, job in ipairs(plan) do
        -- stand in the pen first (the game has a feed reach)
        if farm then
            for _, child in ipairs(farm:GetChildren()) do
                local fcf = child:GetAttribute("Floor")
                if child:GetAttribute("PenIndex") == job.pen and typeof(fcf) == "CFrame" then
                    local r = X.getMyRoot()
                    if r then
                        r.AssemblyLinearVelocity = Vector3.zero
                        r.CFrame = CFrame.new(fcf.Position + Vector3.new(0, 3, 0))
                    end
                    AIOHUB.wait(0.3)
                    break
                end
            end
        end
        pcall(rm.Fire, "FeedPicked", job.pen, job.ids, food, 1)
        AIOHUB.wait(0.4)
    end
    if home then
        local r = X.getMyRoot()
        if r then r.AssemblyLinearVelocity = Vector3.zero r.CFrame = home end
    end
    Scheduler.release("Breeder")
    breedInfo.Text = string.format("%s  Fed %d pet(s) with %s (%d pen(s)).\nNext feed at %s.", os.date("%H:%M"), total, food, #plan,
        os.date("%H:%M", os.time() + math.floor((tonumber(breedEveryBox.Text) or 15) * 60)))
    log("Breeder", string.format("Fed %d pet(s) with %s", total, food), "ok")
    feedingNow = false
    return total
end

local function startBreeder()
    if breeding then return end
    breeding = true
    updatePageUI()
    nextFeedAt = 0
    log("Breeder", "Auto breeder on (every " .. breedEveryBox.Text .. " min)", "ok")
    AIOHUB.spawn(function()
        while breeding do
            if os.clock() >= nextFeedAt then
                pcall(feedPets)
                Scheduler.release("Breeder")
                feedingNow = false
                nextFeedAt = os.clock() + math.max(tonumber(breedEveryBox.Text) or 15, 1) * 60
            end
            AIOHUB.wait(1)
        end
    end)
end
local function stopBreeder()
    if breeding then log("Breeder", "Auto breeder off") end
    breeding = false
    updatePageUI()
end
stopAutoBreed = stopBreeder

-- ===== HATCHERY =====
-- From the game's EggPlacer: placing an egg = RemoteManager.Fire("PlaceEgg", penIndex, x, z)
-- while holding the egg, where x / z are on the pen floor (within its Area), inside PlaceReach,
-- at least EggGap away from other eggs, and only while the pen has room (PenCapacity).
local function metaModule(name)
    local key = "meta_" .. name
    if shopMods[key] == nil then
        local ok, m = pcall(function()
            return require(ReplicatedStorage:WaitForChild("Modules"):WaitForChild("Metadata"):WaitForChild(name, 3))
        end)
        shopMods[key] = ok and m or false
    end
    return shopMods[key] or nil
end

local function hatchPen()
    -- "2" means the pet pen the game shows as "Pen 2" (gardens and pens are numbered
    -- together inside the game, so its real pen index is usually different)
    local farm = X.ownFarm and X.ownFarm()
    if not farm then return nil end
    local n = tonumber(hatchPenBox.Text:match("(%d+)")) or 2
    local fc = metaModule("FarmConfig")
    local function info(obj)
        local idx, fcf = obj:GetAttribute("PenIndex"), obj:GetAttribute("Floor")
        if type(idx) == "number" and typeof(fcf) == "CFrame" then return idx, fcf, obj:GetAttribute("Area") end
        return nil
    end
    -- 1) the pen named "Pen N"
    for _, d in ipairs(farm:GetDescendants()) do
        if d.Name == "Pen " .. n then
            local cur = d
            for _ = 1, 4 do
                if not cur or cur == farm then break end
                local idx, fcf, area = info(cur)
                if idx then return cur, idx, fcf, area end
                cur = cur.Parent
            end
            -- the named model has no pen data: use the pen whose floor it sits on
            local pos = d:IsA("Model") and d:GetPivot().Position or (d:IsA("BasePart") and d.Position)
            if pos then
                local best, bestD = nil, 40
                for _, c in ipairs(farm:GetChildren()) do
                    local idx, fcf, area = info(c)
                    if idx then
                        local dist = (fcf.Position - pos).Magnitude
                        if dist < bestD then best, bestD = {c, idx, fcf, area}, dist end
                    end
                end
                if best then return best[1], best[2], best[3], best[4] end
            end
        end
    end
    -- 2) otherwise: the N-th pet pen (gardens skipped), in the game's order
    local pens = {}
    for _, c in ipairs(farm:GetChildren()) do
        local idx, fcf, area = info(c)
        if idx and not (fc and fc.IsGarden and fc.IsGarden(idx)) then
            table.insert(pens, {c, idx, fcf, area})
        end
    end
    table.sort(pens, function(a, b) return a[2] < b[2] end)
    local pick = pens[n]
    if pick then return pick[1], pick[2], pick[3], pick[4] end
    return nil
end

local function penEntries(idx)
    local fd = shopModule("FieldData")
    local data = player:FindFirstChild("Data")
    local fp = data and data:FindFirstChild("FieldPets")
    if not fd or not fp then return {} end
    local ok, decoded = pcall(fd.Decode, fp.Value)
    if not ok or type(decoded) ~= "table" then return {} end
    return decoded[idx] or {}
end

local function eggTools()
    local wanted = {}
    for _, w in ipairs(words(hatchEggsBox)) do wanted[w] = true end
    local list = {}
    local function scan(container)
        if not container then return end
        for _, t in ipairs(container:GetChildren()) do
            if t:IsA("Tool") and t:GetAttribute("Egg") then
                local n = baseName(t):lower()
                if wanted[n] then table.insert(list, t) end
            end
        end
    end
    scan(player.Character)
    scan(player:FindFirstChild("Backpack"))
    return list
end

local function firePrompt(pr)
    if type(fireproximityprompt) == "function" and pcall(fireproximityprompt, pr) then return end
    pcall(function() pr:InputHoldBegin() end)
    if pr.HoldDuration > 0 then AIOHUB.wait(pr.HoldDuration + 0.05) end
    pcall(function() pr:InputHoldEnd() end)
end

-- prompts on things standing in the hatch pen
local function penPrompts(floorCF, area, wordList)
    local found = {}
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("ProximityPrompt") and d.Enabled then
            local pos = X.promptPos(d)
            if pos then
                local lp = floorCF:PointToObjectSpace(pos)
                if math.abs(lp.X) <= area.X + 2 and math.abs(lp.Z) <= area.Y + 2 and lp.Y > -3 and lp.Y < 15 then
                    local txt = ((d.ActionText or "") .. " " .. (d.ObjectText or "")):lower()
                    if matchesAny(txt, wordList) then table.insert(found, {prompt = d, pos = pos, text = txt}) end
                end
            end
        end
    end
    return found
end

local hatchBusy = false
local function hatchPass()
    if hatchBusy then return end
    hatchBusy = true
    local pen, idx, floorCF, area = hatchPen()
    if not pen or typeof(area) ~= "Vector2" then
        hatchInfo.Text = "Pen " .. hatchPenBox.Text .. " wasn't found in your farm."
        log("Hatchery", "Pen " .. hatchPenBox.Text .. " not found", "err")
        hatchBusy = false
        return
    end
    local fc = metaModule("FarmConfig")
    local rm = shopModule("RemoteManager")
    if not (fc and rm) then
        hatchInfo.Text = "Couldn't load the game's modules."
        hatchBusy = false
        return
    end
    if fc.IsGarden and fc.IsGarden(idx) then
        hatchInfo.Text = "Pen " .. idx .. " is a garden. Pick a pet pen."
        hatchBusy = false
        return
    end
    local eggs = eggTools()
    -- eggs hatch on their own (the server turns them into pets when HatchTime is up)
    local hatchList = {}
    local entries = penEntries(idx)
    local pickList = {}
    for _, e in ipairs(entries) do
        if e.Kind == "Pet" and e.Id then table.insert(pickList, e) end
    end
    local capacity = tonumber(fc.PenCapacity) or 6
    local free = capacity - #entries
    if #hatchList == 0 and #pickList == 0 and (#eggs == 0 or free <= 0) then
        local eggCount = 0
        for _, e in ipairs(entries) do if e.Kind == "Egg" then eggCount = eggCount + 1 end end
        hatchInfo.Text = string.format("%s  Pen %d: %d/%d used, %d egg(s) growing.\n%s", os.date("%H:%M:%S"), idx,
            #entries, capacity, eggCount, #eggs == 0 and "No Basic / Silver eggs in your bag." or "Pen is full.")
        hatchBusy = false
        return
    end

    hatchInfo.Text = "Waiting for free time..."
    if not Scheduler.acquire("Hatchery", 180) then hatchBusy = false return end
    local root = X.getMyRoot()
    local home = root and root.CFrame
    local reach = tonumber(fc.PlaceReach) or 12
    local function goTo(worldPos)
        local r = X.getMyRoot()
        if r and (r.Position - worldPos).Magnitude > reach - 3 then
            r.AssemblyLinearVelocity = Vector3.zero
            r.CFrame = CFrame.new(worldPos + Vector3.new(0, 3, 0))
            AIOHUB.wait(0.2)
        end
    end
    local hatched, picked, placed = 0, 0, 0

    -- 1) hatch ready eggs
    local _, hum = X.getMyRoot()
    if hum then hum:UnequipTools() end
    for _, it in ipairs(hatchList) do
        goTo(it.pos)
        firePrompt(it.prompt)
        hatched = hatched + 1
        AIOHUB.wait(0.3)
    end
    if hatched > 0 then AIOHUB.wait(1) end

    -- 2) pets in the pen -> your Backpack (the game's own "PickUpPet" message)
    if #pickList > 0 then
        goTo(floorCF.Position)
        for _, e in ipairs(pickList) do
            pcall(rm.Fire, "PickUpPet", idx, e.Id)
            picked = picked + 1
            AIOHUB.wait(0.35)
        end
        AIOHUB.wait(0.8)
    end

    -- 3) place eggs in the free spots
    entries = penEntries(idx)
    free = capacity - #entries
    local gap = (tonumber(fc.EggGap) or 3) + 0.4
    local taken = {}
    for _, e in ipairs(entries) do
        if e.X and e.Z then table.insert(taken, Vector2.new(e.X, e.Z)) end
    end
    local spots = {}
    local x = -area.X + 1
    while x <= area.X - 1 do
        local z = -area.Y + 1
        while z <= area.Y - 1 do
            local ok = true
            local v = Vector2.new(x, z)
            for _, t in ipairs(taken) do
                if (t - v).Magnitude < gap then ok = false break end
            end
            if ok then table.insert(spots, v) end
            z = z + gap
        end
        x = x + gap
    end
    local si = 1
    while free > 0 and si <= #spots do
        local list = eggTools()
        if #list == 0 then break end
        local egg = list[1]
        local spot = spots[si]
        si = si + 1
        local blocked = false
        for _, t in ipairs(taken) do
            if (t - spot).Magnitude < gap then blocked = true break end
        end
        if not blocked then
            if hum and egg.Parent ~= player.Character then
                hum:EquipTool(egg)
                AIOHUB.wait(0.25)
            end
            goTo(floorCF:PointToWorldSpace(Vector3.new(spot.X, 0, spot.Y)))
            local before = #penEntries(idx)
            pcall(rm.Fire, "PlaceEgg", idx, spot.X, spot.Y)
            AIOHUB.wait(0.6)
            if #penEntries(idx) > before then
                placed = placed + 1
                free = free - 1
                table.insert(taken, spot)
            end
        end
    end
    if hum then hum:UnequipTools() end
    if home then
        local r = X.getMyRoot()
        if r then r.AssemblyLinearVelocity = Vector3.zero r.CFrame = home end
    end
    Scheduler.release("Hatchery")

    local msg = string.format("%s  Hatched %d, picked up %d pet(s), placed %d egg(s).", os.date("%H:%M:%S"), hatched, picked, placed)
    if #hatchList == 0 and picked == 0 and placed == 0 then
        msg = msg .. "\nIf eggs never hatch, send me the Part Inspector info of a ready egg."
    end
    hatchInfo.Text = msg
    log("Hatchery", msg:gsub("\n", " "), (hatched + picked + placed) > 0 and "ok" or "info")
    hatchBusy = false
end

local function startHatchery()
    if hatching then return end
    hatching = true
    updatePageUI()
    log("Hatchery", "Hatchery on (pen " .. hatchPenBox.Text .. ": " .. hatchEggsBox.Text .. ")", "ok")
    AIOHUB.spawn(function()
        while hatching do
            pcall(hatchPass)
            Scheduler.release("Hatchery")
            hatchBusy = false
            local t0 = os.clock()
            while hatching and os.clock() - t0 < 15 do AIOHUB.wait(0.5) end
        end
    end)
end
local function stopHatchery()
    if hatching then log("Hatchery", "Hatchery off") end
    hatching = false
    updatePageUI()
end
stopHatch = stopHatchery

-- ===== MONARCH SHARDS =====
-- Shards: Workspace.World.RitualShards.ShardPickup (prompt "Monarch Shard - Take")
-- Altar:  Workspace.World.Map.Level2Cave.MonarchAltar.PromptSpot (prompt "Monarch's Altar - Place Shards")
local function promptsMatching(root, objectWord, actionWord)
    local list = {}
    if not root then return list end
    for _, d in ipairs(root:GetDescendants()) do
        if d:IsA("ProximityPrompt") and d.Enabled
            and (d.ObjectText or ""):lower():find(objectWord, 1, true)
            and (d.ActionText or ""):lower():find(actionWord, 1, true) then
            local pos = X.promptPos(d)
            if pos then table.insert(list, {prompt = d, pos = pos}) end
        end
    end
    return list
end
local function shardPrompts()
    local world = workspace:FindFirstChild("World")
    local folder = world and world:FindFirstChild("RitualShards")
    local list = promptsMatching(folder, "shard", "take")
    if #list == 0 then list = promptsMatching(workspace, "shard", "take") end
    return list
end
local function altarPrompt()
    local world = workspace:FindFirstChild("World")
    local map = world and world:FindFirstChild("Map")
    local altar = map and map:FindFirstChild("MonarchAltar", true)
    local list = promptsMatching(altar, "altar", "place")
    if #list == 0 then list = promptsMatching(workspace, "altar", "place") end
    return list[1]
end
function SH.altarSpot()
    local world = workspace:FindFirstChild("World")
    local map = world and world:FindFirstChild("Map")
    local altar = map and map:FindFirstChild("MonarchAltar", true)
    if altar then
        local spot = altar:FindFirstChild("PromptSpot", true)
        if spot and spot:IsA("BasePart") then return spot.Position end
        local ok, piv = pcall(altar.GetPivot, altar)
        if ok then return piv.Position end
    end
    local a = altarPrompt()
    return a and a.pos
end
local function tpTo(pos)
    local r = X.getMyRoot()
    if not r then return end
    r.AssemblyLinearVelocity = Vector3.zero
    r.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0))
end

-- ===== MONARCH BOSS =====
local function findBoss()
    local name = SH.bossBox.Text:match("^%s*(.-)%s*$")
    if name == "" then return nil end
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("Model") and d.Name == name and d:FindFirstChildWhichIsA("BasePart", true)
            and not Players:GetPlayerFromCharacter(d) then
            return d
        end
    end
    return nil
end

-- boss HP from its Humanoid, or from the "15000/15000" health bar text
local function bossHP(boss)
    local h = boss:FindFirstChildOfClass("Humanoid")
    if h then return h.Health, h.MaxHealth end
    for _, d in ipairs(boss:GetDescendants()) do
        if d:IsA("TextLabel") then
            local a, b = d.Text:gsub(",", ""):match("(%d+)%s*/%s*(%d+)")
            if a then return tonumber(a), tonumber(b) end
        end
    end
    local hp = tonumber(boss:GetAttribute("Health") or boss:GetAttribute("HP"))
    return hp, tonumber(boss:GetAttribute("MaxHealth"))
end

local function bossAlive(boss)
    if not boss or not boss.Parent then return false end
    local hp = bossHP(boss)
    return hp == nil or hp > 0
end

local function equipNamed(name)
    local char = player.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hum then return nil end
    local held = char:FindFirstChildOfClass("Tool")
    if held and held.Name == name then return held end
    local bp = player:FindFirstChild("Backpack")
    local tool = bp and bp:FindFirstChild(name)
    if tool and tool:IsA("Tool") then
        hum:EquipTool(tool)
        AIOHUB.wait(0.2)
        return tool
    end
    return held
end

-- Hover just above the boss's head and swing until it dies
local function fightBoss(boss)
    local weaponName = SH.weaponBox.Text:match("^%s*(.-)%s*$")
    local hover = tonumber(SH.hoverBox.Text) or 3
    log("Shards", "Boss " .. boss.Name .. " is up, fighting it", "ok")
    local hoverConn = AIOHUB.on(game:GetService("RunService").Heartbeat, function()
        local r = X.getMyRoot()
        if not (r and boss.Parent) then return end
        local ok, cf, size = pcall(boss.GetBoundingBox, boss)
        if not ok then return end
        local top = cf.Position + Vector3.new(0, size.Y / 2 + hover, 0)
        r.AssemblyLinearVelocity = Vector3.zero
        r.AssemblyAngularVelocity = Vector3.zero
        r.CFrame = CFrame.new(top) * (r.CFrame - r.CFrame.Position)
    end)
    local t0 = os.clock()
    local swings = 0
    while not SH.stop and bossAlive(boss) and os.clock() - t0 < 300 do
        local _, myHum = X.getMyRoot()
        if not myHum or myHum.Health <= 0 then
            shardInfo.Text = "You died, waiting to respawn..."
            AIOHUB.wait(2)
        else
            local tool = equipNamed(weaponName)
            local dur, durMax = Scheduler.durability(tool)
            local minDur = tonumber(SH.minDurBox.Text) or 500
            if dur and dur < minDur then
                shardInfo.Text = string.format("Stopped: %s durability %d/%d is below %d", weaponName, dur, durMax or dur, minDur)
                log("Shards", shardInfo.Text, "warn")
                notify("Weapon durability low (" .. dur .. ")", true)
                SH.lowDurability = true
                break
            end
            local okB, bcf = pcall(boss.GetBoundingBox, boss)
            SH.swing(tool, okB and bcf.Position or nil)
            swings = swings + 1
            local hp, maxHp = bossHP(boss)
            shardInfo.Text = string.format("Fighting %s%s  ·  %d swings", boss.Name,
                hp and string.format(" (%d/%d)", hp, maxHp or hp) or "", swings)
            AIOHUB.wait(0.1)
        end
    end
    hoverConn:Disconnect()
    local _, hEnd = X.getMyRoot()
    if hEnd then hEnd:UnequipTools() end
    local won = not bossAlive(boss)
    if SH.lowDurability then
        SH.lowDurability = false
        AIOHUB.defer(function() if stopShardsFn then stopShardsFn() end end)
    end
    log("Shards", (won and "Boss down after " or "Stopped fighting after ") .. math.floor(os.clock() - t0) .. "s", won and "ok" or "warn")
    return won
end

-- Shards go first: claiming priority makes the Zone Hunter (and others) step aside
-- at their next check, then we take the character. Released right after.
function SH.claim(timeout)
    if not Scheduler.priority then Scheduler.priority = "Shards" end
    local ok = Scheduler.acquire("Shards", timeout or 120)
    if not ok and Scheduler.priority == "Shards" then Scheduler.priority = nil end
    return ok
end
function SH.unclaim()
    Scheduler.release("Shards")
    if Scheduler.priority == "Shards" then Scheduler.priority = nil end
end

local shardBusy = false
local function shardPass()
    if shardBusy then return end
    shardBusy = true
    SH.stop = false
    -- boss already summoned (by you or someone else)? fight it first (not in shards-only mode)
    local boss = not SH.shardsOnly and findBoss() or nil
    if boss and bossAlive(boss) then
        shardInfo.Text = "Boss found, waiting for free time..."
        if SH.claim(120) then
            local r0 = X.getMyRoot()
            local home0 = r0 and r0.CFrame
            fightBoss(boss)
            local r1 = X.getMyRoot()
            if r1 and home0 then r1.AssemblyLinearVelocity = Vector3.zero r1.CFrame = home0 end
            SH.unclaim()
        end
        shardBusy = false
        return
    end
    local shards = shardPrompts()
    local altar = altarPrompt()
    if #shards == 0 and not altar then
        shardInfo.Text = os.date("%H:%M:%S") .. "  No shards or altar found right now."
        shardBusy = false
        return
    end
    if #shards == 0 then
        shardInfo.Text = os.date("%H:%M:%S") .. "  No shards lying around right now."
        shardBusy = false
        return
    end
    shardInfo.Text = "Waiting for free time..."
    if not SH.claim(120) then shardBusy = false return end
    local root = X.getMyRoot()
    local home = root and root.CFrame
    local _, hum = X.getMyRoot()
    if hum then hum:UnequipTools() end -- prompts can be hidden while holding a tool
    AIOHUB.wait(0.2)

    -- 1) pick up every shard, nearest first
    local taken, from = 0, root and root.Position or shards[1].pos
    while #shards > 0 do
        local bi, bd = 1, math.huge
        for i, it in ipairs(shards) do
            local d = (it.pos - from).Magnitude
            if d < bd then bi, bd = i, d end
        end
        local it = table.remove(shards, bi)
        if it.prompt.Parent and it.prompt.Enabled then
            shardInfo.Text = "Taking shard " .. (taken + 1) .. "..."
            tpTo(it.pos)
            AIOHUB.wait(0.25)
            firePrompt(it.prompt)
            taken = taken + 1
            AIOHUB.wait(0.3)
        end
        from = it.pos
    end

    -- 2) put them in the altar (skipped in shards-only mode)
    local placed = 0
    altar = altarPrompt()
    if altar and taken > 0 and not SH.shardsOnly then
        shardInfo.Text = "Placing shards in the altar..."
        tpTo(altar.pos)
        AIOHUB.wait(0.4)
        for _ = 1, 10 do
            if not (altar.prompt.Parent and altar.prompt.Enabled) then break end
            firePrompt(altar.prompt)
            placed = placed + 1
            AIOHUB.wait(0.5)
        end
    end

    -- 3) the altar summons the boss: wait for it, then fight
    if placed > 0 then
        shardInfo.Text = "Waiting for the boss to appear..."
        local boss2 = nil
        local w0 = os.clock()
        while os.clock() - w0 < 15 do
            boss2 = findBoss()
            if boss2 then break end
            AIOHUB.wait(0.5)
        end
        if boss2 then fightBoss(boss2) end
    end

    if home then
        local r = X.getMyRoot()
        if r then r.AssemblyLinearVelocity = Vector3.zero r.CFrame = home end
    end
    SH.unclaim()
    local msg = string.format("%s  Took %d shard(s), used the altar %d time(s).", os.date("%H:%M:%S"), taken, placed)
    if SH.shardsOnly then
        msg = string.format("%s  Took %d shard(s) (shards only, kept them).", os.date("%H:%M:%S"), taken)
    elseif taken > 0 and not altar then
        msg = msg .. "\nAltar prompt not found."
    end
    shardInfo.Text = msg
    log("Shards", msg, taken > 0 and "ok" or "info")
    shardBusy = false
end

local function startShards()
    if shardRunning then return end
    shardRunning = true
    updatePageUI()
    log("Shards", "Monarch shard runner on" .. (SH.shardsOnly and " (shards only)" or ""), "ok")
    AIOHUB.spawn(function()
        -- first: teleport to the summoning altar (the runner comes back here after every trip)
        local spot = SH.altarSpot()
        if not spot then
            log("Shards", "Summoning altar not found (is the cave loaded?), starting from here", "warn")
        elseif SH.claim(30) then
            shardInfo.Text = "Going to the summoning altar..."
            tpTo(spot + Vector3.new(0, 0, 4))
            AIOHUB.wait(0.5)
            SH.unclaim()
            log("Shards", "At the summoning altar", "ok")
        end
        while shardRunning do
            pcall(shardPass)
            SH.unclaim()
            shardBusy = false
            -- check often while the Zone Hunter is mining, so shards are grabbed right away
            local t0 = os.clock()
            while shardRunning and os.clock() - t0 < (isWalking and 3 or 10) do AIOHUB.wait(0.5) end
        end
    end)
end
local function stopShards()
    SH.stop = true
    if shardRunning then log("Shards", "Monarch shard runner off") end
    shardRunning = false
    updatePageUI()
end
stopShardsFn = stopShards
local oldStopHatch = stopHatch
stopHatch = function() oldStopHatch() stopShards() end
AIOHUB.on(shardToggle.MouseButton1Click, function() if shardRunning then stopShards() else startShards() end end)
AIOHUB.on(shardNowBtn.MouseButton1Click, function()
    AIOHUB.spawn(function() pcall(shardPass) SH.unclaim() shardBusy = false end)
end)

-- ===== RARE SPROUTS =====
-- Watches for special sprouts (Prismatic / Legendary / Mythic Sprout) anywhere on the map,
-- goes to them and uses whatever prompt they have, then comes back.
do
    local RS = {running = false, busy = false, seen = {}}
    header("Rare Sprouts", 994)
    RS.toggle = pButton("", -110, 1016, 107)
    RS.nowBtn = pButton("Check now", 3, 1016, 107)
    RS.namesBox = pBox("Prismatic Sprout, Legendary Sprout, Mythic Sprout", -110, 1048, 220, 26)
    RS.namesBox.TextXAlignment = Enum.TextXAlignment.Left
    pLabel("Weapon", -110, 1080, 50, 26)
    RS.weaponBox = pBox("Crystal Sword", -58, 1080, 168, 26)
    RS.weaponBox.TextXAlignment = Enum.TextXAlignment.Left
    RS.info = pLabel("Finds rare sprouts as soon as they spawn, holds your weapon and spams M1 on them (and uses any prompt they have).", -110, 1110, 220, 40, 10)
    RS.info.TextYAlignment = Enum.TextYAlignment.Top

    function RS.refresh()
        RS.toggle.Text = RS.running and "Sprouts: ON" or "Sprouts: OFF"
        RS.toggle.BackgroundColor3 = RS.running and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    end

    function RS.findSprouts()
        local want = {}
        for _, w in ipairs(words(RS.namesBox)) do want[w] = true end
        local found = {}
        for _, d in ipairs(workspace:GetDescendants()) do
            if d:IsA("Model") and want[d.Name:lower()] and d:FindFirstChildWhichIsA("BasePart", true) then
                table.insert(found, d)
            end
        end
        return found
    end

    -- every usable interaction on / around the sprout
    function RS.interactions(model, center)
        local prompts, clicks = {}, {}
        for _, d in ipairs(model:GetDescendants()) do
            if d:IsA("ProximityPrompt") and d.Enabled then table.insert(prompts, d) end
            if d:IsA("ClickDetector") then table.insert(clicks, d) end
        end
        if #prompts == 0 then
            for _, d in ipairs(workspace:GetDescendants()) do
                if d:IsA("ProximityPrompt") and d.Enabled then
                    local pos = X.promptPos(d)
                    if pos and (pos - center).Magnitude < 14 then table.insert(prompts, d) end
                end
            end
        end
        return prompts, clicks
    end

    function RS.grab(model)
        local ok, cf, size = pcall(model.GetBoundingBox, model)
        if not ok then return false end
        local center = cf.Position
        log("Sprouts", "Found " .. model.Name .. " at " .. string.format("%.0f, %.0f, %.0f", center.X, center.Y, center.Z), "ok")
        notify("Found " .. model.Name .. "!")
        local t0 = os.clock()
        local used = {}
        local weapon = RS.weaponBox.Text:match("^%s*(.-)%s*$")
        local swings, lastPrompt = 0, 0
        while model.Parent and os.clock() - t0 < 30 do
            local r = X.getMyRoot()
            if r then
                -- stand next to it, facing it
                local stand = center + Vector3.new(0, -size.Y / 2 + 3, 0) + Vector3.new(3, 0, 0)
                r.AssemblyLinearVelocity = Vector3.zero
                r.CFrame = CFrame.lookAt(stand, Vector3.new(center.X, stand.Y, center.Z))
            end
            -- hold the weapon and spam M1 on the sprout
            if weapon ~= "" then
                local tool = equipNamed(weapon)
                if tool and tool.Name == weapon then
                    SH.swing(tool, center)
                    swings = swings + 1
                    RS.info.Text = string.format("%s: swinging %s (%d)", model.Name, weapon, swings)
                elseif swings == 0 and os.clock() - t0 < 0.5 then
                    log("Sprouts", "Weapon '" .. weapon .. "' not found in your backpack", "warn")
                end
            end
            AIOHUB.wait(0.1)
            if os.clock() - lastPrompt < 1 then continue end
            lastPrompt = os.clock()
            local prompts, clicks = RS.interactions(model, center)
            for _, pr in ipairs(prompts) do
                local txt = pr.ObjectText .. " - " .. pr.ActionText
                if not used[txt] then
                    used[txt] = true
                    log("Sprouts", "Using prompt: " .. txt)
                end
                firePrompt(pr)
                AIOHUB.wait(0.2)
            end
            for _, cd in ipairs(clicks) do
                if type(fireclickdetector) == "function" then pcall(fireclickdetector, cd) end
            end
            if #prompts == 0 and #clicks == 0 and weapon == "" then
                RS.info.Text = model.Name .. ": nothing to press yet (maybe not ripe), waiting..."
            end
        end
        local _, h = X.getMyRoot()
        if h then h:UnequipTools() end
        return not model.Parent
    end

    function RS.pass()
        if RS.busy then return end
        RS.busy = true
        local list = RS.findSprouts()
        local fresh = {}
        for _, m in ipairs(list) do
            if not RS.seen[m] or os.clock() - RS.seen[m] > 60 then table.insert(fresh, m) end
        end
        if #fresh == 0 then
            RS.info.Text = os.date("%H:%M:%S") .. "  No rare sprouts right now."
            RS.busy = false
            return
        end
        RS.info.Text = "Found " .. fresh[1].Name .. "! Waiting for free time..."
        if Scheduler.acquire("Sprouts", 60) then
            local r = X.getMyRoot()
            local home = r and r.CFrame
            local _, hum = X.getMyRoot()
            if hum then hum:UnequipTools() end
            local got = 0
            for _, m in ipairs(fresh) do
                RS.seen[m] = os.clock()
                if RS.grab(m) then got = got + 1 end
            end
            local r2 = X.getMyRoot()
            if r2 and home then r2.AssemblyLinearVelocity = Vector3.zero r2.CFrame = home end
            Scheduler.release("Sprouts")
            RS.info.Text = string.format("%s  Rare sprouts: %d found, %d taken.", os.date("%H:%M:%S"), #fresh, got)
            log("Sprouts", RS.info.Text, got > 0 and "ok" or "warn")
        end
        RS.busy = false
    end

    function RS.start()
        if RS.running then return end
        RS.running = true
        RS.refresh()
        log("Sprouts", "Rare sprout watcher on", "ok")
        AIOHUB.spawn(function()
            while RS.running do
                pcall(RS.pass)
                Scheduler.release("Sprouts")
                RS.busy = false
                local t0 = os.clock()
                while RS.running and os.clock() - t0 < 3 do AIOHUB.wait(0.5) end
            end
        end)
    end
    function RS.stop()
        if RS.running then log("Sprouts", "Rare sprout watcher off") end
        RS.running = false
        RS.refresh()
    end
    RS.prevStop = stopHatch
    stopHatch = function() RS.prevStop() RS.stop() end
    AIOHUB.on(RS.toggle.MouseButton1Click, function() if RS.running then RS.stop() else RS.start() end end)
    AIOHUB.on(RS.nowBtn.MouseButton1Click, function()
        AIOHUB.spawn(function() pcall(RS.pass) Scheduler.release("Sprouts") RS.busy = false end)
    end)
    RS.refresh()
    Scheduler.features.sprouts = {get = function() return RS.running end, start = RS.start, stop = RS.stop}
end
AIOHUB.on(hatchToggle.MouseButton1Click, function() if hatching then stopHatchery() else startHatchery() end end)
AIOHUB.on(hatchNowBtn.MouseButton1Click, function()
    AIOHUB.spawn(function() pcall(hatchPass) Scheduler.release("Hatchery") hatchBusy = false end)
end)

-- Pet produce on its own timer (default every 5 seconds), in the farm's free time
local petLoopId = 0
local function startPets()
    petCollect = true
    petLoopId = petLoopId + 1
    local my = petLoopId
    updatePageUI()
    AIOHUB.spawn(function()
        while petCollect and my == petLoopId do
            -- every N seconds (default 30): stop the farm, spam collect for 3s until nothing's left, farm resumes.
            -- Only the farm is paused; quests / zone hunter etc. aren't interrupted.
            local o = Scheduler.owner
            if not game:GetService("Lighting"):GetAttribute("InCave") and (o == nil or o == "Farm" or o == "Pets") and (not Scheduler.priority or Scheduler.priority == "Pets") then
                local wasFarming = farming
                if wasFarming then stopFarm() AIOHUB.wait(0.3) end
                if Scheduler.acquire("Pets", 10) then
                    local okF, errF = pcall(collectPets) -- message + prompts + hop to far ones
                    if not okF then log("Pets", "Collect failed: " .. tostring(errF), "err") end
                    local t0 = os.clock()
                    while petCollect and os.clock() - t0 < 3 do
                        local okR, n = pcall(collectPets, true)
                        if okR and (tonumber(n) or 0) == 0 then break end -- all collected
                        AIOHUB.wait(0.2)
                    end
                    Scheduler.release("Pets")
                end
                if wasFarming and not farming then startFarm() end
            end
            local every = math.max(tonumber(petEveryBox.Text) or 30, 5) -- seconds (5s minimum)
            local t0 = os.clock()
            while petCollect and my == petLoopId and os.clock() - t0 < every do AIOHUB.wait(1) end
        end
    end)
end
local function stopPets()
    petCollect = false
    petLoopId = petLoopId + 1
    updatePageUI()
end
petCollect = false
AIOHUB.on(petToggle.MouseButton1Click, function() if petCollect then stopPets() else startPets() end end)
AIOHUB.on(petNowBtn.MouseButton1Click, function()
    AIOHUB.spawn(function()
        petInfo.Text = "Collecting..."
        if Scheduler.acquire("Pets", 120, function(owner)
            petInfo.Text = "Waiting for " .. tostring(owner) .. " to finish..."
        end) then
            local ok, err = pcall(collectPets)
            if not ok then
                petInfo.Text = "Error: " .. tostring(err)
                log("Pets", "Collect failed: " .. tostring(err), "err")
            end
            Scheduler.release("Pets")
        end
    end)
end)
AIOHUB.on(buyToggle.MouseButton1Click, function() if autoBuying then stopAutoBuy() else startAutoBuy() end end)
AIOHUB.on(buyNowBtn.MouseButton1Click, function()
    AIOHUB.spawn(function() pcall(buyPass) Scheduler.release("Shop") buying = false end)
end)
AIOHUB.on(exportBtn.MouseButton1Click, function()
    AIOHUB.spawn(exportCode, {"shop", "egg", "seed", "buy", "purchase", "stock", "market", "store"}, "ShopExport.txt", "shop", buyInfo)
end)
AIOHUB.on(exportPetBtn.MouseButton1Click, function()
    AIOHUB.spawn(exportCode, {"feed", "breed", "pet", "hunger", "food", "love", "pen", "animal", "field", "produce"}, "PetExport.txt", "pet", breedInfo)
end)
AIOHUB.on(breedToggle.MouseButton1Click, function() if breeding then stopBreeder() else startBreeder() end end)
AIOHUB.on(breedNowBtn.MouseButton1Click, function()
    AIOHUB.spawn(function() pcall(feedPets) Scheduler.release("Breeder") feedingNow = false end)
end)

-- Hooked into every farm pass (before the wait)
X.beforeWait = nil -- pet produce now runs on its own 5-minute timer

-- Register for Presets
Scheduler.features.pets = {get = function() return petCollect end, start = startPets, stop = stopPets}
Scheduler.features.autobuy = {get = function() return autoBuying end, start = startAutoBuy, stop = stopAutoBuy}
Scheduler.features.breeder = {get = function() return breeding end, start = startBreeder, stop = stopBreeder}
Scheduler.features.hatchery = {get = function() return hatching end, start = startHatchery, stop = stopHatchery}
Scheduler.features.shards = {get = function() return shardRunning end, start = startShards, stop = stopShards}
local oldStopForPets = stopHatch
stopHatch = function() oldStopForPets() stopPets() end

updatePageUI()
end -- section

-- ==========================================
-- [6] MOVEMENT: TP WALK (like Infinite Yield's tpwalk)
-- Every frame you're walking, the character is nudged further along your
-- walk direction: extra speed = speed x 10 studs/s on top of normal walking.
-- The page is a grandfather clock: the 12 hours are the 12 speed levels.
-- ==========================================
-- Shared with other sections:
local tpWalking, startTpWalk, stopTpWalk, nextTpLevel
do
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local NUMERALS = {"I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X", "XI", "XII"}
local SPEEDS = {0.5, 1, 1.5, 2, 2.5, 3, 4, 5, 6.5, 8, 10, 13}
local TP_LEVELS = {}
for i = 1, 12 do TP_LEVELS[i] = {numeral = NUMERALS[i], speed = SPEEDS[i]} end

local tpLevel = 1
local tpSpeed = TP_LEVELS[1].speed
tpWalking = false
local tpConn = nil

local GOLD = Color3.fromRGB(214, 172, 96)
local GOLD_LIGHT = Color3.fromRGB(255, 222, 150)
local WOOD = Color3.fromRGB(58, 36, 19)
local WOOD_DARK = Color3.fromRGB(38, 23, 12)
local FACE = Color3.fromRGB(20, 16, 12)
local NUM_FONT = Enum.Font.Merriweather

local function tw(obj, t, props, style)
    local x = TweenService:Create(obj, TweenInfo.new(t, style or Enum.EasingStyle.Quint, Enum.EasingDirection.Out), props)
    x:Play()
    return x
end
local function corner(o, r) Instance.new("UICorner", o).CornerRadius = r or UDim.new(0, 6) return o end
local function goldStroke(o, thick, transp)
    local st = Instance.new("UIStroke", o)
    st.Color = GOLD
    st.Thickness = thick or 1
    st.Transparency = transp or 0
    return st
end
local function box(parent, x, y, w, h, color, anchorX)
    local f = Instance.new("Frame")
    f.AnchorPoint = Vector2.new(anchorX or 0, 0)
    f.Position = UDim2.new(0, x, 0, y)
    f.Size = UDim2.new(0, w, 0, h)
    f.BackgroundColor3 = color
    f.BorderSizePixel = 0
    f.Parent = parent
    return f
end
local function round(parent, size, color, transp)
    local f = Instance.new("Frame")
    f.AnchorPoint = Vector2.new(0.5, 0.5)
    f.Position = UDim2.new(0.5, 0, 0.5, 0)
    f.Size = UDim2.new(0, size, 0, size)
    f.BackgroundColor3 = color
    f.BackgroundTransparency = transp or 0
    f.BorderSizePixel = 0
    f.Parent = parent
    corner(f, UDim.new(1, 0))
    return f
end
local function diamond(parent, x, y, size, color)
    local d = Instance.new("Frame")
    d.AnchorPoint = Vector2.new(0.5, 0.5)
    d.Position = UDim2.new(0, x, 0, y)
    d.Size = UDim2.new(0, size, 0, size)
    d.Rotation = 45
    d.BackgroundColor3 = color or GOLD
    d.BorderSizePixel = 0
    d.Parent = parent
    return d
end
local function woodSheen(o)
    local g = Instance.new("UIGradient", o)
    g.Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0, Color3.fromRGB(150, 150, 150)),
        ColorSequenceKeypoint.new(0.45, Color3.fromRGB(255, 255, 255)),
        ColorSequenceKeypoint.new(1, Color3.fromRGB(130, 130, 130)),
    })
    return g
end
local function label(parent, text, x, y, w, h, size, color, font)
    local l = Instance.new("TextLabel")
    l.Position = UDim2.new(0, x, 0, y)
    l.Size = UDim2.new(0, w, 0, h)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = color or Color3.fromRGB(150, 160, 170)
    l.Font = font or Enum.Font.Gotham
    l.TextSize = size or 11
    l.Parent = parent
    return l
end
local function button(parent, text, x, y, w, h, color)
    local b = Instance.new("TextButton")
    b.Position = UDim2.new(0, x, 0, y)
    b.Size = UDim2.new(0, w, 0, h)
    b.BackgroundColor3 = color or Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Font = Enum.Font.GothamBold
    b.TextSize = 12
    b.Parent = parent
    corner(b)
    return b
end
-- A clock hand that spins around the middle of its parent
local function hand(parent, length, width, color, tail)
    local holder = Instance.new("Frame")
    holder.AnchorPoint = Vector2.new(0.5, 0.5)
    holder.Position = UDim2.new(0.5, 0, 0.5, 0)
    holder.Size = UDim2.new(0, length * 2, 0, length * 2)
    holder.BackgroundTransparency = 1
    holder.Parent = parent
    local bar = Instance.new("Frame")
    bar.AnchorPoint = Vector2.new(0.5, 1)
    bar.Position = UDim2.new(0.5, 0, 0.5, tail or 0)
    bar.Size = UDim2.new(0, width, 0, length + (tail or 0))
    bar.BackgroundColor3 = color
    bar.BorderSizePixel = 0
    bar.Parent = holder
    corner(bar, UDim.new(1, 0))
    return holder, bar
end

local CX = 130 -- page centre

-- Status + toggle
local moveStatus = label(moveFrame, "TP Walk: Off", 10, 2, 240, 18, 12, Color3.fromRGB(150, 150, 150))
local tpToggle = button(moveFrame, "", 20, 20, 220, 30, Color3.fromRGB(41, 98, 77))
tpToggle.TextSize = 13
tpToggle:SetAttribute("Lever", "TPWALK")

-- === GRANDFATHER CLOCK ===
-- Crown (bonnet) with finials
local crown = box(moveFrame, CX, 60, 150, 24, WOOD, 0.5)
corner(crown, UDim.new(0, 12))
goldStroke(crown, 1.5)
woodSheen(crown)
local arch = box(crown, 75, -10, 70, 20, WOOD, 0.5)
corner(arch, UDim.new(1, 0))
goldStroke(arch, 1.5)
woodSheen(arch)
round(arch, 9, GOLD).Position = UDim2.new(0.5, 0, 0, -3)
for _, fx in ipairs({8, 142}) do
    local finial = round(crown, 9, GOLD)
    finial.Position = UDim2.new(0, fx, 0, -2)
end

-- Hood (holds the dial)
local hood = box(moveFrame, CX, 80, 180, 178, WOOD, 0.5)
corner(hood, UDim.new(0, 6))
goldStroke(hood, 1.5)
woodSheen(hood)
for _, p in ipairs({{12, 12}, {168, 12}, {12, 166}, {168, 166}}) do
    diamond(hood, p[1], p[2], 8, GOLD)
end
-- side pillars
for _, px in ipairs({3, 172}) do
    local pillar = box(hood, px, 24, 5, 130, GOLD)
    pillar.BackgroundTransparency = 0.55
    corner(pillar, UDim.new(1, 0))
end

local face = round(hood, 158, FACE)
goldStroke(face, 2)
local innerRing = round(face, 112, FACE, 1)
goldStroke(innerRing, 1, 0.6)

-- minute ticks
for i = 0, 59 do
    local a = math.rad(i * 6 - 90)
    local major = i % 5 == 0
    local t = Instance.new("Frame")
    t.AnchorPoint = Vector2.new(0.5, 0.5)
    t.Size = major and UDim2.new(0, 2, 0, 6) or UDim2.new(0, 1, 0, 3)
    t.Position = UDim2.new(0.5, math.cos(a) * 74, 0.5, math.sin(a) * 74)
    t.Rotation = i * 6
    t.BackgroundColor3 = GOLD
    t.BackgroundTransparency = major and 0 or 0.4
    t.BorderSizePixel = 0
    t.Parent = face
end

-- highlight that glides to the chosen hour
local selGlow = round(face, 28, GOLD, 0.8)
goldStroke(selGlow, 1.5, 0.1)

-- 12 hour numerals = 12 speed levels (click one to pick it)
local numeralButtons = {}
for i = 1, 12 do
    local a = math.rad(i * 30 - 90)
    local b = Instance.new("TextButton")
    b.AnchorPoint = Vector2.new(0.5, 0.5)
    b.Position = UDim2.new(0.5, math.cos(a) * 58, 0.5, math.sin(a) * 58)
    b.Size = UDim2.new(0, 30, 0, 18)
    b.BackgroundTransparency = 1
    b.Text = NUMERALS[i]
    b.TextColor3 = GOLD
    b.Font = NUM_FONT
    b.TextSize = 11
    b.Parent = face
    numeralButtons[i] = b
end

local minuteHand = hand(face, 56, 2, Color3.fromRGB(160, 124, 70), 8)
local hourHand, hourBar = hand(face, 40, 5, GOLD, 10)
diamond(hourBar, 2.5, 2, 10, GOLD)
local secondHand = hand(face, 62, 1, Color3.fromRGB(205, 78, 58), 14)
local cap = round(face, 14, GOLD)
round(cap, 5, FACE)

-- Trunk with the pendulum window
local trunk = box(moveFrame, CX, 258, 116, 92, WOOD, 0.5)
goldStroke(trunk, 1.5)
woodSheen(trunk)
local window = box(trunk, 58, 7, 72, 78, Color3.fromRGB(12, 10, 8), 0.5)
window.BackgroundTransparency = 0.05
corner(window, UDim.new(0, 30))
goldStroke(window, 1, 0.3)
local pendulum = Instance.new("Frame")
pendulum.AnchorPoint = Vector2.new(0.5, 0.5)
pendulum.Position = UDim2.new(0.5, 0, 0, 2)
pendulum.Size = UDim2.new(0, 130, 0, 130)
pendulum.BackgroundTransparency = 1
pendulum.Parent = window
local rod = Instance.new("Frame")
rod.AnchorPoint = Vector2.new(0.5, 0)
rod.Position = UDim2.new(0.5, 0, 0.5, 0)
rod.Size = UDim2.new(0, 2, 0, 52)
rod.BackgroundColor3 = GOLD
rod.BorderSizePixel = 0
rod.Parent = pendulum
local bob = round(pendulum, 20, GOLD)
bob.Position = UDim2.new(0.5, 0, 0.5, 58)
local bobStroke = Instance.new("UIStroke", bob)
bobStroke.Color = GOLD_LIGHT
bobStroke.Thickness = 1.5
round(bob, 8, Color3.fromRGB(150, 110, 50))

-- Plinth
local base = box(moveFrame, CX, 350, 140, 12, WOOD_DARK, 0.5)
corner(base, UDim.new(0, 3))
goldStroke(base, 1.5)
for _, fx in ipairs({10, 130}) do
    local foot = box(base, fx, 12, 18, 5, WOOD_DARK, 0.5)
    goldStroke(foot, 1)
end

-- Speed row
local tpMinus = button(moveFrame, "-", 58, 372, 30, 26)
local tpSpeedBox = Instance.new("TextBox")
tpSpeedBox.Position = UDim2.new(0, 94, 0, 372)
tpSpeedBox.Size = UDim2.new(0, 72, 0, 26)
tpSpeedBox.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
tpSpeedBox.TextColor3 = Color3.fromRGB(255, 255, 255)
tpSpeedBox.Font = Enum.Font.GothamBold
tpSpeedBox.TextSize = 13
tpSpeedBox.ClearTextOnFocus = false
tpSpeedBox.Parent = moveFrame
corner(tpSpeedBox)
local tpPlus = button(moveFrame, "+", 172, 372, 30, 26)
local tpInfo = label(moveFrame, "", 5, 401, 250, 16, 10, Color3.fromRGB(130, 140, 150))

local function updateMoveUI()
    tpToggle.Text = tpWalking and "TP Walk: ON   [Num 4]" or "TP Walk: OFF   [Num 4]"
    tpToggle.BackgroundColor3 = tpWalking and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    if not tpSpeedBox:IsFocused() then tpSpeedBox.Text = tostring(tpSpeed) end
    local levelText = tpLevel > 0 and ("Hour " .. NUMERALS[tpLevel]) or "Custom"
    tpInfo.Text = string.format("%s  ·  about +%d studs/s  ·  Num 5 = next hour", levelText, math.floor(tpSpeed * 10 + 0.5))
    moveStatus.Text = tpWalking and ("TP Walk: ON (" .. levelText .. ")") or "TP Walk: Off"
    moveStatus.TextColor3 = tpWalking and Color3.fromRGB(100, 220, 100) or Color3.fromRGB(150, 150, 150)

    for i, b in ipairs(numeralButtons) do
        local on = (i == tpLevel)
        b.TextColor3 = on and GOLD_LIGHT or GOLD
        b.TextSize = on and 13 or 11
    end
    if tpLevel > 0 then
        selGlow.Visible = true
        tw(selGlow, 0.3, {Position = numeralButtons[tpLevel].Position})
        local cur = hourHand.Rotation
        local target = tpLevel * 30
        tw(hourHand, 0.45, {Rotation = cur + ((target - cur + 180) % 360 - 180)}, Enum.EasingStyle.Back)
    else
        selGlow.Visible = false
    end
end

local function setSpeed(value, level)
    tpSpeed = math.clamp(math.floor(value * 10 + 0.5) / 10, 0.1, 50)
    tpLevel = level or 0
    if not level then
        for i, lv in ipairs(TP_LEVELS) do
            if math.abs(lv.speed - tpSpeed) < 0.01 then tpLevel = i end
        end
    end
    updateMoveUI()
end

Scheduler.options.move = {
    get = function() return {speed = tpSpeed, level = tpLevel} end,
    set = function(t)
        if type(t) == "table" and tonumber(t.speed) then
            setSpeed(tonumber(t.speed), (tonumber(t.level) or 0) > 0 and tonumber(t.level) or nil)
        end
    end,
}

function startTpWalk()
    if tpWalking then return end
    tpWalking = true
    tpConn = AIOHUB.on(RunService.Heartbeat, function(dt)
        local char = player.Character
        local hum = char and char:FindFirstChildOfClass("Humanoid")
        if hum and hum.Health > 0 and hum.MoveDirection.Magnitude > 0 then
            char:TranslateBy(hum.MoveDirection * tpSpeed * dt * 10)
        end
    end)
    log("Move", string.format("TP walk on, speed %.1f", tpSpeed), "ok")
    updateMoveUI()
end

function stopTpWalk()
    if tpConn then tpConn:Disconnect() tpConn = nil end
    if tpWalking then log("Move", "TP walk off") end
    tpWalking = false
    updateMoveUI()
end

function nextTpLevel()
    local nextLevel = (tpLevel % #TP_LEVELS) + 1
    setSpeed(TP_LEVELS[nextLevel].speed, nextLevel)
end

AIOHUB.on(tpToggle.MouseButton1Click, function()
    if tpWalking then stopTpWalk() else startTpWalk() end
end)
for i, b in ipairs(numeralButtons) do
    AIOHUB.on(b.MouseButton1Click, function() setSpeed(TP_LEVELS[i].speed, i) end)
end
AIOHUB.on(tpMinus.MouseButton1Click, function() setSpeed(tpSpeed - 0.5) end)
AIOHUB.on(tpPlus.MouseButton1Click, function() setSpeed(tpSpeed + 0.5) end)
AIOHUB.on(tpSpeedBox.FocusLost, function()
    local v = tonumber(tpSpeedBox.Text)
    if v then setSpeed(v) else updateMoveUI() end
end)

-- Clock animation (only runs while this page is on screen)
local swingPhase, lastSec = 0, -1
local clockConn = AIOHUB.on(RunService.Heartbeat, function(dt)
    if not (mainFrame.Visible and moveFrame.Visible) then return end
    -- pendulum: faster per hour, and quicker still while TP walk is on
    local freq = 0.45 + (tpLevel > 0 and tpLevel or 6) * 0.06
    if tpWalking then freq = freq * 1.8 end
    swingPhase = swingPhase + dt * freq * math.pi * 2
    pendulum.Rotation = math.sin(swingPhase) * (tpWalking and 16 or 11)
    -- real time on the minute + second hands
    local t = os.date("*t")
    minuteHand.Rotation = t.min * 6 + t.sec * 0.1
    if t.sec ~= lastSec then
        lastSec = t.sec
        local cur = secondHand.Rotation
        tw(secondHand, 0.2, {Rotation = cur + ((t.sec * 6 - cur + 180) % 360 - 180)}, Enum.EasingStyle.Back)
    end
end)
AIOHUB.on(moveFrame.Destroying, function() clockConn:Disconnect() end)

updateMoveUI()
end -- section

-- ==========================================
-- [7] HUNT: lock onto anything, in any game
-- Pick a thing in the world (mob, ore, chest, NPC...), the hunter learns its name,
-- finds every copy nearby and farms them one by one: move in, lock on, hit, next.
-- Player characters (including yours) are always ignored.
-- ==========================================
-- Shared with other sections:
local huntRunning, startHunt, stopHunt
do
local RunService = game:GetService("RunService")

local huntTab = Instance.new("TextButton")
huntTab.Visible = false
huntTab.Parent = tabContainer
local huntFrame = Instance.new("Frame")
huntFrame.Size = UDim2.new(1, 0, 1, -70)
huntFrame.Position = UDim2.new(0, 0, 0, 40)
huntFrame.BackgroundTransparency = 1
huntFrame.Visible = false
huntFrame.Parent = mainFrame
tabs.Hunt = {huntTab, huntFrame}

local function hButton(text, x, y, w, h, color)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, w or 107, 0, h or 28)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = color or Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(200, 215, 230)
    b.Font = Enum.Font.GothamSemibold
    b.TextSize = 11
    b.Parent = huntFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end
local function hLabel(text, x, y, w, h, size)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0, w or 60, 0, h or 28)
    l.Position = UDim2.new(0.5, x, 0, y)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(150, 160, 170)
    l.Font = Enum.Font.Gotham
    l.TextSize = size or 11
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.TextWrapped = true
    l.Parent = huntFrame
    return l
end
local function hBox(text, x, y, w, h)
    local b = Instance.new("TextBox")
    b.Size = UDim2.new(0, w or 50, 0, h or 28)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Font = Enum.Font.Gotham
    b.TextSize = 12
    b.ClearTextOnFocus = false
    b.ClipsDescendants = true
    b.Parent = huntFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end

local huntStatus = hLabel("Hunt: Idle", -120, 2, 240, 20, 12)
huntStatus.TextXAlignment = Enum.TextXAlignment.Center
huntStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
local huntToggle = hButton("Start Hunt", -110, 24, 220, 34, Color3.fromRGB(41, 98, 77))
huntToggle:SetAttribute("Lever", "HUNT")

hLabel("Targets", -110, 66, 60, 22)
local huntTargetBox = hBox("", -50, 66, 160, 26)
huntTargetBox.PlaceholderText = "names, comma separated"
huntTargetBox.TextXAlignment = Enum.TextXAlignment.Left
local huntPickBtn = hButton("Pick target", -110, 98, 107)
local huntScanBtn = hButton("Scan", 3, 98, 107)
local huntPicked = hLabel("Click 'Pick target', then click a thing in the world.", -110, 130, 220, 30, 10)

local huntActionBtn = hButton("", -110, 166, 107)
local huntWeaponBtn = hButton("Weapon: None  ▼", 3, 166, 107)
huntWeaponBtn.TextTruncate = Enum.TextTruncate.AtEnd
local huntWeaponName = "" -- "" = no weapon (fists / whatever you hold)
local huntMoveBtn = hButton("", -110, 198, 107)
local huntCamBtn = hButton("", 3, 198, 107)

hLabel("Range", -110, 232, 45)
local huntRangeBox = hBox("300", -62, 232, 48)
hLabel("Reach", 8, 232, 45)
local huntReachBox = hBox("6", 58, 232, 52)
hLabel("Hit delay", -110, 264, 60)
local huntDelayBox = hBox("0.15", -48, 264, 40)
hLabel("Give up (s)", 0, 264, 62)
local huntTimeoutBox = hBox("20", 64, 264, 46)

hLabel("Skills", -110, 296, 45)
local huntSkillBox = hBox("", -62, 296, 90)
huntSkillBox.PlaceholderText = "e.g. Q, E, R"
hLabel("every", 34, 296, 34)
local huntSkillEveryBox = hBox("4", 70, 296, 40)

local huntStats = hLabel("", -120, 328, 240, 18, 11)
huntStats.TextXAlignment = Enum.TextXAlignment.Center
local huntLegend = hLabel("[Home] Start / stop. Use * for partial names (Goblin*).\nM1 swings at the target; skills fire in order while in reach.\nPlayers are always ignored.", -120, 348, 240, 44, 10)
huntLegend.TextXAlignment = Enum.TextXAlignment.Center
huntLegend.TextYAlignment = Enum.TextYAlignment.Top
huntLegend.TextColor3 = Color3.fromRGB(130, 140, 150)

huntRunning = false
local huntAction = "M1"    -- "M1", "Key", "Prompt", "Tool", "Touch"
local huntMove = "Walk"    -- "Walk", "Teleport", "Stay"
local huntCamLock = true
local picking = false
local huntThread = nil
local kills, huntStart = 0, 0
local blacklist = {}
local currentTarget = nil

local lockHighlight = Instance.new("Highlight")
lockHighlight.FillColor = Color3.fromRGB(214, 172, 96)
lockHighlight.FillTransparency = 0.8
lockHighlight.OutlineColor = Color3.fromRGB(255, 222, 150)
lockHighlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
lockHighlight.Enabled = false
lockHighlight.Parent = visualFolder

local function updateHuntUI()
    huntToggle.Text = huntRunning and "Stop Hunt" or "Start Hunt"
    huntToggle.BackgroundColor3 = huntRunning and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    huntActionBtn.Text = "Action: " .. huntAction
    huntMoveBtn.Text = "Move: " .. huntMove
    huntCamBtn.Text = huntCamLock and "Cam lock: ON" or "Cam lock: OFF"
    if not huntRunning then
        huntStatus.Text = "Hunt: Idle"
        huntStatus.TextColor3 = Color3.fromRGB(150, 150, 150)
    end
end
local function setHuntStatus(text)
    huntStatus.Text = "Hunt: " .. text
    huntStatus.TextColor3 = Color3.fromRGB(100, 220, 100)
end

local function myChar()
    local char = player.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    local root = char and char:FindFirstChild("HumanoidRootPart")
    return char, hum, root
end

-- Which thing does a clicked part belong to?
-- A model with a Humanoid wins (mobs / NPCs), otherwise the outermost model, otherwise the part.
local function resolveTarget(part)
    local cur = part.Parent
    local outerModel = nil
    while cur and cur ~= workspace do
        if cur:IsA("Model") then
            if cur:FindFirstChildOfClass("Humanoid") then return cur end
            outerModel = cur
        end
        cur = cur.Parent
    end
    if outerModel and outerModel.Parent and outerModel.Parent:IsA("Model") == false then return outerModel end
    return outerModel or part
end

local function isPlayerThing(inst)
    local cur = inst
    while cur and cur ~= workspace do
        if cur:IsA("Model") and Players:GetPlayerFromCharacter(cur) then return true end
        cur = cur.Parent
    end
    return false
end

local function targetPos(t)
    if not t or not t.Parent then return nil end
    if t:IsA("BasePart") then return t.Position end
    if t:IsA("Model") then
        local hrp = t:FindFirstChild("HumanoidRootPart")
        if hrp and hrp:IsA("BasePart") then return hrp.Position end
        if t.PrimaryPart then return t.PrimaryPart.Position end
        local ok, cf = pcall(t.GetPivot, t)
        if ok then return cf.Position end
    end
    return nil
end

local function targetAlive(t)
    if not t or not t.Parent then return false end
    if t:IsA("Model") then
        local hum = t:FindFirstChildOfClass("Humanoid")
        if hum then return hum.Health > 0 end
        local anyPart = t:FindFirstChildWhichIsA("BasePart", true)
        if not anyPart then return false end
        return true
    end
    if t:IsA("BasePart") then return t.Transparency < 0.95 end
    return false
end

local function parseTargets()
    local exact, partial = {}, {}
    for name in string.gmatch(huntTargetBox.Text, "[^,]+") do
        local n = name:match("^%s*(.-)%s*$"):lower()
        if n ~= "" then
            if n:find("*", 1, true) then
                table.insert(partial, (n:gsub("%*", "")))
            else
                exact[n] = true
            end
        end
    end
    return exact, partial
end

local function nameMatches(name, exact, partial)
    local n = name:lower()
    if exact[n] then return true end
    for _, p in ipairs(partial) do
        if p ~= "" and n:find(p, 1, true) then return true end
    end
    return false
end

-- Find every matching thing within range (rescanned every few seconds)
local scanCache, scanTime = {}, -100
local function scanTargets(force)
    if not force and os.clock() - scanTime < 3 then return scanCache end
    scanTime = os.clock()
    local exact, partial = parseTargets()
    local found, set = {}, {}
    if next(exact) == nil and #partial == 0 then scanCache = found return found end
    local _, _, root = myChar()
    local range = tonumber(huntRangeBox.Text) or 300
    for _, d in ipairs(workspace:GetDescendants()) do
        if (d:IsA("Model") or d:IsA("BasePart")) and nameMatches(d.Name, exact, partial) then
            set[d] = true
            table.insert(found, d)
        end
    end
    -- drop things whose parent is also a match (model + its part with the same name), and players
    local result = {}
    for _, d in ipairs(found) do
        local nested = false
        local cur = d.Parent
        for _ = 1, 6 do
            if not cur or cur == workspace then break end
            if set[cur] then nested = true break end
            cur = cur.Parent
        end
        if not nested and not isPlayerThing(d) then
            local pos = targetPos(d)
            if pos and (not root or (pos - root.Position).Magnitude <= range) then
                table.insert(result, d)
            end
        end
    end
    scanCache = result
    return result
end

local function nearestTarget()
    local _, _, root = myChar()
    if not root then return nil end
    local best, bestDist = nil, math.huge
    local now = os.clock()
    for _, t in ipairs(scanTargets(false)) do
        if targetAlive(t) and (not blacklist[t] or blacklist[t] < now) then
            local pos = targetPos(t)
            if pos then
                local d = (pos - root.Position).Magnitude
                if d < bestDist then best, bestDist = t, d end
            end
        end
    end
    return best, bestDist
end

-- Actions -----------------------------------------------------------
local lastHit, lastSkill, skillIndex = 0, 0, 0

-- Phantom M1 on the target (falls back to the middle of the screen, never on the hub)
local function clickAt(x, y)
    if isOverHub(Vector2.new(x, y)) then return false end
    VirtualInputManager:SendMouseButtonEvent(x, y, 0, true, game, 0)
    AIOHUB.wait(0.03)
    VirtualInputManager:SendMouseButtonEvent(x, y, 0, false, game, 0)
    return true
end
local function m1On(pos)
    local cam = workspace.CurrentCamera
    if not cam then return false end
    local sp, onScreen = cam:WorldToViewportPoint(pos)
    if onScreen and clickAt(sp.X, sp.Y) then return true end
    local c = cam.ViewportSize / 2
    return clickAt(c.X, c.Y)
end

local function pressKey(keyName)
    local ok, code = pcall(function() return Enum.KeyCode[keyName] end)
    if not ok or not code then return false end
    VirtualInputManager:SendKeyEvent(true, code, false, game)
    AIOHUB.wait(0.04)
    VirtualInputManager:SendKeyEvent(false, code, false, game)
    return true
end

local function parseKeys()
    local keys = {}
    for k in string.gmatch(huntSkillBox.Text, "[^,%s]+") do
        local name = k:upper()
        local digits = {["1"] = "One", ["2"] = "Two", ["3"] = "Three", ["4"] = "Four", ["5"] = "Five",
            ["6"] = "Six", ["7"] = "Seven", ["8"] = "Eight", ["9"] = "Nine", ["0"] = "Zero"}
        if digits[name] then name = digits[name] end
        table.insert(keys, name)
    end
    return keys
end

-- Hold the weapon named in the box (or, for Tool mode, any tool)
local warnedWeapon = false
local function ensureWeapon(anyTool)
    local char, hum = myChar()
    if not (char and hum) then return nil end
    local want = huntWeaponName:lower()
    local held = char:FindFirstChildOfClass("Tool")
    if want == "" then
        if held or not anyTool then return held end
        local bp = player:FindFirstChild("Backpack")
        local first = bp and bp:FindFirstChildOfClass("Tool")
        if first then hum:EquipTool(first) AIOHUB.wait(0.1) return first end
        return nil
    end
    if held and held.Name:lower() == want then return held end
    local bp = player:FindFirstChild("Backpack")
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") and t.Name:lower() == want then
                hum:EquipTool(t)
                AIOHUB.wait(0.1)
                return t
            end
        end
    end
    if not warnedWeapon then
        warnedWeapon = true
        log("Hunt", "Weapon '" .. want .. "' not found in your backpack", "warn")
    end
    return held
end

local function findPrompt(t, pos)
    for _, d in ipairs(t:GetDescendants()) do
        if d:IsA("ProximityPrompt") and d.Enabled then return d end
    end
    -- some games put the prompt on a nearby part instead
    local best, bestDist = nil, 12
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("ProximityPrompt") and d.Enabled and d.Parent and d.Parent:IsA("BasePart") then
            local dist = (d.Parent.Position - pos).Magnitude
            if dist < bestDist then best, bestDist = d, dist end
        end
    end
    return best
end

local function doAction(t, pos)
    -- skills in rotation, on their own timer
    local keys = parseKeys()
    if #keys > 0 and huntAction ~= "Key" then
        local every = math.max(tonumber(huntSkillEveryBox.Text) or 4, 0.2)
        if os.clock() - lastSkill >= every then
            lastSkill = os.clock()
            skillIndex = skillIndex % #keys + 1
            pressKey(keys[skillIndex])
        end
    end

    local delay = math.clamp(tonumber(huntDelayBox.Text) or 0.15, 0.03, 5)
    if os.clock() - lastHit < delay then return end
    lastHit = os.clock()
    do
        local held = player.Character and player.Character:FindFirstChildOfClass("Tool")
        local dur, durMax = Scheduler.durability(held)
        if dur and dur < Scheduler.minDurability then
            log("Hunt", string.format("%s durability %d/%d is below %d, stopping", held.Name, dur, durMax or dur, Scheduler.minDurability), "warn")
            notify("Weapon durability low (" .. dur .. ")", true)
            AIOHUB.defer(stopHunt)
            return
        end
    end
    if huntAction == "M1" then
        local tool = ensureWeapon(false)
        if not m1On(pos) and tool then
            pcall(function() tool:Activate() end)
        end
    elseif huntAction == "Key" then
        local list = #keys > 0 and keys or {"E"}
        skillIndex = skillIndex % #list + 1
        pressKey(list[skillIndex])
    elseif huntAction == "Prompt" then
        local pr = findPrompt(t, pos)
        if pr then
            if type(fireproximityprompt) == "function" and pcall(fireproximityprompt, pr) then return end
            pcall(function() pr:InputHoldBegin() end)
            if pr.HoldDuration > 0 then AIOHUB.wait(pr.HoldDuration + 0.05) end
            pcall(function() pr:InputHoldEnd() end)
        end
    elseif huntAction == "Tool" then
        local tool = ensureWeapon(true)
        if tool then pcall(function() tool:Activate() end) end
    end
    -- "Touch": standing on / next to it is enough
end

-- Camera + body lock ----------------------------------------------
local LOCK_NAME = "TempusAeternum_HuntLock"
local lockBound = false
local function bindLock()
    if lockBound then return end
    lockBound = true
    RunService:BindToRenderStep(LOCK_NAME, Enum.RenderPriority.Camera.Value + 1, function()
        if not (huntRunning and currentTarget) then return end
        local pos = targetPos(currentTarget)
        if not pos then return end
        local _, hum, root = myChar()
        if root and hum and (pos - root.Position).Magnitude < 40 then
            local flat = Vector3.new(pos.X, root.Position.Y, pos.Z)
            if (flat - root.Position).Magnitude > 0.5 then
                root.CFrame = CFrame.lookAt(root.Position, flat)
            end
        end
        if huntCamLock then
            local cam = workspace.CurrentCamera
            if cam then cam.CFrame = CFrame.lookAt(cam.CFrame.Position, pos) end
        end
    end)
end
local function unbindLock()
    if not lockBound then return end
    lockBound = false
    pcall(function() RunService:UnbindFromRenderStep(LOCK_NAME) end)
end

-- Movement ----------------------------------------------------------
local function teleportNear(pos, reach)
    local _, _, root = myChar()
    if not root then return end
    local away = root.Position - pos
    away = Vector3.new(away.X, 0, away.Z)
    away = away.Magnitude > 0.1 and away.Unit or Vector3.new(1, 0, 0)
    local stand = pos + away * math.max(reach - 1.5, 2) + Vector3.new(0, 2, 0)
    root.AssemblyLinearVelocity = Vector3.zero
    root.CFrame = CFrame.lookAt(stand, Vector3.new(pos.X, stand.Y, pos.Z))
end

-- Main loop ---------------------------------------------------------
local function huntOne(t)
    currentTarget = t
    lockHighlight.Adornee = t
    lockHighlight.Enabled = true
    local name = t.Name
    local reach = math.clamp(tonumber(huntReachBox.Text) or 6, 2, 60)
    local timeout = math.max(tonumber(huntTimeoutBox.Text) or 20, 2)
    local t0 = os.clock()
    local lastProgress, lastDist = os.clock(), math.huge
    local triedTeleport = false

    while huntRunning and targetAlive(t) and os.clock() - t0 < timeout do
        if Scheduler.busyFor("Hunt") then
            -- another feature (farm pass, shop trip, feeding) has the character: wait it out
            local pausedAt = os.clock()
            local _, hum0 = myChar()
            if hum0 then hum0.AutoRotate = true end
            currentTarget = nil
            while huntRunning and Scheduler.busyFor("Hunt") do
                setHuntStatus("Paused: " .. tostring(Scheduler.owner) .. " is using your character")
                AIOHUB.wait(0.5)
            end
            if hum0 then hum0.AutoRotate = false end
            currentTarget = t
            t0 = t0 + (os.clock() - pausedAt)
        end
        local pos = targetPos(t)
        local _, hum, root = myChar()
        if not (pos and hum and root and hum.Health > 0) then break end
        local dist = (pos - root.Position).Magnitude
        local hp = ""
        local th = t:IsA("Model") and t:FindFirstChildOfClass("Humanoid")
        if th then hp = string.format(" | HP %d/%d", math.floor(th.Health), math.floor(th.MaxHealth)) end
        setHuntStatus(string.format("Locked: %s (%d studs)%s", name, math.floor(dist), hp))

        if dist > reach then
            if huntMove == "Teleport" then
                teleportNear(pos, reach)
            elseif huntMove == "Walk" then
                hum:MoveTo(pos)
                if dist < lastDist - 0.75 then
                    lastProgress, lastDist = os.clock(), dist
                elseif os.clock() - lastProgress > 1.5 then
                    hum.Jump = true
                    if os.clock() - lastProgress > 4 and not triedTeleport then
                        log("Hunt", "Stuck walking to " .. name .. ", teleporting next to it", "warn")
                        teleportNear(pos, reach)
                        triedTeleport = true
                        lastProgress = os.clock()
                    end
                end
            elseif huntMove == "Stay" and dist > reach + 2 then
                break -- out of reach and we're not allowed to move: try another
            end
        else
            if huntMove == "Walk" then hum:MoveTo(root.Position) end
            t0 = math.max(t0, os.clock() - timeout + 8) -- while hitting, keep at least 8s
            doAction(t, pos)
        end
        AIOHUB.wait(0.05)
    end

    lockHighlight.Enabled = false
    currentTarget = nil
    if not huntRunning then return end
    if not targetAlive(t) then
        kills = kills + 1
        log("Hunt", "Done: " .. name .. " (" .. kills .. " total)", "ok")
    else
        blacklist[t] = os.clock() + 30
        log("Hunt", "Gave up on " .. name .. " for 30s", "warn")
    end
    local mins = math.max((os.clock() - huntStart) / 60, 0.01)
    huntStats.Text = string.format("Done: %d  ·  %.1f / min", kills, kills / mins)
end

function startHunt()
    if huntRunning then return end
    huntTargetBox:ReleaseFocus()
    warnedWeapon = false
    local exact, partial = parseTargets()
    if next(exact) == nil and #partial == 0 then
        notify("Pick or type a target first", true)
        return
    end
    huntRunning = true
    kills, huntStart = 0, os.clock()
    blacklist = {}
    scanTargets(true)
    bindLock()
    updateHuntUI()
    log("Hunt", string.format("Started | targets: %s | action: %s | move: %s | %d found",
        huntTargetBox.Text, huntAction, huntMove, #scanCache), "ok")
    local _, hum = myChar()
    if hum then hum.AutoRotate = false end
    huntThread = AIOHUB.spawn(function()
        while huntRunning do
            local t = nearestTarget()
            if t then
                local ok, err = pcall(huntOne, t)
                if not ok then log("Hunt", "Error: " .. tostring(err), "err") AIOHUB.wait(0.5) end
            else
                setHuntStatus("No targets in range, searching...")
                scanTargets(true)
                AIOHUB.wait(1)
            end
            AIOHUB.wait()
        end
    end)
end

function stopHunt()
    if huntRunning then log("Hunt", "Stopped after " .. kills .. " target(s)") end
    huntRunning = false
    currentTarget = nil
    lockHighlight.Enabled = false
    unbindLock()
    local _, hum, root = myChar()
    if hum then
        hum.AutoRotate = true
        if root then hum:MoveTo(root.Position) end
    end
    updateHuntUI()
end

-- Weapon dropdown --------------------------------------------------
-- Lists every tool you can use right now: held, in your backpack, or in your saved gear.
local weaponDrop = Instance.new("ScrollingFrame")
weaponDrop.Size = UDim2.new(0, 220, 0, 0)
weaponDrop.Position = UDim2.new(0.5, -110, 0, 196)
weaponDrop.BackgroundColor3 = Color3.fromRGB(18, 19, 20)
weaponDrop.BorderSizePixel = 0
weaponDrop.ScrollBarThickness = 4
weaponDrop.AutomaticCanvasSize = Enum.AutomaticSize.Y
weaponDrop.CanvasSize = UDim2.new(0, 0, 0, 0)
weaponDrop.ZIndex = 20
weaponDrop.Visible = false
weaponDrop.Parent = huntFrame
Instance.new("UICorner", weaponDrop).CornerRadius = UDim.new(0, 6)
local weaponDropStroke = Instance.new("UIStroke", weaponDrop)
weaponDropStroke.Color = Color3.fromRGB(214, 172, 96)
weaponDropStroke.Transparency = 0.4
local weaponLayout = Instance.new("UIListLayout", weaponDrop)
weaponLayout.Padding = UDim.new(0, 2)
weaponLayout.SortOrder = Enum.SortOrder.LayoutOrder
local weaponPad = Instance.new("UIPadding", weaponDrop)
weaponPad.PaddingTop, weaponPad.PaddingLeft, weaponPad.PaddingRight = UDim.new(0, 3), UDim.new(0, 3), UDim.new(0, 6)

local function listWeapons()
    local found, order = {}, {}
    local function add(tool, where)
        if tool:IsA("Tool") and not found[tool.Name] then
            found[tool.Name] = {tool = tool, where = where}
            table.insert(order, tool.Name)
        end
    end
    local char = player.Character
    if char then for _, t in ipairs(char:GetChildren()) do add(t, "held") end end
    local bp = player:FindFirstChild("Backpack")
    if bp then for _, t in ipairs(bp:GetChildren()) do add(t, "backpack") end end
    local gear = player:FindFirstChild("StarterGear")
    if gear then for _, t in ipairs(gear:GetChildren()) do add(t, "gear") end end
    table.sort(order, function(a, b) return a:lower() < b:lower() end)
    return order, found
end

local function setWeapon(name)
    huntWeaponName = name
    warnedWeapon = false
    huntWeaponBtn.Text = (name == "" and "Weapon: None" or name) .. "  ▼"
end

local function closeWeaponDrop()
    weaponDrop:TweenSize(UDim2.new(0, 220, 0, 0), Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.15, true,
        function() weaponDrop.Visible = false end)
end

local function weaponRow(text, sub, icon, order, onClick)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(1, 0, 0, 26)
    b.BackgroundColor3 = Color3.fromRGB(28, 30, 31)
    b.BorderSizePixel = 0
    b.AutoButtonColor = true
    b.Text = ""
    b.LayoutOrder = order
    b.ZIndex = 21
    b.Parent = weaponDrop
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 4)
    local x = 6
    if icon and icon ~= "" then
        local img = Instance.new("ImageLabel")
        img.Size = UDim2.new(0, 20, 0, 20)
        img.Position = UDim2.new(0, 4, 0.5, -10)
        img.BackgroundTransparency = 1
        img.Image = icon
        img.ZIndex = 22
        img.Parent = b
        x = 28
    end
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(1, -x - 60, 1, 0)
    l.Position = UDim2.new(0, x, 0, 0)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(210, 210, 210)
    l.Font = Enum.Font.GothamSemibold
    l.TextSize = 11
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.TextTruncate = Enum.TextTruncate.AtEnd
    l.ZIndex = 22
    l.Parent = b
    local w = Instance.new("TextLabel")
    w.Size = UDim2.new(0, 56, 1, 0)
    w.Position = UDim2.new(1, -58, 0, 0)
    w.BackgroundTransparency = 1
    w.Text = sub or ""
    w.TextColor3 = Color3.fromRGB(130, 140, 150)
    w.Font = Enum.Font.Gotham
    w.TextSize = 9
    w.TextXAlignment = Enum.TextXAlignment.Right
    w.ZIndex = 22
    w.Parent = b
    AIOHUB.on(b.MouseButton1Click, onClick)
    return b
end

local function renderWeaponDrop()
    for _, c in ipairs(weaponDrop:GetChildren()) do
        if c:IsA("TextButton") then c:Destroy() end
    end
    local order, found = listWeapons()
    weaponRow("None (fists / held)", "", nil, 0, function() setWeapon("") closeWeaponDrop() end)
    for i, name in ipairs(order) do
        local info = found[name]
        weaponRow(name, info.where, info.tool.TextureId, i, function()
            setWeapon(name)
            log("Hunt", "Weapon set to " .. name)
            closeWeaponDrop()
        end)
    end
    if #order == 0 then
        weaponRow("No tools found on you", "", nil, 1, function() closeWeaponDrop() end)
    end
    return #order + 1
end

AIOHUB.on(huntWeaponBtn.MouseButton1Click, function()
    if weaponDrop.Visible then closeWeaponDrop() return end
    local rows = renderWeaponDrop()
    weaponDrop.Visible = true
    weaponDrop:TweenSize(UDim2.new(0, 220, 0, math.min(rows * 28 + 6, 150)),
        Enum.EasingDirection.Out, Enum.EasingStyle.Quart, 0.18, true)
end)

-- keep the list fresh when tools are given / removed
local weaponConns = {}
local function watchBackpack()
    for _, c in ipairs(weaponConns) do c:Disconnect() end
    weaponConns = {}
    local bp = player:FindFirstChild("Backpack")
    if bp then
        local function changed() if weaponDrop.Visible then renderWeaponDrop() end end
        table.insert(weaponConns, AIOHUB.on(bp.ChildAdded, changed))
        table.insert(weaponConns, AIOHUB.on(bp.ChildRemoved, changed))
    end
end
watchBackpack()
local charConn = AIOHUB.on(player.CharacterAdded, function() AIOHUB.wait(1) watchBackpack() end)

-- Picking -----------------------------------------------------------
local function pickAtMouse()
    local cam = workspace.CurrentCamera
    if not cam then return nil end
    local m = UserInputService:GetMouseLocation()
    local ray = cam:ViewportPointToRay(m.X, m.Y)
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = {player.Character, visualFolder}
    local hit = workspace:Raycast(ray.Origin, ray.Direction * 1000, params)
    if hit and hit.Instance then return hit.Instance end
    -- Nothing solid under the cursor (some things can't be raycast): take the part closest to the cursor on screen
    local best, bestD = nil, 40
    local _, _, root = myChar()
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("BasePart") and (not root or (d.Position - root.Position).Magnitude < 300) then
            local sp, on = cam:WorldToViewportPoint(d.Position)
            if on then
                local sd = (Vector2.new(sp.X, sp.Y) - m).Magnitude
                if sd < bestD and not isPlayerThing(d) then best, bestD = d, sd end
            end
        end
    end
    return best
end

local pickConn = AIOHUB.on(UserInputService.InputBegan, function(input)
    if not picking or input.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
    local m = UserInputService:GetMouseLocation()
    if isOverHub(m) then return end
    picking = false
    huntPickBtn.Text = "Pick target"
    local part = pickAtMouse()
    if not part then
        huntPicked.Text = "Nothing found there, try again."
        return
    end
    if isPlayerThing(part) then
        huntPicked.Text = "That's a player, players are ignored."
        return
    end
    local t = resolveTarget(part)
    local kind = t:IsA("Model") and (t:FindFirstChildOfClass("Humanoid") and "mob / NPC" or "model") or "part"
    -- add the name to the list
    local exact = parseTargets()
    if not exact[t.Name:lower()] then
        huntTargetBox.Text = (huntTargetBox.Text:match("%S") and (huntTargetBox.Text .. ", ") or "") .. t.Name
    end
    local count = #scanTargets(true)
    huntPicked.Text = string.format("Picked '%s' (%s). %d in range.", t.Name, kind, count)
    log("Hunt", string.format("Picked %s [%s] at %s", t:GetFullName(), kind, tostring(targetPos(t))))
    -- flash it
    lockHighlight.Adornee = t
    lockHighlight.Enabled = true
    AIOHUB.delay(1.2, function() if not currentTarget then lockHighlight.Enabled = false end end)
end)

AIOHUB.on(huntPickBtn.MouseButton1Click, function()
    picking = not picking
    huntPickBtn.Text = picking and "Click a thing..." or "Pick target"
    if picking then huntPicked.Text = "Now click the thing you want to farm (not on the hub)." end
end)
AIOHUB.on(huntScanBtn.MouseButton1Click, function()
    local list = scanTargets(true)
    local counts = {}
    for _, t in ipairs(list) do counts[t.Name] = (counts[t.Name] or 0) + 1 end
    local parts = {}
    for n, c in pairs(counts) do table.insert(parts, n .. " x" .. c) end
    huntPicked.Text = #list == 0 and "None found in range." or ("Found: " .. table.concat(parts, ", "))
    log("Hunt", "Scan: " .. huntPicked.Text)
end)
AIOHUB.on(huntToggle.MouseButton1Click, function()
    if huntRunning then stopHunt() else startHunt() end
end)
Scheduler.options.hunt = {
    get = function() return {action = huntAction, move = huntMove, cam = huntCamLock, weapon = huntWeaponName} end,
    set = function(t)
        if type(t) ~= "table" then return end
        if t.action then huntAction = t.action end
        if t.move then huntMove = t.move end
        if t.cam ~= nil then huntCamLock = t.cam end
        if t.weapon then setWeapon(t.weapon) end
        updateHuntUI()
    end,
}
AIOHUB.on(huntActionBtn.MouseButton1Click, function()
    local order = {"M1", "Key", "Prompt", "Tool", "Touch"}
    for i, a in ipairs(order) do
        if a == huntAction then huntAction = order[i % #order + 1] break end
    end
    updateHuntUI()
end)
AIOHUB.on(huntMoveBtn.MouseButton1Click, function()
    huntMove = (huntMove == "Walk" and "Teleport") or (huntMove == "Teleport" and "Stay") or "Walk"
    updateHuntUI()
end)
AIOHUB.on(huntCamBtn.MouseButton1Click, function()
    huntCamLock = not huntCamLock
    updateHuntUI()
end)
AIOHUB.on(screenGui.Destroying, function()
    charConn:Disconnect()
    for _, c in ipairs(weaponConns) do c:Disconnect() end
    pickConn:Disconnect()
    unbindLock()
    lockHighlight:Destroy()
end)

updateHuntUI()
end -- section

-- ==========================================
-- [8] VISION: see every player
-- Outline on every player, a small tag with name / HP / distance, an arrow at the
-- edge of the screen for anyone off-screen, and (optional) who is looking at you.
-- ==========================================
-- Shared with other sections:
local visionOn, startVision, stopVision
do
local RunService = game:GetService("RunService")

local visTab = Instance.new("TextButton")
visTab.Visible = false
visTab.Parent = tabContainer
local visFrame = Instance.new("Frame")
visFrame.Size = UDim2.new(1, 0, 1, -70)
visFrame.Position = UDim2.new(0, 0, 0, 40)
visFrame.BackgroundTransparency = 1
visFrame.Visible = false
visFrame.Parent = mainFrame
tabs.Vision = {visTab, visFrame}

local function vButton(text, x, y, w, h, color)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, w or 107, 0, h or 28)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = color or Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(200, 215, 230)
    b.Font = Enum.Font.GothamSemibold
    b.TextSize = 11
    b.Parent = visFrame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end
local function vLabel(text, x, y, w, h, size)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0, w, 0, h or 26)
    l.Position = UDim2.new(0.5, x, 0, y)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(150, 160, 170)
    l.Font = Enum.Font.Gotham
    l.TextSize = size or 11
    l.TextWrapped = true
    l.Parent = visFrame
    return l
end

local visStatus = vLabel("Vision: Off", -120, 2, 240, 20, 12)
local visToggle = vButton("Vision", -110, 24, 220, 34, Color3.fromRGB(41, 98, 77))
visToggle:SetAttribute("Lever", "VISION")

local optOutline = vButton("", -110, 68, 107)
local optTags = vButton("", 3, 68, 107)
local optArrows = vButton("", -110, 100, 107)
local optLookers = vButton("", 3, 100, 107)
local optTeam = vButton("", -110, 132, 107)
local optHealth = vButton("", 3, 132, 107)
vLabel("Max distance", -110, 166, 80)
local maxDistBox = Instance.new("TextBox")
maxDistBox.Size = UDim2.new(0, 60, 0, 26)
maxDistBox.Position = UDim2.new(0.5, -20, 0, 166)
maxDistBox.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
maxDistBox.Text = "1500"
maxDistBox.TextColor3 = Color3.fromRGB(255, 255, 255)
maxDistBox.Font = Enum.Font.Gotham
maxDistBox.TextSize = 12
maxDistBox.ClearTextOnFocus = false
maxDistBox.Parent = visFrame
Instance.new("UICorner", maxDistBox).CornerRadius = UDim.new(0, 6)
vLabel("studs", 44, 166, 40)

local lookersInfo = vLabel("", -120, 200, 240, 60, 11)
lookersInfo.TextYAlignment = Enum.TextYAlignment.Top
local visLegend = vLabel("[Page Down] Vision on / off.\nGold = player.  Red = looking at you.\nArrows at the screen edge point to players off screen.", -120, 300, 240, 60, 10)
visLegend.TextColor3 = Color3.fromRGB(130, 140, 150)

visionOn = false
local opts = {outline = true, tags = true, arrows = true, lookers = true, team = false, health = true}

local GOLD = Color3.fromRGB(214, 172, 96)
local RED = Color3.fromRGB(235, 80, 70)

-- overlay for arrows + the "looking at you" banner (inside the hub's ScreenGui)
local overlay = Instance.new("Frame")
overlay.Size = UDim2.new(1, 0, 1, 0)
overlay.BackgroundTransparency = 1
overlay.ZIndex = 0
overlay.Visible = false
overlay.Parent = screenGui
local banner = Instance.new("TextLabel")
banner.AnchorPoint = Vector2.new(0.5, 0)
banner.Position = UDim2.new(0.5, 0, 0, 70)
banner.Size = UDim2.new(0, 360, 0, 22)
banner.BackgroundColor3 = Color3.fromRGB(40, 14, 12)
banner.BackgroundTransparency = 0.25
banner.TextColor3 = Color3.fromRGB(255, 190, 170)
banner.Font = Enum.Font.GothamBold
banner.TextSize = 12
banner.Visible = false
banner.Parent = overlay
Instance.new("UICorner", banner).CornerRadius = UDim.new(0, 6)
local bannerStroke = Instance.new("UIStroke", banner)
bannerStroke.Color = RED
bannerStroke.Transparency = 0.3

local esp = {} -- player -> {highlight, tag, name, bar, fill, dist, arrow}

local function makeEsp(plr)
    local e = {}
    e.highlight = Instance.new("Highlight")
    e.highlight.FillTransparency = 0.85
    e.highlight.OutlineTransparency = 0
    e.highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
    e.highlight.Parent = visualFolder

    -- small tag: name, thin HP bar, distance
    local tag = Instance.new("BillboardGui")
    tag.Size = UDim2.new(0, 96, 0, 30)
    tag.StudsOffset = Vector3.new(0, 2.6, 0)
    tag.AlwaysOnTop = true
    tag.LightInfluence = 0
    tag.MaxDistance = 100000
    tag.Parent = visualFolder
    local name = Instance.new("TextLabel")
    name.Size = UDim2.new(1, 0, 0, 13)
    name.BackgroundTransparency = 1
    name.Font = Enum.Font.GothamBold
    name.TextSize = 11
    name.TextStrokeTransparency = 0.4
    name.TextColor3 = GOLD
    name.Text = plr.DisplayName
    name.Parent = tag
    local bar = Instance.new("Frame")
    bar.Position = UDim2.new(0.5, -24, 0, 15)
    bar.Size = UDim2.new(0, 48, 0, 3)
    bar.BackgroundColor3 = Color3.fromRGB(30, 20, 14)
    bar.BorderSizePixel = 0
    bar.Parent = tag
    local fill = Instance.new("Frame")
    fill.Size = UDim2.new(1, 0, 1, 0)
    fill.BackgroundColor3 = Color3.fromRGB(110, 220, 120)
    fill.BorderSizePixel = 0
    fill.Parent = bar
    local dist = Instance.new("TextLabel")
    dist.Position = UDim2.new(0, 0, 0, 19)
    dist.Size = UDim2.new(1, 0, 0, 10)
    dist.BackgroundTransparency = 1
    dist.Font = Enum.Font.Gotham
    dist.TextSize = 9
    dist.TextStrokeTransparency = 0.5
    dist.TextColor3 = Color3.fromRGB(230, 214, 180)
    dist.Parent = tag

    -- triangle at the screen edge
    local arrow = Instance.new("TextLabel")
    arrow.AnchorPoint = Vector2.new(0.5, 0.5)
    arrow.Size = UDim2.new(0, 18, 0, 18)
    arrow.BackgroundTransparency = 1
    arrow.Text = "▲"
    arrow.Font = Enum.Font.GothamBold
    arrow.TextSize = 16
    arrow.TextColor3 = GOLD
    arrow.TextStrokeTransparency = 0.3
    arrow.Visible = false
    arrow.Parent = overlay
    local arrowDist = Instance.new("TextLabel")
    arrowDist.AnchorPoint = Vector2.new(0.5, 0.5)
    arrowDist.Size = UDim2.new(0, 60, 0, 12)
    arrowDist.BackgroundTransparency = 1
    arrowDist.Font = Enum.Font.Gotham
    arrowDist.TextSize = 9
    arrowDist.TextColor3 = Color3.fromRGB(230, 214, 180)
    arrowDist.TextStrokeTransparency = 0.4
    arrowDist.Visible = false
    arrowDist.Parent = overlay

    e.tag, e.name, e.bar, e.fill, e.dist, e.arrow, e.arrowDist = tag, name, bar, fill, dist, arrow, arrowDist
    esp[plr] = e
    return e
end

local function removeEsp(plr)
    local e = esp[plr]
    if not e then return end
    for _, k in ipairs({"highlight", "tag", "arrow", "arrowDist"}) do
        if e[k] then pcall(function() e[k]:Destroy() end) end
    end
    esp[plr] = nil
end

local function hideEsp(e)
    e.highlight.Enabled = false
    e.tag.Enabled = false
    e.arrow.Visible = false
    e.arrowDist.Visible = false
end

-- Is this player facing me? (head direction within ~10 degrees of me)
local function isLookingAtMe(char, myPos)
    local head = char:FindFirstChild("Head")
    local part = (head and head:IsA("BasePart")) and head or char:FindFirstChild("HumanoidRootPart")
    if not part then return false end
    local toMe = myPos - part.Position
    if toMe.Magnitude < 1 then return false end
    return part.CFrame.LookVector:Dot(toMe.Unit) > 0.985
end

local accum = 0
local function update(dt)
    accum = accum + dt
    if accum < 1 / 20 then return end
    accum = 0
    local cam = workspace.CurrentCamera
    local myChar = player.Character
    local myRoot = myChar and myChar:FindFirstChild("HumanoidRootPart")
    if not cam then return end
    local myPos = myRoot and myRoot.Position or cam.CFrame.Position
    local maxDist = tonumber(maxDistBox.Text) or 1500
    local vp = cam.ViewportSize
    local center = vp / 2
    local lookers = {}

    for _, plr in ipairs(Players:GetPlayers()) do
        if plr ~= player then
            local char = plr.Character
            local hum = char and char:FindFirstChildOfClass("Humanoid")
            local root = char and (char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Head"))
            local e = esp[plr]
            local skipTeam = opts.team and plr.Team ~= nil and plr.Team == player.Team
            if not (char and hum and root and root:IsA("BasePart")) or skipTeam then
                if e then hideEsp(e) end
            else
                e = e or makeEsp(plr)
                local d = (root.Position - myPos).Magnitude
                if d > maxDist then
                    hideEsp(e)
                else
                    local looking = opts.lookers and isLookingAtMe(char, myPos) and d < 400
                    if looking then table.insert(lookers, plr.DisplayName .. " (" .. math.floor(d) .. ")") end
                    local color = looking and RED or GOLD

                    e.highlight.Adornee = char
                    e.highlight.OutlineColor = color
                    e.highlight.FillColor = color
                    e.highlight.Enabled = opts.outline

                    local head = char:FindFirstChild("Head")
                    e.tag.Adornee = (head and head:IsA("BasePart")) and head or root
                    e.tag.Enabled = opts.tags
                    e.name.Text = plr.DisplayName .. (looking and "  [!]" or "")
                    e.name.TextColor3 = color
                    local hpPct = hum.MaxHealth > 0 and math.clamp(hum.Health / hum.MaxHealth, 0, 1) or 0
                    e.bar.Visible = opts.health
                    e.fill.Size = UDim2.new(hpPct, 0, 1, 0)
                    e.fill.BackgroundColor3 = Color3.fromRGB(230, 70, 60):Lerp(Color3.fromRGB(110, 220, 120), hpPct)
                    e.dist.Text = (opts.health and (math.floor(hum.Health) .. " HP  ·  ") or "") .. math.floor(d) .. " studs"

                    -- edge triangle for players you can't see
                    local sp, onScreen = cam:WorldToViewportPoint(root.Position)
                    if opts.arrows and not onScreen then
                        local dir = Vector2.new(sp.X, sp.Y) - center
                        if sp.Z < 0 then dir = -dir end -- behind the camera: flip
                        if dir.Magnitude < 1 then dir = Vector2.new(0, 1) end
                        dir = dir.Unit
                        local margin = 40
                        local scale = math.min((center.X - margin) / math.max(math.abs(dir.X), 1e-3),
                            (center.Y - margin) / math.max(math.abs(dir.Y), 1e-3))
                        local pos = center + dir * scale
                        e.arrow.Position = UDim2.new(0, pos.X, 0, pos.Y)
                        e.arrow.Rotation = math.deg(math.atan2(dir.Y, dir.X)) + 90
                        e.arrow.TextColor3 = color
                        e.arrow.Visible = true
                        e.arrowDist.Position = UDim2.new(0, pos.X - dir.X * 18, 0, pos.Y - dir.Y * 18)
                        e.arrowDist.Text = math.floor(d) .. "m"
                        e.arrowDist.Visible = true
                    else
                        e.arrow.Visible = false
                        e.arrowDist.Visible = false
                    end
                end
            end
        end
    end

    if opts.lookers and #lookers > 0 then
        banner.Text = "Looking at you: " .. table.concat(lookers, ", ")
        banner.Visible = true
        lookersInfo.Text = "Looking at you now:\n" .. table.concat(lookers, "\n")
        lookersInfo.TextColor3 = Color3.fromRGB(255, 160, 140)
    else
        banner.Visible = false
        lookersInfo.Text = opts.lookers and "Nobody is looking at you." or ""
        lookersInfo.TextColor3 = Color3.fromRGB(150, 160, 170)
    end
    visStatus.Text = "Vision: ON  ·  " .. (#Players:GetPlayers() - 1) .. " other player(s)"
end

local function updateVisUI()
    visToggle.Text = visionOn and "Vision: ON" or "Vision: OFF"
    visToggle.BackgroundColor3 = visionOn and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    optOutline.Text = "Outline: " .. (opts.outline and "ON" or "OFF")
    optTags.Text = "Name tags: " .. (opts.tags and "ON" or "OFF")
    optArrows.Text = "Arrows: " .. (opts.arrows and "ON" or "OFF")
    optLookers.Text = "Lookers: " .. (opts.lookers and "ON" or "OFF")
    optTeam.Text = "Skip team: " .. (opts.team and "ON" or "OFF")
    optHealth.Text = "Health: " .. (opts.health and "ON" or "OFF")
    if not visionOn then visStatus.Text = "Vision: Off" end
end

local visConn, leaveConn = nil, nil
function startVision()
    if visionOn then return end
    visionOn = true
    overlay.Visible = true
    visConn = AIOHUB.on(RunService.Heartbeat, update)
    leaveConn = AIOHUB.on(Players.PlayerRemoving, removeEsp)
    log("Vision", "Vision on", "ok")
    updateVisUI()
end
function stopVision()
    visionOn = false
    if visConn then visConn:Disconnect() visConn = nil end
    if leaveConn then leaveConn:Disconnect() leaveConn = nil end
    for plr in pairs(esp) do removeEsp(plr) end
    overlay.Visible = false
    banner.Visible = false
    updateVisUI()
end

AIOHUB.on(visToggle.MouseButton1Click, function() if visionOn then stopVision() else startVision() end end)
local function bindOpt(btn, key)
    AIOHUB.on(btn.MouseButton1Click, function() opts[key] = not opts[key] updateVisUI() end)
end
bindOpt(optOutline, "outline")
bindOpt(optTags, "tags")
bindOpt(optArrows, "arrows")
bindOpt(optLookers, "lookers")
bindOpt(optTeam, "team")
bindOpt(optHealth, "health")
Scheduler.options.vision = {
    get = function()
        local c = {}
        for k, v in pairs(opts) do c[k] = v end
        return c
    end,
    set = function(t)
        if type(t) ~= "table" then return end
        for k, v in pairs(t) do if opts[k] ~= nil then opts[k] = v end end
        updateVisUI()
    end,
}
AIOHUB.on(screenGui.Destroying, function() if visionOn then stopVision() end end)

updateVisUI()
end -- section

-- ==========================================
-- [9] PRESETS + AUTO REJOIN
-- A preset remembers every box in the hub, the modes you picked and which features
-- are running. The starred preset loads by itself when the hub starts, and after
-- every auto rejoin (the hub re-runs itself through queue_on_teleport).
-- ==========================================
-- Shared with other sections:
local rejoinOn, stopRejoin
do
local TeleportService = game:GetService("TeleportService")
local P = {} -- all state for this page, in one table

local presetTab = Instance.new("TextButton")
presetTab.Visible = false
presetTab.Parent = tabContainer
P.frame = Instance.new("Frame")
P.frame.Size = UDim2.new(1, 0, 1, -70)
P.frame.Position = UDim2.new(0, 0, 0, 40)
P.frame.BackgroundTransparency = 1
P.frame.Visible = false
P.frame.Parent = mainFrame
tabs.Presets = {presetTab, P.frame}

function P.button(text, x, y, w, h, color)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0, w or 107, 0, h or 28)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = color or Color3.fromRGB(34, 39, 46)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(200, 215, 230)
    b.Font = Enum.Font.GothamSemibold
    b.TextSize = 11
    b.Parent = P.frame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end
function P.label(text, x, y, w, h, size)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0, w, 0, h or 26)
    l.Position = UDim2.new(0.5, x, 0, y)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(150, 160, 170)
    l.Font = Enum.Font.Gotham
    l.TextSize = size or 11
    l.TextWrapped = true
    l.TextXAlignment = Enum.TextXAlignment.Left
    l.Parent = P.frame
    return l
end
function P.box(text, x, y, w, h)
    local b = Instance.new("TextBox")
    b.Size = UDim2.new(0, w, 0, h or 26)
    b.Position = UDim2.new(0.5, x, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(34, 37, 38)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Font = Enum.Font.Gotham
    b.TextSize = 12
    b.ClearTextOnFocus = false
    b.Parent = P.frame
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
    return b
end
function P.header(text, y)
    local l = P.label(text, -110, y, 220, 20, 17)
    l.Font = Enum.Font.Garamond
    l.TextColor3 = Color3.fromRGB(232, 198, 122)
    l.TextXAlignment = Enum.TextXAlignment.Center
    return l
end

P.header("Presets", 2)
P.nameBox = P.box("", -110, 26, 150, 28)
P.nameBox.PlaceholderText = "preset name"
P.saveBtn = P.button("Save", 44, 26, 66, 28, Color3.fromRGB(34, 66, 96))

P.list = Instance.new("ScrollingFrame")
P.list.Size = UDim2.new(0, 220, 0, 150)
P.list.Position = UDim2.new(0.5, -110, 0, 60)
P.list.BackgroundColor3 = Color3.fromRGB(18, 19, 20)
P.list.BorderSizePixel = 0
P.list.ScrollBarThickness = 4
P.list.AutomaticCanvasSize = Enum.AutomaticSize.Y
P.list.CanvasSize = UDim2.new(0, 0, 0, 0)
P.list.Parent = P.frame
Instance.new("UICorner", P.list).CornerRadius = UDim.new(0, 6)
local listLayout = Instance.new("UIListLayout", P.list)
listLayout.Padding = UDim.new(0, 3)
listLayout.SortOrder = Enum.SortOrder.Name
local listPad = Instance.new("UIPadding", P.list)
listPad.PaddingTop, listPad.PaddingLeft, listPad.PaddingRight = UDim.new(0, 4), UDim.new(0, 4), UDim.new(0, 8)

P.info = P.label("★ = loads by itself when the hub starts and after every rejoin.", -110, 214, 220, 28, 10)

P.header("Auto Rejoin", 246)
P.rejoinBtn = P.button("", -110, 270, 107, 28)
P.rejoinNowBtn = P.button("Rejoin now", 3, 270, 107, 28)
P.label("Every (min)", -110, 302, 70)
P.everyBox = P.box("18", -36, 302, 40)
P.sameServerBtn = P.button("", 12, 302, 98, 26)
P.rejoinInfo = P.label("", -110, 330, 220, 54, 10)
P.rejoinInfo.TextYAlignment = Enum.TextYAlignment.Top
P.afkBtn = P.button("", -110, 388, 107, 26)
P.kickBtn = P.button("", 3, 388, 107, 26)
P.antiAfk = true     -- stop Roblox's 20-minute idle kick
P.kickRejoin = true  -- rejoin by itself when the game disconnects / kicks you

P.presets = loadStore("Presets") or {}
P.presets.__needsMigration = nil
P.auto = nil         -- name of the starred preset
P.sameServer = true
rejoinOn = false
P.nextRejoin = 0

local SESSION_FILE = ROOT_FOLDER .. "/_session.json"
local HUB_FILES = {ROOT_FOLDER .. "/Tempus.lua", ROOT_FOLDER .. "/AIO_UtilityHub.lua", "AIO_UtilityHub.lua", "Tempus.lua"}

-- settings that live outside the presets (star + rejoin) are kept in _session.json
local function readSession() return readJson(SESSION_FILE) or {} end
local function writeSession(t) ensureFolder(ROOT_FOLDER) return writeJson(SESSION_FILE, t) end

-- every TextBox of the hub (except this page), in a fixed order
local function hubBoxes()
    local list = {}
    for _, d in ipairs(mainFrame:GetDescendants()) do
        if d:IsA("TextBox") and not d:IsDescendantOf(P.frame) then table.insert(list, d) end
    end
    return list
end

-- ===== capture / apply =====
function P.capture()
    local snap = {boxes = {}, running = {}, options = {}, savedAt = os.time()}
    for i, b in ipairs(hubBoxes()) do
        snap.boxes["b" .. i] = {text = b.Text, at = tostring(b.Position)}
    end
    for name, f in pairs(Scheduler.features) do
        local ok, on = pcall(f.get)
        snap.running[name] = ok and on and true or false
    end
    for name, o in pairs(Scheduler.options) do
        local ok, val = pcall(o.get)
        if ok then snap.options[name] = val end
    end
    return snap
end

function P.apply(snap, label)
    if type(snap) ~= "table" then return end
    -- 1) stop what's running so nothing fights while settings change
    for _, f in pairs(Scheduler.features) do
        local ok, on = pcall(f.get)
        if ok and on then pcall(f.stop) end
    end
    AIOHUB.wait(0.2)
    -- 2) text boxes (focus + release so each box's own "on change" code runs)
    local boxes = hubBoxes()
    local restored = 0
    for key, v in pairs(snap.boxes or {}) do
        local b = boxes[tonumber(key:sub(2))]
        if b and type(v) == "table" and v.at == tostring(b.Position) and type(v.text) == "string" then
            if b.Text ~= v.text then
                b.Text = v.text
                pcall(function() b:CaptureFocus() b:ReleaseFocus(false) end)
            end
            restored = restored + 1
        end
    end
    -- 3) modes / options
    for name, val in pairs(snap.options or {}) do
        local o = Scheduler.options[name]
        if o then pcall(o.set, val) end
    end
    -- 4) start what was running (farm last, so the helpers are ready)
    local order = {"pets", "autobuy", "breeder", "hatchery", "shards", "sprouts", "vision", "move", "tpwalk",
        "keys", "clicker", "zone", "hunt", "farm"}
    local started = {}
    for _, name in ipairs(order) do
        local f = Scheduler.features[name]
        if f and snap.running and snap.running[name] then
            AIOHUB.spawn(function() pcall(f.start) end)
            table.insert(started, name)
            AIOHUB.wait(0.3)
        end
    end
    log("Presets", string.format("Loaded '%s': %d box(es), started %s", label or "?", restored,
        #started > 0 and table.concat(started, ", ") or "nothing"), "ok")
    notify("Loaded preset " .. (label or ""))
end

-- ===== list UI =====
function P.render()
    for _, c in ipairs(P.list:GetChildren()) do
        if c:IsA("Frame") then c:Destroy() end
    end
    local names = {}
    for n in pairs(P.presets) do if n ~= "__needsMigration" then table.insert(names, n) end end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    for _, n in ipairs(names) do
        local row = Instance.new("Frame")
        row.Name = n
        row.Size = UDim2.new(1, 0, 0, 26)
        row.BackgroundColor3 = Color3.fromRGB(28, 30, 31)
        row.BorderSizePixel = 0
        row.Parent = P.list
        Instance.new("UICorner", row).CornerRadius = UDim.new(0, 4)
        local star = Instance.new("TextButton")
        star.Size = UDim2.new(0, 22, 1, 0)
        star.BackgroundTransparency = 1
        star.Text = (P.auto == n) and "★" or "☆"
        star.TextColor3 = Color3.fromRGB(232, 198, 122)
        star.Font = Enum.Font.GothamBold
        star.TextSize = 14
        star.Parent = row
        local load = Instance.new("TextButton")
        load.Size = UDim2.new(1, -70, 1, 0)
        load.Position = UDim2.new(0, 24, 0, 0)
        load.BackgroundTransparency = 1
        load.Text = n
        load.TextXAlignment = Enum.TextXAlignment.Left
        load.TextTruncate = Enum.TextTruncate.AtEnd
        load.TextColor3 = Color3.fromRGB(210, 210, 210)
        load.Font = Enum.Font.GothamSemibold
        load.TextSize = 11
        load.Parent = row
        local over = Instance.new("TextButton")
        over.Size = UDim2.new(0, 22, 0, 20)
        over.Position = UDim2.new(1, -48, 0.5, -10)
        over.BackgroundColor3 = Color3.fromRGB(34, 66, 96)
        over.Text = "↻"
        over.TextColor3 = Color3.fromRGB(255, 255, 255)
        over.Font = Enum.Font.GothamBold
        over.TextSize = 12
        over.Parent = row
        Instance.new("UICorner", over).CornerRadius = UDim.new(0, 4)
        local del = Instance.new("TextButton")
        del.Size = UDim2.new(0, 22, 0, 20)
        del.Position = UDim2.new(1, -24, 0.5, -10)
        del.BackgroundColor3 = Color3.fromRGB(50, 25, 25)
        del.Text = "X"
        del.TextColor3 = Color3.fromRGB(255, 120, 120)
        del.Font = Enum.Font.GothamBold
        del.TextSize = 11
        del.Parent = row
        Instance.new("UICorner", del).CornerRadius = UDim.new(0, 4)

        AIOHUB.on(load.MouseButton1Click, function()
            P.info.Text = "Loading '" .. n .. "'..."
            AIOHUB.spawn(function()
                P.apply(P.presets[n], n)
                P.info.Text = "Loaded '" .. n .. "'."
            end)
        end)
        AIOHUB.on(over.MouseButton1Click, function()
            P.presets[n] = P.capture()
            saveWithNotice("Presets", P.presets, "preset '" .. n .. "'")
            P.info.Text = "Updated '" .. n .. "' with your current setup."
        end)
        AIOHUB.on(del.MouseButton1Click, function()
            P.presets[n] = nil
            if P.auto == n then P.auto = nil end
            saveWithNotice("Presets", P.presets, "presets")
            P.saveSession()
            P.render()
        end)
        AIOHUB.on(star.MouseButton1Click, function()
            P.auto = (P.auto == n) and nil or n
            P.saveSession()
            P.render()
            P.info.Text = P.auto and ("'" .. n .. "' will load on start and after rejoins.") or "No auto-load preset."
        end)
    end
    if #names == 0 then
        P.info.Text = "No presets yet: set things up, type a name, press Save."
    end
end

function P.saveSession(extra)
    local sess = readSession()
    sess.auto = P.auto
    sess.rejoin = rejoinOn
    sess.every = tonumber(P.everyBox.Text) or 18
    sess.sameServer = P.sameServer
    sess.antiAfk = P.antiAfk
    sess.kickRejoin = P.kickRejoin
    if extra then for k, v in pairs(extra) do sess[k] = v end end
    writeSession(sess)
end

AIOHUB.on(P.saveBtn.MouseButton1Click, function()
    local n = P.nameBox.Text:match("^%s*(.-)%s*$")
    if n == "" then notify("Type a preset name first", true) return end
    P.presets[n] = P.capture()
    saveWithNotice("Presets", P.presets, "preset '" .. n .. "'")
    P.nameBox.Text = ""
    P.render()
    P.info.Text = "Saved '" .. n .. "'. Tap ☆ to auto-load it."
end)

-- ===== auto rejoin =====
local function queueTeleportFn()
    if type(queue_on_teleport) == "function" then return queue_on_teleport end
    if type(queueonteleport) == "function" then return queueonteleport end
    if type(syn) == "table" and type(syn.queue_on_teleport) == "function" then return syn.queue_on_teleport end
    return nil
end
local function hubFile()
    if type(isfile) ~= "function" then return nil end
    for _, f in ipairs(HUB_FILES) do
        local ok, exists = pcall(isfile, f)
        if ok and exists then return f end
    end
    return nil
end

function P.updateRejoinUI()
    P.rejoinBtn.Text = rejoinOn and "Auto rejoin: ON" or "Auto rejoin: OFF"
    P.rejoinBtn.BackgroundColor3 = rejoinOn and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    P.sameServerBtn.Text = P.sameServer and "Same server" or "Any server"
    local lines = {}
    if rejoinOn then
        local left = math.floor(math.max(0, P.nextRejoin - os.clock()))
        table.insert(lines, string.format("Next rejoin in %d:%02d", math.floor(left / 60), left % 60))
    end
    if not queueTeleportFn() then
        table.insert(lines, "Your executor has no queue_on_teleport: the hub can't restart by itself.")
    elseif not hubFile() then
        table.insert(lines, "Put AIO_UtilityHub.lua in workspace/TempusAeternum/ so it can restart after rejoining.")
    else
        table.insert(lines, "After rejoining: loads " .. (P.auto and ("'" .. P.auto .. "'") or "your setup from right before"))
    end
    P.rejoinInfo.Text = table.concat(lines, "\n")
end

function P.rejoin(anyServer)
    local qot = queueTeleportFn()
    local file = hubFile()
    -- remember the current setup in case no preset is starred
    P.presets["_last session"] = P.capture()
    pcall(saveStore, "Presets", P.presets)
    P.saveSession({pending = true, pendingAt = os.time(), loadName = P.auto or "_last session"})
    if qot and file then
        pcall(qot, string.format([[
if not game:IsLoaded() then game.Loaded:Wait() end
task.wait(5)
local ok, src = pcall(readfile, %q)
if ok and type(src) == "string" and #src > 0 then
    local fn = loadstring(src)
    if fn then task.spawn(fn) end
end
]], file))
    end
    local same = P.sameServer and not anyServer
    log("Rejoin", "Rejoining now (" .. (same and "same server" or "any server") .. ")", "ok")
    pcall(notify, "Rejoining...")
    AIOHUB.wait(0.5)
    local ok = false
    if same and game.JobId ~= "" then
        ok = pcall(function() TeleportService:TeleportToPlaceInstance(game.PlaceId, game.JobId, player) end)
    end
    if not ok then
        pcall(function() TeleportService:Teleport(game.PlaceId, player) end)
    end
end

-- if the same-server rejoin fails (server full / closing), try any server
AIOHUB.on(TeleportService.TeleportInitFailed, function(plr)
    if plr == player and (rejoinOn or P.kicked) then
        log("Rejoin", "Same-server rejoin failed, joining any server", "warn")
        AIOHUB.wait(2)
        pcall(function() TeleportService:Teleport(game.PlaceId, player) end)
    end
end)

local rejoinLoop = 0
local function startRejoin()
    rejoinOn = true
    rejoinLoop = rejoinLoop + 1
    local my = rejoinLoop
    P.nextRejoin = os.clock() + math.max(tonumber(P.everyBox.Text) or 18, 1) * 60
    P.saveSession()
    log("Rejoin", "Auto rejoin on, every " .. P.everyBox.Text .. " min", "ok")
    AIOHUB.spawn(function()
        while rejoinOn and my == rejoinLoop do
            P.updateRejoinUI()
            if os.clock() >= P.nextRejoin then
                P.rejoin()
                P.nextRejoin = os.clock() + 60 -- if the teleport didn't happen, try again in a minute
            end
            AIOHUB.wait(1)
        end
    end)
    P.updateRejoinUI()
end
function stopRejoin()
    if rejoinOn then log("Rejoin", "Auto rejoin off") end
    rejoinOn = false
    rejoinLoop = rejoinLoop + 1
    P.saveSession()
    P.updateRejoinUI()
end

AIOHUB.on(P.rejoinBtn.MouseButton1Click, function() if rejoinOn then stopRejoin() else startRejoin() end end)
AIOHUB.on(P.rejoinNowBtn.MouseButton1Click, function() AIOHUB.spawn(P.rejoin) end)
AIOHUB.on(P.sameServerBtn.MouseButton1Click, function()
    P.sameServer = not P.sameServer
    P.saveSession()
    P.updateRejoinUI()
end)
AIOHUB.on(P.everyBox.FocusLost, function()
    if rejoinOn then P.nextRejoin = os.clock() + math.max(tonumber(P.everyBox.Text) or 18, 1) * 60 end
    P.saveSession()
end)

-- ===== anti-AFK + rejoin on kick =====
function P.updateGuardUI()
    P.afkBtn.Text = P.antiAfk and "Anti-AFK: ON" or "Anti-AFK: OFF"
    P.afkBtn.BackgroundColor3 = P.antiAfk and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
    P.kickBtn.Text = P.kickRejoin and "Kick rejoin: ON" or "Kick rejoin: OFF"
    P.kickBtn.BackgroundColor3 = P.kickRejoin and Color3.fromRGB(163, 62, 62) or Color3.fromRGB(41, 98, 77)
end

-- Roblox fires Idled after ~2 min of no input; a fake right-click resets the 20-minute kick timer
AIOHUB.on(player.Idled, function()
    if not P.antiAfk then return end
    local ok = pcall(function()
        local vu = game:GetService("VirtualUser")
        vu:CaptureController()
        vu:ClickButton2(Vector2.new())
    end)
    if not ok then
        pcall(function()
            VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.RightShift, false, game)
            AIOHUB.wait(0.05)
            VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.RightShift, false, game)
        end)
    end
end)

-- Disconnected / kicked / "server shutting down": the error box shows up -> rejoin (any server),
-- retrying every 10 s for up to 5 minutes. The hub restarts itself the same way as auto rejoin.
P.kicked = false
function P.onKicked(why)
    if not P.kickRejoin or P.kicked then return end
    P.kicked = true
    log("Rejoin", "Disconnected (" .. tostring(why or "?") .. "), rejoining", "warn")
    AIOHUB.spawn(function()
        AIOHUB.wait(2)
        for _ = 1, 30 do
            if not P.kickRejoin then break end
            pcall(P.rejoin, true)
            AIOHUB.wait(10)
        end
        P.kicked = false
    end)
end
pcall(function()
    local GS = game:GetService("GuiService")
    AIOHUB.on(GS.ErrorMessageChanged, function()
        local msg = GS:GetErrorMessage()
        if msg and msg ~= "" then P.onKicked(msg) end
    end)
end)
pcall(function()
    local overlay = game:GetService("CoreGui"):WaitForChild("RobloxPromptGui", 10):WaitForChild("promptOverlay", 10)
    AIOHUB.on(overlay.ChildAdded, function(c)
        if c.Name == "ErrorPrompt" then
            AIOHUB.wait(0.5)
            local msg = c:FindFirstChild("MessageArea", true)
            msg = msg and msg:FindFirstChildWhichIsA("TextLabel", true)
            P.onKicked(msg and msg.Text or "error prompt")
        end
    end)
end)

AIOHUB.on(P.afkBtn.MouseButton1Click, function()
    P.antiAfk = not P.antiAfk
    log("Rejoin", "Anti-AFK " .. (P.antiAfk and "on" or "off"))
    P.saveSession()
    P.updateGuardUI()
end)
AIOHUB.on(P.kickBtn.MouseButton1Click, function()
    P.kickRejoin = not P.kickRejoin
    log("Rejoin", "Rejoin on kick " .. (P.kickRejoin and "on" or "off"))
    P.saveSession()
    P.updateGuardUI()
end)

-- ===== on start: restore star / rejoin, load the right preset =====
do
    local sess = readSession()
    P.auto = (type(sess.auto) == "string" and P.presets[sess.auto]) and sess.auto or nil
    P.sameServer = sess.sameServer ~= false
    if tonumber(sess.every) then P.everyBox.Text = tostring(sess.every) end
    P.antiAfk = sess.antiAfk ~= false
    P.kickRejoin = sess.kickRejoin ~= false
    P.updateGuardUI()
    local justRejoined = sess.pending and tonumber(sess.pendingAt) and os.time() - sess.pendingAt < 600
    local toLoad = justRejoined and sess.loadName or P.auto
    if justRejoined then
        sess.pending = false
        writeSession(sess)
    end
    P.render()
    if toLoad and P.presets[toLoad] then
        AIOHUB.delay(3, function()
            P.info.Text = "Auto-loading '" .. toLoad .. "'..."
            P.apply(P.presets[toLoad], toLoad)
            P.info.Text = "Auto-loaded '" .. toLoad .. "'."
        end)
    end
    if justRejoined and sess.rejoin then
        AIOHUB.delay(4, startRejoin)
    elseif sess.rejoin then
        P.rejoinInfo.Text = "Auto rejoin was on last time. Turn it on again if you want it."
    end
    P.updateRejoinUI()
end

-- top-level features for presets
Scheduler.features.farm = {get = function() return farming end, start = startFarm, stop = stopFarm}
Scheduler.features.tpwalk = {get = function() return tpWalking end, start = startTpWalk, stop = stopTpWalk}
Scheduler.features.hunt = {get = function() return huntRunning end, start = startHunt, stop = stopHunt}
Scheduler.features.vision = {get = function() return visionOn end, start = startVision, stop = stopVision}
Scheduler.features.keys = {get = function() return keysRunning end, start = startKeys, stop = stopKeys}
Scheduler.features.clicker = {get = function() return isClicking end, start = startClicker, stop = stopClicker}
Scheduler.features.zone = {get = function() return isWalking end, start = startZoneMover, stop = stopZoneMover}
end -- section

-- ==========================================
-- MASTER INPUT LISTENER
-- ==========================================
local inputConnection = nil

local function killAll()
    if not AIOHUB.alive then return end
    -- every feature that registered itself (pets, shards, sprouts, ...)
    for _, f in pairs(Scheduler.features) do
        pcall(function() if f.get() then f.stop() end end)
    end
    stopRejoin()
    stopHatch()
    stopVision()
    stopAutoBreed()
    stopAutoBuy()
    stopHunt()
    stopTpWalk()
    stopKeys()
    stopZoneMover()
    stopClicker()
    stopRecording()
    stopPlayback()
    stopFarm()
    local char = player.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if hum then hum.WalkSpeed = 16 hum.AutoRotate = true restoreJump(hum) end
    if inputConnection then inputConnection:Disconnect() inputConnection = nil end
    pcall(function() game:GetService("RunService"):UnbindFromRenderStep("TempusAeternum_HuntLock") end)
    Scheduler.owner, Scheduler.priority = nil, nil
    -- stop every loop, timer and event of the hub (anti-AFK, kick rejoin, watchers...)
    AIOHUB.shutdown()
    if _G.AIO_HUB_KILL == killAll then _G.AIO_HUB_KILL = nil end
    if screenGui then screenGui:Destroy() end
    if visualFolder then visualFolder:Destroy() end
    log = function() end
end
_G.AIO_HUB_KILL = killAll

AIOHUB.on(killBtn.MouseButton1Click, killAll)

inputConnection = AIOHUB.on(UserInputService.InputBegan, function(input, gameProcessed)
    -- SELF-DESTRUCT PANIC BUTTON (END Key)
    if input.KeyCode == Enum.KeyCode.End then
        killAll()
        return
    end

    -- Master Stop Switch (Numpad 0 or Insert)
    if input.KeyCode == Enum.KeyCode.KeypadZero or input.KeyCode == Enum.KeyCode.Insert then
        stopHunt()
        stopTpWalk()
        stopKeys()
        stopZoneMover()
        stopClicker()
        stopRecording()
        stopPlayback()
        stopFarm()
        return
    end

    -- Macro hotkeys (ignored while typing in a textbox)
    if not UserInputService:GetFocusedTextBox() then
        if input.KeyCode == Enum.KeyCode.KeypadPlus then
            if isRecording then stopRecording() else startRecording() end
            return
        elseif input.KeyCode == Enum.KeyCode.KeypadMinus then
            if isPlaying then stopPlayback() else startPlayback() end
            return
        elseif input.KeyCode == Enum.KeyCode.KeypadDivide then
            if farming then stopFarm() else startFarm() end
            return
        elseif input.KeyCode == Enum.KeyCode.KeypadMultiply then
            loopMacro = not loopMacro
            updateMacroButtons()
            return
        end
    end

    -- Vision (Page Down)
    if input.KeyCode == Enum.KeyCode.PageDown and not UserInputService:GetFocusedTextBox() then
        if visionOn then stopVision() else startVision() end
        return
    end

    -- Hunt (Home)
    if input.KeyCode == Enum.KeyCode.Home and not UserInputService:GetFocusedTextBox() then
        if huntRunning then stopHunt() else startHunt() end
        return
    end

    -- TP walk (Numpad 4 toggle, Numpad 5 next level)
    if not UserInputService:GetFocusedTextBox() then
        if input.KeyCode == Enum.KeyCode.KeypadFour then
            if tpWalking then stopTpWalk() else startTpWalk() end
            return
        elseif input.KeyCode == Enum.KeyCode.KeypadFive then
            nextTpLevel()
            return
        end
    end

    -- Auto Keys Toggle (Numpad 1)
    if input.KeyCode == Enum.KeyCode.KeypadOne then
        if keysRunning then stopKeys() else startKeys() end
        return
    end
    
    -- Clicker Hard Override (R-Ctrl)
    if input.KeyCode == Enum.KeyCode.RightControl then
        if isClicking then stopClicker() else startClicker() end
        return
    end
    
    if gameProcessed and input.UserInputType ~= Enum.UserInputType.MouseMovement then return end
    
    -- Clicker Target Add (Right Shift)
    if input.KeyCode == Enum.KeyCode.RightShift then
        if not isClicking then
            local pos = UserInputService:GetMouseLocation()
            table.insert(clickPoints, {X = pos.X, Y = pos.Y})
            drawDots()
        end
    -- Zone Walker Setup & Toggle
    elseif input.KeyCode == Enum.KeyCode.KeypadSeven then
        local feet = getFeetPosition()
        if feet then cornerA = feet updateZoneVisuals() updateZoneStatus() end
    elseif input.KeyCode == Enum.KeyCode.KeypadEight then
        local feet = getFeetPosition()
        if feet then cornerB = feet updateZoneVisuals() updateZoneStatus() end
    elseif input.KeyCode == Enum.KeyCode.KeypadNine then
        if isWalking then stopZoneMover() else startZoneMover() end
    elseif input.KeyCode == Enum.KeyCode.KeypadSix then
        teleportMode = not teleportMode
        updateModeButton()
    elseif input.KeyCode == Enum.KeyCode.KeypadTwo then
        setSafeSpot()
    elseif input.KeyCode == Enum.KeyCode.KeypadThree then
        freeMode = not freeMode
        updateModeButton()
    end
end)

-- ==========================================
-- CHRONOS THEME + CLOCK WHEEL (hold Left Ctrl)
-- The hub starts hidden. Hold Left Ctrl to open the clock wheel, point at a section and
-- let go to open it. Let go in the middle to hide the hub. Tap Ctrl to show / hide.
-- ==========================================
do
    local TweenService = game:GetService("TweenService")
    local RunService = game:GetService("RunService")

    local GOLD = Color3.fromRGB(214, 172, 96)
    local GOLD_LIGHT = Color3.fromRGB(255, 222, 150)
    local BRONZE = Color3.fromRGB(110, 80, 42)
    local BRONZE_DIM = Color3.fromRGB(88, 68, 40)
    local FACE = Color3.fromRGB(16, 13, 10)
    local SERIF = Enum.Font.Garamond
    local NUMERAL_FONT = Enum.Font.Merriweather -- draws II / III / IV cleanly

    local function tween(obj, t, props, style, dir)
        local tw = TweenService:Create(obj, TweenInfo.new(t, style or Enum.EasingStyle.Quint, dir or Enum.EasingDirection.Out), props)
        tw:Play()
        return tw
    end

    ------------------------------------------------------------------
    -- 1) Re-skin the hub window: dark walnut + brass
    ------------------------------------------------------------------
    local PALETTE = {
        ["20,22,24"] = Color3.fromRGB(17, 14, 11),
        ["34,39,46"] = Color3.fromRGB(40, 32, 22),
        ["34,37,38"] = Color3.fromRGB(34, 27, 19),
        ["28,30,31"] = Color3.fromRGB(30, 24, 17),
        ["18,19,20"] = Color3.fromRGB(15, 12, 9),
        ["50,55,60"] = Color3.fromRGB(96, 72, 38),
        ["24,27,31"] = Color3.fromRGB(26, 21, 15),
    }
    local TEXT_PALETTE = {
        ["255,255,255"] = Color3.fromRGB(246, 232, 204),
        ["200,215,230"] = Color3.fromRGB(228, 206, 160),
        ["200,200,200"] = Color3.fromRGB(214, 198, 166),
        ["210,210,210"] = Color3.fromRGB(220, 204, 172),
        ["150,150,150"] = Color3.fromRGB(165, 148, 118),
        ["130,140,150"] = Color3.fromRGB(150, 132, 100),
        ["150,160,170"] = Color3.fromRGB(172, 152, 116),
    }
    local function key(c)
        return string.format("%d,%d,%d", math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5))
    end
    -- Coloured action buttons get a themed look instead of flat green / red / blue:
    --   go    (was green) -> dark walnut, gold border, gold lettering
    --   stop  (was red)   -> deep wine, bright gold border, light gold lettering
    --   save  (was blue)  -> polished bronze, parchment lettering
    local ROLES = {
        go = {bg = Color3.fromRGB(44, 32, 19), text = Color3.fromRGB(240, 204, 128),
              stroke = GOLD, strokeT = 0.15, thick = 1.5},
        stop = {bg = Color3.fromRGB(92, 30, 32), text = Color3.fromRGB(255, 226, 170),
                stroke = GOLD_LIGHT, strokeT = 0, thick = 1.8},
        save = {bg = Color3.fromRGB(104, 74, 36), text = Color3.fromRGB(250, 236, 206),
                stroke = GOLD_LIGHT, strokeT = 0.35, thick = 1.2},
        dim = {bg = Color3.fromRGB(48, 24, 22), text = Color3.fromRGB(230, 190, 160),
               stroke = GOLD, strokeT = 0.5, thick = 1},
    }
    local ROLE_OF = {
        ["41,98,77"] = "go", ["46,117,89"] = "go", ["30,120,85"] = "go",
        ["163,62,62"] = "stop", ["140,50,50"] = "stop", ["200,80,80"] = "stop",
        ["34,66,96"] = "save", ["34,80,96"] = "save", ["96,66,34"] = "save",
        ["50,25,25"] = "dim",
    }
    local DEFAULT_TEXT = Color3.fromRGB(246, 232, 204)

    local function sheen(o)
        if o:FindFirstChild("ThemeSheen") then return end
        local g = Instance.new("UIGradient")
        g.Name = "ThemeSheen"
        g.Rotation = 90
        g.Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 255, 255)),
            ColorSequenceKeypoint.new(0.5, Color3.fromRGB(225, 225, 225)),
            ColorSequenceKeypoint.new(1, Color3.fromRGB(170, 170, 170)),
        })
        g.Parent = o
    end

    local function skin(o)
        if not o:IsA("GuiObject") then return end
        local isText = o:IsA("TextLabel") or o:IsA("TextButton") or o:IsA("TextBox")
        local st = nil
        if (o:IsA("TextButton") or o:IsA("TextBox")) and o.BackgroundTransparency < 1 then
            st = o:FindFirstChildOfClass("UIStroke")
            if not st then
                st = Instance.new("UIStroke")
                st.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
                st.Color = GOLD
                st.Transparency = 0.72
                st.Parent = o
            end
        end
        local function setRole(name)
            local r = ROLES[name]
            o:SetAttribute("ThemeRole", name)
            o.BackgroundColor3 = r.bg
            if isText then o.TextColor3 = r.text end
            if st then
                st.Color, st.Transparency, st.Thickness = r.stroke, r.strokeT, r.thick
            end
            if o:IsA("TextButton") then
                sheen(o)
                o.Font = Enum.Font.GothamBold
            end
        end
        local function bg()
            local k = key(o.BackgroundColor3)
            local role = ROLE_OF[k]
            if role and o:IsA("TextButton") then
                setRole(role)
                return
            end
            local n = PALETTE[k]
            if n then
                o.BackgroundColor3 = n
                if o:GetAttribute("ThemeRole") then
                    -- went back to a plain button
                    o:SetAttribute("ThemeRole", nil)
                    if isText then o.TextColor3 = DEFAULT_TEXT end
                    if st then st.Color, st.Transparency, st.Thickness = GOLD, 0.72, 1 end
                end
            end
        end
        bg()
        AIOHUB.on(o:GetPropertyChangedSignal("BackgroundColor3"), bg)
        if isText then
            local function tc()
                local role = o:GetAttribute("ThemeRole")
                if role then
                    if o.TextColor3 ~= ROLES[role].text then o.TextColor3 = ROLES[role].text end
                    return
                end
                local n = TEXT_PALETTE[key(o.TextColor3)]
                if n then o.TextColor3 = n end
            end
            tc()
            AIOHUB.on(o:GetPropertyChangedSignal("TextColor3"), tc)
        end
    end
    skin(mainFrame)
    for _, d in ipairs(mainFrame:GetDescendants()) do skin(d) end
    AIOHUB.on(mainFrame.DescendantAdded, function(d) AIOHUB.defer(skin, d) end)

    do -- levers (own scope keeps the local count down)
    ------------------------------------------------------------------
    -- Levers: the big on/off buttons become a brass lever + a small
    -- steampunk screen showing what it controls and whether it's running.
    -- (The button itself still takes the click, so everything works as before.)
    ------------------------------------------------------------------
    local LEVERS = {
        ZONE = {title = "ZONE HUNTER", on = "HUNTING", key = "NUM 9", state = function() return isWalking end},
        CLICKER = {title = "CLICKER", on = "CLICKING", key = "R-CTRL", state = function() return isClicking end},
        RECORD = {title = "RECORDER", short = "REC", on = "RECORDING", shortOn = "REC", key = "NUM +", state = function() return isRecording end},
        PLAYBACK = {title = "PLAYBACK", short = "PLAY", on = "PLAYING", shortOn = "PLAY", key = "NUM -", state = function() return isPlaying end},
        FARM = {title = "AUTO FARM", on = "FARMING", key = "NUM /", state = function() return farming end},
        VISION = {title = "VISION", on = "WATCHING", key = "PG DN", state = function() return visionOn end},
        HUNT = {title = "HUNTER", on = "LOCKED ON", key = "HOME", state = function() return huntRunning end},
        TPWALK = {title = "TP WALK", on = "ENGAGED", key = "NUM 4", state = function() return tpWalking end},
    }
    local AMBER = Color3.fromRGB(255, 182, 72)
    local AMBER_DIM = Color3.fromRGB(150, 104, 44)
    local BRASS = Color3.fromRGB(96, 68, 34)
    local levers = {}

    local function rivets(parent, inset)
        for _, c in ipairs({{0, 0}, {1, 0}, {0, 1}, {1, 1}}) do
            local r = Instance.new("Frame")
            r.AnchorPoint = Vector2.new(0.5, 0.5)
            r.Position = UDim2.new(c[1], c[1] == 0 and inset or -inset, c[2], c[2] == 0 and inset or -inset)
            r.Size = UDim2.new(0, 3, 0, 3)
            r.BackgroundColor3 = GOLD_LIGHT
            r.BorderSizePixel = 0
            r.ZIndex = 4
            r.Parent = parent
            Instance.new("UICorner", r).CornerRadius = UDim.new(1, 0)
        end
    end

    local function buildLever(btn)
        local spec = LEVERS[btn:GetAttribute("Lever")]
        if not spec then return end
        local h = btn.AbsoluteSize.Y > 0 and btn.AbsoluteSize.Y or btn.Size.Y.Offset
        local w = btn.AbsoluteSize.X > 0 and btn.AbsoluteSize.X or btn.Size.X.Offset

        -- hide the old button look (it stays as the click area)
        btn.AutoButtonColor = false
        btn.BackgroundTransparency = 1
        btn.TextTransparency = 1
        local oldStroke = btn:FindFirstChildOfClass("UIStroke")
        if oldStroke then oldStroke.Enabled = false end

        -- lever plate
        local plate = Instance.new("Frame")
        plate.Size = UDim2.new(0, 32, 1, 0)
        plate.BackgroundColor3 = BRASS
        plate.BorderSizePixel = 0
        plate.ZIndex = 2
        plate.Parent = btn
        Instance.new("UICorner", plate).CornerRadius = UDim.new(0, 5)
        local plateStroke = Instance.new("UIStroke", plate)
        plateStroke.Color = GOLD
        plateStroke.Thickness = 1.5
        local plateSheen = Instance.new("UIGradient", plate)
        plateSheen.Rotation = 90
        plateSheen.Color = ColorSequence.new(Color3.fromRGB(255, 255, 255), Color3.fromRGB(150, 150, 150))
        rivets(plate, 4)
        -- the slot the lever moves in
        local slot = Instance.new("Frame")
        slot.AnchorPoint = Vector2.new(0.5, 0)
        slot.Position = UDim2.new(0.5, 0, 0, 5)
        slot.Size = UDim2.new(0, 18, 0, 3)
        slot.BackgroundColor3 = Color3.fromRGB(20, 14, 8)
        slot.BorderSizePixel = 0
        slot.ZIndex = 3
        slot.Parent = plate
        Instance.new("UICorner", slot).CornerRadius = UDim.new(1, 0)

        -- the handle swings around a pivot near the bottom of the plate
        local length = h - 4
        local pivot = Instance.new("Frame")
        pivot.AnchorPoint = Vector2.new(0.5, 0.5)
        pivot.Position = UDim2.new(0.5, 0, 1, -6)
        pivot.Size = UDim2.new(0, length * 2, 0, length * 2)
        pivot.BackgroundTransparency = 1
        pivot.ZIndex = 5
        pivot.Rotation = -32
        pivot.Parent = plate
        local rod = Instance.new("Frame")
        rod.AnchorPoint = Vector2.new(0.5, 1)
        rod.Position = UDim2.new(0.5, 0, 0.5, 0)
        rod.Size = UDim2.new(0, 3, 0, length)
        rod.BackgroundColor3 = Color3.fromRGB(200, 196, 186)
        rod.BorderSizePixel = 0
        rod.ZIndex = 5
        rod.Parent = pivot
        local knob = Instance.new("Frame")
        knob.AnchorPoint = Vector2.new(0.5, 0.5)
        knob.Position = UDim2.new(0.5, 0, 0.5, -length)
        knob.Size = UDim2.new(0, 11, 0, 11)
        knob.BackgroundColor3 = Color3.fromRGB(120, 40, 30)
        knob.BorderSizePixel = 0
        knob.ZIndex = 6
        knob.Parent = pivot
        Instance.new("UICorner", knob).CornerRadius = UDim.new(1, 0)
        local knobStroke = Instance.new("UIStroke", knob)
        knobStroke.Color = GOLD_LIGHT
        knobStroke.Thickness = 1
        local hubDot = Instance.new("Frame")
        hubDot.AnchorPoint = Vector2.new(0.5, 0.5)
        hubDot.Position = UDim2.new(0.5, 0, 1, -6)
        hubDot.Size = UDim2.new(0, 9, 0, 9)
        hubDot.BackgroundColor3 = GOLD
        hubDot.BorderSizePixel = 0
        hubDot.ZIndex = 7
        hubDot.Parent = plate
        Instance.new("UICorner", hubDot).CornerRadius = UDim.new(1, 0)

        -- steampunk screen
        local bezel = Instance.new("Frame")
        bezel.Position = UDim2.new(0, 37, 0, 0)
        bezel.Size = UDim2.new(1, -37, 1, 0)
        bezel.BackgroundColor3 = BRASS
        bezel.BorderSizePixel = 0
        bezel.ZIndex = 2
        bezel.Parent = btn
        Instance.new("UICorner", bezel).CornerRadius = UDim.new(0, 6)
        local bezelStroke = Instance.new("UIStroke", bezel)
        bezelStroke.Color = GOLD
        bezelStroke.Thickness = 1.5
        local bezelSheen = Instance.new("UIGradient", bezel)
        bezelSheen.Rotation = 90
        bezelSheen.Color = ColorSequence.new(Color3.fromRGB(255, 255, 255), Color3.fromRGB(140, 140, 140))
        rivets(bezel, 4)

        local glass = Instance.new("Frame")
        glass.Position = UDim2.new(0, 8, 0, 3)
        glass.Size = UDim2.new(1, -16, 1, -6)
        glass.BackgroundColor3 = Color3.fromRGB(22, 15, 7)
        glass.BorderSizePixel = 0
        glass.ClipsDescendants = true
        glass.ZIndex = 3
        glass.Parent = bezel
        Instance.new("UICorner", glass).CornerRadius = UDim.new(0, 3)
        local glassStroke = Instance.new("UIStroke", glass)
        glassStroke.Color = Color3.fromRGB(10, 7, 4)
        glassStroke.Thickness = 1.5
        local glassGlow = Instance.new("UIGradient", glass)
        glassGlow.Rotation = 90
        glassGlow.Color = ColorSequence.new({
            ColorSequenceKeypoint.new(0, Color3.fromRGB(180, 180, 180)),
            ColorSequenceKeypoint.new(0.5, Color3.fromRGB(255, 255, 255)),
            ColorSequenceKeypoint.new(1, Color3.fromRGB(160, 160, 160)),
        })

        local twoLines = h >= 30 and w >= 100
        local narrow = w < 150
        local titleL = Instance.new("TextLabel")
        titleL.BackgroundTransparency = 1
        titleL.Position = UDim2.new(0, 5, 0, twoLines and 1 or 0)
        titleL.Size = UDim2.new(1, narrow and -12 or -16, twoLines and 0.55 or 1, 0)
        titleL.Font = Enum.Font.Code
        titleL.TextSize = w >= 180 and 13 or 11
        titleL.TextTruncate = Enum.TextTruncate.AtEnd
        titleL.TextXAlignment = Enum.TextXAlignment.Left
        titleL.TextColor3 = AMBER
        titleL.Text = narrow and (spec.short or spec.title) or spec.title
        titleL.ZIndex = 4
        titleL.Parent = glass
        local statusL = Instance.new("TextLabel")
        statusL.BackgroundTransparency = 1
        statusL.Position = UDim2.new(0, 5, 0.5, 0)
        statusL.Size = UDim2.new(1, narrow and -8 or -16, 0.5, -1)
        statusL.TextTruncate = Enum.TextTruncate.AtEnd
        statusL.Font = Enum.Font.Code
        statusL.TextSize = 9
        statusL.TextXAlignment = Enum.TextXAlignment.Left
        statusL.TextColor3 = AMBER_DIM
        statusL.Visible = twoLines
        statusL.ZIndex = 4
        statusL.Parent = glass
        -- status lamp
        local lamp = Instance.new("Frame")
        lamp.AnchorPoint = narrow and Vector2.new(1, 0) or Vector2.new(1, 0.5)
        lamp.Position = narrow and UDim2.new(1, -4, 0, 4) or UDim2.new(1, -5, 0.5, 0)
        lamp.Size = narrow and UDim2.new(0, 5, 0, 5) or UDim2.new(0, 7, 0, 7)
        lamp.BackgroundColor3 = Color3.fromRGB(60, 40, 20)
        lamp.BorderSizePixel = 0
        lamp.ZIndex = 4
        lamp.Parent = glass
        Instance.new("UICorner", lamp).CornerRadius = UDim.new(1, 0)
        local lampStroke = Instance.new("UIStroke", lamp)
        lampStroke.Color = GOLD
        lampStroke.Thickness = 1
        -- scanline that drifts down the screen
        local scan = Instance.new("Frame")
        scan.Size = UDim2.new(1, 0, 0, 1)
        scan.BackgroundColor3 = AMBER
        scan.BackgroundTransparency = 0.85
        scan.BorderSizePixel = 0
        scan.ZIndex = 5
        scan.Parent = glass

        local lever = {btn = btn, spec = spec, narrow = narrow, pivot = pivot, knob = knob, titleL = titleL, statusL = statusL,
                       lamp = lamp, scan = scan, glass = glass, on = nil}
        AIOHUB.on(btn.MouseButton1Down, function()
            -- little jolt on the handle + a flash on the screen
            tween(knob, 0.08, {Size = UDim2.new(0, 13, 0, 13)})
            AIOHUB.delay(0.08, function() tween(knob, 0.15, {Size = UDim2.new(0, 11, 0, 11)}) end)
            glass.BackgroundColor3 = Color3.fromRGB(70, 48, 18)
            tween(glass, 0.35, {BackgroundColor3 = Color3.fromRGB(22, 15, 7)})
        end)
        table.insert(levers, lever)
    end

    local function setLever(lv, on, instant)
        lv.on = on
        local angle = on and 32 or -32
        if instant then lv.pivot.Rotation = angle else tween(lv.pivot, 0.4, {Rotation = angle}, Enum.EasingStyle.Back) end
        tween(lv.knob, 0.25, {BackgroundColor3 = on and Color3.fromRGB(230, 90, 50) or Color3.fromRGB(120, 40, 30)})
        tween(lv.lamp, 0.25, {BackgroundColor3 = on and Color3.fromRGB(255, 200, 90) or Color3.fromRGB(60, 40, 20)})
        lv.titleL.TextColor3 = on and Color3.fromRGB(255, 214, 130) or AMBER
        if lv.narrow then
            lv.statusL.Text = on and ("> " .. (lv.spec.shortOn or lv.spec.on)) or ("IDLE " .. lv.spec.key)
        else
            lv.statusL.Text = on and ("> " .. lv.spec.on .. " _") or ("IDLE  ·  " .. lv.spec.key)
        end
        lv.statusL.TextColor3 = on and AMBER or AMBER_DIM
    end

    for _, d in ipairs(mainFrame:GetDescendants()) do
        if d:IsA("TextButton") and d:GetAttribute("Lever") then buildLever(d) end
    end
    for _, lv in ipairs(levers) do
        setLever(lv, lv.spec.state() and true or false, true)
    end

    local leverConn = AIOHUB.on(RunService.Heartbeat, function()
        if not mainFrame.Visible then return end
        local t = os.clock()
        for _, lv in ipairs(levers) do
            if lv.btn.Visible then
                local on = lv.spec.state() and true or false
                if on ~= lv.on then setLever(lv, on, false) end
                -- scanline + a faint flicker
                lv.scan.Position = UDim2.new(0, 0, (t * 0.6) % 1, 0)
                lv.titleL.TextTransparency = (math.random() < 0.02) and 0.35 or 0
                if on then
                    lv.lamp.BackgroundTransparency = 0.25 - 0.25 * math.sin(t * 6)
                end
            end
        end
    end)
    AIOHUB.on(screenGui.Destroying, function() leverConn:Disconnect() end)
    end -- levers

    -- Pulsing gold edge with a shine that travels around it
    local frameStroke = Instance.new("UIStroke", mainFrame)
    frameStroke.Color = Color3.fromRGB(255, 255, 255)
    frameStroke.Thickness = 2
    frameStroke.Transparency = 0.1
    local edgeShine = Instance.new("UIGradient", frameStroke)
    edgeShine.Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0, Color3.fromRGB(150, 110, 52)),
        ColorSequenceKeypoint.new(0.42, GOLD),
        ColorSequenceKeypoint.new(0.5, Color3.fromRGB(255, 240, 200)),
        ColorSequenceKeypoint.new(0.58, GOLD),
        ColorSequenceKeypoint.new(1, Color3.fromRGB(150, 110, 52)),
    })

    -- Second, thinner border inside the first (double-line frame)
    local innerBorder = Instance.new("Frame")
    innerBorder.Position = UDim2.new(0, 5, 0, 5)
    innerBorder.Size = UDim2.new(1, -10, 1, -10)
    innerBorder.BackgroundTransparency = 1
    innerBorder.Parent = mainFrame
    Instance.new("UICorner", innerBorder).CornerRadius = UDim.new(0, 7)
    local innerStroke = Instance.new("UIStroke", innerBorder)
    innerStroke.Color = GOLD
    innerStroke.Thickness = 1
    innerStroke.Transparency = 0.65

    -- Corner ornaments
    local ornaments = {}
    for _, c in ipairs({{0, 0}, {1, 0}, {0, 1}, {1, 1}}) do
        local d = Instance.new("Frame")
        d.AnchorPoint = Vector2.new(0.5, 0.5)
        d.Position = UDim2.new(c[1], c[1] == 0 and 5 or -5, c[2], c[2] == 0 and 5 or -5)
        d.Size = UDim2.new(0, 9, 0, 9)
        d.Rotation = 45
        d.BackgroundColor3 = GOLD
        d.BorderSizePixel = 0
        d.ZIndex = 5
        d.Parent = mainFrame
        local dot = Instance.new("Frame")
        dot.AnchorPoint = Vector2.new(0.5, 0.5)
        dot.Position = UDim2.new(0.5, 0, 0.5, 0)
        dot.Size = UDim2.new(0, 3, 0, 3)
        dot.BackgroundColor3 = Color3.fromRGB(17, 14, 11)
        dot.BorderSizePixel = 0
        dot.ZIndex = 6
        dot.Parent = d
        table.insert(ornaments, d)
    end

    -- Flourish under the title: fading gold line with a diamond in the middle
    local rule = Instance.new("Frame")
    rule.AnchorPoint = Vector2.new(0.5, 0.5)
    rule.Position = UDim2.new(0.5, 0, 0, 38)
    rule.Size = UDim2.new(1, -40, 0, 1)
    rule.BackgroundColor3 = GOLD
    rule.BorderSizePixel = 0
    rule.Parent = mainFrame
    local ruleFade = Instance.new("UIGradient", rule)
    ruleFade.Transparency = NumberSequence.new({
        NumberSequenceKeypoint.new(0, 1),
        NumberSequenceKeypoint.new(0.5, 0),
        NumberSequenceKeypoint.new(1, 1),
    })
    local ruleGem = Instance.new("Frame")
    ruleGem.AnchorPoint = Vector2.new(0.5, 0.5)
    ruleGem.Position = UDim2.new(0.5, 0, 0, 38)
    ruleGem.Size = UDim2.new(0, 7, 0, 7)
    ruleGem.Rotation = 45
    ruleGem.BackgroundColor3 = GOLD_LIGHT
    ruleGem.BorderSizePixel = 0
    ruleGem.Parent = mainFrame

    local edgeConn = AIOHUB.on(RunService.Heartbeat, function()
        if not mainFrame.Visible then return end
        local t = os.clock()
        local pulse = 0.5 + 0.5 * math.sin(t * 2.4)
        frameStroke.Thickness = 1.6 + pulse * 1.2
        frameStroke.Transparency = 0.35 - pulse * 0.3
        edgeShine.Rotation = (t * 45) % 360
        innerStroke.Transparency = 0.8 - pulse * 0.3
        for _, d in ipairs(ornaments) do
            d.BackgroundColor3 = GOLD:Lerp(GOLD_LIGHT, pulse)
        end
        ruleGem.BackgroundColor3 = GOLD:Lerp(Color3.fromRGB(255, 240, 200), pulse)
    end)
    AIOHUB.on(screenGui.Destroying, function() edgeConn:Disconnect() end)

    -- No tab bar: sections are picked from the clock wheel (Left Ctrl)
    tabContainer.Visible = false

    -- Serif tab names
    for _, pair in pairs(tabs) do
        pair[1].Font = SERIF
        pair[1].TextSize = 15
    end

    -- Brass underline that glides to the open tab
    local tabBar = Instance.new("Frame")
    tabBar.Size = UDim2.new(0.2, -9, 0, 2)
    tabBar.AnchorPoint = Vector2.new(0, 1)
    tabBar.BackgroundColor3 = GOLD_LIGHT
    tabBar.BorderSizePixel = 0
    tabBar.ZIndex = 5
    tabBar.Parent = tabContainer
    local function moveBar(instant)
        for _, pair in pairs(tabs) do
            if pair[2].Visible then
                local target = UDim2.new(pair[1].Position.X.Scale, pair[1].Position.X.Offset + 3, 1, 0)
                if instant then tabBar.Position = target else tween(tabBar, 0.25, {Position = target}) end
            end
        end
    end
    for _, pair in pairs(tabs) do
        AIOHUB.on(pair[2]:GetPropertyChangedSignal("Visible"), function()
            if pair[2].Visible then
                moveBar(false)
                -- the page drifts up into place
                local y = 40
                pair[2].Position = UDim2.new(0, 0, 0, y + 10)
                tween(pair[2], 0.22, {Position = UDim2.new(0, 0, 0, y)})
            end
        end)
    end
    moveBar(true)

    -- Little ticking clock in the title bar
    local miniClock = Instance.new("Frame")
    miniClock.Size = UDim2.new(0, 22, 0, 22)
    miniClock.Position = UDim2.new(0, 10, 0, 9)
    miniClock.BackgroundColor3 = FACE
    miniClock.Parent = mainFrame
    Instance.new("UICorner", miniClock).CornerRadius = UDim.new(1, 0)
    local miniStroke = Instance.new("UIStroke", miniClock)
    miniStroke.Color = GOLD
    miniStroke.Thickness = 1.5

    -- A clock hand: a square holder spun around its middle, with the bar pointing up
    local function makeHand(parent, length, width, color, tail, z)
        local holder = Instance.new("Frame")
        holder.AnchorPoint = Vector2.new(0.5, 0.5)
        holder.Position = UDim2.new(0.5, 0, 0.5, 0)
        holder.Size = UDim2.new(0, length * 2, 0, length * 2)
        holder.BackgroundTransparency = 1
        holder.ZIndex = z or 1
        holder.Parent = parent
        local bar = Instance.new("Frame")
        bar.AnchorPoint = Vector2.new(0.5, 1)
        bar.Position = UDim2.new(0.5, 0, 0.5, tail or 0)
        bar.Size = UDim2.new(0, width, 0, length + (tail or 0))
        bar.BackgroundColor3 = color
        bar.BorderSizePixel = 0
        bar.ZIndex = z or 1
        bar.Parent = holder
        Instance.new("UICorner", bar).CornerRadius = UDim.new(1, 0)
        return holder, bar
    end
    local miniMinute = makeHand(miniClock, 7, 2, GOLD)
    local miniSecond = makeHand(miniClock, 9, 1, Color3.fromRGB(210, 80, 60))

    ------------------------------------------------------------------
    -- 2) Show / hide the hub with a little brass "swing"
    ------------------------------------------------------------------
    local hubScale = Instance.new("UIScale", mainFrame)
    local hubToken = 0
    local lastTab = "Farm"

    local function showHub(tabName)
        if tabName then
            lastTab = tabName
            switchTab(tabName)
        end
        hubToken = hubToken + 1
        if not mainFrame.Visible then
            mainFrame.Visible = true
            hubScale.Scale = 0.88
        end
        tween(hubScale, 0.32, {Scale = 1}, Enum.EasingStyle.Back)
    end

    local function hideHub()
        if not mainFrame.Visible then return end
        hubToken = hubToken + 1
        local my = hubToken
        tween(hubScale, 0.14, {Scale = 0.9}, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
        AIOHUB.delay(0.14, function()
            if my == hubToken then mainFrame.Visible = false end
        end)
    end

    for name, pair in pairs(tabs) do
        AIOHUB.on(pair[1].MouseButton1Click, function() lastTab = name end)
    end

    ------------------------------------------------------------------
    -- 3) The clock wheel
    ------------------------------------------------------------------
    local SECTIONS = {
        {name = "Keys", numeral = "I", desc = "Auto key presser"},
        {name = "Zone", numeral = "II", desc = "Zone Hunter"},
        {name = "Clicker", numeral = "III", desc = "Multi-point clicker"},
        {name = "Macro", numeral = "IV", desc = "Record and replay"},
        {name = "Farm", numeral = "V", desc = "Garden auto-farm"},
        {name = "Move", numeral = "VI", desc = "TP walk speed"},
        {name = "Hunt", numeral = "VII", desc = "Lock onto targets, any game"},
        {name = "Vision", numeral = "VIII", desc = "See every player"},
        {name = "Presets", numeral = "IX", desc = "Presets + auto rejoin"},
        {name = "NPC", numeral = "X", desc = "Quests, fishing, cooking"},
    }
    local COUNT = #SECTIONS
    local STEP = 360 / COUNT
    local OUTER, INNER = 190, 70
    local SIZE = OUTER * 2 + 60
    local PLAQUE = 70

    local function sectionStatus(name)
        if name == "Keys" and keysRunning then return "RUNNING", true end
        if name == "Zone" and isWalking then return "HUNTING", true end
        if name == "Clicker" and isClicking then return "CLICKING", true end
        if name == "Macro" then
            if isRecording then return "RECORDING", true end
            if isPlaying then return "PLAYING", true end
        end
        if name == "Farm" and farming then return "FARMING", true end
        if name == "Move" and tpWalking then return "TP WALK", true end
        if name == "Hunt" and huntRunning then return "HUNTING", true end
        if name == "Vision" and visionOn then return "WATCHING", true end
        if name == "Presets" and rejoinOn then return "REJOIN ON", true end
        if name == "NPC" and farmExtras.FC then
            if farmExtras.FC.fishing then return "FISHING", true end
            if farmExtras.FC.cooking then return "COOKING", true end
            if farmExtras.FC.Q and farmExtras.FC.Q.on then return "QUESTING", true end
        end
        return "idle", false
    end

    local function circle(parent, size, color, transparency, z)
        local f = Instance.new("Frame")
        f.AnchorPoint = Vector2.new(0.5, 0.5)
        f.Position = UDim2.new(0.5, 0, 0.5, 0)
        f.Size = UDim2.new(0, size, 0, size)
        f.BackgroundColor3 = color
        f.BackgroundTransparency = transparency or 0
        f.BorderSizePixel = 0
        f.ZIndex = z or 1
        f.Parent = parent
        Instance.new("UICorner", f).CornerRadius = UDim.new(1, 0)
        return f
    end
    local function stroke(o, color, thick, transp)
        local st = Instance.new("UIStroke", o)
        st.Color = color
        st.Thickness = thick
        st.Transparency = transp or 0
        return st
    end
    local function polar(angleDeg, radius)
        -- 0 degrees = 12 o'clock, clockwise
        local a = math.rad(angleDeg - 90)
        return UDim2.new(0.5, math.cos(a) * radius, 0.5, math.sin(a) * radius)
    end

    -- The whole wheel lives in a CanvasGroup so it can fade as one piece
    local group = Instance.new("CanvasGroup")
    group.Name = "ChronosWheel"
    group.AnchorPoint = Vector2.new(0.5, 0)
    group.Position = UDim2.new(0.5, 0, 0.5, -SIZE / 2)
    group.Size = UDim2.new(0, SIZE, 0, SIZE + PLAQUE)
    group.BackgroundTransparency = 1
    group.GroupTransparency = 1
    group.Visible = false
    group.ZIndex = 50
    group.Parent = screenGui
    local groupScale = Instance.new("UIScale", group)

    local function modalButton(parent)
        local m = Instance.new("TextButton")
        m.Size = UDim2.new(0, 0, 0, 0)
        m.BackgroundTransparency = 1
        m.Text = ""
        m.Modal = true
        m.Parent = parent
        return m
    end
    modalButton(group)
    modalButton(mainFrame)

    local dial = Instance.new("Frame")
    dial.Size = UDim2.new(0, SIZE, 0, SIZE)
    dial.BackgroundTransparency = 1
    dial.Parent = group

    -- Outer gear: brass teeth that turn slowly behind the bezel
    local gear = Instance.new("Frame")
    gear.AnchorPoint = Vector2.new(0.5, 0.5)
    gear.Position = UDim2.new(0.5, 0, 0.5, 0)
    gear.Size = UDim2.new(0, SIZE, 0, SIZE)
    gear.BackgroundTransparency = 1
    gear.Parent = dial
    circle(gear, OUTER * 2 + 12, BRONZE_DIM, 0)
    for i = 0, 39 do
        local a = i * 9
        local tooth = Instance.new("Frame")
        tooth.AnchorPoint = Vector2.new(0.5, 0.5)
        tooth.Size = UDim2.new(0, 11, 0, 16)
        tooth.Position = polar(a, OUTER + 8)
        tooth.Rotation = a
        tooth.BackgroundColor3 = BRONZE
        tooth.BorderSizePixel = 0
        tooth.Parent = gear
        Instance.new("UICorner", tooth).CornerRadius = UDim.new(0, 2)
    end

    -- Bezel and clock face
    local bezel = circle(dial, OUTER * 2, Color3.fromRGB(46, 34, 20), 0, 2)
    stroke(bezel, GOLD, 3)
    local face = circle(dial, OUTER * 2 - 22, FACE, 0.04, 3)
    stroke(face, GOLD, 1, 0.45)
    local hubRing = circle(dial, INNER * 2, FACE, 1, 4)
    stroke(hubRing, GOLD, 1, 0.55)

    -- Inner chapter ring that turns the other way
    local chapter = Instance.new("Frame")
    chapter.AnchorPoint = Vector2.new(0.5, 0.5)
    chapter.Position = UDim2.new(0.5, 0, 0.5, 0)
    chapter.Size = UDim2.new(0, INNER * 2, 0, INNER * 2)
    chapter.BackgroundTransparency = 1
    chapter.ZIndex = 4
    chapter.Parent = dial
    for i = 0, 11 do
        local mark = Instance.new("Frame")
        mark.AnchorPoint = Vector2.new(0.5, 0.5)
        mark.Size = UDim2.new(0, 2, 0, 6)
        mark.Position = polar(i * 30, INNER - 8)
        mark.Rotation = i * 30
        mark.BackgroundColor3 = GOLD
        mark.BackgroundTransparency = 0.4
        mark.BorderSizePixel = 0
        mark.ZIndex = 4
        mark.Parent = chapter
    end

    -- 60 minute ticks; the selected section's ticks light up
    local ticks = {}
    for i = 0, 59 do
        local a = i * 6
        local major = (i % 5 == 0)
        local t = Instance.new("Frame")
        t.AnchorPoint = Vector2.new(0.5, 0.5)
        t.Size = major and UDim2.new(0, 3, 0, 14) or UDim2.new(0, 2, 0, 7)
        t.Position = polar(a, OUTER - (major and 22 or 19))
        t.Rotation = a
        t.BackgroundColor3 = major and GOLD or BRONZE
        t.BorderSizePixel = 0
        t.ZIndex = 5
        t.Parent = dial
        local section = math.floor(((a + STEP / 2) % 360) / STEP) + 1
        ticks[i + 1] = {frame = t, section = section, major = major}
    end

    -- Dividers between sections
    for i = 0, COUNT - 1 do
        local a = i * STEP + STEP / 2
        local len = OUTER - INNER - 40
        local d = Instance.new("Frame")
        d.AnchorPoint = Vector2.new(0.5, 0.5)
        d.Size = UDim2.new(0, 1, 0, len)
        d.Position = polar(a, INNER + 4 + len / 2)
        d.Rotation = a
        d.BackgroundColor3 = GOLD
        d.BackgroundTransparency = 0.6
        d.BorderSizePixel = 0
        d.ZIndex = 5
        d.Parent = dial
    end

    -- Sections
    local slots = {}
    for i, sec in ipairs(SECTIONS) do
        local a = (i - 1) * STEP
        local pos = polar(a, (OUTER + INNER) / 2 - 6)
        local glow = circle(dial, COUNT >= 8 and 78 or 96, GOLD, 1, 6)
        glow.Position = pos
        local glowStroke = stroke(glow, GOLD_LIGHT, 2, 1)
        local glowScale = Instance.new("UIScale", glow)

        local numeral = Instance.new("TextLabel")
        numeral.AnchorPoint = Vector2.new(0.5, 0.5)
        numeral.Position = pos + UDim2.new(0, 0, 0, -22)
        numeral.Size = UDim2.new(0, 60, 0, 18)
        numeral.BackgroundTransparency = 1
        numeral.Text = sec.numeral
        numeral.TextColor3 = GOLD
        numeral.Font = NUMERAL_FONT
        numeral.TextSize = 13
        numeral.ZIndex = 7
        numeral.Parent = dial

        local label = Instance.new("TextLabel")
        label.AnchorPoint = Vector2.new(0.5, 0.5)
        label.Position = pos
        label.Size = UDim2.new(0, 90, 0, 24)
        label.BackgroundTransparency = 1
        label.Text = sec.name
        label.TextColor3 = Color3.fromRGB(222, 204, 168)
        label.Font = SERIF
        label.TextSize = 18
        label.ZIndex = 7
        label.Parent = dial

        local status = Instance.new("TextLabel")
        status.AnchorPoint = Vector2.new(0.5, 0.5)
        status.Position = pos + UDim2.new(0, 0, 0, 19)
        status.Size = UDim2.new(0, 110, 0, 12)
        status.BackgroundTransparency = 1
        status.Font = Enum.Font.GothamSemibold
        status.TextSize = 9
        status.ZIndex = 7
        status.Parent = dial

        slots[i] = {glow = glow, glowStroke = glowStroke, glowScale = glowScale, label = label, numeral = numeral, status = status}
    end

    -- Hands: the hour hand points at your pick; minute + second hands keep real time
    local minuteHand = makeHand(dial, OUTER - 52, 3, Color3.fromRGB(150, 116, 64), 10, 8)
    local pointer, pointerBar = makeHand(dial, OUTER - 82, 6, GOLD, 14, 9)
    local tip = Instance.new("Frame")
    tip.AnchorPoint = Vector2.new(0.5, 0.5)
    tip.Size = UDim2.new(0, 14, 0, 14)
    tip.Position = UDim2.new(0.5, 0, 0, 2)
    tip.Rotation = 45
    tip.BackgroundColor3 = GOLD
    tip.BorderSizePixel = 0
    tip.ZIndex = 9
    tip.Parent = pointerBar
    local secondHand = makeHand(dial, OUTER - 34, 2, Color3.fromRGB(205, 78, 58), 24, 10)
    local cap = circle(dial, 20, GOLD, 0, 11)
    circle(cap, 8, FACE, 0, 12)

    -- Plaque under the clock
    local plaque = Instance.new("Frame")
    plaque.AnchorPoint = Vector2.new(0.5, 0)
    plaque.Position = UDim2.new(0.5, 0, 0, SIZE + 4)
    plaque.Size = UDim2.new(0, 250, 0, 56)
    plaque.BackgroundColor3 = Color3.fromRGB(34, 26, 16)
    plaque.Parent = group
    Instance.new("UICorner", plaque).CornerRadius = UDim.new(0, 8)
    stroke(plaque, GOLD, 1.5, 0.2)
    local plaqueTitle = Instance.new("TextLabel")
    plaqueTitle.Size = UDim2.new(1, 0, 0, 28)
    plaqueTitle.Position = UDim2.new(0, 0, 0, 4)
    plaqueTitle.BackgroundTransparency = 1
    plaqueTitle.Font = NUMERAL_FONT
    plaqueTitle.TextSize = 19
    plaqueTitle.TextColor3 = GOLD_LIGHT
    plaqueTitle.Parent = plaque
    local plaqueSub = Instance.new("TextLabel")
    plaqueSub.Size = UDim2.new(1, -10, 0, 18)
    plaqueSub.Position = UDim2.new(0, 5, 0, 32)
    plaqueSub.BackgroundTransparency = 1
    plaqueSub.Font = Enum.Font.Gotham
    plaqueSub.TextSize = 11
    plaqueSub.TextColor3 = Color3.fromRGB(180, 160, 124)
    plaqueSub.Parent = plaque

    ------------------------------------------------------------------
    -- Wheel logic
    ------------------------------------------------------------------
    local wheelOpen, openedAt, selected, shownSelected = false, 0, nil, -1
    local renderConn, wheelToken = nil, 0
    local lastSecond, statusTime = -1, 0

    local function pickFromMouse()
        local cam = workspace.CurrentCamera
        if not cam then return nil end
        local delta = UserInputService:GetMouseLocation() - cam.ViewportSize / 2
        if delta.Magnitude < INNER * groupScale.Scale then return nil end
        local angle = math.deg(math.atan2(delta.Y, delta.X)) + 90 + STEP / 2
        return math.floor((angle % 360) / STEP) % COUNT + 1
    end

    local function spinTo(holder, angle, t, style)
        local cur = holder.Rotation
        local target = cur + ((angle - cur + 180) % 360 - 180)
        tween(holder, t, {Rotation = target}, style)
    end

    local function refreshStatus()
        for i, slot in ipairs(slots) do
            local text, running = sectionStatus(SECTIONS[i].name)
            slot.status.Text = running and ("● " .. text) or text
            slot.status.TextColor3 = running and Color3.fromRGB(120, 220, 130) or Color3.fromRGB(120, 104, 80)
        end
        if selected then
            local text, running = sectionStatus(SECTIONS[selected].name)
            plaqueSub.Text = SECTIONS[selected].desc .. (running and ("  ·  " .. text) or "")
        end
    end

    local function applySelection()
        if selected == shownSelected then return end
        shownSelected = selected
        for i, slot in ipairs(slots) do
            local on = (i == selected)
            tween(slot.glow, 0.18, {BackgroundTransparency = on and 0.86 or 1})
            tween(slot.glowStroke, 0.18, {Transparency = on and 0.15 or 1})
            slot.glowScale.Scale = on and 0.8 or slot.glowScale.Scale
            tween(slot.glowScale, 0.3, {Scale = 1}, Enum.EasingStyle.Back)
            tween(slot.label, 0.18, {TextSize = on and 22 or 18, TextColor3 = on and GOLD_LIGHT or Color3.fromRGB(222, 204, 168)})
            tween(slot.numeral, 0.18, {TextColor3 = on and GOLD_LIGHT or GOLD})
        end
        for _, tk in ipairs(ticks) do
            local on = tk.section == selected
            tween(tk.frame, 0.15, {BackgroundColor3 = on and GOLD_LIGHT or (tk.major and GOLD or BRONZE)})
        end
        if selected then
            spinTo(pointer, (selected - 1) * STEP, 0.35, Enum.EasingStyle.Back)
            tween(pointerBar, 0.15, {BackgroundTransparency = 0})
            plaqueTitle.Text = SECTIONS[selected].numeral .. "  ·  " .. SECTIONS[selected].name
        else
            tween(pointerBar, 0.15, {BackgroundTransparency = 0.6})
            plaqueTitle.Text = mainFrame.Visible and "Hide" or "Cancel"
            plaqueSub.Text = mainFrame.Visible and "Let go in the middle to hide the hub" or "Point at a section"
        end
        refreshStatus()
    end

    local function tickHands(dt, animate)
        local t = os.date("*t")
        minuteHand.Rotation = t.min * 6 + t.sec * 0.1
        miniMinute.Rotation = minuteHand.Rotation
        if t.sec ~= lastSecond then
            lastSecond = t.sec
            local a = t.sec * 6
            if animate then
                -- tick! (with a tiny overshoot like a real second hand)
                spinTo(secondHand, a, 0.22, Enum.EasingStyle.Back)
                spinTo(miniSecond, a, 0.22, Enum.EasingStyle.Back)
            else
                secondHand.Rotation, miniSecond.Rotation = a, a
            end
        end
    end

    local function onRender(dt)
        selected = pickFromMouse()
        applySelection()
        gear.Rotation = (gear.Rotation + dt * 8) % 360
        chapter.Rotation = (chapter.Rotation - dt * 14) % 360
        tickHands(dt, true)
        if os.clock() - statusTime > 0.25 then
            statusTime = os.clock()
            refreshStatus()
        end
    end

    local function openWheel()
        if wheelOpen then return end
        wheelOpen, openedAt = true, os.clock()
        wheelToken = wheelToken + 1
        shownSelected = -1
        group.Visible = true
        -- unwind in: the dial spins up into place while it fades in
        groupScale.Scale = 0.72
        dial.Rotation = -40
        gear.Rotation = gear.Rotation - 90
        tween(group, 0.18, {GroupTransparency = 0}, Enum.EasingStyle.Quad)
        tween(groupScale, 0.38, {Scale = 1}, Enum.EasingStyle.Back)
        tween(dial, 0.45, {Rotation = 0}, Enum.EasingStyle.Quint)
        -- hands sweep from 12 to the real time
        secondHand.Rotation, minuteHand.Rotation = 0, 0
        local t = os.date("*t")
        lastSecond = t.sec
        tween(secondHand, 0.5, {Rotation = t.sec * 6}, Enum.EasingStyle.Quint)
        onRender(0)
        renderConn = AIOHUB.on(RunService.RenderStepped, onRender)
    end

    local function closeWheel(apply)
        if not wheelOpen then return end
        wheelOpen = false
        wheelToken = wheelToken + 1
        local my = wheelToken
        if renderConn then renderConn:Disconnect() renderConn = nil end
        tween(group, 0.14, {GroupTransparency = 1}, Enum.EasingStyle.Quad)
        tween(groupScale, 0.14, {Scale = 0.86}, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
        tween(dial, 0.14, {Rotation = 20}, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
        AIOHUB.delay(0.15, function()
            if my == wheelToken then group.Visible = false end
        end)
        if not apply then return end
        if os.clock() - openedAt < 0.2 then
            -- quick tap: show / hide the hub on the last section
            if mainFrame.Visible then hideHub() else showHub(lastTab) end
            return
        end
        local pick = pickFromMouse()
        if pick then showHub(SECTIONS[pick].name) else hideHub() end
    end

    -- Title-bar clock ticks while the hub is open
    local miniConn = AIOHUB.on(RunService.Heartbeat, function(dt)
        if mainFrame.Visible and not wheelOpen then tickHands(dt, true) end
    end)

    local wheelConns = {miniConn}
    table.insert(wheelConns, AIOHUB.on(UserInputService.InputBegan, function(input)
        if input.KeyCode == Enum.KeyCode.LeftControl then
            if UserInputService:GetFocusedTextBox() then return end
            openWheel()
        elseif wheelOpen and input.UserInputType == Enum.UserInputType.MouseButton1 then
            closeWheel(true)
        elseif wheelOpen and input.KeyCode == Enum.KeyCode.Escape then
            closeWheel(false)
        end
    end))
    table.insert(wheelConns, AIOHUB.on(UserInputService.InputEnded, function(input)
        if input.KeyCode == Enum.KeyCode.LeftControl then closeWheel(true) end
    end))
    AIOHUB.on(screenGui.Destroying, function()
        for _, c in ipairs(wheelConns) do c:Disconnect() end
        if renderConn then renderConn:Disconnect() end
    end)

    -- "Loaded" hint, since the hub starts hidden
    local hint = Instance.new("TextLabel")
    hint.AnchorPoint = Vector2.new(0.5, 1)
    hint.Position = UDim2.new(0.5, 0, 1, -70)
    hint.Size = UDim2.new(0, 320, 0, 34)
    hint.BackgroundColor3 = Color3.fromRGB(30, 23, 15)
    hint.BackgroundTransparency = 1
    hint.TextTransparency = 1
    hint.Text = "Tempus Aeternum  ·  hold Left Ctrl"
    hint.TextColor3 = GOLD_LIGHT
    hint.Font = SERIF
    hint.TextSize = 20
    hint.Parent = screenGui
    Instance.new("UICorner", hint).CornerRadius = UDim.new(0, 8)
    local hintStroke = stroke(hint, GOLD, 1.5, 1)
    tween(hint, 0.5, {BackgroundTransparency = 0.1, TextTransparency = 0, Position = UDim2.new(0.5, 0, 1, -90)})
    tween(hintStroke, 0.5, {Transparency = 0.2})
    AIOHUB.delay(4, function()
        if hint.Parent then
            tween(hintStroke, 0.6, {Transparency = 1})
            tween(hint, 0.6, {BackgroundTransparency = 1, TextTransparency = 1}).Completed:Wait()
            hint:Destroy()
        end
    end)
end -- chronos wheel