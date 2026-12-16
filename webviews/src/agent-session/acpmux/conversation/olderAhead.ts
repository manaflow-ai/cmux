// How far ahead of the first loaded row a scrolling transcript asks for older history.
//
// At a reading pace the fixed floor (VirtualTranscript.tsx OLDER_VIEWPORTS) is plenty: the next
// page lands long before the view reaches the top. In a fast fling it is not: the view covers
// several viewports while a page is on the wire, hits the loaded top, and stops there until the
// page comes. Asking as far ahead as the reader travels during a few reads, using their own
// smoothed upward speed and how long pages have been taking, starts the page in time.
//
// Pure and DOM-free: the view hands it scroll positions, upward wheels, and page read times.

/// Assumed page read time before the first page has settled in this chat (ms).
export const OLDER_ASK_GUESS_MS = 400;
/// Lower bound on the predictive latency envelope once warm reads have settled (ms), so a fast
/// cached page never collapses prefetch lead right before an IPC latency spike.
export const OLDER_ASK_FLOOR_MS = 160;
/// The distance covers this many reads of a page at the reader's speed.
export const OLDER_AHEAD_MARGIN = 3;
/// The farthest ahead it asks, in viewports: a fling's speed times a slow read stays bounded.
export const OLDER_AHEAD_MAX_VIEWPORTS = 40;
/// Scroll events further apart than this are a new scroll: the speed starts from zero (ms).
const SCROLL_GAP_MS = 150;
/// How much of each new reading the speed takes when decelerating.
const SMOOTHING = 0.5;
/// Slow decay for the latency envelope so spikes hold across subsequent pages.
const READ_DECAY = 0.2;
/// Decay applied on a single zero-delta scroll frame within SCROLL_GAP_MS (avoids wiping fling speed).
const STALL_DECAY = 0.85;
/// First-frame fallback interval (ms) after a rest when no prior event timestamp is available.
const FRAME_MS = 1000 / 60;
/// Clamped bounds for measured inter-wheel intervals (ms), covering 240Hz..30Hz inputs.
const MIN_WHEEL_DT_MS = 4;
const MAX_WHEEL_DT_MS = 33;

export class OlderAhead {
  /// The reader's upward speed, px/ms; 0 while still or going down.
  private speed = 0;
  private lastTop: number | undefined;
  private lastAt = 0;
  /// The last upward wheel (ms), whether it moved the view or not (`wheeledUp`).
  private wheelUpAt = Number.NEGATIVE_INFINITY;
  /// That wheel's speed up, px/ms: measured against actual inter-wheel dt when continuous (120Hz-aware).
  private wheelSpeed = 0;
  /// Spike-preserving smoothed page read duration (ms); undefined before the first.
  private readMs: number | undefined;

  /// A scroll event: `top` is the view's offset among the rows, `now` in ms.
  scrolled(top: number, now: number): void {
    const gap = now - this.lastAt;
    if (this.lastTop === undefined || gap <= 0) {
      this.speed = 0;
      this.lastTop = top;
      this.lastAt = now;
      return;
    }
    if (gap > SCROLL_GAP_MS) {
      // The first event after a rest: the view stood at the last offset until the frame before this
      // event, so the move is that one frame's.
      this.speed = Math.max(0, this.lastTop - top) / FRAME_MS;
      this.lastTop = top;
      this.lastAt = now;
      return;
    }
    if (top > this.lastTop + 0.5) {
      // Genuine downward scroll resets upward velocity immediately.
      this.speed = 0;
      this.lastTop = top;
      this.lastAt = now;
      return;
    }
    const movedUp = this.lastTop - top;
    if (movedUp > 0) {
      const rise = movedUp / gap;
      // Fast-attack on acceleration so high-velocity flings trigger prefetch immediately.
      this.speed = rise > this.speed ? rise : this.speed + (rise - this.speed) * SMOOTHING;
      this.lastTop = top;
      this.lastAt = now;
    } else if (this.speed > 0) {
      // Single zero-delta frame within SCROLL_GAP_MS: decay gently rather than wiping fling speed,
      // and leave lastAt untouched so true stops still expire at SCROLL_GAP_MS.
      this.speed *= STALL_DECAY;
    }
  }

  /// A page read that answered took `ms`.
  read(ms: number): void {
    if (!(ms >= 0)) return;
    if (this.readMs === undefined) {
      this.readMs = ms;
    } else if (ms >= this.readMs) {
      // Fast-attack on latency spikes so prefetch lead widens immediately under IPC duress.
      this.readMs = ms;
    } else {
      this.readMs = this.readMs + (ms - this.readMs) * READ_DECAY;
    }
  }

  /// How far above the first loaded row (px) an ask starts, never under `floor`.
  ahead(floor: number, viewport: number, now: number): number {
    // A reader who stopped scrolling a while ago is not moving, whatever the last speed read.
    const scrolling = now - this.lastAt > SCROLL_GAP_MS ? 0 : this.speed;
    const speed = Math.max(scrolling, now - this.wheelUpAt > SCROLL_GAP_MS ? 0 : this.wheelSpeed);
    const latencyMs = this.readMs === undefined ? OLDER_ASK_GUESS_MS : Math.max(this.readMs, OLDER_ASK_FLOOR_MS);
    const lead = speed * latencyMs * OLDER_AHEAD_MARGIN;
    return Math.max(floor, Math.min(lead, viewport * OLDER_AHEAD_MAX_VIEWPORTS));
  }

  /// An upward wheel at `now` (ms), whether or not it moved the view, of `pixels` (its step up, 0 when
  /// not in pixels): measures true inter-wheel dt during continuous 120Hz/60Hz gestures so high-refresh
  /// trackpad flings never underestimate velocity by 2x.
  wheeledUp(now: number, pixels = 0): void {
    const dt = now - this.wheelUpAt;
    const stepPx = Math.max(0, pixels);
    if (dt > 0 && dt <= SCROLL_GAP_MS) {
      const interval = Math.max(MIN_WHEEL_DT_MS, Math.min(MAX_WHEEL_DT_MS, dt));
      const instant = stepPx / interval;
      this.wheelSpeed =
        instant >= this.wheelSpeed ? instant : this.wheelSpeed + (instant - this.wheelSpeed) * SMOOTHING;
    } else {
      this.wheelSpeed = stepPx / FRAME_MS;
    }
    this.wheelUpAt = now;
  }

  /// Whether the reader is scrolling up now.
  rising(now: number): boolean {
    return (now - this.lastAt <= SCROLL_GAP_MS && this.speed > 0) || now - this.wheelUpAt <= SCROLL_GAP_MS;
  }

  /// A new chat: nothing read in another applies.
  reset(): void {
    this.speed = 0;
    this.lastTop = undefined;
    this.lastAt = 0;
    this.readMs = undefined;
    this.wheelUpAt = Number.NEGATIVE_INFINITY;
    this.wheelSpeed = 0;
  }
}
