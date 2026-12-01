// Out of CustomizeChecklist.tsx so that component file exports only components (check:refresh-exports).
import { type ChecklistGroup, type ChecklistGroupId, type ChecklistItem } from "../customizeChecklist";
import { rowsByKey } from "../schema";

/** Only opt-in groups offer recovery; default-on and managed switches stay unchanged. */
const TURN_OFF_GROUPS: ReadonlySet<ChecklistGroupId> = new Set(["code", "experiments", "labs", "library"]);

export function turnOffTargets(group: ChecklistGroup): ChecklistItem[] {
  if (!TURN_OFF_GROUPS.has(group.id)) return [];
  return group.items.filter(
    (item) =>
      item.on &&
      item.locked === null &&
      (group.id === "library" || group.id === "code" || rowsByKey.get(item.id)?.default !== true),
  );
}
