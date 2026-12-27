R"lua(
local function sample()
    local manager = sdk.get_managed_singleton('snow.player.PlayerManager')
    local hunter = manager and manager:call('findMasterPlayer()')
    if not hunter then return 0 end
    local option = sdk.get_managed_singleton('snow.gui.OptionManager')
    local dash = option and option:call('getDashOperationState()')
    -- L3-only does not enable a shoulder-key dash; retain the game's selection.
    if dash ~= 1 and dash ~= 2 then return 0 end
    local input = hunter:call('get_RefPlayerInput()')
    local mask = input and input:call('getCommandButtonDash()')
    if type(mask) ~= 'number' or mask < 0 or mask > 0xffffffff or mask % 1 ~= 0 then return 0 end
    -- Only a unique, verified R/ZR shoulder (optionally with L3) is accepted.
    if mask & ~0x1c00 ~= 0 then return 0 end
    local shoulder = mask & 0xc00
    if shoulder == 0x400 then return 128 end
    if shoulder == 0x800 then return 256 end
    return 0
end
return function()
    local ok, mode = pcall(sample)
    return ok and mode or 0
end
)lua"
