// Power mode: sparks fly from the cursor while you type, the streak's count rides beside the cursor
// once it passes COUNT_FROM keys, and every 50 keys of an unbroken streak nudge the window. It
// imports nothing but the public SDK.
// - onTerminalInput hands it a terminal and a count at most 20 times a second while you type, and
//   never the keys. cmux arms that signal only while an app listens, so it costs nothing otherwise.
// - cmux plays the effects (effect.sparks, effect.shake): the extension draws nothing and runs
//   nothing per frame. cmux rate-limits them and plays none with Reduce Motion on.

import { cmux, onTerminalInput } from "cmux-extension-sdk"

/** A pause this long ends a streak. */
export const STREAK_GAP_MS = 1500
/** A shake every this many keys of a streak. */
export const SHAKE_EVERY = 50
/** The count shows beside the cursor from this many keys of a streak. */
export const COUNT_FROM = 10

export interface Streak {
  keys: number
  last: number
  nextShake: number
}

/** The streak after `count` keys at `now`, and whether this step reached a shake. */
export function step(streak: Streak, count: number, now: number): { streak: Streak; shake: boolean } {
  const fresh = now - streak.last > STREAK_GAP_MS
  const keys = (fresh ? 0 : streak.keys) + count
  let nextShake = fresh ? SHAKE_EVERY : streak.nextShake
  const shake = keys >= nextShake
  if (shake) nextShake = (Math.floor(keys / SHAKE_EVERY) + 1) * SHAKE_EVERY
  return { streak: { keys, last: now, nextShake }, shake }
}

/** Effects grow with the streak: small sparks for a few keys, full ones after 140. */
export function intensity(keys: number): number {
  return Math.min(1, 0.3 + keys / 200)
}

/** The value beside the cursor for a streak of `keys`: none for a short one. */
export function countText(keys: number): string | undefined {
  return keys >= COUNT_FROM ? `x${keys}` : undefined
}

const ignore = () => {}

let streak: Streak = { keys: 0, last: 0, nextShake: SHAKE_EVERY }
onTerminalInput(({ terminal, count }) => {
  const next = step(streak, count, Date.now())
  streak = next.streak
  const level = intensity(streak.keys)
  cmux.effect.sparks({ terminal, intensity: level, text: countText(streak.keys) }).catch(ignore)
  if (next.shake) cmux.effect.shake({ intensity: level }).catch(ignore)
})
