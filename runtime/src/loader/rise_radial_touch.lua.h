R"lua(
local function call(obj, method)
    if not obj then return nil end
    local ok, value = pcall(obj.call, obj, method)
    if ok then return value end
end
local function field(obj, name)
    if not obj then return nil end
    local ok, value = pcall(obj.get_field, obj, name)
    if ok then return value end
end
local function finite(value)
    return type(value) == 'number' and value == value and value > -32768 and value < 32768
end
return function()
    local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
    local hud = call(gui, 'get_refGuiQuestHudCustomShortCircle()')
    local panel = field(hud, '_CustomShortCirclePanel')
    if not call(hud, 'isOpen()') or not call(panel, 'get_ActualVisible()') then return nil end
    local option = sdk.get_managed_singleton('snow.gui.OptionManager')
    if call(option, 'getL1andAnalogPadROperationState()') ~= 0 then return nil end
    local mode = call(option, 'getOperationShortcutState()')
    if mode ~= 0 and mode ~= 1 then return nil end
    local center = call(field(hud, '_CustomShortCircleButton'), 'get_GlobalPosition()')
    local component = call(panel, 'get_Component()')
    local view = call(component, 'get_View()')
    local size = call(view, 'get_ScreenSize()')
    local width, height = field(size, 'w'), field(size, 'h')
    local x, y = center and center.x, center and center.y
    if not finite(width) or not finite(height) or width <= 0 or height <= 0
            or not finite(x) or not finite(y) or x < 0 or x > width or y < 0 or y > height then return nil end
    local items = field(hud, '_CustomShortCircleItem')
    local child = call(items, 'get_Child()')
    local rx, ry, count = 0, 0, 0
    local seen = {}
    for _ = 1, 32 do
        if not child then break end
        local address = child:get_address()
        if seen[address] then return nil end
        seen[address] = true
        local position = call(child, 'get_GlobalPosition()')
        if call(child, 'get_ActualVisible()') and position and finite(position.x) and finite(position.y) then
            local dx, dy = position.x - x, position.y - y
            if dx < 0 then dx = -dx end
            if dy < 0 then dy = -dy end
            if dx > rx then rx = dx end
            if dy > ry then ry = dy end
            count = count + 1
        end
        child = call(child, 'get_Next()')
    end
    if child or count < 4 or rx < 1 or ry < 1 or rx > width / 2 or ry > height / 2 then return nil end
    -- Include the icon plates around their measured centers.
    return x / width, y / height, rx * 1.25 / width, ry * 1.25 / height, mode, width / height
end
)lua"
