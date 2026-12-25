-- WSCutsceneSkip v1.2: press C while the "hold to skip" prompt is on screen to skip at once.
-- Log: cutscene_log.txt. F8 turns the mod on/off.
local MOD = "[WSCutsceneSkip] "
local SKIP_KEY = Key.C

local function find_mod_dir()
    local ok, info = pcall(function() return debug.getinfo(1, "S") end)
    local src = (ok and info and info.source) or ""
    src = tostring(src):gsub("^@", "")
    local dir = src:match("^(.*)[/\\]Scripts[/\\][^/\\]*$")
    if dir then return dir .. "/" end
    return ""
end
local DIR = find_mod_dir()
local function log(line)
    local f = io.open(DIR .. "cutscene_log.txt", "a")
    if f then f:write(os.time(), "\t", line, "\n") f:close() end
end

local WIDGET_CLASS = "/Game/JH/UI/Common/UWBP_SkipCG.UWBP_SkipCG_C"
local END_FN = WIDGET_CLASS .. ":OnProgressEnd_Event_0"

local enabled = true
local last_skip = 0

-- Run on the game thread (running Lua on UE4SS's async thread can crash the game at random).
local function loop_gt(ms, fn)
    if LoopInGameThreadWithDelay then
        LoopInGameThreadWithDelay(ms, fn)
    else
        LoopAsync(ms, function() ExecuteInGameThread(function() fn() end) return false end)
    end
end

local function skip_widget()
    local w = FindFirstOf("UWBP_SkipCG_C")
    if w == nil then return nil end
    local ok, valid = pcall(function() return w:IsValid() end)
    if not ok or not valid then return nil end
    local okv, vis = pcall(function() return w:IsVisible() end)
    if okv and vis then return w end
    return nil
end

local function do_skip()
    if not enabled then return end
    local w = skip_widget()
    if not w then return end           -- no skip prompt on screen: do nothing at all
    local now = os.clock()
    if now - last_skip < 1.0 then return end   -- one press = one skip (the fade lasts about a second)
    last_skip = now
    local ok1, e1 = pcall(function() w:OnProgressEnd_Event_0(0) end)
    if not ok1 then ok1, e1 = pcall(function() w:OnProgressEnd_Event_0() end) end
    log("SKIP\t" .. (ok1 and "called" or ("failed: " .. tostring(e1))))
end

pcall(function()
    RegisterKeyBind(SKIP_KEY, function() ExecuteInGameThread(do_skip) end)
end)
pcall(function()
    RegisterKeyBind(Key.F8, function()
        enabled = not enabled
        print(MOD .. "skip " .. (enabled and "ON" or "OFF") .. "\n")
        log("TOGGLE\t" .. (enabled and "ON" or "OFF"))
    end)
end)

-- Log what the game itself does, so a failed attempt is easy to diagnose (retries until the class exists).
local hooked = false
local function try_hook()
    local cls = StaticFindObject(WIDGET_CLASS)
    if cls and cls:IsValid() then
        local ok = pcall(function() RegisterHook(END_FN, function() log("GAME\tOnProgressEnd fired") end) end)
        hooked = ok
    end
    return hooked
end
log("LOADED\tpress C on a skippable cutscene")
if not try_hook() then
    local stopped = false
    loop_gt(2000, function()
        if stopped then return true end
        local ok, d = pcall(try_hook)
        if ok and d then stopped = true end
        return stopped
    end)
end
print(MOD .. "v1.2 loaded. Press C on a skippable cutscene. F8 toggles.\n")
