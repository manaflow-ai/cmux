// The default machine size of a new Cloud chat, per team (https://github.com/manaflow-ai/cmux/issues/76080): the size the composer's Cloud options mark
// "Default" on its own row, and what a send names when the chat picked none.
//   - The app's default: `cloudMachine.list` `defaultSize`, Settings > Cloud > Default Machine Size
//     (`cloud.defaultMachineSize`; `auto` starts at the warm spare's 2 CPU / 4 GB). An older app says none: `sm`.
//   - The person's own default for a team (Make … the default in the size menu), kept on this computer per team.
//     A size the team's plan no longer includes falls back to the app's. Saving the app's own default forgets the
//     team's, so the app's setting (and Auto's growth for a large folder) applies again.
import { useSyncExternalStore } from "react";
import { isCloudSize, sizeFits, type CloudPlanView, type CloudSize } from "../cloudPlans";

const STORAGE_KEY = "cmux.acpmux.cloudDefaultSizes";
/// `cloud.defaultMachineSize` `auto`: the warm spare's shape (CloudSizeMatrixTests `start`).
const AUTO_SIZE: CloudSize = "sm";

let hostDefault: CloudSize = AUTO_SIZE;
let saved: Record<string, CloudSize> | undefined;
let version = 0;
const listeners = new Set<() => void>();

function notify(): void {
  version += 1;
  for (const listener of listeners) listener();
}

function savedSizes(): Record<string, CloudSize> {
  if (saved) return saved;
  saved = {};
  try {
    const parsed: unknown = JSON.parse(globalThis.localStorage?.getItem(STORAGE_KEY) ?? "{}");
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed))
      for (const [team, size] of Object.entries(parsed)) if (isCloudSize(size)) saved[team] = size;
  } catch {
    // Unreadable or no storage: no team has its own default.
  }
  return saved;
}

/// The app's default size as a `cloudMachine.list` reply names it; undefined when it names none (an older app).
export function cloudDefaultSizeFromReply(reply: unknown): CloudSize | undefined {
  const raw = (reply as { defaultSize?: unknown } | null | undefined)?.defaultSize;
  if (raw === "auto") return AUTO_SIZE;
  return isCloudSize(raw) ? raw : undefined;
}

/// Publishes the app's default from a list reply (cloudMachines.ts); none: Auto's.
export function publishHostDefaultSize(size: CloudSize | undefined): void {
  const next = size ?? AUTO_SIZE;
  if (next === hostDefault) return;
  hostDefault = next;
  notify();
}

/// The team's own saved default, whatever the plan says now.
export function savedTeamDefaultSize(team: string | undefined): CloudSize | undefined {
  return savedSizes()[team ?? ""];
}

/// The default a new chat in `team` starts with: the team's own while its plan includes it, else the app's.
/// `own`: whether it is the team's own (a send then names it; the app's own default it applies itself).
export function teamDefaultSize(team: string | undefined, plan: CloudPlanView): { size: CloudSize; own: boolean } {
  const mine = savedTeamDefaultSize(team);
  const maxSize = plan.state === "active" ? plan.maxSize : null;
  if (mine && plan.state !== "none" && sizeFits(mine, maxSize)) return { size: mine, own: true };
  return { size: hostDefault, own: false };
}

/// Makes `size` the team's default. The app's own default forgets the team's instead.
export function saveTeamDefaultSize(team: string | undefined, size: CloudSize): void {
  const key = team ?? "";
  const all = { ...savedSizes() };
  if (size === hostDefault) delete all[key];
  else all[key] = size;
  saved = all;
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, JSON.stringify(all));
  } catch {
    // Storage unavailable: the default holds until the page reloads.
  }
  notify();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}
const snapshot = () => version;

/// ``teamDefaultSize`` as a hook: drawn again when the app's default or a team's own changes.
export function useTeamDefaultSize(team: string | undefined, plan: CloudPlanView): { size: CloudSize; own: boolean } {
  useSyncExternalStore(subscribe, snapshot, snapshot);
  return teamDefaultSize(team, plan);
}

/// Tests: nothing saved, the app's default Auto's, and the stored copy read again on next use.
export function resetCloudDefaultSizesForTest(): void {
  saved = undefined;
  hostDefault = AUTO_SIZE;
  notify();
}
