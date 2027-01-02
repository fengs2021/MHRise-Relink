R"lua(
-- Item-bar introspection probe (runs inside the HUD-layout Lua state, ~1/s). Returns a text dump that the C++
-- side writes to <data>/item_probe.txt. Every game call is pcall-wrapped.
local function sc(obj, method, ...)
    if not obj then return nil end
    local ok, v = pcall(obj.call, obj, method, ...)
    if ok then return v end
end
local function sf(obj, name)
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
    if ok and a then return string.format("%x", a) end
    return "?"
end
local function valstr(v)
    if v == nil then return "nil" end
    local t = type(v)
    if t == "number" then
        if math.type(v) == "float" then return string.format("%.3f", v) end
        return tostring(v)
    end
    if t == "boolean" or t == "string" then return tostring(v) end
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
    for _ = 1, 16 do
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
local function dump_fields(obj, label, depth, out, budget, maxdepth)
    if not obj or budget.n <= 0 then return end
    local ok, td = pcall(function() return obj:get_type_definition() end)
    if not ok or not td then return end
    out[#out + 1] = label .. " :: " .. tname(obj) .. "@" .. addr(obj)
    maxdepth = maxdepth or 2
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
                local v = sf(obj, name)
                out[#out + 1] = string.format("%s%s : %s = %s", string.rep("  ", depth), tostring(name), ftyname, valstr(v))
                budget.n = budget.n - 1
                if depth < maxdepth and is_managed(v) and budget.n > 0 then
                    local tn = tname(v)
                    if tn:sub(1, 5) == "snow." or tn:sub(1, 4) == "via." then
                        dump_fields(v, string.rep("  ", depth) .. "  -> " .. tostring(name), depth + 1, out, budget, maxdepth)
                    elseif tn:find("System.Array") then
                        local okl, len = pcall(function() return v:get_Length() end)
                        if okl and type(len) == "number" then
                            out[#out + 1] = string.format("%s  [array length %d]", string.rep("  ", depth), len)
                            for i = 0, math.min(len, 24) - 1 do
                                if budget.n <= 0 then break end
                                local oke, e = pcall(function() return v[i] end)
                                if not oke then break end
                                out[#out + 1] = string.format("%s  [%d] %s : %s", string.rep("  ", depth), i, valstr(e), tname(e))
                                budget.n = budget.n - 1
                            end
                        end
                    end
                end
            end
        end
    end
end

local leaf_fields = {
    tex_ItemIcon = true, txt_ItemName = true, txt_Number = true, txt_Button = true,
    txt_ActionName = true, pnl_ButtonBehavior = true, tex_Button = true,
}
local leaf_seen = {}

local function walk(node, depth, out, budget)
    if not node or budget.n <= 0 then return end
    local name = sc(node, "get_Name")
    local tn = tname(node)
    local pos = sc(node, "get_Position")
    local line = string.rep("  ", depth) .. tostring(name) .. " [" .. tn .. "]"
    if pos then line = line .. " pos=" .. valstr(pos) end
    local okc, comp = pcall(function() return node:get_Component() end)
    if okc and comp then
        local view2 = sc(comp, "get_View")
        if view2 then
            local sz = sc(view2, "get_ScreenSize")
            if sz then line = line .. " size=" .. valstr(sz) end
        end
    end
    out[#out + 1] = line
    budget.n = budget.n - 1
    if name and leaf_fields[name] and not leaf_seen[name] and budget.n > 8 then
        leaf_seen[name] = true
        dump_fields(node, string.rep("  ", depth + 1) .. "FIELDS " .. tostring(name), depth + 2, out, budget, 1)
    end
    local okcc, cc = pcall(function() return node:get_Child() end)
    local c = okcc and cc or nil
    local guard = 0
    while c and guard < 256 and budget.n > 0 do
        walk(c, depth + 1, out, budget)
        local okn, nx = pcall(function() return c:get_Next() end)
        if okn then c = nx else c = nil end
        guard = guard + 1
    end
end


local function sig(m)
    local params = {}
    local ok, types = pcall(m.get_param_types, m)
    if ok and types then
        for i, p in ipairs(types) do params[i] = p and p:get_full_name() or "?" end
    end
    local okr, ret = pcall(m.get_return_type, m)
    local oks, st = pcall(m.is_static, m)
    return string.format("%s%s(%s) : %s", (oks and st) and "static " or "", m:get_name(),
                         table.concat(params, ", "), (okr and ret) and ret:get_full_name() or "void")
end
local function dump_methods(typeName, label, out, budget, pattern)
    local td = sdk.find_type_definition(typeName)
    out[#out + 1] = "--- methods " .. label .. " (" .. typeName .. ") ---"
    if not td then out[#out + 1] = "(type not found)"; return end
    local ok, ms = pcall(function() return td:get_methods() end)
    if not ok or not ms then out[#out + 1] = "(no methods)"; return end
    local n = 0
    for _, m in ipairs(ms) do
        if budget.n <= 0 then break end
        local oks, text = pcall(sig, m)
        text = oks and text or "?"
        if (not pattern) or text:lower():find(pattern) then
            out[#out + 1] = text
            budget.n = budget.n - 1
            n = n + 1
        end
    end
    out[#out + 1] = "(total " .. #ms .. ", listed " .. n .. ")"
end
local function dump_fields_filtered(typeName, obj, label, out, budget, pattern)
    local td = sdk.find_type_definition(typeName)
    out[#out + 1] = "--- fields " .. label .. " (" .. typeName .. ") ---"
    if not td then out[#out + 1] = "(type not found)"; return end
    local ok, fs = pcall(function() return td:get_fields() end)
    if not ok or not fs then out[#out + 1] = "(no fields)"; return end
    local seen = {}
    for _, f in ipairs(fs) do
        if budget.n <= 0 then break end
        local okn, name = pcall(function() return f:get_name() end)
        if okn and name and not seen[name] then
            seen[name] = true
            local okst, st = pcall(function() return f:is_static() end)
            if not (okst and st) then
                local lname = name:lower()
                if (not pattern) or lname:find(pattern) then
                    local v = nil
                    if obj then v = sf(obj, name) end
                    local okty, ft = pcall(function() return f:get_type() end)
                    local fty = "?"
                    if okty and ft then local o, fn = pcall(function() return ft:get_full_name() end); if o then fty = tostring(fn) end end
                    out[#out + 1] = string.format("%s : %s = %s", tostring(name), fty, valstr(v))
                    budget.n = budget.n - 1
                end
            end
        end
    end
end
local function dump_fields_depth(obj, maxdepth, out, budget)
    if not obj then return end
    dump_fields(obj, "self", 0, out, budget, maxdepth)
end
local function try_text(obj, label, out)
    if not obj then return end
    for _, mn in ipairs({"get_Text()", "get_text()", "get_String()", "get_Value()", "get_Message()"}) do
        local ok, v = pcall(obj.call, obj, mn)
        out[#out + 1] = label .. ":" .. mn .. " = " .. (ok and valstr(v) or "ERR")
    end
end

return function()
    local out = {}
    local budget = {n = 5000}
    leaf_seen = {}
    out[#out + 1] = "=== item probe v2 ==="
    local okg, gm = pcall(function() return sdk.get_managed_singleton('snow.gui.GuiManager') end)
    out[#out + 1] = "GuiManager = " .. valstr(okg and gm or nil)
    if not (okg and gm) then return table.concat(out, "\n") end
    local obj = sf(gm, 'guiHudItemActionSliderUIObject')
    out[#out + 1] = "guiHudItemActionSliderUIObject = " .. valstr(obj)
    if not obj then return table.concat(out, "\n") end
    local okc, hud = pcall(function() return obj:call('getComponent(System.Type)', sdk.typeof('snow.gui.GuiHud_ItemActionSlider')) end)
    out[#out + 1] = "component = " .. valstr(okc and hud or nil)
    if okc and hud then
        out[#out + 1] = "----- GuiHud_ItemActionSlider fields -----"
        dump_fields(hud, "GuiHud_ItemActionSlider", 0, out, budget, 2)
        local panel = sf(hud, '_ItemPanel')
        if panel then
            out[#out + 1] = "----- _ItemPanel fields -----"
            dump_fields(panel, "_ItemPanel", 0, out, budget, 1)
            local okp, comp = pcall(function() return panel:call('get_Component()') end)
            if okp and comp then
                local view = sc(comp, "get_View")
                if view then
                    local sz = sc(view, "get_ScreenSize")
                    out[#out + 1] = "view ScreenSize = " .. valstr(sz)
                    out[#out + 1] = "----- view tree -----"
                    walk(view, 0, out, budget)
                end
            end
        end
    end
    out[#out + 1] = "===== introspection v3 ====="
    dump_methods("snow.gui.GuiHud_ItemActionSlider", "GuiHud_ItemActionSlider", out, budget, "item")
    dump_methods("snow.gui.GuiHud_ItemActionSlider", "GuiHud_ItemActionSlider", out, budget, "slider")
    dump_methods("snow.gui.GuiHud_ItemActionSlider", "GuiHud_ItemActionSlider", out, budget, "update")
    dump_methods("snow.gui.GuiHud_ItemActionSlider", "GuiHud_ItemActionSlider", out, budget, "set")
    dump_methods("snow.gui.GuiHud_ItemActionSlider", "GuiHud_ItemActionSlider", out, budget, "get")
    local iconTd = sdk.find_type_definition("snow.gui.SnowGuiCommonBehavior.ItemIcon")
    if iconTd then
        out[#out + 1] = "--- ItemIcon fields ---"
        local okf, fs = pcall(function() return iconTd:get_fields() end)
        if okf and fs then for _, f in ipairs(fs) do local okn,n=pcall(function() return f:get_name() end); if okn then local okt, t = pcall(function() return f:get_type() end); out[#out+1] = tostring(n).." : "..(okt and t and t:get_full_name() or "?"); budget.n=budget.n-1 end end end
    end
    dump_methods("snow.gui.SnowGuiCommonBehavior.ItemIcon", "ItemIcon", out, budget, "item")
    dump_methods("snow.gui.SnowGuiCommonBehavior.ItemIcon", "ItemIcon", out, budget, "set")
    dump_methods("snow.gui.SnowGuiCommonBehavior.ItemIcon", "ItemIcon", out, budget, "update")
    dump_methods("snow.gui.SnowGuiCommonBehavior.ItemIcon", "ItemIcon", out, budget, "get")
    dump_methods("via.gui.Text", "via.gui.Text", out, budget, nil)
    dump_methods("via.gui.Texture", "via.gui.Texture", out, budget, nil)
    local dataMgr = sdk.get_managed_singleton("snow.data.DataManager")
    out[#out + 1] = "DataManager = " .. valstr(dataMgr)
    dump_fields_filtered("snow.data.DataManager", dataMgr, "DataManager", out, budget, "item")
    dump_fields_filtered("snow.data.DataManager", dataMgr, "DataManager", out, budget, "pouch")
    dump_methods("snow.data.DataManager", "DataManager", out, budget, "item")
    local ply = sdk.get_managed_singleton("snow.player.PlayerManager")
    out[#out + 1] = "PlayerManager = " .. valstr(ply)
    dump_fields_filtered("snow.player.PlayerManager", ply, "PlayerManager", out, budget, "item")
    dump_fields_filtered("snow.player.PlayerManager", ply, "PlayerManager", out, budget, "slider")
    dump_fields_filtered("snow.gui.GuiManager", gm, "GuiManager", out, budget, "item")
    dump_fields_filtered("snow.gui.GuiManager", gm, "GuiManager", out, budget, "slider")
    if okc and hud then
        try_text(sf(hud, "_ItemNameText"), "_ItemNameText", out)
        try_text(sf(hud, "_ItemNumText"), "_ItemNumText", out)
        try_text(sf(hud, "_ActionNameText"), "_ActionNameText", out)
    end
    return table.concat(out, "\n")
end
)lua"
