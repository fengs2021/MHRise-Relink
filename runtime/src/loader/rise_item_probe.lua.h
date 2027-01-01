R"lua(
-- Item-bar introspection probe. Runs inside the HUD-layout Lua state each second and returns a text dump
-- (the C++ side writes it to <data>/item_bar_tree.txt). Everything is pcall-wrapped so a missing game field
-- can never break the HUD layout scripts.
local function safe_call(obj, method, ...)
    if not obj then return nil end
    local ok, v = pcall(obj.call, obj, method, ...)
    if ok then return v end
end
local function safe_field(obj, name)
    if not obj then return nil end
    local ok, v = pcall(obj.get_field, obj, name)
    if ok then return v end
end
local function is_managed(v)
    if v == nil then return false end
    local ok, r = pcall(sdk.is_managed_object, v)
    return ok and r
end
local function tname(v)
    if v == nil then return "nil" end
    local ok, td = pcall(function() return v:get_type_definition() end)
    if ok and td then
        local ok2, n = pcall(function() return td:get_full_name() end)
        if ok2 and n then return tostring(n) end
    end
    return type(v)
end
local function addr(v)
    local ok, a = pcall(function() return v:get_address() end)
    if ok and a then return tostring(a) end
    return "?"
end
local function valstr(v)
    if v == nil then return "nil" end
    local t = type(v)
    if t == "number" or t == "boolean" or t == "string" then
        if type(v) == "number" and math.type(v) == "float" then return string.format("%.3f", v) end
        return tostring(v)
    end
    -- vector-ish userdata: read .x/.y/.z/.w
    local parts = {}
    for _, axis in ipairs({"x", "y", "z", "w"}) do
        local ok, c = pcall(function() return v[axis] end)
        if ok and type(c) == "number" then parts[#parts + 1] = string.format("%.2f", c) else break end
    end
    if #parts < 2 then
        local okw, w = pcall(function() return v.w end)
        local okh, h = pcall(function() return v.h end)
        if okw and okh and type(w) == "number" and type(h) == "number" then
            parts = {string.format("w=%.2f", w), string.format("h=%.2f", h)}
        end
    end
    if #parts >= 2 then return "(" .. table.concat(parts, ",") .. ")" end
    if is_managed(v) then return tname(v) .. "@" .. addr(v) end
    return t
end
local function collect_fields(td)
    local out = {}
    local level = td
    for _ = 1, 14 do
        if not level then break end
        local ok, fs = pcall(function() return level:get_fields() end)
        if ok and fs then
            for _, f in ipairs(fs) do out[#out + 1] = f end
        end
        local okp, p = pcall(function() return level:get_parent_type() end)
        level = (okp and p) or nil
    end
    return out
end
local function dump_fields(obj, label, depth, out, budget)
    if not obj or budget.n <= 0 then return end
    local ok, td = pcall(function() return obj:get_type_definition() end)
    if not ok or not td then return end
    out[#out + 1] = label .. " :: " .. tname(obj) .. "@" .. addr(obj)
    local fields = collect_fields(td)
    local seen = {}
    for _, f in ipairs(fields) do
        if budget.n <= 0 then break end
        local okn, name = pcall(function() return f:get_name() end)
        if okn and name and not seen[name] then
            seen[name] = true
            local okst, st = pcall(function() return f:is_static() end)
            local oklit, lit = pcall(function() return f:is_literal() end)
            if not (okst and st) and not (oklit and lit) then
                local okty, ft = pcall(function() return f:get_type() end)
                local ftyname = "?"
                if okty and ft then
                    local okfn, fn = pcall(function() return ft:get_full_name() end)
                    if okfn and fn then ftyname = tostring(fn) end
                end
                local v = safe_field(obj, name)
                out[#out + 1] = string.format("%s  %s : %s = %s", string.rep("  ", depth), tostring(name), ftyname, valstr(v))
                budget.n = budget.n - 1
                if depth < 2 and is_managed(v) and budget.n > 0 then
                    local tn = tname(v)
                    -- recurse only into snow.* game objects, not into arrays/strings
                    if tn:sub(1, 5) == "snow." then
                        dump_fields(v, string.rep("  ", depth) .. "  -> " .. name, depth + 1, out, budget)
                    end
                end
            end
        end
    end
end

local function walk(node, depth, out, budget)
    if not node or budget.n <= 0 then return end
    local name = safe_call(node, "get_Name")
    local okty, td = pcall(function() return node:get_type_definition() end)
    local tn = (okty and td) and tname(node) or type(node)
    local pos = safe_call(node, "get_Position")
    local line = string.rep("  ", depth) .. tostring(name) .. " [" .. tn .. "]"
    if pos then line = line .. " pos=" .. valstr(pos) end
    local okc, comp = pcall(function() return node:get_Component() end)
    if okc and comp then
        local view2 = safe_call(comp, "get_View")
        if view2 then
            local sz = safe_call(view2, "get_ScreenSize")
            if sz then line = line .. " size=" .. valstr(sz) end
        end
    end
    out[#out + 1] = line
    budget.n = budget.n - 1
    local c, guard = nil, 0
    local okcc, cc = pcall(function() return node:get_Child() end)
    if okcc then c = cc end
    while c and guard < 256 and budget.n > 0 do
        walk(c, depth + 1, out, budget)
        local okn, nx = pcall(function() return c:get_Next() end)
        if okn then c = nx else c = nil end
        guard = guard + 1
    end
end

return function()
    local out = {}
    local budget = {n = 700}
    out[#out + 1] = "=== item bar probe ==="
    local okg, gm = pcall(function() return sdk.get_managed_singleton('snow.gui.GuiManager') end)
    out[#out + 1] = "GuiManager = " .. valstr(okg and gm or nil)
    if not (okg and gm) then return table.concat(out, "\n") end
    local obj = safe_field(gm, 'guiHudItemActionSliderUIObject')
    out[#out + 1] = "guiHudItemActionSliderUIObject = " .. valstr(obj)
    if not obj then return table.concat(out, "\n") end
    local okc, hud = pcall(function() return obj:call('getComponent(System.Type)', sdk.typeof('snow.gui.GuiHud_ItemActionSlider')) end)
    out[#out + 1] = "component = " .. valstr(okc and hud or nil)
    if okc and hud then
        dump_fields(hud, "GuiHud_ItemActionSlider", 0, out, budget)
        local panel = safe_field(hud, '_ItemPanel')
        if panel then
            dump_fields(panel, "_ItemPanel", 1, out, budget)
            local okp, comp = pcall(function() return panel:call('get_Component()') end)
            if okp and comp then
                local view = safe_call(comp, "get_View")
                if view then
                    out[#out + 1] = "--- view tree ---"
                    walk(view, 0, out, budget)
                end
            end
        end
    end
    -- also try the GUI scene tree the HUD layout script uses
    out[#out + 1] = "--- scene gui hud_itemactionslider ---"
    local okn, sm = pcall(function() return sdk.get_native_singleton("via.SceneManager") end)
    local oknt, smt = pcall(function() return sdk.find_type_definition("via.SceneManager") end)
    if okn and sm and oknt and smt then
        local scene = sdk.call_native_func(sm, smt, "get_CurrentScene")
        local comps = scene and scene:call("findComponents(System.Type)", sdk.typeof("via.gui.GUI"))
        if comps then
            for _, gu in ipairs(comps:get_elements()) do
                local go = safe_call(gu, "get_GameObject")
                local nm = go and safe_call(go, "get_Name")
                if nm == "hud_itemactionslider" then
                    local view = safe_call(gu, "get_View")
                    if view then walk(view, 0, out, budget) end
                end
            end
        end
    end
    return table.concat(out, "\n")
end
)lua"
