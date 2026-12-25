// A list the host sends whole on every change (a push, a read) arrives as new objects even where
// nothing changed, so a memo row would draw again for each. `useKeptItems` hands back the list with
// each item equal to the one the last list had under its id replaced by that one: a row whose item
// did not change keeps its props and skips the new list. Built once per new list, not per render.
import { useState } from "react";
import { sameJson } from "../../sameJson";

export function useKeptItems<T>(items: readonly T[], idOf: (item: T) => string): T[] {
  const [kept, setKept] = useState(() => ({ items, out: [...items] }));
  if (kept.items === items) return kept.out;
  const held = new Map<string, T>();
  for (let i = 0; i < kept.out.length; i += 1) {
    const item = kept.out[i]!;
    held.set(idOf(item), item);
  }
  const out: T[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const old = held.get(idOf(item));
    out.push(old !== undefined && sameJson(old, item) ? old : item);
  }
  setKept({ items, out });
  return out;
}
