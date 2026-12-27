R"lua(
local function sample()
    local manager = sdk.get_managed_singleton('snow.player.PlayerManager')
    local hunter = manager and manager:call('findMasterPlayer()')
    if not hunter then return 0 end
    local weapon = hunter:get_field('_playerWeaponType')
    if type(weapon) ~= 'number' or weapon < 0 or weapon > 13 or weapon % 1 ~= 0 then return 0 end
    local drawn = hunter:call('isWeaponOn()')
    if drawn ~= true and drawn ~= false then return 0 end
    local input = hunter:call('get_RefPlayerInput()')
    if not input then return 0 end
    if drawn and (weapon == 3 or weapon == 4 or weapon == 13) then
        local portable = input:call('IsActiveOperationTypeChange()')
        if portable == false then
            local button = input:call('getPadButtonR1()')
            if button == 0x400 then return 32768 end
            if button == 0x800 then return 65536 end
            return 0
        end
        if portable ~= true then return 0 end
    end
    -- The final game getter includes the left-shoulder swap and input-type exceptions.
    local button = input:call('getCommandButtonZL()')
    if button == 0x100 then return 8192 end
    if button == 0x200 then return 16384 end
    return 0
end
return function()
    local ok, state = pcall(sample)
    return ok and state or 0
end
)lua"
