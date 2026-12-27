R"lua(
local apply = create_hud_transform()
return function(dx, dy)
    local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
    local hud = gui and gui:call('get_refGuiHud_HunterWire()')
    return apply(hud and hud:get_field('root_HunterWire'), dx, dy)
end
)lua"
