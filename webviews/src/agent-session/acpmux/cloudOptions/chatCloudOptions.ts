import { useMemo, useState } from "react";
import { currentCloudPlan, useCloudTeams } from "../cloudMachines";
import { cloudPlanFromReply, type CloudPlanView } from "../cloudPlans";
import { allowedSize, cloudOptionsForSend } from "./cloudOptionsModel";
import type { CloudOptionsPick, CloudOptionsState } from "./types";

const UNKNOWN_PLAN = cloudPlanFromReply(undefined);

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
  prepareSend(teamOverride?: string): {
    options: ReturnType<typeof cloudOptionsForSend>;
    plan: CloudPlanView;
    usesActiveTeam: boolean;
    matchesOptionsTeam: boolean;
  };
} {
  const teams = useCloudTeams();
  const key = projectKey(project);
  const [held, setHeld] = useState<{ chat: string; project?: string; value: CloudOptionsState }>(() => ({
    chat,
    ...(key ? { project: key } : {}),
    value: savedProjectCloudOptions(key),
  }));
  const same = held.chat === chat && held.project === key;
  const value = same ? held.value : switchedTo(held, chat, key);
  // Another chat or project: its own options in this render, before anything reads the old one's pick.
  if (!same) {
    // Picks carried into a project that remembered none become its own (idempotent: safe to repeat on a re-render).
    if (held.chat === chat && value === held.value) saveProjectCloudOptions(key, value);
    setHeld({ chat, ...(key ? { project: key } : {}), value });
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
          return { chat, ...(key ? { project: key } : {}), value: next };
        }),
    }),
    [chat, key, value],
  );
  const prepareSend = (teamOverride?: string) => {
    const options = cloudOptionsForSend(value, UNKNOWN_PLAN, teams);
    const team = teamOverride ?? options.team;
    // The cached plan is for the active team. Other teams get checked by their scoped Cloud start.
    const activeTeam = teams.find((row) => row.active)?.id;
    const selectedTeam = teams.find((row) => row.id === team || row.backendId === team)?.id ?? team ?? activeTeam;
    const usesActiveTeam = !team || selectedTeam === activeTeam;
    const matchesOptionsTeam = selectedTeam === (options.team ?? activeTeam);
    const plan = usesActiveTeam ? currentCloudPlan() : UNKNOWN_PLAN;
    const { size, ...withoutSize } = options;
    return {
      options: allowedSize(size, plan) ? options : withoutSize,
      plan,
      usesActiveTeam,
      matchesOptionsTeam,
    };
  };
  return { pick, forSend: () => prepareSend().options, prepareSend };
}

/// The options after a switch: another chat, or another project, starts with that project's remembered options
/// (none: nothing picked). One exception: a chat's first project that remembers nothing keeps what the chat picked
/// before any project (options picked before the folder are not dropped by picking it).
function switchedTo(
  held: { chat: string; project?: string; value: CloudOptionsState },
  chat: string,
  project: string | undefined,
): CloudOptionsState {
  const saved = savedProjectCloudOptions(project);
  if (held.chat !== chat || held.project !== undefined || Object.keys(saved).length > 0) return saved;
  return held.value;
}

const STORAGE_KEY = "cmux.acpmux.cloudOptionsByProject";
/// Most projects remembered; the least recently picked go first.
export const MAX_REMEMBERED_PROJECTS = 100;

/// A project as the options remember it: its folder (no trailing slash) or repository; none for no project.
function projectKey(project: string | undefined): string | undefined {
  const trimmed = project?.trim().replace(/(.)\/+$/, "$1");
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
  if (Array.isArray(value.mcpServers))
    kept.mcpServers = value.mcpServers.filter((id): id is string => typeof id === "string" && id.length > 0);
  return kept;
}

function readAll(): Record<string, CloudOptionsState> {
  try {
    const parsed: unknown = JSON.parse(globalThis.localStorage?.getItem(STORAGE_KEY) ?? "{}");
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? (parsed as Record<string, CloudOptionsState>)
      : {};
  } catch {
    return {};
  }
}

/// The options last picked for `project` (none: nothing picked).
export function savedProjectCloudOptions(project: string | undefined): CloudOptionsState {
  const key = projectKey(project);
  if (!key) return EMPTY;
  const saved = readAll()[key];
  return saved && typeof saved === "object" ? remembered(saved) : EMPTY;
}

/// Remembers `value` as `project`'s options (nothing picked forgets it), most recent last.
export function saveProjectCloudOptions(project: string | undefined, value: CloudOptionsState): void {
  const key = projectKey(project);
  if (!key) return;
  const all = readAll();
  delete all[key];
  const kept = remembered(value);
  if (Object.keys(kept).length > 0) all[key] = kept;
  const keys = Object.keys(all);
  for (const old of keys.slice(0, Math.max(0, keys.length - MAX_REMEMBERED_PROJECTS))) delete all[old];
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, JSON.stringify(all));
  } catch {
    // Storage unavailable: the pick holds for this chat only.
  }
}

const EMPTY: CloudOptionsState = {};

/// `patch` over `value`; a field set to undefined is cleared (back to its default).
export function mergeCloudOptions(value: CloudOptionsState, patch: Partial<CloudOptionsState>): CloudOptionsState {
  const next: CloudOptionsState = { ...value, ...patch };
  for (const key of Object.keys(next) as (keyof CloudOptionsState)[]) if (next[key] === undefined) delete next[key];
  return next;
}
