// The harness owns its default menu: which lines it lists, and in which order. Within one line the
// bigger version goes first and takes the place the menu gave the line (Lawrence 2026-12-03: "put
// bigger numbers first since usually we want models with bigger numbers"; Claude Code's menu named
// Fable 5.1 where he wants 5.2), modelRank.ts `newestFirstInPlaces`. Only a harness without a menu
// report falls back to its newest available model per family. Provider duplicates have already been
// grouped. Current/recent selections never promote rows.
import currentFamilies from "../../../../web/data/model-catalog/current-families.json";
import { isDefaultChoice } from "./defaultChoice";
import { newestFirstInPlaces } from "./modelRank";

function allocArray<T>(length: number): T[] {
  const arr: T[] = [];
  arr.length = length;
  return arr;
}

type Model = {
  id: string;
  name: string;
  family?: string;
  release?: string;
  unavailable?: string;
  offers?: readonly { id: string; release?: string; unavailable?: string }[];
};

const INFER_CACHE_LIMIT = 2048;
const inferCache = new Map<string, string>();
const EMPTY_NUMS: readonly number[] = [];

function isDigit(code: number): boolean {
  return code >= 48 && code <= 57;
}

function isSep(code: number): boolean {
  return code === 45 || code === 95;
}

/** Matches `v?\d+(?:[.-]\d+)*(?=[-_]|$)` starting at `start`, returning the greedy end index or -1. */
function matchVersionTokenEnd(text: string, start: number): number {
  const len = text.length;
  let pos = start;
  if (pos < len) {
    const first = text.charCodeAt(pos);
    if (first === 118 || first === 86) pos += 1;
  }
  if (pos >= len || !isDigit(text.charCodeAt(pos))) return -1;
  while (pos < len && isDigit(text.charCodeAt(pos))) pos += 1;
  let best = pos === len || isSep(text.charCodeAt(pos)) ? pos : -1;
  while (pos < len) {
    const sep = text.charCodeAt(pos);
    if (sep !== 46 && sep !== 45) break;
    if (pos + 1 >= len || !isDigit(text.charCodeAt(pos + 1))) break;
    pos += 2;
    while (pos < len && isDigit(text.charCodeAt(pos))) pos += 1;
    if (pos === len || isSep(text.charCodeAt(pos))) best = pos;
  }
  return best;
}

/**
 * Single-pass zero-regex equivalent of:
 *   tail.replace(/\[[^\]]*\]/g, "")
 *       .replace(/(?:^|[-_])v?\d+(?:[.-]\d+)*(?=[-_]|$)/gi, "-")
 *       .replace(/\d+(?:\.\d+)*\/g, "")
 *       .replace(/[-_]+/g, "-")
 *       .replace(/^-|-$/g, "")
 *       .toLowerCase()
 */
function inferFamilyFromTail(tail: string): string {
  const cached = inferCache.get(tail);
  if (cached !== undefined) return cached;

  let text = tail;
  const openBracket = text.indexOf("[");
  if (openBracket >= 0) {
    let stripped = text.slice(0, openBracket);
    let pos = openBracket;
    while (pos < text.length) {
      const open = text.indexOf("[", pos);
      if (open < 0) {
        stripped += text.slice(pos);
        break;
      }
      if (open > pos) stripped += text.slice(pos, open);
      const close = text.indexOf("]", open + 1);
      if (close < 0) {
        stripped += text.slice(open);
        break;
      }
      pos = close + 1;
    }
    text = stripped;
  }

  const len = text.length;
  let out = "";
  let pendingDash = false;
  let hasNonAscii = false;
  let i = 0;

  while (i < len) {
    const code = text.charCodeAt(i);
    if (i === 0) {
      const end0 = matchVersionTokenEnd(text, 0);
      if (end0 > 0) {
        if (out.length > 0) pendingDash = true;
        i = end0;
        continue;
      }
    }
    if (isSep(code)) {
      const endSep = matchVersionTokenEnd(text, i + 1);
      if (endSep > 0) {
        if (out.length > 0) pendingDash = true;
        i = endSep;
        continue;
      }
      if (out.length > 0) pendingDash = true;
      i += 1;
      continue;
    }
    if (isDigit(code)) {
      i += 1;
      while (i < len && isDigit(text.charCodeAt(i))) i += 1;
      while (i + 1 < len && text.charCodeAt(i) === 46 && isDigit(text.charCodeAt(i + 1))) {
        i += 2;
        while (i < len && isDigit(text.charCodeAt(i))) i += 1;
      }
      continue;
    }
    if (pendingDash) {
      out += "-";
      pendingDash = false;
    }
    if (code >= 65 && code <= 90) {
      out += String.fromCharCode(code + 32);
    } else {
      if (code >= 128) hasNonAscii = true;
      out += text[i]!;
    }
    i += 1;
  }

  const result = hasNonAscii ? out.toLowerCase() : out;
  if (inferCache.size >= INFER_CACHE_LIMIT) inferCache.clear();
  inferCache.set(tail, result);
  return result;
}

function vendorAndTail(raw: string): { vendorLower: string; tail: string } {
  const lastSlash = raw.lastIndexOf("/");
  if (lastSlash < 0) return { vendorLower: "", tail: raw };
  const prevSlash = raw.lastIndexOf("/", lastSlash - 1);
  return {
    vendorLower: raw.slice(prevSlash + 1, lastSlash).toLowerCase(),
    tail: raw.slice(lastSlash + 1),
  };
}

/** Unknown family names stay data: remove version tokens, not a maintained list of model names. */
function familyKey(model: Model): string {
  const raw = model.release ?? model.id;
  const lastSlash = raw.lastIndexOf("/");
  let vendorLower = "";
  if (lastSlash >= 0) {
    const prevSlash = raw.lastIndexOf("/", lastSlash - 1);
    vendorLower = raw.slice(prevSlash + 1, lastSlash).toLowerCase();
  }
  if (model.family !== undefined) {
    return `${vendorLower}\u0000${model.family.toLowerCase()}`;
  }
  const tail = lastSlash >= 0 ? raw.slice(lastSlash + 1) : raw;
  return `${vendorLower}\u0000${inferFamilyFromTail(tail)}`;
}

// This orders known families, never limits their number or pins a reported family's version.
const familyOrder = new Map<string, number>();
{
  let index = 0;
  const familyMap = currentFamilies as Record<string, readonly Model[]>;
  for (const vendor in familyMap) {
    if (!Object.hasOwn(familyMap, vendor)) continue;
    const list = familyMap[vendor]!;
    for (let i = 0; i < list.length; i += 1) {
      const model = list[i]!;
      familyOrder.set(familyKey(model), index);
      familyOrder.set(familyKey({ ...model, family: undefined }), index);
      index += 1;
    }
  }
}

function parseIntSegment(text: string, start: number, end: number): number {
  if (end - start <= 15) {
    let acc = 0;
    for (let i = start; i < end; i += 1) acc = acc * 10 + (text.charCodeAt(i) - 48);
    return acc;
  }
  return Number(text.slice(start, end));
}

function parseVersionNumbers(model: Model): readonly number[] {
  const name = model.name;
  const dotSep = name.indexOf(" · ");
  const limit = dotSep >= 0 ? dotSep : name.length;
  for (let i = 0; i < limit; i += 1) {
    if (!isDigit(name.charCodeAt(i))) continue;
    const nums: number[] = [];
    let pos = i;
    while (true) {
      const start = pos;
      while (pos < limit && isDigit(name.charCodeAt(pos))) pos += 1;
      nums.push(parseIntSegment(name, start, pos));
      if (pos + 1 < limit && name.charCodeAt(pos) === 46 && isDigit(name.charCodeAt(pos + 1))) {
        pos += 1;
      } else {
        break;
      }
    }
    return nums;
  }

  const raw = model.release ?? model.id;
  let nums: number[] | undefined;
  let pos = 0;
  const len = raw.length;
  while (pos < len) {
    if (!isDigit(raw.charCodeAt(pos))) {
      pos += 1;
      continue;
    }
    const start = pos;
    pos += 1;
    while (pos < len && isDigit(raw.charCodeAt(pos))) pos += 1;
    nums ??= [];
    nums.push(parseIntSegment(raw, start, pos));
  }
  return nums ?? EMPTY_NUMS;
}

function parseReleaseVersion(model: Model): readonly number[] {
  const full = parseVersionNumbers(model);
  if (full.length === 0) return EMPTY_NUMS;
  let hasLarge = false;
  for (let i = 0; i < full.length; i += 1) {
    if (full[i]! >= 100_000) {
      hasLarge = true;
      break;
    }
  }
  if (!hasLarge) return full;
  const filtered: number[] = [];
  for (let i = 0; i < full.length; i += 1) {
    const part = full[i]!;
    if (part < 100_000) filtered.push(part);
  }
  return filtered.length > 0 ? filtered : EMPTY_NUMS;
}

function isVariantModel(model: Model): boolean {
  return model.id.includes("[") || model.name.includes(" · ");
}

function isNewerNums(
  left: readonly number[],
  leftVariant: boolean,
  right: readonly number[],
  rightVariant: boolean,
): boolean {
  const maxLen = left.length > right.length ? left.length : right.length;
  for (let i = 0; i < maxLen; i += 1) {
    const diff = (left[i] ?? 0) - (right[i] ?? 0);
    if (diff !== 0) return diff > 0;
  }
  // A context/mode variant belongs under More models when the ordinary model is also present.
  return rightVariant && !leftVariant;
}

/** `a` is a strictly older version than `b`. A variant of the same version is not, nor is a model
 *  whose name and id carry no version (a bare alias). A snapshot date is no version part, so
 *  `claude-opus-4-5` is not older than its dated snapshot `claude-opus-4-5-20251101`. */
function isOlderReleaseNums(left: readonly number[], right: readonly number[]): boolean {
  if (left.length === 0 || right.length === 0) return false;
  const maxLen = left.length > right.length ? left.length : right.length;
  for (let i = 0; i < maxLen; i += 1) {
    const diff = (left[i] ?? 0) - (right[i] ?? 0);
    if (diff !== 0) return diff < 0;
  }
  return false;
}

function isModelAvailable(model: Model): boolean {
  const offers = model.offers;
  if (!offers) return !model.unavailable;
  for (let i = 0; i < offers.length; i += 1) {
    if (!offers[i]!.unavailable) return true;
  }
  return false;
}

function isModelRunning(model: Model, running: string | undefined): boolean {
  if (!running) return false;
  const offers = model.offers;
  if (!offers) return model.id === running || model.release === running;
  for (let i = 0; i < offers.length; i += 1) {
    const offer = offers[i]!;
    if (offer.id === running || offer.release === running) return true;
  }
  return false;
}

/**
 * The models of `menu` that an entry of the same product line outdates: a menu model of a declared
 * catalog family whose line the same menu also lists at a newer version folds, so every tab shows
 * its lines' current versions. A release the catalog has not seen yet (claude-fable-5-2 the day it
 * ships) has no family; it takes the one its id's line already has in this menu, so it leads that
 * line at once. Context variants of one version stay, inferred families never fold, and the chat's
 * running model keeps its row: folding never hides the live choice.
 */
export function olderInMenu<T extends Model>(menu: Iterable<T>, running?: string): Set<T> {
  const models = Array.isArray(menu) ? (menu as readonly T[]) : [...menu];
  const count = models.length;
  if (count <= 1) return new Set<T>();

  const vendors = allocArray<string>(count);
  const inferredKeys = allocArray<string>(count);
  const lines = new Map<string, string>();

  for (let i = 0; i < count; i += 1) {
    const model = models[i]!;
    const { vendorLower, tail } = vendorAndTail(model.release ?? model.id);
    const inferredKey = `${vendorLower}\u0000${inferFamilyFromTail(tail)}`;
    vendors[i] = vendorLower;
    inferredKeys[i] = inferredKey;
    if (model.family) lines.set(inferredKey, model.family);
  }

  const lineKeys = allocArray<string | undefined>(count);
  const versions = allocArray<readonly number[] | undefined>(count);
  const newest = new Map<string, { ver: readonly number[] }>();

  for (let i = 0; i < count; i += 1) {
    const model = models[i]!;
    const inferredKey = inferredKeys[i]!;
    const family = model.family ?? lines.get(inferredKey);
    if (!family) continue;
    const key = `${vendors[i]!}\u0000${family.toLowerCase()}\u0000${inferredKey}`;
    lineKeys[i] = key;
    const ver = parseReleaseVersion(model);
    versions[i] = ver;
    // An unavailable model (for example a greyed-out model requiring a CLI update) must not
    // outdate and fold the user's working model of the same product line into "More models".
    if (!isModelAvailable(model)) continue;
    const previous = newest.get(key);
    if (!previous || isOlderReleaseNums(previous.ver, ver)) {
      newest.set(key, { ver });
    }
  }

  const out = new Set<T>();
  for (let i = 0; i < count; i += 1) {
    const key = lineKeys[i];
    if (!key) continue;
    const lead = newest.get(key);
    if (!lead) continue;
    const model = models[i]!;
    if (isOlderReleaseNums(versions[i]!, lead.ver) && !isModelRunning(model, running)) {
      out.add(model);
    }
  }
  return out;
}

export function relevantModelSections<T extends Model>(
  models: readonly T[],
  top: readonly string[] | undefined,
  running?: string,
): { shown: T[]; more: T[] } {
  const chosen = new Set<T>();
  if (top !== undefined) {
    const byIdOrRelease = new Map<string, T>();
    for (let i = 0; i < models.length; i += 1) {
      const candidate = models[i]!;
      const offers = candidate.offers;
      if (offers) {
        for (let j = 0; j < offers.length; j += 1) {
          const offer = offers[j]!;
          if (!byIdOrRelease.has(offer.id)) byIdOrRelease.set(offer.id, candidate);
          if (offer.release !== undefined && !byIdOrRelease.has(offer.release)) {
            byIdOrRelease.set(offer.release, candidate);
          }
        }
      } else {
        if (!byIdOrRelease.has(candidate.id)) byIdOrRelease.set(candidate.id, candidate);
        if (candidate.release !== undefined && !byIdOrRelease.has(candidate.release)) {
          byIdOrRelease.set(candidate.release, candidate);
        }
      }
    }
    for (let i = 0; i < top.length; i += 1) {
      const model = byIdOrRelease.get(top[i]!);
      if (model && isModelAvailable(model)) chosen.add(model);
    }
    // A harness that reports its whole live list (Codex: every GPT generation, Claude Code through
    // a gateway) would otherwise list its tab flat (https://github.com/manaflow-ai/cmux/issues/29915).
    if (chosen.size > 1) {
      for (const model of olderInMenu(chosen, running)) chosen.delete(model);
    }
  } else {
    const families = new Map<string, { model: T; ver: readonly number[]; variant: boolean; order: number }>();
    for (let i = 0; i < models.length; i += 1) {
      const model = models[i]!;
      if (!isModelAvailable(model)) continue;
      const key = familyKey(model);
      const previous = families.get(key);
      if (!previous) {
        families.set(key, {
          model,
          ver: parseVersionNumbers(model),
          variant: isVariantModel(model),
          order: familyOrder.get(key) ?? Infinity,
        });
      } else {
        const ver = parseVersionNumbers(model);
        const variant = isVariantModel(model);
        if (isNewerNums(ver, variant, previous.ver, previous.variant)) {
          previous.model = model;
          previous.ver = ver;
          previous.variant = variant;
        }
      }
    }
    const ordered: { model: T; order: number }[] = [];
    for (const entry of families.values()) ordered.push(entry);
    if (ordered.length > 1) ordered.sort((a, b) => a.order - b.order);
    for (let i = 0; i < ordered.length; i += 1) chosen.add(ordered[i]!.model);
  }
  const shown: T[] = [];
  for (const model of chosen) shown.push(model);
  const more: T[] = [];
  for (let i = 0; i < models.length; i += 1) {
    const model = models[i]!;
    if (!chosen.has(model)) more.push(model);
  }
  return newestFirstInPlaces(
    shown,
    more,
    (model) => model.name,
    // The running model keeps its row (folding never hides the live choice); the agent's Default and
    // models the person can't pick never move.
    {
      fixed: (model) => !isModelAvailable(model) || isDefaultChoice(model),
      keep: (model) => isModelRunning(model, running),
    },
  );
}
