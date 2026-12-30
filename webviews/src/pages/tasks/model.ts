// The Tasks page's pure model: the confirmed mirror of the owner (written only by its snapshot and
// events), the pending intents shown on top of it, and the layouts' grouping. No I/O; bun tests.
//
// An intent stays shown until the mirror reaches the sequence its reply named (its echo events
// arrived), or until the owner refuses it, so a change never snaps back and forth.
import type {
  AgentRef,
  Category,
  Label,
  Principal,
  Priority,
  Session,
  Settings,
  Snapshot,
  Status,
  Task,
  TaskEvent,
  Scope,
} from "./types";

export interface Mirror {
  /** The owner's sequence the mirror holds. */
  seq: number;
  /** The snapshot's sequence: an event at or below it is already in the snapshot. */
  base: number;
  me?: Principal;
  settings: Settings;
  /** In workflow order (category rank, then position). */
  statuses: Status[];
  labels: Map<string, Label>;
  tasks: Map<string, Task>;
  sessions: Map<string, Session>;
}

export type IntentKind =
  | { type: "setStatus"; task: string; status: string }
  | { type: "move"; task: string; after?: string; before?: string }
  | { type: "create"; id: string; title: string; status?: string }
  | { type: "archive"; task: string }
  /** The accountable person; `person` undefined unassigns. */
  | { type: "assign"; task: string; person?: string }
  /** `session` is the client-chosen `asess_` id, so a resend replays the same session. */
  | { type: "delegate"; task: string; session: string; harness: string };

export interface Intent {
  /** The idempotency key; the echo events carry it as `tx`. */
  key: string;
  kind: IntentKind;
  /** The owner's sequence after the request (its reply); the intent leaves once the mirror has it. */
  settle?: number;
  /** The outcome is unknown (the link broke, the call timed out, or a retry lacked the person's
   * gesture): the change may or may not have applied. It is listed under Unsent changes and its row
   * is marked, until the mirror shows its result or its echo, or the person retries it (with the same
   * key) or discards it. It is not drawn over the rows, so an unsent archive or cancel never hides
   * the row it names. It is never sent again on its own: a Tasks change needs the person's gesture. */
  unsent?: true;
}

/** The intent's result is already in the mirror (it committed while its reply was lost). A move
 * cannot be told from the mirror; it waits for its echo, a retry or a discard. */
export function committedIn(mirror: Mirror, kind: IntentKind): boolean {
  if (kind.type === "create") return mirror.tasks.has(kind.id);
  if (kind.type === "delegate") return mirror.sessions.has(kind.session);
  const task = mirror.tasks.get(kind.task);
  switch (kind.type) {
    case "setStatus":
      return task?.status === kind.status;
    case "archive":
      return !task || Boolean(task.archived);
    case "assign":
      return task !== undefined && (task.assignee?.id ?? undefined) === kind.person;
    case "move":
      return false;
  }
}

export const EMPTY_MIRROR: Mirror = {
  seq: 0,
  base: 0,
  settings: { key_prefix: "CMX" },
  statuses: [],
  labels: new Map(),
  tasks: new Map(),
  sessions: new Map(),
};

export function categoryRank(category: Category | undefined): number {
  switch (category) {
    case "triage":
      return 0;
    case "backlog":
      return 1;
    case "unstarted":
      return 2;
    case "started":
      return 3;
    default:
      return 4;
  }
}

export function isOpen(category: Category | undefined): boolean {
  return categoryRank(category) < 4;
}

export function priorityRank(priority: Priority | undefined): number {
  switch (priority) {
    case "urgent":
      return 0;
    case "high":
      return 1;
    case "medium":
      return 2;
    case "low":
      return 3;
    default:
      return 4;
  }
}

export function isTerminal(status: Session["status"]): boolean {
  return status === "done" || status === "failed" || status === "canceled";
}

/** `usr_…` or `agt_…`. */
export function stableId(principal: Principal | null | undefined): string {
  return principal?.id ?? principal?.principal ?? "";
}

/** The part after the id prefix (`usr_lawrence` is `lawrence`). */
export function shortName(id: string): string {
  const at = id.indexOf("_");
  return at >= 0 ? id.slice(at + 1) : id;
}

function sortStatuses(statuses: Iterable<Status>): Status[] {
  return [...statuses].sort((a, b) => categoryRank(a.category) - categoryRank(b.category) || a.position - b.position);
}

const statusCategoryCache = new WeakMap<readonly Status[], Map<string, Category>>();

function statusCategoryIndex(statuses: readonly Status[]): Map<string, Category> | undefined {
  if (statuses.length <= 4) return undefined;
  let index = statusCategoryCache.get(statuses);
  if (!index) {
    index = new Map<string, Category>();
    for (let i = 0; i < statuses.length; i += 1) {
      const status = statuses[i]!;
      if (!index.has(status.id)) index.set(status.id, status.category);
    }
    statusCategoryCache.set(statuses, index);
  }
  return index;
}

function statusCategoryFor(
  statuses: readonly Status[],
  statusId: string,
  index: Map<string, Category> | undefined,
): Category | undefined {
  if (index) return index.get(statusId);
  for (let i = 0; i < statuses.length; i += 1) {
    const candidate = statuses[i]!;
    if (candidate.id === statusId) return candidate.category;
  }
  return undefined;
}

/** A task as the mirror keeps it: its key and category filled from the settings and its status. */
function normalize(
  task: Task,
  mirror: Pick<Mirror, "settings" | "statuses">,
  index: Map<string, Category> | undefined = statusCategoryIndex(mirror.statuses),
): Task {
  const category = statusCategoryFor(mirror.statuses, task.status, index) ?? task.category ?? "backlog";
  return {
    ...task,
    key: `${mirror.settings.key_prefix}-${task.number}`,
    category,
  };
}

/** `normalize` again after a status or settings change, keeping the task's object when its key and
 * category come out the same: a list row takes its task as a prop, so a change to one status
 * re-renders the rows of the tasks it touches, not every row. */
function renormalize(
  tasks: ReadonlyMap<string, Task>,
  mirror: Pick<Mirror, "settings" | "statuses">,
  recomputeKeys = true,
): Map<string, Task> {
  const prefix = mirror.settings.key_prefix;
  const statuses = mirror.statuses;
  const index = statusCategoryIndex(statuses);
  let out: Map<string, Task> | undefined;
  for (const [id, task] of tasks) {
    const category = statusCategoryFor(statuses, task.status, index) ?? task.category ?? "backlog";
    const key = recomputeKeys || !task.key ? `${prefix}-${task.number}` : task.key;
    if (key !== task.key || category !== task.category) {
      out ??= new Map(tasks);
      out.set(id, { ...task, key, category });
    }
  }
  return out ?? (tasks as Map<string, Task>);
}

export function fromSnapshot(snapshot: Snapshot): Mirror {
  const seq = Number(snapshot.seq);
  const statuses = sortStatuses(snapshot.statuses);
  const base = { settings: snapshot.settings, statuses };
  const statusIndex = statusCategoryIndex(statuses);
  const labels = new Map<string, Label>();
  for (let i = 0; i < snapshot.labels.length; i += 1) {
    const label = snapshot.labels[i]!;
    if (!label.archived) labels.set(label.id, label);
  }
  const tasks = new Map<string, Task>();
  for (let i = 0; i < snapshot.tasks.length; i += 1) {
    const task = snapshot.tasks[i]!;
    tasks.set(task.id, normalize(task, base, statusIndex));
  }
  const sessions = new Map<string, Session>();
  for (let i = 0; i < snapshot.sessions.length; i += 1) {
    const session = snapshot.sessions[i]!;
    sessions.set(session.id, session);
  }
  return {
    seq,
    base: seq,
    me: snapshot.me,
    settings: snapshot.settings,
    statuses,
    labels,
    tasks,
    sessions,
  };
}

/** The mirror after one owner event (a new object; the old one is unchanged). */
export function applyEvent(mirror: Mirror, event: TaskEvent): Mirror {
  const seq = Number(event.seq);
  if (seq <= mirror.base) return mirror;
  const next: Mirror = { ...mirror, seq: Math.max(mirror.seq, seq) };
  const change = event.change;
  if (change.type === "remove") {
    if (change.entity === "status") {
      const filtered: Status[] = [];
      for (let i = 0; i < mirror.statuses.length; i += 1) {
        const status = mirror.statuses[i]!;
        if (status.id !== change.id) filtered.push(status);
      }
      next.statuses = filtered;
    }
    return next;
  }
  const value = change.value;
  switch (value.entity) {
    case "task": {
      const { entity: _entity, ...task } = value;
      next.tasks = new Map(mirror.tasks).set(task.id, normalize(task, mirror));
      break;
    }
    case "status": {
      const { entity: _entity, ...status } = value;
      const updatedStatuses: Status[] = [];
      for (let i = 0; i < mirror.statuses.length; i += 1) {
        const existing = mirror.statuses[i]!;
        if (existing.id !== status.id) updatedStatuses.push(existing);
      }
      updatedStatuses.push(status);
      updatedStatuses.sort((a, b) => categoryRank(a.category) - categoryRank(b.category) || a.position - b.position);
      next.statuses = updatedStatuses;
      // A status's category change reaches the tasks in it.
      next.tasks = renormalize(mirror.tasks, next, false);
      break;
    }
    case "label": {
      const { entity: _entity, ...label } = value;
      next.labels = new Map(mirror.labels);
      if (label.archived) next.labels.delete(label.id);
      else next.labels.set(label.id, label);
      break;
    }
    case "session": {
      const { entity: _entity, ...session } = value;
      next.sessions = new Map(mirror.sessions).set(session.id, session);
      break;
    }
    case "settings": {
      const { entity: _entity, ...settings } = value;
      next.settings = settings;
      // A new key prefix reaches every task's key.
      if (settings.key_prefix !== mirror.settings.key_prefix) {
        next.tasks = renormalize(mirror.tasks, next);
      }
      break;
    }
    default:
      break;
  }
  return next;
}

/** The op and params an intent sends (cmux-tasks-core ops; `cmux.tasks.<verb>` is `task.<verb>`). */
export function intentWire(kind: IntentKind): { verb: string; params: Record<string, unknown> } {
  switch (kind.type) {
    case "setStatus":
      return { verb: "update", params: { task: kind.task, status: kind.status } };
    case "move": {
      const params: Record<string, unknown> = { task: kind.task };
      if (kind.after) params.after = kind.after;
      if (kind.before) params.before = kind.before;
      return { verb: "move", params };
    }
    case "create": {
      const params: Record<string, unknown> = { id: kind.id, title: kind.title };
      if (kind.status) params.status = kind.status;
      return { verb: "create", params };
    }
    case "archive":
      return { verb: "archive", params: { task: kind.task } };
    case "assign":
      return {
        verb: "update",
        params: kind.person ? { task: kind.task, assignee: kind.person } : { task: kind.task, unassign: true },
      };
    case "delegate":
      // `agent_session`, not `session`: the page router takes `session` as the host selector.
      return { verb: "delegate", params: { task: kind.task, agent_session: kind.session, harness: kind.harness } };
  }
}

export function intentTask(kind: IntentKind): string {
  return kind.type === "create" ? kind.id : kind.task;
}

function byOrder(a: Task, b: Task): number {
  return a.sort_key < b.sort_key ? -1 : a.sort_key > b.sort_key ? 1 : a.number - b.number;
}

/**
 * The live tasks the page shows, in manual order: the mirror with every pending intent applied the
 * way the owner will (its echo then confirms or corrects the row).
 */
export function visibleTasks(mirror: Mirror, pending: readonly Intent[]): Task[] {
  let tasks: Map<string, Task> | undefined;
  let moves: Extract<IntentKind, { type: "move" }>[] | undefined;
  // Each pending create takes the next number in turn (the owner does not echo `next_number`).
  let nextNumber = -1;
  let statusIndex: Map<string, Category> | undefined;
  let statusIndexLoaded = false;
  for (let i = 0; i < pending.length; i += 1) {
    const { kind, unsent } = pending[i]!;
    // An unsent change is not drawn: its row keeps its confirmed state and place (an unsent archive
    // or cancel would hide it), and the Unsent changes strip lists it. An unsent create's text is
    // back in the New Task field.
    if (unsent) continue;
    if (kind.type === "move") {
      if (moves) moves.push(kind);
      else moves = [kind];
      continue;
    }
    tasks ??= new Map(mirror.tasks);
    if (kind.type === "create") {
      if (tasks.has(kind.id)) continue;
      if (nextNumber < 0) nextNumber = Math.max(mirror.settings.next_number ?? 0, maxNumber(tasks) + 1);
      if (!statusIndexLoaded) {
        statusIndex = statusCategoryIndex(mirror.statuses);
        statusIndexLoaded = true;
      }
      const status = kind.status ?? mirror.settings.default_status ?? firstStatus(mirror)?.id ?? "";
      const number = nextNumber++;
      tasks.set(
        kind.id,
        normalize(
          { id: kind.id, number, title: kind.title, status, sort_key: "￿", updated_at: Date.now() },
          mirror,
          statusIndex,
        ),
      );
      continue;
    }
    const task = tasks.get(kind.task);
    if (!task) continue;
    switch (kind.type) {
      case "setStatus":
        if (!statusIndexLoaded) {
          statusIndex = statusCategoryIndex(mirror.statuses);
          statusIndexLoaded = true;
        }
        tasks.set(task.id, normalize({ ...task, status: kind.status }, mirror, statusIndex));
        break;
      case "archive":
        tasks.set(task.id, { ...task, archived: true });
        break;
      case "assign":
        tasks.set(task.id, { ...task, assignee: kind.person ? { kind: "user", id: kind.person } : null });
        break;
      case "delegate": {
        const me = stableId(mirror.me);
        const agent: AgentRef = {
          principal: `agt_${kind.harness}-${shortName(me)}`,
          harness: kind.harness,
          on_behalf_of: me,
        };
        tasks.set(task.id, { ...task, delegate: agent, assignee: task.assignee ?? mirror.me ?? null });
        break;
      }
    }
  }
  const source = tasks ?? mirror.tasks;
  const order: Task[] = [];
  let prev: Task | undefined;
  let sorted = true;
  for (const task of source.values()) {
    if (task.archived || task.deleted) continue;
    if (sorted && prev !== undefined && byOrder(prev, task) > 0) sorted = false;
    prev = task;
    order.push(task);
  }
  if (!sorted && order.length > 1) order.sort(byOrder);
  if (!moves || moves.length === 0 || order.length === 0) return order;
  type Node = { task: Task; prev: Node | null; next: Node | null };
  const byId = new Map<string, Node>();
  let head: Node | null = null;
  let tail: Node | null = null;
  for (const task of order) {
    const node: Node = { task, prev: tail, next: null };
    if (tail) tail.next = node;
    else head = node;
    tail = node;
    byId.set(task.id, node);
  }
  for (const move of moves) {
    const moving = byId.get(move.task);
    if (!moving) continue;
    // Unlink moving first so self-referential after/before targets behave like filtering it out.
    if (moving.prev) moving.prev.next = moving.next;
    else head = moving.next;
    if (moving.next) moving.next.prev = moving.prev;
    else tail = moving.prev;
    moving.prev = null;
    moving.next = null;

    const afterNode = move.after && move.after !== move.task ? byId.get(move.after) : undefined;
    const beforeNode = !afterNode && move.before && move.before !== move.task ? byId.get(move.before) : undefined;
    if (afterNode) {
      moving.prev = afterNode;
      moving.next = afterNode.next;
      if (afterNode.next) afterNode.next.prev = moving;
      else tail = moving;
      afterNode.next = moving;
    } else if (beforeNode) {
      moving.next = beforeNode;
      moving.prev = beforeNode.prev;
      if (beforeNode.prev) beforeNode.prev.next = moving;
      else head = moving;
      beforeNode.prev = moving;
    } else {
      moving.prev = tail;
      if (tail) tail.next = moving;
      else head = moving;
      tail = moving;
    }
  }
  const reordered: Task[] = [];
  for (let node = head; node; node = node.next) reordered.push(node.task);
  return reordered;
}

function maxNumber(tasks: Map<string, Task>): number {
  let max = 0;
  for (const task of tasks.values()) max = Math.max(max, task.number);
  return max;
}

function firstStatus(mirror: Mirror): Status | undefined {
  const statuses = mirror.statuses;
  for (let i = 0; i < statuses.length; i += 1) {
    const status = statuses[i]!;
    if (status.category === "backlog") return status;
  }
  return statuses[0];
}

/** `tasks` narrowed by the scope (My Tasks: the local person is accountable). */
export function scoped(tasks: readonly Task[], scope: Scope, me: Principal | undefined): Task[] {
  if (scope === "all") return tasks.slice();
  const id = stableId(me);
  if (!id) return [];
  const out: Task[] = [];
  for (let i = 0; i < tasks.length; i += 1) {
    const task = tasks[i]!;
    if (stableId(task.assignee) === id) out.push(task);
  }
  return out;
}

export interface StatusGroup {
  status: Status;
  tasks: Task[];
}

/** One group per status in workflow order, canceled left out (list sections, board columns). */
export function statusGroups(statuses: readonly Status[], tasks: readonly Task[]): StatusGroup[] {
  const byStatus = new Map<string, Task[]>();
  for (let i = 0; i < tasks.length; i += 1) {
    const task = tasks[i]!;
    const rows = byStatus.get(task.status);
    if (rows) rows.push(task);
    else byStatus.set(task.status, [task]);
  }
  const groups: StatusGroup[] = [];
  for (let i = 0; i < statuses.length; i += 1) {
    const status = statuses[i]!;
    if (status.category !== "canceled") groups.push({ status, tasks: byStatus.get(status.id) ?? [] });
  }
  return groups;
}

export type InboxGroupId = "needsInput" | "review" | "failed" | "mine" | "rest";

export interface InboxGroup {
  id: InboxGroupId;
  tasks: Task[];
}

function compareInboxTasks(a: Task, b: Task): number {
  return priorityRank(a.priority) - priorityRank(b.priority) || (b.updated_at ?? 0) - (a.updated_at ?? 0);
}

/** Attention first: every visible open task lands in exactly one group, by priority then recency. */
export function inboxGroups(tasks: readonly Task[], me: Principal | undefined): InboxGroup[] {
  const needsInput: Task[] = [];
  const review: Task[] = [];
  const failed: Task[] = [];
  const mineTasks: Task[] = [];
  const rest: Task[] = [];
  const mine = stableId(me);
  for (let i = 0; i < tasks.length; i += 1) {
    const task = tasks[i]!;
    if (!isOpen(task.category)) continue;
    switch (task.attention) {
      case "needs_input":
        needsInput.push(task);
        break;
      case "review":
        review.push(task);
        break;
      case "failed":
        failed.push(task);
        break;
      default:
        if (mine && stableId(task.assignee) === mine) mineTasks.push(task);
        else rest.push(task);
    }
  }
  if (needsInput.length > 1) needsInput.sort(compareInboxTasks);
  if (review.length > 1) review.sort(compareInboxTasks);
  if (failed.length > 1) failed.sort(compareInboxTasks);
  if (mineTasks.length > 1) mineTasks.sort(compareInboxTasks);
  if (rest.length > 1) rest.sort(compareInboxTasks);
  return [
    { id: "needsInput", tasks: needsInput },
    { id: "review", tasks: review },
    { id: "failed", tasks: failed },
    { id: "mine", tasks: mineTasks },
    { id: "rest", tasks: rest },
  ];
}

/** Whether `candidate` beats `current`: live with lowest id, else terminal with highest id. */
function isBetterSession(current: Session, candidate: Session): boolean {
  const curLive = !isTerminal(current.status);
  const candLive = !isTerminal(candidate.status);
  if (candLive !== curLive) return candLive;
  return candLive ? candidate.id < current.id : candidate.id >= current.id;
}

/** The task's active agent session, else its most recent one. */
export function sessionFor(mirror: Mirror, task: string): Session | undefined {
  let best: Session | undefined;
  for (const session of mirror.sessions.values()) {
    if (session.task !== task) continue;
    if (!best || isBetterSession(best, session)) best = session;
  }
  return best;
}

/** `sessionFor` for every task at once, in one pass over the sessions: a list draws each row's
 * session from it instead of every row scanning all sessions. */
export function sessionsByTask(sessions: ReadonlyMap<string, Session>): Map<string, Session> {
  const out = new Map<string, Session>();
  for (const session of sessions.values()) {
    const existing = out.get(session.task);
    if (!existing || isBetterSession(existing, session)) out.set(session.task, session);
  }
  return out;
}

/** Agents cmux launches (the Assignee control's agents when the mirror names none). */
export const DEFAULT_AGENTS = ["claude", "codex", "opencode"];
const DEFAULT_AGENT_SET = new Set(DEFAULT_AGENTS);

export interface AssigneeChoices {
  /** The local person first, then everyone the mirror names, by id. */
  people: string[];
  /** The known agents, then any the mirror names. */
  agents: string[];
}

/** People and agents for the Assignee control (decision T3). There is no team directory yet. */
export function assigneeChoices(mirror: Mirror, tasks: readonly Task[]): AssigneeChoices {
  const me = stableId(mirror.me);
  const others = new Set<string>();
  let extraAgents: Set<string> | undefined;
  for (let i = 0; i < tasks.length; i += 1) {
    const task = tasks[i]!;
    if (task.assignee?.kind === "user" && task.assignee.id) others.add(task.assignee.id);
    if (task.delegate) {
      others.add(task.delegate.on_behalf_of);
      if (!DEFAULT_AGENT_SET.has(task.delegate.harness)) {
        extraAgents ??= new Set<string>();
        extraAgents.add(task.delegate.harness);
      }
    }
  }
  for (const session of mirror.sessions.values()) {
    others.add(session.agent.on_behalf_of);
    if (!DEFAULT_AGENT_SET.has(session.agent.harness)) {
      extraAgents ??= new Set<string>();
      extraAgents.add(session.agent.harness);
    }
  }
  others.delete(me);
  others.delete("");
  const agents = DEFAULT_AGENTS.slice();
  if (extraAgents && extraAgents.size > 0) {
    const sorted = Array.from(extraAgents).sort();
    for (let i = 0; i < sorted.length; i += 1) agents.push(sorted[i]!);
  }
  const sortedOthers = Array.from(others).sort();
  const people = me ? [me, ...sortedOthers] : sortedOthers;
  return { people, agents };
}

export type AssigneeChoice = { type: "person"; id: string } | { type: "agent"; harness: string } | { type: "nobody" };

/** Whether the task has `choice` now (menu check marks). Only the local person's agent counts. */
export function isCurrentChoice(mirror: Pick<Mirror, "me">, task: Task, choice: AssigneeChoice): boolean {
  switch (choice.type) {
    case "person":
      return stableId(task.assignee) === choice.id;
    case "nobody":
      return !task.assignee;
    case "agent": {
      const me = stableId(mirror.me);
      return !!task.delegate && task.delegate.harness === choice.harness && (!me || task.delegate.on_behalf_of === me);
    }
  }
}

/** The intent that picks `choice` for `task`, or undefined when the task already has it. */
export function choiceIntent(
  mirror: Mirror,
  task: Task,
  choice: AssigneeChoice,
  newSession: () => string,
): IntentKind | undefined {
  switch (choice.type) {
    case "person":
      return stableId(task.assignee) === choice.id ? undefined : { type: "assign", task: task.id, person: choice.id };
    case "nobody":
      return task.assignee ? { type: "assign", task: task.id } : undefined;
    case "agent": {
      const me = stableId(mirror.me);
      // One working session per agent and task (owner invariant 10).
      for (const session of mirror.sessions.values()) {
        if (
          session.task === task.id &&
          session.agent.harness === choice.harness &&
          (!me || session.agent.on_behalf_of === me) &&
          !isTerminal(session.status)
        ) {
          return undefined;
        }
      }
      return { type: "delegate", task: task.id, session: newSession(), harness: choice.harness };
    }
  }
}

// l10n-allow: product names.
const AGENT_NAMES: Readonly<Record<string, string>> = {
  claude: "Claude",
  codex: "Codex",
  opencode: "OpenCode",
  pi: "Pi",
};

/** Product names stay in English (as the agent marks do). */
export function agentName(harness: string): string {
  return Object.hasOwn(AGENT_NAMES, harness) ? AGENT_NAMES[harness]! : harness;
}

/** The first task the inbox selects when nothing is selected. */
export function firstInboxTask(groups: readonly InboxGroup[]): Task | undefined {
  for (const group of groups) if (group.tasks.length) return group.tasks[0];
  return undefined;
}
