// The agent, model and level picked for a new chat whose first send starts it on a Cloud machine
// (cmux#51731). With Cloud (or Auto, which may start it there) picked the pick is the machine's, not
// this Mac's: it starts no chat here (a `chat.new` on this Mac would fail for an agent only the machine
// carries) and never becomes this Mac's remembered pick (lastPick.ts, acpmux's saved defaults).
//
// Cloud keeps its own pick, apart from This Mac's: This Mac's side is this Mac's acpmux (its saved
// defaults, which every pick in a local chat writes) and lastPick.ts; the Cloud side is the pick held
// here, remembered as Cloud's last pick (cloudLastPick.ts, cmux#63577, which the app keeps across launches:
// `newTab.remember` `place: "cloud"`, `lastPicks.cloud`, and `newTab.cloudPick`'s `cloudAgent` for a chat
// page). Switching Runs On between This Mac and Cloud shows each side's own pick again; neither ever writes
// the other's.
//
// One source of truth for the chips and the send: the chips draw `cloudPickShown` and publish what they
// drew (`publishCloudAgentShown`); both Cloud sends (the chat composer, the New Tab page) send
// `cloudStartPick`, that same pick. Before, each of the three worked the agent out on its own (a held
// pick, else the page's local agent, else the last local pick), so the chip and the start could name
// different agents, models or levels.
//
// A started Cloud chat's pick of another agent hands it to the new Cloud chat it opens (commandPlace.ts),
// which holds it here. One page holds one pick, as cloudModePick.ts holds the mode.
import { useSyncExternalStore } from "react";
import { CLOUD_DEFAULT_AGENT, cloudStartAgent } from "./harnessModes";
import { isDefaultChoice } from "./defaultChoice";
import { clearCloudLastPick, cloudLastPick, rememberCloudPick, useCloudLastPick } from "./cloudLastPick";

/// `effort`: the level picked for it (cmux#59716), which the Cloud send carries; it stays with the
/// agent across a model pick, and a pick of another agent drops it.
export type CloudAgentPick = { harness: string; model?: string; effort?: string; handed?: true };

let held: CloudAgentPick | undefined;
/// What the chips last drew for the Cloud start (`publishCloudAgentShown`).
let shown: CloudAgentPick | undefined;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function emit() {
  if (listeners.size === 0) return;
  listenersSnapshot ??= Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// Cloud's remembered pick (cloudLastPick.ts): the next Cloud page's, kept for the run and by the app.
export function rememberedCloudAgentPick(): CloudAgentPick | undefined {
  return cloudLastPick();
}

function remember(pick: CloudAgentPick): void {
  const next: { harness: string; model?: string; effort?: string } = { harness: pick.harness };
  if (pick.model) next.model = pick.model;
  if (pick.effort) next.effort = pick.effort;
  rememberCloudPick(next);
}

/** Holds `pick` for the next Cloud start, and remembers it as Cloud's pick; a later pick replaces it. A
 * pick of the same agent with no level keeps the level already held (or remembered) for it. `remember`
 * false (a split's start from the chat it left, chatStartPick.ts) holds it for this page only: Cloud's
 * remembered pick, the next New Tab's, stays. */
export function holdCloudAgentPick(pick: CloudAgentPick, options?: { remember?: boolean }): void {
  if (!pick.harness) return;
  const before = held ?? shown ?? rememberedCloudAgentPick();
  const effort = pick.effort ?? (before?.harness === pick.harness ? before.effort : undefined);
  const next: CloudAgentPick = { harness: pick.harness };
  if (pick.model) next.model = pick.model;
  if (effort) next.effort = effort;
  if (pick.handed) next.handed = true;
  held = next;
  if (options?.remember !== false) remember(held);
  emit();
}

/** Another tab takes this page (a Cmd-T adoption, a session adoption): the pick an earlier tab made is
 * dropped, so it never starts this tab's chat (cmux#59716: a page that held Claude for Cloud started
 * Claude for a tab showing Codex). A pick handed to this tab by its own handshake (New Cloud Chat, a
 * started Cloud chat's pick of another agent) stays through the first adoption, which the host can
 * replay right after that handshake; it is this tab's. Cloud's remembered pick stays: the next tab with
 * Cloud picked shows it, as the chips say. */
export function dropCloudAgentPickForAdoption(): void {
  if (held?.handed) {
    const next: CloudAgentPick = { harness: held.harness };
    if (held.model) next.model = held.model;
    if (held.effort) next.effort = held.effort;
    held = next;
    emit();
    return;
  }
  clearCloudAgentPick();
}

/** Holds `effort` for the Cloud start of `harness` (the agent the chips show), keeping its held (or
 * remembered) model, else `model`, the one the chips show for it, so a level picked alone never drops the
 * shown model. A level is a Cloud pick like the model: this Mac starts no chat for it (cmux#59716: a level
 * picked on a New Tab with Cloud started this Mac's own agent, and the chips showed that agent). */
export function holdCloudAgentEffort(harness: string | undefined, effort: string, model?: string): void {
  if (!harness || !effort) return;
  const before = held ?? shown ?? rememberedCloudAgentPick();
  const next: CloudAgentPick = { harness, effort };
  const resolvedModel = before?.harness === harness ? (before.model ?? model) : model;
  if (resolvedModel) next.model = resolvedModel;
  if (before?.harness === harness && before.handed) next.handed = true;
  held = next;
  remember(held);
  emit();
}

/** The held pick, if any. */
export function cloudAgentPick(): CloudAgentPick | undefined {
  return held;
}

/** Drops this page's held pick (a page another tab adopts); Cloud's remembered pick stays. */
export function clearCloudAgentPick(): void {
  if (held === undefined && shown === undefined) return;
  held = undefined;
  shown = undefined;
  emit();
}

/** Tests only: a new launch, with nothing held, shown or remembered. */
export function forgetCloudAgentPicksForTests(): void {
  held = undefined;
  shown = undefined;
  clearCloudLastPick();
  emit();
}

/// The Cloud machine's agent for the agent this Mac's side shows (`local`): the same agent when the
/// machine carries it (a Mac-only profile runs its base agent there: cloudStartAgent), with its model;
/// else the machine's default agent and no model of this Mac's.
function fromThisMac(local: { harness?: string; model?: string; family?: string } | undefined): CloudAgentPick {
  const agent = cloudStartAgent(local?.family, local?.harness);
  if (!agent.named || !agent.harness) return { harness: CLOUD_DEFAULT_AGENT };
  const model = local?.model && !isDefaultChoice({ id: local.model }) ? local.model : undefined;
  return model ? { harness: agent.harness, model } : { harness: agent.harness };
}

/** The pick the chips show for a Cloud start: the one held on this page, else Cloud's remembered pick,
 * else (no Cloud pick was ever made) the agent This Mac's side shows when the machine carries it, else
 * the machine's default agent. `defaultModel` names the model a pick naming none starts on (the model
 * catalog's default for that agent), so the chip and the start name one model. */
export function cloudPickShown(
  local: { harness?: string; model?: string; family?: string } | undefined,
  defaultModel?: (harness: string) => string | undefined,
  picked?: CloudAgentPick | null,
): CloudAgentPick {
  const resolved = picked === undefined ? (held ?? rememberedCloudAgentPick()) : (picked ?? undefined);
  let harness: string;
  let model: string | undefined;
  let effort: string | undefined;
  if (resolved) {
    harness = resolved.harness;
    model = resolved.model || undefined;
    effort = resolved.effort || undefined;
  } else {
    const mac = fromThisMac(local);
    harness = mac.harness;
    model = mac.model;
  }
  const hasValidModel = Boolean(model && !isDefaultChoice({ id: model }));
  if (!hasValidModel) {
    const fallback = defaultModel?.(harness);
    model = fallback && !isDefaultChoice({ id: fallback }) ? fallback : undefined;
  }
  const out: CloudAgentPick = { harness };
  if (model) out.model = model;
  if (effort) out.effort = effort;
  return out;
}

/** Whether `snapshot` draws Cloud's own model picker (Cloud or Auto before the first turn). */
export function isCloudPickerActive(snapshot: {
  startsOnCloud?: true;
  cloudPicker?: true;
  summary?: { sessionId?: string; turnCount?: number };
}): boolean {
  const cloudSide = snapshot.startsOnCloud === true || snapshot.cloudPicker === true;
  return cloudSide && (!snapshot.summary?.sessionId || (snapshot.summary.turnCount ?? 0) === 0);
}

/** The local agent, model and family from `snapshot`, used as Cloud's fallback before any Cloud pick. */
export function localPickForCloud(snapshot: {
  summary?: { harness?: string; model?: string };
  catalog: readonly { id: string; family?: string }[];
}): { harness?: string; model?: string; family?: string } {
  const localHarness = snapshot.summary?.harness;
  let family: string | undefined;
  if (localHarness !== undefined) {
    const catalog = snapshot.catalog;
    for (let i = 0; i < catalog.length; i += 1) {
      if (catalog[i]!.id === localHarness) {
        family = catalog[i]!.family;
        break;
      }
    }
  }
  const out: { harness?: string; model?: string; family?: string } = {};
  if (localHarness) out.harness = localHarness;
  if (snapshot.summary?.model) out.model = snapshot.summary.model;
  if (family) out.family = family;
  return out;
}

/** Resolves the Cloud pick (harness, model, and that model's default effort) against `harnesses`,
 * so the model chips, the New Tab Ask row, and the Cloud send stay on one source of truth. */
export function resolveCloudPick(
  local: { harness?: string; model?: string; family?: string } | undefined,
  harnesses:
    | readonly {
        id: string;
        acpmuxHarness?: string | null;
        defaultModel?: string;
        models: readonly { id: string; defaultEffort?: string }[];
      }[]
    | undefined,
  picked: CloudAgentPick | undefined,
): CloudAgentPick {
  type HarnessEntry = NonNullable<typeof harnesses>[number];
  let cachedHarness: string | undefined;
  let cachedRow: HarnessEntry | undefined;
  const findRow = (harness: string): HarnessEntry | undefined => {
    if (!harnesses) return undefined;
    if (cachedHarness === harness) return cachedRow;
    cachedHarness = harness;
    cachedRow = undefined;
    for (let i = 0; i < harnesses.length; i += 1) {
      const entry = harnesses[i]!;
      if ((entry.acpmuxHarness ?? entry.id) === harness) {
        cachedRow = entry;
        break;
      }
    }
    return cachedRow;
  };
  const pick = cloudPickShown(local, (harness) => findRow(harness)?.defaultModel, picked ?? null);
  if (pick.effort || !pick.model) return pick;
  const models = findRow(pick.harness)?.models;
  if (!models) return pick;
  for (let i = 0; i < models.length; i += 1) {
    const model = models[i]!;
    if (model.id === pick.model) {
      return model.defaultEffort ? { ...pick, effort: model.defaultEffort } : pick;
    }
  }
  return pick;
}

/** The chips drew `pick` for the Cloud start: the send sends it (`cloudStartPick`). */
export function publishCloudAgentShown(pick: CloudAgentPick | undefined): void {
  shown = pick;
}

/** The agent, model and level a Cloud start sends: what the chips drew, else what they would draw.
 *  Pass `remembered` (from `useCloudLastPick`, `null` when none) to keep an open page isolated
 *  from another tab's later localStorage writes when `shown` has not been published yet. */
export function cloudStartPick(
  local: { harness?: string; model?: string; family?: string } | undefined,
  remembered?: CloudAgentPick | null,
): CloudAgentPick {
  if (shown) return shown;
  const picked = held ?? (remembered !== undefined ? remembered : (rememberedCloudAgentPick() ?? null));
  return cloudPickShown(local, undefined, picked);
}

const getHeldSnapshot = (): CloudAgentPick | undefined => held;

/** The held pick, drawn again when it changes. */
export function useCloudAgentPick(): CloudAgentPick | undefined {
  return useSyncExternalStore(subscribe, getHeldSnapshot, getHeldSnapshot);
}

/** The pick the chips start from (held on this page, else Cloud's remembered one), drawn again when
 * either changes. */
export function useCloudAgentPicked(): CloudAgentPick | undefined {
  const heldNow = useCloudAgentPick();
  const remembered = useCloudLastPick();
  return heldNow ?? remembered;
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}
