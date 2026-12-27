R"lua(
local apply = create_hud_transform(true)
return function(dx, dy)
    local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
    local hud = gui and gui:call('get_refGuiHud_WeaponTechniqueMySet()')
    local panel = hud and hud:get_field('pnl_WeaponTechniqueMyset')
    local component = panel and panel:call('get_Component()')
    -- Move the dedicated View once; moving its children too separates nested HUD parts.
    return apply(component and component:call('get_View()'), dx, dy)
end
)lua"
