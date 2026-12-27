R"lua(
local armed, selected, tapX, tapY
local descriptors = {}
local common = 'snow.gui.SnowGuiCommonBehavior.'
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
local function isa(obj, name)
    return obj and obj:get_type_definition():is_a(name)
end
local function children(td)
    local name = td:get_full_name()
    if descriptors[name] then return descriptors[name] end
    local result, level = {}, td
    for _ = 1, 12 do
        if not level then break end
        for _, f in ipairs(level:get_fields()) do
            local ft = f:get_type()
            if not f:is_static() and not f:is_literal() and ft and not ft:is_enum()
                    and ft:get_full_name():sub(1, 9) == 'snow.gui.' then
                result[#result + 1] = f
            end
        end
        level = level:get_parent_type()
    end
    descriptors[name] = result -- Only TDB descriptors, never live objects.
    return result
end
local function resolve(x, y, pouchOnly, requireSelectionSync)
    local gui = sdk.get_managed_singleton('snow.gui.GuiManager')
    if not gui then return nil end
    local winner, ambiguous, top, visitedRoots = nil, false, -1, {}
    local pointType = sdk.find_type_definition('via.Point')
    local selectType = sdk.typeof('via.gui.SelectItem')
    local function root(manager, behavior, extra, allow)
        if not behavior or not call(behavior, 'isOpen()') or call(behavior, 'get_pauseSelfUpdate()') then return end
        local address = behavior:get_address()
        if visitedRoots[address] then return end
        visitedRoots[address] = true
        local view = field(behavior, 'view_root')
        if not view or not call(view, 'get_ActualVisible()') then return end
        local priority = call(view, 'get_Priority()')
        local size = call(view, 'get_ScreenSize()')
        local w, h = field(size, 'w'), field(size, 'h')
        if not priority or not w or not h or not (w > 0 and h > 0 and w < 32768 and h < 32768) then return end
        if priority > top then winner, ambiguous, top = nil, false, priority end
        if priority < top then return end
        if not allow then return end
        local point = ValueType.new(pointType)
        point:call('.ctor(System.Single,System.Single)', x * w, y * h)
        local function offer(list, cursor, controller, kind)
            if not list or not cursor or not call(list, 'get_ActualVisible()') then return end
            local item = call(list, 'getHitChild(via.Point,System.Type)', point, selectType)
            if not isa(item, 'via.gui.SelectItem') or not call(item, 'get_ActualVisible()')
                    or not call(item, 'get_CanSelect()') or not call(item, 'get_Enabled()')
                    or not call(item, 'get_CanDecide()') then return end
            local index = call(item, 'get_ListIndex()')
            local origin = kind == 'scroll' and call(cursor, 'get_scrollIndex()')
                or (call(cursor, 'getUseListFirstIndex()') or 0)
            local count = kind == 'scroll' and call(cursor, 'get_dispMax()') or call(cursor, 'getUseListItemNum()')
            local current = kind == 'box' and call(cursor, 'getListIndex()')
                or kind == 'scroll' and call(cursor, 'get_cursorIndex()') or call(cursor, 'getIndex()')
            if not index or not count or not current or not origin or index < 0 or index >= count or count > 4096
                    or (requireSelectionSync and call(list, 'get_SelectedIndex()') ~= current) then return end
            local id = address .. ':' .. list:get_address() .. ':' .. cursor:get_address() .. ':'
                .. item:get_address() .. ':' .. index .. ':' .. origin
            if winner and winner.id ~= id then ambiguous = true; return end
            winner = {id=id, list=list, cursor=cursor, controller=controller, kind=kind, index=index, origin=origin}
        end
        local seen, budget = {}, 192
        local function visit(obj, depth)
            if not obj or not sdk.is_managed_object(obj) or depth > 4 or budget <= 0 then return end
            local id = obj:get_address()
            if seen[id] then return end
            seen[id], budget = true, budget - 1
            if isa(obj, common .. 'MenuListCtrlBase') then
                offer(field(obj, '_scrL_List'), field(obj, '_Cursor'), obj, 'list')
                return
            end
            if isa(obj, common .. 'ScrollListCtrlBase') then
                offer(field(obj, '_scrL_List'), field(obj, '_Cursor'), obj, 'scroll')
                return
            end
            for _, f in ipairs(children(obj:get_type_definition())) do
                local ok, value = pcall(f.get_data, f, obj)
                if ok and value and sdk.is_managed_object(value) then
                    if value:get_type_definition():is_array() then
                        local n = call(value, 'get_size') or 0
                        if n <= 32 then for i = 0, n - 1 do visit(call(value, 'get_element', i), depth + 1) end end
                    else visit(value, depth + 1) end
                end
            end
        end
        visit(behavior, 0)
        local td = behavior:get_type_definition()
        if td:is_a('snow.gui.fsm.title.GuiTitleMenu') then
            offer(field(behavior, '_scrL_MenuList'), call(manager, 'get_TitleMenuCursor()'), nil, 'list')
        elseif td:is_a('snow.gui.fsm.startmenu.GuiStartMenu') and call(manager, 'get_IsStartMenuTopUpdate()') then
            offer(field(behavior, '_MenuList'), call(manager, 'getStartMenuCurrentCursor()'), nil, 'tab')
        elseif td:is_a('snow.gui.fsm.itemshop.GuiItemShop') then
            local facility = field(behavior, '_FacilityMenu')
            if call(facility, 'get_VisibleTopMenu()') then
                offer(field(facility, '_TopMenuList'), call(manager, 'get_TopMenuCursor()'), nil, 'list')
            end
            if call(facility, 'get_VisibleSubMenu()') then
                offer(field(facility, '_TopSubMenuList'), call(manager, 'get_TopSubMenuCursor()'), nil, 'list')
            end
            offer(field(field(behavior, '_BuyWindow'), '_ScrLItemList'), call(manager, 'get_BuyMenuListCursor()'), nil, 'list')
        elseif td:is_a('snow.gui.fsm.itembox.GuiItemBoxMenu') then
            local facility = field(behavior, '_FacilityMenu')
            if call(facility, 'get_VisibleTopMenu()') then
                offer(field(facility, '_TopMenuList'), call(manager, 'get_TopMenuCursor()'), nil, 'list')
            end
            offer(field(behavior, '_ScrLTopMenuList'), call(manager, 'get_TopMenuCursor()'), nil, 'list')
        end
        if extra then offer(field(behavior, '_ItemBoxItemListGrid'), extra, nil, 'box') end
        if td:is_a('snow.gui.GuiItemPouchWindow') then
            for _, name in ipairs({'_NormalItemListGrid', '_ExtraItemListGrid', '_BulletItemListGrid',
                    '_RegularItemListGrid', '_LunchItemListGrid', '_OtDogPouchItemListGrid'}) do
                local grid = field(behavior, name)
                if grid and call(grid, 'get_ActualVisible()') then
                    local item = call(grid, 'getHitChild(via.Point,System.Type)', point, selectType)
                    if isa(item, 'via.gui.SelectItem') and call(item, 'get_ActualVisible()')
                            and call(item, 'get_CanSelect()') and call(item, 'get_Enabled()')
                            and call(item, 'get_CanDecide()') then
                        local index, current = call(item, 'get_ListIndex()'), call(grid, 'get_CursorIndex()')
                        if index and current and index >= 0 and index < 4096
                                and (not requireSelectionSync or call(grid, 'get_SelectedIndex()') == current) then
                            local id = address .. ':' .. grid:get_address() .. ':' .. item:get_address() .. ':' .. index
                            if winner and winner.id ~= id then ambiguous = true
                            else winner = {id=id, list=grid, cursor=grid, kind='pouch', index=index} end
                        end
                    end
                end
            end
        end
    end
    local seenManagers = {}
    local function manager(m)
        if not m or seenManagers[m:get_address()] or not call(m, 'isOpenFsmGUI()') or call(m, 'get_pauseSelfUpdate()') then return end
        seenManagers[m:get_address()] = true
        root(m, call(m, 'getGuiFsmBehavior()'), nil, not pouchOnly)
        local behaviors = field(m, 'guiFsmBehaviorList')
        local count = call(behaviors, 'get_Count()') or 0
        if count <= 64 then for i = 0, count - 1 do root(m, call(behaviors, 'get_Item(System.Int32)', i), nil, not pouchOnly) end end
        if isa(m, 'snow.gui.fsm.itembox.GuiItemBoxFsmManager') then
            local enum = sdk.find_type_definition('snow.gui.fsm.itembox.GuiItemBoxFsmManager.ItemBoxActiveInventoryType')
            local box = enum and enum:get_field('ITEMBOX')
            if box and call(m, 'get_ActiveInventoryType()') == box:get_data(nil) then
                root(m, call(gui, 'get_refGuiItemBoxWindow()'), call(m, 'get_ItemMenuBoxCursor()'), not pouchOnly)
            end
        end
    end
    local managers = field(gui, '_guiFsmManagerBehaviorList')
    local count = call(managers, 'get_Count()') or 0
    if count <= 96 then for i = 0, count - 1 do manager(call(managers, 'get_Item(System.Int32)', i)) end end
    for _, name in ipairs({'title.GuiTitleMenuFsmManager', 'startmenu.GuiStartMenuFsmManager',
            'itembox.GuiItemBoxFsmManager', 'itemshop.GuiItemShopFsmManager'}) do
        manager(sdk.get_managed_singleton('snow.gui.fsm.' .. name))
    end
    root(gui, call(gui, 'get_refGuiItemPouchWindow()'), nil, pouchOnly)
    if not ambiguous then return winner end
end
local function menu(action, x, y)
    if action == 2 then armed, selected = nil, nil; return false end
    if action == 5 then armed, selected = nil, nil; return false end
    if action == 3 then
        local target = selected and resolve(tapX, tapY, false, true)
        local ok = target and target.id == selected and call(target.list, 'get_SelectedIndex()') == target.index
        armed, selected = nil, nil
        return ok or false
    end
    local target = resolve(x, y, false)
    if action == 0 then armed, selected = target and target.id, nil; return false end
    if action == 4 then
        armed, selected = nil, nil
        if target then
            if target.kind == 'scroll' then target.cursor:call('setIndex(System.Int32,System.Boolean)', target.index + target.origin, false)
            else target.cursor:call('setIndex(System.Int32)', target.index) end
            if target.controller then target.controller:call('updateDisp()') end
            target.list:call('setSelectedIndex(System.Int32,System.Boolean)', target.index, false)
        end
        return false
    end
    local same = target and target.id == armed
    armed, selected = nil, nil
    if not same then return false end
    if target.kind == 'scroll' then
        target.cursor:call('setIndex(System.Int32,System.Boolean)', target.index + target.origin, false)
    else target.cursor:call('setIndex(System.Int32)', target.index) end
    if target.controller then target.controller:call('updateDisp()') end
    target.list:call('setSelectedIndex(System.Int32,System.Boolean)', target.index, false)
    selected, tapX, tapY = target.id, x, y
    return true -- Confirmation is delayed and revalidates the live target; the game's FSM handles A.
end
local function makePouch()
    local armed, selected, tapX, tapY
    local function select(target)
        if not target then return false end
        target.cursor:call('setCursorIndex(System.Int32,System.Boolean)', target.index, false)
        target.cursor:call('setSelectedIndex(System.Int32,System.Boolean)', target.index, false)
        selected = target.id
        return true
    end
    return function(action, x, y)
        if action == 2 then armed, selected = nil, nil; return false end
        if action == 5 then
            local target = selected and resolve(tapX, tapY, true, true)
            local ok = target and target.id == selected and call(target.list, 'get_CursorIndex()') == target.index
                    and call(target.list, 'get_SelectedIndex()') == target.index
            armed, selected = nil, nil
            return ok or false
        end
        if action == 4 then armed, selected = nil, nil; return false end
        local target = resolve(x, y, true)
        if action == 0 then
            armed, selected = target and target.id, nil
            select(target)
            return false
        end
        if action == 1 then select(target); return false end
        if action == 3 then
            local same = target and target.id == armed and select(target)
            armed = nil
            if not same then selected = nil; return false end
            tapX, tapY = x, y
            return true
        end
        return false
    end
end
return {menu=menu, pouch=makePouch()}
)lua"
