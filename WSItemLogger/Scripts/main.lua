-- WSItemLogger v3.15: Wandering Sword <-> files bridge test (UE4SS).
--
-- WHAT IT DOES
--   * Watches the game and appends events to  outbox.txt  (chests, quests, fights).
--   * Reads commands from  inbox.txt  and runs them in game, for example:
--         give 10566 1        gives 1 of item 10566 (the Egg)
--         money 25            gives 25 coins
--     Lines are only ever added at the bottom of inbox.txt. The mod remembers how
--     many lines it has done in inbox_progress.txt.
--   * Both files are in the WSItemLogger folder, next to the Scripts folder.
--
-- KEYS (in game)
--   F6  list functions whose names look item-related
--   F7  (re)install the hooks
--   F8  print the inventory layout and function parameter lists
--   F9  start / stop the inventory watcher (wait for "WATCH baseline")
--   Ctrl+F6  write every quest in the game to quests_dump.txt (needs a loaded save)
--   Ctrl+F7  write all functions of the quest classes to quest_functions.txt
--   Ctrl+F5  write quest_state.txt: which quests the game says are processed/finished
--   Ctrl+F8  test item names: writes item_names_test.txt (needs a loaded save)
--
-- Everything is also written to UE4SS.log, lines start with [WSItemLogger].

local VERSION = "v3.15"
local MOD = "[WSItemLogger] "

local HOOK_TARGETS = {
    "/Script/JH.ItemFuncLib:AddItemsAndOpenResultWin",
    "/Script/JH.AsyncTaskOpenGatherResult:OpenGatherResult",
    "/Script/JH.JHGatherBase:Gather",
    "/Script/JH.QuestInfo:FinishQuest",
    "/Script/JH.QuestManager:HandlePawnDie",
    "/Script/JH.ItemManager:AddItem",
    "/Script/JH.ItemFuncLib:AddItem",
    "/Script/JH.ItemFuncLib:AddMoney",
    "/Script/JH.ItemManager:BuyItem",
}

-- Hooked functions that also write a line to outbox.txt: path -> event name.
local OUTBOX_EVENTS = {
    ["/Script/JH.JHGatherBase:Gather"] = "gather",
    ["/Script/JH.QuestInfo:FinishQuest"] = "quest",
    ["/Script/JH.QuestManager:HandlePawnDie"] = "pawn_die",
}

local LAYOUT_FUNCTIONS = {
    "/Script/JH.ItemFuncLib:AddItemsAndOpenResultWin",
    "/Script/JH.ItemFuncLib:AddItem",
    "/Script/JH.ItemFuncLib:AddMoney",
    "/Script/JH.ItemManager:AddItem",
    "/Script/JH.ItemManager:BuyItem",
    "/Script/JH.ItemFuncLib:GetItemName",
    "/Script/JH.ItemManager:GetItemInfoSpecByDefId",
}

-- A function that runs ~30 times per second in normal play (a backup clock).
local HEARTBEAT_FUNCTION = "/Script/JH.QuestFuncLib:CheckRequirement"

local KEYWORDS = {
    "additem", "getitem", "gainitem", "obtainitem", "giveitem", "acquire",
    "pickup", "reward", "loot", "treasure", "addtobag", "addbag", "putinbag",
}
local SKIP_PREFIXES = {
    "/Script/Engine.", "/Script/UMG.", "/Script/Slate", "/Script/CoreUObject.",
    "/Script/Niagara", "/Script/AIModule.", "/Script/Chaos", "/Script/PhysicsCore.",
    "/Script/InputCore.", "/Script/NavigationSystem.", "/Script/GameplayTags.",
    "/Script/MovieScene", "/Script/LevelSequence", "/Script/OnlineSubsystem",
}
local MAX_RESULTS = 400

local function starts_with_any(text, prefixes)
    for _, p in ipairs(prefixes) do
        if text:sub(1, #p) == p then
            return true
        end
    end
    return false
end

local function contains_any(text, words)
    for _, w in ipairs(words) do
        if text:find(w, 1, true) then
            return true
        end
    end
    return false
end

-- Turning game values into readable text --------------------------------------

local function unwrap(v)
    if type(v) == "userdata" then
        local ok, inner = pcall(function() return v:get() end)
        if ok and inner ~= nil then
            return inner
        end
    end
    return v
end

local function plain_to_string(v)
    v = unwrap(v)
    if type(v) ~= "userdata" then
        return tostring(v)
    end
    local ok_str, s = pcall(function() return v:ToString() end)
    if ok_str and s then
        return tostring(s)
    end
    local ok_name, n = pcall(function() return v:GetFullName() end)
    if ok_name and n then
        return tostring(n)
    end
    return "<struct>"
end

local SIMPLE_TYPES = {
    IntProperty = true, Int64Property = true, UInt32Property = true,
    UInt16Property = true, Int16Property = true, Int8Property = true,
    ByteProperty = true, BoolProperty = true, FloatProperty = true,
    DoubleProperty = true, NameProperty = true, StrProperty = true,
    TextProperty = true, EnumProperty = true,
}
local COMPACT_FIELDS = { ItemInfoSpec = { ItemDefId = true, Num = true } }
local class_fields = {}

local function short_name(full)
    return tostring(full):match("([^%.:%s]+)$") or tostring(full)
end

local function fields_of(obj)
    local ok, cls = pcall(function() return obj:GetClass() end)
    if not ok or not cls then
        return nil
    end
    local okn, cname = pcall(function() return cls:GetFullName() end)
    cname = okn and tostring(cname) or "?"
    if class_fields[cname] then
        return class_fields[cname], cname
    end

    local list, seen = {}, {}
    local current = cls
    for _ = 1, 8 do
        if not current then
            break
        end
        local okf, sfull = pcall(function() return current:GetFullName() end)
        if okf and type(sfull) == "string"
            and (sfull:find("/Script/CoreUObject.", 1, true) or sfull:find("/Script/Engine.", 1, true)) then
            break
        end
        pcall(function()
            current:ForEachProperty(function(p)
                local okp, full = pcall(function() return p:GetFullName() end)
                if okp and type(full) == "string" then
                    local ptype = full:match("^(%S+)")
                    local pname = full:match("[:%.]([^:%.%s]+)$")
                    if ptype and pname and not seen[pname] then
                        seen[pname] = true
                        list[#list + 1] = { name = pname, type = ptype }
                    end
                end
            end)
        end)
        local oks, sup = pcall(function() return current:GetSuperStruct() end)
        if oks and sup and sup:IsValid() then
            current = sup
        else
            break
        end
    end

    class_fields[cname] = list
    local names = {}
    for _, f in ipairs(list) do
        names[#names + 1] = f.name .. ":" .. (f.type:gsub("Property$", ""))
    end
    print(MOD .. "FIELDS " .. cname .. " = " .. table.concat(names, ", ") .. "\n")
    return list, cname
end

local function read_field(obj, name)
    local ok, v = pcall(function() return obj[name] end)
    if not ok or v == nil then
        return nil
    end
    v = unwrap(v)
    if type(v) == "userdata" then
        local ok2, s = pcall(function() return v:ToString() end)
        if ok2 and s then
            return tostring(s)
        end
        return nil
    end
    return tostring(v)
end

local function entry_to_string(e)
    e = unwrap(e)
    if type(e) == "userdata" or type(e) == "table" then
        local list, cname = fields_of(e)
        if list and #list > 0 then
            local parts = {}
            local compact = COMPACT_FIELDS[short_name(cname)]
            for _, f in ipairs(list) do
                if SIMPLE_TYPES[f.type] and (not compact or compact[f.name]) then
                    local s = read_field(e, f.name)
                    if s ~= nil then
                        parts[#parts + 1] = f.name .. "=" .. s
                    end
                end
            end
            if #parts > 0 then
                return short_name(cname) .. "{" .. table.concat(parts, ", ") .. "}"
            end
        end
    end
    return plain_to_string(e)
end

local function value_to_string(v)
    v = unwrap(v)
    if type(v) == "userdata" or type(v) == "table" then
        local ok, n = pcall(function() return v:GetArrayNum() end)
        if ok and type(n) == "number" then
            local parts = {}
            for i = 1, math.min(n, 30) do
                local ok_e, e = pcall(function() return v[i] end)
                parts[#parts + 1] = ok_e and ("{" .. entry_to_string(e) .. "}") or "{?}"
            end
            return string.format("[%d entries: %s]", n, table.concat(parts, "; "))
        end
    end
    return plain_to_string(v)
end

-- deep = true also prints all simple variables of fight NPC objects (who is this?)
local function describe(param, deep)
    local ok, value = pcall(function() return param:get() end)
    if not ok then
        return "<unreadable>"
    end
    if deep then
        local v = unwrap(value)
        if type(v) == "userdata" then
            local okn, n = pcall(function() return v:GetFullName() end)
            if okn and type(n) == "string" and n:find("FightNPC", 1, true) then
                return n .. " " .. entry_to_string(v)
            end
        end
    end
    return value_to_string(value)
end

-- Files: where is the mod folder, reading and writing text ------------------------------

local function find_mod_dir()
    local ok, info = pcall(function() return debug.getinfo(1, "S") end)
    local src = (ok and info and info.source) or ""
    src = tostring(src):gsub("^@", "")
    local dir = src:match("^(.*)[/\\]Scripts[/\\][^/\\]*$")
    if dir then
        return dir .. "/"
    end
    return nil
end

local MOD_DIR = find_mod_dir()
local FILE_PREFIX = MOD_DIR or ""
local INBOX_PATH = FILE_PREFIX .. "inbox.txt"
local OUTBOX_PATH = FILE_PREFIX .. "outbox.txt"
local PROGRESS_PATH = FILE_PREFIX .. "inbox_progress.txt"

-- Returns a list of lines, or nil if the file does not exist.
local function read_lines(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local text = f:read("a") or ""
    f:close()
    text = text:gsub("^\239\187\191", "")
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\r?\n") do
        lines[#lines + 1] = line
    end
    if #lines > 0 and lines[#lines] == "" then
        lines[#lines] = nil
    end
    return lines
end

local function append_line(path, text)
    local f, err = io.open(path, "a")
    if not f then
        return false, err
    end
    f:write(text, "\n")
    f:close()
    return true
end

local function read_number_file(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local n = tonumber((f:read("a") or ""):match("%d+"))
    f:close()
    return n
end

local function write_number_file(path, n)
    local f, err = io.open(path, "w")
    if not f then
        return false, err
    end
    f:write(tostring(n))
    f:close()
    return true
end

-- Writes one event to outbox.txt: unix time, event name, details (tab separated).
local outbox_error_shown = false
local function emit(kind, detail)
    detail = tostring(detail or ""):gsub("[\t\r\n]", " ")
    local ok, err = append_line(OUTBOX_PATH, string.format("%d\t%s\t%s", os.time(), kind, detail))
    if not ok and not outbox_error_shown then
        outbox_error_shown = true
        print(MOD .. "OUTBOX could not write " .. OUTBOX_PATH .. ": " .. tostring(err) .. "\n")
    end
end

-- F6: list item-related functions ------------------------------------------------------

local function for_each_function(fn)
    ForEachUObject(function(obj)
        local ok, full = pcall(function() return obj:GetFullName() end)
        if not ok or type(full) ~= "string" then
            return
        end
        local path = full:match("^Function (.+)$")
        if path then
            fn(path)
        end
    end)
end

local function scan_for_candidates()
    print(MOD .. "Scanning game functions, this can take a few seconds...\n")
    local count = 0
    for_each_function(function(path)
        if count >= MAX_RESULTS then
            return
        end
        if starts_with_any(path, SKIP_PREFIXES) then
            return
        end
        if contains_any(path:lower(), KEYWORDS) then
            count = count + 1
            print(string.format("%sCANDIDATE %s\n", MOD, path))
        end
    end)
    print(MOD .. "Scan finished: " .. count .. " candidates.\n")
end

-- F7: hooks -------------------------------------------------------------------------------------

local installed = {}
local last_seen = {}
local emitted_quests = {}   -- quest ids already reported to outbox.txt

local EXTRA_HOOKS_PATH = FILE_PREFIX .. "extra_hooks.txt"

local function all_hook_targets()
    local list = {}
    for _, p in ipairs(HOOK_TARGETS) do list[#list + 1] = p end
    local extra = read_lines(EXTRA_HOOKS_PATH)
    if extra then
        for _, line in ipairs(extra) do
            local p = line:gsub("^%s+", ""):gsub("%s+$", "")
            if p:sub(1, 1) == "/" then
                list[#list + 1] = p
                OUTBOX_EVENTS[p] = OUTBOX_EVENTS[p] or "hook"
            end
        end
    end
    return list
end

local function install_hooks()
    for _, path in ipairs(all_hook_targets()) do
        if not installed[path] then
            local ok, err = pcall(function()
                RegisterHook(path, function(self, ...)
                    local self_name = "?"
                    pcall(function() self_name = self:get():GetFullName() end)

                    -- the game sometimes calls a function many times in a row for the
                    -- same object; handle it only once per 2 seconds
                    local key = path .. "|" .. self_name
                    local now = os.time()
                    if last_seen[key] and now - last_seen[key] < 2 then
                        return
                    end
                    last_seen[key] = now

                    local parts, plain = {}, {}
                    for i = 1, select("#", ...) do
                        parts[#parts + 1] = describe(select(i, ...), true)
                        plain[#plain + 1] = describe(select(i, ...), false)
                    end

                    local qid = nil
                    if path:find("QuestInfo", 1, true) then
                        local okq, q = pcall(function() return self:get().QuestId end)
                        if okq and q ~= nil then
                            qid = plain_to_string(q)
                        end
                    end

                    local event = OUTBOX_EVENTS[path]
                    if event == "gather" then
                        emit("gather", self_name)
                    elseif event == "quest" then
                        emit("quest", qid or self_name)
                        if qid then emitted_quests[qid] = true end
                        if qid == "6158" or qid == "6183" then
                            print(MOD .. "GOAL? quest step " .. qid .. " fired (Mowen duel won)\n")
                        end
                    elseif event == "hook" then
                        emit("hook", short_name(path) .. " " .. (qid or self_name) .. " " .. table.concat(plain, "|"))
                    elseif event then
                        emit(event, table.concat(plain, "|"))
                    end

                    print(string.format("%sCALLED %s | self=%s%s | args=(%s)\n",
                        MOD, path, self_name, qid and (" | QuestId=" .. qid) or "",
                        table.concat(parts, ", ")))
                end)
            end)
            if ok then
                installed[path] = true
                print(MOD .. "Hooked " .. path .. "\n")
            else
                print(MOD .. "Could not hook " .. path .. " yet (" .. tostring(err) .. "). Press F7 to retry.\n")
            end
        end
    end
end

-- Inventory access ---------------------------------------------------------------------------------

local function get_item_manager()
    local list = FindAllOf("ItemManager")
    if not list then
        return nil
    end
    for _, o in ipairs(list) do
        local ok, name = pcall(function() return o:GetFullName() end)
        if ok and type(name) == "string" and not name:find("Default__", 1, true) then
            return o
        end
    end
    return nil
end

local function array_count(arr)
    local ok, n = pcall(function() return arr:GetArrayNum() end)
    if ok and type(n) == "number" then
        return n
    end
    local ok2, n2 = pcall(function() return #arr end)
    if ok2 and type(n2) == "number" then
        return n2
    end
    return 0
end

local function read_number(obj, name)
    local ok, v = pcall(function() return obj[name] end)
    if not ok or v == nil then
        return nil
    end
    return tonumber(unwrap(v))
end

-- Total count per item ID in the player's own backpack (NPC bags are skipped).
local function inventory_totals(mgr)
    local totals = {}
    local arr = mgr.BackpackItems
    local n = array_count(arr)
    for i = 1, n do
        local e = unwrap(arr[i])
        local okn, name = pcall(function() return e:GetFullName() end)
        if okn and type(name) == "string" and name:find("ItemManager_", 1, true) then
            local id = read_number(e, "ItemDefId")
            local num = read_number(e, "Num")
            if id then
                totals[id] = (totals[id] or 0) + (num or 0)
            end
        end
    end
    return totals
end

-- F9: the inventory watcher ---------------------------------------------------------------------------

local watch_on = false
local last_totals = nil
local last_money = nil

local function poll()
    local mgr = get_item_manager()
    if not mgr then
        return
    end

    local totals = inventory_totals(mgr)

    if last_totals == nil then
        local kinds = 0
        for _ in pairs(totals) do
            kinds = kinds + 1
        end
        print(string.format("%sWATCH baseline: %d kinds of items. You can act now.\n", MOD, kinds))
    else
        for id, c in pairs(totals) do
            local b = last_totals[id] or 0
            if c ~= b then
                print(string.format("%sWATCH item %d: %d -> %d (%+d)\n", MOD, id, b, c, c - b))
            end
        end
        for id, b in pairs(last_totals) do
            if totals[id] == nil and b ~= 0 then
                print(string.format("%sWATCH item %d: %d -> 0 (%+d)\n", MOD, id, b, -b))
            end
        end
    end
    last_totals = totals

    local ok_m, money = pcall(function() return mgr:GetMoney() end)
    if ok_m and money ~= nil then
        local m = plain_to_string(money)
        if last_money ~= nil and m ~= last_money then
            print(string.format("%sWATCH money %s -> %s\n", MOD, last_money, m))
        end
        last_money = m
    end
end

local function toggle_watch()
    watch_on = not watch_on
    last_totals = nil
    last_money = nil
    if watch_on then
        print(MOD .. "WATCH starting...\n")
        local ok, err = pcall(poll)
        if not ok then
            print(MOD .. "WATCH first reading failed, waiting for the game clock: " .. tostring(err) .. "\n")
        end
    else
        print(MOD .. "WATCH stopped.\n")
    end
end

-- Commands from inbox.txt -----------------------------------------------------------------------------

local function item_lib()
    return StaticFindObject("/Script/JH.Default__ItemFuncLib")
end

local function give_item(id, num)
    local mgr = get_item_manager()
    if not mgr then
        return false, "no ItemManager (not in a save?)"
    end
    local before = inventory_totals(mgr)[id] or 0
    local okmn, mname = pcall(function() return mgr:GetFullName() end)
    print(MOD .. "GIVE manager=" .. (okmn and tostring(mname) or "?") .. "\n")
    local ok, err = pcall(function() item_lib():AddItem(id, num) end)
    if not ok then
        return false, "AddItem failed: " .. tostring(err)
    end
    local after = inventory_totals(mgr)[id] or 0
    local nm = ""
    local okn, name = pcall(function() return item_lib():GetItemName(id) end)
    if okn and name ~= nil then
        nm = " (" .. plain_to_string(name) .. ")"
    end
    print(string.format("%sRECEIVED item %d%s x%d\n", MOD, id, nm, num))
    return true, string.format("item %d%s: %d -> %d", id, nm, before, after)
end

local function give_money(amount)
    local mgr = get_item_manager()
    if not mgr then
        return false, "no ItemManager (not in a save?)"
    end
    local okb, before = pcall(function() return mgr:GetMoney() end)
    local ok, err = pcall(function() item_lib():AddMoney(amount) end)
    if not ok then
        return false, "AddMoney failed: " .. tostring(err)
    end
    local oka, after = pcall(function() return mgr:GetMoney() end)
    return true, string.format("money %s -> %s", okb and plain_to_string(before) or "?",
        oka and plain_to_string(after) or "?")
end

-- Runs one inbox line. Returns ok, text.
local function apply_command(line)
    local text = line:gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" or text:sub(1, 1) == "#" then
        return true, "(blank or comment)"
    end
    local lower = text:lower()

    local id, num = lower:match("^give%s+(%d+)%s+(%d+)$")
    if id then
        id, num = tonumber(id), tonumber(num)
        if id < 1 or id > 99999999 or num < 1 or num > 999 then
            return false, "refused: item id or amount out of range"
        end
        return give_item(id, num)
    end

    local amount = lower:match("^money%s+(%d+)$")
    if amount then
        amount = tonumber(amount)
        if amount < 1 or amount > 1000000 then
            return false, "refused: amount out of range"
        end
        return give_money(amount)
    end

    return false, "unknown command (use: give <itemId> <amount> | money <amount>)"
end

-- Is a save really loaded and the player standing in the world? The ItemManager already
-- exists in the main menu, and items given there are lost when the save loads.
local last_gate_state = nil
local gate_since = nil
local GATE_STABLE_SECONDS = 15

local function in_world()
    local state, ok_world = "no player controller", false
    local okc, pc = pcall(function() return FindFirstOf("PlayerController") end)
    if okc and pc and pc:IsValid() then
        local okp, pawn = pcall(function() return pc.Pawn end)
        if okp and pawn and unwrap(pawn) ~= nil then
            pawn = unwrap(pawn)
            local okv, valid = pcall(function() return pawn:IsValid() end)
            if okv and valid then
                local okn, pname = pcall(function() return pawn:GetFullName() end)
                pname = okn and tostring(pname) or "?"
                local okw, wname = pcall(function() return pawn:GetWorld():GetFullName() end)
                local oki, ignored = pcall(function() return pc:IsMoveInputIgnored() end)
                local ign = oki and tostring(unwrap(ignored)) or "?"
                state = "pawn=" .. pname .. " world=" .. (okw and tostring(wname) or "?") .. " inputIgnored=" .. ign
                if pname:find("BP_StartMapHero", 1, true) then
                    state = state .. " (intro cutscene hero)"
                elseif ign == "true" then
                    state = state .. " (input locked: cutscene or menu)"
                else
                    ok_world = true
                end
            else
                state = "pawn not valid"
            end
        else
            state = "controller has no pawn"
        end
    end
    if state ~= last_gate_state then
        last_gate_state = state
        gate_since = nil
        print(MOD .. "GATE " .. (ok_world and "candidate" or "closed") .. ": " .. state .. "\n")
    end
    if not ok_world then
        gate_since = nil
        return false
    end
    local now = os.time()
    gate_since = gate_since or now
    if now - gate_since < GATE_STABLE_SECONDS then
        return false
    end
    return true
end

local progress = nil
local last_inbox_problem = nil

local function process_inbox()
    local lines = read_lines(INBOX_PATH)
    if not lines then
        return
    end
    if not get_item_manager() or not in_world() then
        return
    end
    if progress == nil then
        progress = read_number_file(PROGRESS_PATH) or 0
        print(string.format("%sINBOX ready: %d of %d lines already done\n", MOD, progress, #lines))
    end
    if #lines < progress then
        print(string.format("%sINBOX file now has only %d lines, starting again from 0 (was %d)\n",
            MOD, #lines, progress))
        progress = 0
        write_number_file(PROGRESS_PATH, progress)
    end
    local done = 0
    while progress < #lines and done < 20 do
        local n = progress + 1
        local line = lines[n]
        local ok, ok_cmd, text = pcall(apply_command, line)
        if not ok then
            ok_cmd, text = false, "error: " .. tostring(ok_cmd)
        end
        progress = n
        local okw, errw = write_number_file(PROGRESS_PATH, progress)
        if not okw then
            print(MOD .. "INBOX could not save progress: " .. tostring(errw) .. "\n")
        end
        if line:match("%S") then
            print(string.format("%sINBOX line %d '%s': %s - %s\n", MOD, n, line,
                ok_cmd and "ok" or "FAILED", tostring(text)))
        end
        done = done + 1
    end
end

-- Quest completion poller: the game keeps a list of finished quests (QuestManager.FinishQuests).
-- It contains the final steps and parent quests that FinishQuest never announces.

local finished_poll_error = nil
local poll_count = 0
local last_manager_signature = nil
local last_size_note = nil
local last_active = nil
local last_step = {}
local last_finished_total = 0

local function poll_finished_quests()
    -- There can be more than one QuestManager object (a leftover one from the title screen
    -- next to the one of the loaded save), so read all of them.
    local managers = {}
    for _, m in ipairs(FindAllOf("QuestManager") or {}) do
        local okn, name = pcall(function() return m:GetFullName() end)
        if okn and not tostring(name):find("Default__", 1, true) then
            managers[#managers + 1] = { obj = m, name = tostring(name) }
        end
    end
    if #managers == 0 then
        return
    end

    local names = {}
    for _, m in ipairs(managers) do names[#names + 1] = m.name end
    table.sort(names)
    local signature = table.concat(names, "|")
    if signature ~= last_manager_signature then
        if last_manager_signature ~= nil then
            -- a different save was loaded: report its finished quests again from scratch
            emitted_quests = {}
            last_active = nil
            last_step = {}
            print(MOD .. "FINISHED quest manager changed, reporting finished quests again\n")
        end
        last_manager_signature = signature
    end

    local new_ids = {}
    local sizes = {}
    for _, m in ipairs(managers) do
        local okm, map = pcall(function() return m.obj.FinishQuests end)
        local size = 0
        if okm and map then
            local ok, err = pcall(function()
                unwrap(map):ForEach(function(k)
                    size = size + 1
                    local id = plain_to_string(k)
                    if id:match("^%d+$") and not emitted_quests[id] then
                        emitted_quests[id] = true
                        new_ids[#new_ids + 1] = id
                    end
                end)
            end)
            if not ok and tostring(err) ~= finished_poll_error then
                finished_poll_error = tostring(err)
                print(MOD .. "FINISHED poll failed: " .. finished_poll_error .. "\n")
            end
        end
        sizes[#sizes + 1] = tostring(size)
    end
    local note = #managers .. " manager(s), finished list sizes " .. table.concat(sizes, "/")
    if note ~= last_size_note and (#managers > 1 or poll_count == 0) then
        last_size_note = note
        print(MOD .. "FINISHED polling " .. note .. "\n")
    end

    -- Live signal: the game keeps the quests that are in progress in QuestManager.QuestProcesses.
    -- A quest that disappears from it while you are playing has been finished.
    local active, active_n = {}, 0
    for _, m in ipairs(managers) do
        local okp, procs = pcall(function() return m.obj.QuestProcesses end)
        if okp and procs then
            pcall(function()
                unwrap(procs):ForEach(function(k)
                    local id = plain_to_string(k)
                    if id:match("^%d+$") and not active[id] then
                        active[id] = true
                        active_n = active_n + 1
                    end
                end)
            end)
        end
    end
    local finished_total = 0
    for _, sz in ipairs(sizes) do finished_total = finished_total + (tonumber(sz) or 0) end
    local gate_open = in_world()
    if last_active ~= nil then
        local left, entered = {}, {}
        for id in pairs(last_active) do
            if not active[id] then left[#left + 1] = id end
        end
        for id in pairs(active) do
            if not last_active[id] then entered[#entered + 1] = id end
        end
        table.sort(left, function(a, b) return tonumber(a) < tonumber(b) end)
        table.sort(entered, function(a, b) return tonumber(a) < tonumber(b) end)
        if #left > 0 or #entered > 0 or finished_total ~= last_finished_total then
            print(string.format("%sQSTATE finished=%d active=%d left=[%s] entered=[%s] gate=%s\n", MOD,
                finished_total, active_n, table.concat(left, ","), table.concat(entered, ","),
                gate_open and "open" or "closed"))
        end
        if #left > 8 then
            last_step = {}   -- the quests were replaced (a save was loaded): start over silently
        end
    end
    last_active = active
    last_finished_total = finished_total

    -- GetQuestStep(id): 0 = not started, 1 = in progress, 4 = done (seen on finished quests).
    -- Report a quest the moment its step turns 4 while you play.
    local first_mgr = managers[1] and managers[1].obj
    if first_mgr then
        local step_changes = {}
        for id in pairs(active) do
            local oks, st = pcall(function() return first_mgr:GetQuestStep(tonumber(id)) end)
            local cur = oks and tostring(unwrap(st)) or "ERR"
            local before = last_step[id]
            if before ~= cur then
                last_step[id] = cur
                if before ~= nil then
                    step_changes[#step_changes + 1] = id .. ":" .. before .. "->" .. cur
                    if cur == "4" and not emitted_quests[id] then
                        emitted_quests[id] = true
                        emit("quest", id)
                        print(MOD .. "FINISHED quest " .. id .. " (its step turned 4)\n")
                        if id == "6158" or id == "6183" then
                            print(MOD .. "GOAL? quest " .. id .. " step turned 4\n")
                        end
                    end
                end
            end
        end
        if #step_changes > 0 then
            print(MOD .. "STEPS " .. table.concat(step_changes, " ") .. "\n")
        end
    end

    poll_count = poll_count + 1
    for _, id in ipairs(new_ids) do
        emit("quest", id)
        if id == "6158" or id == "6183" then
            print(MOD .. "GOAL? quest " .. id .. " is in the finished list (Mowen duel won)\n")
        end
    end
    if #new_ids > 0 then
        print(string.format("%sFINISHED %d newly finished quest(s) reported\n", MOD, #new_ids))
    end
end

-- The clock: runs the inbox and the watcher about once per second -----------------------------

local pump_calls = { timer = 0, heartbeat = 0 }
local last_alive = 0
local last_pump = 0
local pumping = false
local last_pump_error = nil

local function pump(source)
    pump_calls[source] = (pump_calls[source] or 0) + 1
    local now = os.time()
    if now - last_alive >= 20 then
        last_alive = now
        print(string.format("%sPUMP alive: timer=%d heartbeat=%d\n", MOD, pump_calls.timer, pump_calls.heartbeat))
    end
    if pumping or now - last_pump < 1 then
        return
    end
    pumping = true
    last_pump = now
    local ok, err = pcall(function()
        process_inbox()
        if now % 2 == 0 then
            poll_finished_quests()
        end
        if watch_on then
            poll()
        end
    end)
    pumping = false
    if not ok and tostring(err) ~= last_pump_error then
        last_pump_error = tostring(err)
        print(MOD .. "PUMP error: " .. tostring(err) .. "\n")
    end
end

local timer_source = "none (only the heartbeat hook)"

local function start_timer()
    if LoopInGameThreadWithDelay then
        local ok, err = pcall(function()
            LoopInGameThreadWithDelay(1000, function()
                pump("timer")
                return false
            end)
        end)
        if ok then
            timer_source = "LoopInGameThreadWithDelay"
            return
        end
        print(MOD .. "LoopInGameThreadWithDelay failed: " .. tostring(err) .. "\n")
    end
    if LoopAsync then
        local ok, err = pcall(function()
            LoopAsync(1000, function()
                if ExecuteInGameThread then
                    ExecuteInGameThread(function() pump("timer") end)
                else
                    pump("timer")
                end
                return false
            end)
        end)
        if ok then
            timer_source = "LoopAsync" .. (ExecuteInGameThread and " + ExecuteInGameThread" or "")
            return
        end
        print(MOD .. "LoopAsync failed: " .. tostring(err) .. "\n")
    end
end

-- F8: layout dump ------------------------------------------------------------------------------------

local function print_function_params(path)
    local cpath, fname = path:match("^(.-):([^:]+)$")
    local cls = cpath and StaticFindObject(cpath)
    if not cls or not cls:IsValid() then
        print(MOD .. "LAYOUT class not found for " .. path .. "\n")
        return
    end
    local found = false
    cls:ForEachFunction(function(fn)
        if found then
            return
        end
        local okn, n = pcall(function() return fn:GetFName():ToString() end)
        if okn and n == fname then
            found = true
            print(MOD .. "LAYOUT FUNCTION " .. path .. "\n")
            fn:ForEachProperty(function(p)
                print(string.format("%sLAYOUT   PARAM %s\n", MOD, p:GetFullName()))
            end)
        end
    end)
    if not found then
        print(MOD .. "LAYOUT function not found: " .. path .. "\n")
    end
end

local function dump_layout()
    print(MOD .. "LAYOUT start\n")
    local ok, err = pcall(function()
        local mgr = get_item_manager()
        if not mgr then
            print(MOD .. "LAYOUT no ItemManager object found. Load a save first.\n")
            return
        end
        local arr = mgr.BackpackItems
        local n = array_count(arr)
        print(MOD .. "LAYOUT BackpackItems count: " .. tostring(n) .. "\n")
        for i = 1, math.min(n, 5) do
            print(string.format("%sLAYOUT ENTRY %d: %s\n", MOD, i, entry_to_string(arr[i])))
        end
        local okm, money = pcall(function() return mgr:GetMoney() end)
        print(MOD .. "LAYOUT money: " .. (okm and plain_to_string(money) or "<GetMoney failed>") .. "\n")
    end)
    if not ok then
        print(MOD .. "LAYOUT inventory step failed: " .. tostring(err) .. "\n")
    end
    for _, path in ipairs(LAYOUT_FUNCTIONS) do
        local okf, errf = pcall(print_function_params, path)
        if not okf then
            print(MOD .. "LAYOUT could not read " .. path .. ": " .. tostring(errf) .. "\n")
        end
    end
    print(MOD .. "LAYOUT finished.\n")
end

-- Ctrl+F6: write every quest object to quests_dump.txt ------------------------------------

local QUESTS_PATH = FILE_PREFIX .. "quests_dump.txt"

local function dump_quests()
    print(MOD .. "QUESTDUMP scanning all game objects, this can take a few seconds...\n")
    local rows = {}
    ForEachUObject(function(obj)
        local ok, full = pcall(function() return obj:GetFullName() end)
        if not ok or type(full) ~= "string" then
            return
        end
        if not full:match("%.QuestResManager_%d+%.[^%.:]+$") then
            return
        end
        local list, cname = fields_of(obj)
        local qid = read_number(obj, "QuestId") or 0
        local name = read_field(obj, "QuestName") or "?"
        local owner = read_number(obj, "OwnerQuestId") or 0
        local extras = {}
        for _, f in ipairs(list or {}) do
            if SIMPLE_TYPES[f.type] and f.name ~= "QuestName" and f.name ~= "Description"
                and f.name ~= "QuestId" and f.name ~= "OwnerQuestId" then
                local v = read_field(obj, f.name)
                if v ~= nil then
                    extras[#extras + 1] = f.name .. "=" .. (v:gsub("[;\t\r\n]", " "))
                end
            end
        end
        rows[#rows + 1] = {
            qid = qid,
            line = table.concat({
                tostring(qid), (name:gsub("[\t\r\n]", " ")), tostring(owner),
                short_name(cname or "?"), table.concat(extras, ";"),
            }, "\t"),
        }
    end)
    table.sort(rows, function(a, b) return a.qid < b.qid end)

    local f, err = io.open(QUESTS_PATH, "w")
    if not f then
        print(MOD .. "QUESTDUMP could not write " .. QUESTS_PATH .. ": " .. tostring(err) .. "\n")
        return
    end
    f:write("QuestId\tName\tOwnerQuestId\tClass\tOther\n")
    for _, r in ipairs(rows) do
        f:write(r.line, "\n")
    end
    f:close()
    print(string.format("%sQUESTDUMP wrote %d quests to %s\n", MOD, #rows, QUESTS_PATH))
end

-- Ctrl+F8: can we read item names from Lua? ------------------------------------------------

local function test_names()
    local ids = { 20, 100, 106, 127, 152, 247, 4000, 8002, 10129, 10259, 10260, 10261, 10566, 13250, 13704 }
    local f = io.open(FILE_PREFIX .. "item_names_test.txt", "w")
    for _, id in ipairs(ids) do
        local ok, name = pcall(function() return item_lib():GetItemName(id) end)
        local line = id .. "\t" .. (ok and plain_to_string(name) or ("FAILED " .. tostring(name)))
        print(MOD .. "NAME " .. line .. "\n")
        if f then f:write(line, "\n") end
    end
    if f then f:close() end
end

-- Ctrl+F7: list every function of the quest classes ---------------------------------------

local function dump_quest_functions()
    local classes = { "/Script/JH.QuestInfo", "/Script/JH.QuestManager", "/Script/JH.QuestFuncLib",
        "/Script/JH.QuestResManager", "/Script/JH.QuestInfoBase" }
    local f = io.open(FILE_PREFIX .. "quest_functions.txt", "w")
    local n = 0
    for _, cpath in ipairs(classes) do
        local cls = StaticFindObject(cpath)
        if cls and cls:IsValid() then
            local cur = cls
            for _ = 1, 6 do
                if not cur then break end
                local okf, cfull = pcall(function() return cur:GetFullName() end)
                if okf and tostring(cfull):find("/Script/CoreUObject.", 1, true) then break end
                pcall(function()
                    cur:ForEachFunction(function(fn)
                        local okn, full = pcall(function() return fn:GetFullName() end)
                        if okn and f then
                            f:write(cpath, "\t", tostring(full), "\n")
                            n = n + 1
                        end
                    end)
                end)
                local oks, sup = pcall(function() return cur:GetSuperStruct() end)
                if oks and sup and sup:IsValid() then cur = sup else break end
            end
        else
            if f then f:write(cpath, "\tNOT FOUND\n") end
        end
    end
    if f then f:close() end
    print(string.format("%sQUESTFUNCS wrote %d functions to quest_functions.txt\n", MOD, n))
end

-- Ctrl+F5: which quests does the game consider finished? -------------------------------------

local SAMPLE_IDS = { [5000] = true, [5020] = true, [5053] = true, [5062] = true, [5063] = true,
    [5073] = true, [5074] = true, [5100] = true }

local function all_fields_text(obj)
    local out = {}
    local list = fields_of(obj)
    for _, f in ipairs(list or {}) do
        local ok, v = pcall(function() return obj[f.name] end)
        local txt = "?"
        if ok and v ~= nil then
            local okv, t = pcall(value_to_string, v)
            txt = okv and t or "<unreadable>"
        end
        out[#out + 1] = f.name .. ":" .. (f.type:gsub("Property$", "")) .. "=" .. (txt:sub(1, 300))
    end
    return table.concat(out, " | ")
end

local function map_entries(map)
    local rows = {}
    local ok, err = pcall(function()
        map:ForEach(function(k, v)
            local key = plain_to_string(k)
            local val = "?"
            local okv, t = pcall(function()
                local inner = unwrap(v)
                if type(inner) == "userdata" then
                    local okf, fn = pcall(function() return inner:GetFullName() end)
                    if okf and fn then return tostring(fn) end
                    return entry_to_string(inner)
                end
                return tostring(inner)
            end)
            if okv then val = t end
            rows[#rows + 1] = key .. "\t" .. val:sub(1, 200)
        end)
    end)
    if not ok then
        rows[#rows + 1] = "ForEach failed: " .. tostring(err)
    end
    return rows
end

local function find_quest_manager()
    for _, m in ipairs(FindAllOf("QuestManager") or {}) do
        local okn, name = pcall(function() return m:GetFullName() end)
        if okn and not tostring(name):find("Default__", 1, true) then
            return m
        end
    end
    return nil
end

local function dump_quest_state()
    local f = io.open(FILE_PREFIX .. "quest_state.txt", "w")
    if not f then
        print(MOD .. "QUESTSTATE could not write the file\n")
        return
    end
    local mgr = find_quest_manager()
    if mgr then
        for _, prop in ipairs({ "FinishQuests", "QuestProcesses" }) do
            local okm, map = pcall(function() return mgr[prop] end)
            if okm and map then
                local rows = map_entries(unwrap(map))
                f:write(string.format("MAP\t%s\t%d entries\n", prop, #rows))
                for _, r in ipairs(rows) do
                    f:write("MAPROW\t", prop, "\t", r, "\n")
                end
            else
                f:write("MAP\t", prop, "\tnot readable\n")
            end
        end
    else
        f:write("NO QuestManager\n")
    end
    local n = 0
    ForEachUObject(function(obj)
        local ok, full = pcall(function() return obj:GetFullName() end)
        if not ok or type(full) ~= "string" or not full:match("%.QuestResManager_%d+%.[^%.:]+$") then
            return
        end
        local qid = read_number(obj, "QuestId") or 0
        local owner = read_number(obj, "OwnerQuestId") or 0
        local step = "n/a"
        if mgr then
            local oks, st = pcall(function() return mgr:GetQuestStep(qid) end)
            step = oks and tostring(unwrap(st)) or "ERR"
        end
        local okh, has = pcall(function() return mgr:HasQuest(qid) end)
        f:write(string.format("Q\t%d\t%d\tStep=%s\tHasQuest=%s\n", qid, owner, step,
            okh and tostring(unwrap(has)) or "ERR"))
        n = n + 1
    end)
    f:close()
    print(string.format("%sQUESTSTATE wrote %d quests to quest_state.txt\n", MOD, n))
end

-- Setup ----------------------------------------------------------------------------------------------------

-- mods is nil, or a function returning the list of modifier keys.
local function bind(key, fn, label, mods)
    local ok, err = pcall(function()
        local cb = function()
            print(MOD .. label .. " pressed\n")
            fn()
        end
        if mods then
            RegisterKeyBind(key, mods(), cb)
        else
            RegisterKeyBind(key, cb)
        end
    end)
    if not ok then
        print(MOD .. "Could not bind " .. label .. ": " .. tostring(err) .. "\n")
    end
end

bind(Key.F6, scan_for_candidates, "F6")
bind(Key.F7, install_hooks, "F7")
bind(Key.F8, dump_layout, "F8")
bind(Key.F9, toggle_watch, "F9")
bind(Key.F8, test_names, "Ctrl+F8", function() return { ModifierKey.CONTROL } end)
bind(Key.F7, dump_quest_functions, "Ctrl+F7", function() return { ModifierKey.CONTROL } end)
bind(Key.F5, dump_quest_state, "Ctrl+F5", function() return { ModifierKey.CONTROL } end)
bind(Key.F6, dump_quests, "Ctrl+F6", function() return { ModifierKey.CONTROL } end)

start_timer()

-- The one-second timer is the reliable clock. Only if it is missing, fall back to a
-- game function that runs often (but not in menus).
if timer_source:find("^none") then
    local ok_hb, err_hb = pcall(function()
        RegisterHook(HEARTBEAT_FUNCTION, function() pump("heartbeat") end)
    end)
    if not ok_hb then
        print(MOD .. "Could not install the backup clock: " .. tostring(err_hb) .. "\n")
    end
end

print(MOD .. VERSION .. " loaded.\n")
print(MOD .. "PATHS mod folder: " .. (MOD_DIR or "<not found, using the game's working folder>") .. "\n")
print(MOD .. "TIMER: " .. timer_source .. "\n")
local ok_t, err_t = append_line(OUTBOX_PATH, string.format("%d\thello\t%s", os.time(), VERSION))
print(MOD .. "OUTBOX " .. OUTBOX_PATH .. ": " .. (ok_t and "writable" or ("NOT writable: " .. tostring(err_t))) .. "\n")
local inbox_exists = io.open(INBOX_PATH, "r")
if inbox_exists then
    inbox_exists:close()
    print(MOD .. "INBOX " .. INBOX_PATH .. ": found\n")
else
    print(MOD .. "INBOX " .. INBOX_PATH .. ": not found yet (create it in Notepad)\n")
end
install_hooks()
