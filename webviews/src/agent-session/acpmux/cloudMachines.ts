// The signed-in account's Cloud machines as the app holds them (`cloudMachine.list`, CmuxNextAgentPane
// AgentPaneCloudMachineRequest). acpmux lists only machines it has linked (`_acpmux/status` peers), so paused
// or unlinked ones were missing; they show here with their stage. A pick resumes a paused one
// (`cloudMachine.resume`) or opens it (`cloudMachine.open`).
// Leo, 2026-10-26: "the dropdown should show the states of stuff when you've done the acp things
// or any kind of connectivity."
import { useSyncExternalStore } from "react";
import { environmentReady, type Environment } from "./environments";
import { postNative } from "./native";
import { activeTeamFromReply, type ActiveTeamTag } from "./teamTagModel";
import { cloudPlanFromReply, type CloudPlanView } from "./cloudPlans";

/// One account machine: id, name and `CloudMachineStage` name. `evictAt` (epoch ms) is when a machine
/// paused for 30 days is deleted unless resumed; absent if the server does not say.
export type CloudMachine = {
  id: string;
  name: string;
  stage: string;
  evictAt?: number;
  size?: CloudMachineSize;
  cloudRegistryId?: string;
};
/// A machine's size per its record (`cloudMachine.list` `size`); each field absent if unstated. Named on
/// the composer's machine card (MachineCard.tsx).
export type CloudMachineSize = { cpu?: number; memoryMb?: number; diskMb?: number };

/// The `size` of a list row: only positive whole numbers; none if it has none.
export function cloudMachineSize(raw: unknown): CloudMachineSize | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const size: CloudMachineSize = {};
  for (const key of ["cpu", "memoryMb", "diskMb"] as const) {
    const value = (raw as Record<string, unknown>)[key];
    if (typeof value === "number" && Number.isInteger(value) && value > 0) size[key] = value;
  }
  return Object.keys(size).length > 0 ? size : undefined;
}
export type CloudMachineRow = Environment & { cloudMachine: CloudMachine };

/// Whether the app's Cloud account is signed in. `undefined` means no explicit state (e.g. a fresh home
/// without Cloud). The picker's Cloud row reads Sign in for Cloud only on an explicit `false`
/// (EnvironmentPicker).
///
/// The last signed-in answer is kept in this origin's localStorage (shared by all agent pages,
/// newtab/settledCache.ts) and read on load, so a menu opened before this page's `cloudMachine.list` reply
/// draws its settled Cloud row on frame one. Leo, 2026-11-07, of "Sign in for Cloud" flashing: "ideally this
/// never happens ... The thing becomes just one state instead of rapidly switching to another." Only the
/// yes/no is kept, never machines: after an account switch the previous account's machines must never
/// show. A reply replaces it; a refused read clears it.
const ACCOUNT_KEY = "cmux.acpmux.cloud.signedIn";

function accountStorage(): Storage | undefined {
  try {
    return globalThis.localStorage;
  } catch {
    return undefined;
  }
}

function readKeptSignedIn(): boolean | undefined {
  try {
    const raw = accountStorage()?.getItem(ACCOUNT_KEY);
    return raw === "true" ? true : raw === "false" ? false : undefined;
  } catch {
    return undefined;
  }
}

function keepSignedIn(signedIn: boolean | undefined): void {
  try {
    const store = accountStorage();
    if (signedIn === undefined) store?.removeItem(ACCOUNT_KEY);
    else store?.setItem(ACCOUNT_KEY, String(signedIn));
  } catch {
    // A blocked or full store only leaves the next page to wait for its own reply.
  }
}

let accountSignedIn: boolean | undefined;

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// A row id no acpmux peer name takes.
const ROW_PREFIX = "cloud-machine:";
const MAX_ROWS = 200;

/// The rows of a `cloudMachine.list` reply; none unless the app holds the signed-in list.
export function cloudMachinesFromReply(reply: unknown): CloudMachine[] {
  const value = reply as { signedIn?: unknown; loaded?: unknown; machines?: unknown } | null | undefined;
  if (value?.signedIn !== true || value.loaded !== true || !Array.isArray(value.machines)) return [];
  const machines: CloudMachine[] = [];
  for (const raw of value.machines.slice(0, MAX_ROWS)) {
    const { id, name, stage, evictAt, size: rawSize, cloudRegistryId } = (raw ?? {}) as Record<string, unknown>;
    if (typeof id !== "string" || !id || typeof name !== "string" || !name || typeof stage !== "string") continue;
    const size = cloudMachineSize(rawSize);
    machines.push({
      id,
      name,
      stage,
      ...(typeof evictAt === "number" && Number.isFinite(evictAt) && evictAt > 0 ? { evictAt } : {}),
      ...(size ? { size } : {}),
      ...(typeof cloudRegistryId === "string" && cloudRegistryId ? { cloudRegistryId } : {}),
    });
  }
  return machines;
}

/// When the server last answered the list (`lastSeenAt`, epoch ms): set only on a cold start, before the
/// first fresh read lands, while the app answers with the last launch's list (`complete: false`).
export function cloudLastSeenFromReply(reply: unknown): number | undefined {
  const value = reply as { signedIn?: unknown; loaded?: unknown; lastSeenAt?: unknown } | null | undefined;
  if (value?.signedIn !== true || value.loaded !== true) return undefined;
  const at = value.lastSeenAt;
  return typeof at === "number" && Number.isFinite(at) && at > 0 ? at : undefined;
}

export function cloudSignedInFromReply(reply: unknown): boolean | undefined {
  const value = reply as { signedIn?: unknown } | null | undefined;
  return typeof value?.signedIn === "boolean" ? value.signedIn : undefined;
}

/// Account machines the list lacks: one acpmux lists by the same name (any case) keeps acpmux's row and
/// live state (as MachineRegistry machineName(peer:) matches). Each is a Cloud row, in Cloud and VMs.
export function cloudMachineRows(
  machines: readonly CloudMachine[],
  listed: readonly Pick<Environment, "id" | "label">[],
): CloudMachineRow[] {
  const names = new Set(listed.flatMap((environment) => [environment.id, environment.label].map(lower)));
  // Not connected: no acpmux link, so no chat pick and no ⌥⌘ digit (environments.ts environmentReady);
  // a pick runs its machine action.
  return machines
    .filter((machine) => !names.has(lower(machine.name)))
    .map((machine) => ({
      id: ROW_PREFIX + machine.id,
      label: machine.name,
      kind: "cloud",
      connected: false,
      cloudMachine: machine,
    }));
}

const lower = (text: string) => text.toLowerCase();

/// The machine list with account Cloud machines merged in. acpmux peers keep their rows. A row that is
/// only the host of an earlier Cloud chat (not a peer) yields to the account's machine of that name, which
/// knows its stage, except the chat's current row (`keep`).
export function withCloudMachines<T extends Pick<Environment, "id" | "label" | "kind">>(
  listed: readonly T[],
  machines: readonly CloudMachine[],
  peers: readonly string[],
  keep: string,
): (T | CloudMachineRow)[] {
  const peerSet = new Set(peers);
  const rows = cloudMachineRows(
    machines,
    listed.filter(
      (environment) => environment.kind === "local" || peerSet.has(environment.id) || environment.id === keep,
    ),
  );
  const taken = new Set(rows.map((row) => lower(row.label)));
  const kept = listed.filter(
    (environment) =>
      environment.kind === "local" ||
      peerSet.has(environment.id) ||
      environment.id === keep ||
      !taken.has(lower(environment.label)),
  );
  return [...kept, ...rows];
}

/// `CloudMachineStage` names of a machine starting up (Swift CloudMachineStage; a page's own Resume reads
/// `requesting`).
const STARTING_STAGES = new Set(["requesting", "resuming", "creating", "booting", "connecting"]);

/// The account's one machine named `name` (any case). Two of that name give none: Resume must never
/// start the other.
export function uniqueCloudMachine(machines: readonly CloudMachine[], name: string): CloudMachine | undefined {
  const named = machines.filter((machine) => lower(machine.name) === lower(name));
  return named.length === 1 ? named[0] : undefined;
}

/// For a Cloud machine acpmux lists but has no link to, when the account says it sleeps: its link state
/// reads `paused` or `resuming` instead of `reconnecting`/`offline`, so a pause never looks broken. With
/// `pickable` (a new chat's list), a paused one carries its machine so a pick resumes it and the chat
/// moves there once linked (ComposerContext `pickCloudMachine`); a resuming one stays greyed. Machines
/// pause when idle and between tool calls (cmux-platform docs/agent-turn-sleep.md).
/// Whether the account's machine `name` is paused or resuming; never true for a gone one. Reads the
/// page's current list.
export function cloudMachineAsleep(name: string | undefined, list: readonly CloudMachine[] = machines): boolean {
  if (!name) return false;
  const machine = uniqueCloudMachine(list, name);
  return machine !== undefined && (machine.stage === "paused" || STARTING_STAGES.has(machine.stage));
}

export function withCloudSleep<T extends Environment>(
  listed: readonly T[],
  machines: readonly CloudMachine[],
  pickable: boolean,
): (T | (T & CloudMachineRow))[] {
  if (machines.length === 0) return [...listed];
  return listed.map((environment) => {
    if (environment.kind !== "cloud" || environmentReady(environment) || isCloudMachineRow(environment))
      return environment;
    const machine = uniqueCloudMachine(machines, environment.label);
    if (machine?.stage === "paused")
      return { ...environment, state: "paused", ...(pickable ? { cloudMachine: machine } : {}) };
    if (machine && STARTING_STAGES.has(machine.stage)) return { ...environment, state: "resuming" };
    return environment;
  });
}

export function isCloudMachineRow(environment: Environment): environment is CloudMachineRow {
  return (environment as Partial<CloudMachineRow>).cloudMachine !== undefined;
}

/// What a pick does: a paused machine resumes; any other opens (its first workspace, showing progress).
export function cloudMachineAction(machine: CloudMachine): "resume" | "open" {
  return machine.stage === "paused" ? "resume" : "open";
}

// The page's copy of the app's list: every composer reads it, and an open machine list rereads it
// (useMachineRefresh), one request at a time.
let machines: readonly CloudMachine[] = [];
// Starts from the last kept signed-in answer; machines are the page's own.
accountSignedIn = readKeptSignedIn();
const listeners = new Set<() => void>();
let inFlight: Promise<void> | undefined;
/// Bumped by a reset: replies to earlier reads are dropped.
let generation = 0;

function publish(next: readonly CloudMachine[]): void {
  if (JSON.stringify(next) === JSON.stringify(machines)) return;
  machines = next;
  for (const listener of listeners) listener();
}

/// The account's team (reply's `team`); no longer named in the Cloud row
/// (https://github.com/manaflow-ai/cmux/issues/45695), kept for diagnostics. In memory only, from this
/// page's reply, so an account switch never shows the previous team.
let activeTeam: ActiveTeamTag | undefined;

function publishTeam(next: ActiveTeamTag | undefined): void {
  if (next?.name === activeTeam?.name && next?.personal === activeTeam?.personal) return;
  activeTeam = next;
  for (const listener of listeners) listener();
}

/// The account's Cloud plan per the reply's `plan` (cloudPlans.ts): `unknown` until a reply names one, after
/// a refused read, and for older apps. In memory only.
const UNKNOWN_PLAN: CloudPlanView = { state: "unknown", id: null, maxSize: null };
let cloudPlan: CloudPlanView = UNKNOWN_PLAN;

function publishPlan(next: CloudPlanView): void {
  if (next.state === cloudPlan.state && next.id === cloudPlan.id && next.maxSize === cloudPlan.maxSize) return;
  cloudPlan = next;
  for (const listener of listeners) listener();
}

/// Age of the kept list (cloudLastSeenFromReply): set while showing last-launch machines; cleared by a
/// fresh reply, a refused read or a team change.
let lastSeenAt: number | undefined;

function publishLastSeen(next: number | undefined): void {
  if (next === lastSeenAt) return;
  lastSeenAt = next;
  for (const listener of listeners) listener();
}

function publishAccount(next: boolean | undefined): void {
  if (next === accountSignedIn) return;
  accountSignedIn = next;
  for (const listener of listeners) listener();
}

/// Rereads the app's list. A refused read clears both snapshots: the previous account's data can't be
/// trusted. With no app to ask (outside the app, or `native.not_connected`) the list stays.
export function refreshCloudMachines(call: Call = postNative): Promise<void> {
  return inFlight ?? track(readList(call, false));
}

/// The plan as the server says now (`cloudMachine.list {fresh: true}` rereads past the app's one-minute
/// cache), published like any read. Asked by a Send the last plan would hold and by the pricing card after
/// checkout. A refused read or no app is `unknown`: it never holds a send.
export function readCloudPlanFresh(call: Call = postNative): Promise<CloudPlanView> {
  const read = readList(call, true);
  void track(read);
  return read;
}

/// Each read's turn, and the latest fresh read's: a plain read asked before a fresh one publishes nothing
/// after it.
let readTurn = 0;
let freshTurn = 0;

/// One `cloudMachine.list` read: publishes its answer unless a reset or later fresh read superseded it;
/// resolves to the plan, `unknown` on failure.
function readList(call: Call, fresh: boolean): Promise<CloudPlanView> {
  const asked = generation;
  const turn = ++readTurn;
  if (fresh) freshTurn = turn;
  const current = () => asked === generation && turn >= freshTurn;
  return call("cloudMachine.list", fresh ? { fresh: true } : {}).then(
    (reply) => {
      const signedIn = cloudSignedInFromReply(reply);
      const plan = signedIn ? cloudPlanFromReply(reply) : UNKNOWN_PLAN;
      if (current()) {
        const list = cloudMachinesFromReply(reply);
        keepSignedIn(signedIn);
        publishAccount(signedIn);
        const answer = reply as { team?: unknown; teams?: unknown } | null | undefined;
        publishTeam(signedIn ? activeTeamFromReply(answer?.team, answer?.teams) : undefined);
        publishPlan(plan);
        publishLastSeen(cloudLastSeenFromReply(reply));
        publish(list);
        rereadUnknownPlan(call, signedIn === true && plan.state === "unknown");
      }
      return plan;
    },
    (error: unknown) => {
      if ((error as { code?: unknown } | null)?.code === "native.not_connected") return UNKNOWN_PLAN;
      if (current()) {
        rereadUnknownPlan(call, false);
        keepSignedIn(undefined);
        publishAccount(undefined);
        publishTeam(undefined);
        publishPlan(UNKNOWN_PLAN);
        publishLastSeen(undefined);
        publish([]);
      }
      return UNKNOWN_PLAN;
    },
  );
}

/// Waits before each read again of a signed-in reply whose plan is `unknown`. The app answers `unknown` while it
/// is still loading the account (a cold start's kept list, a list not loaded yet, a plan read that failed), and the
/// New Tab page reads only once on mount: without these the AutoCloud gate (autoCloud.ts) stays shut all session.
/// Past the last wait it keeps reading every PLAN_REREAD_STEADY_MS while the plan stays unknown: a plan read that
/// fails for longer than a minute (RFD 0072 run B readback 46321542327) no longer hides Runs On for good.
export const PLAN_REREAD_MS = [2_000, 4_000, 8_000, 16_000, 32_000];
export const PLAN_REREAD_STEADY_MS = 60_000;
type PlanRereadSchedule = (run: () => void, ms: number) => () => void;
const timerSchedule: PlanRereadSchedule = (run, ms) => {
  const timer = setTimeout(run, ms);
  return () => clearTimeout(timer);
};
let planRereadDelays: readonly number[] = PLAN_REREAD_MS;
let planRereadSteady = PLAN_REREAD_STEADY_MS;
let planRereadSchedule: PlanRereadSchedule = timerSchedule;
let planRereads = 0;
let cancelPendingReread: (() => void) | undefined;

function cancelPlanReread(): void {
  cancelPendingReread?.();
  cancelPendingReread = undefined;
}

/// After a current reply: `unknown` while signed in schedules the next read (PLAN_REREAD_MS, then every
/// PLAN_REREAD_STEADY_MS); any other answer stops and resets them. A team change or reset in between drops the pending read.
function rereadUnknownPlan(call: Call, unknown: boolean): void {
  cancelPlanReread();
  if (!unknown) {
    planRereads = 0;
    return;
  }
  const wait = planRereadDelays[planRereads] ?? planRereadSteady;
  planRereads += 1;
  const asked = generation;
  cancelPendingReread = planRereadSchedule(() => {
    cancelPendingReread = undefined;
    if (asked === generation) void refreshCloudMachines(call);
  }, wait);
}

/// The read other reads wait on (`inFlight`) until it lands.
function track(read: Promise<CloudPlanView>): Promise<void> {
  const asked = generation;
  const done: Promise<void> = read
    .then(() => undefined)
    .finally(() => {
      if (asked === generation && inFlight === done) inFlight = undefined;
    });
  inFlight = done;
  return done;
}

/// The app's signal that the active team changed (`AgentPaneCloudMachines.teamChangeScript`).
export const CLOUD_TEAM_CHANGE_EVENT = "cmux-cloud-team-change";

/// Rereads the list on each team change; a read in flight may carry the old team, so it is dropped for a
/// fresh one.
export function followCloudTeamChange(call: Call = postNative, target: EventTarget = window): () => void {
  const changed = () => {
    generation += 1;
    inFlight = undefined;
    cancelPlanReread();
    planRereads = 0;
    publishLastSeen(undefined);
    void refreshCloudMachines(call);
  };
  target.addEventListener(CLOUD_TEAM_CHANGE_EVENT, changed);
  return () => target.removeEventListener(CLOUD_TEAM_CHANGE_EVENT, changed);
}

if (typeof window !== "undefined") followCloudTeamChange();

/// Resumes or opens the machine (one click; the app checks the gesture), then rereads the list; a resume
/// shows as starting at once.
export function runCloudMachine(machine: CloudMachine, call: Call = postNative): Promise<void> {
  const method = cloudMachineAction(machine) === "resume" ? "cloudMachine.resume" : "cloudMachine.open";
  // A resume shows Starting… at once, not Paused · Resume until the next read (a second pick would ask again).
  if (method === "cloudMachine.resume")
    publish(machines.map((other) => (other.id === machine.id ? { ...other, stage: "requesting" } : other)));
  // A read already in flight predates the action: wait it out, then reread. A refused action shows Couldn't
  // start, so a pick waiting on the machine stops instead of reading Starting… forever.
  let refused = false;
  return call(method, { id: machine.id })
    .catch(() => {
      refused = true;
    })
    .then(() => inFlight)
    .then(() =>
      refused
        ? publish(machines.map((other) => (other.id === machine.id ? { ...other, stage: "failed" } : other)))
        : refreshCloudMachines(call),
    );
}

/// A fresh read's verdict on a kept row's machine (freshCloudMachine): listed (act on it), unreachable
/// (cmux Cloud down, kept list again: do nothing), or gone.
export type FreshCloudPick = { state: "fresh"; machine: CloudMachine } | { state: "unreachable" } | { state: "gone" };

/// A pick from the kept list (lastSeenAt set) never acts on it: first one fresh read (`{fresh: true}`, the
/// app waits for the server), then the machine as listed.
export async function freshCloudMachine(machine: CloudMachine, call: Call = postNative): Promise<FreshCloudPick> {
  await readCloudPlanFresh(call);
  if (lastSeenAt !== undefined) return { state: "unreachable" };
  const listed = machines.find((candidate) => candidate.id === machine.id);
  return listed ? { state: "fresh", machine: listed } : { state: "gone" };
}

/// Retry over the kept list: one fresh read, resolved when the app answers (server list, or the kept one if
/// cmux Cloud is unreachable).
export async function retryCloudMachines(call: Call = postNative): Promise<void> {
  await readCloudPlanFresh(call);
}

/// After a pause or resume the app acts in the background and its list catches up later (a resume can take
/// up to 16 minutes). The list is read at these waits (ms) after the pick, every second to every minute,
/// stopping once the stage moves on or after the last (16 minutes total).
export const ACTION_READS_MS = [0, 1_000, 2_000, 4_000, 8_000, 15_000, 30_000, ...Array<number>(15).fill(60_000)];

const pause = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/// Reads the list until `machine` (as picked) shows another stage or is gone.
export async function readUntilMoved(
  machine: CloudMachine,
  call: Call = postNative,
  wait: (ms: number) => Promise<void> = pause,
): Promise<void> {
  // A read already in flight was asked before the action.
  await inFlight;
  for (const ms of ACTION_READS_MS) {
    if (ms > 0) await wait(ms);
    await refreshCloudMachines(call);
    const now = machines.find((candidate) => candidate.id === machine.id);
    if (now?.stage !== machine.stage) return;
  }
}

export function cloudMachineForRegistry(registryId: string | undefined): CloudMachine | undefined {
  if (!registryId) return undefined;
  const matches = machines.filter((machine) => machine.cloudRegistryId === registryId);
  return matches.length === 1 ? matches[0] : undefined;
}

export function useCloudMachines(): readonly CloudMachine[] {
  return useSyncExternalStore(subscribe, snapshot, snapshot);
}

export function useCloudSignedIn(): boolean | undefined {
  return useSyncExternalStore(subscribe, accountSnapshot, accountSnapshot);
}

/// When the server last answered the shown list, while it is the last launch's kept one.
export function useCloudLastSeenAt(): number | undefined {
  return useSyncExternalStore(subscribe, lastSeenSnapshot, lastSeenSnapshot);
}

/// Account state for capture diagnostics: read-only, mirrors EnvironmentPicker's value, including
/// fresh-home `undefined`.
export function cloudSignedInForDebug(): boolean | undefined {
  return accountSignedIn;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}
const snapshot = () => machines;

/// Tests: the list as if the app answered `next`; a read in flight changes nothing after.
export function setCloudMachinesForTest(next: readonly CloudMachine[]): void {
  generation += 1;
  inFlight = undefined;
  resetPlanRereadForTest();
  keepSignedIn(undefined);
  publishAccount(undefined);
  publishLastSeen(undefined);
  publish(next);
}

/// Tests: the list as the kept one, last answered at `at`.
export function setCloudLastSeenForTest(at: number | undefined): void {
  publishLastSeen(at);
}

/// Tests: seeds the account state apart from machine rows.
export function setCloudMachinesForTestAccount(next: boolean | undefined): void {
  publishAccount(next);
}

const accountSnapshot = () => accountSignedIn;
const lastSeenSnapshot = () => lastSeenAt;
export const currentCloudLastSeenAt = lastSeenSnapshot;
const teamSnapshot = () => activeTeam;
/// The team as last read (tests and capture diagnostics).
export const currentCloudTeam = teamSnapshot;

const planSnapshot = () => cloudPlan;
/// The plan as last read: a Send reads it at once (App `sendToCloud`), the pricing card waits after a read.
export const currentCloudPlan = planSnapshot;
/// The plan as last read, as a hook: the Where menu's AutoCloud gate (autoCloud.ts) follows it.
export function useCloudPlan(): CloudPlanView {
  return useSyncExternalStore(subscribe, planSnapshot, planSnapshot);
}

/// Tests: the plan as if the app's reply named it.
export function setCloudPlanForTest(next: CloudPlanView = UNKNOWN_PLAN): void {
  cancelPlanReread();
  planRereads = 0;
  publishPlan(next);
}

/// Tests: drops a pending plan reread and its count; `schedule` (default: timers) replaces the wait so a
/// test fires it.
export function resetPlanRereadForTest(schedule: PlanRereadSchedule = timerSchedule): void {
  cancelPlanReread();
  planRereads = 0;
  planRereadDelays = PLAN_REREAD_MS;
  planRereadSteady = PLAN_REREAD_STEADY_MS;
  planRereadSchedule = schedule;
}

/// Tests: the team as if the app's reply named it.
export function setCloudTeamForTest(next: ActiveTeamTag | undefined): void {
  publishTeam(next);
}

/// Tests: the page reloading, restarting from localStorage as at module load.
export function reloadKeptCloudAccountForTest(): void {
  generation += 1;
  inFlight = undefined;
  resetPlanRereadForTest();
  publishAccount(readKeptSignedIn());
  publishLastSeen(undefined);
  publish([]);
}
