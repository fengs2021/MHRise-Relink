#pragma once
// Built-in Lua probes written into <cfgDir>/reframework/autorun at runtime start.
static const char kBuiltinItemBarProbeLua[] = R"RPLUA(
-- Observe the rendered HUD and publish its item bar position to the Android touch layer.
do
  local dataDir = os.getenv("NIER_DATA")
  local privateDir = os.getenv("NIER_INTERNO")
  if dataDir and dataDir ~= "" and privateDir and privateDir ~= "" then
    local output = privateDir .. "/item_touch_bounds.txt"
    local candidates, sceneKey = {}, nil
    local lastDiscover, lastWrite = -math.huge, -math.huge
    local lastText, selectedKey, lastError, lastStatus
    local frame = 0
    local canvasW, canvasH
    local DISCOVER_SECONDS, HEARTBEAT_SECONDS = 0.5, 0.5

    local function status(value)
      if value ~= lastStatus then
        print("[ItemBarSwipe] " .. value)
        lastStatus = value
      end
    end

    -- Android exposes a monotonic wall clock here. os.clock() measures process CPU
    -- time, which can advance much faster than real time in this runtime.
    local function now()
      local file = io.open("/proc/uptime", "r")
      if file then
        local value = file:read("*n")
        file:close()
        if type(value) == "number" then return value end
      end
      return os.time()
    end

    local function call(object, method, ...)
      if not object then return nil end
      local arguments = {...}
      local ok, value = pcall(function() return object:call(method, table.unpack(arguments)) end)
      if ok then return value end
    end

    local function finite(value)
      return type(value) == "number" and value == value and math.abs(value) < math.huge
    end

    local function publish(text, timestamp, force)
      if not force and text == lastText and timestamp - lastWrite < HEARTBEAT_SECONDS then return end
      local file = io.open(output .. ".tmp", "w")
      if not file then status("cannot open bounds file"); return end
      local written = file:write(text)
      local closed = file:close()
      if written and closed and os.rename(output .. ".tmp", output) then
        lastText, lastWrite = text, timestamp
      else
        status("cannot publish bounds file")
      end
    end

    -- Mirror nnsdk::ini and game_window::chosen_shape. The native game window is
    -- configured once at launch, so retain this snapshot during the script's life.
    local settings = {}
    local config = io.open(dataDir .. "/mhr.ini", "r")
    if config then
      for line in config:lines() do
        if not line:match("^%s*[#;%[]") then
          local key, value = line:match("^%s*([^=]-)%s*=%s*(.-)%s*$")
          if key then settings[key] = value end
        end
      end
      config:close()
    end
    local function enabled(key)
      local value = settings[key]
      if value ~= nil then
        local number = tonumber(value) or tonumber(value:match("^[+-]?%d+%.?%d*"))
        return value == "on" or value == "true" or value == "yes" or (number ~= nil and number ~= 0)
      end
      local file = io.open(dataDir .. "/" .. key, "r")
      if file then file:close(); return true end
      return false
    end
    local shape = 16 / 9
    local stretch = false
    if not enabled("no_native_aspect") and not enabled("hud_stretch") then
      if enabled("aspect_4_3") then shape = 4 / 3
      elseif enabled("aspect_16_10") then shape = 16 / 10
      elseif enabled("aspect_21_9") then shape = 21 / 9
      elseif enabled("aspect_stretch") then stretch = true end
    end
    local function setCanvas(ratio)
      canvasW = math.max(1920, 1080 * ratio)
      canvasH = math.max(1080, 1920 / ratio)
    end
    if not stretch then setCanvas(shape) end

    -- Verified hud_layout.cpp lookup and descendant bounds algorithm.
    local function child(object, name)
      local node, guard = call(object, "get_Child"), 0
      while node and guard < 256 do
        if call(node, "get_Name") == name then return node end
        node, guard = call(node, "get_Next"), guard + 1
      end
    end

    local function currentScene()
      local manager = sdk.get_native_singleton("via.SceneManager")
      local definition = sdk.find_type_definition("via.SceneManager")
      return manager and definition and sdk.call_native_func(manager, definition, "get_CurrentScene")
    end

    local function discover(scene, timestamp)
      candidates = {}
      lastDiscover = timestamp
      local components = call(scene, "findComponents(System.Type)", sdk.typeof("via.gui.GUI"))
      if not components then return end
      for _, gui in ipairs(components:get_elements()) do
        local object = call(gui, "get_GameObject")
        if call(object, "get_Name") == "hud_itemactionslider" then
          local view = call(gui, "get_View")
          local panel = child(view, "pnl_ItemActionSlider")
          local key = panel and call(panel, "get_address")
          if panel and key then
            candidates[#candidates + 1] = {gui = gui, object = object, view = view, panel = panel, key = key}
          end
        end
      end
    end

    local function seeThrough(object)
      local scale = call(object, "get_ColorScale")
      if scale and scale.w ~= nil and scale.w <= 0.01 then return true end
      local color = call(object, "get_Color")
      local ok, alpha = pcall(function() return color.a end)
      return ok and type(alpha) == "number" and alpha == 0
    end

    local function bounds(object, depth, box)
      if depth > 8 or call(object, "get_Visible") == false then return end
      local ok, kind = pcall(function() return object:get_type_definition():get_full_name() end)
      local position = (not ok or (kind ~= "via.gui.Panel" and kind ~= "via.gui.View"))
        and call(object, "get_GlobalPosition")
      if position and not seeThrough(object) then
        local size, scale = call(object, "get_Size"), call(object, "get_GlobalScale")
        local width, height = size and size.w or 0, size and size.h or 0
        local sx, sy = scale and scale.x or 1, scale and scale.y or 1
        local controlPoint = tonumber(call(object, "get_ControlPoint")) or 0
        if finite(position.x) and finite(position.y) and finite(width) and finite(height)
          and finite(sx) and finite(sy) and width > 0 and height > 0 then
          local x0 = position.x - (controlPoint % 4) * 0.5 * width * sx
          local y0 = position.y - math.floor(controlPoint / 4) * 0.5 * height * sy
          local x1, y1 = x0 + width * sx, y0 + height * sy
          box[1], box[2] = math.min(box[1], x0, x1), math.min(box[2], y0, y1)
          box[3], box[4] = math.max(box[3], x0, x1), math.max(box[4], y0, y1)
          box.pictures = true
        end
      end
      local node, guard = call(object, "get_Child"), 0
      while node and guard < 128 do
        bounds(node, depth + 1, box)
        node, guard = call(node, "get_Next"), guard + 1
      end
    end

    local function menuOpen()
      local gui = sdk.get_managed_singleton("snow.gui.GuiManager")
      return call(gui, "IsPlayerAllInputDisable") == true
        or call(gui, "isPlayerAllInputDisable") == true
        or call(gui, "isMenuFullOpen") == true or call(gui, "IsMenuFullOpen") == true
    end

    local function report(timestamp)
      if not canvasW then status("waiting for canvas size"); publish("none\n", timestamp); return end
      if menuOpen() then status("menu open"); publish("none\n", timestamp); return end
      local best, bestKey, bestArea
      for _, entry in ipairs(candidates) do
        if call(entry.gui, "get_Enabled") and call(entry.view, "get_Visible")
          and call(entry.panel, "get_Visible") ~= false then
          local box = {math.huge, math.huge, -math.huge, -math.huge}
          bounds(entry.panel, 0, box)
          if box.pictures then
            -- Ignore entirely off-canvas candidates and clip partially hidden edges.
            box[1], box[2] = math.max(0, box[1]), math.max(0, box[2])
            box[3], box[4] = math.min(canvasW, box[3]), math.min(canvasH, box[4])
            local area = (box[3] - box[1]) * (box[4] - box[2])
            if box[3] > box[1] and box[4] > box[2]
              and (not best or entry.key == selectedKey or (bestKey ~= selectedKey and area > bestArea)) then
              best, bestKey, bestArea = box, entry.key, area
            end
          end
        end
      end
      selectedKey = bestKey
      if best then
        local line = string.format("v1 %.1f %.1f %.1f %.1f %.1f %.1f\n",
          best[1], best[2], best[3], best[4], canvasW, canvasH)
        if not lastText or lastText:sub(1, 2) ~= "v1" then status("HUD found: " .. line:gsub("\n$", "")) end
        publish(line, timestamp)
      else
        status(#candidates > 0 and "item HUD hidden or empty" or "item HUD panel not found")
        publish("none\n", timestamp)
      end
    end

    local function sample(timestamp)
      if stretch and not canvasW and imgui and imgui.get_display_size then
        local ok, size = pcall(imgui.get_display_size)
        if ok and size and finite(size.x) and finite(size.y) and size.x > 0 and size.y > 0 then
          setCanvas(math.max(size.x, size.y) / math.min(size.x, size.y))
        end
      end
      local scene = currentScene()
      if not scene then
        candidates, sceneKey, selectedKey = {}, nil, nil
        status("waiting for gameplay scene")
        publish("none\n", timestamp)
        return
      end
      local key = call(scene, "get_address")
      if key ~= sceneKey or timestamp - lastDiscover >= DISCOVER_SECONDS then
        if key ~= sceneKey then selectedKey = nil end
        sceneKey = key
        discover(scene, timestamp)
      end
      report(timestamp)
    end

    publish("none\n", now(), true)
    re.on_frame(function()
      frame = frame + 1
      if frame % 4 ~= 1 then return end
      local timestamp = now()
      local ok, reason = pcall(sample, timestamp)
      if ok then
        lastError = nil
      else
        if reason ~= lastError then print("[ItemBarSwipe] probe: " .. tostring(reason)); lastError = reason end
        candidates, sceneKey, selectedKey = {}, nil, nil
        publish("none\n", timestamp)
      end
    end)
    re.on_script_reset(function()
      candidates, sceneKey, selectedKey = {}, nil, nil
      publish("none\n", now(), true)
    end)
  end
end
)RPLUA";
static const char kBuiltinItemBarTreeLua[] = R"RPLUA(-- MHRise item-bar GUI tree dump: writes <private>/item_bar_tree.txt so the slot widgets (item ids, icons, text)
-- can be identified. Safe: every game call is wrapped in pcall.
do
  local privateDir = os.getenv("NIER_INTERNO")
  if not privateDir or privateDir == "" then return end
  local outPath = privateDir .. "/item_bar_tree.txt"
  local function call(obj, method, ...)
    if not obj then return nil end
    local ok, v = pcall(obj.call, obj, method, ...)
    if ok then return v end
  end
  local function child(object, name)
    local node, guard = call(object, "get_Child"), 0
    while node and guard < 256 do
      if call(node, "get_Name") == name then return node end
      node, guard = call(node, "get_Next"), guard + 1
    end
  end
  local function typeName(o)
    local ok, n = pcall(function() return o:get_type_definition():get_full_name() end)
    return ok and tostring(n) or "?"
  end
  local function safe(o, m)
    local ok, v = pcall(function() return call(o, m) end)
    if not ok or v == nil then return "nil" end
    if type(v) == "table" or type(v) == "userdata" then
      local x = pcall(function() return v.x end); local w = pcall(function() return v.w end)
      if x and w then return string.format("(%.1f,%.1f %.1fx%.1f)", tonumber(select(2,pcall(function() return v.x end))) or 0, tonumber(select(2,pcall(function() return v.y end))) or 0, tonumber(select(2,pcall(function() return v.w end))) or 0, tonumber(select(2,pcall(function() return v.h end))) or 0) end
    end
    return tostring(v)
  end
  local lines = {}
  local function walk(o, depth)
    if not o or depth > 7 then return end
    local name = tostring(call(o, "get_Name") or "?")
    lines[#lines+1] = string.format("%s%s [%s] vis=%s pos=%s size=%s text=%s str=%s sprite=%s tex=%s item=%s icon=%s",
      string.rep("  ", depth), name, typeName(o), safe(o,"get_Visible"), safe(o,"get_GlobalPosition"), safe(o,"get_Size"),
      safe(o,"get_Text"), safe(o,"get_String"), safe(o,"get_SpriteName"), safe(o,"get_TextureName"),
      safe(o,"get_ItemId"), safe(o,"get_IconName"))
    local n, guard = call(o, "get_Child"), 0
    while n and guard < 128 do walk(n, depth + 1); n, guard = call(n, "get_Next"), guard + 1 end
  end
  local last = -math.huge
  re.on_frame(function()
    local now = os.time()
    if now - last < 1 then return end
    last = now
    local manager = sdk.get_native_singleton("via.SceneManager")
    local def = sdk.find_type_definition("via.SceneManager")
    local scene = manager and def and sdk.call_native_func(manager, def, "get_CurrentScene")
    if not scene then return end
    local comps = call(scene, "findComponents(System.Type)", sdk.typeof("via.gui.GUI"))
    if not comps then return end
    for _, gui in ipairs(comps:get_elements()) do
      local obj = call(gui, "get_GameObject")
      if call(obj, "get_Name") == "hud_itemactionslider" then
        local view = call(gui, "get_View")
        local panel = view and child(view, "pnl_ItemActionSlider")
        lines = {}
        if panel then walk(panel, 0) else lines[1] = "pnl_ItemActionSlider not found; view=" .. tostring(view) .. " gui=" .. typeName(gui) end
        local f = io.open(outPath, "w")
        if f then f:write(table.concat(lines, "\n"), "\n"); f:close() end
        return
      end
    end
  end)
end
)RPLUA";
