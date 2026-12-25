-- WSDialogueScout v2: studies the game's dialogue choice menu. Changes nothing in the game.
--
-- HOW TO USE
--   1. Load your save. As soon as you have control, press F10 ONCE (it writes scout_dump.txt
--      and starts recording which dialogue functions the game runs into scout_calls.txt).
--   2. Talk to someone until a dialogue with CHOICES shows its options. While the options
--      are on screen press F11 (marker), then F10 again (second dump with the option texts).
--   3. Pick an option, finish the dialogue, then close the game.
--   4. Send me scout_dump.txt and scout_calls.txt from the WSDialogueScout folder.

local MOD = "[WSDialogueScout] "
local function find_mod_dir()
    local ok, info = pcall(function() return debug.getinfo(1, "S") end)
    local src = (ok and info and info.source) or ""
    src = tostring(src):gsub("^@", "")
    local dir = src:match("^(.*)[/\\]Scripts[/\\][^/\\]*$")
    if dir then return dir .. "/" end
    return ""
end
local PREFIX = find_mod_dir()

local CLASSES = {
    "/Game/JH/JHNeoUI/Modules/Dialog/BPMV_DialogModuleView.BPMV_DialogModuleView_C",
    "/Game/JH/JHNeoUI/Modules/Dialog/BPVE_DialogModuleMain.BPVE_DialogModuleMain_C",
    "/Game/JH/JHNeoUI/Modules/Dialog/BPVE_DialogModuleOption.BPVE_DialogModuleOption_C",
    "/Game/JH/JHNeoUI/Modules/Dialog/BPVE_DialogModuleOptionElement.BPVE_DialogModuleOptionElement_C",
    "/Game/JH/JHNeoUI/Modules/Dialog/BPVE_DialogModule_Narration.BPVE_DialogModule_Narration_C",
}
local INSTANCE_CLASSES = {
    "BPMV_DialogModuleView_C", "BPVE_DialogModuleMain_C", "BPVE_DialogModuleOption_C",
    "BPVE_DialogModuleOptionElement_C", "BPVE_DialogModule_Narration_C",
}

local function full(obj)
    local ok, n = pcall(function() return obj:GetFullName() end)
    return ok and tostring(n) or "?"
end
local function append(path, line)
    local f = io.open(path, "a")
    if f then f:write(line, "\n") f:close() end
end
local function unwrap(v)
    if type(v) == "userdata" then
        local ok, inner = pcall(function() return v:get() end)
        if ok and inner ~= nil then return inner end
    end
    return v
end
local function as_text(v)
    v = unwrap(v)
    if type(v) ~= "userdata" then return tostring(v) end
    local ok, s = pcall(function() return v:ToString() end)
    if ok and s then return tostring(s) end
    local okn, n = pcall(function() return v:GetFullName() end)
    if okn and n then return tostring(n) end
    return "<value>"
end

local SKIP_CLASS = { "/Script/UMG.", "/Script/CoreUObject.", "/Script/NeoUI.NeoUIVisual", "/Script/NeoUI.NeoUIBlueprintable",
    "/Script/NeoUI.NeoUIContainer", "/Script/NeoUI.NeoUIPassive" }
local function skip_class(name)
    for _, p in ipairs(SKIP_CLASS) do
        if name:find(p, 1, true) then return true end
    end
    return false
end

local function short_prop(pfull)
    return pfull:match("[:%.]([^:%.]+)$")
end

-- 1. Hooks: record every call of the dialogue classes' functions --------------------------------
local hooked = {}
local call_counts = {}
local NOISY = { "ExecuteUbergraph", "Tick", "OnPaint", "GetIsInFocusPath", "isOwnerVMValid", "BP_IsGamepad" }

local function install_hooks()
    local n = 0
    for _, cpath in ipairs(CLASSES) do
        local cls = StaticFindObject(cpath)
        if cls and cls:IsValid() then
            local cur = cls
            for _ = 1, 6 do
                if not cur then break end
                local cname = full(cur)
                if skip_class(cname) then break end
                pcall(function()
                    cur:ForEachFunction(function(fn)
                        local fpath = full(fn):gsub("^%S+%s+", "")
                        local noisy = false
                        for _, w in ipairs(NOISY) do if fpath:find(w, 1, true) then noisy = true end end
                        if not noisy and not hooked[fpath] then
                            hooked[fpath] = true
                            local ok = pcall(function()
                                RegisterHook(fpath, function(self, ...)
                                    call_counts[fpath] = (call_counts[fpath] or 0) + 1
                                    if call_counts[fpath] > 300 then return end
                                    local parts = {}
                                    local args = { ... }
                                    for i = 1, math.min(#args, 4) do
                                        parts[#parts + 1] = as_text(args[i])
                                    end
                                    local sname = "?"
                                    pcall(function() sname = full(unwrap(self)) end)
                                    append(PREFIX .. "scout_calls.txt", string.format("%d\tCALL\t%s\tself=%s\targs=%s",
                                        os.time(), fpath, sname, table.concat(parts, " | ")))
                                end)
                            end)
                            if ok then n = n + 1 end
                        end
                    end)
                end)
                local oks, sup = pcall(function() return cur:GetSuperStruct() end)
                if oks and sup and sup:IsValid() then cur = sup else break end
            end
        end
    end
    print(string.format("%shooked %d dialogue functions (total %d)\n", MOD, n, (function() local c = 0 for _ in pairs(hooked) do c = c + 1 end return c end)()))
end

-- 2. Dump on F10 -------------------------------------------------------------------------------------
local VALUE_TYPES = { IntProperty = true, BoolProperty = true, FloatProperty = true, ByteProperty = true,
    NameProperty = true, StrProperty = true, TextProperty = true, EnumProperty = true }

local function dump_values(f, obj, cls)
    local cur = cls
    for _ = 1, 6 do
        if not cur then break end
        if skip_class(full(cur)) then break end
        pcall(function()
            cur:ForEachProperty(function(p)
                local pfull = full(p)
                local tname = pfull:match("^(%S+)")
                local short = short_prop(pfull)
                local line = "    PROP " .. pfull
                if tname and short and VALUE_TYPES[tname] then
                    local okv, val = pcall(function() return obj[short] end)
                    if okv and val ~= nil then line = line .. " = " .. as_text(val) end
                elseif tname == "ObjectProperty" and short then
                    local okv, val = pcall(function() return obj[short] end)
                    if okv and val ~= nil then
                        local v = unwrap(val)
                        if type(v) == "userdata" then
                            local okn, n = pcall(function() return v:GetFullName() end)
                            if okn then line = line .. " -> " .. tostring(n) end
                        end
                    end
                end
                f:write(line, "\n")
            end)
        end)
        local oks, sup = pcall(function() return cur:GetSuperStruct() end)
        if oks and sup and sup:IsValid() then cur = sup else break end
    end
end

local dumps = 0
local function dump()
    dumps = dumps + 1
    install_hooks()
    local f = io.open(PREFIX .. "scout_dump.txt", dumps == 1 and "w" or "a")
    if not f then print(MOD .. "cannot write scout_dump.txt\n") return end
    f:write("\n# DUMP #", dumps, " at ", os.time(), "\n")
    if dumps == 1 then
        f:write("\n## A. dialogue classes: functions and properties\n")
        for _, cpath in ipairs(CLASSES) do
            f:write("\nCLASS ", cpath, "\n")
            local cls = StaticFindObject(cpath)
            if cls and cls:IsValid() then
                local cur = cls
                for _ = 1, 6 do
                    if not cur then break end
                    local cname = full(cur)
                    if skip_class(cname) then break end
                    f:write("  LEVEL ", cname, "\n")
                    pcall(function() cur:ForEachFunction(function(fn) f:write("    FUNC ", full(fn), "\n") end) end)
                    pcall(function() cur:ForEachProperty(function(p) f:write("    PROP ", full(p), "\n") end) end)
                    local oks, sup = pcall(function() return cur:GetSuperStruct() end)
                    if oks and sup and sup:IsValid() then cur = sup else break end
                end
            else
                f:write("  NOT FOUND\n")
            end
        end
    end
    f:write("\n## B. live instances (", dumps, ")\n")
    for _, short in ipairs(INSTANCE_CLASSES) do
        local list = FindAllOf(short) or {}
        f:write("\nINSTANCES ", short, ": ", #list, "\n")
        for i, obj in ipairs(list) do
            if i > 12 then break end
            local vis = "?"
            pcall(function() vis = tostring(unwrap(obj:IsVisible())) end)
            f:write("  OBJ visible=", vis, " ", full(obj), "\n")
            local okc, cls = pcall(function() return obj:GetClass() end)
            if okc and cls then dump_values(f, obj, cls) end
        end
    end
    f:write("\n## C. visible text on screen (", dumps, ")\n")
    local ntext = 0
    for _, cname in ipairs({ "TextBlock", "NeoUITextBlockBase", "RichTextBlock" }) do
        for _, tb in ipairs(FindAllOf(cname) or {}) do
            local vis = true
            pcall(function() vis = unwrap(tb:IsVisible()) end)
            local nm = full(tb)
            if vis ~= false and ntext < 300 and (nm:find("Dialog", 1, true) or nm:find("Option", 1, true) or nm:find("Talk", 1, true)) then
                local okt, txt = pcall(function() return tb:GetText():ToString() end)
                if okt and txt and tostring(txt) ~= "" then
                    f:write(nm, "\t", tostring(txt), "\n")
                    ntext = ntext + 1
                end
            end
        end
    end
    f:close()
    print(string.format("%sSCOUT dump #%d written (hooks active)\n", MOD, dumps))
end

local function mark()
    append(PREFIX .. "scout_calls.txt", string.format("%d\tMARK\t---- options on screen now ----", os.time()))
    print(MOD .. "marker written\n")
end

local function bind(key, fn, label)
    local ok, err = pcall(function() RegisterKeyBind(key, function() print(MOD .. label .. " pressed\n") fn() end) end)
    if not ok then print(MOD .. "Could not bind " .. label .. ": " .. tostring(err) .. "\n") end
end
bind(Key.F10, dump, "F10")
bind(Key.F11, mark, "F11")
print(MOD .. "v2 loaded. F10 once after loading the save; F11 + F10 when the options are on screen.\n")
