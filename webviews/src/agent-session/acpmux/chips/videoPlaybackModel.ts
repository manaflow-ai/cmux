// The video viewer's playback rules, apart from React (VideoPlayback.tsx): its speeds, a frame step,
// the keys and how a before/after pair keeps the second clip on the first one's frame. Leo, 2026-11-22:
// "is there a way we can just watch the .mp4s in the app? i want that. in-app video player."

/// The speeds the viewer offers, slowest first.
export const PLAYBACK_RATES = [0.5, 1, 2] as const;
export type PlaybackRate = (typeof PLAYBACK_RATES)[number];

/// One frame when the clip does not say its rate: screen recordings are 30 or 60 fps, and a 30 fps
/// step lands on every frame of a 30 fps clip and every other frame of a 60 fps one.
export const DEFAULT_FRAME_SECONDS = 1 / 30;

/// How far a pair's second clip may drift from the first before it is put back on its frame.
export const PAIR_DRIFT_SECONDS = 0.05;

/// The rate one step slower (`-1`) or faster (`1`) than `rate`, held at the ends.
export function nextRate(rate: number, direction: -1 | 1): PlaybackRate {
  const threshold = rate - 1e-6;
  const index = 0.5 >= threshold ? 0 : 1 >= threshold ? 1 : 2;
  const next = index + direction;
  return next <= 0 ? PLAYBACK_RATES[0] : next >= 2 ? PLAYBACK_RATES[2] : PLAYBACK_RATES[1];
}

/// Where a frame step from `time` lands, inside `[0, duration]`.
export function steppedTime(time: number, direction: -1 | 1, duration: number, frame = DEFAULT_FRAME_SECONDS): number {
  const step = Number.isFinite(frame) && frame > 0 ? frame : DEFAULT_FRAME_SECONDS;
  const end = Number.isFinite(duration) && duration > 0 ? duration : Infinity;
  return Math.min(end, Math.max(0, time + direction * step));
}

/// The time the pair's second clip should seek to so it shows the first one's frame, or undefined
/// when it is close enough (or past its own end, where it holds its last frame).
export function followerSeek(leadTime: number, followerTime: number, followerDuration: number): number | undefined {
  if (!Number.isFinite(leadTime)) return undefined;
  const target =
    Number.isFinite(followerDuration) && followerDuration > 0 ? Math.min(leadTime, followerDuration) : leadTime;
  return Math.abs(target - followerTime) > PAIR_DRIFT_SECONDS ? target : undefined;
}

const TWO_DIGITS: readonly string[] = Array.from({ length: 60 }, (_, i) => (i < 10 ? `0${i}` : `${i}`));

/// `m:ss.t` for the viewer's clock: tenths, so a frame step shows it moved.
export function clockTime(seconds: number): string {
  if (!Number.isFinite(seconds) || seconds < 0) return "0:00.0";
  const tenths = Math.floor(seconds * 10);
  const m = Math.floor(tenths / 600);
  const rem = tenths - m * 600;
  const s = (rem / 10) | 0;
  const t = rem - s * 10;
  return `${m}:${TWO_DIGITS[s]!}.${t}`;
}

/// What a key does in the viewer; undefined for a key it leaves alone.
export type PlaybackKey =
  | { kind: "toggle" }
  | { kind: "step"; direction: -1 | 1 }
  | { kind: "rate"; direction: -1 | 1 }
  | { kind: "loop" };

export function playbackKey(event: {
  key: string;
  defaultPrevented?: boolean;
  isComposing?: boolean;
  keyCode?: number;
  nativeEvent?: { isComposing?: boolean; keyCode?: number };
  metaKey?: boolean;
  ctrlKey?: boolean;
  altKey?: boolean;
  shiftKey?: boolean;
}): PlaybackKey | undefined {
  if (
    event.defaultPrevented ||
    event.isComposing ||
    event.keyCode === 229 ||
    event.nativeEvent?.isComposing ||
    event.nativeEvent?.keyCode === 229 ||
    event.metaKey ||
    event.ctrlKey ||
    event.altKey
  )
    return undefined;
  switch (event.key) {
    case " ":
      return event.shiftKey ? undefined : { kind: "toggle" };
    case "k":
    case "K":
      return { kind: "toggle" };
    case ",":
      return { kind: "step", direction: -1 };
    case ".":
      return { kind: "step", direction: 1 };
    case "[":
      return { kind: "rate", direction: -1 };
    case "]":
      return { kind: "rate", direction: 1 };
    case "l":
    case "L":
      return { kind: "loop" };
    default:
      return undefined;
  }
}

function captionOf(item: { src: string; alt: string; label?: string }): string {
  if (item.label) return item.label;
  if (item.alt) return item.alt;
  const src = item.src;
  const q = src.indexOf("?");
  const h = src.indexOf("#");
  let end = src.length;
  if (q >= 0 && q < end) end = q;
  if (h >= 0 && h < end) end = h;
  while (end > 0 && src.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return src;
  const slash = src.lastIndexOf("/", end - 1);
  return slash < 0 && end === src.length ? src : src.slice(slash + 1, end);
}

/// A pair's two captions: the labels the reply wrote, else Before and After when the names say so in
/// that order, else the file names.
export function pairCaptions(
  items: Array<{ src: string; alt: string; label?: string }>,
  names: { before: string; after: string },
): [string, string] {
  const a = items[0]!;
  const b = items[1]!;
  if (a.label || b.label || a.alt || b.alt) return [captionOf(a), captionOf(b)];
  const beforeFirst = /before/i.test(a.src) && /after/i.test(b.src);
  return beforeFirst ? [names.before, names.after] : [captionOf(a), captionOf(b)];
}
