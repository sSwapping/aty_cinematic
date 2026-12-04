-- Project state: the single source of truth on the client. The Vue stores only render echoes.
-- Every mutation validates through CineSchema (NUI input is untrusted) and calls Touch().
Cine.Store = { project = nil, shotId = nil, dirty = false, rev = 0 }
local St = Cine.Store
local S = CineSchema
local M = CineMath

local pushPending = false
local lastPush = 0
local weatherSet = nil

local function wset()
    weatherSet = weatherSet or CineWeatherSet()
    return weatherSet
end

local function copyArr(a)
    local o = {}
    for i = 1, #a do o[i] = a[i] end
    return o
end

local function shallowCopy(t)
    local o = {}
    for k, v in pairs(t) do o[k] = v end
    return o
end

local function deep(v)
    if type(v) ~= 'table' then return v end
    local o = {}
    for k, x in pairs(v) do o[k] = deep(x) end
    return o
end
St.Deep = deep

local revSeq = 1000
--- A cache key for a shot's keys that was never used before (undo puts old keys back under the
--- same shot id, so counting up per shot would hand out a number twice).
local function freshRev()
    revSeq = revSeq + 1
    return revSeq
end

local function nextId(prefix, list)
    local max = 0
    for _, item in ipairs(list) do
        local n = tonumber(item.id:sub(#prefix + 1))
        if n and n > max then max = n end
    end
    local id = prefix .. (max + 1)
    return id
end

function St.Touch()
    St.dirty = true
    St.rev = St.rev + 1
    pushPending = true
end

--- Called every frame: pushes the project to the NUI at most every 80 ms after a change.
function St.Flush(now)
    if pushPending and St.project and now - lastPush >= 80 then
        pushPending = false
        lastPush = now
        Cine.Nui.Send('project', St.project)
        Cine.Nui.Send('state', Cine.Session.StatePayload())
    end
end

function St.PushNow()
    pushPending = false
    lastPush = GetGameTimer()
    Cine.Nui.Send('project', St.project or false)
    Cine.Nui.Send('state', Cine.Session.StatePayload())
end

function St.GetShot(id)
    if not St.project then return nil end
    for _, s in ipairs(St.project.shots) do
        if s.id == id then return s end
    end
    return nil
end

function St.CurrentShot()
    return St.shotId and St.GetShot(St.shotId) or nil
end

function St.GetActor(id)
    if not St.project then return nil end
    for _, a in ipairs(St.project.actors) do
        if a.id == id then return a, _ end
    end
    return nil
end

function St.GetLight(id)
    if not St.project then return nil end
    for _, l in ipairs(St.project.lights) do
        if l.id == id then return l end
    end
    return nil
end

local function bumpShot(shot)
    shot.rev = freshRev()
end

--- Sort keys, re-unwrap roll / yaw so each key is within +-180 of the previous one (short arc).
local function normalizeShot(shot)
    table.sort(shot.keys, function(a, b) return a.t < b.t end)
    for i = 2, #shot.keys do
        local prev, k = shot.keys[i - 1], shot.keys[i]
        k.rot[2] = M.UnwrapTo(prev.rot[2], k.rot[2])
        k.rot[3] = M.UnwrapTo(prev.rot[3], k.rot[3])
    end
    bumpShot(shot)
end

-- Load / unload -------------------------------------------------------------------------------

-- Staging per shot ------------------------------------------------------------------------------
-- A shot can have its own staging: where every actor stands (or sits), where it goes, whether it
-- is in the picture at all. The actors of the project always carry the staging that is LIVE;
-- project.layoutActive says whose that is (a shot id, or nil = the common staging). The stagings
-- that are not live wait in shot.layout / project.layoutDefault and are swapped in when the
-- current shot changes.

local function captureLayout(p)
    local l = {}
    for _, a in ipairs(p.actors) do
        l[a.id] = { pos = copyArr(a.pos), rot = copyArr(a.rot), hidden = a.hidden, move = deep(a.move), seat = deep(a.seat) }
    end
    return l
end

local function anyOwnLayout(p)
    for _, s in ipairs(p.shots) do
        if s.layout then return true end
    end
    return false
end

--- Make a stored staging live: the actors take its values and the entities follow.
local function applyLayout(p, l)
    Cine.Motion.Reset()
    Cine.Motion.PickStop()
    Cine.Gizmo.Stop()
    Cine.Placer.Stop(true)
    for _, a in ipairs(p.actors) do
        local s = l and l[a.id] or nil
        if s then    -- an actor added later is not in it: it stays as it is
            a.pos, a.rot, a.hidden, a.move, a.seat = copyArr(s.pos), copyArr(s.rot), s.hidden, deep(s.move), deep(s.seat)
        end
    end
    Cine.Actors.Refresh()
end

--- Write the live staging into the slot it belongs to (before saving, copying, switching).
function St.LayoutSync()
    local p = St.project
    if not p then return end
    local shot = p.layoutActive and St.GetShot(p.layoutActive) or nil
    if shot and shot.layout then
        shot.layout = captureLayout(p)
    else
        p.layoutActive = nil
        p.layoutDefault = anyOwnLayout(p) and captureLayout(p) or nil
    end
end

--- Make the staging of a shot live: its own, or the common one. Does nothing when it already is.
function St.LayoutFor(shotId)
    local p = St.project
    if not p then return end
    local shot = St.GetShot(shotId)
    local want = (shot and shot.layout) and shot.id or nil
    if want == p.layoutActive then return end
    St.LayoutSync()
    p.layoutActive = want
    applyLayout(p, want and shot.layout or p.layoutDefault)
    pushPending = true
end

--- Give the current shot its own staging (it starts as a copy of what is on stage now), or take
--- it away again (the shot shows the common staging). Returns ok.
function St.ShotLayout(shotId, on)
    local p, shot = St.project, St.GetShot(shotId)
    if not p or not shot or shot.id ~= St.shotId then return false end
    if on and not shot.layout then
        p.layoutDefault = captureLayout(p)      -- what is live now is the common staging
        shot.layout = captureLayout(p)
        p.layoutActive = shot.id
    elseif not on and shot.layout then
        shot.layout = nil
        p.layoutActive = nil
        applyLayout(p, p.layoutDefault)
        if not anyOwnLayout(p) then p.layoutDefault = nil end
    else
        return false
    end
    St.Touch()
    return true
end

function St.Unload()
    Cine.Gizmo.Stop()
    Cine.Timeline.Reset()
    Cine.Actors.DespawnAll()
    St.project, St.shotId, St.dirty = nil, nil, false
    Cine.Takes.OnProject(nil)
    Cine.History.Reset()
    St.PushNow()
end

--- Make a sanitized project document current: respawn actors, select the first shot.
function St.Load(doc)
    Cine.Gizmo.Stop()
    Cine.Timeline.Reset()
    Cine.Actors.DespawnAll()
    for _, shot in ipairs(doc.shots) do shot.rev = freshRev() end
    St.project = doc
    St.shotId = doc.shots[1] and doc.shots[1].id or nil
    St.LayoutFor(St.shotId)     -- the first shot is shown: its staging is the live one
    St.dirty = false
    St.rev = St.rev + 1
    if Cine.Rigs.mode ~= 'free' and Cine.Camera.state then
        Cine.Rigs.Set('free', nil, Cine.Camera.state)
    end
    Cine.Actors.SpawnAll(doc.actors)
    Cine.Takes.OnProject(doc)   -- the recordings its shots play come from the server
    if not St.shotId then St.ShotAdd() end -- an empty project starts with one shot, ready for F
    Cine.History.Reset()
    St.PushNow()
end

--- A brand-new local state when no server project is open (never saved).
function St.SetSettings(patch)
    local p = St.project
    if not p or type(patch) ~= 'table' then return false end
    if patch.letterbox ~= nil then p.settings.letterbox = S.Num(patch.letterbox, 0.0, 4.0, p.settings.letterbox) end
    local R = Config.RockstarEditor
    if patch.leadIn ~= nil then p.settings.leadIn = S.Num(patch.leadIn, 0.0, R.MaxLeadIn, p.settings.leadIn or R.LeadIn) end
    if patch.tail ~= nil then p.settings.tail = S.Num(patch.tail, 0.0, R.MaxTail, p.settings.tail or R.Tail) end
    if patch.recSingle ~= nil then p.settings.recSingle = S.Bool(patch.recSingle, R.Single) end
    St.Touch()
    return true
end

-- Shots ---------------------------------------------------------------------------------------

function St.ShotAdd(name)
    local p = St.project
    if not p then return nil end
    if #p.shots >= Config.Timeline.MaxShots then Cine.Notify(_L('max_shots'), 'error'); return nil end
    local shot = { id = nextId('shot_', p.shots), name = S.Name(name, 'Shot ' .. (#p.shots + 1)), loop = false, keys = {}, lights = {}, shake = S.Shake(nil), fadeIn = 0.0, fadeOut = 0.0, rev = freshRev() }
    p.shots[#p.shots + 1] = shot
    St.shotId = shot.id
    St.LayoutFor(shot.id)
    St.Touch()
    return shot
end

function St.ShotUpdate(id, patch)
    local shot = St.GetShot(id)
    if not shot or type(patch) ~= 'table' then return false end
    if patch.name ~= nil then shot.name = S.Name(patch.name, shot.name) end
    if patch.loop ~= nil then shot.loop = S.Bool(patch.loop, shot.loop) end
    if patch.scene ~= nil then shot.scene = S.Id(patch.scene) end
    if type(patch.shake) == 'table' then
        local merged = shallowCopy(shot.shake or S.Shake(nil))
        for f, v in pairs(patch.shake) do merged[f] = v end
        shot.shake = S.Shake(merged)
    end
    if patch.track ~= nil then
        if type(patch.track) == 'table' then
            local merged = shallowCopy(shot.track or {})
            for f, v in pairs(patch.track) do merged[f] = v end
            shot.track = S.Track(merged)
        else
            shot.track = nil
        end
    end
    if patch.fadeIn ~= nil then shot.fadeIn = S.Num(patch.fadeIn, 0.0, Config.Fade.Max, shot.fadeIn or 0.0) end
    if patch.fadeOut ~= nil then shot.fadeOut = S.Num(patch.fadeOut, 0.0, Config.Fade.Max, shot.fadeOut or 0.0) end
    St.Touch()
    return true
end

--- Give a shot its recorded performance (ref = { id, len, ids }, see Cine.Takes) or take it away.
function St.ShotTake(id, ref)
    local shot = St.GetShot(id)
    if not shot then return false end
    shot.take = type(ref) == 'table' and S.TakeRef(ref) or nil
    St.Touch()
    return true
end

function St.ShotDelete(id)
    local p = St.project
    if not p then return false end
    for i, s in ipairs(p.shots) do
        if s.id == id then
            if p.layoutActive == id then    -- its own staging goes with it: back to the common one
                p.layoutActive = nil
                applyLayout(p, p.layoutDefault)
            end
            s.layout = nil
            table.remove(p.shots, i)
            -- deleting the camera of a placed scene does not delete the scene: say where that is done
            if s.scene and St.GetScene(s.scene) then Cine.Notify(_L('scene_shot_deleted'), 'info') end
            if St.shotId == id then
                Cine.Timeline.Reset()
                St.shotId = (p.shots[i] or p.shots[i - 1] or {}).id
                St.LayoutFor(St.shotId)
            end
            if not anyOwnLayout(p) then p.layoutDefault = nil end
            St.Touch()
            return true
        end
    end
    return false
end

function St.ShotDuplicate(id)
    local p = St.project
    local shot = St.GetShot(id)
    if not p or not shot then return nil end
    if #p.shots >= Config.Timeline.MaxShots then Cine.Notify(_L('max_shots'), 'error'); return nil end
    St.LayoutSync()     -- its own staging, when live, is copied as it is now
    local ok, decoded = pcall(json.decode, json.encode(shot))
    if not ok then return nil end
    local copy = S.Shot(decoded, wset(), nil)
    if not copy then return nil end
    copy.id = nextId('shot_', p.shots)
    copy.name = S.Name(shot.name .. ' copy', 'Shot')
    copy.rev = freshRev()
    copy.layout = shot.layout and deep(shot.layout) or nil    -- not through JSON: an empty staging must stay one
    p.shots[#p.shots + 1] = copy
    St.shotId = copy.id
    St.LayoutFor(copy.id)
    St.Touch()
    return copy
end

function St.ShotSelect(id)
    if not St.GetShot(id) then return false end
    if St.shotId ~= id then
        Cine.Timeline.Reset()
        St.shotId = id
        St.LayoutFor(id)
    end
    pushPending = true
    return true
end

-- Keys ----------------------------------------------------------------------------------------

local function captureKey(shot, t, withEnv)
    local cam = Cine.Camera.state
    if not cam then return nil end
    local d = cam.dof or {}
    local raw = {
        id = nextId('key_', shot.keys),
        t = t, hold = 0.0,
        pos = copyArr(cam.pos), rot = copyArr(cam.rot), fov = cam.fov,
        dof = { on = d.on == true, near = d.near, far = d.far, str = d.str, target = d.target },
        interp = Config.Timeline.DefaultInterp, ease = Config.Timeline.DefaultEase,
        bez = { 0.42, 0.0, 0.58, 1.0 },
        env = withEnv and Cine.Env.Capture() or nil,
        orbit = (not Cine.Timeline.Active()) and Cine.Rigs.OrbitKey() or nil,
    }
    -- keep the rotation near the previous key (short arc) before sanitizing
    return S.Key(raw, wset(), raw.id)
end

--- Park the playhead (camera stays free) and tell the NUI.
local function headTo(shot, t)
    local TL = Cine.Timeline
    if TL.shotId ~= nil and TL.shotId ~= shot.id then return end
    TL.shotId = shot.id
    TL.SetHead(t)
    Cine.Nui.Send('playhead', { t = TL.t, playing = false })
end

--- Capture the current camera as a NEW key at the playhead. opts = { t?, env? }.
--- F never overwrites: if a key already sits at the playhead the new one goes after the last key.
--- (Changing an existing key is explicit: inspector "Set from camera".)
--- A new key moves the playhead one gap further, so "fly, F, fly, F" lays keys out in a row.
function St.KeyAdd(shotId, opts)
    local shot = St.GetShot(shotId or St.shotId)
    if not shot then return nil end
    opts = opts or {}
    if #shot.keys >= Config.Timeline.MaxKeysPerShot then Cine.Notify(_L('max_keys'), 'error'); return nil end
    local t = tonumber(opts.t)
    if t then
        for _, k in ipairs(shot.keys) do
            if math.abs(k.t - t) < 0.05 then t = nil; break end
        end
    end
    if not t then
        local last = shot.keys[#shot.keys]
        t = last and (last.t + last.hold + Config.Timeline.DefaultKeyGap) or 0.0
    end
    local key = captureKey(shot, M.Clamp(t, 0.0, 36000.0), opts.env == true)
    if not key then return nil end
    shot.keys[#shot.keys + 1] = key
    normalizeShot(shot)
    St.Touch()
    Cine.Rigs.userMoved = false -- the flown pose is now saved in this key
    headTo(shot, key.t + key.hold + Config.Timeline.DefaultKeyGap)
    return key
end

--- Put prepared keys on a shot (ready-made camera moves): sanitized, given ids, sorted.
--- raws = { { t, pos, rot, fov, ease, orbit, dof, shake } }. Returns the keys added, or nil when
--- the shot would go over its key limit.
function St.KeysInsert(shotId, raws)
    local shot = St.GetShot(shotId)
    if not shot or type(raws) ~= 'table' then return nil end
    if #shot.keys + #raws > Config.Timeline.MaxKeysPerShot then Cine.Notify(_L('max_keys'), 'error'); return nil end
    local added = {}
    for _, raw in ipairs(raws) do
        raw.id = nextId('key_', shot.keys)
        local key = S.Key(raw, wset(), raw.id)
        if key then
            shot.keys[#shot.keys + 1] = key
            added[#added + 1] = key
        end
    end
    normalizeShot(shot)
    St.Touch()
    return added
end

local function findKey(shot, keyId)
    for i, k in ipairs(shot.keys) do
        if k.id == keyId then return k, i end
    end
    return nil
end

function St.GetKey(shotId, keyId)
    local shot = St.GetShot(shotId)
    if not shot then return nil end
    return (findKey(shot, keyId))
end

function St.KeyUpdate(shotId, keyId, patch)
    local shot = St.GetShot(shotId)
    if not shot or type(patch) ~= 'table' then return false end
    local k, idx = findKey(shot, keyId)
    if not k then return false end
    local raw = shallowCopy(k)
    raw.dof = shallowCopy(k.dof)
    raw.env = k.env and shallowCopy(k.env) or nil
    if patch.t ~= nil then raw.t = patch.t end
    if patch.hold ~= nil then raw.hold = patch.hold end
    if patch.interp ~= nil then raw.interp = patch.interp end
    if patch.ease ~= nil then raw.ease = patch.ease end
    if type(patch.bez) == 'table' then raw.bez = patch.bez end
    if patch.fov ~= nil then raw.fov = patch.fov end
    if type(patch.pos) == 'table' then raw.pos = patch.pos end
    if type(patch.rot) == 'table' then raw.rot = patch.rot end
    if type(patch.dof) == 'table' then
        for f, v in pairs(patch.dof) do raw.dof[f] = v end
        if patch.dof.target == false or patch.dof.target == '' then raw.dof.target = nil end
    end
    if type(patch.env) == 'table' then
        raw.env = raw.env or {}
        for f, v in pairs(patch.env) do raw.env[f] = v end
    end
    if type(patch.envClear) == 'table' then
        if raw.env then
            for _, f in ipairs(patch.envClear) do if type(f) == 'string' then raw.env[f] = nil end end
        end
    end
    if patch.envClearAll == true then raw.env = nil end
    if type(patch.shake) == 'table' then
        -- start from this key's own shake, else what it inherits now (the shot default)
        local merged = shallowCopy(raw.shake or shot.shake or {})
        for f, v in pairs(patch.shake) do merged[f] = v end
        raw.shake = merged
    end
    if patch.shakeClear == true then raw.shake = nil end
    if patch.orbit ~= nil then raw.orbit = patch.orbit or nil end
    local clean = S.Key(raw, wset(), k.id)
    if not clean then return false end
    shot.keys[idx] = clean
    normalizeShot(shot)
    St.Touch()
    return true
end

function St.KeyDelete(shotId, keyId)
    local shot = St.GetShot(shotId)
    if not shot then return false end
    local _, idx = findKey(shot, keyId)
    if not idx then return false end
    table.remove(shot.keys, idx)
    bumpShot(shot)
    St.Touch()
    return true
end

--- Move a key and every key after it by the same amount (ripple): makes room before a key or
--- closes a gap, and the timing between the later keys stays as it was. Returns ok.
function St.KeysShift(shotId, keyId, t)
    local shot = St.GetShot(shotId)
    t = tonumber(t)
    if not shot or not t then return false end
    local k, idx = findKey(shot, keyId)
    if not k then return false end
    local prev = shot.keys[idx - 1]
    local lo = prev and (prev.t + prev.hold + 0.05) or 0.0
    local delta = M.Clamp(t, lo, 36000.0) - k.t
    local last = shot.keys[#shot.keys]
    if last.t + delta > 36000.0 then delta = 36000.0 - last.t end
    if math.abs(delta) < 1e-4 then return true end
    for i = idx, #shot.keys do shot.keys[i].t = shot.keys[i].t + delta end
    normalizeShot(shot)
    St.Touch()
    return true
end

--- Stretch or squeeze a shot to a new length in seconds: every key (and hold) keeps its share of
--- the shot, so the move stays the same and only gets slower or faster. Returns ok.
function St.ShotRetime(shotId, duration)
    local shot = St.GetShot(shotId)
    duration = tonumber(duration)
    if not shot or not duration or #shot.keys < 2 then return false end
    local dur = Cine.Timeline.Duration(shot)
    if dur <= 0.0 then return false end
    local f = M.Clamp(duration, 0.2, 3600.0) / dur
    for _, k in ipairs(shot.keys) do
        k.t = M.Round(k.t * f, 0.01)
        k.hold = M.Round(k.hold * f, 0.01)
    end
    normalizeShot(shot)
    St.Touch()
    return true
end

--- Overwrite a key's camera values from the live camera.
function St.KeyFromCamera(shotId, keyId)
    local shot = St.GetShot(shotId)
    local cam = Cine.Camera.state
    if not shot or not cam then return false end
    local k = findKey(shot, keyId)
    if not k then return false end
    return St.KeyUpdate(shotId, keyId, {
        pos = copyArr(cam.pos), rot = copyArr(cam.rot), fov = cam.fov,
        dof = { on = cam.dof.on == true, near = cam.dof.near, far = cam.dof.far, str = cam.dof.str, target = cam.dof.target or false },
        orbit = (not Cine.Timeline.Active()) and Cine.Rigs.OrbitKey() or false,
    })
end

-- Actors --------------------------------------------------------------------------------------

--- A position in front of the camera on the ground. lift = height of the entity centre above ground.
local function frontOfCamera(dist, lift)
    local cam = Cine.Camera.state
    local fx, fy = M.Basis(cam.rot[1], cam.rot[3])
    local len = math.sqrt(fx * fx + fy * fy)
    if len < 0.001 then fx, fy, len = 0.0, 1.0, 1.0 end
    local x, y = cam.pos[1] + fx / len * dist, cam.pos[2] + fy / len * dist
    local gz = Cine.Ground(x, y, cam.pos[3] + 20.0)
    return { x, y, (gz or (cam.pos[3] - 1.5)) + lift }
end

function St.ActorAdd(args)
    local p = St.project
    if not p or type(args) ~= 'table' then return nil end
    if #p.actors >= Config.Actors.Max then Cine.Notify(_L('max_actors'), 'error'); return nil end
    local kind = args.kind
    local cam = Cine.Camera.state
    local lift = kind == 'vehicle' and 0.8 or (kind == 'prop' and 0.0 or 1.0)
    local raw = {
        id = nextId('act_', p.actors), kind = kind, model = args.model,
        pos = frontOfCamera(6.0, lift),
        rot = { 0.0, 0.0, (cam.rot[3] + 180.0) % 360.0 },
    }
    if kind == 'vehicle' and args.useMyCar == true then
        local veh = GetVehiclePedIsIn(PlayerPedId(), false)
        if veh ~= 0 and DoesEntityExist(veh) then
            raw.model = GetDisplayNameFromVehicleModel(GetEntityModel(veh)):lower()
            local ok, props = pcall(Modules.GetVehicleProperties, veh)
            if ok then raw.props = props end
        end
    end
    local a = S.Actor(raw, raw.id)
    if not a then Cine.Notify(_L('model_failed', tostring(args.model or kind)), 'error'); return nil end
    p.actors[#p.actors + 1] = a
    St.Touch()
    CreateThread(function()
        local ok, err = pcall(Cine.Actors.Spawn, a, true)
        if not ok then Cine.Err('actor spawn failed: %s', tostring(err)) end
    end)
    return a
end

--- Add prepared actors (ready-made scenes): { kind, model, name, pos, rot, anim, scenario }.
--- Returns the actors added; they spawn one after another (vehicles settle on the ground).
function St.ActorsInsert(raws)
    local p = St.project
    if not p or type(raws) ~= 'table' then return nil end
    local added = {}
    for _, raw in ipairs(raws) do
        if #p.actors >= Config.Actors.Max then break end
        raw.id = nextId('act_', p.actors)
        local a = S.Actor(raw, raw.id)
        if a then
            p.actors[#p.actors + 1] = a
            added[#added + 1] = a
        end
    end
    if #added == 0 then return added end
    St.Touch()
    local token = Cine.Session.token
    CreateThread(function()
        for _, a in ipairs(added) do
            if Cine.Session.token ~= token then return end
            if (St.GetActor(a.id)) ~= a then goto continue end -- removed again before its turn came
            local ok, err = pcall(Cine.Actors.Spawn, a, true)
            if not ok then Cine.Err('actor spawn failed: %s', tostring(err)) end
            ::continue::
        end
    end)
    return added
end

function St.ActorUpdate(id, patch)
    local a = St.GetActor(id)
    if not a or type(patch) ~= 'table' then return false end
    if patch.name ~= nil then a.name = S.Name(patch.name, a.name) end
    if type(patch.pos) == 'table' then a.pos = S.Vec3(patch.pos, a.pos) end
    if type(patch.rot) == 'table' then a.rot = S.Vec3(patch.rot, a.rot) end
    if a.kind == 'prop' and patch.dyn ~= nil then a.dyn = patch.dyn == true or nil end
    local e = Cine.Actors.GetEntity(id)
    if e and (patch.pos or patch.rot) then Cine.Actors.Place(a, e) end
    St.Touch()
    return true
end

--- An actor stops being half of a two-person emote: its partner stops too (it would be shaking
--- hands with nobody).
local function unpair(a)
    local partner = a.pair and St.GetActor(a.pair) or nil
    a.pair = nil
    if not partner or partner.pair ~= a.id then return end
    partner.pair, partner.anim = nil, nil
    local e = Cine.Actors.GetEntity(partner.id)
    if e then
        FreezeEntityPosition(e, false)
        ClearPedTasksImmediately(e)
        Cine.Actors.Place(partner, e)
        FreezeEntityPosition(e, true)
    end
end

--- Two-person emote for two ped actors: the first stays where it is, the second steps in front
--- of it, face to face, `gap` metres away, and both start their half in the same frame.
--- item = { a = { dict, name, flag }, b = { dict, name, flag } }. Returns ok.
function St.ActorsPair(idA, idB, item, gap)
    local a, b = St.GetActor(idA), St.GetActor(idB)
    if not a or not b or a == b or not S.IsPed(a) or not S.IsPed(b) or type(item) ~= 'table' then return false end
    local function clip(raw)
        if type(raw) ~= 'table' then return nil end
        local dict, name = S.Ident(raw.dict, 80), S.Ident(raw.name, 80)
        if not dict or not name then return nil end
        return { dict = dict, name = name, flag = math.floor(S.Num(raw.flag, 0, 65535, 0)) }
    end
    local ca, cb = clip(item.a), clip(item.b)
    if not ca or not cb then return false end
    unpair(a)
    unpair(b)
    a.anim, a.scenario, a.pair = ca, nil, b.id
    b.anim, b.scenario, b.pair = cb, nil, a.id
    Cine.Motion.Reset()
    a.move, b.move = nil, nil   -- a two-person emote is played on the spot
    gap = S.Num(gap, 0.3, 3.0, 1.0)
    local hr = math.rad(a.rot[3])
    local x, y = a.pos[1] - math.sin(hr) * gap, a.pos[2] + math.cos(hr) * gap
    local feet = a.pos[3] - 1.0
    a.rot = { 0.0, 0.0, a.rot[3] }
    b.pos = { x, y, (Cine.Ground(x, y, feet + 1.5) or feet) + 1.0 }
    b.rot = { 0.0, 0.0, (a.rot[3] + 180.0) % 360.0 }
    St.Touch()
    CreateThread(function()
        local ok, err = pcall(Cine.Actors.PlayPair, a, b)
        if not ok then Cine.Err('two-person emote failed: %s', tostring(err)) end
    end)
    return true
end

--- Set / clear the animation or scenario of a ped actor. args = { dict, name, flag } or { scenario } or {} (clear).
function St.ActorAnim(id, args)
    local a = St.GetActor(id)
    if not a or not S.IsPed(a) then return false end
    args = type(args) == 'table' and args or {}
    unpair(a)
    a.anim, a.scenario = nil, nil
    if args.scenario ~= nil then
        a.scenario = (type(args.scenario) == 'string') and S.Ident(args.scenario, 64) or nil
    elseif args.dict ~= nil then
        local dict, name = S.Ident(args.dict, 80), S.Ident(args.name, 80)
        if dict and name then
            a.anim = { dict = dict, name = name, flag = math.floor(S.Num(args.flag, 0, 65535, 1)) }
        end
    end
    St.Touch()
    CreateThread(function()
        local e = Cine.Actors.GetEntity(id)
        if not e then return end
        if a.anim or a.scenario then
            Cine.Actors.PlayAnim(a)
        else
            FreezeEntityPosition(e, false)
            ClearPedTasksImmediately(e)
            Cine.Actors.Place(a, e)
            FreezeEntityPosition(e, true)
        end
    end)
    return true
end

--- A place next to a vehicle actor for the n-th ped that gets out of it: pos, rot.
local function beside(veh, n)
    local e = Cine.Actors.GetEntity(veh.id)
    local x, y, z = veh.pos[1] + 1.8, veh.pos[2] - 0.9 * (n - 1), veh.pos[3]
    local h = veh.rot[3]
    if e then
        local c = GetOffsetFromEntityInWorldCoords(e, 1.8, 1.0 - 0.9 * (n - 1), 0.0)
        x, y, z, h = c.x, c.y, c.z, GetEntityHeading(e)
    end
    return { x, y, (Cine.Ground(x, y, z + 2.0) or (z - 0.5)) + 1.0 }, { 0.0, 0.0, h }
end

--- A ped actor leaves its seat: it stands next to the vehicle (data only).
local function unseat(a, n)
    local veh = a.seat and St.GetActor(a.seat.veh) or nil
    a.seat = nil
    if veh then a.pos, a.rot = beside(veh, n or 1) end
end

--- Seat ped actors in a vehicle actor, from seat `first` on (-1 = driver, 0 = front passenger,
--- 1 / 2 = rear), skipping seats another actor has. vehId = false: they get out and stand next
--- to their vehicle. Returns how many actors changed.
function St.ActorsSeat(ids, vehId, first)
    local p = St.project
    if not p or type(ids) ~= 'table' then return 0 end
    Cine.Motion.Reset()
    Cine.Motion.PickStop()
    Cine.Gizmo.Stop()
    Cine.Placer.Stop(true)
    local touched, n = {}, 0
    if not vehId then
        for _, id in ipairs(ids) do
            local a = St.GetActor(id)
            if a and a.seat then
                touched[a.seat.veh] = true
                n = n + 1
                unseat(a, n)
                touched[a.id] = true
            end
        end
    else
        local veh = St.GetActor(vehId)
        if not veh or veh.kind ~= 'vehicle' then return 0 end
        local e = Cine.Actors.GetEntity(veh.id)
        local seats = e and GetVehicleModelNumberOfSeats(GetEntityModel(e)) or 4
        local mine, taken = {}, {}
        for _, id in ipairs(ids) do mine[id] = true end
        for _, a in ipairs(p.actors) do
            if a.seat and a.seat.veh == veh.id and not mine[a.id] then taken[a.seat.idx] = true end
        end
        local idx = math.floor(S.Num(first, -1, 14, -1))
        for _, id in ipairs(ids) do
            local a = St.GetActor(id)
            if a and S.IsPed(a) then
                while taken[idx] do idx = idx + 1 end
                if idx > seats - 2 then break end       -- seats are numbered -1 .. seats - 2
                if a.seat then touched[a.seat.veh] = true end
                if a.pair then
                    unpair(a)       -- half of a two-person emote cannot drive away from it
                    a.anim = nil
                end
                a.seat = { veh = veh.id, idx = idx }
                taken[idx] = true
                touched[a.id] = true
                n = n + 1
            end
        end
        if n == 0 then Cine.Notify(_L('seat_full'), 'error'); return 0 end
        touched[veh.id] = true
    end
    if n == 0 then return 0 end
    St.Touch()
    Cine.Actors.Refresh(touched)
    return n
end

--- Take actors out of the picture or bring them back (in the staging that is live).
function St.ActorsHidden(ids, on)
    local n = 0
    for _, id in ipairs(type(ids) == 'table' and ids or {}) do
        local a = St.GetActor(id)
        if a then
            a.hidden = on and true or nil
            local e = Cine.Actors.GetEntity(id)
            if e then Cine.Actors.Show(a, e) end
            n = n + 1
        end
    end
    if n > 0 then
        Cine.Motion.Reset()
        St.Touch()
    end
    return n
end

--- Replace the project by an earlier or later state of itself (undo / redo). The entities of
--- actors that are in both stay; the rest is removed or spawned. doc is taken over as it is.
function St.Restore(doc, shotId)
    local old = St.project
    if not old or type(doc) ~= 'table' then return false end
    local A = Cine.Actors
    Cine.Gizmo.Stop()
    Cine.Placer.Stop(true)
    Cine.Motion.PickStop()
    Cine.Takes.Abort()
    Cine.Takes.Repose()     -- the actors are put on the document again below
    Cine.Motion.Reset()
    if Cine.Timeline.playing then Cine.Timeline.Pause() end
    local keep = {}
    for _, a in ipairs(doc.actors) do keep[a.id] = a end
    for _, a in ipairs(old.actors) do
        local now = keep[a.id]
        if not now or now.kind ~= a.kind or now.model ~= a.model then A.Remove(a.id) end
    end
    for _, shot in ipairs(doc.shots) do shot.rev = freshRev() end
    St.project = doc
    if not St.GetShot(shotId) then shotId = doc.shots[1] and doc.shots[1].id or nil end
    if St.shotId ~= shotId then Cine.Timeline.Reset() end
    St.shotId = shotId
    local selected = {}
    for _, id in ipairs(A.selected) do
        if keep[id] then selected[#selected + 1] = id end
    end
    A.selected = selected
    if Cine.Rigs.target and not keep[Cine.Rigs.target] and Cine.Rigs.mode ~= 'free' and Cine.Camera.state then
        Cine.Rigs.Set('free', nil, Cine.Camera.state)
    end
    St.LayoutFor(shotId)
    A.SpawnAll(doc.actors)      -- only the ones that have no entity
    A.Refresh()                 -- the others go where the document says
    St.dirty = true
    St.rev = St.rev + 1
    St.PushNow()
    return true
end

--- Set, change or clear how an actor moves during a shot (Config.Motion). patch = { pts, heading,
--- gait, speed, delay, path }, merged into what the actor has (heading = false clears it);
--- patch = false removes the move. Returns ok.
function St.ActorMove(id, patch)
    local a = St.GetActor(id)
    if not a then return false end
    Cine.Motion.Reset()
    if type(patch) ~= 'table' then
        if not a.move then return false end
        a.move = nil
        Cine.Motion.Forget(id)
        St.Touch()
        if a.kind ~= 'vehicle' and (a.anim or a.scenario) then
            CreateThread(function() pcall(Cine.Actors.PlayAnim, a) end)   -- it stands still again: back to its emote
        end
        return true
    end
    local raw = shallowCopy(a.move or {})
    for _, f in ipairs({ 'pts', 'gait', 'speed', 'delay', 'path' }) do
        if patch[f] ~= nil then raw[f] = patch[f] end
    end
    if patch.heading ~= nil then raw.heading = patch.heading or nil end
    local mv = S.Move(raw, a.kind)
    if not mv then return false end
    local first = a.move == nil
    if first and a.pair then
        unpair(a)       -- half of a two-person emote cannot walk away from it
        a.anim = nil
    end
    a.move = mv
    St.Touch()
    if first then
        Cine.Motion.Home(a)     -- it waits at its start; the emote plays where it arrives
        if a.kind == 'vehicle' then
            CreateThread(function()
                local ok, err = pcall(Cine.Motion.SyncDriver, a)
                if not ok then Cine.Err('driver of %s failed: %s', tostring(id), tostring(err)) end
            end)
        end
    end
    return true
end

function St.ActorDelete(id)
    local p = St.project
    if not p then return false end
    for i, a in ipairs(p.actors) do
        if a.id == id then
            if Cine.Gizmo.id == id then Cine.Gizmo.Stop() end
            if Cine.Placer.id == id then Cine.Placer.Stop(true) end
            unpair(a)
            if Cine.Rigs.target == id and Cine.Rigs.mode ~= 'free' and Cine.Camera.state then
                Cine.Rigs.Set('free', nil, Cine.Camera.state)
            end
            -- whoever sits in a vehicle that goes gets out and stands next to where it was
            local out, n = nil, 0
            for _, b in ipairs(p.actors) do
                if b.seat and b.seat.veh == id then
                    n = n + 1
                    unseat(b, n)
                    out = out or {}
                    out[b.id] = true
                end
            end
            -- its recorded poses go with it: the next actor may get the same id
            for _, sh in ipairs(p.shots) do
                if sh.take then
                    for j = #sh.take.ids, 1, -1 do
                        if sh.take.ids[j] == id then table.remove(sh.take.ids, j) end
                    end
                end
            end
            Cine.Actors.Remove(id)
            table.remove(p.actors, i)
            St.Touch()
            if out then Cine.Actors.Refresh(out) end
            return true
        end
    end
    return false
end

function St.ActorDropAtCamera(id)
    local a = St.GetActor(id)
    if not a then return false end
    a.pos = frontOfCamera(6.0, a.kind == 'vehicle' and 0.8 or (a.kind == 'prop' and 0.0 or 1.0))
    local e = Cine.Actors.GetEntity(id)
    if e then
        Cine.Actors.Place(a, e)
        if not S.IsPed(a) then
            FreezeEntityPosition(e, false)
            if a.kind == 'vehicle' then SetVehicleOnGroundProperly(e) else PlaceObjectOnGroundProperly(e) end
            FreezeEntityPosition(e, true)
            local c = GetEntityCoords(e)
            a.pos = { c.x, c.y, c.z }
        end
    end
    St.Touch()
    return true
end

--- From the gizmo (once per frame while dragging).
function St.ActorTransform(id, pos, rot)
    local a = St.GetActor(id)
    if not a then return end
    a.pos, a.rot = pos, rot
    St.Touch()
end

-- Lights --------------------------------------------------------------------------------------

function St.LightAdd(ltype)
    local p = St.project
    if not p then return nil end
    if #p.lights >= Config.Lights.Max then Cine.Notify(_L('max_lights'), 'error'); return nil end
    local cam = Cine.Camera.state
    local fx, fy, fz = M.Basis(cam.rot[1], cam.rot[3])
    local d = Config.Lights.Defaults
    local raw = {
        id = nextId('lgt_', p.lights), type = ltype == 'spot' and 'spot' or 'point',
        pos = { cam.pos[1] + fx * 3.0, cam.pos[2] + fy * 3.0, cam.pos[3] + fz * 3.0 },
        rot = { ltype == 'spot' and -90.0 or 0.0, 0.0, cam.rot[3] },
        color = d.color, range = d.range, intensity = d.intensity, radius = d.radius,
        roundness = d.roundness, falloff = d.falloff, shadow = d.shadow,
    }
    local l = S.Light(raw, raw.id)
    p.lights[#p.lights + 1] = l
    St.Touch()
    return l
end

--- Add a prepared light (ready-made scenes). Returns the light or nil.
function St.LightInsert(raw)
    local p = St.project
    if not p or type(raw) ~= 'table' or #p.lights >= Config.Lights.Max then return nil end
    raw.id = nextId('lgt_', p.lights)
    local l = S.Light(raw, raw.id)
    if not l then return nil end
    p.lights[#p.lights + 1] = l
    St.Touch()
    return l
end

function St.LightUpdate(id, patch)
    local p = St.project
    local l = St.GetLight(id)
    if not l or type(patch) ~= 'table' then return false end
    local raw = shallowCopy(l)
    for _, f in ipairs({ 'name', 'type', 'pos', 'rot', 'color', 'range', 'intensity', 'radius', 'roundness', 'falloff', 'shadow' }) do
        if patch[f] ~= nil then raw[f] = patch[f] end
    end
    local clean = S.Light(raw, l.id)
    if not clean then return false end
    for i, item in ipairs(p.lights) do
        if item.id == id then p.lights[i] = clean break end
    end
    St.Touch()
    return true
end

function St.LightDelete(id)
    local p = St.project
    if not p then return false end
    for i, l in ipairs(p.lights) do
        if l.id == id then
            if Cine.Gizmo.id == id then Cine.Gizmo.Stop() end
            table.remove(p.lights, i)
            for _, s in ipairs(p.shots) do s.lights[id] = nil end
            St.Touch()
            return true
        end
    end
    return false
end

function St.LightTransform(id, pos, rot)
    local l = St.GetLight(id)
    if not l then return end
    l.pos, l.rot = pos, rot
    St.Touch()
end

-- Placed scenes --------------------------------------------------------------------------------

function St.GetScene(id)
    if not St.project or not id then return nil end
    for i, s in ipairs(St.project.scenes) do
        if s.id == id then return s, i end
    end
    return nil
end

--- Remember a placed scene: { preset, pos = { x, y, ground z }, yaw }. Returns the record or nil.
function St.SceneAdd(raw)
    local p = St.project
    if not p or type(raw) ~= 'table' or #p.scenes >= Config.Presets.MaxScenes then return nil end
    raw.id = nextId('scn_', p.scenes)
    local s = S.Scene(raw, raw.id)
    if not s then return nil end
    p.scenes[#p.scenes + 1] = s
    St.Touch()
    return s
end

--- Remove a placed scene: its record and every actor and light it added. Its camera shots stay
--- (they may have been edited). Returns actors removed, lights removed, or nil.
function St.SceneRemove(id)
    local p = St.project
    local _, index = St.GetScene(id)
    if not p or not index then return nil end
    local ids = {}
    for _, a in ipairs(p.actors) do if a.scene == id then ids[#ids + 1] = a.id end end
    for _, aid in ipairs(ids) do St.ActorDelete(aid) end
    local actors = #ids
    ids = {}
    for _, l in ipairs(p.lights) do if l.scene == id then ids[#ids + 1] = l.id end end
    for _, lid in ipairs(ids) do St.LightDelete(lid) end
    for _, s in ipairs(p.shots) do if s.scene == id then s.scene = nil end end
    table.remove(p.scenes, index)
    St.Touch()
    return actors, #ids
end

--- Remove every actor and light of the project (placed by a scene or by hand) and every scene record.
function St.StageClear()
    local p = St.project
    if not p then return nil end
    local ids = {}
    for _, a in ipairs(p.actors) do ids[#ids + 1] = a.id end
    for _, aid in ipairs(ids) do St.ActorDelete(aid) end
    local actors = #ids
    ids = {}
    for _, l in ipairs(p.lights) do ids[#ids + 1] = l.id end
    for _, lid in ipairs(ids) do St.LightDelete(lid) end
    for _, s in ipairs(p.shots) do s.scene = nil end
    p.scenes = {}
    St.Touch()
    return actors, #ids
end

--- Enable / disable a light for one shot (missing = enabled).
function St.LightShot(shotId, lightId, on)
    local shot = St.GetShot(shotId)
    if not shot or not St.GetLight(lightId) then return false end
    if on == false then shot.lights[lightId] = false else shot.lights[lightId] = nil end
    St.Touch()
    return true
end
