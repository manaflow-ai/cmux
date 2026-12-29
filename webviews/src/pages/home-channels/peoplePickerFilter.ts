import type { HomeParticipant } from "./types";

/// The picker's rows: the picked ones first in pick order, then the rest matching `needle`. `picked`
/// is looked up through a Set, so a long directory costs O(people + picked), not O(people * picked).
export function shownPeople(
  people: readonly HomeParticipant[],
  picked: ReadonlySet<string>,
  order: readonly string[],
  needle: string,
): HomeParticipant[] {
  const byId = new Map<string, HomeParticipant>();
  for (let i = 0; i < people.length; i += 1) byId.set(people[i]!.id, people[i]!);
  const out: HomeParticipant[] = [];
  for (let i = 0; i < order.length; i += 1) {
    const person = byId.get(order[i]!);
    if (person) out.push(person);
  }
  for (let i = 0; i < people.length; i += 1) {
    const person = people[i]!;
    if (picked.has(person.id)) continue;
    if (!needle || person.name.toLocaleLowerCase().includes(needle)) out.push(person);
  }
  return out;
}
