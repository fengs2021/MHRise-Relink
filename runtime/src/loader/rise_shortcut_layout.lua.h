R"lua(
-- The item wheel (道具罗盘: the R-centred circular item selector shown around the item bar while L is held) follows
-- the item bar: its visible centre is placed on the centre of the item bar as recorded by the item part
-- (<data>/item_bar_pos.txt), so long-pressing the item bar shows the wheel right under the finger. HUD part 5's own
-- offset (dx, dy) is added on top.
local apply = create_hud_transform(true)
local function call(obj, method, ...)
    if not obj then return nil end
    local ok, v = pcall(obj.call, obj, method, ...)
    if ok then return v end
end
local function field(obj, name)
    if not obj then return nil end
    local ok, v = pcall(obj.get_field, obj, name)
    if ok then return v end
end
local function child(obj, name)
    local c, guard = call(obj, "get_Child"), 0
    while c and guard < 256 do
        if call(c, "get_Name") == name then return c end
        c = call(c, "get_Next")
        guard = guard + 1
    end
    return nil
end
local function find_deep(obj, name, depth)
    if not obj or depth > 6 then return nil end
    local c, guard = call(obj, "get_Child"), 0
    while c and guard < 512 do
        local n = call(c, "get_Name")
        if n == name then return c end
        local d = find_deep(c, name, depth + 1)
        if d then return d end
        c = call(c, "get_Next")
        guard = guard + 1
    end
    return nil
end
local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end
local dumped = nil
local function gui_view()
    local sm = sdk.get_native_singleton("via.SceneManager")
    local smt = sdk.find_type_definition("via.SceneManager")
    local scene = sm and smt and sdk.call_native_func(sm, smt, "get_CurrentScene")
    local comps = scene and scene:call("findComponents(System.Type)", sdk.typeof("via.gui.GUI"))
    if not comps then return nil end
    local found = nil
    local names = {}
    for _, g in ipairs(comps:get_elements()) do
        local go = call(g, "get_GameObject")
        local nm = tostring(call(go, "get_Name") or "")
        if nm:find("hud", 1, true) or nm:find("short", 1, true) or nm:find("wheel", 1, true) or nm:find("item", 1, true) then
            names[#names + 1] = nm
        end
        if nm == "hud_circleshortcut" then found = call(g, "get_View") end
    end
    if dumped == nil then
        dumped = true
        pcall(function() write_probe_file('hud_gui_names.txt', table.concat(names, "\n") .. "\n") end)
    end
    return found
end
-- bounding box of the visible leaves of the node, in canvas (global) coordinates; returns its centre
local function leaves_center(root)
    local box = { math.huge, math.huge, -math.huge, -math.huge, n = 0 }
    local function walk(node, depth)
        if not node or depth > 8 then return end
        if call(node, "get_Visible") == false then return end
        local ok, kind = pcall(function() return node:get_type_definition():get_full_name() end)
        local name = tostring(call(node, "get_Name") or "")
        if not ok or (kind ~= "via.gui.Panel" and kind ~= "via.gui.View") then
            local pos = call(node, "get_GlobalPosition")
            if pos and finite(pos.x) and finite(pos.y) then
                local size = call(node, "get_Size")
                local sc = call(node, "get_GlobalScale")
                local w = size and size.w or 0
                local h = size and size.h or 0
                local sx = sc and sc.x or 1
                local sy = sc and sc.y or 1
                if finite(w) and finite(h) and finite(sx) and finite(sy) and w > 0 and h > 0 then
                    local cp = tonumber(call(node, "get_ControlPoint")) or 0
                    local x0 = pos.x - (cp % 4) * 0.5 * w * sx
                    local y0 = pos.y - math.floor(cp / 4) * 0.5 * h * sy
                    local x1, y1 = x0 + w * sx, y0 + h * sy
                    box[1] = math.min(box[1], x0, x1); box[2] = math.min(box[2], y0, y1)
                    box[3] = math.max(box[3], x0, x1); box[4] = math.max(box[4], y0, y1)
                    box.n = box.n + 1
                end
            end
        end
        local c, guard = call(node, "get_Child"), 0
        while c and guard < 128 do
            walk(c, depth + 1)
            c = call(c, "get_Next")
            guard = guard + 1
        end
    end
    walk(root, 0)
    if box.n < 1 then return nil end
    return (box[1] + box[3]) * 0.5, (box[2] + box[4]) * 0.5, box[3] - box[1], box[4] - box[2]
end
local view, panel, baseCx, baseCy, scanAge, ticks, errTicks = nil, nil, nil, nil, 0, 0, 0
local function find_target()
    scanAge = scanAge + 1
    if panel and scanAge < 120 then return view, panel end
    scanAge = 0
    local v = gui_view()
    if not v then view, panel = nil, nil; return nil end
    view = v
    local p = child(v, 'pnl_Customshortcut')
    if not p then p = find_deep(v, 'pnl_Customshortcut', 0) end
    panel = p or v
    return view, panel
end
return function(dx, dy)
    local ok, res = pcall(function()
        local m = item_bar_measured
        if not m then return false end
        local v, p = find_target()
        if not v or not p then return false end
        if baseCx == nil then
            local cx, cy, bw, bh = leaves_center(p)
            if not cx then return false end
            baseCx, baseCy = cx, cy
            pcall(function()
                write_probe_file('wheel_tree.txt', string.format(
                    "node=hud_circleshortcut panel=pnl_Customshortcut base=(%.1f,%.1f) box=%.0fx%.0f canvas=%.0fx%.0f\n",
                    cx, cy, bw, bh, m.w, m.h))
            end)
        end
        local icx, icy = (m.x0 + m.x1) * 0.5, (m.y0 + m.y1) * 0.5
        local ox = (icx - baseCx) / m.w + dx
        local oy = (icy - baseCy) / m.h + dy
        local active = apply(p, ox, oy, v)
        ticks = ticks + 1
        if ticks <= 2 or ticks % 120 == 0 then
            pcall(function()
                write_probe_file('item_follow.txt', string.format(
                    "wheel node=hud_circleshortcut base=(%.1f,%.1f) item=(%.1f,%.1f) canvas=%.0fx%.0f off=%.4f,%.4f\n",
                    baseCx, baseCy, icx, icy, m.w, m.h, ox, oy))
            end)
        end
        return active
    end)
    if ok then return res end
    errTicks = errTicks + 1
    if errTicks == 1 or errTicks % 600 == 0 then
        pcall(function() write_probe_file('item_follow.txt', "wheel script error: " .. tostring(res) .. "\n") end)
    end
    return false
end
)lua"
