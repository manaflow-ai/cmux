// The signed-in account's Cloud machines, as the app holds them (`cloudMachine.list`,
// CmuxNextAgentPane AgentPaneCloudMachineRequest), for the composer's machine list. acpmux lists
// only the machines it has a link to (`_acpmux/status` peers), so a paused Cloud machine, or one
// this Mac's acpmux never linked, was missing; the list shows those too, with their stage, and a
// pick resumes a paused one (`cloudMachine.resume`) or opens the machine (`cloudMachine.open`).
// Leo, 2026-10-26: "the dropdown should show the states of stuff when you've done the acp things
// or any kind of connectivity."
import { useSyncExternalStore } from "react";
import { environmentReady, type Environment } from "./environments";
import { postNative } from "./native";
import { activeTeamFromReply, type ActiveTeamTag } from "./teamTagModel";
import { cloudPlanFromReply, type CloudPlanView } from "./cloudPlans";
import { cloudDefaultSizeFromReply, publishHostDefaultSize } from "./cloudOptions/defaultSize";
import { releaseFlagOn } from "../../experiments/releaseFlags";

/// One machine of the account: its id, name and `CloudMachineStage` name (`ready`, `paused`,
/// `requesting`, `creating`, `booting`, `connecting`, `failed`). `evictAt` (epoch ms) is when a
/// machine left paused for 30 days is deleted unless it resumes; absent when the server does not say.
export type CloudMachine = {
  id: string;
  name: string;
  stage: string;
  evictAt?: number;
  size?: CloudMachineSize;
  cloudRegistryId?: string;
  /// A cmux Cloud classic VM (the app lists the account's alongside its machines, `classic: true`): it runs no
  /// cmux Cloud chat. A pick never starts a chat on it; it offers Move to cmux Cloud, Open terminal and Resume
  /// (classicCloud.ts). `team` is the team the VM belongs to, when the app says.
  classic?: true;
  team?: string;
  /// Where the machine lives, as the app's row names it (`AgentPaneCloudMachines.Provider`: `cloud-v2`; another
  /// provider, a classic Cloud VM, names its own). None from an older app or the Cloud bridge's rows.
  provider?: string;
};

/// The app's word on moving the account's classic VMs to cmux Cloud (`cloudMachine.list` `classicMove`). The move
/// is the account's, never one machine's: every classic VM moves at once and becomes a cmux Cloud machine.
/// `available`: a move can start; `moving`: one runs; `moved`: done (`imported`: the new cmux Cloud machines' ids);
/// `unavailable` (or no word at all): no Move control shows anywhere.
export type ClassicMoveState = "available" | "moving" | "moved" | "unavailable";
export type ClassicMove = { state: ClassicMoveState; count?: number; imported?: readonly string[] };
const NO_CLASSIC_MOVE: ClassicMove = { state: "unavailable" };
const CLASSIC_MOVE_STATES: readonly ClassicMoveState[] = ["available", "moving", "moved", "unavailable"];

/// The reply's `classicMove`; `unavailable` unless the app holds the signed-in account's list and says a state.
export function classicMoveFromReply(reply: unknown): ClassicMove {
  if (!releaseFlagOn("cloudRelease")) return NO_CLASSIC_MOVE;
  const value = reply as { signedIn?: unknown; loaded?: unknown; classicMove?: unknown } | null | undefined;
  if (value?.signedIn !== true || value.loaded !== true) return NO_CLASSIC_MOVE;
  const { state, count, imported } = (value.classicMove ?? {}) as Record<string, unknown>;
  if (typeof state !== "string" || !CLASSIC_MOVE_STATES.includes(state as ClassicMoveState)) return NO_CLASSIC_MOVE;
  const ids = Array.isArray(imported)
    ? imported.filter((id): id is string => typeof id === "string" && id !== "").slice(0, MAX_ROWS)
    : [];
  return {
    state: state as ClassicMoveState,
    ...(typeof count === "number" && Number.isInteger(count) && count >= 0 ? { count } : {}),
    ...(ids.length > 0 ? { imported: ids } : {}),
  };
}
/// A machine's size as its record says it (`cloudMachine.list` `size`): vCPUs, memory and disk, each
/// absent when the record does not say. The composer's machine card names it (MachineCard.tsx).
export type CloudMachineSize = { cpu?: number; memoryMb?: number; diskMb?: number };

/// The `size` of a list row: only the positive whole numbers it carries; none when it has none.
export function cloudMachineSize(raw: unknown): CloudMachineSize | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const size: CloudMachineSize = {};
  for (const key of ["cpu", "memoryMb", "diskMb"] as const) {
    const value = (raw as Record<string, unknown>)[key];
    if (typeof value === "number" && Number.isInteger(value) && value > 0) size[key] = value;
  }
  return Object.keys(size).length > 0 ? size : undefined;
}
/// A Cloud machine as a row of the machine list: a Cloud environment carrying its machine.
export type CloudMachineRow = Environment & { cloudMachine: CloudMachine; actions?: readonly MachineRowAction[] };
/// One of a row's own actions, listed under the row in the machine list (a classic machine's Move to cmux Cloud, Open
/// terminal, Resume: classicCloud.ts). `note`: a line under its name; `reason`: why it runs nothing now (greyed).
export type MachineRowAction = { id: string; text: string; run(): void; note?: string; reason?: string };

/// The current page's authoritative account state. Unknown until the app answers, and after
/// an account/team invalidation. Never persist this verdict: localStorage outlives the session,
/// and another page's last signed-out reply says nothing about the account signed in now.
let accountSignedIn: boolean | undefined;

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// The host the machine list asks: the app's own, or the one routed in front of it (Cloud v2's,
/// cloudV2Machines.ts `cloudV2MachinesCall`, which App.tsx routes here and which passes every call through
/// while Cloud v2 is off).
let routedHost: Call | undefined;

/// Routes every `cloudMachine.*` call of the page through `call` (undefined: the app's own host again).
export function routeCloudMachines(call: Call | undefined): void {
  routedHost = call;
}

/// The page's host for `cloudMachine.*` calls, for a caller that makes its own (the chat menu's rows).
export const cloudMachinesHost: Call = (method, params) => (routedHost ?? postNative)(method, params);

/// A row id no acpmux peer name takes (`cloud-machine:` and the machine's id).
const ROW_PREFIX = "cloud-machine:";

/// The machine list's row id of the account machine `id`.
export function cloudMachineRowId(id: string): string {
  return ROW_PREFIX + id;
}
const MAX_ROWS = 200;

/// The rows of a `cloudMachine.list` reply; none unless the app holds the signed-in account's list.
export function cloudMachinesFromReply(reply: unknown): CloudMachine[] {
  // cmux Cloud off by release flag: no Cloud machine is listed anywhere a chat could start or move to.
  if (!releaseFlagOn("cloudRelease")) return [];
  const value = reply as { signedIn?: unknown; loaded?: unknown; machines?: unknown } | null | undefined;
  if (value?.signedIn !== true || value.loaded !== true || !Array.isArray(value.machines)) return [];
  const machines: CloudMachine[] = [];
  for (const raw of value.machines.slice(0, MAX_ROWS)) {
    const {
      id,
      name,
      stage,
      evictAt,
      size: rawSize,
      cloudRegistryId,
      classic,
      team,
      provider,
    } = (raw ?? {}) as Record<string, unknown>;
    if (typeof id !== "string" || !id || typeof name !== "string" || !name || typeof stage !== "string") continue;
    const size = cloudMachineSize(rawSize);
    machines.push({
      id,
      name,
      stage,
      ...(typeof evictAt === "number" && Number.isFinite(evictAt) && evictAt > 0 ? { evictAt } : {}),
      ...(size ? { size } : {}),
      ...(typeof cloudRegistryId === "string" && cloudRegistryId ? { cloudRegistryId } : {}),
      ...(classic === true ? { classic: true as const } : {}),
      ...(classic === true && typeof team === "string" && team ? { team } : {}),
      ...(typeof provider === "string" && provider ? { provider } : {}),
    });
  }
  return machines;
}

/// When the server last answered the list a reply carries (`lastSeenAt`, epoch ms): set only while the
/// app, on a cold start before its first fresh read lands (control plane slow or down), answers with
/// the list it kept from the last launch (`complete: false`). A fresh reply has none.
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

/// The account's machines the list does not already have: one acpmux lists by the same name (any
/// case) keeps acpmux's row and its live state, as the app matches a peer to a Cloud machine by its
/// title (MachineRegistry machineName(peer:)). Each row is a Cloud row, in Cloud and VMs.
export function cloudMachineRows(
  machines: readonly CloudMachine[],
  listed: readonly Pick<Environment, "id" | "label">[],
): CloudMachineRow[] {
  const names = new Set(listed.flatMap((environment) => [environment.id, environment.label].map(lower)));
  // Not connected: acpmux has no link to it, so it is no chat pick and takes no ⌥⌘ digit
  // (environments.ts environmentReady); a pick runs its machine action instead.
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

/// The machine list with the account's Cloud machines merged in. A machine acpmux lists as a peer
/// keeps acpmux's row. A row that is only the host an earlier Cloud chat ran on (not a peer) gives
/// way to the account's machine of that name, which knows its stage and runs Resume or Open, except
/// the row of the machine the chat is on now (`keep`).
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

/// `CloudMachineStage` names of a machine on its way up (Swift CloudMachineStage: `resuming` while
/// the server takes a resume, then `booting` and `connecting`; a page's own Resume reads `requesting`).
const STARTING_STAGES = new Set(["requesting", "resuming", "creating", "booting", "connecting"]);

/// The account's one machine named `name` (any case, as the app matches a peer to a Cloud machine by
/// its title). Two of that name give none: a Resume must never start the other one.
export function uniqueCloudMachine(machines: readonly CloudMachine[], name: string): CloudMachine | undefined {
  const named = machines.filter((machine) => lower(machine.name) === lower(name));
  return named.length === 1 ? named[0] : undefined;
}

/// What a Cloud machine acpmux lists but has no link to is, when the account says it sleeps: its
/// link state reads `paused` or `resuming` in place of acpmux's `reconnecting` or `offline`, so the
/// composer and the picker show a calm pause, never a broken link. With `pickable` (a new chat's
/// list), a paused one also carries its machine, so a pick resumes it and the chat moves there once
/// acpmux links it (ComposerContext `pickCloudMachine`); a resuming one stays greyed until then.
/// Cloud machines are about to pause on their own when idle, and between tool calls (cmux-platform
/// docs/agent-turn-sleep.md), so a pause has to read as an ordinary state.
/// Whether the account's machine named `name` is paused or on its way up (a resume): a Cloud
/// machine that sleeps, never one that is gone. Reads the page's copy of the app's list as it is.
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

/// What a pick does to the machine: a paused one resumes; any other opens (its first workspace,
/// connecting it and showing its progress while it starts).
export function cloudMachineAction(machine: CloudMachine): "resume" | "open" {
  return machine.stage === "paused" ? "resume" : "open";
}

// The page's copy of the app's list: every composer reads it, and an open machine list reads it
// again (useMachineRefresh), one request at a time.
let machines: readonly CloudMachine[] = [];
const listeners = new Set<() => void>();
let inFlight: Promise<void> | undefined;
/// Bumped by a reset: a reply to a read asked before it is dropped.
let generation = 0;

function sameCloudMachineSize(a: CloudMachineSize | undefined, b: CloudMachineSize | undefined): boolean {
  return a === b || (!!a && !!b && a.cpu === b.cpu && a.memoryMb === b.memoryMb && a.diskMb === b.diskMb);
}

function sameCloudMachines(a: readonly CloudMachine[], b: readonly CloudMachine[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const left = a[i]!;
    const right = b[i]!;
    if (left === right) continue;
    if (
      left.id !== right.id ||
      left.name !== right.name ||
      left.stage !== right.stage ||
      left.evictAt !== right.evictAt ||
      left.cloudRegistryId !== right.cloudRegistryId ||
      !sameCloudMachineSize(left.size, right.size)
    ) {
      return false;
    }
  }
  return true;
}

function publish(next: readonly CloudMachine[]): void {
  if (sameCloudMachines(next, machines)) return;
  machines = next;
  for (const listener of listeners) listener();
}

/// The team the account works in (the reply's `team`); the Cloud row and face no longer name it
/// (https://github.com/manaflow-ai/cmux/issues/45695), it stays for diagnostics. Kept only
/// in memory, from this page's own reply: an account switch never shows the previous team.
let activeTeam: ActiveTeamTag | undefined;

function publishTeam(next: ActiveTeamTag | undefined): void {
  if (next?.name === activeTeam?.name && next?.personal === activeTeam?.personal) return;
  activeTeam = next;
  for (const listener of listeners) listener();
}

/// The account's teams as the team menu lists them (the reply's `teams`), the active one marked (the reply's `team`,
/// by id where it names one, else by name): the composer's Cloud options pick a team from these. Kept only in memory.
export type CloudTeamRow = { id: string; name: string; personal: boolean; active: boolean };
let accountTeams: readonly CloudTeamRow[] = [];

/// The reply's `teams` as rows, the active one marked; none for a reply without a list.
export function cloudTeamsFromReply(team: unknown, teams: unknown): CloudTeamRow[] {
  if (!Array.isArray(teams)) return [];
  const active = (team ?? {}) as { id?: unknown; name?: unknown };
  const activeId = typeof active.id === "string" && active.id ? active.id : undefined;
  const activeName = typeof active.name === "string" ? active.name.trim() : undefined;
  return teams.flatMap((row) => {
    const { id, name, personal } = (row ?? {}) as { id?: unknown; name?: unknown; personal?: unknown };
    if (typeof id !== "string" || !id || typeof name !== "string" || !name.trim()) return [];
    const trimmed = name.trim();
    const isActive = activeId ? id === activeId : activeName !== undefined && trimmed === activeName;
    return [{ id, name: trimmed, personal: personal === true, active: isActive }];
  });
}

function sameCloudTeams(a: readonly CloudTeamRow[], b: readonly CloudTeamRow[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const left = a[i]!;
    const right = b[i]!;
    if (
      left !== right &&
      (left.id !== right.id ||
        left.name !== right.name ||
        left.personal !== right.personal ||
        left.active !== right.active)
    ) {
      return false;
    }
  }
  return true;
}

function publishTeams(next: readonly CloudTeamRow[]): void {
  if (sameCloudTeams(next, accountTeams)) return;
  accountTeams = next;
  for (const listener of listeners) listener();
}

/// The account's Cloud plan as the reply's `plan` says it (cloudPlans.ts): `unknown` until a reply names one, after
/// a refused read, and for an older app's reply. Kept only in memory, from this page's own reply.
const UNKNOWN_PLAN: CloudPlanView = { state: "unknown", id: null, maxSize: null };
let cloudPlan: CloudPlanView = UNKNOWN_PLAN;

function publishPlan(next: CloudPlanView): void {
  if (next.state === cloudPlan.state && next.id === cloudPlan.id && next.maxSize === cloudPlan.maxSize) return;
  cloudPlan = next;
  for (const listener of listeners) listener();
}

/// The kept list's age (cloudLastSeenFromReply): set while the page shows machines from the last launch,
/// cleared by a fresh reply, a refused read and a team change.
let lastSeenAt: number | undefined;

function publishLastSeen(next: number | undefined): void {
  if (next === lastSeenAt) return;
  lastSeenAt = next;
  for (const listener of listeners) listener();
}

/// The account's classic move as last read (classicMoveFromReply): `unavailable` until a reply says otherwise, after a
/// refused read and a team change.
let classicMove: ClassicMove = NO_CLASSIC_MOVE;

function sameClassicMove(a: ClassicMove, b: ClassicMove): boolean {
  const ai = a.imported ?? [];
  const bi = b.imported ?? [];
  return a.state === b.state && a.count === b.count && ai.length === bi.length && ai.every((id, i) => id === bi[i]);
}

function publishClassicMove(next: ClassicMove): void {
  if (sameClassicMove(next, classicMove)) return;
  classicMove = next;
  for (const listener of listeners) listener();
}

function publishAccount(next: boolean | undefined): void {
  if (next === accountSignedIn) return;
  accountSignedIn = next;
  for (const listener of listeners) listener();
}

/// Reads the app's list again. A read the app refused clears both snapshots: the previous
/// account's machines and signed-in state cannot be trusted after it. With no app to ask (outside
/// the app, or while its bridge reconnects: `native.not_connected`) the list is left as it was.
export function refreshCloudMachines(call: Call = cloudMachinesHost): Promise<void> {
  return inFlight ?? track(readList(call, false));
}

/// The plan as the server says it now (`cloudMachine.list {fresh: true}`: the app reads the plan again, past the
/// minute it keeps an active one), published as any list read is. A Send the last plan would hold, and the pricing
/// card's read back from checkout, ask this. A refused read, or no app to ask, is `unknown`: it never holds a send.
export function readCloudPlanFresh(call: Call = cloudMachinesHost): Promise<CloudPlanView> {
  const read = readList(call, true);
  void track(read);
  return read;
}

/// Each list read's turn, and the latest fresh read's: a plain read asked before a fresh one publishes nothing after it.
let readTurn = 0;
let freshTurn = 0;

/// One `cloudMachine.list` read: publishes its answer (unless a reset or a later fresh read superseded it) and
/// resolves to the plan it read, `unknown` when it failed.
function readList(call: Call, fresh: boolean): Promise<CloudPlanView> {
  const asked = generation;
  const turn = ++readTurn;
  if (fresh) freshTurn = turn;
  const current = () => asked === generation && turn >= freshTurn;
  return call("cloudMachine.list", fresh ? { fresh: true } : {}).then(
    (reply) => {
      const signedIn = cloudSignedInFromReply(reply);
      const answered = signedIn ? cloudPlanFromReply(reply) : UNKNOWN_PLAN;
      // A signed-in reply that cannot say the plan right now (the app's plan read failed or timed out, a cold start's
      // kept list, Cloud v2's list without the app's answer) keeps the active plan this page already read: the account
      // and team are the same (a team change resets the plan first), and an `unknown` here dropped the size menu's
      // lock badges at random (https://github.com/manaflow-ai/cmux/issues/76080). A `none` is never kept: it gates.
      const plan =
        signedIn === true && answered.state === "unknown" && cloudPlan.state === "active" && current()
          ? cloudPlan
          : answered;
      if (current()) {
        const list = cloudMachinesFromReply(reply);
        publishAccount(signedIn);
        const answer = reply as { team?: unknown; teams?: unknown } | null | undefined;
        publishTeam(signedIn ? activeTeamFromReply(answer?.team, answer?.teams) : undefined);
        publishTeams(signedIn ? cloudTeamsFromReply(answer?.team, answer?.teams) : []);
        publishPlan(plan);
        // Settings > Cloud > Default Machine Size, which the size menu marks Default (cloudOptions/defaultSize.ts).
        publishHostDefaultSize(cloudDefaultSizeFromReply(reply));
        publishLastSeen(cloudLastSeenFromReply(reply));
        publishClassicMove(classicMoveFromReply(reply));
        publish(list);
        rereadUnknownPlan(call, signedIn === true && answered.state === "unknown");
      }
      return plan;
    },
    (error: unknown) => {
      if ((error as { code?: unknown } | null)?.code === "native.not_connected") return UNKNOWN_PLAN;
      if (current()) {
        rereadUnknownPlan(call, false);
        publishAccount(undefined);
        publishTeam(undefined);
        publishTeams([]);
        publishPlan(UNKNOWN_PLAN);
        publishLastSeen(undefined);
        publishClassicMove(NO_CLASSIC_MOVE);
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

/// The read the page's other reads wait on (`inFlight`), until it lands.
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

/// The app's word that the account's active team changed (`AgentPaneCloudMachines.teamChangeScript`).
export const CLOUD_TEAM_CHANGE_EVENT = "cmux-cloud-team-change";

/// The notification covers sign-in, sign-out, account and team changes (TeamRowText.follow).
/// Invalidate the whole snapshot synchronously: a delayed or disconnected replacement read
/// must never leave the previous account's sign-in verdict, machines or plan actionable.
/// A read already in flight may carry the old account: it is dropped for a fresh one.
export function followCloudTeamChange(call: Call = cloudMachinesHost, target: EventTarget = window): () => void {
  const changed = () => {
    generation += 1;
    inFlight = undefined;
    cancelPlanReread();
    planRereads = 0;
    publishAccount(undefined);
    publishTeam(undefined);
    publishTeams([]);
    publishPlan(UNKNOWN_PLAN);
    publishLastSeen(undefined);
    publishClassicMove(NO_CLASSIC_MOVE);
    publish([]);
    void refreshCloudMachines(call);
  };
  target.addEventListener(CLOUD_TEAM_CHANGE_EVENT, changed);
  return () => target.removeEventListener(CLOUD_TEAM_CHANGE_EVENT, changed);
}

if (typeof window !== "undefined") followCloudTeamChange();

/// Resumes or opens the machine (one click: the app checks the gesture and the machine), then
/// reads the list again so its new stage shows; a resume shows as starting at once.
export function runCloudMachine(machine: CloudMachine, call: Call = cloudMachinesHost): Promise<void> {
  const method = cloudMachineAction(machine) === "resume" ? "cloudMachine.resume" : "cloudMachine.open";
  // A resume shows at once: the paused row reads Starting… while the app wakes the machine, not
  // Paused · Resume until the next read (a second pick would ask again).
  if (method === "cloudMachine.resume")
    publish(machines.map((other) => (other.id === machine.id ? { ...other, stage: "requesting" } : other)));
  // A list read already in flight was asked before the action: wait it out, then read again. A
  // refused action shows as Couldn't start (the list would only say Paused again), so a pick that
  // waits on the machine stops waiting instead of reading Starting… for ever.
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

/// What a fresh read said of a kept row's machine (freshCloudMachine): listed (act on it as listed), the
/// app still answering the kept list (cmux Cloud unreachable: nothing is done), or no longer listed.
export type FreshCloudPick = { state: "fresh"; machine: CloudMachine } | { state: "unreachable" } | { state: "gone" };

/// A pick of a row from the kept list (lastSeenAt set) never acts on it: one fresh read first
/// (`{fresh: true}`: the app waits for the server rather than answering the kept list again), then
/// the machine as that read lists it.
export async function freshCloudMachine(
  machine: CloudMachine,
  call: Call = cloudMachinesHost,
): Promise<FreshCloudPick> {
  await readCloudPlanFresh(call);
  if (lastSeenAt !== undefined) return { state: "unreachable" };
  const listed = machines.find((candidate) => candidate.id === machine.id);
  return listed ? { state: "fresh", machine: listed } : { state: "gone" };
}

/// Retry over the kept list: one fresh read, resolved once the app answered it (the server's list, or the
/// kept one again when cmux Cloud is still unreachable).
export async function retryCloudMachines(call: Call = cloudMachinesHost): Promise<void> {
  await readCloudPlanFresh(call);
}

/// After a pause or resume the app runs the action in the background and its list catches up
/// when the action's own list read lands (a resume may take as long as a machine's start, up to
/// 16 minutes): the list is read at these waits (ms) after the pick, from every second to every
/// minute, and the reads stop once the machine's stage moved on, or after the last one (16
/// minutes in all).
export const ACTION_READS_MS = [0, 1_000, 2_000, 4_000, 8_000, 15_000, 30_000, ...Array<number>(15).fill(60_000)];

const pause = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/// Reads the list until `machine` (as it was when picked) shows another stage, or is gone.
export async function readUntilMoved(
  machine: CloudMachine,
  call: Call = cloudMachinesHost,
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

/// What a Move to cmux Cloud came to: the person said no on the app's sheet, the move ended (`moved`, with the new
/// cmux Cloud machines' ids), it still ran at the last read, or the app refused it.
export type ClassicMoveResult =
  | { state: "cancelled" }
  | { state: "moved"; imported: readonly string[] }
  | { state: "moving" }
  | { state: "failed" };

/// Moves the account's classic VMs to cmux Cloud (`cloudMachine.migrate`, from the row of `machine`): the app asks
/// the person first on its own sheet, which says what is copied, then starts the move. The move is the account's,
/// so every classic row reads Moving to cmux Cloud… at once, and the list is read again at ACTION_READS_MS (bounded,
/// as a resume's reads are) until the app says the move ended. Its last read is fresh, so the new machines are listed.
export async function moveClassicMachines(
  machine: CloudMachine,
  call: Call = cloudMachinesHost,
  wait: (ms: number) => Promise<void> = pause,
): Promise<ClassicMoveResult> {
  let reply: unknown;
  try {
    reply = await call("cloudMachine.migrate", { id: machine.id });
  } catch {
    // Refused: the list says where the move stands (still available, or another move already running).
    await refreshCloudMachines(call);
    return { state: "failed" };
  }
  const answer = reply as { cancelled?: unknown; state?: unknown } | null | undefined;
  if (answer?.cancelled === true) return { state: "cancelled" };
  if (answer?.state === "moving") publishClassicMove({ ...classicMove, state: "moving" });
  // A read already in flight was asked before the move.
  await inFlight;
  for (const [index, ms] of ACTION_READS_MS.entries()) {
    if (ms > 0) await wait(ms);
    if (answer?.state === "moved") break;
    await refreshCloudMachines(call);
    // The app's first read may still say `available` as the move starts; a later one that is not `moving` is its end.
    if (classicMove.state === "moved" || (classicMove.state !== "moving" && index > 0)) break;
  }
  if (classicMove.state === "moving" && answer?.state !== "moved") return { state: "moving" };
  // The move ended: one fresh read, so the new cmux Cloud machines are listed (Cloud v2's own list too).
  await readCloudPlanFresh(call);
  if (classicMove.state !== "moved" && answer?.state !== "moved") return { state: "failed" };
  // The list's word on the new machines, else the move's own reply's.
  const said = (reply as { imported?: unknown } | null | undefined)?.imported;
  const fromReply = Array.isArray(said) ? said.filter((id): id is string => typeof id === "string" && id !== "") : [];
  return { state: "moved", imported: classicMove.imported ?? fromReply };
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

/// When the server last answered the list shown, while it is the one kept from the last launch.
export function useCloudLastSeenAt(): number | undefined {
  return useSyncExternalStore(subscribe, lastSeenSnapshot, lastSeenSnapshot);
}

const classicMoveSnapshot = () => classicMove;
/// The account's classic move as last read (classicMoveFromReply).
export const currentClassicMove = classicMoveSnapshot;
/// The account's classic move, as a hook: the machine list's classic rows follow it (classicCloud.ts).
export function useClassicMove(): ClassicMove {
  return useSyncExternalStore(subscribe, classicMoveSnapshot, classicMoveSnapshot);
}

/// Tests: the classic move as if the app's reply said it.
export function setClassicMoveForTest(next: ClassicMove = NO_CLASSIC_MOVE): void {
  publishClassicMove(next);
}

/// The account state shown in capture diagnostics. This is deliberately read-only and mirrors the
/// value consumed by EnvironmentPicker, including the fresh-home `undefined` state.
export function cloudSignedInForDebug(): boolean | undefined {
  return accountSignedIn;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}
const snapshot = () => machines;

/// Tests: the list as if the app answered `next`; a read still in flight changes nothing after.
export function setCloudMachinesForTest(next: readonly CloudMachine[]): void {
  generation += 1;
  inFlight = undefined;
  resetPlanRereadForTest();
  publishAccount(undefined);
  publishLastSeen(undefined);
  publish(next);
}

/// Tests: the list as the kept one from the last launch, last answered at `at`.
export function setCloudLastSeenForTest(at: number | undefined): void {
  publishLastSeen(at);
}

/// Tests may seed the account state independently of the machine rows.
export function setCloudMachinesForTestAccount(next: boolean | undefined): void {
  publishAccount(next);
}

const accountSnapshot = () => accountSignedIn;
const lastSeenSnapshot = () => lastSeenAt;
/// The kept list's age as last read (the pick guard, tests).
export const currentCloudLastSeenAt = lastSeenSnapshot;
const teamSnapshot = () => activeTeam;
/// The team as last read (tests and capture diagnostics).
export const currentCloudTeam = teamSnapshot;

const planSnapshot = () => cloudPlan;
/// The plan as last read: a Send reads it at once (App `sendToCloud`), the pricing card's wait after a read.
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

/// Tests: drops a pending plan read again and its count; `schedule` (default: timers) replaces how the next read
/// waits until the next call, so a test fires it itself.
export function resetPlanRereadForTest(schedule: PlanRereadSchedule = timerSchedule): void {
  cancelPlanReread();
  planRereads = 0;
  planRereadDelays = PLAN_REREAD_MS;
  planRereadSteady = PLAN_REREAD_STEADY_MS;
  planRereadSchedule = schedule;
}

const teamsSnapshot = () => accountTeams;
/// The account's teams as last read, the active one marked (the composer's Cloud options).
export function useCloudTeams(): readonly CloudTeamRow[] {
  return useSyncExternalStore(subscribe, teamsSnapshot, teamsSnapshot);
}

/// Tests: the team list as if the app's reply named it.
export function setCloudTeamsForTest(next: readonly CloudTeamRow[]): void {
  publishTeams(next);
}

/// Tests: the team as if the app's reply named it.
export function setCloudTeamForTest(next: ActiveTeamTag | undefined): void {
  publishTeam(next);
}

/// Tests: a new page starts with no account verdict, regardless of persisted data from older versions.
export function reloadCloudAccountForTest(): void {
  generation += 1;
  inFlight = undefined;
  resetPlanRereadForTest();
  publishAccount(undefined);
  publishLastSeen(undefined);
  publishClassicMove(NO_CLASSIC_MOVE);
  publish([]);
}
