// Pure presentation logic of the Cloud page: the machine mirror, the pending intent log and the
// rows the list draws (OWNERSHIP-PRINCIPLES "Clients are projections": visible = mirror + pending
// intents; an intent leaves the log on its echo or its reject). No I/O, no timers.
import { format, L, type StringKey } from "./strings";
import type { CloudDiskHealth, CloudMachine, CloudPlan, MachineEvent, MachineSize, MachineStatus } from "./ops";
import { intl } from "../../ui/intl";

/** The machine list layout (Debug setting `cloud.machines.layout`, README.md). */
export type MachineLayout = "rows" | "cards";

export function parseLayout(value: string | null | undefined): MachineLayout {
  return value === "cards" ? "cards" : "rows";
}

export type IntentKind =
  | "create"
  | "start"
  | "pause"
  | "rename"
  | "resize"
  | "delete"
  | "idle"
  | "upgrade"
  | "keep"
  | "archive";

/** One typed intent the page sent and the owner has not echoed or rejected yet. */
export interface PendingIntent {
  key: string;
  kind: IntentKind;
  machine?: string;
  name?: string;
  memoryMb?: number;
  idle?: number | null;
  /** The pin a Keep toggle set (`cloud.machine.keep`). */
  keep?: boolean;
  /** The machine id the owner answered for a create (or a restore). */
  result_id?: string;
  /** The owner answered; its next event for the machine is the echo. */
  replied?: boolean;
  /** The projection revision the owner's answer reached: the mirror at it settles the intent. */
  revision?: number;
}

export interface MachineRow {
  id: string;
  title: string;
  status: MachineStatus;
  machine?: CloudMachine;
  pending?: IntentKind;
  /**
   * The idle policy the newest unanswered idle change set (`null` = never pause), shown at once in
   * place of the mirror's; undefined while none is waiting.
   */
  idle?: number | null;
  /** The pin the newest unanswered Keep toggle set, shown at once in place of the mirror's. */
  keep?: boolean;
  /** Imported from cmux Cloud classic: read-only until upgraded (contract 4). */
  classic?: boolean;
}

export function machineTitle(machine: CloudMachine): string {
  return machine.name || machine.id;
}

/**
 * Each status the page knows, with its label. `MachineStatus` is the generated wire's status plus
 * `unknown`, and a `Record` over it names every one, so this is the page's one status list.
 * `powerTable.test.ts` replays schemas/cloud-machine-power/table.json (cmux-cloud-machine's power
 * table) against it.
 */
export const StatusLabel: Record<MachineStatus, StringKey> = {
  provisioning: L.statusProvisioning,
  starting: L.statusStarting,
  running: L.statusRunning,
  pausing: L.statusPausing,
  paused: L.statusPaused,
  deleting: L.statusDeleting,
  failed: L.statusFailed,
  unknown: L.statusUnknown,
};

const STATUSES = new Set<string>(Object.keys(StatusLabel));

/** A status the page does not know becomes `unknown`, like the server's decoder. */
export function normalizeMachine(machine: CloudMachine): CloudMachine {
  return STATUSES.has(machine.status) ? machine : { ...machine, status: "unknown" };
}

/** Applies one watch event to the mirror. */
export function applyEvent(machines: CloudMachine[], event: MachineEvent): CloudMachine[] {
  if (event.type === "removed") return machines.filter((machine) => machine.id !== event.id);
  const machine = normalizeMachine(event.machine);
  const index = machines.findIndex((m) => m.id === machine.id);
  if (index < 0) return [...machines, machine];
  const next = machines.slice();
  next[index] = machine;
  return next;
}

/**
 * True when the mirror already shows the intent's effect (its echo): the mirror reached the
 * revision the owner answered, or it shows the change itself.
 */
export function settled(intent: PendingIntent, machines: CloudMachine[], revision = 0): boolean {
  if (intent.revision !== undefined && intent.revision <= revision) return true;
  if (intent.kind === "create") return !!intent.result_id && machines.some((m) => m.id === intent.result_id);
  const machine = machines.find((m) => m.id === intent.machine);
  if (intent.kind === "delete") return !machine;
  if (!machine) return true;
  switch (intent.kind) {
    case "pause":
      return machine.status === "paused" || machine.status === "pausing";
    case "start":
      return machine.status === "running" || machine.status === "starting";
    case "rename":
      return machine.name === intent.name;
    case "resize":
      return intent.memoryMb !== undefined && machine.size?.memory_mb === intent.memoryMb;
    case "idle":
      return (machine.idle_policy?.idle_seconds ?? 0) === (intent.idle ?? 0);
    case "upgrade":
      return !machine.classic;
    case "keep":
      return !!machine.keep === !!intent.keep;
    case "archive":
      // The platform marks it (`delete_reason: requested`), archives it, then removes it.
      return machine.delete_reason === "requested";
  }
}

/**
 * Quick edits whose outcome the page already knows (a rename, the idle policy): the row shows the new
 * value at once, with no pending label and nothing held; a refusal drops the intent, which puts the
 * mirror's value back, and the page's one error line says why.
 */
export const QUICK_INTENTS = new Set<IntentKind>(["rename", "idle", "keep"]);

function isOmittedObjectValue(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

// Mirrors ECMAScript SerializeJSONProperty: invokes toJSON(key) at most once, then unboxes
// boxed Number/String/Boolean primitives.
function normalizeJsonValue(value: unknown, key: string): unknown {
  let current = value;
  if (current !== null && (typeof current === "object" || typeof current === "bigint")) {
    const toJson = (current as { toJSON?: unknown }).toJSON;
    if (typeof toJson === "function") {
      current = toJson.call(current, key);
    }
  }
  if (current !== null && typeof current === "object") {
    const proto = Object.getPrototypeOf(current);
    if (proto !== Object.prototype && proto !== Array.prototype && proto !== null) {
      if (current instanceof Number) return Number(current);
      if (current instanceof String) return String(current);
      if (current instanceof Boolean) return current.valueOf();
    }
  }
  return current;
}

// Structural JSON equality matching JSON.stringify semantics for undefined/function/symbol
// omission, NaN/Infinity -> null, array slots, boxed primitives, and single-step toJSON(key)
// without allocating serialized strings.
function sameJsonValue(a: unknown, b: unknown, key = ""): boolean {
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key));
}

function sameNormalizedJsonValue(a: unknown, b: unknown): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") {
    const aNullish =
      a === null ||
      a === undefined ||
      typeof a === "function" ||
      typeof a === "symbol" ||
      (typeof a === "number" && !Number.isFinite(a));
    const bNullish =
      b === null ||
      b === undefined ||
      typeof b === "function" ||
      typeof b === "symbol" ||
      (typeof b === "number" && !Number.isFinite(b));
    return aNullish && bNullish;
  }
  const aArr = Array.isArray(a);
  if (aArr !== Array.isArray(b)) return false;
  if (aArr) {
    const left = a as readonly unknown[];
    const right = b as readonly unknown[];
    if (left.length !== right.length) return false;
    for (let i = 0; i < left.length; i += 1) {
      if (!sameJsonValue(left[i], right[i], String(i))) return false;
    }
    return true;
  }
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let leftDefined = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    const lv = normalizeJsonValue(left[key], key);
    if (isOmittedObjectValue(lv)) continue;
    leftDefined += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const rv = normalizeJsonValue(right[key], key);
    if (isOmittedObjectValue(rv) || !sameNormalizedJsonValue(lv, rv)) return false;
  }
  let rightDefined = 0;
  for (const key in right) {
    if (!Object.prototype.hasOwnProperty.call(right, key)) continue;
    if (!isOmittedObjectValue(normalizeJsonValue(right[key], key))) {
      rightDefined += 1;
    }
  }
  return leftDefined === rightDefined;
}

/** A full list's machines, each unchanged one kept as the object already shown (one pass per list). */
export function keptMachines(previous: readonly CloudMachine[], next: CloudMachine[]): CloudMachine[] {
  if (previous.length === 0) return next;
  const byId = new Map<string, CloudMachine>();
  for (let i = 0; i < previous.length; i += 1) {
    const machine = previous[i]!;
    byId.set(machine.id, machine);
  }
  return next.map((machine) => {
    const old = byId.get(machine.id);
    return old && sameJsonValue(old, machine) ? old : machine;
  });
}

type MachinePending = {
  rename?: PendingIntent;
  idle?: PendingIntent;
  keep?: PendingIntent;
  blocking?: IntentKind;
};

/** The rows the list draws: every mirrored machine with its newest pending intent, then creates. */
export function visibleRows(machines: CloudMachine[], pending: PendingIntent[]): MachineRow[] {
  if (pending.length === 0) {
    return machines.map((machine) => ({
      id: machine.id,
      title: machineTitle(machine),
      status: machine.status,
      machine,
      pending: undefined,
      ...(machine.classic ? { classic: true } : {}),
    }));
  }
  const byMachine = new Map<string, MachinePending>();
  const creates: PendingIntent[] = [];
  // Scan newest-first so the first seen per kind is the newest pending intent for that machine.
  for (let i = pending.length - 1; i >= 0; i -= 1) {
    const intent = pending[i]!;
    if (intent.kind === "create") creates.push(intent);
    const machineId = intent.machine;
    if (machineId === undefined) continue;
    let slot = byMachine.get(machineId);
    if (!slot) {
      slot = {};
      byMachine.set(machineId, slot);
    }
    if (intent.kind === "rename") slot.rename ??= intent;
    else if (intent.kind === "idle") slot.idle ??= intent;
    else if (intent.kind === "keep") slot.keep ??= intent;
    else slot.blocking ??= intent.kind;
  }

  const machineIds = creates.length > 0 ? new Set<string>() : undefined;
  const rows: MachineRow[] = machines.map((machine) => {
    machineIds?.add(machine.id);
    const slot = byMachine.get(machine.id);
    const rename = slot?.rename;
    const idle = slot?.idle;
    const keep = slot?.keep;
    return {
      id: machine.id,
      title: rename?.name ?? machineTitle(machine),
      status: machine.status,
      machine,
      pending: slot?.blocking,
      ...(idle ? { idle: idle.idle ?? null } : {}),
      ...(keep ? { keep: !!keep.keep } : {}),
      ...(machine.classic ? { classic: true } : {}),
    };
  });
  for (let i = creates.length - 1; i >= 0; i -= 1) {
    const intent = creates[i]!;
    if (intent.result_id && machineIds!.has(intent.result_id)) continue;
    rows.push({ id: `pending:${intent.key}`, title: intent.name ?? "", status: "provisioning", pending: "create" });
  }
  return rows;
}

export const IntentLabel: Record<IntentKind, StringKey> = {
  create: L.pendingCreate,
  start: L.pendingStart,
  pause: L.pendingPause,
  rename: L.pendingRename,
  resize: L.pendingResize,
  delete: L.pendingDelete,
  idle: L.pendingIdle,
  upgrade: L.pendingUpgrade,
  keep: L.pendingKeep,
  archive: L.pendingArchive,
};

/** A status between two steady states: the dot shows it as in progress. */
export function transitional(status: MachineStatus): boolean {
  return status === "provisioning" || status === "starting" || status === "pausing" || status === "deleting";
}

/** A row the person may change: a real machine, no pending intent, not classic. */
export function changeable(row: MachineRow): boolean {
  return !!row.machine && !row.pending && !row.classic;
}

export function canPause(row: MachineRow): boolean {
  return changeable(row) && (row.status === "running" || row.status === "starting");
}

export function canResume(row: MachineRow): boolean {
  return changeable(row) && (row.status === "paused" || row.status === "failed");
}

/** The next selectable row id for plain Up/Down. */
export function moveSelection(rows: MachineRow[], selection: string | undefined, delta: 1 | -1): string | undefined {
  const real = rows.filter((row) => row.machine);
  if (real.length === 0) return undefined;
  const index = real.findIndex((row) => row.id === selection);
  if (index < 0) return (delta > 0 ? real[0] : real.at(-1))?.id;
  return real[Math.max(0, Math.min(real.length - 1, index + delta))].id;
}

export function formatMegabytes(mb: number, t: (key: string) => string, language: string): string {
  const gb = mb / 1024;
  const value = intl.NumberFormat(language, { maximumFractionDigits: gb < 10 ? 1 : 0 }).format(gb);
  return format(t(L.gigabytes), { value });
}

export const DISK_HEALTH_MAX_AGE_MS = 15 * 60_000;

export type DiskHealthState = "healthy" | "warning" | "stale" | "unknown";

/** The API validates capacity and computes the state. The client only tracks freshness. */
export function diskHealthState(health: CloudDiskHealth | null | undefined, now = Date.now()): DiskHealthState {
  if (!health) return "unknown";
  if (!Number.isFinite(now) || !Number.isFinite(health.observed_at)) return "unknown";
  if (health.observed_at > now) return "unknown";
  if (now - health.observed_at > DISK_HEALTH_MAX_AGE_MS) return "stale";
  return health.state === "healthy" || health.state === "warning" ? health.state : "unknown";
}

/** "4 CPU · 8 GB memory · 64 GB disk" from the machine record's size. */
export function sizeSpec(size: MachineSize, t: (key: string) => string, language: string): string {
  return format(t(L.sizeSpec), {
    cpu: size.cpu ?? 0,
    memory: formatMegabytes(size.memory_mb ?? 0, t, language),
    storage: formatMegabytes(size.disk_mb ?? 0, t, language),
  });
}

/** Idle policy choices in seconds; null = never pause (sent as 0). */
export const IDLE_CHOICES: readonly (number | null)[] = [null, 300, 900, 3600, 4 * 3600];

export function idleLabel(seconds: number | null | undefined, t: (key: string) => string): string {
  if (!seconds) return t(L.idleNever);
  if (seconds % 3600 === 0) return format(t(L.idleHours), { count: seconds / 3600 });
  return format(t(L.idleMinutes), { count: Math.round(seconds / 60) });
}

/** One memory size of the plan and whether the plan allows it (locked sizes show disabled). */
export interface MemoryChoice {
  mb: number;
  allowed: boolean;
}

/** The plan's memory sizes, locked ones included and marked, smallest first. */
export function memoryChoices(plan: CloudPlan | undefined): MemoryChoice[] {
  if (!plan) return [];
  const locked = new Set(plan.limits.locked_memory_options_mb);
  const all = new Set([...plan.limits.memory_options_mb, ...plan.limits.locked_memory_options_mb]);
  return [...all].sort((a, b) => a - b).map((mb) => ({ mb, allowed: !locked.has(mb) }));
}

/** The first memory size the plan allows; undefined when the plan did not load or allows none. */
export function defaultMemory(plan: CloudPlan | undefined): number | undefined {
  return memoryChoices(plan).find((choice) => choice.allowed)?.mb;
}

export function formatDate(value: number | null | undefined, language: string, withTime = true): string {
  if (typeof value !== "number" || !Number.isFinite(value) || !value) return "";
  const options: Intl.DateTimeFormatOptions = withTime
    ? { dateStyle: "medium", timeStyle: "short" }
    : { dateStyle: "medium" };
  return intl.DateTimeFormat(language, options).format(new Date(value));
}

export function percent(used: number | null | undefined, total: number | null | undefined): number | undefined {
  if (used === undefined || used === null || !total) return undefined;
  return Math.max(0, Math.min(100, Math.round((used / total) * 100)));
}

/** A plain key: no Cmd, Ctrl or Option. Chords belong to the app's key dispatcher, never the page. */
export function plain(event: { metaKey: boolean; ctrlKey: boolean; altKey: boolean }): boolean {
  return !event.metaKey && !event.ctrlKey && !event.altKey;
}
