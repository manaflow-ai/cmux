/** Recaps arrive as plain sentences or a short list. Keep their words as compact bullet points. */
import { intl } from "../../../ui/intl";

const BULLET = /^(?:[-*•]|\d+[.)])\s+/;
const RECAP_CACHE_LIMIT = 128;
const recapPointsCache = new Map<string, readonly string[]>();

function computeRecapPoints(text: string, language: string): readonly string[] {
  const lines: string[] = [];
  let hasBullet = false;
  let start = 0;
  const len = text.length;
  while (start < len) {
    const end = text.indexOf("\n", start);
    const raw = end < 0 ? text.slice(start) : text.slice(start, end);
    const trimmed = raw.trim();
    if (trimmed) {
      if (!hasBullet && BULLET.test(trimmed)) hasBullet = true;
      lines.push(trimmed);
    }
    if (end < 0) break;
    start = end + 1;
  }
  if (lines.length === 0) return [];
  const out: string[] = [];
  if (hasBullet) {
    for (let i = 0; i < lines.length; i += 1) {
      const cleaned = lines[i]!.replace(BULLET, "");
      if (cleaned) out.push(cleaned);
    }
    return out;
  }
  const sentences = intl.Segmenter(language, { granularity: "sentence" });
  for (let i = 0; i < lines.length; i += 1) {
    for (const part of sentences.segment(lines[i]!)) {
      const trimmed = part.segment.trim();
      if (trimmed) out.push(trimmed);
    }
  }
  return out;
}

function recapPointsCached(text: string, language: string): readonly string[] {
  const key = `${language}\u0000${text}`;
  const hit = recapPointsCache.get(key);
  if (hit !== undefined) {
    recapPointsCache.delete(key);
    recapPointsCache.set(key, hit);
    return hit;
  }
  const computed = computeRecapPoints(text, language);
  if (recapPointsCache.size >= RECAP_CACHE_LIMIT) {
    const oldest = recapPointsCache.keys().next().value;
    if (oldest !== undefined) recapPointsCache.delete(oldest);
  }
  recapPointsCache.set(key, computed);
  return computed;
}

export function recapPoints(text: string, language: string): string[] {
  return [...recapPointsCached(text, language)];
}

export function recapHeight(text: string, width: number, lineHeight: number, language: string, lead = true): number {
  const points = recapPointsCached(text, language);
  const columns = Math.max(24, Math.floor(width / 8) - 6);
  let lines = 0;
  for (let i = 0; i < points.length; i += 1) {
    lines += Math.max(1, Math.ceil(points[i]!.length / columns));
  }
  return 24 + (lines + (lead ? 1 : 0)) * lineHeight + Math.max(0, points.length - 1) * 4 + (lead ? 4 : 0);
}
