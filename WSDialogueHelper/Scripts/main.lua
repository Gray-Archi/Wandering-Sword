-- WSDialogueHelper v1.2: logs every dialogue choice menu and can auto-pick options by rule.
-- F9 turns auto-pick on/off (default ON). Rules live in choices.txt next to this mod's Scripts folder.
-- Log: dialogue_log.txt (menu texts + which option was clicked).

local MOD = "[WSDialogueHelper] "
local function find_mod_dir()
    local ok, info = pcall(function() return debug.getinfo(1, "S") end)
    local src = (ok and info and info.source) or ""
    src = tostring(src):gsub("^@", "")
    local dir = src:match("^(.*)[/\\]Scripts[/\\][^/\\]*$")
    if dir then return dir .. "/" end
    return ""
end
local DIR = find_mod_dir()

local OPTION_CLASS = "/Game/JH/JHNeoUI/Modules/Dialog/BPVE_DialogModuleOption.BPVE_DialogModuleOption_C"
local ELEMENT_CLASS = "/Game/JH/JHNeoUI/Modules/Dialog/BPVE_DialogModuleOptionElement.BPVE_DialogModuleOptionElement_C"
local SHOW_FN = OPTION_CLASS .. ":EVT_ShowOption"
local CLICK_NAME = "BndEvt__BPVE_DialogModuleOptionElement_BTN_Option_K2Node_ComponentBoundEvent_0_OnButtonClickedEvent__DelegateSignature"
local CLICK_FN = ELEMENT_CLASS .. ":" .. CLICK_NAME

local enabled = true
local menu_token = 0

-- Run on the game thread (running Lua on UE4SS's async thread can crash the game at random).
local function loop_gt(ms, fn)
    if LoopInGameThreadWithDelay then
        LoopInGameThreadWithDelay(ms, fn)
    else
        LoopAsync(ms, function() ExecuteInGameThread(function() fn() end) return false end)
    end
end
local function later_gt(ms, fn)
    if ExecuteInGameThreadWithDelay then
        ExecuteInGameThreadWithDelay(ms, fn)
    else
        ExecuteWithDelay(ms, function() ExecuteInGameThread(fn) end)
    end
end


local function log(line)
    local f = io.open(DIR .. "dialogue_log.txt", "a")
    if f then f:write(os.time(), "\t", line, "\n") f:close() end
end
local function unwrap(v)
    if type(v) == "userdata" then
        local ok, inner = pcall(function() return v:get() end)
        if ok and inner ~= nil then return inner end
    end
    return v
end
local function text_of(widget)
    if not widget then return "" end
    local ok, s = pcall(function() return widget:GetText():ToString() end)
    if not ok or not s then return "" end
    s = tostring(s):gsub("<[^>]*>", ""):gsub("[\r\n\t]+", " ")
    return s
end
local function valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v
end

-- rules ---------------------------------------------------------------------------------------
local function load_rules()
    local rules = {}
    local f = io.open(DIR .. "choices.txt", "r")
    if not f then return rules end
    for raw in f:lines() do
        local row = raw:gsub("\r", "")
        if row:sub(1, 1) ~= "#" and row:find("|", 1, true) then
            local l, r = row:match("^(.-)|(.*)$")
            l = l and l:match("^%s*(.-)%s*$") or ""
            r = r and r:match("^%s*(.-)%s*$") or ""
            if l ~= "" and r ~= "" then rules[#rules + 1] = { when = l:lower(), pick = r } end
        end
    end
    f:close()
    return rules
end

local function choose(rules, options)
    for _, rule in ipairs(rules) do
        local hit = false
        for _, o in ipairs(options) do
            if o.text:lower():find(rule.when, 1, true) then hit = true break end
        end
        if hit then
            local n = rule.pick:match("^#(%d+)$")
            if n then
                n = tonumber(n)
                if options[n] then return options[n], rule end
            else
                local p = rule.pick:lower()
                for _, o in ipairs(options) do
                    if o.text:lower():find(p, 1, true) then return o, rule end
                end
            end
        end
    end
    return nil
end

-- read the menu currently on screen ------------------------------------------------------------
local function read_menu()
    local view = FindFirstOf("BPMV_DialogModuleView_C")
    if not valid(view) then return nil end
    local opt = view.VE_Option
    local main = view.VE_Main
    local options = {}
    for i = 1, 5 do
        local ok, el = pcall(function() return opt["VE_Op" .. i] end)
        if ok and valid(el) then
            local vis = false
            pcall(function() vis = el:IsVisible() end)
            if vis then
                local t = text_of(el.RTXT_Cont)
                if t ~= "" then options[#options + 1] = { n = i, text = t, el = el } end
            end
        end
    end
    local speaker, line = "", ""
    if valid(main) then speaker = text_of(main.TXT_Name) line = text_of(main.TXT_Cont) end
    return { speaker = speaker, line = line, options = options }
end

local function on_menu(token)
    local ok, err = pcall(function()
        if token ~= menu_token then return end
        local menu = read_menu()
        if not menu or #menu.options == 0 then return end
        local parts = {}
        for i, o in ipairs(menu.options) do parts[#parts + 1] = i .. "=" .. o.text end
        log("MENU\t" .. menu.speaker .. "\t" .. menu.line:sub(1, 160) .. "\t" .. table.concat(parts, " || "))
        if not enabled then return end
        local pick, rule = choose(load_rules(), menu.options)
        if not pick then return end
        log("AUTO\tpicking " .. pick.n .. "=" .. pick.text .. "\t(rule: " .. rule.when .. ")")
        local want_text = pick.text
        later_gt(700, function()
            if token ~= menu_token then return end
            -- never keep a game object between ticks: read the menu again and find the option by its text
            local again = read_menu()
            local target = nil
            if again then
                for _, o in ipairs(again.options) do
                    if o.text == want_text then target = o break end
                end
            end
            if not target then log("CLICK\toption gone before the click") return end
            local ok2, err2 = pcall(function() target.el[CLICK_NAME](target.el) end)
            log("CLICK\t" .. (ok2 and "ok" or ("failed: " .. tostring(err2))))
        end)
    end)
    if not ok then log("ERROR\t" .. tostring(err)) end
end

-- hooks (the dialogue classes load late, so keep retrying until they exist) -------------------
local show_done, click_done = false, false
local function try_hooks()
    if not show_done then
        local cls = StaticFindObject(OPTION_CLASS)
        if cls and cls:IsValid() then
            local ok, err = pcall(function()
                RegisterHook(SHOW_FN, function()
                    menu_token = menu_token + 1
                    local t = menu_token
                    later_gt(500, function() on_menu(t) end)
                end)
            end)
            show_done = ok
            log("HOOK\tShowOption " .. (ok and "ok" or ("failed: " .. tostring(err))))
        end
    end
    if not click_done then
        local cls = StaticFindObject(ELEMENT_CLASS)
        if cls and cls:IsValid() then
            local ok, err = pcall(function()
                RegisterHook(CLICK_FN, function(self)
                    local idx = "?"
                    pcall(function() idx = tostring(unwrap(self).OptionIndex + 1) end)
                    log("CLICKED\toption " .. idx)
                end)
            end)
            click_done = ok
            log("HOOK\tClick " .. (ok and "ok" or ("failed: " .. tostring(err))))
        end
    end
    return show_done and click_done
end
log("LOADED\twaiting for dialogue classes")
if not try_hooks() then
    local stopped = false
    loop_gt(2000, function()
        if stopped then return true end
        local ok, done = pcall(try_hooks)
        if not ok then log("ERROR\t" .. tostring(done)) return false end
        if done then stopped = true end
        return done
    end)
end

pcall(function()
    RegisterKeyBind(Key.F9, function()
        enabled = not enabled
        print(MOD .. "auto-pick " .. (enabled and "ON" or "OFF") .. "\n")
        log("TOGGLE\tauto-pick " .. (enabled and "ON" or "OFF"))
    end)
end)
print(MOD .. "v1.2 loaded. F9 toggles auto-pick (ON).\n")
