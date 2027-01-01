// Host-ticking text: a Text with `date` (Unix ms) and `dateStyle` is formatted and ticked here, as
// SwiftUI's `Text(date, style:)` is, with no app call and no scene batch. Every ticking Text reads
// one shared clock, aligned to the wall-clock second and paused while the document is hidden, so
// a seconds hand or a countdown costs the app nothing against its refresh budget. The page's
// locale and time zone format it; a Text's `timeZone` (an IANA name) overrides the zone.
// The native twin is AppSceneDateText (Packages/macOS/CmuxNext/.../NativeRender).
import { useSyncExternalStore } from "react";
import { intl } from "../../ui/intl";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export type SceneDateStyle = "time" | "timer" | "relative" | "date" | "offset";
const STYLES = new Set<string>(["time", "timer", "relative", "date", "offset"]);

/** The Text's date style, or undefined when it is not a ticking Text (no finite `date`). */
export function sceneDateStyle(props: Readonly<Record<string, unknown>>): SceneDateStyle | undefined {
  if (typeof props.date !== "number" || !Number.isFinite(props.date)) return undefined;
  return typeof props.dateStyle === "string" && STYLES.has(props.dateStyle)
    ? (props.dateStyle as SceneDateStyle)
    : "time";
}

const VALID_ZONE_CACHE_CAP = 64;
const validZoneCache = new Map<string, boolean>();

/** The zone a Text asks for, when the engine knows it; else the page's. */
function zone(timeZone: unknown): string | undefined {
  if (typeof timeZone !== "string" || !timeZone) return undefined;
  const cached = validZoneCache.get(timeZone);
  if (cached !== undefined) return cached ? timeZone : undefined;
  let valid = false;
  try {
    intl.DateTimeFormat(undefined, { timeZone });
    valid = true;
  } catch {
    valid = false;
  }
  if (validZoneCache.size >= VALID_ZONE_CACHE_CAP) {
    validZoneCache.delete(validZoneCache.keys().next().value!);
  }
  validZoneCache.set(timeZone, valid);
  return valid ? timeZone : undefined;
}

const SECOND = 1000;
const UNITS: Array<[Intl.RelativeTimeFormatUnit, number]> = [
  ["day", 86_400],
  ["hour", 3_600],
  ["minute", 60],
  ["second", 1],
];

const TIME_OPTS: Intl.DateTimeFormatOptions = { hour: "numeric", minute: "2-digit" };
const DATE_OPTS: Intl.DateTimeFormatOptions = { dateStyle: "long" };
const SHORT_UNIT_OPTS: Record<string, Intl.NumberFormatOptions> = {
  day: { style: "unit", unit: "day", unitDisplay: "short", signDisplay: "auto" },
  hour: { style: "unit", unit: "hour", unitDisplay: "short", signDisplay: "auto" },
  minute: { style: "unit", unit: "minute", unitDisplay: "short", signDisplay: "auto" },
  second: { style: "unit", unit: "second", unitDisplay: "short", signDisplay: "auto" },
};
const SIGNED_LONG_UNIT_OPTS: Record<string, Intl.NumberFormatOptions> = {
  day: { style: "unit", unit: "day", unitDisplay: "long", signDisplay: "always" },
  hour: { style: "unit", unit: "hour", unitDisplay: "long", signDisplay: "always" },
  minute: { style: "unit", unit: "minute", unitDisplay: "long", signDisplay: "always" },
  second: { style: "unit", unit: "second", unitDisplay: "long", signDisplay: "always" },
};

function unit(value: number, name: string, display: "short" | "long", locale?: string, sign = false): string {
  const opts =
    display === "short" && !sign
      ? SHORT_UNIT_OPTS[name]
      : display === "long" && sign
        ? SIGNED_LONG_UNIT_OPTS[name]
        : undefined;
  return intl
    .NumberFormat(
      locale,
      opts ?? {
        style: "unit",
        unit: name,
        unitDisplay: display,
        signDisplay: sign ? "always" : "auto",
      },
    )
    .format(value);
}

/**
 * `date` as `style` shows it at `now` (both Unix ms):
 * - `time`: the clock time, "9:41 AM" (the locale's hour cycle).
 * - `date`: the long date, "November 16, 2026".
 * - `timer`: the time to or since the date as a timer, "4:05" or "1:02:03".
 * - `relative`: the time to or since the date in its two largest units, "2 hr, 23 min".
 * - `offset`: the signed difference in its largest unit, "+2 hours", "-3 minutes".
 * `options.locale` and `options.timeZone` default to the page's.
 */
const EMPTY_FORMAT_OPTIONS: { locale?: string; timeZone?: unknown } = {};

export function formatSceneDate(
  style: SceneDateStyle,
  date: number,
  now: number,
  options: { locale?: string; timeZone?: unknown } = EMPTY_FORMAT_OPTIONS,
): string {
  const { locale } = options;
  const timeZone = zone(options.timeZone);
  switch (style) {
    case "time":
      return intl
        .DateTimeFormat(locale, timeZone === undefined ? TIME_OPTS : { hour: "numeric", minute: "2-digit", timeZone })
        .format(date);
    case "date":
      return intl
        .DateTimeFormat(locale, timeZone === undefined ? DATE_OPTS : { dateStyle: "long", timeZone })
        .format(date);
    case "timer": {
      const total = Math.floor(Math.abs(date - now) / SECOND);
      const hours = Math.floor(total / 3_600);
      const minutes = Math.floor((total % 3_600) / 60);
      const seconds = String(total % 60).padStart(2, "0");
      return hours > 0 ? `${hours}:${String(minutes).padStart(2, "0")}:${seconds}` : `${minutes}:${seconds}`;
    }
    case "relative": {
      let left = Math.floor(Math.abs(date - now) / SECOND);
      let first: string | undefined;
      for (let i = 0; i < UNITS.length; i += 1) {
        const [name, size] = UNITS[i]!;
        const count = Math.floor(left / size);
        if (count === 0 && (first !== undefined || name !== "second")) continue;
        const formatted = unit(count, name, "short", locale);
        if (first === undefined) first = formatted;
        else return `${first}, ${formatted}`;
        left -= count * size;
      }
      return first ?? "";
    }
    case "offset": {
      const seconds = Math.trunc((date - now) / SECOND);
      const absSeconds = Math.abs(seconds);
      let matchedName: Intl.RelativeTimeFormatUnit = "second";
      let matchedSize = 1;
      for (let i = 0; i < UNITS.length; i += 1) {
        const [name, size] = UNITS[i]!;
        if (absSeconds >= size) {
          matchedName = name;
          matchedSize = size;
          break;
        }
      }
      return unit(Math.trunc(seconds / matchedSize), matchedName, "long", locale, true);
    }
  }
}

// The shared clock: one timeout chain for every ticking Text on the page.
type Listener = () => void;
const listeners = new Set<Listener>();
let listenersSnapshot: Listener[] | null = null;
let now = Date.now();
let timer: ReturnType<typeof setTimeout> | undefined;
let stopVisibility: (() => void) | undefined;

const hidden = () => isPageHidden();

function schedule() {
  if (timer !== undefined) clearTimeout(timer);
  timer = undefined;
  if (!listeners.size || hidden()) return;
  // To the next wall-clock second, so every ticking Text turns over together with the system clock.
  timer = setTimeout(tick, SECOND - (Date.now() % SECOND));
}

function tick() {
  timer = undefined;
  now = Date.now();
  // A snapshot: a listener may subscribe or unsubscribe while the tick runs.
  const size = listeners.size;
  if (size === 1) {
    listeners.values().next().value!();
  } else if (size > 1) {
    let snapshot = listenersSnapshot;
    if (snapshot === null) {
      snapshot = Array.from(listeners);
      listenersSnapshot = snapshot;
    }
    for (let i = 0; i < snapshot.length; i += 1) {
      const listener = snapshot[i]!;
      if (listeners.has(listener)) listener();
    }
  }
  schedule();
}

function onVisibility() {
  // Back on screen: catch up at once, then tick again.
  if (!hidden()) tick();
  else schedule();
}

function subscribe(listener: Listener): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  if (!stopVisibility && typeof document !== "undefined") {
    stopVisibility = onPageVisibilityChange(onVisibility);
  }
  if (listeners.size === 1) {
    now = Date.now();
    schedule();
  }
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
    if (listeners.size) return;
    if (timer !== undefined) clearTimeout(timer);
    timer = undefined;
    if (stopVisibility) {
      stopVisibility();
      stopVisibility = undefined;
    }
  };
}

const snapshot = () => now;
const NOOP = () => {};
const idle = () => NOOP;

/** The shared clock's last tick (Unix ms) while `active`; a Text without a date subscribes to nothing. */
export function useSceneNow(active: boolean): number {
  return useSyncExternalStore(active ? subscribe : idle, snapshot, snapshot);
}

/** Whether the shared clock is running (tests). */
export function sceneClockRunning(): boolean {
  return timer !== undefined;
}
