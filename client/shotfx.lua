-- What a shot does on top of its keyframes while the timeline drives the camera:
-- looking at an actor (the keys give the position, the actor gives the direction) and fading
-- from / to black at its ends.
Cine.ShotFx = {}
local FX = Cine.ShotFx
local M = CineMath

local aim = nil     -- { pitch, yaw } the camera looks along now; nil = take the target at once
local lastT = nil   -- playhead of the previous frame

--- Forget the smoothed direction (the timeline let go of the camera).
function FX.Reset()
    aim, lastT = nil, nil
end

--- Turn the evaluated camera towards the actor the shot tracks. cam is changed in place.
--- t = playhead, dt = frame time.
function FX.Track(shot, cam, t, dt)
    local tr = shot.track
    local a = tr and Cine.Store.GetActor(tr.id) or nil
    if not a or a.hidden then FX.Reset(); return end
    local p = Cine.Presets.Subject(a.id)    -- a ped's head, a vehicle's body
    local dx, dy, dz = p[1] - cam.pos[1], p[2] - cam.pos[2], p[3] + tr.lift - cam.pos[3]
    if dx * dx + dy * dy + dz * dz < 0.04 then return end
    local pitch, yaw = M.DirToRot(dx, dy, dz)
    -- the playhead jumped (scrub, loop, start): look there at once; otherwise follow with a lag
    if not aim or not lastT or math.abs(t - lastT) > 0.25 or tr.smooth <= 0.0 then
        aim = { pitch, yaw }
    else
        local k = 1.0 - math.exp(-dt / (0.02 + tr.smooth * 0.6))
        aim[1] = aim[1] + (pitch - aim[1]) * k
        aim[2] = aim[2] + M.AngleDelta(aim[2], yaw) * k    -- stays continuous: no jump at 360
    end
    lastT = t
    cam.rot[1], cam.rot[3] = aim[1], aim[2]
end

--- How black the picture is at time t of a shot that is dur long: 0 .. 1.
function FX.FadeAlpha(shot, t, dur)
    local a = 0.0
    local fi, fo = shot.fadeIn or 0.0, shot.fadeOut or 0.0
    if fi > 0.0 and t < fi then a = 1.0 - t / fi end
    if fo > 0.0 and t > dur - fo then a = math.max(a, 1.0 - (dur - t) / fo) end
    return M.Clamp(a, 0.0, 1.0)
end

--- Draw the fade of this frame (a black rectangle under the interface).
function FX.Fade(shot, t, dur)
    local a = FX.FadeAlpha(shot, t, dur)
    if a > 0.003 then DrawRect(0.5, 0.5, 1.0, 1.0, 0, 0, 0, math.floor(a * 255 + 0.5)) end
end
