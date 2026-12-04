# aty_cinematic

A cinematic director for FiveM: fly a free camera, lay keyframes on a timeline, stage actors and
lights, drop in ready-made camera moves and scenes, and record the result with the Rockstar Editor.

Everything runs on the client of the person filming. Actors and lights are local, so nothing is
synced to other players.

## Features

**Camera**
- Free, orbit and follow rigs with adjustable glide and look smoothing.
- Keyframe timeline per shot: position, rotation, field of view, depth of field, weather and time.
- One speed curve for the whole camera, so it keeps moving through keyframes instead of stopping
  at each one. Per-key easing, including a bezier editor.
- Keys taken in the orbit rig travel on an arc around their pivot.
- Camera path preview in the world.
- A shot can keep looking at an actor: the keyframes move the camera, the actor gives the
  direction (with adjustable lag). Fade in / fade out per shot.
- Timeline helpers: previous / next keyframe, a shot length field that retimes the whole move,
  Shift + drag to move a key together with every later one, double-click to add a key, Ctrl +
  wheel zoom, fit to width, and a lane that shows when each actor sets off.

**Camera shake**
- Presets (handheld, walk, run, vehicle, action, drone) built from fractal noise.
- Tremor that grows with camera speed, and lean: the camera banks into turns, nods when it
  speeds up or brakes, and carries weight on pans and tilts.
- Per shot, or per keyframe with blending between keys.

**Ready-made presets**
- 19 camera moves (push in, orbit, crane, dolly zoom, fly-by, top-down descent and more) that
  build their own keyframes around what the camera frames.
- 12 scene set-ups that place actors, vehicles and lights in one go, each with its own camera.
- 24 atmospheres: weather, time of day, colour filter, wind and rain in one click.

**Actors and lights**
- Peds, vehicles, props and a clone of yourself, placed with a gizmo or by pointing with the
  mouse. Props are searched by model name across every object model of the game.
- Multi-select: move a group in formation, give everyone an emote, or deal out a mix for a crowd.
- 87 emotes with categories, plus 12 two-person emotes (handshake, hug, punch) that start in step.
- Movement in the shot: point at a destination and a ped walks, runs or sprints there, a vehicle
  is driven there. Works for a whole selection in formation, with waypoints, a start delay per
  actor and an emote on arrival.
- Seats: put peds in a vehicle actor (the one in the driver seat drives it). With a destination
  of their own they get out when the vehicle has arrived and walk on.
- Staging per shot: a shot can have its own staging, so actors stand, sit, move or are hidden
  differently from shot to shot.
- Recorded performance: record what the actors do in a shot once. From then on they repeat it
  on every play, follow the playhead when you scrub, and stand still while the shot is
  not playing. You can play an actor yourself (walk or drive while the shot runs), and capture
  the traffic and pedestrians near the camera as actors that repeat what they did. A prop marked
  "Can be knocked over" is left to the game's physics while the shot is recorded and replays
  what happened to it; street props that got knocked about are captured the same way.
- Point and spot lights with colour, range, cone and shadows.

**Workflow**
- Undo / redo (Ctrl + Z, Ctrl + Y) for every project edit.
- Your own presets: save the stage as a scene (actors, lights, routes, seats, the shot's camera)
  or the current shot as a camera move, and use them again in any project. They are kept on your
  computer.
- Play all: every shot one after another, for a preview or a screen capture.

**Output**
- Rockstar Editor recording of one shot or every shot in a single clip, with a lead-in for the
  editor's watermark.
- Framing guides: rule of thirds, golden ratio, safe areas, crop frames for vertical video,
  cinema bars, level and lens readout.

## Requirements

- FiveM server, `lua54`.
- The `aty_lib` bridge library (framework, notifications, key mappings, ped helpers). It is a
  separate resource and has to start before this one.
- Node.js 20.19+ only if you want to rebuild the interface. A built copy ships in `ui/`.

Optional: if `cd_easytime` runs on the server, the director asks it to stop writing the clock and
weather while a session is open through an export named `SetExternalControl(boolean)`. Stock
`cd_easytime` does not have that export; without it the call does nothing and the sync script may
overwrite the time you set.

## Installation

1. Put the folder in your resources directory as `aty_cinematic`.
2. Add to `server.cfg`, after `aty_lib`:

   ```cfg
   ensure aty_lib
   ensure aty_cinematic
   ```

3. Restart the server or run `refresh` and `ensure aty_cinematic`.

Projects are saved on the server in `data/projects/`, recorded performances in `data/takes/`.
The server must be allowed to write there:
if the console shows `COULD NOT WRITE` when the resource starts, the lines under it say what to
check (on Linux it is almost always the owner of the resource folder).

## Usage

Open the director with `/director`. The default keys can be rebound in the FiveM key binding
settings.

| Key | Action |
| --- | --- |
| Right mouse (hold) | Fly and look around |
| W A S D, Q / E | Move, down / up |
| Mouse wheel | Speed (with Shift: field of view) |
| F | Add a keyframe at the playhead |
| Space | Play / pause |
| G | Cursor / fly |
| H | Clean view (hide the panels) |
| Delete | Delete the selected keyframe |
| Backspace | Close the director |

A first shot in four steps: fly to a start pose and press `F`, fly to the end pose and press `F`
again, press `Space` to play it, then use the record button on the timeline to capture it with
the Rockstar Editor.

## Configuration

Everything is in `config.lua`: access, camera feel, shake presets, limits, the Rockstar Editor
lead-in, key bindings and the interface language (`Config.Locale`, `'en'` or `'tr'`).

By default anyone on the server can open the director. To restrict it, set `Config.Access.Ace`
to an ACE object such as `'aty_cinematic.use'` and grant it:

```cfg
add_ace group.admin aty_cinematic.use allow
```

Ready-made content lives in plain data files:

| File | Content |
| --- | --- |
| `shared/moves.lua` | Camera moves |
| `shared/scenes.lua` | Scene set-ups |
| `shared/looks.lua` | Atmospheres |
| `lists/anims.json` | Emotes |
| `lists/shared.json` | Two-person emotes |
| `lists/peds.json`, `lists/vehicles.json`, `lists/props.json` | Models offered in the Actors panel |
| `lists/full/*.json` | Every ped, vehicle and object model name (prop search, naming captured street entities) |

Walking speeds, driving behaviour and the driver model are in `Config.Motion`. The sample rate,
the longest recording and the capture radius of recorded performances are in `Config.Take`.

## Building the interface

```bash
cd web
npm install
npm run build
```

The build writes to `ui/`, which the resource serves.

## Known limits

- Without a recorded performance, actors that move are steered by the game's own AI (path
  finding, driving). That looks natural, but the timing is approximate and cannot be scrubbed:
  they move when a shot plays from its start, and stand at their start pose otherwise. Record
  the shot (Actors panel, Recorded performance) to make it repeatable.
- A recorded performance stores where everyone is 20 times a second, not their animation. On
  replay a vehicle gets its recorded pose and speed; a ped is sent along its recorded path and
  walks it by itself (it is only put back when it strays more than `Config.Take.PedSnap`
  metres), so peds repeat a shot closely, not to the centimetre, and a paused ped stands instead
  of holding a stride. Emotes keep
  playing while the shot is paused. A recording is at most three minutes long. After changing a
  route or a start pose, record the shot again.
- A prop only moves in a recording when it is marked "Can be knocked over"; at any other time,
  and without that mark, it stays fixed where you put it. Vehicles, pedestrians and props
  captured from the street are never deleted: the originals are only hidden on your own client
  and keep living their life for everyone else.
- A vehicle that has a destination gets a driver ped (`Config.Motion.DriverModel`) unless one of
  your actors sits in the driver seat.
- Fades are drawn by the script: they show in live playback and in a screen capture, not inside a
  Rockstar Editor clip (the editor has its own fade tools). A cross-dissolve between two shots is
  not possible in game; fade out plus fade in gives a dip to black.
- Undo covers the project (shots, keys, actors, lights, scenes), not the weather and time set by
  hand in the Environment panel.
- The game's entity outline is deliberately not used to mark a selected actor. On a ped it
  crashes the game, so selection is drawn with lines instead.
- The distances of the two-person emotes are estimates; the panel has a slider to adjust them.

## License

MIT. See [LICENSE](LICENSE).
