// Switch Automatically (Leo, 2026-11-14: "the auto switching that macos does ... for this app"): which
// way the window background changes on its own, read from and written to the appearance keys the
// app's engine reads. The page's control (components/WallpaperSwitch.tsx) draws it; this file is the
// model, so the mode a set of values means and the writes a mode needs are one place.

export const BACKGROUND_KEY = "appearance.background";
export const LIGHT_KEY = "appearance.backgroundLight";
export const DARK_KEY = "appearance.backgroundDark";
export const SCHEDULE_KEY = "appearance.backgroundSchedule";
export const DYNAMIC_KEY = "appearance.backgroundDynamic";
export const LOCATION_KEY = "appearance.backgroundLocation";
export const ROTATION_KEY = "appearance.backgroundRotation";

/** Every key the control writes; one mode change is one undo step over all of them. */
export const WALLPAPER_KEYS: readonly string[] = [BACKGROUND_KEY, LIGHT_KEY, DARK_KEY, SCHEDULE_KEY, DYNAMIC_KEY];

/** `appearance.background` values that are modes, not pictures. */
export const FOLLOW_APPEARANCE = "appearance";
export const FOLLOW_SCHEDULE = "schedule";
export const SHUFFLE_PAINTINGS = "daily";
export const FOLDER_PREFIX = "folder:";

export type WallpaperMode = "off" | "appearance" | "schedule" | "sun" | "rotate";
export const MODES: readonly WallpaperMode[] = ["off", "appearance", "schedule", "sun", "rotate"];

export type WallpaperValues = {
  background: string;
  light: string | null;
  dark: string | null;
  schedule: Record<string, string> | null;
  /** `appearance` (the light or dark frame) or `time` (frames follow the sun). */
  dynamic: string;
  /** What each mode last showed (appearance.backgroundMemory); none when absent. */
  memory?: WallpaperMemory;
};

/** A picture the background can show; `dynamic`: a macOS dynamic wallpaper (frames by sun or clock). */
export type PictureChoice = {
  id: string;
  title: string;
  collection?: string;
  video?: boolean;
  downloaded?: boolean;
  dynamic?: boolean;
};

/** One write: a value, or null to reset the key (unset). */
export type WallpaperWrite = readonly [key: string, value: unknown];

/** Whether `id` is one picture that stays (not a mode or a shuffle). */
export function isFixed(id: string): boolean {
  return (
    id !== FOLLOW_APPEARANCE && id !== FOLLOW_SCHEDULE && id !== SHUFFLE_PAINTINGS && !id.startsWith(FOLDER_PREFIX)
  );
}

/** A shuffle: the paintings (`daily`) or a folder (`folder:<path>`), what Rotate shows. */
export function isShuffle(id: string): boolean {
  return id === SHUFFLE_PAINTINGS || id.startsWith(FOLDER_PREFIX);
}

// What each mode last showed, kept while another mode is on (Leo, 2026-11-19: "switched around from
// the rotating to day/night/whatever but it lost the folder ... i couldn't get back into it"). Light &
// Dark and Time of Day keep theirs in their own keys; Rotate's folder and Off's picture live only in
// appearance.background, which the next mode writes over, so they are kept in a settings key of their
// own, appearance.backgroundMemory. It is in the settings file, so a new Settings web view and cmux
// after a restart read it back.
export const MEMORY_KEY = "appearance.backgroundMemory";
/** rotate: what Rotate last showed; folder: the last folder it shuffled (kept while it shows the
 * paintings, so the folder stays one click away); off: the picture Off last showed. */
export type WallpaperMemory = { rotate: string | null; folder: string | null; off: string | null };
export const NO_MEMORY: WallpaperMemory = { rotate: null, folder: null, off: null };

/** The memory a stored value holds; a member of the wrong shape is none. */
export function readMemory(value: unknown): WallpaperMemory {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return NO_MEMORY;
  const stored = value as Record<string, unknown>;
  const text = (key: string) => (typeof stored[key] === "string" ? (stored[key] as string) : null);
  const rotate = text("rotate");
  const folder = text("folder");
  const off = text("off");
  return {
    rotate: rotate !== null && isShuffle(rotate) ? rotate : null,
    folder: folder !== null && folder.startsWith(FOLDER_PREFIX) ? folder : null,
    off: off !== null && isFixed(off) ? off : null,
  };
}

function firstValueOf(record: Record<string, string> | null): string | undefined {
  if (!record) return undefined;
  for (const key in record) if (Object.hasOwn(record, key)) return record[key];
  return undefined;
}

/** The memory once `background` was shown: a shuffle (and its folder) for Rotate, a picture for
 * Off. Null when it already holds that, so there is nothing to write. */
export function rememberBackground(memory: WallpaperMemory, background: string): WallpaperMemory | null {
  if (isShuffle(background)) {
    const folder = background.startsWith(FOLDER_PREFIX) ? background : memory.folder;
    if (memory.rotate === background && memory.folder === folder) return null;
    return { rotate: background, folder, off: memory.off };
  }
  if (isFixed(background)) {
    if (memory.off === background) return null;
    return { rotate: memory.rotate, folder: memory.folder, off: background };
  }
  return null;
}

const DYNAMIC_EXT_RE = /\.(?:madesktop|heic)$/i;
const NEXT_WHEN_CANDIDATES = ["sunrise", "sunset", "noon", "dusk", "dawn"] as const;

/** The value to store: only the members that hold something. */
export function memoryValue(memory: WallpaperMemory): Record<string, string> {
  const out: Record<string, string> = {};
  if (memory.rotate !== null) out.rotate = memory.rotate;
  if (memory.folder !== null) out.folder = memory.folder;
  if (memory.off !== null) out.off = memory.off;
  return out;
}

/** A macOS dynamic wallpaper: the host marks it (`dynamic`); without the mark, a system `.madesktop`
 * or `.heic` reads as one (the engine falls back to its light and dark frames when it is not). */
export function isDynamicPicture(id: string, choices: readonly PictureChoice[]): boolean {
  if (!id.startsWith("system:")) return false;
  for (let i = 0; i < choices.length; i += 1) {
    const item = choices[i]!;
    if (item.id === id) {
      if (item.dynamic !== undefined) return item.dynamic;
      break;
    }
  }
  return DYNAMIC_EXT_RE.test(id);
}

/** The mode the values mean. A dynamic macOS picture following its own light and dark frames is
 * Off: one picture, as macOS shows it. */
export function modeOf(values: WallpaperValues, choices: readonly PictureChoice[]): WallpaperMode {
  const { background } = values;
  if (background === FOLLOW_APPEARANCE) return "appearance";
  if (background === FOLLOW_SCHEDULE) return "schedule";
  if (background === SHUFFLE_PAINTINGS || background.startsWith(FOLDER_PREFIX)) return "rotate";
  if (values.dynamic === "time" && isDynamicPicture(background, choices)) return "sun";
  return "off";
}

/** The dynamic pictures Sun can use, downloaded ones first. */
export function dynamicChoices(choices: readonly PictureChoice[]): PictureChoice[] {
  const downloaded: PictureChoice[] = [];
  const other: PictureChoice[] = [];
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    if (choice.video || !choice.id.startsWith("system:")) continue;
    const isDynamic = choice.dynamic !== undefined ? choice.dynamic : DYNAMIC_EXT_RE.test(choice.id);
    if (!isDynamic) continue;
    if (choice.downloaded === false) other.push(choice);
    else downloaded.push(choice);
  }
  for (let i = 0; i < other.length; i += 1) downloaded.push(other[i]!);
  return downloaded;
}

/** The one picture Off shows: the one on screen when the values hold one, else the light picture,
 * the first scheduled one, the last picture the page saw, or none. From Rotate: the last picture,
 * else one Light & Dark or Time of Day still names, so Off never drops to no background while a
 * picture is kept. */
export function fixedPicture(values: WallpaperValues, lastFixed: string | null): string {
  if (isFixed(values.background)) return values.background;
  if (values.background === FOLLOW_APPEARANCE) return values.light ?? values.dark ?? lastFixed ?? "none";
  const first = firstValueOf(values.schedule);
  if (values.background === FOLLOW_SCHEDULE) return lastFixed ?? first ?? "none";
  return lastFixed ?? values.light ?? values.dark ?? first ?? "none";
}

/**
 * The writes that turn the values into `mode`, keeping what the person sees where it can: Light &
 * Dark starts with the current picture on the light side, Time of Day with it at sunrise and
 * sunset, Rotate goes back to the folder it last shuffled (else the paintings), Sun uses the current dynamic picture (or the first one).
 * Off puts one fixed picture back and the dynamic picture on its light and dark frames.
 */
export function writesFor(
  mode: WallpaperMode,
  values: WallpaperValues,
  context: { choices: readonly PictureChoice[]; lastFixed: string | null; lastShuffle?: string | null },
): WallpaperWrite[] {
  const fixed = fixedPicture(values, context.lastFixed);
  // A mode's seed must be a picture: from no background, Light & Dark and Time of Day start on the desktop's.
  const seed = fixed === "none" ? "desktop" : fixed;
  const clearDynamic = values.dynamic === "time";
  const writes: WallpaperWrite[] = [];
  switch (mode) {
    case "off":
      if (values.background !== fixed) writes.push([BACKGROUND_KEY, fixed]);
      if (clearDynamic) writes.push([DYNAMIC_KEY, null]);
      return writes;
    case "appearance":
      if (values.light === null && values.dark === null) writes.push([LIGHT_KEY, seed]);
      writes.push([BACKGROUND_KEY, FOLLOW_APPEARANCE]);
      if (clearDynamic) writes.push([DYNAMIC_KEY, null]);
      return writes;
    case "schedule":
      if (firstValueOf(values.schedule) === undefined) writes.push([SCHEDULE_KEY, { sunrise: seed, sunset: seed }]);
      writes.push([BACKGROUND_KEY, FOLLOW_SCHEDULE]);
      if (clearDynamic) writes.push([DYNAMIC_KEY, null]);
      return writes;
    case "sun": {
      const picture = isDynamicPicture(values.background, context.choices)
        ? values.background
        : dynamicChoices(context.choices)[0]?.id;
      if (!picture) return writes;
      if (picture !== values.background) writes.push([BACKGROUND_KEY, picture]);
      writes.push([DYNAMIC_KEY, "time"]);
      return writes;
    }
    case "rotate":
      // Back to the folder Rotate last shuffled; the paintings the first time.
      writes.push([BACKGROUND_KEY, context.lastShuffle ?? SHUFFLE_PAINTINGS]);
      if (clearDynamic) writes.push([DYNAMIC_KEY, null]);
      return writes;
  }
}

// When a scheduled picture starts: `HH:MM` (24 h, local) or a sun event with an offset
// (`sunset-30m`, `sunrise+1h`, `dusk+90m`).
export const SUN_EVENTS = ["dawn", "sunrise", "noon", "sunset", "dusk"] as const;
export type SunEvent = (typeof SUN_EVENTS)[number];
export type When = { kind: "time"; minutes: number } | { kind: "sun"; event: SunEvent; offset: number };

/** The offsets a sun event's row offers, in minutes. */
export const OFFSETS: readonly number[] = [-120, -90, -60, -45, -30, -15, 0, 15, 30, 45, 60, 90, 120];

const TIME = /^([01]\d|2[0-3]):([0-5]\d)$/;
const SUN = /^(dawn|sunrise|noon|sunset|dusk)(?:([+-])(\d+)(m|h))?$/;

export function parseWhen(key: string): When | null {
  const time = TIME.exec(key);
  if (time) return { kind: "time", minutes: Number(time[1]) * 60 + Number(time[2]) };
  const sun = SUN.exec(key);
  if (!sun) return null;
  const amount = sun[3] === undefined ? 0 : Number(sun[3]) * (sun[4] === "h" ? 60 : 1);
  return { kind: "sun", event: sun[1] as SunEvent, offset: sun[2] === "-" ? -amount : amount };
}

export function formatWhen(when: When): string {
  if (when.kind === "time") {
    const minutes = ((when.minutes % 1440) + 1440) % 1440;
    return `${String(Math.floor(minutes / 60)).padStart(2, "0")}:${String(minutes % 60).padStart(2, "0")}`;
  }
  if (when.offset === 0) return when.event;
  const sign = when.offset < 0 ? "-" : "+";
  const amount = Math.abs(when.offset);
  return `${when.event}${sign}${amount % 60 === 0 ? `${amount / 60}h` : `${amount}m`}`;
}

/** A typical day's sun times (minutes after midnight), only to place rows on the timeline strip;
 * the app computes the real ones for the location. */
const TYPICAL: Record<SunEvent, number> = { dawn: 360, sunrise: 390, noon: 720, sunset: 1110, dusk: 1140 };

/** Where in a typical day `when` falls, 0...1439. */
export function typicalMinutes(when: When): number {
  const minutes = when.kind === "time" ? when.minutes : TYPICAL[when.event] + when.offset;
  return ((minutes % 1440) + 1440) % 1440;
}

/** A key for a new row: the first of noon, sunrise, sunset, dusk, then whole hours, not yet used. */
export function nextWhen(schedule: Record<string, string>): string {
  for (let i = 0; i < NEXT_WHEN_CANDIDATES.length; i += 1) {
    const candidate = NEXT_WHEN_CANDIDATES[i]!;
    if (!Object.prototype.hasOwnProperty.call(schedule, candidate)) return candidate;
  }
  for (let hour = 0; hour < 24; hour += 1) {
    const key = formatWhen({ kind: "time", minutes: hour * 60 });
    if (!Object.prototype.hasOwnProperty.call(schedule, key)) return key;
  }
  return "00:30";
}

/** The schedule with the row at `from` moved to `to` (its place kept), or null when `to` is taken. */
export function renameWhen(schedule: Record<string, string>, from: string, to: string): Record<string, string> | null {
  if (from === to) return schedule;
  if (to in schedule) return null;
  const out: Record<string, string> = {};
  for (const key in schedule) {
    if (Object.prototype.hasOwnProperty.call(schedule, key)) {
      out[key === from ? to : key] = schedule[key]!;
    }
  }
  return out;
}

/** The schedule with `key` set to `picture` (a new key goes last). */
export function withEntry(schedule: Record<string, string>, key: string, picture: string): Record<string, string> {
  const next = { ...schedule };
  next[key] = picture;
  return next;
}
