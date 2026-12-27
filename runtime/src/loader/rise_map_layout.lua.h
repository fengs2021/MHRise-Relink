R"lua(
local active = false
local function finite(v) return type(v) == 'number' and v == v and v > -1e30 and v < 1e30 end
local function basis(parent)
    if not parent then return 1, 0, 0, 1 end
    local matrix = parent:call('get_WorldMatrix()')
    if not matrix then return end
    local a, b = matrix[0], matrix[1]
    if not a or not b or not finite(a.x) or not finite(a.y) or not finite(b.x) or not finite(b.y) then return end
    return a.x, a.y, b.x, b.y
end
return function(x, y)
    if not finite(x) or not finite(y) or x < 0 or x > 1 or y < 0 or y > 1 then return active end
    local ui = sdk.get_managed_singleton('snow.gui.QuestUIManager')
    local map = ui and ui:get_field('refMapBehavior')
    local view = map and map:get_field('_view')
    -- The normal minimap hides its background; its geometry still anchors the map View.
    local frame = map and (map:get_field('MapBack') or map:get_field('MapBackHyakuryu'))
    if not view or not frame then return active end
    local position = view:call('get_Position()')
    local screen = view:call('get_ScreenSize()')
    local pivot = frame:call('get_GlobalPosition()')
    local size = frame:call('get_Size()')
    local anchor = frame:call('get_ControlPoint()')
    if not position or not screen or not pivot or not size or not finite(position.x) or not finite(position.y) or
            not finite(position.z) or not finite(pivot.x) or not finite(pivot.y) or not finite(anchor) or
            anchor % 1 ~= 0 or anchor < 0 or anchor > 10 or anchor % 4 > 2 then return active end
    local width, height = screen:get_field('w'), screen:get_field('h')
    local w, h = size:get_field('w'), size:get_field('h')
    if not finite(width) or not finite(height) or width <= 0 or height <= 0 or width > 32768 or height > 32768 or
            not finite(w) or not finite(h) or w <= 0 or h <= 0 or w > 32768 or h > 32768 then return active end
    local ax, ay, bx, by = basis(frame:call('get_Parent()'))
    local vx, vy, wx, wy = basis(view:call('get_Parent()'))
    if not ax or not vx then return active end
    local determinant = vx * wy - vy * wx
    if not finite(determinant) or (determinant > -1e-8 and determinant < 1e-8) then return active end
    -- Rect Position is its control point; align the background center, then move its View once.
    -- shortcut: local Rect rotation is not applied; include it when supporting rotated map GUI resources.
    local halfX, halfY = (1 - anchor % 4) * w / 2, (1 - anchor // 4) * h / 2
    local dx = x * width - pivot.x - ax * halfX - bx * halfY
    local dy = y * height - pivot.y - ay * halfX - by * halfY
    local nextX = position.x + (dx * wy - dy * wx) / determinant
    local nextY = position.y + (dy * vx - dx * vy) / determinant
    if not finite(nextX) or not finite(nextY) then return active end
    if dx > 0.01 or dx < -0.01 or dy > 0.01 or dy < -0.01 then
        view:call('set_Position(via.vec3)', Vector3f.new(nextX, nextY, position.z))
    end
    active = true
    return true
end
)lua"
