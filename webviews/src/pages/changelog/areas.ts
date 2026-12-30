// The app areas a change belongs to (whats-new lane, 2026-10-20): the Updated card names one line
// per area ("Sidebar: …", updateSummary.ts) and What's New lists an update's changes under them.
// Pure: no DOM, no state.
import { changeArea, readableChange } from "./readableChange";

/** The areas people know, in the order a title is matched: the first that matches names it
    (`updates.area.<key>`). A subject's own area label ("cmux-next sidebar: …") is matched first. */
export const AREAS = [
  ["sidebar", /\b(?:sidebar|workspace groups?)\b/i],
  ["newTab", /\bnew tab\b/i],
  ["composer", /\b(?:composer|dictation)\b/i],
  ["cloud", /\bcloud\b/i],
  ["agentChat", /\b(?:agents?|agent chat|agent pane|transcript|chats?|sub-sessions?)\b/i],
  ["home", /\b(?:home|chief)\b/i],
  ["tabs", /\b(?:tabs?|tab row)\b/i],
  ["terminal", /\b(?:terminals?|shell|scrollback)\b/i],
  ["browser", /\bbrowser\b/i],
  ["palette", /\b(?:command )?palette\b/i],
  ["settings", /\bsettings?\b/i],
  ["updates", /\b(?:update card|updated card|restart to update|what's new|roll back)\b/i],
  ["keyboard", /\b(?:shortcuts?|keys)\b/i],
  ["panes", /\b(?:panes?|splits?)\b/i],
  ["windows", /\bwindows?\b/i],
] as const;

export type AreaKey = (typeof AREAS)[number][0];

const AREA_KEYS: readonly AreaKey[] = AREAS.map(([key]) => key);
const AREA_COUNT = AREAS.length;
const AREA_INDEX: Record<AreaKey, number> = Object.fromEntries(AREA_KEYS.map((key, index) => [key, index])) as Record<
  AreaKey,
  number
>;

function isWordChar(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 95;
}

function eqLower(text: string, start: number, target: string): boolean {
  for (let i = 1; i < target.length; i += 1) {
    const tc = text.charCodeAt(start + i);
    const sc = target.charCodeAt(i);
    if (tc !== sc && (tc < 65 || tc > 90 || tc + 32 !== sc)) return false;
  }
  return true;
}

function matchesSuffixBoundary(text: string, pos: number, suffix: string): boolean {
  const sLen = suffix.length;
  const end = pos + sLen;
  if (end > text.length) return false;
  if (end < text.length && isWordChar(text.charCodeAt(end))) return false;
  for (let i = 0; i < sLen; i += 1) {
    const tc = text.charCodeAt(pos + i);
    const sc = suffix.charCodeAt(i);
    if (tc !== sc && (tc < 65 || tc > 90 || tc + 32 !== sc)) return false;
  }
  return true;
}

function matchArea(text: string): AreaKey | undefined {
  const len = text.length;
  let best: number = AREA_COUNT;
  let i = 0;
  while (i < len) {
    let c = text.charCodeAt(i);
    if (!isWordChar(c)) {
      i += 1;
      continue;
    }
    const start = i;
    i += 1;
    while (i < len && isWordChar(text.charCodeAt(i))) i += 1;
    const wordLen = i - start;
    if (wordLen < 3 || wordLen > 10) continue;
    if (c >= 65 && c <= 90) c += 32;
    switch (c) {
      case 115: // 's'
        if (wordLen === 7 && eqLower(text, start, "sidebar")) return AREA_KEYS[0];
        if (best > 4 && wordLen === 3 && eqLower(text, start, "sub")) {
          if (matchesSuffixBoundary(text, i, "-session") || matchesSuffixBoundary(text, i, "-sessions")) best = 4;
        } else if (best > 7) {
          if (
            (wordLen === 5 && eqLower(text, start, "shell")) ||
            (wordLen === 10 && eqLower(text, start, "scrollback"))
          ) {
            best = 7;
          } else if (
            best > 10 &&
            (wordLen === 7 || wordLen === 8) &&
            eqLower(text, start, "setting") &&
            (wordLen === 7 || (text.charCodeAt(start + 7) | 32) === 115)
          ) {
            best = 10;
          } else if (
            best > 12 &&
            (wordLen === 8 || wordLen === 9) &&
            eqLower(text, start, "shortcut") &&
            (wordLen === 8 || (text.charCodeAt(start + 8) | 32) === 115)
          ) {
            best = 12;
          } else if (
            best > 13 &&
            (wordLen === 5 || wordLen === 6) &&
            eqLower(text, start, "split") &&
            (wordLen === 5 || (text.charCodeAt(start + 5) | 32) === 115)
          ) {
            best = 13;
          }
        }
        break;
      case 119: // 'w'
        if (wordLen === 9 && eqLower(text, start, "workspace")) {
          if (matchesSuffixBoundary(text, i, " group") || matchesSuffixBoundary(text, i, " groups"))
            return AREA_KEYS[0];
        } else if (best > 11 && wordLen === 4 && eqLower(text, start, "what")) {
          if (matchesSuffixBoundary(text, i, "'s new")) best = 11;
        } else if (
          best > 14 &&
          (wordLen === 6 || wordLen === 7) &&
          eqLower(text, start, "window") &&
          (wordLen === 6 || (text.charCodeAt(start + 6) | 32) === 115)
        ) {
          best = 14;
        }
        break;
      case 110: // 'n'
        if (best > 1 && wordLen === 3 && eqLower(text, start, "new") && matchesSuffixBoundary(text, i, " tab")) {
          best = 1;
        }
        break;
      case 99: // 'c'
        if (best > 2 && wordLen === 8 && eqLower(text, start, "composer")) {
          best = 2;
        } else if (best > 3 && wordLen === 5 && eqLower(text, start, "cloud")) {
          best = 3;
        } else if (
          best > 4 &&
          (wordLen === 4 || wordLen === 5) &&
          eqLower(text, start, "chat") &&
          (wordLen === 4 || (text.charCodeAt(start + 4) | 32) === 115)
        ) {
          best = 4;
        } else if (best > 5 && wordLen === 5 && eqLower(text, start, "chief")) {
          best = 5;
        }
        break;
      case 100: // 'd'
        if (best > 2 && wordLen === 9 && eqLower(text, start, "dictation")) best = 2;
        break;
      case 97: // 'a'
        if (
          best > 4 &&
          (wordLen === 5 || wordLen === 6) &&
          eqLower(text, start, "agent") &&
          (wordLen === 5 || (text.charCodeAt(start + 5) | 32) === 115)
        ) {
          best = 4;
        }
        break;
      case 116: // 't'
        if (best > 4 && wordLen === 10 && eqLower(text, start, "transcript")) {
          best = 4;
        } else if (
          best > 6 &&
          (wordLen === 3 || wordLen === 4) &&
          eqLower(text, start, "tab") &&
          (wordLen === 3 || (text.charCodeAt(start + 3) | 32) === 115)
        ) {
          best = 6;
        } else if (
          best > 7 &&
          (wordLen === 8 || wordLen === 9) &&
          eqLower(text, start, "terminal") &&
          (wordLen === 8 || (text.charCodeAt(start + 8) | 32) === 115)
        ) {
          best = 7;
        }
        break;
      case 104: // 'h'
        if (best > 5 && wordLen === 4 && eqLower(text, start, "home")) best = 5;
        break;
      case 98: // 'b'
        if (best > 8 && wordLen === 7 && eqLower(text, start, "browser")) best = 8;
        break;
      case 112: // 'p'
        if (best > 9 && wordLen === 7 && eqLower(text, start, "palette")) {
          best = 9;
        } else if (
          best > 13 &&
          (wordLen === 4 || wordLen === 5) &&
          eqLower(text, start, "pane") &&
          (wordLen === 4 || (text.charCodeAt(start + 4) | 32) === 115)
        ) {
          best = 13;
        }
        break;
      case 117: // 'u'
        if (best > 11) {
          if (wordLen === 6 && eqLower(text, start, "update") && matchesSuffixBoundary(text, i, " card")) best = 11;
          else if (wordLen === 7 && eqLower(text, start, "updated") && matchesSuffixBoundary(text, i, " card"))
            best = 11;
        }
        break;
      case 114: // 'r'
        if (best > 11) {
          if (wordLen === 7 && eqLower(text, start, "restart") && matchesSuffixBoundary(text, i, " to update"))
            best = 11;
          else if (wordLen === 4 && eqLower(text, start, "roll") && matchesSuffixBoundary(text, i, " back")) best = 11;
        }
        break;
      case 107: // 'k'
        if (best > 12 && wordLen === 4 && eqLower(text, start, "keys")) best = 12;
        break;
    }
  }
  return best < AREA_COUNT ? AREA_KEYS[best] : undefined;
}

/** The area a title (or, first, its subject's area label) names, else undefined. */
export function areaOf(title: string, label?: string): AreaKey | undefined {
  if (label) {
    const hit = matchArea(label);
    if (hit) return hit;
  }
  return title ? matchArea(title) : undefined;
}

/** The area of a commit subject: its own label, else what its readable title names. */
export function subjectArea(subject: string): AreaKey | undefined {
  return areaOf(readableChange(subject).title, changeArea(subject));
}

/** Changes in runs of one area: named areas first, the one with most changes first (ties keep
    the order they appear in), and the changes no area names last. */
export function byArea<T extends { area?: AreaKey }>(changes: T[]): { area?: AreaKey; items: T[] }[] {
  const n = changes.length;
  if (n === 0) return [];
  const slots: ({ area: AreaKey; items: T[] } | undefined)[] = [];
  slots.length = AREA_COUNT;
  const named: { area: AreaKey; items: T[] }[] = [];
  const namedFirst: number[] = [];
  let other: T[] | undefined;
  for (let index = 0; index < n; index += 1) {
    const change = changes[index]!;
    const area = change.area;
    if (area === undefined) {
      if (!other) other = [change];
      else other.push(change);
      continue;
    }
    const slot = AREA_INDEX[area];
    if (slot !== undefined) {
      let group = slots[slot];
      if (!group) {
        group = { area, items: [change] };
        slots[slot] = group;
        named.push(group);
        namedFirst.push(index);
      } else {
        group.items.push(change);
      }
    } else {
      let found: { area: AreaKey; items: T[] } | undefined;
      for (let i = 0; i < named.length; i += 1) {
        if (named[i]!.area === area) {
          found = named[i]!;
          break;
        }
      }
      if (found) found.items.push(change);
      else {
        named.push({ area, items: [change] });
        namedFirst.push(index);
      }
    }
  }
  const m = named.length;
  if (m > 1) {
    for (let i = 1; i < m; i += 1) {
      const g = named[i]!;
      const f = namedFirst[i]!;
      const gLen = g.items.length;
      let j = i - 1;
      while (j >= 0 && (named[j]!.items.length < gLen || (named[j]!.items.length === gLen && namedFirst[j]! > f))) {
        named[j + 1] = named[j]!;
        namedFirst[j + 1] = namedFirst[j]!;
        j -= 1;
      }
      named[j + 1] = g;
      namedFirst[j + 1] = f;
    }
  }
  if (!other) return named;
  const result: { area?: AreaKey; items: T[] }[] = named;
  result.push({ area: undefined, items: other });
  return result;
}
