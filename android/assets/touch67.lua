local PARTS = {
    {"hp", {"hud"}, "pnl_Hud/pnl_Gauge"},
    {"name", {"hud"}, "pnl_Hud/pnl_PlayerName"},
    {"party", {"hud"}, "pnl_Hud/scrL_BuddyName"},
    {"clock", {"hud"}, "pnl_Hud/pnl_Timer"},
    {"sharpness", {"hud_Sharpness"}, "pnl_Sharpness"},
    {"minimap", {"hud_mapwindow_*"}, ""},
    {"shortcuts", {"hud_circleshortcut"}, "pnl_Customshortcut"},
    {"buffs", {"hud_LevelBuff"}, "pnl_LevelBuffList"},
    {"weapon_gauge", {"*Gauge", "hud_Ham"}, ""},
    {"frost", {"hud_Frost_MR"}, "pnl_Frost_MR"},
}
local found = {}    -- {part id, gui, view, panel, key} for each part's panel in the scene now
local states = {}   -- by the panel's address: the game's position and scale, and what was written over them
local frame = 0
local bases = {}    -- each part's last box measured with the game's transforms up to date (see report)

local function call(obj, method, ...)
    local args = {...}
    local ok, v = pcall(function() return obj:call(method, table.unpack(args)) end)
    if ok then return v end
    return nil
end

local function matches(name, patterns)
    for _, p in ipairs(patterns) do
        if p == name then return true end
        if p:sub(-1) == "*" and name:sub(1, #p - 1) == p:sub(1, -2) then return true end
        if p:sub(1, 1) == "*" and #name >= #p - 1 and name:sub(-(#p - 1)) == p:sub(2) then return true end
    end
    return false
end

local function child(obj, name)
    local c, guard = obj and call(obj, "get_Child"), 0
    while c and guard < 256 do
        if call(c, "get_Name") == name then return c end
        c = call(c, "get_Next")
        guard = guard + 1
    end
    return nil
end

local function discover()
    found = {}
    local sm = sdk.get_native_singleton("via.SceneManager")
    local smt = sdk.find_type_definition("via.SceneManager")
    local scene = sm and smt and sdk.call_native_func(sm, smt, "get_CurrentScene")
    local comps = scene and scene:call("findComponents(System.Type)", sdk.typeof("via.gui.GUI"))
    if not comps then return end
    for _, gui in ipairs(comps:get_elements()) do
        local go = call(gui, "get_GameObject")
        local name = go and call(go, "get_Name")
        if type(name) == "string" then
            for _, part in ipairs(PARTS) do
                if matches(name, part[2]) then
                    local view = call(gui, "get_View")
                    local panel = view
                    if part[3] ~= "" then
                        for step in part[3]:gmatch("[^/]+") do panel = child(panel, step) end
                    end
                    local key = panel and call(panel, "get_address")
                    if panel and key then
                        found[#found + 1] = {id = part[1], gui = gui, view = view, panel = panel, key = key}
                    end
                end
            end
        end
    end
end

local function differs(a, b) return math.abs(a - b) > 0.01 end

-- The part's place over the game's: the game's own position and scale kept apart from what's written over them
local function apply(e, p)
    local st = states[e.key]
    if not p and not st then return end
    local pos = call(e.panel, "get_Position")
    if not pos then return end
    if not p then  -- (back to the game's place)
        if st then
            if st.wx and not differs(pos.x, st.wx) and not differs(pos.y, st.wy) then
                pcall(function() e.panel:call("set_Position", Vector3f.new(st.bx, st.by, pos.z)) end)
            end
            local sc = st.wsx and call(e.panel, "get_Scale")
            if sc and not differs(sc.x, st.wsx) and not differs(sc.y, st.wsy) then
                pcall(function() e.panel:call("set_Scale", Vector3f.new(st.bsx, st.bsy, sc.z)) end)
            end
            states[e.key] = nil
        end
        return
    end
    if not st then
        st = {}
        states[e.key] = st
    end
    if not st.wx or differs(pos.x, st.wx) or differs(pos.y, st.wy) then st.bx, st.by = pos.x, pos.y end
    local tx, ty = st.bx + p[1], st.by + p[2]
    if differs(pos.x, tx) or differs(pos.y, ty) then
        pcall(function() e.panel:call("set_Position", Vector3f.new(tx, ty, pos.z)) end)
        st.changed = frame
    end
    st.wx, st.wy = tx, ty
    if p[3] ~= 100 or p[4] ~= 100 or st.wsx then
        local sc = call(e.panel, "get_Scale")
        if sc then
            if not st.wsx or differs(sc.x, st.wsx) or differs(sc.y, st.wsy) then st.bsx, st.bsy = sc.x, sc.y end
            local kx, ky = st.bsx * p[3] / 100, st.bsy * p[4] / 100
            if differs(sc.x, kx) or differs(sc.y, ky) then
                pcall(function() e.panel:call("set_Scale", Vector3f.new(kx, ky, sc.z)) end)
                st.changed = frame
            end
            st.wsx, st.wsy = kx, ky
        end
    end
end

-- What a panel shows: the boxes of its visible pictures and texts (each placed by its control point, via.gui.ControlPoint:
-- left/centre/right in the low two bits, top/centre/bottom above them), in the canvas. The panels themselves are left
-- out: they're only frames for what's in them, often far bigger (the HP gauge's ran to the screen's left edge), and so
-- is what's see-through.
local function type_name(obj)
    local ok, v = pcall(function() return obj:get_type_definition():get_full_name() end)
    return ok and v or nil
end

local function see_through(obj)
    local cs = call(obj, "get_ColorScale")
    if cs and cs.w ~= nil and cs.w <= 0.01 then return true end
    local c = call(obj, "get_Color")
    local ok, a = pcall(function() return c.a end)
    return ok and type(a) == "number" and a == 0
end

local function bounds(obj, depth, box)
    if depth > 8 or call(obj, "get_Visible") == false then return end
    local kind = type_name(obj)
    local gp = kind ~= "via.gui.Panel" and kind ~= "via.gui.View" and call(obj, "get_GlobalPosition")
    if gp and not see_through(obj) then
        local size = call(obj, "get_Size")
        local w, h = size and size.w or 0, size and size.h or 0
        local gs = call(obj, "get_GlobalScale")
        local sx, sy = gs and gs.x or 1, gs and gs.y or 1
        local cp = tonumber(call(obj, "get_ControlPoint")) or 0
        local x0 = gp.x - (cp % 4) * 0.5 * w * sx
        local y0 = gp.y - math.floor(cp / 4) * 0.5 * h * sy
        local x1, y1 = x0 + w * sx, y0 + h * sy
        if w > 0 and h > 0 then
            box[1], box[2] = math.min(box[1], x0), math.min(box[2], y0)
            box[3], box[4] = math.max(box[3], x1), math.max(box[4], y1)
            box.pictures = true
        end
    end
    local c, guard = call(obj, "get_Child"), 0
    while c and guard < 128 do
        bounds(c, depth + 1, box)
        c = call(c, "get_Next")
        guard = guard + 1
    end
end

-- Use the actual controllers: the target camera and the quest text are separate HUDs.
local function field(o,n)
    local f=o:get_type_definition():get_field(n)
    return f and f:get_data(o)
end
local function entries(scene,cls,fn)
    local list=scene:call("findComponents(System.Type)",sdk.typeof("snow.gui."..cls))
    for _,o in ipairs(list:get_elements()) do pcall(fn,o) end
end
local function add(id,panel)
    local key=panel and call(panel,"get_address")
    if not key then return end
    for _,e in ipairs(found) do if e.key==key then return e end end
    local e={id=id,panel=panel,key=key}
    found[#found+1]=e
    return e
end
local function children(p)
    local out={}
    local c=call(p,"get_Child")
    while c and #out<12 do
        out[#out+1]=c
        c=call(c,"get_Next")
    end
    return out
end
local function targets(o)
    local list=field(o,"_tgCameraUIIconList")
    if not list then return end
    local items=children(list)
    for i=1,3 do
        if #items~=1 or type_name(items[1])~="via.gui.Panel" then break end
        local sub=children(items[1])
        if #sub<2 or #sub>4 then break end
        local a,b=call(sub[1],"get_Position"),call(sub[2],"get_Position")
        if not a or not b or math.abs(a.x-b.x)<55 then break end
        items=sub
    end
    for i=1,math.min(#items,4) do
        local e=add("monster",items[i])
        if e then e.slot=i end
    end
    add("button",field(o,"_tgCameraIconButtonPanel"))
end
local function visible(e)
    return (not e.gui or call(e.gui,"get_Enabled")~=false)
       and (not e.view or call(e.view,"get_Visible")~=false)
       and call(e.panel,"get_Visible")~=false
end
local function measure(e)
    local box={math.huge,math.huge,-math.huge,-math.huge}
    bounds(e.panel,0,box)
    if box.pictures then return (box[1]+box[3])/2,(box[2]+box[4])/2,box[3]-box[1],box[4]-box[2] end
end
-- As with the monster icons, measure the visible artwork and correct the residual.
-- Track the vertical axis separately: a slide-in along X must never add the Y delta twice.
local function restore(e)
    local t=e.track
    if not t or not t.last then return end
    local p=call(e.panel,"get_Position")
    if p and math.abs(p.y-t.last)<12 then
        call(e.panel,"set_Position",Vector3f.new(p.x,t.base,p.z))
    end
    t.last=nil
end
local function follow(e)
    local t=e.track or {due=frame}
    e.track=t
    if t.disabled then return end
    if not visible(e) then
        restore(e)
        t.delta=nil
        return
    end
    local p=call(e.panel,"get_Position")
    if not p then return end
    local rebuilt=t.last and math.abs(p.y-t.last)>math.abs(p.y-t.base)
    if frame>=t.due then
        t.due=frame+5
        local ok,x,y,w,h=pcall(measure,e)
        local valid=ok and x and y>=0 and y<=1080 and
          x>1000 and x<2130 and w>=20 and w<=850 and h>=12 and h<=210
        if not valid then
            if t.last then restore(e); t.disabled=true end
            return
        end
        local goal=(e.single and 188 or (e.slot==1 and 150 or 235))
        local dy=goal-y
        if math.abs(dy)>4 then
            -- On a reset the measured box may already be back at the native anchor.
            local nextY=(rebuilt and 0 or t.delta or 0)+dy
            if nextY < -730 or nextY>90 then
                restore(e); t.disabled=true; return
            end
            t.delta=nextY
        end
    end
    if not t.delta then return end
    if not t.last then t.base=p.y
    elseif rebuilt then
        -- The engine rebuilt the local position from its unmodified animation.
        t.base=p.y
    end
    local y=t.base+t.delta
    if differs(p.y,y) then call(e.panel,"set_Position",Vector3f.new(p.x,y,p.z)) end
    t.last=y
end

-- Only move live acquisition rows. The same pool is also used for chat and quest notices.
local chat, active = nil, {}
local pickups = {[4]=true,[5]=true,[12]=true,Item=true,AutoMixItem=true,NewItem=true}
local function itemRow(row, nextRows)
    local info=row:get_field("info")
    local kind=info and info:get_field("type")
    if kind and type(kind)~="number" and type(kind)~="string" then kind=kind:get_field("value__") end
    if not pickups[kind] then return end
    local panel=row:get_field("pnl_ChatInfoPanel")
    local key=panel and call(panel,"get_address")
    if key and nextRows.count<2 and call(panel,"get_Visible")~=false then
        nextRows.count=nextRows.count+1
        nextRows[key]={panel=panel,key=key,slot=nextRows.count,track=active[key] and active[key].track}
    end
end
local function noticeTick()
    if not chat then return end
    local list=chat:get_field("GuiChatInfoList")
    if not list then return end
    local count=call(list,"get_Count") or list:get_field("_size")
    if type(count)~="number" or count<0 or count>64 then return end
    if count==0 and not next(active) then return end
    local nextRows={count=0}
    local array
    for i=0,count-1 do
        local row=call(list,"get_Item",i)
        if not row then
            array=array or list:get_field("_items"):get_elements()
            row=array[i+1]
        end
        if row then pcall(itemRow,row,nextRows) end
    end
    local single=nextRows.count==1
    nextRows.count=nil
    for _,e in pairs(nextRows) do e.single=single end
    for key,e in pairs(active) do
        if not nextRows[key] then
            pcall(restore,e)
            states[key]=nil
        end
    end
    active=nextRows
    for _,e in pairs(active) do pcall(follow,e) end
end

local function bind()
    local sm=sdk.get_native_singleton("via.SceneManager")
    local scene=sdk.call_native_func(sm,sdk.find_type_definition("via.SceneManager"),"get_CurrentScene")
    pcall(entries,scene,"GuiQuestHudMapWindow",function(o)
        add("minimap",field(o,"_view"))
    end)
    chat=nil
    pcall(entries,scene,"GuiChatInfoWindow",function(o) chat=o end)
    if not chat then
        local ok,gm=pcall(sdk.get_managed_singleton,"snow.gui.GuiManager")
        chat=ok and gm and call(gm,"get_refGuiChatInfoWindow")
    end
    pcall(entries,scene,"GuiQuestHudCustomShortCircle",function(o)
        local palette=field(o,"_CustomShortPalette")
        local pe=add("palette",palette)
        local p=field(o,"_CustomShortCirclePanel")
        local e=add("circle",p)
        if e and e.id=="circle" then
            e.center=field(o,"_CustomShortCircleButton")
            for _,v in ipairs(found) do if v.id=="shortcuts" then v.split=true; if pe then pe.root=v.key end end end
        end
    end)
    pcall(entries,scene,"GuiHud_TgCamera",targets)
end
local function icons(e)
    if not visible(e) then return end
    if frame%12==5 then
        local x,y,w,h=measure(e)
        if x and w>20 and w<205 and h<230 and x>0 and x<2100 then
            local wantX,wantY=460,219+96*(e.slot-1)
            local dx,dy=wantX-x,wantY-y
            if math.abs(dx)>5 or math.abs(dy)>5 then
                local old=e.place or {0,0}
                local nx,ny=old[1]+dx,old[2]+dy
                if nx>=-1560 and nx<=80 and ny>=-100 and ny<530 then
                    e.place={nx,ny,100,100}
                end
            end
        end
    end
    if e.place then apply(e,e.place) end
end
-- The Android overlay exports physical centers and radii in HUD canvas units.
-- Baseline anchors measured on the 1920x1080 game canvas, before moving its parent.
local layout={x=240,y=-289,px=-715,py=491,wheel=1.74,pad=1,cx=960,cy=716}
local previous
local function readGeometry()
    local raw=fs.read("shortcut_geometry.txt")
    if not raw or raw==previous then return end
    local a={}
    for word in raw:gmatch("%S+") do
        local n=tonumber(word)
        if not n or not (math.abs(n)<20000) then return end
        a[#a+1]=n
    end
    if #a~=9 or a[1]~=1 then return end
    local _,w,h,lx,ly,r,dx,dy,p=table.unpack(a)
    if w<1900 or h<1070 or r<=0 or p<=0 then return end
    local function clamp(v,limit) return math.min(limit,math.max(0,v)) end
    local cx,cy=w/2,h-364
    local x,y=clamp(lx,w)-(cx+258),clamp(ly,h)-(cy+193)
    layout={x=x,y=y,px=clamp(dx,w)-cx-x,py=clamp(dy,h)-cy-y,
            wheel=1.74*r/259.2,pad=p/140.4,cx=cx,cy=cy}
    previous=raw
end
local function wheel(e)
    local l=layout
    if e.id=="shortcuts" and e.split then
        apply(e,{l.x,l.y,100,100})
        return
    end
    local palette=e.id=="palette"
    local k=palette and l.pad or l.wheel
    if not e.pivot then
        local g=call(e.panel,"get_GlobalPosition")
        local c=e.center and call(e.center,"get_GlobalPosition")
        local x,y=0,0
        if palette and g then
            local root=e.root and states[e.root]
            local ax,ay=l.cx,l.cy
            if root and root.wx and root.changed and frame-root.changed>2 then
                ax,ay=ax+root.wx-root.bx,ay+root.wy-root.by
            end
            if math.abs(g.x-ax)<420 and math.abs(g.y-ay)<220 then x,y=g.x-ax,g.y-ay end
        elseif g and c and math.abs(g.x-c.x)<500 and math.abs(g.y-c.y)<500 then
            x,y=g.x-c.x,g.y-c.y
        elseif g and e.id=="shortcuts" then
            x,y=g.x-(l.cx+258),g.y-(l.cy+193)
        end
        e.pivot={x,y}
    end
    local x,y=0,0
    if palette then x,y=l.px,l.py
    elseif e.id=="shortcuts" then x,y=l.x,l.y end
    apply(e,{x+(k-1)*e.pivot[1],y+(k-1)*e.pivot[2],100*k,100*k})
end
-- Keep the original GUI transforms. 0=normal, 1=hidden, 2=zoom in QuestMapState.
local zoom,seq,release=false,0,false
local manager,window,checkUntil=nil,nil,0
local function enforce(m)
    if not m or not (zoom or release) then return end
    local state=m:get_field("QuestMapState")
    if state~=0 and state~=2 then return end
    local target=zoom and 2 or 0
    if state~=target then m:set_field("QuestMapState",target) end
    release=false
end
local function updateState()
    local m=manager or sdk.get_managed_singleton("snow.gui.QuestUIManager")
    enforce(m)
end
local function managerHook(name)
    local t=sdk.find_type_definition("snow.gui.QuestUIManager")
    sdk.hook(t:get_method(name),function(args)
        if zoom or release then manager=sdk.to_managed_object(args[2]) end
    end,function(r)
        if zoom or release then pcall(updateState) end
        return r
    end)
end
local function windowHook(name)
    local t=sdk.find_type_definition("snow.gui.GuiQuestHudMapWindow")
    sdk.hook(t:get_method(name),function(args)
        if zoom or release or frame<checkUntil then
            window=sdk.to_managed_object(args[2])
            pcall(updateState)
        end
    end,function(r)
        if zoom or release then pcall(updateState) end
        return r
    end)
end
local function optionHook()
    local t=sdk.find_type_definition("snow.gui.OptionManager")
    sdk.hook(t:get_method("getHudMapTypeState"),function() end,function(r)
        if zoom and (sdk.to_int64(r) & 0xffffffff)==0 then return sdk.to_ptr(1) end
        return r
    end)
end
local function install(fn,arg)
    local ok,why=pcall(fn,arg)
    if not ok then log.info("[map614] "..tostring(why)) end
end
install(managerHook,"update")
install(managerHook,"lateUpdate")
install(windowHook,"lateUpdate")
install(windowHook,"updateInput")
install(optionHook)
local lastAck=""
local function mapTap()
    local n=tonumber(fs.read("ab62_tap614.json"))
    if not n then return end
    if n~=seq then
        seq=n
        checkUntil=frame+150
        release=zoom and n%2==0
        zoom=n%2==1
    end
    if zoom or release then pcall(updateState) end
    if seq==0 or frame>=checkUntil then return end
    local status="OK"
    local ok,actual=pcall(function()
        local w=window or (manager and manager:get_field("refMapBehavior"))
        return w and w:get_field("oldQuestMapState")
    end)
    if ok and actual==(zoom and 2 or 0) then status="MATCH" end
    local ack=tostring(seq)..":"..status
    if ack~=lastAck then fs.write("ab62_ack614.txt",ack); lastAck=ack end
end

local function tick(e)
    -- Child of the translated shortcut HUD. Move its D-pad only, in 1080p canvas units.
    if e.id=="minimap" then return
    elseif e.id=="palette" then wheel(e)
    elseif e.id=="shortcuts" or e.id=="circle" then wheel(e)
    elseif e.id=="party" then apply(e,{1570,-190,100,100})
    elseif e.id=="monster" then icons(e)
    elseif e.id=="button" then apply(e,{-1350,50,100,100})
    else apply(e,{410,0,100,100}) end
end
re.on_pre_application_entry("BeginRendering",function()
    frame=frame+1
    if frame%8==1 then pcall(readGeometry) end
    if frame%4==0 then pcall(mapTap) end
    manager,window=nil,nil
    if frame%60==1 then
        local prev={}
        for _,e in ipairs(found) do prev[e.key]=e end
        pcall(discover)
        pcall(bind)
        local keep={}
        for _,e in ipairs(found) do
            local old=prev[e.key]
            if old and old.id==e.id then e.place=old.place; e.track=old.track; e.pivot=old.pivot end
            keep[e.key]=states[e.key]
        end
        for key in pairs(active) do keep[key]=states[key] end
        states=keep
    end
    for _,e in ipairs(found) do pcall(tick,e) end
    pcall(noticeTick)
end)
