// Harness updates available (Leo 2026-11-12, ask-3fdf0982ec, from a reference popover listing
// Codex and OpenCode: "we might as well keep a note of this for Claude and other sources too").
// Every agent CLI on this Mac that acpmux found outdated (`_acpmux/harness/health`), not only the
// chat's own: its version and the newest, Update on each, Update all, drawn in the model menus'
// update footer where the chat's own offer was. Never a banner or a dot (hq#2569 #12).
//
// The chat's own agent keeps its offer (UpdateOffer: the composer's notice runs it and then offers
// Restart Chat, and Skip This Version). Any other agent updates in place through the host's
// `harness.update {id}`; nothing of its runs here, so no restart follows.
import { createContext, useCallback, useContext, useEffect, useMemo, useState } from "react";
import { agentKey } from "../shared/agentKey";
import {
  type HarnessHealth,
  skip,
  skipped,
  subscribeSkipped,
  type UpdateOffer,
  updatedVersion,
} from "./harnessHealthNoticeModel";
import { bestRowInInstallGroup, groupByInstall, installName, sameInstall } from "./harnessInstalls";

/// One agent CLI with an update, as a menu row shows it.
export type HarnessUpdateRow = {
  harness: string;
  agent: string;
  version: string;
  latest: string;
  /// Whether this row is the chat's own agent (its Update runs in the composer's notice, so the menu closes).
  own?: boolean;
  /// The update this list started is running, or failed (the updater's words go to the log).
  phase?: "updating" | "failed";
  update(): void;
  /// Starts it on its answer from Update all's one `harness.update {ids}` call.
  updateWith?(reply: Promise<unknown>): void;
  /// Dismisses this update prompt for this harness and version (persisted; returns only for a newer version).
  skip?(): void;
};

export type HarnessUpdates = {
  rows: HarnessUpdateRow[];
  /// Starts every row's update that is not already running, in one host call: the host spends the
  /// person's click on its first `harness.update`, so one call per row would run only the first.
  updateAll(): void;
};

export const HarnessUpdatesContext = createContext<HarnessUpdates | undefined>(undefined);

export const useHarnessUpdates = () => useContext(HarnessUpdatesContext);

/// The rows of `_acpmux/harness/health` the list offers, one per installed binary
/// (harnessInstalls.ts): outdated, both versions known, an update that needs no sudo (that one is
/// Settings > Agents', which shows its command), and a newest version the person did not skip for
/// any profile of that binary. `except` is the chat's own agent, offered by its UpdateOffer: no
/// profile of its binary is listed again. `offered`: whether the menus offer a harness; a binary no
/// offered harness runs is not listed, and an offered one names a shared binary's row.
const ALWAYS_OFFERED = () => true;
const EMPTY_RECORD: Record<string, unknown> = {};
const FAILED_RESULT = { ok: false } as const;
const EMPTY_HEALTH: HarnessHealth[] = [];

function hasOwnKey(obj: Record<string, unknown>): boolean {
  for (const key in obj) if (Object.hasOwn(obj, key)) return true;
  return false;
}

export function outdatedHarnesses(
  rows: readonly unknown[],
  skippedVersions: Record<string, string>,
  except?: string,
  offered: (id: string) => boolean = ALWAYS_OFFERED,
): HarnessHealth[] {
  let own: HarnessHealth | undefined;
  const due: HarnessHealth[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i];
    if (!row || typeof (row as HarnessHealth).id !== "string") continue;
    const h = row as HarnessHealth;
    if (except !== undefined && own === undefined && h.id === except) own = h;
    if (h.outdated && h.version && h.latest && h.update && !h.update.elevated) due.push(h);
  }
  if (due.length === 0) return EMPTY_HEALTH;
  const groups = groupByInstall(due);
  const out: HarnessHealth[] = [];
  const preferOffered = (row: HarnessHealth) => offered(row.id);
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    const best = bestRowInInstallGroup(group, preferOffered);
    let exclude = false;
    let hasOffered = false;
    // Check profiles sharing an install key with `best` (preserves direct `sameInstall(other, best)` parity).
    for (let j = 0; j < group.length; j += 1) {
      const other = group[j]!;
      if (other !== best && !sameInstall(other, best)) continue;
      if (other.id === except || (own && sameInstall(other, own)) || skippedVersions[other.id] === other.latest) {
        exclude = true;
        break;
      }
      if (!hasOffered && offered(other.id)) hasOffered = true;
    }
    if (!exclude && hasOffered) out.push(best);
  }
  return out;
}

type Progress = Record<string, { latest: string; phase: "updating" | "failed" | "done" }>;

const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === "object" ? (value as Record<string, unknown>) : EMPTY_RECORD;

/// Update all's one answer (`{results: [{id, ok, version?, error?}]}`) as `id`'s own, in the shape
/// `harness.update {id}` answers; a failed call fails every row with its words.
export function answerFor(batch: Promise<unknown>, id: string): Promise<unknown> {
  return batch.then((value) => {
    const results = record(value).results;
    if (Array.isArray(results)) {
      for (let i = 0; i < results.length; i += 1) {
        const entry = results[i];
        if (record(entry).id === id) return entry;
      }
    }
    return FAILED_RESULT;
  });
}

/// The list for the menus: the chat's own offer first, then every other outdated agent.
/// `native` is the host's `harness.update {id}` -> `{ok, version?, error?}` (or `{ids}` ->
/// `{results}`); `onUpdated` (stable, as `native` is) reads the health rows again once one
/// finished, so its row leaves for good. `offered` says whether the model menus offer a harness:
/// a binary only one they do not offer runs is not listed. Two profiles of one binary (acpmux's
/// hidden `cmux` router fallback runs Claude Code's own `claude`) are one row, named for the binary
/// (harnessInstalls.ts). Two rows of one brand ("opencode", "opencode-v2") never share a name.
/// `ownOnly` (Settings > Agent Chat > Only This Chat's Agent Updates, chatDisplay.ts
/// OWN_HARNESS_UPDATES_KEY, off by default): the chat's own offer alone, as a one-agent app's model
/// menu is (the Claude Code app's lists no Codex update in a Claude chat; customize-app-profiles).
export function useHarnessUpdateList({
  rows,
  offer,
  own,
  nameFor,
  native,
  onUpdated,
  offered = ALWAYS_OFFERED,
  ownOnly = false,
}: {
  rows: readonly unknown[];
  offer: UpdateOffer | undefined;
  own: string | undefined;
  nameFor(id: string): string;
  offered?: (id: string) => boolean;
  ownOnly?: boolean;
  native(method: string, params: Record<string, unknown>): Promise<unknown>;
  onUpdated(): void;
}): HarnessUpdates | undefined {
  const [progress, setProgress] = useState<Progress>({});
  const [dismissedTick, setDismissedTick] = useState(0);
  const [memorySkipped, setMemorySkipped] = useState<Record<string, string>>({});
  useEffect(() => subscribeSkipped(() => setDismissedTick((tick) => tick + 1)), []);
  const dismiss = useCallback((id: string, latest: string) => {
    const stored = skip(id, latest);
    if (stored) {
      setMemorySkipped((now) => {
        if (!(id in now)) return now;
        const rest = { ...now };
        delete rest[id];
        return rest;
      });
    } else {
      setMemorySkipped((now) => (now[id] === latest ? now : { ...now, [id]: latest }));
    }
  }, []);
  const start = useCallback(
    (id: string, latest: string, previous: string, reply?: Promise<unknown>) => {
      setProgress((now) => ({ ...now, [id]: { latest, phase: "updating" } }));
      // The row says the update failed in plain words; the updater's own text goes to the log.
      const failed = (error: unknown) => {
        console.warn(`agent pane: updating ${id} failed`, error);
        setProgress((now) => ({ ...now, [id]: { latest, phase: "failed" } }));
      };
      (reply ?? native("harness.update", { id })).then(
        (value) => {
          const reply = record(value);
          if (!updatedVersion(reply, previous)) return failed(reply.error);
          setProgress((now) => ({ ...now, [id]: { latest, phase: "done" } }));
          onUpdated();
        },
        (error: unknown) => failed(error),
      );
    },
    [native, onUpdated],
  );
  const list = useMemo<HarnessUpdateRow[]>(() => {
    const out: HarnessUpdateRow[] = [];
    const ownRow = offer
      ? (rows as readonly (HarnessHealth | null)[]).find((row) => row?.id === offer.harness)
      : undefined;
    if (offer) {
      const ownItem: HarnessUpdateRow = {
        harness: offer.harness,
        agent: ownRow ? installName(ownRow, () => offer.agent) : offer.agent,
        version: offer.version,
        latest: offer.latest,
        own: true,
        update: offer.update,
        skip: offer.skip,
      };
      if (offer.updateWith) ownItem.updateWith = offer.updateWith;
      out.push(ownItem);
    }
    // dismissedTick forces recomputation when another row or pane persists a skip to localStorage.
    void dismissedTick;
    const skippedVersions = hasOwnKey(memorySkipped) ? { ...skipped(), ...memorySkipped } : skipped();
    const candidates = ownOnly
      ? EMPTY_HEALTH
      : outdatedHarnesses(rows, skippedVersions, own ?? offer?.harness, offered);
    for (let i = 0; i < candidates.length; i += 1) {
      const health = candidates[i]!;
      const id = health.id;
      const latest = health.latest ?? "";
      // A row's progress holds only for the version it was started for.
      const state = progress[id]?.latest === latest ? progress[id] : undefined;
      // Updated: hidden until the health read again says it is current (or names a newer one).
      if (state?.phase === "done") continue;
      const item: HarnessUpdateRow = {
        harness: id,
        agent: installName(health, nameFor),
        version: health.version ?? "",
        latest,
        update: () => start(id, latest, health.version ?? ""),
        updateWith: (reply) => start(id, latest, health.version ?? "", reply),
        skip: () => dismiss(id, latest),
      };
      if (state) item.phase = state.phase;
      out.push(item);
    }
    return distinctNames(out);
  }, [rows, offer, own, progress, dismissedTick, memorySkipped, nameFor, start, dismiss, offered, ownOnly]);
  return useMemo(() => {
    if (list.length === 0) return undefined;
    const updateAll = () => {
      // An own offer that cannot take Update all's answer (one with no updateWith) asks for itself.
      const alone: HarnessUpdateRow[] = [];
      const due: HarnessUpdateRow[] = [];
      const ids: string[] = [];
      for (let i = 0; i < list.length; i += 1) {
        const row = list[i]!;
        if (row.phase === "updating") continue;
        if (row.updateWith) {
          due.push(row);
          ids.push(row.harness);
        } else {
          alone.push(row);
        }
      }
      if (due.length > 0) {
        const batch = native("harness.update", { ids });
        for (let i = 0; i < due.length; i += 1) due[i]!.updateWith?.(answerFor(batch, due[i]!.harness));
      }
      for (let i = 0; i < alone.length; i += 1) alone[i]!.update();
    };
    return { rows: list, updateAll };
  }, [list, native]);
}

/// The rows with each name once: a row whose name another shares is named with what its id adds to
/// its brand, as the model picker's rail names it ("opencode-v2" is "OpenCode (v2)"), else its id.
const LEADING_SEP_RE = /^[-_\s]+/;

function distinctNames(rows: HarnessUpdateRow[]): HarnessUpdateRow[] {
  if (rows.length <= 1) return rows;
  const count = new Map<string, number>();
  let hasDup = false;
  for (let i = 0; i < rows.length; i += 1) {
    const agent = rows[i]!.agent;
    const next = (count.get(agent) ?? 0) + 1;
    count.set(agent, next);
    if (next === 2) hasDup = true;
  }
  if (!hasDup) return rows;
  return rows.map((row) => {
    if ((count.get(row.agent) ?? 0) < 2) return row;
    const base = agentKey(row.harness) ?? "";
    const suffix = row.harness.toLowerCase().startsWith(base)
      ? row.harness.slice(base.length).replace(LEADING_SEP_RE, "")
      : row.harness;
    return suffix ? { ...row, agent: `${row.agent} (${suffix})` } : row;
  });
}
