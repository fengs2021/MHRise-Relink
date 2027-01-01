R"lua(
local function call(obj, method, ...)
    if not obj then return nil end
    local ok, value = pcall(obj.call, obj, method, ...)
    if ok then return value end
end
local function field(obj, name)
    if not obj then return nil end
    local ok, value = pcall(obj.get_field, obj, name)
    if ok then return value end
end
local function open_behavior(behavior)
    if not behavior or not call(behavior, 'isOpen()') or call(behavior, 'get_pauseSelfUpdate()') then return false end
    local view = field(behavior, 'view_root')
    return view and call(view, 'get_ActualVisible()') or false
end
local function open_manager(manager)
    if not manager or not call(manager, 'isOpenFsmGUI()') or call(manager, 'get_pauseSelfUpdate()') then return false end
    if open_behavior(call(manager, 'getGuiFsmBehavior()')) then return true end
    local behaviors = field(manager, 'guiFsmBehaviorList')
    local count = call(behaviors, 'get_Count()') or 0
    if count <= 64 then
        for i = 0, count - 1 do
            if open_behavior(call(behaviors, 'get_Item(System.Int32)', i)) then return true end
        end
    end
    return false
end
local function open_menu(gui)
    local managers = field(gui, '_guiFsmManagerBehaviorList')
    local count = call(managers, 'get_Count()') or 0
    if count <= 96 then
        for i = 0, count - 1 do
            if open_manager(call(managers, 'get_Item(System.Int32)', i)) then return true end
        end
    end
    for _, name in ipairs({'title.GuiTitleMenuFsmManager', 'startmenu.GuiStartMenuFsmManager',
            'itembox.GuiItemBoxFsmManager', 'itemshop.GuiItemShopFsmManager'}) do
        if open_manager(sdk.get_managed_singleton('snow.gui.fsm.' .. name)) then return true end
    end
    return false
end
local function base_state()
    local manager = sdk.get_managed_singleton('snow.player.PlayerManager')
    local hunter = manager and manager:call('findMasterPlayer()')
    local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
    if not hunter then return 1 | 64 end
    if not gui then return 1 end
    local pouch = gui:call('get_refGuiItemPouchWindow()')
    if pouch and pouch:call('isOpen()') then return 16 end
    if gui:call('IsPlayerAllInputDisable()') or gui:call('isMenuFullOpen()') then return 1 end
    if open_menu(gui) then return 1 end
    if not hunter:call('isInput()') then return 0 end
    local game = sdk.get_managed_singleton('snow.SnowGameManager')
    local village = call(game, 'getStatus()') == 1 and 32 or 0
    if hunter:call('isWeaponOn()') then return (gui:call('isOpenHud()') and 2 or 0) | village end
    return (gui:call('isOpenHud()') and 6 or 4) | village
end
-- 武器类型 (snow.player.PlayerBase._playerWeaponType, 0..13) in bits 20..24 (index 1..14, 0 = none/town):
-- 0 GreatSword, 1 SlashAxe, 2 LongSword, 3 LightBowGun, 4 HeavyBowGun, 5 Hammer, 6 GunLance,
-- 7 Lance, 8 ShortSword, 9 DualBlade, 10 Horn, 11 ChargeAxe, 12 InsectGlaive, 13 Bow.
return function()
    local state = base_state()
    local manager = sdk.get_managed_singleton('snow.player.PlayerManager')
    local hunter = manager and manager:call('findMasterPlayer()')
    local t = hunter and hunter:get_field('_playerWeaponType')
    if type(t) == 'number' and t >= 0 and t <= 13 and t % 1 == 0 then state = state | ((t + 1) << 20) end
    return state
end
)lua"
