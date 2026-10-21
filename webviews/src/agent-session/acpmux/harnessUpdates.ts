import { useSyncExternalStore } from "react";
import type { AcpmuxHarnessUpdated } from "./model";

/// One agent CLI update, for every chat at once (acpmux `_acpmux/harness_updated`,
/// hub/health_view/harness_updated.rs): harness `harness` went from `from` to `to`. `restart.auto`:
/// acpmux moved its chats to it (the `agents.restartChatsAfterUpdate` setting, on by default);
/// off, each chat offers Restart Chat.
export type HarnessUpdated = {
  harness: string;
  name?: string;
  from?: string;
  to: string;
  at: number;
  restart: { auto: boolean; now: number; afterTurn: number; failed: number };
};

const text = (value: unknown) => (typeof value === "string" && value.trim() ? value.trim() : undefined);
const count = (value: unknown) => (typeof value === "number" && Number.isFinite(value) ? value : 0);

/// A `_acpmux/harness_updated` payload, or undefined when it is not one.
export function readHarnessUpdated(value: unknown): HarnessUpdated | undefined {
  if (!value || typeof value !== "object") return undefined;
  const params = value as Record<string, unknown>;
  const harness = text(params.harness);
  const to = text(params.to);
  if (!harness || !to) return undefined;
  const restart = (params.restart && typeof params.restart === "object" ? params.restart : {}) as Record<
    string,
    unknown
  >;
  const name = text(params.name);
  const from = text(params.from);
  return {
    harness,
    ...(name ? { name } : {}),
    ...(from ? { from } : {}),
    to,
    at: count(params.at),
    restart: {
      auto: restart.auto === true,
      now: count(restart.now),
      afterTurn: count(restart.afterTurn),
      failed: count(restart.failed),
    },
  };
}

let last: HarnessUpdated | undefined;
const listeners = new Set<() => void>();

/// The pane's acpmux connection heard `_acpmux/harness_updated` (direct.ts).
export function harnessUpdateHeard(params: unknown): void {
  const update = readHarnessUpdated(params);
  if (!update) return;
  last = update;
  for (const listener of listeners) listener();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};
const snapshot = () => last;

/// The newest update heard, outside render.
export const lastHarnessUpdate = snapshot;

/// The newest agent CLI update this page heard of, or undefined.
export const useHarnessUpdate = (): HarnessUpdated | undefined => useSyncExternalStore(subscribe, snapshot, snapshot);

/// What the pending versions bring (`_acpmux/harness/changelog`): newest first, and the full
/// changelog's page. No entries: the harness publishes none acpmux knows (the offer shows no preview).
export type Changelog = {
  source?: string;
  entries: { version: string; date?: string; items: string[] }[];
};

/// A `_acpmux/harness/changelog` reply; anything malformed is left out.
export function readChangelog(value: unknown): Changelog {
  const reply = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  const source = text(reply.source);
  const entries = (Array.isArray(reply.entries) ? reply.entries : []).flatMap((entry) => {
    if (!entry || typeof entry !== "object") return [];
    const row = entry as Record<string, unknown>;
    const version = text(row.version);
    if (!version) return [];
    const items = (Array.isArray(row.items) ? row.items : []).flatMap((item) => text(item) ?? []);
    const date = text(row.date);
    return [{ version, ...(date ? { date } : {}), items }];
  });
  return { ...(source ? { source } : {}), entries };
}

/// Changelogs already read, by `harness:from:to`: a hover asks once per offer.
const changelogs = new Map<string, Promise<Changelog>>();

/// The changelog for `key`, read with `load` the first time (a failed read is asked again later).
export function cachedChangelog(key: string, load: () => Promise<Changelog>): Promise<Changelog> {
  const known = changelogs.get(key);
  if (known) return known;
  const read = load().catch((error: unknown) => {
    changelogs.delete(key);
    throw error;
  });
  changelogs.set(key, read);
  return read;
}

/// A `harness_updated` mux record's receipt row (direct.ts reduces it), or undefined.
export function harnessUpdatedReceipt(msg: unknown): AcpmuxHarnessUpdated | undefined {
  const update = readHarnessUpdated(msg);
  if (!update) return undefined;
  const raw = (msg as Record<string, unknown>).when;
  const when: AcpmuxHarnessUpdated["when"] =
    raw === "now" || raw === "after-turn" || raw === "failed" || raw === "manual"
      ? raw
      : update.restart.auto
        ? "now"
        : "manual";
  return {
    ...(update.name ? { name: update.name } : {}),
    ...(update.from ? { from: update.from } : {}),
    to: update.to,
    when,
  };
}
