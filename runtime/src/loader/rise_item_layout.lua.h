R"lua(
local apply = create_hud_transform(true)
return function(dx, dy)
    local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
    local object = gui and gui:get_field('guiHudItemActionSliderUIObject')
    local hud = object and object:call('getComponent(System.Type)', sdk.typeof('snow.gui.GuiHud_ItemActionSlider'))
    local panel = hud and hud:get_field('_ItemPanel')
    local component = panel and panel:call('get_Component()')
    return apply(component and component:call('get_View()'), dx, dy)
end
)lua"
