import type { ClaimCheck } from "../model";

/// A piece of prose: plain text, or a claim's phrase with its check.
export type ClaimPiece = string | { claim: ClaimCheck; text: string };

type ClaimHit = { start: number; end: number; claim: ClaimCheck };

/// `text` cut at the phrases of `claims` (a reply's, model.ts `claims`), in reading order. A phrase
/// the text does not hold, as a whole, is not drawn: a claim the renderer split (across emphasis or
/// a link) gets no mark rather than a mark on part of it.
export function splitClaims(text: string, claims: readonly ClaimCheck[] | undefined): ClaimPiece[] {
  if (!claims?.length || !text) return [text];
  if (claims.length === 1) {
    const claim = claims[0]!;
    const needle = claim.text;
    const needleLen = needle.length;
    if (needleLen === 0) return [text];
    let start = text.indexOf(needle, 0);
    if (start < 0) return [text];
    const out: ClaimPiece[] = [];
    let at = 0;
    while (start >= 0) {
      if (start > at) out.push(text.slice(at, start));
      out.push({ claim, text: needle });
      at = start + needleLen;
      start = text.indexOf(needle, at);
    }
    if (at < text.length) out.push(text.slice(at));
    return out;
  }

  let hits: ClaimHit[] = [];
  for (let c = 0; c < claims.length; c += 1) {
    const claim = claims[c]!;
    const needle = claim.text;
    const needleLen = needle.length;
    if (needleLen === 0) continue;
    let start = text.indexOf(needle, 0);
    if (start < 0) continue;
    const hitLen = hits.length;
    if (hitLen === 0) {
      while (start >= 0) {
        const end = start + needleLen;
        hits.push({ start, end, claim });
        start = text.indexOf(needle, end);
      }
      continue;
    }
    let hitIdx = 0;
    let added: ClaimHit[] | undefined;
    while (start >= 0) {
      const end = start + needleLen;
      while (hitIdx < hitLen && hits[hitIdx]!.end <= start) hitIdx += 1;
      if (hitIdx >= hitLen || hits[hitIdx]!.start >= end) {
        if (!added) added = [];
        added.push({ start, end, claim });
      }
      start = text.indexOf(needle, end);
    }
    if (added) {
      if (hits[hitLen - 1]!.end <= added[0]!.start) {
        for (let k = 0; k < added.length; k += 1) hits.push(added[k]!);
      } else {
        const merged: ClaimHit[] = [];
        let a = 0;
        let b = 0;
        while (a < hitLen && b < added.length) {
          if (hits[a]!.start <= added[b]!.start) merged.push(hits[a++]!);
          else merged.push(added[b++]!);
        }
        while (a < hitLen) merged.push(hits[a++]!);
        while (b < added.length) merged.push(added[b++]!);
        hits = merged;
      }
    }
  }
  if (!hits.length) return [text];
  const out: ClaimPiece[] = [];
  let at = 0;
  for (let i = 0; i < hits.length; i += 1) {
    const hit = hits[i]!;
    if (hit.start > at) out.push(text.slice(at, hit.start));
    out.push({ claim: hit.claim, text: hit.claim.text });
    at = hit.end;
  }
  if (at < text.length) out.push(text.slice(at));
  return out;
}
