R"lua(
return function(lockPosition)
    local owner, scaleOwner, baseX, baseY, lastX, lastY, lastDx, lastDy
    local function finite(v) return v ~= nil and v == v and v > -1e30 and v < 1e30 end
    return function(target, dx, dy, screenView)
        if not finite(dx) or not finite(dy) then return owner ~= nil end
        if not target then return false end
        if owner == nil and dx == 0 and dy == 0 then return false end
        screenView = screenView or target
        local address, sizeAddress = target:get_address(), screenView:get_address()
        local position = target:call('get_Position()')
        local size = screenView:call('get_ScreenSize()')
        if not position or not size or not finite(position.x) or not finite(position.y) or not finite(position.z) then
            return owner ~= nil
        end
        local width, height = size:get_field('w'), size:get_field('h')
        if not finite(width) or not finite(height) or width <= 0 or height <= 0 or width > 32768 or height > 32768 then
            return owner ~= nil
        end
        if owner ~= address or scaleOwner ~= sizeAddress or lastX == nil then
            if lockPosition and lastX ~= nil then
                baseX, baseY = lastX - lastDx * width, lastY - lastDy * height
            else
                baseX, baseY = position.x, position.y
            end
        elseif not lockPosition and
                (position.x - lastX > 0.01 or lastX - position.x > 0.01 or position.y - lastY > 0.01 or lastY - position.y > 0.01) then
            baseX, baseY = position.x, position.y
        end
        owner, scaleOwner = address, sizeAddress
        local x, y = baseX + dx * width, baseY + dy * height
        if position.x ~= x or position.y ~= y then
            target:call('set_Position(via.vec3)', Vector3f.new(x, y, position.z))
        end
        lastX, lastY, lastDx, lastDy = x, y, dx, dy
        if dx == 0 and dy == 0 then owner, scaleOwner = nil, nil; return false end
        return true
    end
end
)lua"
