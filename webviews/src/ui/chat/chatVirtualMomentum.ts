// Detects and absorbs decaying trackpad fling momentum that WebKit keeps delivering
// right after an explicit Jump to Latest (`scrollToEnd`), while immediately yielding
// to any fresh scroll-up gesture started after a brief pause (`MOMENTUM_GAP_MS`).

const MOMENTUM_GAP_MS = 120;
const MOMENTUM_MAX_MS = 1_200;

export class JumpMomentumGuard {
  private lastUpAt = -Infinity;
  private lastUpDelta = 0;
  private holdUntil = -Infinity;

  /** Records an upward wheel event; returns true when absorbed as trailing fling momentum. */
  noteWheelUp(deltaY: number, now: number): boolean {
    if (this.holdUntil > -Infinity) {
      const continuous = now <= this.holdUntil && now - this.lastUpAt <= MOMENTUM_GAP_MS;
      const decaying = Math.abs(deltaY) <= Math.abs(this.lastUpDelta) + 2;
      if (continuous && decaying) {
        this.lastUpAt = now;
        this.lastUpDelta = deltaY;
        return true;
      }
      this.holdUntil = -Infinity;
    }
    this.lastUpAt = now;
    this.lastUpDelta = deltaY;
    return false;
  }

  /** Arms momentum absorption when Jump to Latest interrupts an active upward fling. */
  armOnJumpToEnd(now: number): void {
    this.holdUntil = now - this.lastUpAt <= MOMENTUM_GAP_MS ? now + MOMENTUM_MAX_MS : -Infinity;
  }

  /** True while trailing momentum from an interrupted fling is still being absorbed. */
  isHolding(now: number): boolean {
    if (this.holdUntil === -Infinity) return false;
    if (now > this.holdUntil || now - this.lastUpAt > MOMENTUM_GAP_MS) {
      this.holdUntil = -Infinity;
      return false;
    }
    return true;
  }

  clear(): void {
    this.holdUntil = -Infinity;
  }
}
