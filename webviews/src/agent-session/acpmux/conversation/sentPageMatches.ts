import type { AcpmuxActivity } from "../model";
import { activityText, foldFind } from "./chatFind";
import type { SentEntry } from "./toolGroups";

/// The rows of a paged group Find mounts for `reveal`, ascending. A recipient's target matches on its
/// own row; a payload (text, file) the call's messages share, as a tag send's do, matches on the first
/// message that carries it alone, so one word in a 1,025-recipient send mounts one row, not every row.
export function sentPageMatches(entries: readonly SentEntry[], reveal: { toolId?: string; needle: string }): number[] {
  const firsts = new Map<AcpmuxActivity, number>();
  for (let at = 0; at < entries.length; at += 1) {
    const item = entries[at]!.item;
    if (!firsts.has(item)) firsts.set(item, at);
  }
  if (reveal.toolId !== undefined) {
    const matched: number[] = [];
    for (const [item, at] of firsts) {
      if (item.tool?.id === reveal.toolId) matched.push(at);
    }
    return matched;
  }
  const needle = reveal.needle;
  const hit = (value: string | undefined) => value !== undefined && foldFind(value).includes(needle);
  const payloads = new Map<AcpmuxActivity, Set<string>>();
  const own = (entry: SentEntry) => {
    if (entry.type !== "send") return false;
    if (hit(entry.send.target)) return true;
    if (!hit(entry.send.text) && !hit(entry.send.file)) return false;
    const key = `${entry.send.text ?? ""}\0${entry.send.file ?? ""}`;
    let seen = payloads.get(entry.item);
    if (!seen) {
      seen = new Set<string>();
      payloads.set(entry.item, seen);
    }
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  };
  // Every message of a batch shares its call: each call's text is folded once, not per message.
  const calls = new Map<AcpmuxActivity, boolean>();
  const inCall = (item: AcpmuxActivity) => {
    let found = calls.get(item);
    if (found === undefined) calls.set(item, (found = foldFind(activityText(item)).includes(needle)));
    return found;
  };
  const out: number[] = [];
  const reached = new Set<AcpmuxActivity>();
  for (let at = 0; at < entries.length; at += 1) {
    const entry = entries[at]!;
    if (own(entry) || (entry.type !== "send" && inCall(entry.item))) {
      out.push(at);
      reached.add(entry.item);
    }
  }
  let addedFallback = false;
  for (const [item, at] of firsts) {
    if (!reached.has(item) && inCall(item)) {
      out.push(at);
      addedFallback = true;
    }
  }
  if (addedFallback && out.length > 1) out.sort((x, y) => x - y);
  return out;
}
