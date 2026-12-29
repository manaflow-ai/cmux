// The slash commands and skills the person picked last, for the + menu's few recent rows (Leo,
// 2026-11-01: "our + button results are still really bad"). The + menu lists at most
// PLUS_RECENT_COMMANDS of them; every other command and skill stays under / (the slash list, which
// the + menu's "Commands and skills…" row opens). Local UI memory, never sent to the host.
import type { SlashCommand } from "./slashCommands";

const RECENT_COMMANDS_KEY = "cmux.acpmux.recentSlashCommands";
/// How many names are kept: more than the menu shows, so a command the next chat's agent doesn't
/// advertise doesn't push out the ones it does.
const RECENT_COMMANDS_LIMIT = 12;
/// How many recent commands the + menu lists, at most.
export const PLUS_RECENT_COMMANDS = 3;

const EMPTY_RECENT_COMMANDS: readonly string[] = [];
let cachedRecent: { raw: string | null; list: readonly string[] } | undefined;

function readRecentCommandNames(): { raw: string | null | undefined; list: readonly string[] } {
  try {
    const raw = globalThis.localStorage?.getItem(RECENT_COMMANDS_KEY) ?? null;
    if (cachedRecent && cachedRecent.raw === raw) return cachedRecent;
    if (raw === null) {
      cachedRecent = { raw: null, list: EMPTY_RECENT_COMMANDS };
      return cachedRecent;
    }
    let list: readonly string[] = EMPTY_RECENT_COMMANDS;
    try {
      const value: unknown = JSON.parse(raw);
      if (Array.isArray(value)) {
        const cleaned: string[] = [];
        for (let i = 0; i < value.length && cleaned.length < RECENT_COMMANDS_LIMIT; i += 1) {
          const item = value[i];
          if (typeof item === "string" && item.length > 0) cleaned.push(item);
        }
        list = cleaned;
      }
    } catch {
      list = EMPTY_RECENT_COMMANDS;
    }
    cachedRecent = { raw, list };
    return cachedRecent;
  } catch {
    return { raw: undefined, list: EMPTY_RECENT_COMMANDS };
  }
}

export function loadRecentCommandNames(): string[] {
  return readRecentCommandNames().list.slice();
}

/// Puts `name` first in the kept list and returns the new list.
export function rememberRecentCommand(name: string): string[] {
  const { raw: currentRaw, list: existing } = readRecentCommandNames();
  let hasLaterDuplicate = false;
  for (let i = 1; i < existing.length; i += 1) {
    if (existing[i] === name) {
      hasLaterDuplicate = true;
      break;
    }
  }
  if (existing[0] === name && !hasLaterDuplicate && currentRaw !== null && currentRaw !== undefined) {
    return existing.slice();
  }
  const next: string[] = [name];
  for (let i = 0; i < existing.length && next.length < RECENT_COMMANDS_LIMIT; i += 1) {
    const entry = existing[i]!;
    if (entry !== name) next.push(entry);
  }
  const serialized = JSON.stringify(next);
  try {
    const storage = globalThis.localStorage;
    if (storage && currentRaw !== serialized) {
      storage.setItem(RECENT_COMMANDS_KEY, serialized);
      cachedRecent = { raw: serialized, list: next };
    }
  } catch {
    // Private windows and blocked storage keep the menu working without recents.
  }
  return next.slice();
}

/// The kept names this chat's agent advertises, most recent first, at most PLUS_RECENT_COMMANDS.
/// Goal has its own + row, so it is never a recent one.
export function recentCommands(
  names: readonly string[],
  commands: readonly SlashCommand[] | undefined,
): SlashCommand[] {
  if (!names.length || !commands?.length) return [];
  const byName = new Map<string, SlashCommand>();
  for (let i = 0; i < commands.length; i += 1) {
    const command = commands[i]!;
    byName.set(command.name, command);
  }
  const picked: SlashCommand[] = [];
  const seen = new Set<SlashCommand>();
  for (let i = 0; i < names.length; i += 1) {
    const command = byName.get(names[i]!);
    if (!command || command.name.toLowerCase() === "goal" || seen.has(command)) continue;
    seen.add(command);
    picked.push(command);
    if (picked.length === PLUS_RECENT_COMMANDS) break;
  }
  return picked;
}
