R"lua(
local apply = create_hud_transform(true)
local function call(obj, method, ...)
    if not obj then return nil end
    local ok, v = pcall(obj.call, obj, method, ...)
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
-- recursive search (up to 6 levels) so the target is found whether the view root is the slider panel itself
-- or its parent: pnl_ItemSlider sits under pnl_ItemActionSlider.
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

-- ---- The item bar's position as the game draws it: read from the GUI, never assumed ----
-- The visible leaves of the item half (the five icons, the frame, the name). Their global positions and sizes
-- give the bar's rect in the HUD canvas; it is recorded in <data>/item_bar_pos.txt and the touch layer goes by
-- that record (editor box, drag, tap area). HUD part 5's wheel follows it.
local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end
local function see_through(obj)
    local scale = call(obj, "get_ColorScale")
    if scale and scale.w ~= nil and scale.w <= 0.01 then return true end
    local color = call(obj, "get_Color")
    local ok, alpha = pcall(function() return color.a end)
    return ok and type(alpha) == "number" and alpha == 0
end
local WANT = { tex_ItemIcon = true, tex_ItemFrame = true, txt_ItemName = true }
local function collect(node, depth, box, any)
    if not node or depth > 8 then return end
    if call(node, "get_Visible") == false then return end
    local ok, kind = pcall(function() return node:get_type_definition():get_full_name() end)
    local name = tostring(call(node, "get_Name") or "")
    if (not ok or (kind ~= "via.gui.Panel" and kind ~= "via.gui.View")) and (any or WANT[name]) then
        local position = call(node, "get_GlobalPosition")
        if position and not see_through(node) then
            local size, scale = call(node, "get_Size"), call(node, "get_GlobalScale")
            local w, h = size and size.w or 0, size and size.h or 0
            local sx, sy = scale and scale.x or 1, scale and scale.y or 1
            local cp = tonumber(call(node, "get_ControlPoint")) or 0
            if finite(position.x) and finite(position.y) and finite(w) and finite(h)
                    and finite(sx) and finite(sy) and w > 0 and h > 0 then
                local x0 = position.x - (cp % 4) * 0.5 * w * sx
                local y0 = position.y - math.floor(cp / 4) * 0.5 * h * sy
                local x1, y1 = x0 + w * sx, y0 + h * sy
                box[1] = math.min(box[1], x0, x1)
                box[2] = math.min(box[2], y0, y1)
                box[3] = math.max(box[3], x0, x1)
                box[4] = math.max(box[4], y0, y1)
                box.n = box.n + 1
            end
        end
    end
    local c, guard = call(node, "get_Child"), 0
    while c and guard < 128 do
        collect(c, depth + 1, box, any)
        c = call(c, "get_Next")
        guard = guard + 1
    end
end
local ticks = 0
local function measure(view, node, dx, dy)
    ticks = ticks + 1
    if ticks ~= 1 and ticks % 15 ~= 0 then return end   -- about four times a second
    local size = call(view, "get_ScreenSize")
    local cw, ch = size and size.w, size and size.h
    if not (cw and ch and cw > 0 and ch > 0) then return end
    local box = { math.huge, math.huge, -math.huge, -math.huge, n = 0 }
    collect(node, 0, box, false)
    if box.n < 3 then
        box = { math.huge, math.huge, -math.huge, -math.huge, n = 0 }
        collect(node, 0, box, true)
    end
    if box.n < 1 then return end
    local x0, y0 = math.max(0, box[1] - 10), math.max(0, box[2] - 10)
    local x1, y1 = math.min(cw, box[3] + 10), math.min(ch, box[4] + 10)
    item_bar_measured = { x0 = x0, y0 = y0, x1 = x1, y1 = y1, w = cw, h = ch }
    -- rewritten every time (also when nothing moved): the file's age tells the touch layer the HUD is being drawn
    pcall(function()
        write_probe_file("item_bar_pos.txt", string.format("v1 %.1f %.1f %.1f %.1f %.0f %.0f %.5f %.5f\n",
            x0, y0, x1, y1, cw, ch, dx, dy))
    end)
end

-- HUD part 'items' moves only the right half (pnl_ItemSlider: the item / potion bar). The left half
-- (pnl_ActionSlider: riding / action slots) stays where the game put it.
return function(dx, dy)
    local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
    local object = gui and gui:get_field('guiHudItemActionSliderUIObject')
    local hud = object and object:call('getComponent(System.Type)', sdk.typeof('snow.gui.GuiHud_ItemActionSlider'))
    local panel = hud and hud:get_field('_ItemPanel')
    local component = panel and panel:call('get_Component()')
    local view = component and component:call('get_View()')
    if not view then return false end
    local target = child(view, 'pnl_ItemSlider') or find_deep(view, 'pnl_ItemSlider', 0)
    if not target then return apply(view, dx, dy) end
    local active = apply(target, dx, dy, view)
    pcall(measure, view, target, dx, dy)   -- after the move, so the record includes this offset
    return active
end
)lua"
