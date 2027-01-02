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
-- Item slider centre (canvas 1770/972) minus the wheel's own centre (canvas ~975/718).
local SHIFT_X, SHIFT_Y = 795, 254
local itemNode, itemAge = nil, 0
local baseX, baseY, reported = nil, nil, false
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
        if baseX == nil then baseX, baseY = pos.x, pos.y end
        local tx = baseX + ip.x + SHIFT_X + dx * w
        local ty = baseY + ip.y + SHIFT_Y + dy * h
        if math.abs(pos.x - tx) > 0.01 or math.abs(pos.y - ty) > 0.01 then
            panel:call('set_Position(via.vec3)', Vector3f.new(tx, ty, pos.z))
        end
        if not reported then
            reported = true
            pcall(function()
                write_probe_file('item_follow.txt', string.format(
                    "wheel base=(%.1f,%.1f) item=(%.1f,%.1f) canvas=%.0fx%.0f target=(%.1f,%.1f) applied=(%.1f,%.1f)\n",
                    baseX, baseY, ip.x, ip.y, w, h, tx, ty, pos.x, pos.y))
            end)
        end
        return true
    end)
    if ok then return result end
    return false
end
)lua"
