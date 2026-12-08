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

function matchesNeedle(session: ActivitySession, needle: string): boolean {
  if (!needle) return true;
  return [
    session.label,
    session.agentName,
    session.agentKind,
    session.workspaceTitle ?? "",
    session.terminalTitle ?? "",
    session.machineName,
    ...session.targetApps,
  ].some((value) => value.toLocaleLowerCase().includes(needle));
}

export function matches(session: ActivitySession, filter: string): boolean {
  return matchesNeedle(session, normalizeFilter(filter));
}

export function listOrder(a: ActivitySession, b: ActivitySession): number {
  if (isLive(a.status) !== isLive(b.status)) return isLive(a.status) ? -1 : 1;
  if (a.lastActionAt !== b.lastActionAt) return b.lastActionAt - a.lastActionAt;
  return a.id.localeCompare(b.id);
}

let lastGroups: { inputs: unknown[]; result: ActivityGroup[] } | undefined;

/** The grouped, filtered, ordered session list. One render asks for it from several places (the
 * follow subscription, then the layout), and a frame event changes none of its inputs, so the last
 * projection is reused while the inputs are the same values. Callers treat the result as read-only. */
export function groups(state: ActivityState): ActivityGroup[] {
  const inputs = [state.sessionsByMachine, state.machineNames, state.connections, state.filter, state.strings.thisMac];
  if (lastGroups && inputs.every((input, index) => input === lastGroups!.inputs[index])) return lastGroups.result;
  const result = projectGroups(state);
  lastGroups = { inputs, result };
  return result;
}

function projectGroups(state: ActivityState): ActivityGroup[] {
  const needle = normalizeFilter(state.filter);
  const machines = new Set([...Object.keys(state.sessionsByMachine), ...Object.keys(state.connections)]);
  return [...machines]
    .sort((a, b) => {
      if ((a === "local") !== (b === "local")) return a === "local" ? -1 : 1;
      return (state.machineNames[a] ?? a).localeCompare(state.machineNames[b] ?? b);
    })
    .map((id) => ({
      id,
      name: state.machineNames[id] ?? (id === "local" ? state.strings.thisMac : id),
      connection: state.connections[id] ?? "connected",
      sessions: (state.sessionsByMachine[id] ?? []).filter((s) => matchesNeedle(s, needle)).sort(listOrder),
    }));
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
export function currentFrameEvent(state: ActivityState): ActivityEvent | undefined {
  const events = selectedEvents(state);
  const current = currentEvent(state);
  if (!current) return undefined;
  const index = seqIndex(events, current.seq);
  return events
    .slice(0, index + 1)
    .reverse()
    .find((event) => displayFrame(event) !== undefined);
}

/** Every event that kept a screenshot, oldest first: the frames the viewer steps through. */
export function frameEvents(events: readonly ActivityEvent[]): ActivityEvent[] {
  return events.filter((event) => displayFrame(event) !== undefined);
}

/** The viewer's position among the selected session's frames (0 when it has frames but the scrubber is
 * before the first), or -1 when it has none. */
export function frameIndex(state: ActivityState): number {
  const frames = frameEvents(selectedEvents(state));
  if (!frames.length) return -1;
  const current = currentFrameEvent(state);
  return current
    ? Math.max(
        0,
        frames.findIndex((event) => event.seq === current.seq),
      )
    : 0;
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

/** The step that made a frame, by the tool the agent called; an unknown tool is its own name. */
export function stepLabel(event: ActivityEvent, strings: ActivityState["strings"]): string {
  const tool = event.tool ?? "";
  if (/click/.test(tool)) return strings.stepClick;
  if (/drag/.test(tool)) return strings.stepDrag;
  if (/^(type|set_value|type_text)/.test(tool)) return strings.stepType;
  if (/^(press_key|hotkey|key)/.test(tool)) return strings.stepKeys;
  if (/^(launch_app|open_app|activate_app|open)/.test(tool)) return strings.stepOpenApp;
  if (/^(get_window_state|get_app_state|get_accessibility_tree)/.test(tool)) return strings.stepReadWindow;
  if (/^list_(windows|apps)/.test(tool)) return strings.stepListWindows;
  if (/scroll/.test(tool)) return strings.stepScroll;
  if (/^(screenshot|get_desktop_state|zoom)/.test(tool)) return strings.stepScreenshot;
  const name = (tool || event.kind).replace(/_/g, " ");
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
  const events = framesOnly
    ? selectedEvents(state).filter((event) => displayFrame(event) !== undefined)
    : selectedEvents(state);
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
    const all = (Object.values(sessionsByMachine) as ActivitySession[][]).flat();
    const selected =
      state.selectedSessionID && all.some((s) => s.id === state.selectedSessionID)
        ? state.selectedSessionID
        : groups({
            ...state,
            sessionsByMachine,
            selectedSessionID: undefined,
          }).flatMap((g) => g.sessions)[0]?.id;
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
    title: "Agent Activity", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    filter: "Filter",
    emptyTitle: "No computer use yet", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    emptyDetail: "Sessions and their steps show here when an agent uses the computer.", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    noFrame: "No screenshot for this step", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    active: "Active",
    idle: "Idle",
    paused: "Paused",
    live: "Live",
    stop: "Stop",
    pause: "Pause",
    resume: "Resume",
    watch: "Watch",
    unwatch: "Stop Watching", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    thisMac: "This Mac", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    layout: "Layout",
    layoutSplit: "Split",
    layoutTimeline: "Timeline",
    layoutGrid: "Grid",
    notStarted: "Computer use has not run here yet", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    notSetUp: "Computer use needs Accessibility and Screen Recording", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    unreachable: "Machine unreachable", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    noFrames: "No screenshots yet", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    position: "%1$lld of %2$lld",
    previous: "Previous",
    next: "Next",
    close: "Close",
    fullScreen: "Full Screen", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    exitFullScreen: "Exit Full Screen", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    stepClick: "Click",
    stepType: "Type",
    stepKeys: "Press Keys", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    stepOpenApp: "Open App", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    stepReadWindow: "Read Window", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    stepListWindows: "List Windows", // l10n-exempt: English until the host's localized table arrives (AgentActivityStrings.swift sends every locale)
    stepScroll: "Scroll",
    stepDrag: "Drag",
    stepScreenshot: "Screenshot",
  },
});
