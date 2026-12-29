// The compact rail's hover wave: the ticks around the pointer grow as a smooth bump of their
// distance from the pointer's own y (model.ts `waveProgress`), not by whole rows. One loop eases the
// bump toward the pointer (`waveFollow`) and grows it in on the rail's spring when the pointer arrives
// (`waveAmplitude`); each frame it writes one custom property on the few ticks inside the bump's
// reach, which threadMinimap.css turns into the bar's and the dot's transforms. Nothing here reads or
// changes layout per frame, and React renders nothing for it.
//
// Loop: one requestAnimationFrame at a time, asked for by a pointer move or the list's scroll. It
// stops once the bump has reached the pointer (within 0.01 row) and the grow-in has ended, and the
// next move asks for it again. `leave()` (the pointer leaving the ticks, Reduce Motion, unmount)
// cancels a pending frame and clears every property it wrote.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { reducedMotion } from "./scrollMotion";
import { listOrigin } from "./listOrigin";
import {
  ROW_PITCH,
  waveAmplitude,
  waveFollow,
  WAVE_IN_MS,
  waveProgress,
  type WaveShape,
  type ZipMotion,
  zipRetarget,
  zipSettled,
  zipStep,
  zipTargets,
} from "./model";

/// The custom property the bar (and bookmark dot) of each tick in the bump's reach carries: its
/// magnification, 0 to 1. Set on the bar and dot themselves, not the tick, so a write restyles only
/// them and nothing inherits it.
export const WAVE_PROPERTY = "--acpmux-minimap-wave";
/// The rail's attribute while the wave draws its ticks (threadMinimap.css).
export const WAVE_ATTRIBUTE = "data-wave";
/// The loop's state on the rail, `moving` or `still` (the gallery and the tests wait on it). No
/// selector reads it, so the loop starting and stopping restyles nothing; toggling `data-wave` itself
/// would restyle every tick in the rail.
export const WAVE_STATE_ATTRIBUTE = "data-wave-state";

/// The tick's parts the wave draws (threadMinimap.css).
const PARTS = ["acpmux-minimap__bar", "acpmux-minimap__dot"];

/// The mounted ticks' animated parts by row, so a 120Hz wave frame reads a map instead of running
/// `list.querySelector` per tick. A MutationObserver marks it stale on any change under the list
/// (a tick mounted, replaced or renumbered, a part added), and the next read rebuilds it once.
class TickPartsIndex {
  private list: HTMLElement | null = null;
  private readonly entries = new Map<number, readonly HTMLElement[]>();
  private observer: MutationObserver | undefined;
  private stale = true;

  clear(): void {
    this.observer?.disconnect();
    this.observer = undefined;
    this.list = null;
    this.entries.clear();
    this.stale = true;
  }

  partsFor(list: HTMLElement, index: number): readonly HTMLElement[] | undefined {
    if (list !== this.list) {
      this.clear();
      this.list = list;
      // The list's own window's observer (a test's JSDOM window, not the global one).
      const view = list.ownerDocument.defaultView as (Window & typeof globalThis) | null;
      const Observer = view?.MutationObserver;
      if (Observer) {
        this.observer = new Observer(() => {
          this.stale = true;
        });
        this.observer.observe(list, {
          childList: true,
          subtree: true,
          attributes: true,
          attributeFilter: ["data-tick"],
        });
      }
    }
    // Records not yet delivered (a change earlier in this task) count too. Without an observer every
    // read rebuilds, as correct as the lookups it replaces.
    if (!this.observer || this.observer.takeRecords().length > 0) this.stale = true;
    if (this.stale) {
      this.stale = false;
      this.reindex(list);
    }
    return this.entries.get(index);
  }

  private reindex(list: HTMLElement): void {
    this.entries.clear();
    for (const tick of list.querySelectorAll<HTMLElement>("[data-tick]")) {
      const index = Number(tick.dataset.tick);
      if (!Number.isInteger(index) || this.entries.has(index)) continue;
      const parts: HTMLElement[] = [];
      for (const part of tick.children) {
        if (part instanceof HTMLElement && PARTS.some((name) => part.classList.contains(name))) parts.push(part);
      }
      this.entries.set(index, parts);
    }
  }
}

export class HoverWave {
  private frame: number | undefined;
  private stopVisibility: (() => void) | undefined;
  /// The bump's fractional row now, and the pointer's it eases toward.
  private focus = 0;
  private target = 0;
  private active = false;
  private startedAt = 0;
  private lastAt = 0;
  /// The bars and dots carrying the property, with the value each was last given.
  private readonly written = new Map<HTMLElement, number>();
  private readonly ticks = new TickPartsIndex();
  private readonly seen = new Set<HTMLElement>();

  constructor(
    private readonly shape: WaveShape,
    private readonly rail: () => HTMLElement | null,
    private readonly list: () => HTMLElement | null,
    private readonly rows: () => number,
    private readonly pitch = ROW_PITCH,
  ) {}

  /// The pointer is over the ticks at `clientY`: the bump eases toward its row.
  aim(clientY: number): void {
    const list = this.list();
    if (!list) return;
    if (isPageHidden(list.ownerDocument)) {
      if (this.active) this.leave();
      return;
    }
    this.aimFocus((clientY - listOrigin(list)) / this.pitch);
  }

  /// The exact row hit by the pointer, avoiding layout reads and stale container geometry.
  aimRow(index: number): void {
    this.aimFocus(Math.floor(index) + 0.5);
  }

  /// The list scrolled under a still pointer: lock the bump to the row now beneath it and paint
  /// that state immediately so the active row and its magnification share one frame.
  followRow(index: number): void {
    const rail = this.rail();
    if (!this.list() || !rail) return;
    if (isPageHidden(rail.ownerDocument)) {
      if (this.active) this.leave();
      return;
    }
    if (this.active && !rail.hasAttribute(WAVE_ATTRIBUTE)) this.leave();
    if (!this.active && reducedMotion()) return;
    const focus = Math.max(0, Math.min(this.rows(), Math.floor(index) + 0.5));
    this.target = focus;
    this.focus = focus;
    const now = performance.now();
    if (!this.active) {
      this.active = true;
      this.startedAt = now;
      this.lastAt = now;
      this.watchVisibility(rail.ownerDocument);
      rail.setAttribute(WAVE_ATTRIBUTE, "");
    }
    this.lastAt = now;
    const grown = now - this.startedAt;
    this.draw(waveAmplitude(grown));
    if (grown >= WAVE_IN_MS) {
      if (this.frame !== undefined) {
        cancelAnimationFrame(this.frame);
        this.frame = undefined;
      }
      rail.setAttribute(WAVE_STATE_ATTRIBUTE, "still");
    } else if (this.frame === undefined) {
      rail.setAttribute(WAVE_STATE_ATTRIBUTE, "moving");
      this.frame = requestAnimationFrame(this.step);
    }
  }

  private aimFocus(focus: number): void {
    const rail = this.rail();
    if (!this.list() || !rail) return;
    if (isPageHidden(rail.ownerDocument)) {
      if (this.active) this.leave();
      return;
    }
    // A rail that mounted again (shown again) under a pointer that never
    // left: the wave starts over on it rather than writing to the old rail's ticks.
    if (this.active && !rail.hasAttribute(WAVE_ATTRIBUTE)) this.leave();
    // Reduce Motion read live as the pointer arrives (the rail's own state updates on the tick's
    // enter, which comes after this): the stepped fisheye, which switches at once, draws instead.
    if (!this.active && reducedMotion()) return;
    this.target = Math.max(0, Math.min(this.rows(), focus));
    const now = performance.now();
    if (!this.active) {
      // Arriving: paint the initial magnification in the same frame as the active row.
      this.active = true;
      this.focus = this.target;
      this.startedAt = now;
      this.lastAt = now;
      this.watchVisibility(rail.ownerDocument);
      rail.setAttribute(WAVE_ATTRIBUTE, "");
      this.draw(waveAmplitude(0));
    }
    if (this.frame !== undefined) return;
    rail.setAttribute(WAVE_STATE_ATTRIBUTE, "moving");
    this.frame = requestAnimationFrame(this.step);
  }

  /// The list scrolled under a still pointer at `clientY`: a running wave follows the row now under it.
  follow(clientY: number): void {
    if (this.active) this.aim(clientY);
  }

  /// The pointer left the ticks: this wave hands them back to the rail's own transforms at once.
  release(): void {
    this.leave();
  }

  /// The pointer left the ticks (or the wave is off): back to the rail's own transforms.
  private watchVisibility(doc: Document): void {
    if (this.stopVisibility || typeof doc.addEventListener !== "function") return;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) this.leave();
    }, doc);
  }

  leave(): void {
    if (this.frame !== undefined) cancelAnimationFrame(this.frame);
    this.frame = undefined;
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.active = false;
    const rail = this.rail();
    rail?.removeAttribute(WAVE_ATTRIBUTE);
    rail?.removeAttribute(WAVE_STATE_ATTRIBUTE);
    for (const tick of this.written.keys()) tick.style.removeProperty(WAVE_PROPERTY);
    this.written.clear();
    this.ticks.clear();
  }

  private readonly step = (time: number) => {
    this.frame = undefined;
    if (!this.active) return;
    const rail = this.rail();
    if (!rail || isPageHidden(rail.ownerDocument)) {
      this.leave();
      return;
    }
    // A frame's time can come before the event that asked for it; elapsed time is never negative.
    const now = Math.max(time, this.lastAt);
    this.focus = waveFollow(this.focus, this.target, now - this.lastAt);
    this.lastAt = now;
    const grown = now - this.startedAt;
    this.draw(waveAmplitude(grown));
    if (this.focus !== this.target || grown < WAVE_IN_MS) this.frame = requestAnimationFrame(this.step);
    else this.rail()?.setAttribute(WAVE_STATE_ATTRIBUTE, "still");
  };

  private draw(amplitude: number): void {
    const list = this.list();
    if (!list) return;
    const { reach } = this.shape;
    const first = Math.max(0, Math.floor(this.focus - reach));
    const last = Math.min(this.rows() - 1, Math.ceil(this.focus + reach));
    const seen = this.seen;
    seen.clear();
    for (let index = first; index <= last; index += 1) {
      // To a thousandth (0.02 px of a tick), so the follow's last frames write nothing they cannot show.
      const value = Math.round(waveProgress(this.shape, index, this.focus, amplitude) * 1000) / 1000;
      if (value === 0) continue;
      const parts = this.ticks.partsFor(list, index);
      if (!parts) continue;
      for (const part of parts) {
        seen.add(part);
        if (this.written.get(part) === value) continue;
        part.style.setProperty(WAVE_PROPERTY, String(value));
        this.written.set(part, value);
      }
    }
    for (const tick of this.written.keys()) {
      if (seen.has(tick)) continue;
      tick.style.removeProperty(WAVE_PROPERTY);
      this.written.delete(tick);
    }
    seen.clear();
  }
}

/// The clock the zipper runs on: the page's, or one the gallery sets on the window
/// (`__cmuxRailWaveClock`) to hold a frame mid-sweep or mid-release for its capture.
function zipClock(): number {
  const held = (globalThis as { __cmuxRailWaveClock?: () => number }).__cmuxRailWaveClock;
  return held ? held() : performance.now();
}

/// The zipper (wave.experiment.ts `zipper`, the default): each tick its own discrete length by whole
/// rows from the hovered row (model.ts `zipTargets`), each running its own ease from where it is to
/// its new length as the hovered row changes (`zipRetarget`), the hovered tick always the single
/// longest (`zipStep`). Leaving the rail shrinks every tick back to rest on the same loop instead of
/// at once. It writes the same property the wave does, so threadMinimap.css draws both alike.
//
// Loop: one requestAnimationFrame at a time, asked for when the hovered row changes or the pointer
// leaves. It stops once every tick has reached its target; after a release that also clears the
// rail's attribute and every property it wrote. `leave()` (Reduce Motion, the rail going, unmount)
// cancels a pending frame and clears everything at once.
export class ZipperWave {
  private frame: number | undefined;
  private stopVisibility: (() => void) | undefined;
  /// The hovered row; undefined while releasing or off.
  private hovered: number | undefined;
  private on = false;
  /// Each moving or magnified tick's motion, by row.
  private readonly motions = new Map<number, ZipMotion>();
  private readonly written = new Map<HTMLElement, number>();
  private readonly ticks = new TickPartsIndex();
  private readonly seen = new Set<HTMLElement>();
  private readonly stepValues = new Map<number, number>();

  constructor(
    private readonly rail: () => HTMLElement | null,
    private readonly list: () => HTMLElement | null,
    private readonly rows: () => number,
    private readonly pitch = ROW_PITCH,
  ) {}

  /// The pointer is over the ticks at `clientY`: the row under it becomes the hovered one.
  aim(clientY: number): void {
    const list = this.list();
    if (!list) return;
    if (isPageHidden(list.ownerDocument)) {
      if (this.on) this.leave();
      return;
    }
    const rows = this.rows();
    if (rows <= 0) return;
    const row = Math.max(0, Math.min(rows - 1, Math.floor((clientY - listOrigin(list)) / this.pitch)));
    this.aimRow(row);
  }

  /// The exact row hit by the pointer, avoiding layout reads and stale container geometry.
  aimRow(index: number): void {
    const rail = this.rail();
    if (!this.list() || !rail) return;
    if (isPageHidden(rail.ownerDocument)) {
      if (this.on) this.leave();
      return;
    }
    // A rail that mounted again under a pointer that never left starts over on the new rail.
    if (this.on && !rail.hasAttribute(WAVE_ATTRIBUTE)) this.leave();
    // Reduce Motion: the stepped fisheye, which switches at once, draws instead.
    if (!this.on && reducedMotion()) return;
    const rows = this.rows();
    if (rows <= 0) return;
    const row = Math.max(0, Math.min(rows - 1, Math.floor(index)));
    if (!this.on) {
      this.on = true;
      this.watchVisibility(rail.ownerDocument);
      rail.setAttribute(WAVE_ATTRIBUTE, "");
    }
    if (row === this.hovered) return;
    this.hovered = row;
    const now = zipClock();
    zipRetarget(this.motions, row, rows, now);
    this.paint(rail, now);
  }

  /// The list scrolled under a still pointer: clear detached motions and paint the new row now.
  followRow(index: number): void {
    const rail = this.rail();
    if (!this.list() || !rail) return;
    if (isPageHidden(rail.ownerDocument)) {
      if (this.on) this.leave();
      return;
    }
    if (this.on && !rail.hasAttribute(WAVE_ATTRIBUTE)) this.leave();
    if (!this.on && reducedMotion()) return;
    const rows = this.rows();
    if (rows <= 0) return;
    const row = Math.max(0, Math.min(rows - 1, Math.floor(index)));
    if (!this.on) {
      this.on = true;
      this.watchVisibility(rail.ownerDocument);
      rail.setAttribute(WAVE_ATTRIBUTE, "");
    }
    this.hovered = row;
    const now = zipClock();
    this.motions.clear();
    for (const [at, to] of zipTargets(row, rows)) this.motions.set(at, { from: to, to, start: now, ms: 0 });
    this.paint(rail, now);
  }

  /// The list scrolled under a still pointer at `clientY`: the hovered row follows it.
  follow(clientY: number): void {
    if (this.hovered !== undefined) this.aim(clientY);
  }

  /// The pointer left the ticks: every tick shrinks back to rest, then the rail's own transforms
  /// take over. Under Reduce Motion it is at once.
  release(): void {
    if (!this.on) return;
    const rail = this.rail();
    if (!rail || reducedMotion() || isPageHidden(rail.ownerDocument)) return this.leave();
    this.hovered = undefined;
    zipRetarget(this.motions, undefined, this.rows(), zipClock());
    this.schedule(rail);
  }

  /// Off at once: back to the rail's own transforms.
  private watchVisibility(doc: Document): void {
    if (this.stopVisibility || typeof doc.addEventListener !== "function") return;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) this.leave();
    }, doc);
  }

  leave(): void {
    if (this.frame !== undefined) cancelAnimationFrame(this.frame);
    this.frame = undefined;
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.on = false;
    this.hovered = undefined;
    this.motions.clear();
    const rail = this.rail();
    rail?.removeAttribute(WAVE_ATTRIBUTE);
    rail?.removeAttribute(WAVE_STATE_ATTRIBUTE);
    for (const part of this.written.keys()) part.style.removeProperty(WAVE_PROPERTY);
    this.written.clear();
    this.ticks.clear();
  }

  private schedule(rail: HTMLElement): void {
    if (this.frame !== undefined) return;
    rail.setAttribute(WAVE_STATE_ATTRIBUTE, "moving");
    this.frame = requestAnimationFrame(this.step);
  }

  private paint(rail: HTMLElement, now: number): void {
    const values = zipStep(this.motions, this.hovered, now, this.stepValues);
    this.draw(values);
    for (const [index, motion] of this.motions)
      if (motion.to === 0 && now - motion.start >= motion.ms) this.motions.delete(index);
    if (!zipSettled(this.motions, now)) {
      this.schedule(rail);
    } else {
      if (this.frame !== undefined) {
        cancelAnimationFrame(this.frame);
        this.frame = undefined;
      }
      if (this.hovered === undefined) this.leave();
      else rail.setAttribute(WAVE_STATE_ATTRIBUTE, "still");
    }
  }

  private readonly step = () => {
    this.frame = undefined;
    if (!this.on) return;
    const rail = this.rail();
    if (!rail || isPageHidden(rail.ownerDocument)) {
      this.leave();
      return;
    }
    this.paint(rail, zipClock());
  };

  private draw(values: Map<number, number>): void {
    const list = this.list();
    if (!list) return;
    const seen = this.seen;
    seen.clear();
    for (const [index, raw] of values) {
      // To a thousandth (0.02 px of a tick), so the ease's last frames write nothing they cannot show.
      const value = Math.round(raw * 1000) / 1000;
      if (value === 0) continue;
      const parts = this.ticks.partsFor(list, index);
      if (!parts) continue;
      for (const part of parts) {
        seen.add(part);
        if (this.written.get(part) === value) continue;
        part.style.setProperty(WAVE_PROPERTY, String(value));
        this.written.set(part, value);
      }
    }
    for (const part of this.written.keys()) {
      if (seen.has(part)) continue;
      part.style.removeProperty(WAVE_PROPERTY);
      this.written.delete(part);
    }
    seen.clear();
  }
}
