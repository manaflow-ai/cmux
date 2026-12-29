export type ActivityStatus = "active" | "idle" | "paused" | { ended: string };
export type ActivityConnection = "connected" | "not_started" | "not_set_up" | "unreachable";
export type ActivityFrame = {
  blob: string;
  width: number;
  height: number;
  expired?: boolean;
};
export type ActivityEvent = {
  seq: number;
  time: number;
  kind: string;
  tool?: string;
  target?: string;
  ok: boolean;
  errorCode?: string;
  durationMs?: number;
  redactedTextLength?: number;
  beforeFrame?: ActivityFrame;
  afterFrame?: ActivityFrame;
  clickPoint?: { x: number; y: number };
};
export type ActivitySession = {
  id: string;
  machine: string;
  machineName: string;
  label: string;
  agentKind: string;
  agentName: string;
  attribution: string;
  workspaceTitle?: string;
  terminalTitle?: string;
  colorHex: string;
  targetApps: string[];
  status: ActivityStatus;
  startedAt: number;
  lastActionAt: number;
  endedAt?: number;
  acts: number;
  observes: number;
  errors: number;
  foregroundOnly: boolean;
};
export type ActivityGroup = {
  id: string;
  name: string;
  connection: ActivityConnection;
  sessions: ActivitySession[];
};
export type ActivityState = {
  sessionsByMachine: Record<string, ActivitySession[]>;
  machineNames: Record<string, string>;
  connections: Record<string, ActivityConnection>;
  eventsBySession: Record<string, ActivityEvent[]>;
  selectedSessionID?: string;
  scrubSeq?: number;
  /** The frame viewer is open over the timeline or grid (this page only; the host never sends it). */
  viewing?: boolean;
  /** The viewer fills the page (Full Screen; this page only, the host never sends it). */
  fullFrame?: boolean;
  filter: string;
  watching: string[];
  lastOperationError?: string;
  layout: "split" | "timeline" | "grid";
  strings: {
    title: string;
    filter: string;
    emptyTitle: string;
    emptyDetail: string;
    noFrame: string;
    active: string;
    idle: string;
    paused: string;
    live: string;
    stop: string;
    pause: string;
    resume: string;
    watch: string;
    unwatch: string;
    thisMac: string;
    layout: string;
    layoutSplit: string;
    layoutTimeline: string;
    layoutGrid: string;
    notStarted: string;
    notSetUp: string;
    unreachable: string;
    noFrames: string;
    /** "%1$lld of %2$lld": the viewer's position (positionText). */
    position: string;
    previous: string;
    next: string;
    close: string;
    fullScreen: string;
    exitFullScreen: string;
    stepClick: string;
    stepType: string;
    stepKeys: string;
    stepOpenApp: string;
    stepReadWindow: string;
    stepListWindows: string;
    stepScroll: string;
    stepDrag: string;
    stepScreenshot: string;
  };
};

/** The size of a frame the page asks the host for: the filmstrip's thumbnails, the viewer's full frame
 * (the host answers with the thumbnail when the session keeps no full frames). */
export type ActivityFrameSize = "thumb" | "full";

/** The words for a machine's connection; nothing while it is connected. */
export function connectionText(connection: ActivityConnection, strings: ActivityState["strings"]): string | undefined {
  if (connection === "not_started") return strings.notStarted;
  if (connection === "not_set_up") return strings.notSetUp;
  if (connection === "unreachable") return strings.unreachable;
  return undefined;
}

export const isLive = (status: ActivityStatus) => typeof status === "string";
export const displayFrame = (event: ActivityEvent) => event.afterFrame ?? event.beforeFrame;

export function normalizeFilter(filter: string): string {
  return filter.trim().toLocaleLowerCase();
}

const lowerFieldsCache = new WeakMap<ActivitySession, readonly string[]>();

function lowerSearchFields(session: ActivitySession): readonly string[] {
  let fields = lowerFieldsCache.get(session);
  if (!fields) {
    const out: string[] = [
      session.label.toLocaleLowerCase(),
      session.agentName.toLocaleLowerCase(),
      session.agentKind.toLocaleLowerCase(),
      session.workspaceTitle ? session.workspaceTitle.toLocaleLowerCase() : "",
      session.terminalTitle ? session.terminalTitle.toLocaleLowerCase() : "",
      session.machineName.toLocaleLowerCase(),
    ];
    for (let i = 0; i < session.targetApps.length; i += 1) {
      out.push(session.targetApps[i]!.toLocaleLowerCase());
    }
    fields = out;
    lowerFieldsCache.set(session, fields);
  }
  return fields;
}

function matchesNeedle(session: ActivitySession, needle: string): boolean {
  if (!needle) return true;
  const fields = lowerSearchFields(session);
  for (let i = 0; i < fields.length; i += 1) {
    if (fields[i]!.includes(needle)) return true;
  }
  return false;
}

export function matches(session: ActivitySession, filter: string): boolean {
  return matchesNeedle(session, normalizeFilter(filter));
}

export function listOrder(a: ActivitySession, b: ActivitySession): number {
  if (isLive(a.status) !== isLive(b.status)) return isLive(a.status) ? -1 : 1;
  if (a.lastActionAt !== b.lastActionAt) return b.lastActionAt - a.lastActionAt;
  return a.id.localeCompare(b.id);
}

const EMPTY_SESSIONS: readonly ActivitySession[] = [];
const sortedSessionsCache = new WeakMap<readonly ActivitySession[], readonly ActivitySession[]>();

function sortedMachineSessions(list: readonly ActivitySession[] | undefined): readonly ActivitySession[] {
  if (!list || list.length === 0) return EMPTY_SESSIONS;
  let sorted = sortedSessionsCache.get(list);
  if (!sorted) {
    sorted = list.length <= 1 ? list : list.slice().sort(listOrder);
    sortedSessionsCache.set(list, sorted);
  }
  return sorted;
}

let lastGroups:
  | {
      sessionsByMachine: ActivityState["sessionsByMachine"];
      machineNames: ActivityState["machineNames"];
      connections: ActivityState["connections"];
      filter: string;
      thisMac: string;
      result: ActivityGroup[];
    }
  | undefined;

/** The grouped, filtered, ordered session list. One render asks for it from several places (the
 * follow subscription, then the layout), and a frame event changes none of its inputs, so the last
 * projection is reused while the inputs are the same values. Callers treat the result as read-only. */
export function groups(state: ActivityState): ActivityGroup[] {
  if (
    lastGroups &&
    lastGroups.sessionsByMachine === state.sessionsByMachine &&
    lastGroups.machineNames === state.machineNames &&
    lastGroups.connections === state.connections &&
    lastGroups.filter === state.filter &&
    lastGroups.thisMac === state.strings.thisMac
  ) {
    return lastGroups.result;
  }
  const result = projectGroups(state);
  lastGroups = {
    sessionsByMachine: state.sessionsByMachine,
    machineNames: state.machineNames,
    connections: state.connections,
    filter: state.filter,
    thisMac: state.strings.thisMac,
    result,
  };
  return result;
}

function projectGroups(state: ActivityState): ActivityGroup[] {
  const needle = normalizeFilter(state.filter);
  const machineIds: string[] = [];
  for (const id in state.sessionsByMachine) machineIds.push(id);
  for (const id in state.connections) {
    if (!(id in state.sessionsByMachine)) machineIds.push(id);
  }
  if (machineIds.length > 1) {
    machineIds.sort((a, b) => {
      if ((a === "local") !== (b === "local")) return a === "local" ? -1 : 1;
      return (state.machineNames[a] ?? a).localeCompare(state.machineNames[b] ?? b);
    });
  }
  const out: ActivityGroup[] = [];
  for (let i = 0; i < machineIds.length; i += 1) {
    const id = machineIds[i]!;
    const sorted = sortedMachineSessions(state.sessionsByMachine[id]);
    let sessions: ActivitySession[];
    if (needle === "") {
      sessions = sorted.slice();
    } else {
      sessions = [];
      for (let j = 0; j < sorted.length; j += 1) {
        const s = sorted[j]!;
        if (matchesNeedle(s, needle)) sessions.push(s);
      }
    }
    out.push({
      id,
      name: state.machineNames[id] ?? (id === "local" ? state.strings.thisMac : id),
      connection: state.connections[id] ?? "connected",
      sessions,
    });
  }
  return out;
}

const sessionIndexCache = new WeakMap<ActivityState["sessionsByMachine"], Map<string, ActivitySession>>();

function sessionIndex(sessionsByMachine: ActivityState["sessionsByMachine"]): Map<string, ActivitySession> {
  let index = sessionIndexCache.get(sessionsByMachine);
  if (!index) {
    index = new Map();
    for (const machine in sessionsByMachine) {
      const list = sessionsByMachine[machine];
      if (!list) continue;
      for (let i = 0; i < list.length; i += 1) {
        const session = list[i]!;
        if (!index.has(session.id)) index.set(session.id, session);
      }
    }
    sessionIndexCache.set(sessionsByMachine, index);
  }
  return index;
}

/** The currently selected session, O(1) via a WeakMap index keyed by `sessionsByMachine`. */
export function selectedSession(state: ActivityState): ActivitySession | undefined {
  if (state.selectedSessionID === undefined) return undefined;
  return sessionIndex(state.sessionsByMachine).get(state.selectedSessionID);
}

export function selectedEvents(state: ActivityState): ActivityEvent[] {
  return state.selectedSessionID ? (state.eventsBySession[state.selectedSessionID] ?? []) : [];
}
/** The index of the first event with `seq >= seq` (`events.length` when none is). A session's events are
 * seq-ascending (the `events` reducer appends only seqs past the last, sorted), so this is a binary search:
 * O(log n) per scrub step, where `findIndex` walked the whole session (TanStack Virtual's
 * findNearestBinarySearch over measured offsets is the same move). */
export function seqLowerBound(events: readonly ActivityEvent[], seq: number): number {
  let low = 0;
  let high = events.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (events[middle]!.seq < seq) low = middle + 1;
    else high = middle;
  }
  return low;
}
/** The index of the event whose seq is `seq`, -1 when none is. */
export function seqIndex(events: readonly ActivityEvent[], seq: number): number {
  const index = seqLowerBound(events, seq);
  return events[index]?.seq === seq ? index : -1;
}
export function currentEvent(state: ActivityState): ActivityEvent | undefined {
  const events = selectedEvents(state);
  if (state.scrubSeq === undefined) return events.at(-1);
  return events[seqIndex(events, state.scrubSeq)] ?? events.at(-1);
}
const frameEventsCache = new WeakMap<readonly ActivityEvent[], ActivityEvent[]>();

/** Every event that kept a screenshot, oldest first: the frames the viewer steps through.
 * Cached by `events` array identity (immutable per append) so scrubbing is O(1) instead of O(n). */
export function frameEvents(events: readonly ActivityEvent[]): ActivityEvent[] {
  let cached = frameEventsCache.get(events);
  if (!cached) {
    cached = events.filter((event) => displayFrame(event) !== undefined);
    frameEventsCache.set(events, cached);
  }
  return cached;
}

/** The newest event carrying a displayable screenshot, without allocating a filtered frames array. */
export function latestFrameEvent(events: readonly ActivityEvent[]): ActivityEvent | undefined {
  const cached = frameEventsCache.get(events);
  if (cached) return cached.length > 0 ? cached[cached.length - 1] : undefined;
  for (let i = events.length - 1; i >= 0; i -= 1) {
    const event = events[i]!;
    if (displayFrame(event) !== undefined) return event;
  }
  return undefined;
}

/** Index of the latest frame with `frame.seq <= seq`, or -1 when none exists. */
function latestFrameAtOrBefore(frames: readonly ActivityEvent[], seq: number): number {
  if (frames.length === 0) return -1;
  const at = seqLowerBound(frames, seq);
  if (frames[at]?.seq === seq) return at;
  return at - 1;
}

export function currentFrameEvent(state: ActivityState): ActivityEvent | undefined {
  const events = selectedEvents(state);
  const frames = frameEvents(events);
  if (frames.length === 0) return undefined;
  const current = currentEvent(state);
  if (!current) return undefined;
  const index = latestFrameAtOrBefore(frames, current.seq);
  return index >= 0 ? frames[index] : undefined;
}

/** The viewer's position among the selected session's frames (0 when it has frames but the scrubber is
 * before the first), or -1 when it has none. */
export function frameIndex(state: ActivityState): number {
  const events = selectedEvents(state);
  const frames = frameEvents(events);
  if (frames.length === 0) return -1;
  const current = currentEvent(state);
  if (!current) return 0;
  return Math.max(0, latestFrameAtOrBefore(frames, current.seq));
}

/** Moves the viewer `delta` frames (clamped to the first and last); ±Infinity goes to either end. */
export function stepFrame(state: ActivityState, delta: number): ActivityState {
  const frames = frameEvents(selectedEvents(state));
  const index = frameIndex(state);
  if (index < 0) return state;
  const target = Math.min(Math.max(index + delta, 0), frames.length - 1);
  if (target === index) return state;
  return reduceActivity(state, { type: "scrub", seq: frames[target]!.seq });
}

const RE_CLICK = /click/;
const RE_DRAG = /drag/;
const RE_TYPE = /^(type|set_value|type_text)/;
const RE_KEYS = /^(press_key|hotkey|key)/;
const RE_OPEN_APP = /^(launch_app|open_app|activate_app|open)/;
const RE_READ_WINDOW = /^(get_window_state|get_app_state|get_accessibility_tree)/;
const RE_LIST_WINDOWS = /^list_(windows|apps)/;
const RE_SCROLL = /scroll/;
const RE_SCREENSHOT = /^(screenshot|get_desktop_state|zoom)/;
const RE_UNDERSCORE = /_/g;

/** The step that made a frame, by the tool the agent called; an unknown tool is its own name. */
export function stepLabel(event: ActivityEvent, strings: ActivityState["strings"]): string {
  const tool = event.tool;
  if (tool) {
    if (RE_CLICK.test(tool)) return strings.stepClick;
    if (RE_DRAG.test(tool)) return strings.stepDrag;
    if (RE_TYPE.test(tool)) return strings.stepType;
    if (RE_KEYS.test(tool)) return strings.stepKeys;
    if (RE_OPEN_APP.test(tool)) return strings.stepOpenApp;
    if (RE_READ_WINDOW.test(tool)) return strings.stepReadWindow;
    if (RE_LIST_WINDOWS.test(tool)) return strings.stepListWindows;
    if (RE_SCROLL.test(tool)) return strings.stepScroll;
    if (RE_SCREENSHOT.test(tool)) return strings.stepScreenshot;
  }
  const name = (tool || event.kind).replace(RE_UNDERSCORE, " ");
  return name.charAt(0).toLocaleUpperCase() + name.slice(1);
}

/** "4 of 12" from the localized "%1$lld of %2$lld" (1-based). */
export function positionText(index: number, count: number, strings: ActivityState["strings"]): string {
  return strings.position.replace(/%1\$(lld|d|@)/, String(index + 1)).replace(/%2\$(lld|d|@)/, String(count));
}

/** The frames the viewer keeps loaded at `index`: that one and its neighbours, by blob (a repeated
 * screenshot is one image). Everything else is dropped, so memory stays three frames however long the
 * session is. */
export function frameWindow(frames: readonly ActivityEvent[], index: number, radius = 1): ActivityFrame[] {
  const kept = new Map<string, ActivityFrame>();
  for (let at = index - radius; at <= index + radius; at += 1) {
    const frame = frames[at] && displayFrame(frames[at]!);
    if (frame && !frame.expired) kept.set(frame.blob, frame);
  }
  return [...kept.values()];
}

export function step(state: ActivityState, delta: number, framesOnly = false): ActivityState {
  const events = framesOnly ? frameEvents(selectedEvents(state)) : selectedEvents(state);
  if (!events.length || delta === 0) return state;
  const current = currentEvent(state);
  if (!current) return state;
  let target: number;
  // One binary search: the first event at or after the current seq, then exact, next and previous from it.
  const at = seqLowerBound(events, current.seq);
  if (events[at]?.seq === current.seq) {
    target = at + delta;
  } else if (delta > 0) {
    if (at >= events.length) return state;
    target = at + delta - 1;
  } else {
    const previous = at - 1;
    if (previous < 0) return state;
    target = previous + delta + 1;
  }
  const clamped = Math.min(Math.max(target, 0), events.length - 1);
  return reduceActivity(state, { type: "scrub", seq: events[clamped].seq });
}

/** A session is the same when every field the page reads is: a fixed list of comparisons, no key walk. */
function sameSession(a: ActivitySession, b: ActivitySession): boolean {
  return (
    a.id === b.id &&
    a.machine === b.machine &&
    a.machineName === b.machineName &&
    a.label === b.label &&
    a.agentKind === b.agentKind &&
    a.agentName === b.agentName &&
    a.attribution === b.attribution &&
    a.workspaceTitle === b.workspaceTitle &&
    a.terminalTitle === b.terminalTitle &&
    a.colorHex === b.colorHex &&
    a.startedAt === b.startedAt &&
    a.lastActionAt === b.lastActionAt &&
    a.endedAt === b.endedAt &&
    a.acts === b.acts &&
    a.observes === b.observes &&
    a.errors === b.errors &&
    a.foregroundOnly === b.foregroundOnly &&
    (a.status === b.status ||
      (typeof a.status === "object" && typeof b.status === "object" && a.status.ended === b.status.ended)) &&
    a.targetApps.length === b.targetApps.length &&
    a.targetApps.every((app, index) => app === b.targetApps[index])
  );
}

/** `next`, keeping `prev`'s object for every entry whose value is equal, and `prev` itself when all are. */
function shareRecord<V>(prev: Record<string, V>, next: Record<string, V>, share: (a: V, b: V) => V) {
  let same = true;
  let count = 0;
  const out: Record<string, V> = {};
  for (const key in next) {
    count += 1;
    const value = key in prev ? share(prev[key], next[key]) : next[key];
    if (value !== prev[key]) same = false;
    out[key] = value;
  }
  if (same) for (const _ in prev) if (--count < 0) same = false;
  return same && count === 0 ? prev : out;
}

function shareSessions(prev: ActivitySession[], next: ActivitySession[]): ActivitySession[] {
  if (prev === next) return prev;
  // Sessions are matched by position: the host sends each machine's list in a stable order.
  let same = prev.length === next.length;
  const out = next.map((session, index) => {
    const before = prev[index];
    if (before && sameSession(before, session)) return before;
    same = false;
    return session;
  });
  return same ? prev : out;
}

/** Structural sharing (TanStack Query's `structuralSharing`, replaceEqualDeep), cut to the inputs of
 * `groups`: the host pushes its whole state, freshly deserialized, on every change (an event, a frame),
 * so without it a snapshot whose session list did not move hands `groups` new objects and every session
 * is filtered and sorted again. Equal values keep the previous objects; only what changed is new. */
function sharedListInputs(state: ActivityState, incoming: Partial<ActivityState>): Partial<ActivityState> {
  const shared: Partial<ActivityState> = {};
  if (incoming.sessionsByMachine)
    shared.sessionsByMachine = shareRecord(state.sessionsByMachine, incoming.sessionsByMachine, shareSessions);
  if (incoming.machineNames)
    shared.machineNames = shareRecord(state.machineNames, incoming.machineNames, (a, b) => (a === b ? a : b));
  if (incoming.connections)
    shared.connections = shareRecord(state.connections, incoming.connections, (a, b) => (a === b ? a : b));
  return shared;
}

export function reduceActivity(state: ActivityState, action: any): ActivityState {
  let next = state;
  if (action.type === "snapshot") {
    const incoming = action.state ?? {};
    next = {
      ...state,
      ...incoming,
      ...sharedListInputs(state, incoming),
      filter: state.filter,
      layout: state.layout,
    };
  }
  if (action.type === "sessions") {
    const sessionsByMachine = {
      ...state.sessionsByMachine,
      [action.machine]: action.sessions,
    };
    let selected: string | undefined;
    if (state.selectedSessionID && sessionIndex(sessionsByMachine).has(state.selectedSessionID)) {
      selected = state.selectedSessionID;
    } else {
      const nextGroups = groups({
        ...state,
        sessionsByMachine,
        selectedSessionID: undefined,
      });
      for (let i = 0; i < nextGroups.length; i += 1) {
        const first = nextGroups[i]!.sessions[0];
        if (first) {
          selected = first.id;
          break;
        }
      }
    }
    next = {
      ...state,
      sessionsByMachine,
      machineNames: {
        ...state.machineNames,
        [action.machine]: action.sessions[0]?.machineName ?? state.machineNames[action.machine],
      },
      connections: {
        ...state.connections,
        [action.machine]: state.connections[action.machine] ?? "connected",
      },
      selectedSessionID: selected,
      scrubSeq: selected === state.selectedSessionID ? state.scrubSeq : undefined,
    };
  }
  if (action.type === "events") {
    const current = state.eventsBySession[action.session] ?? [];
    const nextSeq = current.at(-1)?.seq === undefined ? 0 : current.at(-1)!.seq + 1;
    const additions = action.events
      .filter((event: ActivityEvent) => event.seq >= nextSeq)
      .sort((a: ActivityEvent, b: ActivityEvent) => a.seq - b.seq);
    next = {
      ...state,
      eventsBySession: {
        ...state.eventsBySession,
        [action.session]: [...current, ...additions],
      },
    };
  }
  if (action.type === "connection")
    next = {
      ...state,
      connections: {
        ...state.connections,
        [action.machine]: action.connection,
      },
    };
  if (action.type === "select") next = { ...state, selectedSessionID: action.id, scrubSeq: undefined };
  // A frame clicked in the timeline or grid: its session, that frame, and the viewer over the page.
  if (action.type === "open")
    next = {
      ...reduceActivity(reduceActivity(state, { type: "select", id: action.id }), { type: "scrub", seq: action.seq }),
      viewing: true,
    };
  if (action.type === "close") next = { ...state, viewing: false, fullFrame: false };
  if (action.type === "full") next = { ...state, fullFrame: action.on };
  if (action.type === "filter") next = { ...state, filter: action.value };
  if (action.type === "layout") next = { ...state, layout: action.value };
  if (action.type === "scrub") {
    const events = selectedEvents(state);
    next = {
      ...state,
      scrubSeq:
        action.seq === undefined || action.seq === events.at(-1)?.seq || seqIndex(events, action.seq) < 0
          ? undefined
          : action.seq,
    };
  }
  if (action.type === "follow") next = { ...state, watching: action.ids };
  return next;
}

export const initialActivityState = (): ActivityState => ({
  sessionsByMachine: {},
  machineNames: {},
  connections: {},
  eventsBySession: {},
  filter: "",
  watching: [],
  layout: "split",
  strings: {
    title: "Agent Activity",
    filter: "Filter",
    emptyTitle: "No computer use yet",
    emptyDetail: "Sessions and their steps show here when an agent uses the computer.",
    noFrame: "No screenshot for this step",
    active: "Active",
    idle: "Idle",
    paused: "Paused",
    live: "Live",
    stop: "Stop",
    pause: "Pause",
    resume: "Resume",
    watch: "Watch",
    unwatch: "Stop Watching",
    thisMac: "This Mac",
    layout: "Layout",
    layoutSplit: "Split",
    layoutTimeline: "Timeline",
    layoutGrid: "Grid",
    notStarted: "Computer use has not run here yet",
    notSetUp: "Computer use needs Accessibility and Screen Recording",
    unreachable: "Machine unreachable",
    noFrames: "No screenshots yet",
    position: "%1$lld of %2$lld",
    previous: "Previous",
    next: "Next",
    close: "Close",
    fullScreen: "Full Screen",
    exitFullScreen: "Exit Full Screen",
    stepClick: "Click",
    stepType: "Type",
    stepKeys: "Press Keys",
    stepOpenApp: "Open App",
    stepReadWindow: "Read Window",
    stepListWindows: "List Windows",
    stepScroll: "Scroll",
    stepDrag: "Drag",
    stepScreenshot: "Screenshot",
  },
});
