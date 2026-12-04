-- The user's own presets: a staged scene (actors, lights, the camera of the current shot) or the
-- camera move of the current shot, saved under a name and used again anywhere.
-- They are kept on this computer (resource KVP), not in the project and not on the server.
-- A saved scene has the shape of the ready-made ones in shared/scenes.lua, so placing it is the
-- same code (Cine.Presets.ApplyScene finds it through CineScene).
Cine.UserPresets = {}
local UP = Cine.UserPresets
local M = CineMath
local S = CineSchema

CineUserScenes = {}     -- read by CineScene(id)
local moves = {}        -- { { id, name, dur, keys = { { t, hold, off, rot, fov, ease, interp, bez } }, shake } }
local loaded = false

local function num(v, lo, hi, def) return S.Num(v, lo, hi, def) end
local function xy(v) return type(v) == 'table' and { num(v[1], -500.0, 500.0, 0.0), num(v[2], -500.0, 500.0, 0.0) } or { 0.0, 0.0 } end
local function xyz(v)
    return type(v) == 'table' and { num(v[1], -500.0, 500.0, 0.0), num(v[2], -500.0, 500.0, 0.0), num(v[3], -500.0, 500.0, 0.0) } or { 0.0, 0.0, 0.0 }
end
local function rot3(v)
    return type(v) == 'table' and { num(v[1], -89.0, 89.0, 0.0), num(v[2], -180.0, 180.0, 0.0), num(v[3], -36000.0, 36000.0, 0.0) } or { 0.0, 0.0, 0.0 }
end
local function arr(v) return type(v) == 'table' and v or {} end

--- A camera key of a preset: times and field of view are checked here, the rest when it is used.
local function cleanKey(k, posField)
    if type(k) ~= 'table' then return nil end
    return {
        t = num(k.t, 0.0, 3600.0, 0.0), hold = num(k.hold, 0.0, 600.0, 0.0),
        [posField] = xyz(k[posField]), rot = rot3(k.rot), fov = num(k.fov, -130.0, 130.0, 0.0),
        ease = S.Str(k.ease, 16, nil), interp = S.Str(k.interp, 16, nil), bez = type(k.bez) == 'table' and k.bez or nil,
    }
end

--- Rebuild a stored scene so that nothing in it can surprise the code that places it.
local function cleanScene(s)
    if type(s) ~= 'table' or not S.Id(s.id) or type(s.cam) ~= 'table' then return nil end
    local out = {
        id = s.id, name = S.Name(s.name, 'Scene'), group = 'mine', main = 1, dist = num(s.dist, 2.0, 60.0, 6.0),
        cam = { at = xyz(s.cam.at), aim = xyz(s.cam.aim), fov = num(s.cam.fov, Config.Freecam.FovMin, Config.Freecam.FovMax, 45.0) },
        move = 'push_in', actors = {}, lights = {},
    }
    for _, a in ipairs(arr(s.actors)) do
        if type(a) == 'table' and #out.actors < Config.Actors.Max then
            local move = nil
            if type(a.move) == 'table' and type(a.move.pts) == 'table' then
                move = { pts = {}, heading = tonumber(a.move.heading), gait = a.move.gait, speed = a.move.speed, delay = a.move.delay, path = a.move.path }
                for _, p in ipairs(a.move.pts) do move.pts[#move.pts + 1] = xy(p) end
            end
            out.actors[#out.actors + 1] = {
                kind = a.kind, model = a.model, name = S.Name(a.name, 'Actor'), at = xy(a.at), h = num(a.h, -360.0, 360.0, 0.0),
                scenario = a.scenario, anim = a.anim, props = a.props, move = move,
                seat = type(a.seat) == 'table' and { n = math.floor(num(a.seat.n, 1, 64, 1)), idx = math.floor(num(a.seat.idx, -1, 14, 0)) } or nil,
            }
        end
    end
    for _, l in ipairs(arr(s.lights)) do
        if type(l) == 'table' and #out.lights < Config.Lights.Max then
            out.lights[#out.lights + 1] = {
                type = l.type, name = S.Name(l.name, 'Light'), at = xyz(l.at), rot = rot3(l.rot), color = l.color, range = l.range,
                intensity = l.intensity, radius = l.radius, roundness = l.roundness, falloff = l.falloff, shadow = l.shadow == true,
            }
        end
    end
    if type(s.keys) == 'table' and #s.keys >= 2 then
        out.keys = {}
        for _, k in ipairs(s.keys) do
            local c = cleanKey(k, 'pos')
            if c and #out.keys < Config.Timeline.MaxKeysPerShot then out.keys[#out.keys + 1] = c end
        end
        out.shake = type(s.shake) == 'table' and S.Shake(s.shake) or nil
    end
    return out
end

local function cleanMove(m)
    if type(m) ~= 'table' or not S.Id(m.id) or type(m.keys) ~= 'table' or #m.keys < 2 then return nil end
    local out = { id = m.id, name = S.Name(m.name, 'Move'), keys = {}, shake = type(m.shake) == 'table' and S.Shake(m.shake) or nil }
    for _, k in ipairs(m.keys) do
        local c = cleanKey(k, 'off')
        if c and #out.keys < Config.Timeline.MaxKeysPerShot then out.keys[#out.keys + 1] = c end
    end
    if #out.keys < 2 then return nil end
    local last = out.keys[#out.keys]
    out.dur = math.max(last.t + last.hold, 0.5)
    return out
end

local function load()
    if loaded then return end
    loaded = true
    local raw = GetResourceKvpString(Config.UserPresets.Key)
    local ok, doc = pcall(json.decode, raw or '')
    if not ok or type(doc) ~= 'table' then return end
    for _, s in ipairs(arr(doc.scenes)) do
        local c = cleanScene(s)
        if c and #CineUserScenes < Config.UserPresets.MaxScenes then CineUserScenes[#CineUserScenes + 1] = c end
    end
    for _, m in ipairs(arr(doc.moves)) do
        local c = cleanMove(m)
        if c and #moves < Config.UserPresets.MaxMoves then moves[#moves + 1] = c end
    end
end

local function save()
    SetResourceKvp(Config.UserPresets.Key, json.encode({ v = 1, scenes = CineUserScenes, moves = moves }))
end

local function newId(prefix, list)
    local max = 0
    for _, it in ipairs(list) do
        local n = tonumber(it.id:sub(#prefix + 1))
        if n and n > max then max = n end
    end
    return prefix .. (max + 1)
end

--- What the panel needs to list them: { scenes = { ... }, moves = { ... } }.
function UP.Meta()
    load()
    local out = { scenes = {}, moves = {} }
    for _, s in ipairs(CineUserScenes) do
        local peds, vehicles = 0, 0
        for _, a in ipairs(s.actors) do
            if a.kind == 'vehicle' then vehicles = vehicles + 1 elseif a.kind ~= 'prop' then peds = peds + 1 end
        end
        out.scenes[#out.scenes + 1] = { id = s.id, name = s.name, group = 'mine', own = true, peds = peds, vehicles = vehicles, lights = #s.lights, move = true, look = false, cam = s.keys ~= nil }
    end
    for _, m in ipairs(moves) do
        out.moves[#out.moves + 1] = { id = m.id, name = m.name, group = 'mine', own = true, dur = m.dur, keys = #m.keys }
    end
    return out
end

-- scenes --------------------------------------------------------------------------------------------

--- Save what is on stage now as a scene: every actor and light, laid out relative to the middle of
--- the actors as the camera sees it now, and the current shot as the scene's camera when it has
--- keyframes. Returns ok.
function UP.SaveScene(name)
    load()
    local St = Cine.Store
    local p, cam = St.project, Cine.Camera.state
    if not p or not cam then return false end
    if #p.actors + #p.lights == 0 then Cine.Notify(_L('preset_need_stage'), 'error'); return false end
    if #CineUserScenes >= Config.UserPresets.MaxScenes then Cine.Notify(_L('preset_full'), 'error'); return false end

    -- a seated ped is where its vehicle is
    local function where(a)
        local veh = a.seat and St.GetActor(a.seat.veh) or nil
        return veh and veh.pos or a.pos
    end
    local list = #p.actors > 0 and p.actors or p.lights
    local ox, oy, zmin = 0.0, 0.0, math.huge
    for _, it in ipairs(list) do
        local q = it.kind and where(it) or it.pos
        ox, oy, zmin = ox + q[1], oy + q[2], math.min(zmin, q[3])
    end
    ox, oy = ox / #list, oy / #list
    local gz = Cine.Ground(ox, oy, zmin + 1.5) or (zmin - 1.0)
    local yaw = cam.rot[3]
    local yr = math.rad(yaw)
    local rx, ry, bx, by = math.cos(yr), math.sin(yr), math.sin(yr), -math.cos(yr)   -- as in CineSceneFrame
    local function toLocal(x, y)
        local dx, dy = x - ox, y - oy
        return { M.Round(dx * rx + dy * ry, 0.01), M.Round(dx * bx + dy * by, 0.01) }
    end
    local function toLocal3(q)
        local l = toLocal(q[1], q[2])
        return { l[1], l[2], M.Round(q[3] - gz, 0.01) }
    end
    local facing = (yaw + 180.0) % 360.0

    local sc = { id = newId('u_scene_', CineUserScenes), name = S.Name(name, 'My scene'), actors = {}, lights = {} }
    local index = {}
    for i, a in ipairs(p.actors) do index[a.id] = i end
    for _, a in ipairs(p.actors) do
        local q = where(a)
        local move = nil
        if a.move then
            move = { pts = {}, heading = a.move.heading and M.WrapAngle(a.move.heading - facing) or nil,
                gait = a.move.gait, speed = a.move.speed, delay = a.move.delay, path = a.move.path }
            for _, pt in ipairs(a.move.pts) do move.pts[#move.pts + 1] = toLocal(pt[1], pt[2]) end
        end
        sc.actors[#sc.actors + 1] = {
            kind = a.kind, model = a.model, name = a.name, at = toLocal(q[1], q[2]), h = M.Round(M.WrapAngle(a.rot[3] - facing), 0.1),
            scenario = a.scenario, anim = (not a.pair) and a.anim or nil, props = a.props, move = move,
            seat = a.seat and index[a.seat.veh] and { n = index[a.seat.veh], idx = a.seat.idx } or nil,
        }
    end
    for _, l in ipairs(p.lights) do
        sc.lights[#sc.lights + 1] = {
            type = l.type, name = l.name, at = toLocal3(l.pos), rot = { l.rot[1], l.rot[2], M.WrapAngle(l.rot[3] - yaw) }, color = l.color,
            range = l.range, intensity = l.intensity, radius = l.radius, roundness = l.roundness, falloff = l.falloff, shadow = l.shadow,
        }
    end
    -- the camera: where it is now, looking at a point six metres ahead
    local fx, fy, fz = M.Basis(cam.rot[1], cam.rot[3])
    local dx, dy = cam.pos[1] - ox, cam.pos[2] - oy
    sc.dist = M.Clamp(math.sqrt(dx * dx + dy * dy), 2.0, 60.0)
    sc.cam = {
        at = toLocal3(cam.pos), fov = cam.fov,
        aim = toLocal3({ cam.pos[1] + fx * 6.0, cam.pos[2] + fy * 6.0, cam.pos[3] + fz * 6.0 }),
    }
    local shot = St.CurrentShot()
    if shot and #shot.keys >= 2 then
        sc.keys = {}
        local t0 = shot.keys[1].t
        for _, k in ipairs(shot.keys) do
            sc.keys[#sc.keys + 1] = {
                t = k.t - t0, hold = k.hold, pos = toLocal3(k.pos), rot = { k.rot[1], k.rot[2], k.rot[3] - yaw }, fov = k.fov,
                ease = k.ease, interp = k.interp, bez = k.bez,
            }
        end
        sc.shake = shot.shake
    end
    local clean = cleanScene(sc)
    if not clean then return false end
    CineUserScenes[#CineUserScenes + 1] = clean
    save()
    Cine.Notify(_L('preset_saved', clean.name), 'success')
    return true
end

-- camera moves --------------------------------------------------------------------------------------

function UP.HasMove(id)
    load()
    for _, m in ipairs(moves) do
        if m.id == id then return m end
    end
    return nil
end

--- Save the camera move of the current shot: every key relative to the first one, so it can be
--- played from any other camera position.
function UP.SaveMove(name)
    load()
    local shot = Cine.Store.CurrentShot()
    if not shot or #shot.keys < 2 then Cine.Notify(_L('preset_need_keys'), 'error'); return false end
    if #moves >= Config.UserPresets.MaxMoves then Cine.Notify(_L('preset_full'), 'error'); return false end
    local k1 = shot.keys[1]
    local yr = math.rad(k1.rot[3])
    local rx, ry, fx, fy = math.cos(yr), math.sin(yr), -math.sin(yr), math.cos(yr)
    local m = { id = newId('u_move_', moves), name = S.Name(name, 'My move'), keys = {}, shake = shot.shake }
    for _, k in ipairs(shot.keys) do
        local dx, dy = k.pos[1] - k1.pos[1], k.pos[2] - k1.pos[2]
        m.keys[#m.keys + 1] = {
            t = k.t - k1.t, hold = k.hold,
            off = { M.Round(dx * rx + dy * ry, 0.01), M.Round(dx * fx + dy * fy, 0.01), M.Round(k.pos[3] - k1.pos[3], 0.01) },
            rot = { k.rot[1] - k1.rot[1], k.rot[2], k.rot[3] - k1.rot[3] }, fov = k.fov - k1.fov,
            ease = k.ease, interp = k.interp, bez = k.bez,
        }
    end
    local clean = cleanMove(m)
    if not clean then return false end
    moves[#moves + 1] = clean
    save()
    Cine.Notify(_L('preset_saved', clean.name), 'success')
    return true
end

--- Play a saved move from where the camera is now. o = { id, dur, mode = 'new' | 'append', shake, name }.
function UP.ApplyMove(o)
    local m = type(o) == 'table' and UP.HasMove(o.id) or nil
    local cam = Cine.Camera.state
    if not m or not cam or not Cine.Store.project then return { ok = false } end
    local scale = S.Num(o.dur, 0.5, 600.0, m.dur) / m.dur
    local yr = math.rad(cam.rot[3])
    local rx, ry, fx, fy = math.cos(yr), math.sin(yr), -math.sin(yr), math.cos(yr)
    local keys = {}
    for i, k in ipairs(m.keys) do
        keys[i] = {
            t = k.t * scale, hold = k.hold * scale,
            pos = { cam.pos[1] + rx * k.off[1] + fx * k.off[2], cam.pos[2] + ry * k.off[1] + fy * k.off[2], cam.pos[3] + k.off[3] },
            rot = { M.Clamp(cam.rot[1] + k.rot[1], -89.0, 89.0), k.rot[2], cam.rot[3] + k.rot[3] },
            fov = M.Clamp(cam.fov + k.fov, Config.Freecam.FovMin, Config.Freecam.FovMax),
            ease = k.ease, interp = k.interp, bez = k.bez,
        }
    end
    return Cine.Presets.InsertKeys(keys, o.shake ~= false and m.shake or nil, { mode = o.mode, name = o.name or m.name })
end

-- both ----------------------------------------------------------------------------------------------

--- kind = 'scene' | 'move'. Scenes already placed in a project stay; only the preset goes.
function UP.Delete(kind, id)
    load()
    local list = kind == 'scene' and CineUserScenes or moves
    for i, it in ipairs(list) do
        if it.id == id then
            table.remove(list, i)
            save()
            return true
        end
    end
    return false
end
