R"lua(
-- The shortcut wheel (快捷栏, shown while L is held) follows the item bar: the wheel's centre is placed on the item
-- slider's centre, so a long press on the item bar shows the wheel right under the finger (WYSIWYG). HUD part 5's
-- own offset (dx, dy) is added on top, so it can still be nudged from the settings.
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
        if call(c, "get_Name") == name then return c end
        local d = find_deep(c, name, depth + 1)
        if d then return d end
        c = call(c, "get_Next")
        guard = guard + 1
    end
    return nil
end
-- The item slider's centre in canvas units with no HUD offset (the five icons sit at 1660/1705/1770/1835/1880, y 972;
-- checked against screenshots at two different HUD offsets).
local ITEM_CX, ITEM_CY = 1770, 972
-- Wheel panel position minus the wheel's visible centre, measured on screen (wheel panel 1070/715, centre 953/713).
local ANCHOR_X, ANCHOR_Y = 117, 1.6
local itemNode, itemAge = nil, 0
local reported = false
local function item_slider(gui)
    itemAge = itemAge + 1
    if itemNode and itemAge < 120 then return itemNode end
    itemNode, itemAge = nil, 0
    local obj = field(gui, 'guiHudItemActionSliderUIObject')
    local hud = obj and call(obj, 'getComponent(System.Type)', sdk.typeof('snow.gui.GuiHud_ItemActionSlider'))
    local panel = hud and field(hud, '_ItemPanel')
    local comp = panel and call(panel, 'get_Component()')
    local view = comp and call(comp, 'get_View()')
    if not view then return nil end
    itemNode = child(view, 'pnl_ItemSlider') or find_deep(view, 'pnl_ItemSlider', 0)
    return itemNode
end
-- The wheel's visible centre from its own children (global positions): the bounding box of the first-level
-- children that sit near the panel. Returns nil when that looks wrong, and the measured constant is used instead.
local function wheel_anchor(view, pos)
    local minX, maxX, minY, maxY, n = nil, nil, nil, nil, 0
    local c, guard = call(view, "get_Child"), 0
    while c and guard < 64 do
        local p = call(c, "get_Position")
        if p and math.abs(p.x - pos.x) < 900 and math.abs(p.y - pos.y) < 500 then
            minX = minX and math.min(minX, p.x) or p.x
            maxX = maxX and math.max(maxX, p.x) or p.x
            minY = minY and math.min(minY, p.y) or p.y
            maxY = maxY and math.max(maxY, p.y) or p.y
            n = n + 1
        end
        c = call(c, "get_Next")
        guard = guard + 1
    end
    if n < 3 or not minX then return nil end
    local w, h = maxX - minX, maxY - minY
    if w < 250 or w > 1200 or h < 60 or h > 600 then return nil end
    return pos.x - (minX + maxX) * 0.5, pos.y - (minY + maxY) * 0.5, n, w, h
end
return function(dx, dy)
    local ok, result = pcall(function()
        local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
        if not gui then return false end
        local hud = call(gui, 'get_refGuiQuestHudCustomShortCircle()')
        local panel = hud and field(hud, '_CustomShortPalette')
        local comp = panel and call(panel, 'get_Component()')
        local view = comp and call(comp, 'get_View()')
        local node = item_slider(gui)
        if not panel or not view or not node then return false end
        local ip = call(node, 'get_Position()')
        local size = call(view, 'get_ScreenSize()')
        if not ip or not size then return false end
        local w, h = field(size, 'w'), field(size, 'h')
        if not w or not h or w <= 0 or h <= 0 then return false end
        local pos = call(panel, 'get_Position()')
        if not pos then return false end
        local ax, ay, n, bw, bh = wheel_anchor(view, pos)
        if not ax then ax, ay = ANCHOR_X, ANCHOR_Y end
        local tx = ITEM_CX + ip.x + ax + dx * w
        local ty = ITEM_CY + ip.y + ay + dy * h
        if math.abs(pos.x - tx) > 0.01 or math.abs(pos.y - ty) > 0.01 then
            panel:call('set_Position(via.vec3)', Vector3f.new(tx, ty, pos.z))
        end
        if not reported then
            reported = true
            local after = call(panel, 'get_Position') or pos
            pcall(function()
                write_probe_file('item_follow.txt', string.format(
                    "item node=(%.1f,%.1f) canvas=%.0fx%.0f wheel before=(%.1f,%.1f) target=(%.1f,%.1f) after=(%.1f,%.1f) anchor=(%.1f,%.1f) children=%s box=%s\n",
                    ip.x, ip.y, w, h, pos.x, pos.y, tx, ty, after.x, after.y, ax, ay,
                    n and tostring(n) or "const", (bw and bw > 0) and string.format("%.0fx%.0f", bw, bh) or "const"))
            end)
        end
        return true
    end)
    if ok then return result end
    return false
end
)lua"
