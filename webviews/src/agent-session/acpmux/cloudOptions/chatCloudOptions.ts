import { useMemo, useState } from "react";
import { currentCloudPlan, useCloudTeams } from "../cloudMachines";
import { cloudOptionsForSend } from "./cloudOptionsModel";
import type { CloudOptionsPick, CloudOptionsState } from "./types";

/// The composer's current project is authoritative once it has a value. The New Tab page can report the
/// project it was showing earlier in the same generation while the composer is being changed.
export function projectForCloudOptions(
  projectDraft: string | undefined,
  newTabProject: { page: number; project?: string } | undefined,
  newTabGeneration: number,
): string | undefined {
  if (projectDraft !== undefined) return projectDraft;
  return newTabProject?.page === newTabGeneration ? newTabProject.project : undefined;
}

/// A new chat's Cloud options, held per chat (App.tsx, with its run mode and environment pick, as
/// chatCloudEnvironment.ts holds the environment), and remembered per project: a new chat in a project starts with the
/// options last picked for it (https://github.com/manaflow-ai/cmux/issues/76080), else with nothing picked, so a pick
/// never rides into a later chat's send or another project. Picking another folder or repository loads that
/// project's options (``switchedTo``). A send keeps the pick: a failed start's Retry names the same team, size and snapshot.
export function useChatCloudOptions(
  chat: string,
  project?: string,
): {
  pick: CloudOptionsPick;
  forSend(): ReturnType<typeof cloudOptionsForSend>;
} {
  const teams = useCloudTeams();
  const key = projectKey(project);
  const [held, setHeld] = useState<{ chat: string; project?: string; value: CloudOptionsState }>(() =>
    key ? { chat, project: key, value: savedProjectCloudOptions(key) } : { chat, value: savedProjectCloudOptions(key) },
  );
  const same = held.chat === chat && held.project === key;
  const value = same ? held.value : switchedTo(held, chat, key);
  // Another chat or project: its own options in this render, before anything reads the old one's pick.
  if (!same) {
    // Picks carried into a project that remembered none become its own (idempotent: safe to repeat on a re-render).
    if (held.chat === chat && value === held.value) saveProjectCloudOptions(key, value);
    setHeld(key ? { chat, project: key, value } : { chat, value });
  }
  // The same pick object while the chat and its pick stay: the composer's run rows take it, and a new object each
  // render drew the composer again on every pane event.
  const pick = useMemo<CloudOptionsPick>(
    () => ({
      value,
      onChange: (patch) =>
        setHeld((current) => {
          const base = current.chat === chat && current.project === key ? current.value : value;
          const next = mergeCloudOptions(base, patch);
          saveProjectCloudOptions(key, next);
          return key ? { chat, project: key, value: next } : { chat, value: next };
        }),
    }),
    [chat, key, value],
  );
  return { pick, forSend: () => cloudOptionsForSend(value, currentCloudPlan(), teams) };
}

/// The options after a switch: another chat, or another project, starts with that project's remembered options
/// (none: nothing picked). One exception: a chat's first project that remembers nothing keeps what the chat picked
/// before any project (options picked before the folder are not dropped by picking it).
function hasOwnKeys(obj: object): boolean {
  for (const key in obj) {
    if (Object.hasOwn(obj, key)) return true;
  }
  return false;
}

function switchedTo(
  held: { chat: string; project?: string; value: CloudOptionsState },
  chat: string,
  project: string | undefined,
): CloudOptionsState {
  const saved = savedProjectCloudOptions(project);
  if (held.chat !== chat || held.project !== undefined || hasOwnKeys(saved)) return saved;
  return held.value;
}

const STORAGE_KEY = "cmux.acpmux.cloudOptionsByProject";
/// Most projects remembered; the least recently picked go first.
export const MAX_REMEMBERED_PROJECTS = 100;
const TRAILING_SLASH_RE = /(.)\/+$/;
const EMPTY_RECORD: Readonly<Record<string, CloudOptionsState>> = Object.freeze({});

/// A project as the options remember it: its folder (no trailing slash) or repository; none for no project.
function projectKey(project: string | undefined): string | undefined {
  const trimmed = project?.trim().replace(TRAILING_SLASH_RE, "$1");
  return trimmed ? trimmed : undefined;
}

/// What a project remembers: the team, size, snapshot, environment and MCP servers. Never the variables: a dependency
/// variable can hold a plain value, which must not sit in the page's storage.
function remembered(value: CloudOptionsState): CloudOptionsState {
  const kept: CloudOptionsState = {};
  if (typeof value.team === "string" && value.team) kept.team = value.team;
  if (typeof value.size === "string" && value.size) kept.size = value.size;
  if (typeof value.snapshot === "string" && value.snapshot) kept.snapshot = value.snapshot;
  if (typeof value.environment === "string" && value.environment) kept.environment = value.environment;
  if (Array.isArray(value.mcpServers)) {
    const servers: string[] = [];
    for (let i = 0; i < value.mcpServers.length; i += 1) {
      const id = value.mcpServers[i];
      if (typeof id === "string" && id.length > 0) servers.push(id);
    }
    kept.mcpServers = servers;
  }
  return kept;
}

let cachedAll: { raw: string | null; value: Readonly<Record<string, CloudOptionsState>> } | undefined;

function readAll(): Readonly<Record<string, CloudOptionsState>> {
  try {
    const raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
    if (cachedAll && cachedAll.raw === raw) return cachedAll.value;
    if (raw === null) {
      cachedAll = { raw: null, value: EMPTY_RECORD };
      return EMPTY_RECORD;
    }
    const parsed: unknown = JSON.parse(raw);
    const value =
      parsed && typeof parsed === "object" && !Array.isArray(parsed)
        ? (parsed as Record<string, CloudOptionsState>)
        : EMPTY_RECORD;
    cachedAll = { raw, value };
    return value;
  } catch {
    return EMPTY_RECORD;
  }
}

/// The options last picked for `project` (none: nothing picked).
export function savedProjectCloudOptions(project: string | undefined): CloudOptionsState {
  const key = projectKey(project);
  if (!key) return EMPTY;
  const all = readAll();
  const saved = Object.hasOwn(all, key) ? all[key] : undefined;
  return saved && typeof saved === "object" ? remembered(saved) : EMPTY;
}

/// Remembers `value` as `project`'s options (nothing picked forgets it), most recent last.
export function saveProjectCloudOptions(project: string | undefined, value: CloudOptionsState): void {
  const key = projectKey(project);
  if (!key) return;
  const all: Record<string, CloudOptionsState> = { ...readAll() };
  delete all[key];
  const kept = remembered(value);
  if (hasOwnKeys(kept)) all[key] = kept;
  let count = 0;
  for (const id in all) {
    if (Object.hasOwn(all, id)) count += 1;
  }
  if (count > MAX_REMEMBERED_PROJECTS) {
    let excess = count - MAX_REMEMBERED_PROJECTS;
    for (const old in all) {
      if (!Object.hasOwn(all, old)) continue;
      delete all[old];
      excess -= 1;
      if (excess === 0) break;
    }
  }
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      const raw = JSON.stringify(all);
      if (storage.getItem(STORAGE_KEY) !== raw) storage.setItem(STORAGE_KEY, raw);
      cachedAll = { raw, value: all };
    }
  } catch {
    // Storage unavailable: the pick holds for this chat only.
  }
}

const EMPTY: CloudOptionsState = {};

/// `patch` over `value`; a field set to undefined is cleared (back to its default).
export function mergeCloudOptions(value: CloudOptionsState, patch: Partial<CloudOptionsState>): CloudOptionsState {
  const next: CloudOptionsState = { ...value, ...patch };
  for (const key in next) {
    if (Object.hasOwn(next, key) && next[key as keyof CloudOptionsState] === undefined) {
      delete next[key as keyof CloudOptionsState];
    }
  }
  return next;
}
