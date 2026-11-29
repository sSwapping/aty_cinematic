// Estimates for an actor's move during a shot. The game's AI does the moving, so these are rough:
// good enough to size a bar on the timeline and to warn when a move will not fit in the shot.
// `actors` = all actors of the project: a seated ped starts where its vehicle ends up.
const PED_SPEED = { walk: 1.4, run: 3.8, sprint: 6.4 } // m/s on flat ground

const vehicleOf = (a, actors) => (a && a.seat && actors ? actors.find((x) => x.id === a.seat.veh && x.kind === 'vehicle') || null : null)

/** Where the route starts: the actor's pose, or next to where its vehicle ends up. */
export const moveOrigin = (a, actors) => {
  const veh = vehicleOf(a, actors)
  if (!veh) return a.pos
  const p = veh.move ? veh.move.pts[veh.move.pts.length - 1] : veh.pos
  return [p[0] + 1.5, p[1], p[2]]
}

/** Length of the route in metres: start, waypoints, destination. */
export const moveLength = (a, actors) => {
  if (!a || !a.move) return 0
  let d = 0
  let p = moveOrigin(a, actors)
  for (const q of a.move.pts) {
    d += Math.hypot(q[0] - p[0], q[1] - p[1])
    p = q
  }
  return d
}

/** Seconds the move takes, from setting off to standing at the destination. */
export const moveTime = (a, actors) => {
  const len = moveLength(a, actors)
  if (!len) return 0
  if (a.kind === 'vehicle') {
    const v = Math.max(a.move.speed / 3.6, 1)
    return len / v + v / 6 // time lost pulling away and braking
  }
  return len / (PED_SPEED[a.move.gait] || PED_SPEED.walk) + 0.5 + (vehicleOf(a, actors) ? 2 : 0) // getting out
}

/** Second of the shot at which the actor sets off: a ped in a moving vehicle waits for the arrival. */
export const moveStart = (a, actors) => {
  const veh = vehicleOf(a, actors)
  return (veh && veh.move ? veh.move.delay + moveTime(veh, actors) : 0) + a.move.delay
}
