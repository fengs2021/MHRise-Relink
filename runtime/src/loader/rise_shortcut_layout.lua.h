R"lua(
-- The shortcut wheel (快捷栏, shown while L is held) follows the item bar: its visible centre is placed on the
-- centre of the item bar as recorded by the item part (item_bar_measured / <data>/item_bar_pos.txt), so a long
-- press on the item bar opens the wheel right under the finger. HUD part 5's own offset (dx, dy) is added on top.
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
-- Wheel panel position minus the wheel's visible centre, measured on screen (panel 1070/715, centre 959/714.6).
local ANCHOR_X, ANCHOR_Y = 111, 0.4
local homeX, homeY, wroteX, wroteY, ticks = nil, nil, nil, nil, 0
return function(dx, dy)
    local ok, result = pcall(function()
        local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
        local hud = gui and call(gui, 'get_refGuiQuestHudCustomShortCircle()')
        local panel = hud and field(hud, '_CustomShortPalette')
        local comp = panel and call(panel, 'get_Component()')
        local view = comp and call(comp, 'get_View()')
        local m = item_bar_measured
        if not panel or not view or not m then return false end
        local size = call(view, 'get_ScreenSize')
        local w, h = size and field(size, 'w'), size and field(size, 'h')
        if not w or not h or w <= 0 or h <= 0 then return false end
        local pos = call(panel, 'get_Position()')
        if not pos then return false end
        if homeX == nil then homeX, homeY = pos.x, pos.y end
        -- did the game put the panel back where it wants it since we last wrote?
        local overwritten = wroteX ~= nil and (math.abs(pos.x - wroteX) > 0.5 or math.abs(pos.y - wroteY) > 0.5)
        local icx, icy = (m.x0 + m.x1) * 0.5, (m.y0 + m.y1) * 0.5
        local tdx = (icx + ANCHOR_X - homeX) / w + dx
        local tdy = (icy + ANCHOR_Y - homeY) / h + dy
        apply(panel, tdx, tdy, view)
        wroteX, wroteY = homeX + tdx * w, homeY + tdy * h
        ticks = ticks + 1
        if ticks <= 3 or ticks % 60 == 0 or overwritten then
            pcall(function()
                write_probe_file('item_follow.txt', string.format(
                    "item centre=(%.1f,%.1f) canvas=%.0fx%.0f wheel home=(%.1f,%.1f) now=(%.1f,%.1f) wrote=(%.1f,%.1f) overwritten=%s\n",
                    icx, icy, w, h, homeX, homeY, pos.x, pos.y, wroteX, wroteY, tostring(overwritten)))
            end)
        end
        return true
    end)
    if ok then return result end
    return false
end
)lua"
