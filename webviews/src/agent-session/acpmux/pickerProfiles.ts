// The installed launch configurations shown as named harness entries. buildPickerCatalog
// folds profiles of one family into one harness entry; these restore those configurations without
// presenting internal launchers as signed-in accounts. Account uses route identities separately.
import { agentKey } from "../shared/agentKey";
import type { AcpmuxSnapshot } from "./model";

type Entry = AcpmuxSnapshot["catalog"][number];

/// One installed profile of a harness: its acpmux id and the name the menu shows.
export type PickerProfile = { id: string; name: string; unavailable?: string };

/// acpmux's family for a profile, as buildPickerCatalog joins it to a catalog harness.
const familyOf = (entry: Entry) => entry.family ?? agentKey(entry.id) ?? entry.id;

function toProfile(entry: Entry): PickerProfile {
  // A profile named only by its id is shown by it ("claude-sr"): its brand's name would read as
  // the harness's own profile.
  const name = entry.name && entry.name !== entry.id ? entry.name : entry.id;
  return entry.unavailable && !entry.probeFailed
    ? { id: entry.id, name, unavailable: entry.unavailable }
    : { id: entry.id, name };
}

/// Every global profile of `acpmuxHarness`'s family, in acpmux's order (that profile among them);
/// none when acpmux does not list it. A folder's profiles stay out: the picker lists them on their own.
export function familyProfiles(catalog: readonly Entry[], acpmuxHarness: string | null | undefined): PickerProfile[] {
  if (!acpmuxHarness) return [];
  let chosen: Entry | undefined;
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (entry.id === acpmuxHarness && !entry.folder) {
      chosen = entry;
      break;
    }
  }
  if (!chosen || chosen.endpoint) return [];
  const family = familyOf(chosen);
  const out: PickerProfile[] = [];
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (entry.folder || entry.endpoint || entry.pickable === false) continue;
    if (familyOf(entry) !== family) continue;
    out.push(toProfile(entry));
  }
  return out;
}

/// `familyProfiles` for each harness of the picker's catalog, by the acpmux id its entry carries.
export function catalogProfiles(
  catalog: readonly Entry[],
  harnesses: readonly { acpmuxHarness: string | null }[],
): Record<string, PickerProfile[]> {
  const out: Record<string, PickerProfile[]> = {};
  if (harnesses.length === 0) return out;
  const familyById = new Map<string, string | null>();
  const profilesByFamily = new Map<string, PickerProfile[]>();
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (entry.folder) continue;
    if (entry.endpoint) {
      if (!familyById.has(entry.id)) familyById.set(entry.id, null);
      continue;
    }
    const family = familyOf(entry);
    if (!familyById.has(entry.id)) familyById.set(entry.id, family);
    if (entry.pickable === false) continue;
    let list = profilesByFamily.get(family);
    if (!list) {
      list = [];
      profilesByFamily.set(family, list);
    }
    list.push(toProfile(entry));
  }
  for (let i = 0; i < harnesses.length; i += 1) {
    const acpmuxHarness = harnesses[i]!.acpmuxHarness;
    if (!acpmuxHarness) continue;
    const family = familyById.get(acpmuxHarness);
    if (!family) {
      out[acpmuxHarness] = [];
      continue;
    }
    const list = profilesByFamily.get(family);
    out[acpmuxHarness] = list ? list.slice() : [];
  }
  return out;
}
