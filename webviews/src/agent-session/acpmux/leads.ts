// The leaders (Leo, 2026-11-02: "i need to be able to see and talk to the leaders of every
// respective thing"): the coordinator, its deputies and the area owners. Each starts its lanes
// from its own chat, and acpmux tags every such lane `lane.reportsTo` with that chat's id
// (crates/acpmux/src/hub/lane_reports.rs), so a leader is derived, never listed by hand: a live
// chat that at least one live chat reports to. `acpmux ls --leads` derives the same
// (crates/acpmux/src/cli/run/ls_leads.rs).
import { type AcpmuxSessionEntry, normalizedSessionEntry } from "./sessionList";
import { intl } from "../../ui/intl";

export type Lead = {
  entry: AcpmuxSessionEntry;
  /** The live chats that report to it, by name. */
  reports: AcpmuxSessionEntry[];
};

/** A lane names its leader by bare id on its own machine: the pair is the leader's key. */
const key = (peer: string | undefined, id: string) => `${peer ?? ""}\u0000${id}`;

const live = (entry: AcpmuxSessionEntry) => entry.status !== "closed" && !entry.archived && !entry.side;

type Sessions = readonly (Record<string, any> & { sessionId: string })[];

/// The New Tab page asks on every render (NewTabScreen.tsx), and a render that is not a new chat list (a keystroke,
/// the clock) hands in the same array: 1 ms a render at 11k chats. A chat list is never changed in place (a change is
/// a new array, sessionIndex.ts `noteReplaced`), so the leaders of one array are kept for it.
const leadersOf = new WeakMap<Sessions, Lead[]>();

/** The leaders among `sessions`, the one with the most reports first, then by title. */
export function leaders(sessions: Sessions): Lead[] {
  let out = leadersOf.get(sessions);
  if (!out) leadersOf.set(sessions, (out = leadersUncached(sessions)));
  return out;
}

/** `leaders` worked out again, kept as its test's oracle. */
export function leadersUncached(sessions: Sessions): Lead[] {
  const entries: AcpmuxSessionEntry[] = [];
  const reports = new Map<string, AcpmuxSessionEntry[]>();
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = normalizedSessionEntry(sessions[i]!);
    if (!live(entry)) continue;
    entries.push(entry);
    if (!entry.reportsTo || entry.reportsTo === entry.sessionId) continue;
    const at = key(entry.peer, entry.reportsTo);
    // In place: a copy per report was the square of a lead's fan-out (180 at Leo's scale).
    const list = reports.get(at);
    if (list) list.push(entry);
    else reports.set(at, [entry]);
  }
  if (reports.size === 0) return [];
  const seen = new Set<string>();
  const ranked: { lead: Lead; title: string }[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    const at = key(entry.peer, entry.sessionId);
    const below = reports.get(at);
    if (!below || seen.has(at)) continue;
    seen.add(at);
    ranked.push({
      lead: { entry, reports: below },
      title: entry.displayTitle ?? entry.name ?? entry.sessionId,
    });
  }
  if (ranked.length > 1) {
    const collator = intl.Collator();
    ranked.sort((a, b) => b.lead.reports.length - a.lead.reports.length || collator.compare(a.title, b.title));
  }
  const out: Lead[] = [];
  for (let i = 0; i < ranked.length; i += 1) out.push(ranked[i]!.lead);
  return out;
}
