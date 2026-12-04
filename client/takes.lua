-- Recorded performances ("takes"): where every actor is at each moment of a shot.
-- A shot without one plays live: the game's AI walks and drives the actors again each time
-- (Cine.Motion). Recording samples that once, and from then on the shot puts the actors on the
-- recorded poses: the same on every play, also while scrubbing, and standing still whenever the
-- shot is not playing.
-- Three ways to fill a recording, all sampled by the same code:
--   'actors'  the routes and emotes the actors already have, played once by the game's AI
--   'perform' the user walks or drives as one actor; everyone else replays what is recorded
--   'world'   the traffic and pedestrians near the camera become actors with their movement
-- Props are recorded too: one that may be knocked over (actor.dyn) is left to the game's physics
-- while a shot is recorded, and replays what happened to it.
-- The poses are a document of their own (CineSchema.Take), kept on the server next to the
-- project; the project only names it (shot.take). Format: see CineSchema.TakeStride.
Cine.Takes = { rec = nil }
local T = Cine.Takes
local S = CineSchema
local M = CineMath
local St, A, TL, MO = Cine.Store, Cine.Actors, Cine.Timeline, Cine.Motion

local STRIDE = S.TakeStride
local NO_HEADING = 40000.0      -- the game's "keep whatever heading you arrive with"
local RATIO = { 1.0, 2.0, 3.0 } -- move blend ratio of gait 1 (walk), 2 (run), 3 (sprint)
local PROPS = { 0, 1, 2, 6, 7 } -- hat, glasses, ear, watch, bracelet

local data = {}         -- [take id] = recording, of the project that is open
local owner = nil       -- id of that project
local unsent = {}       -- [take id] = { req, at, tries, retry, enc }: upload not confirmed yet
local reqSeq = 1000000000   -- far from the request ids of project saves (client/persist.lua)
local idSeq = 0
local pose = {}         -- [actor id] = what the replay last did to it: { gait, at, heldT }
local driving = nil     -- id of the shot whose recording holds the actors now
local gone = {}         -- captured street entities { e, id = the actor made of it }: not drawn here
local goneAt = 0        -- when their collisions with the actors were last switched off
local names = {}        -- [list name] = { [model hash] = model name }

local function notifyState()
    Cine.Nui.Send('state', Cine.Session.StatePayload())
end

-- Reading a recording ----------------------------------------------------------------------------

--- The recording of a shot, or nil (it has none, or it has not arrived from the server yet).
function T.Get(shot)
    return shot and shot.take and data[shot.take.id] or nil
end

function T.Ready(shot)
    return T.Get(shot) ~= nil
end

--- { [actor id] = true } of the actors the recording of a shot moves, or nil when it has none
--- that is ready. The game's AI leaves those alone (Cine.Motion.Start).
function T.Held(shot)
    local take = T.Get(shot)
    if not take then return nil end
    local set = {}
    for _, id in ipairs(shot.take.ids) do
        if take.tracks[id] then set[id] = true end
    end
    return set
end

--- Whether any shot of the project has recorded poses for this actor.
function T.Drives(id)
    local p = St.project
    for _, sh in ipairs(p and p.shots or {}) do
        if sh.take then
            for _, x in ipairs(sh.take.ids) do
                if x == id then return true end
            end
        end
    end
    return false
end

--- For the NUI: false, or what is being recorded right now.
function T.State()
    local r = T.rec
    if not r then return false end
    return { mode = r.mode, phase = r.phase, count = r.count or false, actor = r.me or false }
end

local function lerpAngle(a, b, u)
    return a + (((b - a) % 360.0 + 540.0) % 360.0 - 180.0) * u
end

--- The two samples around second t: their offsets in tr.s, how far between them, sample count, stride.
local function span(tr, hz, t)
    local stride = STRIDE[tr.kind]
    local n = #tr.s // stride
    local f = t * hz
    local i = math.floor(f)
    if i < 0 then return 0, 0, 0.0, n, stride end
    if i >= n - 1 then return (n - 1) * stride, (n - 1) * stride, 0.0, n, stride end
    return i * stride, (i + 1) * stride, f - i, n, stride
end
T._span = span          -- for the offline tests

-- Replay -----------------------------------------------------------------------------------------

local function applyVehicle(id, e, tr, hz, t, playing)
    local s = tr.s
    local a0, a1, u = span(tr, hz, t)
    local x = s[a0 + 1] + (s[a1 + 1] - s[a0 + 1]) * u
    local y = s[a0 + 2] + (s[a1 + 2] - s[a0 + 2]) * u
    local z = s[a0 + 3] + (s[a1 + 3] - s[a0 + 3]) * u
    local rx = lerpAngle(s[a0 + 4], s[a1 + 4], u)
    local ry = lerpAngle(s[a0 + 5], s[a1 + 5], u)
    local rz = lerpAngle(s[a0 + 6], s[a1 + 6], u)
    local steer = s[a0 + 7] + (s[a1 + 7] - s[a0 + 7]) * u
    local st = pose[id]
    if not st then st = {}; pose[id] = st end
    if playing then
        st.heldT = nil
        FreezeEntityPosition(e, false)
        SetEntityCoordsNoOffset(e, x, y, z, false, false, false)
        SetEntityRotation(e, rx, ry, rz, 2, true)
        -- the speed it had there: the wheels turn and the suspension works as it drove
        SetEntityVelocity(e, (s[a1 + 1] - s[a0 + 1]) * hz, (s[a1 + 2] - s[a0 + 2]) * hz, (s[a1 + 3] - s[a0 + 3]) * hz)
        SetVehicleSteeringAngle(e, steer)
    elseif st.heldT ~= t then
        st.heldT = t
        FreezeEntityPosition(e, false)
        SetEntityVelocity(e, 0.0, 0.0, 0.0)
        SetEntityCoordsNoOffset(e, x, y, z, false, false, false)
        SetEntityRotation(e, rx, ry, rz, 2, true)
        SetVehicleSteeringAngle(e, steer)
        FreezeEntityPosition(e, true)
    end
end

--- The kind of track an actor gets.
local function trackKind(a)
    return a.kind == 'vehicle' and 'vehicle' or (a.kind == 'prop' and 'prop' or 'ped')
end

--- A prop has no life of its own: it is where the recording has it, never simulated.
local function applyProp(id, e, tr, hz, t, playing)
    local st = pose[id]
    if not st then st = {}; pose[id] = st end
    if not playing and st.heldT == t then return end
    st.heldT = (not playing) and t or nil
    local s = tr.s
    local a0, a1, u = span(tr, hz, t)
    FreezeEntityPosition(e, true)
    SetEntityCoordsNoOffset(e, s[a0 + 1] + (s[a1 + 1] - s[a0 + 1]) * u, s[a0 + 2] + (s[a1 + 2] - s[a0 + 2]) * u,
        s[a0 + 3] + (s[a1 + 3] - s[a0 + 3]) * u, false, false, false)
    SetEntityRotation(e, lerpAngle(s[a0 + 4], s[a1 + 4], u), lerpAngle(s[a0 + 5], s[a1 + 5], u), lerpAngle(s[a0 + 6], s[a1 + 6], u), 2, true)
end

--- The sample a walking ped is sent to from sample i: as far ahead as the recorded path stays a
--- straight line and the pace stays the same (at most 8 s). A straight walk is one task, as it
--- was when the game's AI played it; a path with bends is walked stretch by stretch.
local function aim(s, stride, i, n, hz, gait)
    local step = math.max(1, hz // 5)
    local x0, y0 = s[i * stride + 1], s[i * stride + 2]
    local last = math.min(n - 1, i + hz * 8)
    local best = math.min(n - 1, i + step)
    if math.floor(s[best * stride + 5] + 0.5) ~= gait then return i end
    local j = best + step
    while j <= last do
        local b = j * stride
        if math.floor(s[b + 5] + 0.5) ~= gait then
            -- the pace changes inside this step: the stretch ends on the last sample that still has it
            for k = j - 1, best + 1, -1 do
                if math.floor(s[k * stride + 5] + 0.5) == gait then best = k; break end
            end
            break
        end
        local dx, dy = s[b + 1] - x0, s[b + 2] - y0
        local len = math.sqrt(dx * dx + dy * dy)
        local straight = true
        if len > 0.05 then
            for q = 1, 3 do
                local m = (i + (j - i) * q // 4) * stride
                if math.abs((s[m + 1] - x0) * dy - (s[m + 2] - y0) * dx) / len > 0.35 then straight = false; break end
            end
        end
        if not straight then break end
        best = j
        j = j + step
    end
    return best
end
T._aim = aim            -- for the offline tests

local function applyPed(a, e, tr, hz, t, playing)
    local s = tr.s
    local a0, a1, u, n, stride = span(tr, hz, t)
    local st = pose[a.id]
    if not st then st = {}; pose[a.id] = st end
    if s[a0 + 6] >= 0.5 then        -- it rides: its vehicle carries it
        local veh = a.seat and A.GetEntity(a.seat.veh) or nil
        if veh and GetPedInVehicleSeat(veh, a.seat.idx) ~= e then
            FreezeEntityPosition(e, false)
            SetPedIntoVehicle(e, veh, a.seat.idx)
        end
        st.gait, st.heldT = nil, nil
        return
    end
    if IsPedInAnyVehicle(e, false) then     -- from here on it is on foot
        ClearPedTasksImmediately(e)
        st.gait = nil
    end
    local x = s[a0 + 1] + (s[a1 + 1] - s[a0 + 1]) * u
    local y = s[a0 + 2] + (s[a1 + 2] - s[a0 + 2]) * u
    local z = s[a0 + 3] + (s[a1 + 3] - s[a0 + 3]) * u
    local h = lerpAngle(s[a0 + 4], s[a1 + 4], u)
    if not playing then
        if st.heldT ~= t then
            st.heldT = t
            if st.gait then ClearPedTasks(e) end        -- no walk, no emote: it stands there
            st.gait, st.next, st.tx, st.ty = nil, nil, nil, nil
            FreezeEntityPosition(e, false)
            SetEntityCoordsNoOffset(e, x, y, z, true, false, false)
            SetEntityHeading(e, h)
            FreezeEntityPosition(e, true)
        end
        return
    end
    st.heldT = nil
    -- Playing: the ped moves by itself, as it did when it was recorded: one real task towards
    -- where the recording has it next, so the game animates and carries it without a jolt.
    -- Putting it on the recorded spot every frame made it stutter. Small differences are taken
    -- up by walking a little faster or slower; only a ped that strayed far is put back.
    FreezeEntityPosition(e, false)
    local c = GetEntityCoords(e)
    local ex, ey = x - c.x, y - c.y
    local snap = Config.Take.PedSnap
    if ex * ex + ey * ey > snap * snap or math.abs(z - c.z) > 2.5 then
        SetEntityCoordsNoOffset(e, x, y, z, true, false, false)
        SetEntityHeading(e, h)
        c, ex, ey = { x = x, y = y, z = z }, 0.0, 0.0
        if st.gait ~= 4 then st.gait = nil end      -- its task starts again from here
    end
    local gait = math.floor(s[a0 + 5] + 0.5)
    local i = a0 // stride
    local now = GetGameTimer()
    if gait >= 1 and gait <= 3 then
        if st.gait ~= gait or i >= (st.next or 0) then
            local j = aim(s, stride, i, n, hz, gait)
            local b = j * stride
            local tx, ty = s[b + 1], s[b + 2]
            local same = st.gait == gait and st.tx ~= nil and (tx - st.tx) ^ 2 + (ty - st.ty) ^ 2 < 0.04
            if j > i and not same then
                -- the stretch that ends where it stops (or changes pace) ends on the heading it had there
                local ends = j >= n - 1 or math.floor(s[b + stride + 5] + 0.5) ~= gait
                TaskGoStraightToCoord(e, tx, ty, s[b + 3] - 1.0, RATIO[gait], -1, ends and s[b + 4] or NO_HEADING, 0.1)
                st.tx, st.ty = tx, ty
            end
            st.gait = gait
            -- aim again a second before it gets there, so it never slows down for a point it passes
            st.next = math.max(i + 1, (same or j <= i) and j or (j - hz))
        end
        if st.tx then
            local dx, dy = st.tx - c.x, st.ty - c.y
            local d = math.sqrt(dx * dx + dy * dy)
            if d > 0.5 then
                local lead = (ex * dx + ey * dy) / d    -- metres the recording is ahead of the ped
                SetPedMoveRateOverride(e, M.Clamp(1.0 + lead * 0.35, 0.75, 1.3))
            end
        end
        return
    end
    -- it stands (0) or plays its emote (4): first it finishes the steps it is still taking
    if st.gait ~= gait then
        st.gait, st.at, st.done, st.next, st.tx, st.ty = gait, now, false, nil, nil, nil
    end
    local err2 = ex * ex + ey * ey
    if not st.done then
        if GetEntitySpeed(e) > 0.3 and now - st.at < 1500 then return end
        st.done, st.h = true, h
        if gait == 4 then
            CreateThread(function() pcall(A.PlayAnim, a, true) end)     -- its emote, where it stands
        elseif err2 > 0.16 then
            TaskGoStraightToCoord(e, x, y, z - 1.0, 1.0, -1, h, 0.05)     -- the last step to its mark
        elseif math.abs(M.AngleDelta(GetEntityHeading(e), h)) > 8.0 then
            TaskAchieveHeading(e, h, Config.Motion.TurnMs)
        end
    elseif gait == 0 then
        if err2 > 0.36 and now - st.at > 800 then
            st.done, st.at = false, now                                 -- it shuffled on in the recording
        elseif math.abs(M.AngleDelta(st.h, h)) > 12.0 then
            st.h = h
            TaskAchieveHeading(e, h, 400)                               -- it turned on the spot
        end
    end
end

--- Put the actors a recording knows on their pose at second t. playing = the clock runs (they
--- move), else they are held there. skip = { [actor id] = true } leaves those alone.
local function apply(take, ref, t, playing, skip)
    for _, id in ipairs(ref.ids) do
        local tr = take.tracks[id]
        if tr and not (skip and skip[id]) then
            local a = St.GetActor(id)
            local e = a and A.GetEntity(id) or nil
            if e and not a.hidden and tr.kind == trackKind(a) then
                if tr.kind == 'vehicle' then
                    applyVehicle(id, e, tr, take.hz, t, playing)
                elseif tr.kind == 'prop' then
                    applyProp(id, e, tr, take.hz, t, playing)
                else
                    applyPed(a, e, tr, take.hz, t, playing)
                end
            end
        end
    end
end

--- The recording lets go: whoever it moved stands on the staging of the document again.
local function release()
    local held = pose
    driving, pose = nil, {}
    for id in pairs(held) do
        local a = St.GetActor(id)
        if a and A.GetEntity(id) then
            MO.Home(a)
            if a.kind ~= 'vehicle' and (a.anim or a.scenario) and not a.move and not a.seat then
                CreateThread(function() pcall(A.PlayAnim, a) end)
            end
        end
    end
end
T.Release = release

--- The actors were put somewhere else behind the recording's back (an undo step): the next frame
--- puts them on their poses again.
function T.Repose()
    pose = {}
end

-- Server -------------------------------------------------------------------------------------------

--- A recording is not on the server (it could not be saved, or its file is gone): no shot names
--- it any more, so the project never claims a performance it cannot play. Those shots play live.
local function forget(takeId)
    local p = St.project
    data[takeId] = nil
    local n = 0
    for _, sh in ipairs(p and p.shots or {}) do
        if sh.take and sh.take.id == takeId then
            St.ShotTake(sh.id, false)
            n = n + 1
        end
    end
    if n == 0 then return end
    if driving then release() end
    T.SyncDrivers()
    St.PushNow()
end

local function upload(id, enc)
    local p = St.project
    local u = unsent[id] or { tries = 0, enc = enc }
    if not p or not u.enc then return false end
    reqSeq = reqSeq + 1
    u.req, u.at, u.tries, u.retry = reqSeq, GetGameTimer(), u.tries + 1, nil
    unsent[id] = u
    TriggerLatentServerEvent('aty_cinematic:server:save', Config.Storage.LatentBps,
        { reqId = reqSeq, kind = 'take', id = p.id, takeId = id, json = u.enc })
    return true
end

--- An upload that got no answer, or was told to wait, goes again (a few times).
local function retry(now)
    for id, u in pairs(unsent) do
        if (u.retry and now >= u.retry) or (not u.retry and now - u.at > Config.Storage.SaveTimeoutMs) then
            if u.tries >= 5 then
                unsent[id] = nil
                forget(id)
                Cine.Notify(_L('take_save_failed', 'timeout'), 'error')
            else
                upload(id)
            end
            return      -- one per frame; the table changed under the loop
        end
    end
end

RegisterNetEvent('aty_cinematic:client:saved', function(payload)
    if type(payload) ~= 'table' or payload.kind ~= 'take' then return end
    local u = payload.takeId and unsent[payload.takeId] or nil
    if not u or u.req ~= payload.reqId then return end
    if payload.ok == true then
        unsent[payload.takeId] = nil
        -- the project names the recording: save that too, so the two never drift apart
        if next(unsent) == nil and Cine.Session.active and St.project then Cine.Persist.Save(true) end
    elseif payload.reason == 'busy' and u.tries < 5 then
        u.retry = GetGameTimer() + 1500     -- a project save was in the way
    else
        unsent[payload.takeId] = nil
        forget(payload.takeId)
        Cine.Notify(_L('take_save_failed', tostring(payload.reason)), 'error')
    end
end)

RegisterNetEvent('aty_cinematic:client:loaded', function(payload)
    if type(payload) ~= 'table' or payload.kind ~= 'take' then return end
    local p = St.project
    if not p or payload.id ~= p.id or type(payload.json) ~= 'string' or #payload.json > Config.Storage.MaxTakeBytes then return end
    local ok, decoded = pcall(json.decode, payload.json)
    local doc = ok and type(decoded) == 'table' and S.Take(decoded) or nil
    if doc and doc.id == payload.takeId then data[doc.id] = doc end
end)

--- A project became current (nil = none): forget the recordings of another one and ask the
--- server for the ones this one plays.
function T.OnProject(doc)
    if T.rec then T.Abort() end
    driving, pose = nil, {}
    if not doc or doc.id ~= owner then
        data, unsent = {}, {}
        owner = doc and doc.id or nil
    end
    if not doc then return end
    local need = {}
    for _, sh in ipairs(doc.shots) do
        if sh.take and not data[sh.take.id] then need[#need + 1] = sh.take.id end
    end
    if #need == 0 then return end
    local token = Cine.Session.token
    CreateThread(function()
        for _ = 1, 4 do
            Wait(400)       -- the server spaces the calls of one player
            if Cine.Session.token ~= token or St.project ~= doc then return end
            local ok, res = pcall(Modules.TriggerCallback, 'aty_cinematic:load', { kind = 'takes', id = doc.id, takeIds = need })
            if ok and type(res) == 'table' and res.reason ~= 'rate_limited' then
                if res.ok and type(res.missing) == 'table' and St.project == doc then
                    for _, id in ipairs(res.missing) do
                        if type(id) == 'string' then forget(id) end
                    end
                end
                return
            end
        end
    end)
end

-- Recording ----------------------------------------------------------------------------------------

local function r2(v) return math.floor(v * 100.0 + 0.5) / 100.0 end
local function r1(v) return math.floor(v * 10.0 + 0.5) / 10.0 end

local function newTrack(kind) return { kind = kind, s = {} } end

--- 0 stands, 1 walks, 2 runs, 3 sprints, 4 plays the emote of its actor.
local function gaitOf(e, a)
    if IsPedSprinting(e) then return 3 end
    if IsPedRunning(e) then return 2 end
    if IsPedWalking(e) then return 1 end
    if a and ((a.anim and IsEntityPlayingAnim(e, a.anim.dict, a.anim.name, 3)) or (a.scenario and IsPedUsingAnyScenario(e))) then return 4 end
    return 0
end

--- One more sample of an entity. An entity that is gone (street traffic that drove out of range)
--- stays where it was last seen.
local function push(tr, e, a)
    local s = tr.s
    local n = #s
    if not DoesEntityExist(e) then
        local stride = STRIDE[tr.kind]
        if n < stride then return end
        for i = 1, stride do s[n + i] = s[n - stride + i] end
        if tr.kind == 'ped' then s[n + 5] = 0 end
        return
    end
    local c = GetEntityCoords(e)
    s[n + 1], s[n + 2], s[n + 3] = r2(c.x), r2(c.y), r2(c.z)
    if tr.kind ~= 'ped' then
        local r = GetEntityRotation(e, 2)
        s[n + 4], s[n + 5], s[n + 6] = r1(r.x), r1(r.y), r1(r.z)
        if tr.kind == 'vehicle' then s[n + 7] = r1(GetVehicleSteeringAngle(e)) end
    else
        local riding = IsPedInAnyVehicle(e, false)
        s[n + 4] = r1(GetEntityHeading(e))
        s[n + 5] = riding and 0 or gaitOf(e, a)
        s[n + 6] = riding and 1 or 0
    end
end

--- Whether a track is worth keeping: the entity went somewhere, turned, or got in or out. A ped
--- that only rode along is carried by its vehicle and needs no poses of its own.
local function moved(tr)
    local s, stride = tr.s, STRIDE[tr.kind]
    local n = #s // stride
    if n < 2 then return false end
    local min2 = Config.Take.MinMove ^ 2
    local went, rode = false, tr.kind == 'ped'
    for i = 0, n - 1 do
        local b = i * stride
        local dx, dy, dz = s[b + 1] - s[1], s[b + 2] - s[2], s[b + 3] - s[3]
        if dx * dx + dy * dy + dz * dz > min2 then went = true end
        if tr.kind == 'ped' then
            if s[b + 6] < 0.5 then rode = false end
            if s[b + 6] ~= s[6] or math.abs(M.AngleDelta(s[4], s[b + 4])) > 8.0 then went = true end
        elseif math.abs(M.AngleDelta(s[6], s[b + 6])) > 2.0 then
            went = true
        elseif tr.kind == 'prop' and (math.abs(M.AngleDelta(s[4], s[b + 4])) > 3.0 or math.abs(M.AngleDelta(s[5], s[b + 5])) > 3.0) then
            went = true     -- it fell over on the spot
        end
    end
    return went and not rode
end
T._moved = moved

local function newId()
    idSeq = idSeq + 1
    local stamp = GetCloudTimeAsInt()
    if not stamp or stamp <= 0 then stamp = GetGameTimer() end
    return ('t_%d_%d'):format(stamp, idSeq)
end

--- Start the clock of a recording: the shot plays from its start. live = the game's AI plays the
--- actors that have a route (except = { [actor id] = true } are left alone).
local function startClock(rec, shot, except)
    TL.Stop()
    if not TL.Play(shot, 0.0, false, true) then return false end
    if Config.Actors.RestartOnPlay then A.Restart() end
    -- whoever the kept recording moves is replayed; the others are played live by the game's AI
    local skip = rec.old and T.Held(shot) or {}
    for id in pairs(except or {}) do skip[id] = true end
    MO.Start('shot', skip)
    notifyState()
    return true
end

-- Your own performance ---------------------------------------------------------------------------

--- The user gets the game back and stands in for one actor: on foot at its place, or at the
--- wheel of the vehicle itself. A countdown, then the shot starts.
local function beginPerform(rec, a)
    local Ss = Cine.Session
    local ped = PlayerPedId()
    local e = A.GetEntity(a.id)
    local c = GetEntityCoords(ped)
    rec.back = { c.x, c.y, c.z, GetEntityHeading(ped) }
    rec.phase = 'countdown'
    Ss.perform = true
    Cine.Input.SetClean(true)
    RenderScriptCams(false, false, 0, true, false)
    ClearFocus()
    FreezeEntityPosition(ped, false)
    local held
    if a.kind == 'vehicle' then
        MO.Forget(a.id)                 -- the driver made for it gives up the seat
        FreezeEntityPosition(e, false)
        SetVehicleDoorsLocked(e, 1)
        SetVehicleHandbrake(e, false)
        SetVehicleEngineOn(e, true, true, false)
        SetPedIntoVehicle(ped, e, -1)
        held = e
        rec.src[a.id] = e
    else
        SetEntityVisible(e, false, false)
        SetEntityCollision(e, false, false)
        SetEntityCoordsNoOffset(ped, a.pos[1] + 0.0, a.pos[2] + 0.0, a.pos[3] + 0.0, false, false, false)
        SetEntityHeading(ped, a.rot[3] + 0.0)
        held = ped
        rec.src[a.id] = ped
    end
    FreezeEntityPosition(held, true)    -- until the countdown is over
    local token = Ss.token
    CreateThread(function()
        for n = Config.Take.Countdown, 1, -1 do
            rec.count = n
            notifyState()
            Wait(1000)
            if Ss.token ~= token or T.rec ~= rec then return end
        end
        rec.count = nil
        if DoesEntityExist(held) then FreezeEntityPosition(held, false) end
        local shot = St.GetShot(rec.shotId)
        rec.phase = 'rec'
        if not shot or not startClock(rec, shot, { [a.id] = true }) then T.Abort() end
    end)
end

--- The user's own character goes back where it stood and the director has the picture again.
local function endPerform(rec)
    local Ss = Cine.Session
    Ss.perform = nil
    local ped = PlayerPedId()
    local a, e = St.GetActor(rec.me), A.GetEntity(rec.me)
    if IsPedInAnyVehicle(ped, false) then ClearPedTasksImmediately(ped) end
    FreezeEntityPosition(ped, false)
    if rec.back then
        SetEntityCoordsNoOffset(ped, rec.back[1], rec.back[2], rec.back[3], false, false, false)
        SetEntityHeading(ped, rec.back[4])
    end
    if Config.Session.FreezePlayer then FreezeEntityPosition(ped, true) end
    if a and e then
        if a.kind == 'vehicle' then SetVehicleDoorsLocked(e, 2) end
        A.Show(a, e)
        MO.Home(a)
    end
    if Ss.active and not Ss.closing then
        Cine.Camera.Activate()
        Cine.Input.SetClean(false)
    end
end

-- Traffic and pedestrians ----------------------------------------------------------------------------

--- Model name of a hash, from the lists the resource ships (the document stores names).
local function nameOf(list, hash)
    local map = names[list]
    if not map then
        map = {}
        for _, it in ipairs(Cine.List(list)) do
            local nm = type(it) == 'table' and it.name or it
            if type(nm) == 'string' then map[GetHashKey(nm)] = nm end
        end
        names[list] = map
    end
    return map[hash]
end

local function vehicleName(hash)
    local nm = nameOf('full/vehicles', hash)
    if nm then return nm end
    local shown = GetDisplayNameFromVehicleModel(hash)
    nm = type(shown) == 'string' and shown:lower() or nil
    if nm and GetHashKey(nm) == hash and S.Ident(nm, 64) then return nm end
    return nil
end

local function lookOf(e)
    local c, p = {}, {}
    for comp = 0, 11 do
        c[#c + 1] = GetPedDrawableVariation(e, comp)
        c[#c + 1] = GetPedTextureVariation(e, comp)
    end
    for _, prop in ipairs(PROPS) do
        p[#p + 1] = GetPedPropIndex(e, prop)
        p[#p + 1] = math.max(GetPedPropTextureIndex(e, prop), 0)
    end
    return { c = c, p = p }
end

--- Dress a ped as a captured pedestrian was dressed.
function T.Dress(e, look)
    if type(look) ~= 'table' then return end
    for comp = 0, 11 do
        SetPedComponentVariation(e, comp, look.c[comp * 2 + 1], look.c[comp * 2 + 2], 0)
    end
    for i, prop in ipairs(PROPS) do
        local idx = look.p[i * 2 - 1]
        if idx >= 0 then SetPedPropIndex(e, prop, idx, look.p[i * 2], true) else ClearPedProp(e, prop) end
    end
end

--- The vehicles and pedestrians of the game near the camera, nearest first, at most `room`.
--- Never the user, other players or what they drive, and nothing the director made itself.
local function scanWorld(room)
    local cam = Cine.Camera.state.pos
    local far2 = Config.Take.WorldRadius ^ 2
    local own = {}
    for _, e in pairs(A.ent) do own[e] = true end
    for _, a in ipairs(St.project.actors) do
        local d = MO.DriverEntity(a.id)
        if d then own[d] = true end
    end
    for _, g in ipairs(gone) do own[g.e] = true end    -- captured before: not twice
    local me = PlayerPedId()
    own[me] = true
    local mine = GetVehiclePedIsIn(me, false)
    if mine ~= 0 then own[mine] = true end

    local function near(e)
        local c = GetEntityCoords(e)
        local dx, dy, dz = c.x - cam[1], c.y - cam[2], c.z - cam[3]
        local d = dx * dx + dy * dy + dz * dz
        return d <= far2 and d or nil
    end

    local found = {}
    for _, v in ipairs(GetGamePool('CVehicle')) do
        local d = not own[v] and near(v) or nil
        local driver = d and GetPedInVehicleSeat(v, -1) or 0
        if d and not (driver ~= 0 and IsPedAPlayer(driver)) then
            local model = vehicleName(GetEntityModel(v))
            if model then found[#found + 1] = { e = v, kind = 'vehicle', model = model, d = d } end
        end
    end
    for _, pd in ipairs(GetGamePool('CPed')) do
        if not own[pd] and not IsPedAPlayer(pd) and not IsPedDeadOrDying(pd, true) and not IsPedInAnyVehicle(pd, false) then
            local d = near(pd)
            local model = d and nameOf('full/peds', GetEntityModel(pd)) or nil
            if model then found[#found + 1] = { e = pd, kind = 'ped', model = model, d = d } end
        end
    end
    table.sort(found, function(x, y) return x.d < y.d end)

    local out = {}
    for _, it in ipairs(found) do
        if #out >= room then break end
        it.tr = newTrack(it.kind)
        out[#out + 1] = it
        if it.kind == 'vehicle' then    -- whoever sits in it comes along
            local seats = GetVehicleModelNumberOfSeats(GetEntityModel(it.e))
            for idx = -1, seats - 2 do
                local pd = GetPedInVehicleSeat(it.e, idx)
                if pd ~= 0 and DoesEntityExist(pd) and not own[pd] and not IsPedAPlayer(pd) then
                    local model = #out < room and nameOf('full/peds', GetEntityModel(pd)) or nil
                    if model then
                        out[#out + 1] = { e = pd, kind = 'ped', model = model, tr = newTrack('ped'), veh = it, idx = idx }
                    else
                        it.extra = it.extra or {}
                        it.extra[#it.extra + 1] = pd    -- no room for it: it is hidden with its vehicle
                    end
                end
            end
        end
    end
    -- loose things on the street (cones, bins, boxes) are followed too; they only become actors
    -- when something moved them during the shot
    local things = {}
    for _, o in ipairs(GetGamePool('CObject')) do
        if not own[o] and not IsEntityAttached(o) then
            local d = near(o)
            local model = d and nameOf('full/objects', GetEntityModel(o)) or nil
            if model then things[#things + 1] = { e = o, kind = 'prop', model = model, d = d } end
        end
    end
    table.sort(things, function(x, y) return x.d < y.d end)
    for i = 1, math.min(#things, Config.Take.WorldProps) do
        things[i].tr = newTrack('prop')
        out[#out + 1] = things[i]
    end
    -- what they look like, taken now: they may be gone when the shot ends
    for _, it in ipairs(out) do
        if it.kind == 'vehicle' then
            local ok, props = pcall(Modules.GetVehicleProperties, it.e)
            if ok and type(props) == 'table' then it.props = props end
        elseif it.kind == 'ped' then
            it.look = lookOf(it.e)
        end
    end
    return out
end

--- The captured street entities become actors of the project (vehicles first, their people sit
--- in them, then the street props that were knocked about); keep(id, track) is called for each
--- that moved. Returns how many were added.
local function adopt(rec, keep)
    local n = 0
    for pass = 1, 3 do
        local raws, items = {}, {}
        local want = pass == 1 and 'vehicle' or (pass == 2 and 'ped' or 'prop')
        local label = _L(pass == 1 and 'take_name_car' or (pass == 2 and 'take_name_ped' or 'take_name_prop'))
        for _, w in ipairs(rec.world) do
            local s = w.tr.s
            if w.kind == want and #s >= STRIDE[w.kind] and (not w.veh or w.veh.actor) and (want ~= 'prop' or moved(w.tr)) then
                local raw
                if w.kind == 'prop' then
                    raw = { kind = 'prop', model = w.model, name = label .. ' ' .. (#raws + 1), pos = { s[1], s[2], s[3] }, rot = { s[4], s[5], s[6] }, dyn = true }
                elseif w.kind == 'vehicle' then
                    raw = { kind = 'vehicle', model = w.model, name = label .. ' ' .. (#raws + 1), pos = { s[1], s[2], s[3] }, rot = { s[4], s[5], s[6] }, props = w.props }
                else
                    raw = { kind = 'ped', model = w.model, name = label .. ' ' .. (#raws + 1), pos = { s[1], s[2], s[3] }, rot = { 0.0, 0.0, s[4] }, look = w.look,
                        seat = w.veh and { veh = w.veh.actor.id, idx = w.idx } or nil }
                end
                if S.Actor(raw, 'act_0') then      -- only what the document accepts: the order below must hold
                    raws[#raws + 1] = raw
                    items[#items + 1] = w
                end
            end
        end
        local added = #raws > 0 and St.ActorsInsert(raws) or {}
        for i, a in ipairs(added) do
            local w = items[i]
            w.actor = a
            n = n + 1
            if moved(w.tr) then keep(a.id, w.tr) end
            gone[#gone + 1] = { e = w.e, id = a.id }
            for _, x in ipairs(w.extra or {}) do gone[#gone + 1] = { e = x, id = a.id } end
        end
    end
    return n
end

--- Captured street entities keep living their own life (they are never deleted: other players
--- still see them). On this client they are not drawn and nothing of the scene bumps into them;
--- the actors that were made of them are what the picture shows. When such an actor leaves the
--- project (deleted, or the capture undone) its original is drawn again.
local function hideGone(now)
    local pairUp = now - goneAt >= 500
    if pairUp then goneAt = now end
    for i = #gone, 1, -1 do
        local g = gone[i]
        if not DoesEntityExist(g.e) or not St.GetActor(g.id) then
            table.remove(gone, i)
        else
            SetEntityLocallyInvisible(g.e)
            if pairUp then
                for _, ae in pairs(A.ent) do
                    if DoesEntityExist(ae) then SetEntityNoCollisionEntity(g.e, ae, false) end
                end
            end
        end
    end
end

-- Start / finish -----------------------------------------------------------------------------------

--- The props that were left to the physics stand fixed on their staging again (the ones that
--- moved are put on their recorded pose by the next frame).
local function fixProps(rec)
    for _, id in ipairs(rec.loose) do
        local a = St.GetActor(id)
        if a and A.GetEntity(id) then MO.Home(a) end
    end
end

--- Record the current shot. mode = 'actors' | 'perform' (actorId = whom the user plays) | 'world'.
function T.Record(mode, actorId)
    local Ss = Cine.Session
    local p, shot = St.project, St.CurrentShot()
    if not Ss.active or not p or not shot then return false end
    if T.rec or Ss.rec or Ss.seq or TL.playing or TL.preloading then Cine.Notify(_L('take_busy'), 'error'); return false end
    if #shot.keys < 2 or TL.Duration(shot) <= 0.0 then Cine.Notify(_L('need_keys'), 'error'); return false end

    local me = nil
    if mode == 'perform' then
        me = St.GetActor(actorId)
        if not me or me.kind == 'prop' or me.hidden or me.seat or not A.GetEntity(me.id) then Cine.Notify(_L('take_need_actor'), 'error'); return false end
        if me.kind == 'vehicle' then
            for _, b in ipairs(p.actors) do
                if b.seat and b.seat.veh == me.id and b.seat.idx == -1 then Cine.Notify(_L('seat_full'), 'error'); return false end
            end
        end
    end

    local old = T.Get(shot)
    -- 'actors' plays everyone live again; the other two keep what is recorded and add to it
    if mode == 'actors' then old = nil end
    local rec = {
        mode = mode, shotId = shot.id, hz = Config.Take.Hz, phase = 'rec', n = 0, t = 0.0,
        tracks = {}, src = {}, loose = {}, old = old, oldRef = old and shot.take or nil, me = me and me.id or nil,
    }
    if mode == 'world' then
        local room = math.min(Config.Take.WorldMax, Config.Actors.Max - #p.actors)
        rec.world = room > 0 and scanWorld(room) or {}
        if #rec.world == 0 then
            Cine.Notify(_L(room > 0 and 'take_world_none' or 'max_actors'), 'error')
            return false
        end
    end

    Cine.Gizmo.Stop()
    Cine.Placer.Stop(true)
    MO.PickStop()
    MO.Reset()
    St.LayoutFor(shot.id)
    driving, pose = nil, {}
    local held = old and T.Held(shot) or {}
    for _, a in ipairs(p.actors) do
        local e = A.GetEntity(a.id)
        if e then
            MO.Home(a)      -- everyone starts from the staging of the shot
            -- sampled: whoever is not replayed from the recording that is kept
            if not a.hidden and (a.id == rec.me or not held[a.id]) and (a.kind ~= 'prop' or a.dyn) then
                rec.src[a.id] = e
                rec.tracks[a.id] = newTrack(trackKind(a))
                if a.kind == 'prop' then
                    -- it may be knocked over: the game's physics has it while the shot is recorded
                    FreezeEntityPosition(e, false)
                    SetEntityDynamic(e, true)
                    ActivatePhysics(e)
                    rec.loose[#rec.loose + 1] = a.id
                end
            end
        end
    end

    T.rec = rec
    if me then
        beginPerform(rec, me)
    elseif not startClock(rec, shot, nil) then
        T.rec = nil
        return false
    end
    notifyState()
    return true
end

--- The recording ends here and is kept (the user stopped it, or the shot reached its end).
local function finish(rec, shot)
    T.rec = nil
    if rec.me then endPerform(rec) end
    MO.Reset()
    fixProps(rec)

    local tracks, ids = {}, {}
    local function keep(id, tr)
        if not tracks[id] then ids[#ids + 1] = id end
        tracks[id] = tr
    end
    if rec.old then     -- what was replayed stays as it was
        for _, id in ipairs(rec.oldRef.ids) do
            local tr = rec.old.tracks[id]
            if tr and id ~= rec.me and St.GetActor(id) then keep(id, tr) end
        end
    end
    for id, tr in pairs(rec.tracks) do
        if moved(tr) then keep(id, tr) end
    end
    local added = rec.world and adopt(rec, keep) or 0

    local take, enc = nil, nil
    if #ids > 0 then
        table.sort(ids, function(x, y)      -- vehicles first: the peds sit in them
            local vx, vy = tracks[x].kind == 'vehicle', tracks[y].kind == 'vehicle'
            if vx ~= vy then return vx end
            return x < y
        end)
        take = S.Take({ id = newId(), hz = rec.hz, len = rec.t, tracks = tracks })
        enc = take and json.encode(take) or nil
        if enc and #enc > Config.Storage.MaxTakeBytes then
            Cine.Notify(_L('take_too_large'), 'error')
            take = nil
        end
    end
    if take then
        data[take.id] = take
        St.ShotTake(shot.id, { id = take.id, len = take.len, ids = ids })
        unsent[take.id] = { tries = 0, enc = enc }
        upload(take.id)
        T.SyncDrivers()
        Cine.Notify(_L('take_done', ('%.1f'):format(take.len), #ids), 'success')
    elseif added == 0 then
        Cine.Notify(_L('take_empty'), 'info')
    end
    if added > 0 then Cine.Notify(_L('take_world_done', added), 'success') end
    St.PushNow()
    notifyState()
    return take ~= nil
end

--- Stop recording and keep what there is (Backspace while performing, the Stop button).
function T.Stop()
    local rec = T.rec
    if not rec then return false end
    if rec.phase ~= 'rec' then T.Abort(); return true end
    TL.Pause()      -- the next frame sees the clock standing and finishes
    return true
end

--- Stop recording and keep nothing (the shot changed, the director closes).
function T.Abort()
    local rec = T.rec
    if not rec then return end
    T.rec = nil
    if rec.me then pcall(endPerform, rec) end
    MO.Reset()
    pcall(fixProps, rec)
    if TL.playing then TL.Pause() end
    if Cine.Session.active and not Cine.Session.closing then notifyState() end
end

--- Remove the recording of a shot: it plays live again. (The file stays until the project is
--- opened the next time, so an undo can bring it back.)
function T.Delete(shotId)
    local shot = St.GetShot(shotId)
    if not shot or not shot.take or T.rec then return false end
    St.ShotTake(shotId, false)
    if driving == shotId then release() end
    T.SyncDrivers()
    Cine.Notify(_L('take_deleted'), 'info')
    return true
end

--- Vehicles get or lose the driver that sits in them while they move (Cine.Motion.SyncDriver).
function T.SyncDrivers()
    local p = St.project
    if not p then return end
    local token = Cine.Session.token
    CreateThread(function()
        for _, a in ipairs(p.actors) do
            if Cine.Session.token ~= token or St.project ~= p then return end
            if a.kind == 'vehicle' and A.GetEntity(a.id) then pcall(MO.SyncDriver, a) end
        end
    end)
end

-- Per frame ----------------------------------------------------------------------------------------

local function recordFrame(rec, shot)
    if rec.phase ~= 'rec' then return end       -- still counting down
    if not shot or shot.id ~= rec.shotId then T.Abort(); return end
    local t = TL.t
    if rec.old then apply(rec.old, rec.oldRef, t, TL.playing, rec.me and { [rec.me] = true } or nil) end
    -- sample i is the pose at second i / hz of the shot
    local want = math.floor(math.min(t, Config.Take.MaxSeconds) * rec.hz) + 1
    while rec.n < want do
        rec.n = rec.n + 1
        for id, e in pairs(rec.src) do push(rec.tracks[id], e, St.GetActor(id)) end
        if rec.world then
            for _, w in ipairs(rec.world) do push(w.tr, w.e, nil) end
        end
    end
    if t > rec.t then rec.t = math.min(t, Config.Take.MaxSeconds) end
    if not TL.playing and not TL.preloading then finish(rec, shot) end
end

--- Every frame of a session, right after the timeline moved its clock.
function T.Tick(shot)
    local now = GetGameTimer()
    hideGone(now)
    retry(now)
    local rec = T.rec
    if rec then recordFrame(rec, shot); return end
    -- the actors are where the playhead is, also while the camera flies free: a new key is framed
    -- on what the shot shows at that moment. (The playhead belongs to the current shot.)
    local take = T.Get(shot)
    if take and MO.mode ~= 'preview' then
        if driving and driving ~= shot.id then release() end    -- another shot: its own poses
        driving = shot.id
        apply(take, shot.take, TL.t, TL.playing, nil)
    elseif driving then
        release()
    end
end

--- Session close: nothing of this session is left.
function T.Clear()
    T.Abort()
    data, unsent, owner = {}, {}, nil
    driving, pose, gone = nil, {}, {}
end
