R"lua(
local apply = create_hud_transform(true)
local function call(obj, method)
    if not obj then return nil end
    local ok, v = pcall(obj.call, obj, method)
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
    return apply(target, dx, dy, view)
end
)lua"
