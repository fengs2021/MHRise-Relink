R"lua(
-- Quick quest (test helper, like MHGU-XX-Relink's MHGU_QUICKHUNT): when <data>/mhr.ini has quick_quest=1 (the
-- Settings -> Other -> Debug "自动进任务（测试）" switch), accept the first available quest and depart as soon as the
-- game is in a town. The title/menu part is done by the shell (it presses A until the Village state bit appears).
-- The sequence mirrors kmy0/AutoQuest's post-quest routine (LobbyFacilityUIManager QuestCounter -> create session
-- action -> pick the first select window entry -> wait for the counter to succeed -> requestGoQuest).
local st = 0   -- 0 idle, 1 counter opened, 2 start/decide, 3 wait complete, 4 wait close, 5 depart, 9 done
local action = nil
local errTicks = 0
local lastLog = ''
local function log(text)
    if text == lastLog then return end
    lastLog = text
    pcall(function() write_probe_file('quick_quest.log', text .. "\n") end)
end
local function call(o, m, ...)
    if not o then return nil end
    local ok, v = pcall(o.call, o, m, ...)
    if ok then return v end
    return nil
end
local function field(o, n)
    if not o then return nil end
    local ok, v = pcall(o.get_field, o, n)
    if ok then return v end
    return nil
end
local function setfield(o, n, v)
    if not o then return false end
    return pcall(o.call, o, 'set_field', n, v)
end
local function sing(n) return sdk.get_managed_singleton(n) end
local function enum(t, f)
    local ok, v = pcall(function()
        local td = sdk.find_type_definition(t)
        local fd = td and td:get_field(f)
        return fd and fd:get_data()
    end)
    if ok then return v end
    return nil
end
local function drive()
    if not action then return end
    local rc = field(action, '_RoutineCtrl')
    if rc and call(rc, 'isExecute') then call(rc, 'execute') end
end

return function()
    if not quick_quest_on() then return end
    if st == 9 then return end
    local ok, err = pcall(function()
        local gui = sing('snow.gui.GuiManager')
        local qm = sing('snow.QuestManager')
        if not gui or not qm then return end
        if st == 0 then
            if call(qm, 'isActiveQuest') then st = 9; log('quest already active, quick quest done'); return end
            if not call(gui, 'IsCanInvokeQuestBoard') then return end
            local fac = sing('snow.LobbyFacilityUIManager')
            if not fac then return end
            local scene = enum('snow.LobbyFacilityUIManager.SceneId', 'QuestCounter')
            if scene == nil then error('SceneId.QuestCounter enum not found') end
            call(fac, 'activateOnly', scene)
            log('opened quest counter')
            st = 1
        elseif st == 1 then
            local qc = sing('snow.gui.fsm.questcounter.GuiQuestCounterFsmManager')
            if not qc then return end
            if not action then
                action = sdk.create_instance('snow.gui.fsm.questcounter.GuiQuestCounterFsmCreateQuestSessionAction')
                if not action then error('create session action failed') end
            end
            local bt = call(qc, 'get_refQuestCounterBehaviorTree')
            local arg = sdk.create_instance('via.behaviortree.ActionArg')
            if not bt or not arg then return end
            call(arg, 'setOwnerComponentPtr', call(bt, 'get_address'))
            call(action, 'start', arg)
            st = 2
            log('started create-session action')
        elseif st == 2 then
            drive()
            if call(gui, 'isOpenYNInfo') then st = 3; log('YN info -> wait complete'); return end
            local sel = nil
            if call(gui, 'isOpenServantSelectInfoWindow') then
                local save = call(qm, 'get_SaveData')
                setfield(save, '_IsServantSelectCheck', false)
                sel = call(gui, 'get_refGuiServantSelectInfoWindow') or call(gui, 'get_refGuiCommonSelectWindow')
            elseif call(gui, 'isOpenSelectInfo') then
                sel = call(gui, 'get_refGuiCommonSelectWindow')
            end
            if sel then
                local sc = field(sel, '_ScrollListCtrl')
                local cursor = sc and field(sc, '_Cursor')
                local decide = enum('snow.gui.GuiCommonSelectWindow.Result', 'Decide')
                if sc and cursor and decide ~= nil then
                    setfield(sc, '_result', decide)
                    call(cursor, 'set_index', 0)
                    st = 3
                    log('picked first quest -> wait complete')
                end
            end
        elseif st == 3 then
            drive()
            local qc = sing('snow.gui.fsm.questcounter.GuiQuestCounterFsmManager')
            if qc then
                local succ = enum('snow.gui.SnowGuiCommonUtility.BaseBranchValue', 'SUCCESS')
                if succ ~= nil and call(qc, 'get_BaseBranchValue') == succ then
                    call(gui, 'set_IsActivateQuestCounterFromQuestBoard', false)
                    local fac = sing('snow.LobbyFacilityUIManager')
                    if fac then call(fac, 'deactivateOnly', enum('snow.LobbyFacilityUIManager.SceneId', 'QuestCounter')) end
                    st = 4
                    log('quest accepted, closing counter')
                end
            else
                st = 5
            end
        elseif st == 4 then
            if not sing('snow.gui.fsm.questcounter.GuiQuestCounterFsmManager') then st = 5; log('counter closed') end
        elseif st == 5 then
            if call(qm, 'isActiveQuest') then
                local flow = call(gui, 'get_refQuestStartFlowHandler')
                if flow then
                    call(flow, 'requestGoQuest', true)
                    st = 9
                    log('depart requested')
                end
            end
        end
    end)
    if not ok then
        errTicks = errTicks + 1
        if errTicks == 1 or errTicks % 300 == 0 then log('error: ' .. tostring(err)) end
    end
end
)lua"
