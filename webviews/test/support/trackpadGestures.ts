// Trackpad input for the scroll-up duress gate (transcript-scroll-up-duress.test.ts) and the scroll-up bench's
// MODE=trackpad. Leo, 2026-12-15, scrolling up a long coordinator chat on his trackpad: "as i scroll up there's this
// hitch some kind of pagination doesn't feel smooth it snaps back a tiny bit as i scroll".
//
// A real trackpad scroll is not one wheel event a frame forever. It is a swipe: a few frames at the finger's speed,
// then momentum decaying frame by frame to under a pixel, then nothing while the finger is lifted, then the next
// swipe. The quiet frames matter: WebKit's wheel hold (virtual-core `_wheelTimer`, 150 ms) ends there, and whatever
// the list held during the swipe is written then. A driver with no quiet frames never reaches that write.
//
// Deterministic: the same seed gives the same steps (fractional, as a precise trackpad gives), and the quiet frames
// are counted in frames, sized so that even at 120 Hz they outlast the 150 ms wheel timer.

/** One wheel step a frame (px, negative is up); 0 is a frame with no wheel event. */
export type TrackpadSteps = number[];

/** Mulberry32: a small seeded PRNG, so a run's steps are the same on every host. */
export function seeded(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Frames of no wheel input after a swipe: 30 frames is 250 ms at 120 Hz, past virtual-core's 150 ms wheel hold. */
export const QUIET_FRAMES = 30;

export type Gesture = {
  /** The finger's own frames (px a frame, up) before it lifts. */
  drive: number[];
  /** The momentum's first frame (px) and its decay a frame (macOS trackpad momentum is about 0.95 at 120 Hz). */
  momentum: number;
  decay: number;
  /** Frames with no wheel after the momentum ends. */
  quiet: number;
};

/** The wheel steps of one gesture: the drive, the momentum down to under half a pixel, then the quiet frames. */
export function gestureSteps({ drive, momentum, decay, quiet }: Gesture): TrackpadSteps {
  const steps = drive.map((px) => -px);
  for (let px = momentum; px >= 0.5; px *= decay) steps.push(-Math.round(px * 64) / 64);
  for (let frame = 0; frame < quiet; frame++) steps.push(0);
  return steps;
}

/**
 * `count` swipes up, mixed as a reader mixes them: reading nudges (short drive, small momentum), ordinary swipes, and
 * flings (a fast drive and long momentum). Every step is a multiple of 1/64 px, as WebKit's layout units are.
 */
export function trackpadSwipes(count: number, seed = 0x5c0011): TrackpadSteps {
  const random = seeded(seed);
  const steps: TrackpadSteps = [];
  for (let index = 0; index < count; index++) {
    const kind = random();
    const fling = kind > 0.8;
    const nudge = kind < 0.3;
    const frames = fling
      ? 3 + Math.floor(random() * 3)
      : nudge
        ? 1 + Math.floor(random() * 2)
        : 2 + Math.floor(random() * 4);
    const speed = fling ? 180 + random() * 220 : nudge ? 6 + random() * 18 : 30 + random() * 90;
    const drive = Array.from({ length: frames }, () => Math.round(speed * (0.8 + random() * 0.4) * 64) / 64);
    steps.push(
      ...gestureSteps({
        drive,
        momentum: speed * (fling ? 0.95 : 0.8),
        decay: fling ? 0.95 : 0.9,
        quiet: QUIET_FRAMES + Math.floor(random() * 12),
      }),
    );
  }
  return steps;
}
