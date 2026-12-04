-- Actors that move during a shot: a ped walks or runs to a point, a vehicle is driven there by a
-- driver ped that sits in it for as long as the vehicle has a move.
-- The game's own AI does the moving (path finding, steering, walk cycles), so the motion looks
-- natural but its timing is approximate: it starts with the shot and cannot be scrubbed. Whenever
-- the shot is not playing from its start, everyone stands at the start pose again.
Cine.Motion = { mode = nil, pickId = nil }   -- mode: 'shot' | 'preview' | nil, pickId: anchor while a destination is picked
local MO = Cine.Motion
local M = CineMath

local NO_HEADING = 40000.0   -- the game's "keep whatever heading you arrive with"

local run = {}        -- [actor id] = { phase = 'wait' | 'go' | 'turn' | 'done', leg, since, slowAt, at }
local drivers = {}    -- [actor id] = driver ped of a vehicle actor
local clock0 = 0      -- preview: game timer when it started
local lastT = 0.0     -- shot: playhead of the previous frame (a loop is seen as a jump back)
local skipped = nil   -- shot: { [actor id] = true } left alone by this run (a recording moves them)
local pick = nil      -- destination picking, see MO.Pick

local function notify()
    Cine.Nui.Send('state', Cine.Session.StatePayload())
end

local function pressed(c) return IsDisabledControlPressed(0, c) or IsControlPressed(0, c) end
local function justPressed(c) return IsDisabledControlJustPressed(0, c) or IsControlJustPressed(0, c) end

-- Drivers ------------------------------------------------------------------------------------------

--- The ped actor that has the driver seat of a vehicle actor, or nil.
local function seatedDriver(vehId)
    local p = Cine.Store.project
    for _, a in ipairs(p and p.actors or {}) do
        if a.seat and a.seat.veh == vehId and a.seat.idx == -1 and a.kind ~= 'vehicle' then return a end
    end
    return nil
end

--- Whether a vehicle actor goes anywhere: by a route, or by a recording of a shot.
local function driven(a)
    return a.move ~= nil or Cine.Takes.Drives(a.id)
end

--- The driver this module made for a vehicle actor (not a ped actor in the driver seat), or nil.
function MO.DriverEntity(id)
    local d = drivers[id]
    if d and DoesEntityExist(d) then return d end
    return nil
end

--- Whoever drives a vehicle actor: the ped actor in its driver seat, else the driver made for it.
local function driverOf(a)
    local actor = seatedDriver(a.id)
    if actor then return Cine.Actors.GetEntity(actor.id) end
    return MO.DriverEntity(a.id)
end

local function dropDriver(id)
    local d = drivers[id]
    drivers[id] = nil
    if d and DoesEntityExist(d) then
        SetEntityAsMissionEntity(d, true, true)
        DeleteEntity(d)
    end
end

--- Give a vehicle actor the driver it needs: none without a move, none when a ped actor has the
--- driver seat, else one made for it. Yields when a driver has to be made.
function MO.SyncDriver(a)
    if a.kind ~= 'vehicle' then return end
    if not driven(a) or seatedDriver(a.id) then dropDriver(a.id); return end
    MO.Driver(a)
end

--- The driver made for a vehicle actor that has a move; made on first use. Yields (model load).
function MO.Driver(a)
    if a.kind ~= 'vehicle' or not driven(a) or seatedDriver(a.id) then return nil end
    local d = drivers[a.id]
    if d and DoesEntityExist(d) then return d end
    if not Cine.Actors.GetEntity(a.id) then return nil end
    local hash = GetHashKey(Config.Motion.DriverModel)
    if not IsModelInCdimage(hash) then return nil end
    RequestModel(hash)
    local deadline = GetGameTimer() + Config.Actors.ModelLoadTimeoutMs
    while not HasModelLoaded(hash) and GetGameTimer() < deadline do Wait(50) end
    -- the vehicle, the move or the whole session may be gone by now; another call may have won
    local veh = Cine.Actors.GetEntity(a.id)
    d = drivers[a.id]
    if d and DoesEntityExist(d) then
        SetModelAsNoLongerNeeded(hash)
        return d
    end
    if not HasModelLoaded(hash) or not veh or Cine.Store.GetActor(a.id) ~= a or not driven(a) or seatedDriver(a.id) then
        SetModelAsNoLongerNeeded(hash)
        return nil
    end
    d = CreatePedInsideVehicle(veh, 26, hash, -1, false, false)
    SetModelAsNoLongerNeeded(hash)
    if not d or d == 0 then return nil end
    SetEntityAsMissionEntity(d, true, true)
    SetEntityInvincible(d, true)
    SetBlockingOfNonTemporaryEvents(d, true)
    SetPedKeepTask(d, true)
    SetPedCanBeDraggedOut(d, false)
    SetPedConfigFlag(d, 32, false)   -- never thrown through the windscreen
    SetDriverAbility(d, 1.0)
    if a.hidden then SetEntityVisible(d, false, false) end
    drivers[a.id] = d
    return d
end

--- An actor is gone or lost its move: its driver leaves and it is no longer tracked.
function MO.Forget(id)
    run[id] = nil
    dropDriver(id)
end

-- Running ------------------------------------------------------------------------------------------

--- Put an actor back on its start pose, standing still.
function MO.Home(a)
    local e = Cine.Actors.GetEntity(a.id)
    if not e then return end
    if not CineSchema.IsPed(a) then     -- a vehicle or a prop
        local d = driverOf(a)
        if d then ClearPedTasks(d) end
        FreezeEntityPosition(e, false)
        SetEntityVelocity(e, 0.0, 0.0, 0.0)
        Cine.Actors.Place(a, e)
        FreezeEntityPosition(e, true)
    else
        local veh = a.seat and Cine.Actors.GetEntity(a.seat.veh) or nil
        FreezeEntityPosition(e, false)
        if veh and GetPedInVehicleSeat(veh, a.seat.idx) == e then
            ClearPedTasks(e)                -- still in its seat: it only stops what it was doing
        else
            ClearPedTasksImmediately(e)
            Cine.Actors.Place(a, e)
        end
        FreezeEntityPosition(e, not Cine.Actors.Seated(a))
    end
end

--- Send an actor on leg `leg` of its move.
local function go(a, e, r, leg)
    local mv, cfg = a.move, Config.Motion
    local pt = mv.pts[leg]
    local last = leg == #mv.pts
    r.phase, r.leg, r.since, r.slowAt = 'go', leg, GetGameTimer(), nil
    if a.kind == 'vehicle' then
        local d = driverOf(a)
        if not d then r.phase = 'done'; return end   -- its driver never loaded
        FreezeEntityPosition(d, false)
        FreezeEntityPosition(e, false)
        SetVehicleEngineOn(e, true, true, false)
        SetVehicleHandbrake(e, false)
        TaskVehicleDriveToCoord(d, e, pt[1] + 0.0, pt[2] + 0.0, pt[3] + 0.0, mv.speed / 3.6, 0, GetEntityModel(e),
            cfg.DriveModes[mv.path] or cfg.DriveModes.direct, cfg.StopRange + 0.0, true)
        return
    end
    FreezeEntityPosition(e, false)
    local ratio = cfg.Gait[mv.gait] or 1.0
    local heading = (last and mv.heading) or NO_HEADING
    local z = pt[3] - 1.0   -- points are stored at the height a ped's origin stands at
    if mv.path == 'direct' then
        TaskGoStraightToCoord(e, pt[1] + 0.0, pt[2] + 0.0, z, ratio + 0.0, -1, heading + 0.0, 0.1)
    else
        TaskFollowNavMeshToCoord(e, pt[1] + 0.0, pt[2] + 0.0, z, ratio + 0.0, -1, 0.25, 0, heading + 0.0)
    end
end

--- A seated ped gets out of its vehicle; it walks on once it stands outside.
local function leave(a, e, r)
    local veh = Cine.Actors.GetEntity(a.seat.veh)
    if not veh or not IsPedInAnyVehicle(e, false) then go(a, e, r, 1); return end
    FreezeEntityPosition(e, false)
    TaskLeaveVehicle(e, veh, 0)
    r.phase, r.since = 'exit', GetGameTimer()
end

--- The ped is there: its emote starts where it stands.
local function emote(a, r)
    r.phase = 'done'
    if not a.anim and not a.scenario then return end
    CreateThread(function()
        local ok, err = pcall(Cine.Actors.PlayAnim, a, true)
        if not ok then Cine.Err('arrival emote of %s failed: %s', tostring(a.id), tostring(err)) end
    end)
end

local function finish(a, e, r)
    if a.kind == 'vehicle' then
        SetVehicleHandbrake(e, true)
        r.phase = 'done'
        return
    end
    local mv = a.move
    if mv.heading and math.abs(M.AngleDelta(GetEntityHeading(e), mv.heading)) > 8.0 then
        TaskAchieveHeading(e, mv.heading + 0.0, Config.Motion.TurnMs)
        r.phase, r.at = 'turn', GetGameTimer() + Config.Motion.TurnMs
    else
        emote(a, r)
    end
end

--- One frame of an actor on its way: next leg near a waypoint, done when it stands at the
--- destination, and give up on a leg when it has not moved for a while (blocked, no path).
local function advance(a, e, r)
    local mv, cfg = a.move, Config.Motion
    local pt = mv.pts[r.leg]
    local c = GetEntityCoords(e)
    local dx, dy = c.x - pt[1], c.y - pt[2]
    local dist = math.sqrt(dx * dx + dy * dy)
    local speed = GetEntitySpeed(e)
    local veh = a.kind == 'vehicle'
    local last = r.leg == #mv.pts
    local now = GetGameTimer()

    if not last then
        local pass = veh and math.max(cfg.VehiclePass, speed * 0.8) or cfg.PedPass
        if dist <= pass then go(a, e, r, r.leg + 1); return end
    end
    if speed < 0.15 then r.slowAt = r.slowAt or now else r.slowAt = nil end
    if now - r.since < 800 then return end   -- it needs a moment to get going
    local still = r.slowAt and (now - r.slowAt) or 0
    if last and dist <= (veh and cfg.StopRange + 1.5 or cfg.Arrive) and still > 200 then
        finish(a, e, r)
    elseif still > cfg.StuckMs then
        if last then finish(a, e, r) else go(a, e, r, r.leg + 1) end
    end
end

--- Everyone back to the start pose; nothing runs any more.
function MO.Reset()
    if not MO.mode and next(run) == nil then return end
    for id in pairs(run) do
        local a = Cine.Store.GetActor(id)
        if a then MO.Home(a) end
    end
    run = {}
    MO.mode = nil
    notify()
end

--- Start the moves from the start poses. mode = 'shot' (delays count on the playhead, follows
--- the timeline) or 'preview' (delays count from now, runs until MO.Reset). Returns whether
--- anything moves. except = { [actor id] = true }: those are left alone (the user plays them).
function MO.Start(mode, except)
    local p = Cine.Store.project
    if not p then return false end
    MO.PickStop()
    MO.Reset()
    local n = 0
    for _, a in ipairs(p.actors) do
        if a.move and not a.hidden and not (except and except[a.id]) and Cine.Actors.GetEntity(a.id) then
            MO.Home(a)
            run[a.id] = { phase = 'wait', leg = 0 }
            n = n + 1
        end
    end
    if n == 0 then return false end
    MO.mode = mode == 'preview' and 'preview' or 'shot'
    skipped = except
    clock0, lastT = GetGameTimer(), 0.0
    notify()
    return true
end

--- Per frame while a session runs.
function MO.Tick()
    MO.PickTick()
    if not MO.mode then return end
    local TL = Cine.Timeline
    local gate   -- seconds on the clock the delays count on; -1 = the clock is not running
    if MO.mode == 'shot' then
        if TL.playing then
            if TL.t + 0.25 < lastT then MO.Start('shot', skipped); return end   -- the shot looped
            lastT = TL.t
            gate = TL.t
        elseif TL.preloading then
            gate = -1.0
        else
            local shot = Cine.Store.GetShot(TL.shotId)
            local dur = shot and TL.Duration(shot) or 0.0
            -- paused, stopped or scrubbed: back to the start. On the last frame (the shot ended,
            -- the tail of a recording) whoever is under way finishes.
            if TL.t < dur - 0.02 then MO.Reset(); return end
            gate = -1.0
        end
    else
        gate = (GetGameTimer() - clock0) / 1000.0
    end

    for id, r in pairs(run) do
        local a, e = Cine.Store.GetActor(id), Cine.Actors.GetEntity(id)
        if not a or not a.move or not e then
            run[id] = nil
        elseif r.phase == 'wait' then
            local ready = gate >= a.move.delay
            local ride = a.seat and run[a.seat.veh] or nil
            if ride then
                -- its vehicle is on the way: it gets out after the arrival, the delay counts from there
                if ride.phase ~= 'done' then
                    ready = false
                else
                    r.at = r.at or GetGameTimer()
                    ready = (GetGameTimer() - r.at) / 1000.0 >= a.move.delay
                end
            end
            if ready then
                if a.seat then leave(a, e, r) else go(a, e, r, 1) end
            end
        elseif r.phase == 'exit' then
            if not IsPedInAnyVehicle(e, false) or GetGameTimer() - r.since > 6000 then go(a, e, r, 1) end
        elseif r.phase == 'go' then
            advance(a, e, r)
        elseif r.phase == 'turn' then
            if GetGameTimer() >= r.at then emote(a, r) end
        end
    end
end

--- Session close / project switch: forget everything (the entities are removed by Cine.Actors).
function MO.Clear()
    pick, MO.pickId = nil, nil
    run = {}
    MO.mode = nil
    local ids = {}
    for id in pairs(drivers) do ids[#ids + 1] = id end
    for _, id in ipairs(ids) do MO.Forget(id) end
end

-- Paths in the world -------------------------------------------------------------------------------

local function ring(x, y, z, size, alpha)
    local c = Config.Motion.Color
    DrawMarker(25, x, y, z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, size, size, 1.0, c[1], c[2], c[3], alpha, false, false, 2, false, nil, nil, false)
end

--- Line from point to point at knee height, a ring on the last one and a tick for the heading.
local function drawPath(a, from, pts, heading, alpha)
    local c = Config.Motion.Color
    local lift = a.kind == 'vehicle' and 0.3 or 0.9
    local px, py, pz = from[1], from[2], from[3] - lift
    for i, p in ipairs(pts) do
        local z = p[3] - lift
        DrawLine(px, py, pz + 0.12, p[1], p[2], z + 0.12, c[1], c[2], c[3], alpha)
        ring(p[1], p[2], z + 0.04, i == #pts and 0.9 or 0.4, alpha)
        px, py, pz = p[1], p[2], z
    end
    if heading then
        local hr = math.rad(heading)
        DrawLine(px, py, pz + 0.12, px - math.sin(hr) * 1.2, py + math.cos(hr) * 1.2, pz + 0.12, c[1], c[2], c[3], alpha)
    end
end

--- Where an actor's route starts: its pose, or for a seated ped next to where its vehicle ends up.
local function origin(a)
    local veh = a.seat and Cine.Store.GetActor(a.seat.veh) or nil
    if not veh then return a.pos end
    local p = veh.move and veh.move.pts[#veh.move.pts] or veh.pos
    return { p[1] + 1.5, p[2], p[3] + 0.4 }
end

--- Draw the routes of the actors picked in the panel. show = false in clean view, during
--- playback and while recording. Call every frame.
function MO.Draw(show)
    if not show or pick then return end
    for _, id in ipairs(Cine.Actors.selected) do
        local a = Cine.Store.GetActor(id)
        if a and a.move then drawPath(a, origin(a), a.move.pts, a.move.heading, 200) end
    end
end

-- Picking a destination ----------------------------------------------------------------------------
-- Like the mouse placer, but the actors stay where they are: rings show where each one will end
-- up. The first actor (the anchor) goes to the mouse, the others keep their place in the
-- formation. The wheel turns the formation and sets the heading they end with. Left click sets
-- the destination; Shift + click adds a waypoint on the way and keeps picking.

--- Start picking for one actor id or a list. Asking again for the same selection cancels.
function MO.Pick(ids)
    if type(ids) ~= 'table' then ids = { ids } end
    local list, seen = {}, {}
    for _, id in ipairs(ids) do
        local a = Cine.Store.GetActor(id)
        if a and a.kind ~= 'prop' and not seen[id] then
            seen[id] = true
            list[#list + 1] = a
        end
    end
    if #list == 0 then return false end
    if pick then
        local same = MO.pickId == list[1].id and #pick.members == #list
        MO.PickStop()
        if same then return true end
    end
    Cine.Gizmo.Stop()
    Cine.Placer.Stop(true)
    MO.Reset()
    local anchor = list[1]
    local base = origin(anchor)
    local members = {}
    for i, a in ipairs(list) do
        local e = Cine.Actors.GetEntity(a.id)
        local from = origin(a)
        members[i] = {
            id = a.id, pts = {},
            dx = from[1] - base[1], dy = from[2] - base[2],
            lift = a.kind ~= 'vehicle' and 1.0 or (e and M.Clamp(GetEntityHeightAboveGround(e), 0.1, 2.0) or 0.8),
        }
    end
    pick = { members = members, turn = 0.0, turned = false, since = GetGameTimer(), hit = nil }
    MO.pickId = anchor.id
    notify()
    return true
end

function MO.PickStop()
    if not pick then return end
    pick, MO.pickId = nil, nil
    notify()
end

--- Where every member would stand for the point under the mouse: { { x, y, z } } (z = origin height).
local function targets()
    local out = {}
    local dr = math.rad(pick.turn)
    local c, s = math.cos(dr), math.sin(dr)
    local hx, hy, hz = pick.hit[1], pick.hit[2], pick.hit[3]
    for i, m in ipairs(pick.members) do
        local x, y = hx + m.dx * c - m.dy * s, hy + m.dx * s + m.dy * c
        local ground = hz
        if i > 1 then ground = Cine.Ground(x, y, hz + 2.0) or hz end
        out[i] = { x, y, ground + m.lift }
    end
    return out
end

--- Write what was picked to the actors and end picking.
local function commit()
    local St = Cine.Store
    local turned, turn, members = pick.turned, pick.turn, pick.members
    pick, MO.pickId = nil, nil
    for _, m in ipairs(members) do
        local a = St.GetActor(m.id)
        if a and #m.pts > 0 then
            St.ActorMove(m.id, { pts = m.pts, heading = turned and ((a.rot[3] + turn) % 360.0) or false })
        end
    end
    notify()
end

function MO.PickTick()
    if not pick then return end
    local St = Cine.Store
    if not St.GetActor(MO.pickId) then MO.PickStop(); return end
    for i = #pick.members, 2, -1 do
        if not St.GetActor(pick.members[i].id) then table.remove(pick.members, i) end
    end
    local I, K, cfg = Cine.Input, Config.Controls, Config.Placer
    local free = not I.overUi and not I.typing

    if free then
        local step = (pressed(K.Fast) and cfg.TurnFast) or (pressed(K.Slow) and cfg.TurnFine) or cfg.Turn
        if justPressed(K.ScrollUp) then pick.turn, pick.turned = (pick.turn + step) % 360.0, true end
        if justPressed(K.ScrollDown) then pick.turn, pick.turned = (pick.turn - step) % 360.0, true end
        pick.hit = Cine.Placer.Probe(17, 0) or pick.hit   -- peds and vehicles are never a surface
    end

    local tg = pick.hit and targets() or nil
    for i, m in ipairs(pick.members) do
        local a = St.GetActor(m.id)
        local heading = pick.turned and ((a.rot[3] + pick.turn) % 360.0) or nil
        if #m.pts > 0 then drawPath(a, origin(a), m.pts, nil, 200) end
        if tg then drawPath(a, m.pts[#m.pts] or origin(a), { tg[i] }, a.kind ~= 'vehicle' and heading or nil, i == 1 and 230 or 150) end
    end

    -- left click on the picture (not the click that started the picking)
    if tg and free and GetGameTimer() - pick.since > 250 and IsDisabledControlJustPressed(0, K.Place) then
        local more = pressed(K.Fast)
        for i, m in ipairs(pick.members) do m.pts[#m.pts + 1] = tg[i] end
        if more and #pick.members[1].pts < Config.Motion.MaxPoints then
            pick.since = GetGameTimer()
        else
            commit()
        end
    end
end
