import type { AcpmuxPermission } from "./model";
import type { PermissionClientState } from "./permissions/protocol";

type PermissionOption = AcpmuxPermission["options"][number];

const ALWAYS = /always/i;
const always = (option: PermissionOption) =>
  (option.id.length >= 6 && ALWAYS.test(option.id)) || (option.name.length >= 6 && ALWAYS.test(option.name));

/// The key shown on each option of a permission ask, by option id: y allows once, a always
/// allows, n denies. Agents name options their own way, so the allow flag and "always" in the id
/// or name decide; an option left over shows its position, 1 to 9.
export function permissionKeys(options: readonly PermissionOption[]): Map<string, string> {
  const len = options.length;
  let yId: string | undefined;
  let aId: string | undefined;
  let nId: string | undefined;
  let rescanA = false;
  let rescanN = false;
  for (let i = 0; i < len; i += 1) {
    const option = options[i]!;
    const id = option.id;
    const isAlways = always(option);
    if (option.allow) {
      if (!isAlways) {
        if (yId === undefined) {
          yId = id;
          if (aId === id) {
            aId = undefined;
            rescanA = true;
          }
          if (nId === id) {
            nId = undefined;
            rescanN = true;
          }
        }
      } else if (aId === undefined && id !== yId) {
        aId = id;
        if (nId === id) {
          nId = undefined;
          rescanN = true;
        }
      }
    } else if (!isAlways && nId === undefined && id !== yId && id !== aId) {
      nId = id;
    }
    if (yId !== undefined && aId !== undefined && nId !== undefined) break;
  }
  if (rescanA && aId === undefined) {
    for (let i = 0; i < len; i += 1) {
      const option = options[i]!;
      if (option.id !== yId && option.allow && always(option)) {
        aId = option.id;
        if (nId === aId) {
          nId = undefined;
          rescanN = true;
        }
        break;
      }
    }
  }
  if (rescanN && nId === undefined) {
    for (let i = 0; i < len; i += 1) {
      const option = options[i]!;
      if (option.id !== yId && option.id !== aId && !option.allow && !always(option)) {
        nId = option.id;
        break;
      }
    }
  }
  const keys = new Map<string, string>();
  for (let i = 0; i < len; i += 1) {
    const id = options[i]!.id;
    if (id === yId) keys.set(id, "y");
    else if (id === aId) keys.set(id, "a");
    else if (id === nId) keys.set(id, "n");
    else if (i < 9 && !keys.has(id)) keys.set(id, String(i + 1));
  }
  return keys;
}

/// The option `key` answers with: its letter, or any option's position (1 to 9).
export function permissionOption(
  options: readonly PermissionOption[],
  keys: ReadonlyMap<string, string>,
  key: string,
): PermissionOption | undefined {
  if (key.length === 1) {
    const code = key.charCodeAt(0);
    if (code >= 49 && code <= 57) return options[code - 49];
  }
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    if (keys.get(option.id) === key) return option;
  }
  return undefined;
}

/// Whether the single permission card answers the permission shortcuts: not while a permission
/// group waits (pending, or still collecting), whose panel answers them, so one ⌥⌘1 never allows
/// a group and an ungrouped ask at once.
export function cardTakesShortcuts(groups: PermissionClientState | undefined): boolean {
  if (!groups?.supported) return true;
  const list = groups.groups;
  for (let i = 0; i < list.length; i += 1) {
    const state = list[i]!.state;
    if (state === "pending" || state === "collecting") return false;
  }
  return true;
}

/// Whether `permission` draws as the single card: a grouped ask only while no permission group on
/// screen holds it. One whose group is not read yet (a peer's read waits on its attach) is the single
/// card at once, and the group's panel takes it when the read lands; one restored groups already
/// hold is the panel's only, never on both. An ask acpmux did not group stays the single card.
export function askOnSingleCard(
  permission: { pending?: boolean; permissionId: string; groupId?: string } | undefined,
  groups: PermissionClientState | undefined,
): boolean {
  if (!permission?.pending) return false;
  if (!groups?.supported || !permission.groupId) return true;
  const targetId = permission.permissionId;
  const list = groups.groups;
  for (let i = 0; i < list.length; i += 1) {
    const items = list[i]!.items;
    for (let j = 0; j < items.length; j += 1) {
      if (items[j]!.permissionId === targetId) return false;
    }
  }
  return true;
}

/// The ask kept on its single card while the person writes a deny's instructions on it (`held`, from
/// the card's draft), even after a group read hands it to the group's panel: the card unmounting would
/// lose what they typed, and the panel takes no instructions. It goes once it is no longer pending.
export function heldOnCard<P extends { pending?: boolean; permissionId: string }>(
  held: P | undefined,
  permission: P | undefined,
  groups: PermissionClientState | undefined,
): P | undefined {
  if (!held) return undefined;
  const targetId = held.permissionId;
  if (permission?.permissionId === targetId) return permission.pending ? permission : undefined;
  const list = groups?.groups;
  if (!list) return undefined;
  for (let i = 0; i < list.length; i += 1) {
    const items = list[i]!.items;
    for (let j = 0; j < items.length; j += 1) {
      const item = items[j]!;
      if (item.permissionId === targetId && item.state === "pending") return held;
    }
  }
  return undefined;
}
