// The `kinds` filter of an `_acpmux/events` read, as acpmux applies it (hub/paging.rs), for the fake
// daemons tests answer reads with. With no `kinds`, or with "transcript", the read gets the
// transcript records these fakes hold. With only named kinds, such as the turn-end read before a
// page (direct.ts `wholeEndedTurn`: turn_end, turn_result, turn_error), it gets only records of
// those kinds. A fake that answered every record made each agent chunk look like a turn's end
// (#69264), so the page drew a whole ended turn that never ended.

/** A predicate over records for the `kinds` param of one `_acpmux/events` read. */
export function eventKindsFilter(kinds: unknown): (record: { dir?: unknown; kind?: unknown }) => boolean {
  if (!Array.isArray(kinds) || kinds.includes("transcript")) return () => true;
  const named = new Set(kinds.filter((kind): kind is string => typeof kind === "string"));
  return (record) =>
    (named.has("mux") && record.dir === "mux") || (typeof record.kind === "string" && named.has(record.kind));
}
