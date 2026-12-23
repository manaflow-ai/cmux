// What the views show, derived from the app's replies (types.ts). Pure: no clock, no DOM; every
// function takes `now` or the start of today. The ordering is the old Lanes view's (#20363; that
// view and its agent-activity/lanes.ts are gone from the base): what needs a person first, the
// longest idle next, working last. No row takes the time: a row's "4 min" stamp keeps its own
// clock (parts.tsx Ago, woken when its words change) and the views get only the day, so a passing
// minute draws no row.
import type { AgentState, ChiefAgent, FleetMachine, FleetPR, LandingPR, LandingReply } from "./types";
import { intl } from "../../ui/intl";

export const LOCAL_MACHINE = "local";
/** The label that marks a pull request as handed to the autolander. */
export const READY_LABEL = "ready-to-land";

const RANK: Record<AgentState, number> = { failed: 0, waiting: 1, idle: 2, working: 3 };

function compareAgents(a: ChiefAgent, b: ChiefAgent, collator: Intl.Collator): number {
  if (RANK[a.state] !== RANK[b.state]) return RANK[a.state] - RANK[b.state];
  const since = (a.since ?? 0) - (b.since ?? 0);
  if (since !== 0) return a.state === "working" ? -since : since;
  return collator.compare(a.title, b.title);
}

/** The Lanes view's order: failed, waiting, idle (longest first), working (newest first). */
export function agentOrder(a: ChiefAgent, b: ChiefAgent): number {
  return compareAgents(a, b, intl.Collator());
}

/** A short duration in the page's locale: "4 min", "3 hr", "2 days" (narrow units). */
export function shortDuration(ms: number, locale?: string): string {
  const minutes = Math.max(0, Math.round(ms / 60_000));
  const [value, unit] =
    minutes < 60
      ? [Math.max(1, minutes), "minute"]
      : minutes < 48 * 60
        ? [Math.round(minutes / 60), "hour"]
        : [Math.round(minutes / (24 * 60)), "day"];
  return intl.NumberFormat(locale, { style: "unit", unit, unitDisplay: "narrow" }).format(value);
}

/** Rounded minutes since `at` as `shortDuration` counts them. */
const minutesSince = (at: number, now: number) => Math.max(0, Math.round((now - at) / 60_000));

/**
 * When `shortDuration(now - at)` next reads differently: the first rounded minute whose words
 * differ ("1 min" holds over 0 and 1; hours change at the half hour, days at the half day), so a
 * "3 hr" stamp wakes once an hour, not each minute. Always after `now`.
 */
export function nextShortDuration(at: number, now: number): number {
  const minutes = minutesSince(at, now);
  const next =
    minutes < 60
      ? Math.max(minutes + 1, 2)
      : minutes < 48 * 60
        ? Math.min(Math.round(minutes / 60) * 60 + 30, 48 * 60)
        : Math.round(minutes / (24 * 60)) * 24 * 60 + 12 * 60;
  // Math.round takes a half up, so the words change half a minute before `next` whole minutes.
  return at + (next - 0.5) * 60_000;
}

/** The next local midnight after `now`: when "today" moves. */
export function nextDay(now: number): number {
  const day = new Date(now);
  return new Date(day.getFullYear(), day.getMonth(), day.getDate() + 1).getTime();
}

/** One level of equality: the same keys, each the same value, an array's items the same in order. */
function sameFields(a: object, b: object): boolean {
  if (a === b) return true;
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in left) {
    if (!Object.hasOwn(left, key)) continue;
    aCount += 1;
    const x = left[key];
    const y = right[key];
    if (Object.is(x, y)) continue;
    if (Array.isArray(x) && Array.isArray(y) && x.length === y.length) {
      let equal = true;
      for (let i = 0; i < x.length; i += 1) {
        if (!Object.is(x[i], y[i])) {
          equal = false;
          break;
        }
      }
      if (equal) continue;
    }
    return false;
  }
  let bCount = 0;
  for (const key in right) {
    if (Object.hasOwn(right, key)) bCount += 1;
  }
  return aCount === bCount;
}

/** Props equal one level into object props: a card or event rebuilt from unchanged data (the same
 * agents, the same pull request) counts as unchanged. The `memo` test of the views' rows. */
export function sameRowProps(a: object, b: object): boolean {
  if (a === b) return true;
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in left) {
    if (!Object.hasOwn(left, key)) continue;
    aCount += 1;
    const x = left[key];
    const y = right[key];
    if (!Object.is(x, y) && !(isPlain(x) && isPlain(y) && sameFields(x, y))) return false;
  }
  let bCount = 0;
  for (const key in right) {
    if (Object.hasOwn(right, key)) bCount += 1;
  }
  return aCount === bCount;
}

/** An object literal (a card, an event, an agent), not a Map, a Set or an array. */
const isPlain = (value: unknown): value is object =>
  !!value && typeof value === "object" && Object.getPrototypeOf(value) === Object.prototype;

/** The stream's new list with each unchanged agent kept as the previous object, so a change to one
 * agent draws its row alone (the app sends every agent on each change). */
export function keptAgents(previous: readonly ChiefAgent[], next: readonly ChiefAgent[]): ChiefAgent[] {
  if (previous.length === 0) return [...next];
  const byKey = new Map<string, ChiefAgent>();
  for (let i = 0; i < previous.length; i += 1) {
    const agent = previous[i]!;
    byKey.set(`${agent.kind}:${agent.id}`, agent);
  }
  const out: ChiefAgent[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const agent = next[i]!;
    const old = byKey.get(`${agent.kind}:${agent.id}`);
    out.push(old && sameFields(old, agent) ? old : agent);
  }
  return out;
}

/** What identifies an item of a reply's list across reads: a pull request's number, a machine's host. */
const itemKey = (item: unknown) => {
  const value = item as { number?: unknown; host?: unknown; id?: unknown } | null;
  return value?.number ?? value?.host ?? value?.id;
};

/**
 * A new read with every part that did not change kept as the previous read's object: the reply
 * itself when nothing changed, else each pull request or machine that did not. A Refresh that
 * changes one pull request then draws that card alone.
 */
export function keptReply<T>(previous: T, next: T): T {
  if (previous === next || sameJsonValue(previous, next)) return previous;
  if (Array.isArray(previous) && Array.isArray(next)) {
    const byKey = new Map<unknown, unknown>();
    for (let i = 0; i < previous.length; i += 1) {
      const item = previous[i];
      byKey.set(itemKey(item), item);
    }
    const out: unknown[] = [];
    for (let i = 0; i < next.length; i += 1) {
      const item = next[i];
      const key = itemKey(item);
      out.push(key === undefined || !byKey.has(key) ? item : keptReply(byKey.get(key), item));
    }
    return out as T;
  }
  if (isPlain(previous) && isPlain(next)) {
    const old = previous as Record<string, unknown>;
    const fresh = next as Record<string, unknown>;
    const out: Record<string, unknown> = {};
    for (const key in fresh) {
      if (!Object.hasOwn(fresh, key)) continue;
      const value = fresh[key];
      out[key] = key in old ? keptReply(old[key], value) : value;
    }
    return out as T;
  }
  return next;
}

/** A read's reply while it shows or reads again; nothing while it failed or is unavailable. */
export const shownReply = <T>(load: { status: string; reply?: T }): T | undefined =>
  load.status === "ready" || load.status === "loading" ? load.reply : undefined;

/** A person should look: it waits on them or failed. */
export const needsYou = (agent: ChiefAgent) => agent.state === "waiting" || agent.state === "failed";

const PR_NUMBER_RE = /(?:#|pull\/|\bpr[-_ ]?)(\d{3,7})\b/i;

/** The pull request an agent works on: `#123`, `pull/123` or `pr-123` in its title, task or branch. */
export function agentPR(agent: ChiefAgent, known?: ReadonlyMap<string, number>): number | undefined {
  if (agent.branch && known?.has(agent.branch)) return known.get(agent.branch);
  let match: RegExpExecArray | null;
  if (agent.title && (match = PR_NUMBER_RE.exec(agent.title))) return Number(match[1]);
  if (agent.task && (match = PR_NUMBER_RE.exec(agent.task))) return Number(match[1]);
  if (agent.branch && (match = PR_NUMBER_RE.exec(agent.branch))) return Number(match[1]);
  if (agent.name && (match = PR_NUMBER_RE.exec(agent.name))) return Number(match[1]);
  return undefined;
}

/** Branch → pull request, from the dashboard's runs. */
export function branchPRs(prs: readonly FleetPR[] | undefined): Map<string, number> {
  const map = new Map<string, number>();
  for (const pr of prs ?? []) if (pr.branch) map.set(pr.branch, pr.number);
  return map;
}

/** The last two path components of a folder, for a row: worktrees are often `<task>/<repo>`, and
 * the repo's name alone says nothing ("work-needsyou/cmux" for ~/Projects/work-needsyou/cmux). */
export function folderName(folder: string | null | undefined): string | undefined {
  if (!folder) return undefined;
  let part2End = folder.length;
  while (part2End > 0 && folder.charCodeAt(part2End - 1) === 47) part2End -= 1;
  if (part2End === 0) return folder;
  const slash2 = folder.lastIndexOf("/", part2End - 1);
  const part2Start = slash2 + 1;
  let part1End = slash2;
  while (part1End > 0 && folder.charCodeAt(part1End - 1) === 47) part1End -= 1;
  if (part1End <= 0) {
    return part2Start === 0 && part2End === folder.length ? folder : folder.slice(part2Start, part2End);
  }
  const part1Start = folder.lastIndexOf("/", part1End - 1) + 1;
  if (part1End + 1 === part2Start) {
    return part1Start === 0 && part2End === folder.length ? folder : folder.slice(part1Start, part2End);
  }
  return `${folder.slice(part1Start, part1End)}/${folder.slice(part2Start, part2End)}`;
}

export type MachineGroup = { id: string; name?: string; agents: ChiefAgent[]; attention: number };

type AgentSearchFields = {
  title: string;
  name: string;
  task: string | null | undefined;
  folder: string | null | undefined;
  machineText: string;
  error: string | null | undefined;
  titleLower: string;
  nameLower: string;
  taskLower: string;
  folderLower: string;
  machineLower: string;
  errorLower: string;
};

const agentSearchCache = new WeakMap<ChiefAgent, AgentSearchFields>();

function agentSearchFields(agent: ChiefAgent): AgentSearchFields {
  const machineText = agent.machineName ?? agent.machine;
  const cached = agentSearchCache.get(agent);
  if (
    cached &&
    cached.title === agent.title &&
    cached.name === agent.name &&
    cached.task === agent.task &&
    cached.folder === agent.folder &&
    cached.machineText === machineText &&
    cached.error === agent.error
  ) {
    return cached;
  }
  const entry: AgentSearchFields = {
    title: agent.title,
    name: agent.name,
    task: agent.task,
    folder: agent.folder,
    machineText,
    error: agent.error,
    titleLower: agent.title.toLocaleLowerCase(),
    nameLower: agent.name.toLocaleLowerCase(),
    taskLower: agent.task ? agent.task.toLocaleLowerCase() : "",
    folderLower: agent.folder ? agent.folder.toLocaleLowerCase() : "",
    machineLower: machineText.toLocaleLowerCase(),
    errorLower: agent.error ? agent.error.toLocaleLowerCase() : "",
  };
  agentSearchCache.set(agent, entry);
  return entry;
}

function matches(agent: ChiefAgent, needle: string): boolean {
  const fields = agentSearchFields(agent);
  return (
    fields.titleLower.includes(needle) ||
    fields.nameLower.includes(needle) ||
    (fields.taskLower !== "" && fields.taskLower.includes(needle)) ||
    (fields.folderLower !== "" && fields.folderLower.includes(needle)) ||
    fields.machineLower.includes(needle) ||
    (fields.errorLower !== "" && fields.errorLower.includes(needle))
  );
}

/** Every agent by machine (this Mac first, then by name), each machine in the Lanes order. */
export function byMachine(agents: readonly ChiefAgent[], filter = ""): MachineGroup[] {
  const needle = filter.trim().toLocaleLowerCase();
  const groups = new Map<string, MachineGroup>();
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    if (needle && !matches(agent, needle)) continue;
    let group = groups.get(agent.machine);
    if (!group) {
      group = {
        id: agent.machine,
        name: agent.machineName ?? undefined,
        agents: [],
        attention: 0,
      };
      groups.set(agent.machine, group);
    }
    group.agents.push(agent);
    if (needsYou(agent)) group.attention += 1;
  }
  const list: MachineGroup[] = [];
  let collator: Intl.Collator | undefined;
  for (const group of groups.values()) {
    if (group.agents.length > 1) {
      collator ??= intl.Collator();
      const cmp = collator;
      group.agents.sort((a, b) => compareAgents(a, b, cmp));
    }
    list.push(group);
  }
  if (list.length > 1) {
    collator ??= intl.Collator();
    const cmp = collator;
    list.sort((a, b) => {
      if ((a.id === LOCAL_MACHINE) !== (b.id === LOCAL_MACHINE)) return a.id === LOCAL_MACHINE ? -1 : 1;
      return cmp.compare(a.name ?? a.id, b.name ?? b.id);
    });
  }
  return list;
}

export type StateCounts = Record<AgentState, number>;

export function stateCounts(agents: readonly ChiefAgent[]): StateCounts {
  const counts: StateCounts = { working: 0, waiting: 0, idle: 0, failed: 0 };
  for (const agent of agents) counts[agent.state] += 1;
  return counts;
}

/** A pull request card on the board or in Landing, with the agents that work on it. */
export type PRCard = LandingPR & { owners: ChiefAgent[]; ci?: string };

/** Agents by the pull request they work on. */
export function ownersByPR(agents: readonly ChiefAgent[], prs?: readonly FleetPR[]): Map<number, ChiefAgent[]> {
  const known = branchPRs(prs);
  const owners = new Map<number, ChiefAgent[]>();
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    const pr = agentPR(agent, known);
    if (pr === undefined) continue;
    const list = owners.get(pr);
    if (list) list.push(agent);
    else owners.set(pr, [agent]);
  }
  return owners;
}

export type CIKind = "red" | "green" | "running" | "queued";

/** The dashboard's CI word for a run (`failed`, `running`, ...), as one of four kinds. */
export function ciKind(status: string | undefined): CIKind | undefined {
  if (!status) return undefined;
  if (/fail|red|error/i.test(status)) return "red";
  if (/pass|success|green|done/i.test(status)) return "green";
  if (/run|progress/i.test(status)) return "running";
  if (/queue|wait|pending/i.test(status)) return "queued";
  return undefined;
}

export type LandingLanes = { open: PRCard[]; ready: PRCard[]; red: PRCard[]; merged: PRCard[] };

/**
 * The Landing view's four lanes: open, labeled `ready-to-land`, CI red (from the dashboard's runs)
 * and merged today. A red labeled PR shows under red: the label does not land it while it is red.
 */
export function landingLanes(
  landing: LandingReply | undefined,
  agents: readonly ChiefAgent[],
  fleetPRs: readonly FleetPR[] | undefined,
  startOfDay: number,
): LandingLanes {
  const owners = ownersByPR(agents, fleetPRs);
  const ci = new Map<number, string | null | undefined>();
  if (fleetPRs) {
    for (let i = 0; i < fleetPRs.length; i += 1) {
      const pr = fleetPRs[i]!;
      ci.set(pr.number, pr.status);
    }
  }
  const card = (pr: LandingPR): PRCard => ({
    ...pr,
    owners: owners.get(pr.number) ?? [],
    ci: ci.get(pr.number) ?? undefined,
  });
  const lanes: LandingLanes = { open: [], ready: [], red: [], merged: [] };
  const openPRs = landing?.open;
  if (openPRs) {
    for (let i = 0; i < openPRs.length; i += 1) {
      const pr = openPRs[i]!;
      const next = card(pr);
      if (ciKind(next.ci) === "red") lanes.red.push(next);
      else if (pr.labels.includes(READY_LABEL)) lanes.ready.push(next);
      else lanes.open.push(next);
    }
  }
  const mergedPRs = landing?.merged;
  if (mergedPRs && mergedPRs.length > 0) {
    const mergedDated: { card: PRCard; at: number }[] = [];
    for (let i = 0; i < mergedPRs.length; i += 1) {
      const pr = mergedPRs[i]!;
      if (!pr.mergedAt) continue;
      const at = Date.parse(pr.mergedAt);
      if (at >= startOfDay) mergedDated.push({ card: card(pr), at });
    }
    if (mergedDated.length > 1) mergedDated.sort((a, b) => b.at - a.at);
    for (let i = 0; i < mergedDated.length; i += 1) lanes.merged.push(mergedDated[i]!.card);
  }
  return lanes;
}

export type BoardColumns = {
  working: ChiefAgent[];
  needsYou: ChiefAgent[];
  ready: PRCard[];
  landed: PRCard[];
};

/** The Agent board: agents that work and agents that need you, then the PRs ready to land and landed today. */
export function boardColumns(agents: readonly ChiefAgent[], lanes: LandingLanes): BoardColumns {
  const working: ChiefAgent[] = [];
  const need: ChiefAgent[] = [];
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    if (agent.state === "working") working.push(agent);
    else if (needsYou(agent)) need.push(agent);
  }
  if (working.length > 1 || need.length > 1) {
    const collator = intl.Collator();
    if (working.length > 1) working.sort((a, b) => compareAgents(a, b, collator));
    if (need.length > 1) need.sort((a, b) => compareAgents(a, b, collator));
  }
  return {
    working,
    needsYou: need,
    ready: lanes.ready,
    landed: lanes.merged,
  };
}

export type TimelineKind = "spawned" | "waiting" | "failed" | "finished" | "opened" | "merged";

export type TimelineEvent = {
  id: string;
  at: number;
  kind: TimelineKind;
  /** The agent's title or the PR's title. */
  title: string;
  agent?: ChiefAgent;
  pr?: LandingPR;
  detail?: string | null;
};

/**
 * Today's events across agents, newest first, derived from what the records say happened when:
 * an agent started (`createdAt`), entered waiting, failed or idle (`since`), a pull request was
 * opened (`createdAt`) or merged (`mergedAt`). Nothing is kept between reads, so a reload shows the
 * same feed.
 */
export function timeline(
  agents: readonly ChiefAgent[],
  landing: LandingReply | undefined,
  startOfDay: number,
): TimelineEvent[] {
  const events: TimelineEvent[] = [];
  for (const agent of agents) {
    if (agent.createdAt && agent.createdAt >= startOfDay)
      events.push({
        id: `spawned:${agent.id}`,
        at: agent.createdAt,
        kind: "spawned",
        title: agent.title,
        agent,
      });
    if (agent.since && agent.since >= startOfDay && agent.state !== "working") {
      const kind: TimelineKind = agent.state === "idle" ? "finished" : agent.state;
      events.push({
        id: `${kind}:${agent.id}`,
        at: agent.since,
        kind,
        title: agent.title,
        agent,
        detail: agent.state === "failed" ? agent.error : agent.task,
      });
    }
  }
  const openPRs = landing?.open;
  if (openPRs) {
    for (let i = 0; i < openPRs.length; i += 1) {
      const pr = openPRs[i]!;
      if (!pr.createdAt) continue;
      const at = Date.parse(pr.createdAt);
      if (at >= startOfDay) {
        events.push({
          id: `opened:${pr.number}`,
          at,
          kind: "opened",
          title: pr.title,
          pr,
        });
      }
    }
  }
  const mergedPRs = landing?.merged;
  if (mergedPRs) {
    for (let i = 0; i < mergedPRs.length; i += 1) {
      const pr = mergedPRs[i]!;
      if (!pr.mergedAt) continue;
      const at = Date.parse(pr.mergedAt);
      if (at >= startOfDay) {
        events.push({
          id: `merged:${pr.number}`,
          at,
          kind: "merged",
          title: pr.title,
          pr,
        });
      }
    }
  }
  if (events.length > 1) {
    const collator = intl.Collator();
    events.sort((a, b) => b.at - a.at || collator.compare(a.id, b.id));
  }
  return events;
}

/** Agents on a fleet machine: the agent's machine name or id is the host or its first label. */
export function agentsOnHost(agents: readonly ChiefAgent[], host: string): number {
  const lowerHost = host.toLocaleLowerCase();
  const hostDot = lowerHost.indexOf(".");
  const short = hostDot < 0 ? lowerHost : lowerHost.slice(0, hostDot);
  let count = 0;
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    const name = (agent.machineName ?? agent.machine).toLocaleLowerCase();
    if (name === short) {
      count += 1;
      continue;
    }
    const dot = name.indexOf(".");
    if (dot >= 0 && name.slice(0, dot) === short) count += 1;
  }
  return count;
}

/** Load per core, 0 to 1 and over when oversubscribed; undefined without both numbers. */
export function loadPerCore(machine: FleetMachine): number | undefined {
  if (machine.load == null || !machine.ncpu) return undefined;
  return machine.load / machine.ncpu;
}

/** Fleet totals for the header tiles. */
export function fleetTotals(machines: readonly FleetMachine[]) {
  let busy = 0;
  let online = 0;
  let unreachable = 0;
  for (const machine of machines) {
    busy += machine.runnersBusy;
    online += machine.runnersOnline;
    if (machine.error) unreachable += 1;
  }
  return { busy, online, unreachable, machines: machines.length };
}

/** Local midnight of `now`. */
export function startOfDay(now: number): number {
  const day = new Date(now);
  return new Date(day.getFullYear(), day.getMonth(), day.getDate()).getTime();
}

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  if (value === null) return null;
  const t = typeof value;
  if (t !== "object" && t !== "bigint") return value;
  let current = value;
  const toJSON = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJSON === "function") current = toJSON.call(current, key);
  if (typeof current === "object" && current !== null) {
    if (current instanceof Number) return Number(current);
    if (current instanceof String) return String(current);
    if (current instanceof Boolean) return current.valueOf();
  }
  return current;
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray && (isOmittedJsonProp(a) || isOmittedJsonProp(b))) {
    return isOmittedJsonProp(a) && isOmittedJsonProp(b);
  }
  const aNullish = a === null || (typeof a === "number" && !Number.isFinite(a)) || (inArray && isOmittedJsonProp(a));
  const bNullish = b === null || (typeof b === "number" && !Number.isFinite(b)) || (inArray && isOmittedJsonProp(b));
  if (aNullish || bNullish) return aNullish && bNullish;
  if (typeof a !== "object" || typeof b !== "object") return false;
  const aIsArr = Array.isArray(a);
  if (aIsArr !== Array.isArray(b)) return false;
  if (aIsArr) {
    const arrA = a as readonly unknown[];
    const arrB = b as readonly unknown[];
    if (arrA.length !== arrB.length) return false;
    for (let i = 0; i < arrA.length; i += 1) {
      const rawA = arrA[i];
      const rawB = arrB[i];
      if (rawA === rawB && (rawA === null || (typeof rawA !== "object" && typeof rawA !== "bigint"))) continue;
      if (!sameNormalizedJsonValue(normalizeJsonValue(rawA, String(i)), normalizeJsonValue(rawB, String(i)), true)) {
        return false;
      }
    }
    return true;
  }
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.hasOwn(objA, key)) continue;
    const rawA = objA[key];
    const tA = typeof rawA;
    if (rawA === null || tA === "string" || tA === "number" || tA === "boolean") {
      aCount += 1;
      if (!Object.hasOwn(objB, key)) return false;
      const rawB = objB[key];
      if (rawA === rawB) continue;
      const vb = normalizeJsonValue(rawB, key);
      if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(rawA, vb, false)) return false;
      continue;
    }
    const va = normalizeJsonValue(rawA, key);
    if (isOmittedJsonProp(va)) continue;
    aCount += 1;
    if (!Object.hasOwn(objB, key)) return false;
    const vb = normalizeJsonValue(objB[key], key);
    if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(va, vb, false)) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (!Object.hasOwn(objB, key)) continue;
    const rawB = objB[key];
    const tB = typeof rawB;
    if (rawB === null || tB === "string" || tB === "number" || tB === "boolean") {
      bCount += 1;
    } else {
      const vb = normalizeJsonValue(rawB, key);
      if (typeof vb === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
      if (!isOmittedJsonProp(vb)) bCount += 1;
    }
  }
  return aCount === bCount;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}
