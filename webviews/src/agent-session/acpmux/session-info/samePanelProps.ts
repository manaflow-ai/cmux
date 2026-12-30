// Session Info's panel frame (SessionInfo.tsx SessionInfoPanel) draws again only when what it is
// handed changes. SessionInfoPresence draws on every snapshot (a running command's output, a streamed
// token), and hands the frame a new `presence` object and a new sections element each time, though
// both hold the same values: without this the frame drew on each one, with a scroll running too
// (Leo, 2026-11-06: "I think we should have it be, like, the same for the session info").
import { isValidElement } from "react";

/// The same values, one level down: plain objects and arrays by their members' identity.
function shallowSame(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  const aArr = Array.isArray(a);
  if (aArr !== Array.isArray(b)) return false;
  if (aArr) {
    const listA = a as readonly unknown[];
    const listB = b as readonly unknown[];
    if (listA.length !== listB.length) return false;
    for (let i = 0; i < listA.length; i += 1) {
      if (!Object.is(listA[i], listB[i])) return false;
    }
    return true;
  }
  const recA = a as Record<string, unknown>;
  const recB = b as Record<string, unknown>;
  let countA = 0;
  for (const key in recA) {
    if (!Object.prototype.hasOwnProperty.call(recA, key)) continue;
    countA += 1;
    if (!Object.prototype.hasOwnProperty.call(recB, key) || !Object.is(recA[key], recB[key])) return false;
  }
  let countB = 0;
  for (const key in recB) {
    if (Object.prototype.hasOwnProperty.call(recB, key)) countB += 1;
  }
  return countA === countB;
}

/// A prop the frame draws the same: the same value, an element of the same type and key with the
/// same props, or an object (the presence and its `props`) whose members are the same.
function samePart(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (isValidElement(a) || isValidElement(b)) {
    if (!isValidElement(a) || !isValidElement(b)) return false;
    return a.type === b.type && a.key === b.key && shallowSame(a.props, b.props);
  }
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  const recA = a as Record<string, unknown>;
  const recB = b as Record<string, unknown>;
  let countA = 0;
  for (const key in recA) {
    if (!Object.prototype.hasOwnProperty.call(recA, key)) continue;
    countA += 1;
    if (!Object.prototype.hasOwnProperty.call(recB, key) || !shallowSame(recA[key], recB[key])) return false;
  }
  let countB = 0;
  for (const key in recB) {
    if (Object.prototype.hasOwnProperty.call(recB, key)) countB += 1;
  }
  return countA === countB;
}

/// `memo`'s comparison for the panel frame: every prop drawn the same (samePart).
export function samePanelProps(previous: object, next: object): boolean {
  const prevRec = previous as Record<string, unknown>;
  const nextRec = next as Record<string, unknown>;
  let nextCount = 0;
  for (const key in nextRec) {
    if (!Object.prototype.hasOwnProperty.call(nextRec, key)) continue;
    nextCount += 1;
    if (!Object.prototype.hasOwnProperty.call(prevRec, key) || !samePart(prevRec[key], nextRec[key])) return false;
  }
  let prevCount = 0;
  for (const key in prevRec) {
    if (Object.prototype.hasOwnProperty.call(prevRec, key)) prevCount += 1;
  }
  return prevCount === nextCount;
}
