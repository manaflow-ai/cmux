import { viewStore } from "../paneViewStore";
import { readHeaderControls, type HeaderControls } from "./headerTrio";
import { headerMotionOf, type HeaderMotionStyle } from "./headerMotion";
import { guessProjectRepo } from "../projectRepos";
import { chatOwnFolder } from "../folderlessCloud";
import { readHeaderIconsStyle, type HeaderIconsStyle } from "./headerRelevance";
import { evacuateOf, placeOf, type EvacuateState, type PlaceState } from "../place/placeModel";
import { readTopRightLayout, type TopRightLayout } from "./topRightLayout";

/// What the chat header shows from the chat's tab (CmuxNextAgentPane AgentPaneHeaderState): the pin the
/// "..." menu's labels read, whether the panes beside the chat show ([+] New tab reads Hide tabs), and
/// the header splits whose toggle is lit because the split it opened is open (cx-00n1). The page reads it
/// with `pane.tabState` when a chat opens; the App pushes `headerState` whenever it changes, so a split
/// the user closes from its own tab turns its button off at once.
/// The chat folder's pull request (CmuxNextAgentPane AgentPanePullRequest, cx-tcwj): its checks are
/// summed `failing`, `pending`, `passing` or `none`.
export interface HeaderPullRequest {
  readonly url: string;
  readonly number: number;
  readonly title: string;
  /// Full GitHub head supplied by the daemon, binding explicit actions to the displayed revision.
  readonly headSha?: string;
  /// `open`, `draft`, `merged` or `closed`.
  readonly state: string;
  /// `approved`, `changes_requested`, `review_required`, or empty.
  readonly review: string;
  /// `mergeable`, `conflicting`, or empty while GitHub works it out.
  readonly mergeable: string;
  readonly checks: {
    readonly state: string;
    readonly passed: number;
    readonly total: number;
    /// How many of the failing checks also fail at the base branch's tip, so the pull request did
    /// not break them. Absent or 0 means "none claimed", not "none exist": a single-link
    /// `gh pr view` cannot read the base's checks at all.
    readonly failingOnBase?: number;
  };
  /// Each check, failed first (cx-ncc.77.1): `passed`, `failed` or `pending`, with its run's https page.
  readonly checkList: readonly HeaderCheck[];
}

export interface HeaderCheck {
  readonly name: string;
  readonly state: string;
  readonly url?: string;
  /// This check fails the same way at the base branch's tip (AgentPanePullRequest `onBase`). Absent
  /// means "nothing claimed", not "it is this pull request's": a `gh pr view` cannot read the base.
  readonly onBase?: boolean;
}

/// One place a started chat can move (Move to…): a Cloud machine, or this Mac (`kind: "local"`, id
/// `local`, whose label the page writes itself).
export interface HeaderMoveTarget {
  readonly id: string;
  readonly label: string;
  readonly status?: string;
  readonly kind: "local" | "cloud";
  /// Why a move there would refuse now: the row is greyed with it.
  readonly reason?: string;
}

export interface HeaderWorkspace {
  /// The workspace's shown name (its title, else its name).
  readonly title: string;
  /// The agent chat tabs in it, this chat included.
  readonly chats: number;
}

export interface HeaderState {
  readonly pinned: boolean;
  readonly sideTabs: boolean;
  /// App action ids (`splitRight`, `splitBrowserRight`).
  readonly lit: readonly string[];
  /// The "..." menu offers Move to Floating Chat (Start Agent's floating chat is on, cx-b9qi).
  readonly floatingChat: boolean;
  /// The header offers Session Info (Debug Settings `agent.sessionInfo`, session-info/SessionInfo.tsx).
  readonly sessionInfo: boolean;
  /// The top-right controls (Debug Settings `agentChat.headerControls`, headerTrio.ts): `standard` (today's
  /// row) or `trio` ("...", the panel toggle and New).
  readonly headerControls: HeaderControls;
  /// How the top-right icons move (Debug Settings `agentChat.headerMotion`, headerMotion.ts): `still`
  /// unless the App picked another style.
  readonly headerMotion: HeaderMotionStyle;
  /// Which top-right icons show (Debug Settings `agentChat.headerIcons.contextual`, headerRelevance.ts):
  /// `standard` (today's), `contextual` or `contextualPeek`.
  readonly headerIcons: HeaderIconsStyle;
  /// How the top-right icons are laid out (Debug Settings `agentChat.topRight.consolidate`,
  /// TopRightLayouts.tsx): `row` (today's), `morph`, `tabStrip` or `dock`.
  readonly topRightLayout: TopRightLayout;
  /// The chip beside the tools; the App sends `null` when the chat's folder has none.
  readonly pullRequest?: HeaderPullRequest;
  /// The chat's workspace (CmuxNextAgentPane AgentPaneHeaderWorkspace) and how many agent chats it
  /// holds, for the glass toolbar's title (`experiments.glassToolbarGroups`). A push without the key
  /// keeps it; the App's `null` (the store does not list the chat) clears it.
  readonly workspace?: HeaderWorkspace;
  /// The Cloud moves the chat's right-click menu offers now (`cloudMove`, `cloudBringBack`): the
  /// composer's picker offers the same. Only a `pane.tabState` reply carries it; a push keeps it.
  readonly moves: readonly string[];
  /// Why each of `moves` would refuse now, by action id (a chat with no first message yet): the
  /// picker shows that row greyed with it. Only a `pane.tabState` reply carries it, with `moves`.
  readonly moveReasons: Readonly<Record<string, string>>;
  /// Where the chat can move (Move to… in the composer's picker and the title menu): Cloud machines,
  /// and this Mac for a chat a move took from it. The host validates ids again on dispatch.
  readonly moveTargets: readonly HeaderMoveTarget[];
  /// Where the chat runs and its move, when the app reports them (place/placeModel.ts): the place
  /// control and the move card read it. Only a `pane.tabState` reply or a push that names `place` carries it.
  readonly place?: PlaceState;
  /// This Mac's Evacuate counts, for the chat list.
  readonly evacuate?: EvacuateState;
  /// The chat is half of a terminal and chat pair (a terminal runs its session): "..." offers Switch to terminal, the
  /// App's Toggle Terminal and Chat. Only a `pane.tabState` reply carries it (read as the menu opens); a push keeps it.
  readonly terminalSwitch: boolean;
  /// Rises with each change the App sees: a `pane.tabState` reply that arrives after a newer push is dropped.
  readonly version: number;
}

/// When the App first reported each pull request's current state (epoch ms), so a state the chat
/// set itself (a close) can tell an older read from a newer one.
const stateSince = new Map<string, { state: string; at: number }>();

/// When the App first reported pull request `url` in the state it has now.
export const pullRequestStateSince = (url: string): number | undefined => stateSince.get(url)?.at;

const INITIAL: HeaderState = {
  pinned: false,
  sideTabs: false,
  lit: [],
  floatingChat: false,
  sessionInfo: false,
  headerControls: "standard",
  headerMotion: "still",
  headerIcons: "standard",
  topRightLayout: "row",
  moves: [],
  moveReasons: {},
  moveTargets: [],
  terminalSwitch: false,
  version: 0,
};
/// The header's look as the App last pushed it (Session Info's toggle, the controls, icons, motion, layout), kept by the
/// page so its first frame draws the row the App will push, not the defaults, which then moved every icon when the
/// first `pane.tabState` reply landed (Leo, 2026-11-29: "briefly when loading these icons are mismtched alignment").
const LOOK_KEY = "cmux.agentChat.headerLook";
type HeaderLook = Pick<
  HeaderState,
  "sessionInfo" | "headerControls" | "headerMotion" | "headerIcons" | "topRightLayout"
>;
const lookOf = (state: HeaderState): HeaderLook => ({
  sessionInfo: state.sessionInfo,
  headerControls: state.headerControls,
  headerMotion: state.headerMotion,
  headerIcons: state.headerIcons,
  topRightLayout: state.topRightLayout,
});
const storage = (): Storage | undefined => {
  try {
    return globalThis.localStorage ?? undefined;
  } catch {
    return undefined;
  }
};
/// The saved look, each field read as a push would read it; a missing or malformed one keeps the default.
function savedLook(): Partial<HeaderLook> {
  try {
    const raw = JSON.parse(storage()?.getItem(LOOK_KEY) ?? "null") as Record<string, unknown> | null;
    if (!raw || typeof raw !== "object") return {};
    return {
      ...(typeof raw.sessionInfo === "boolean" ? { sessionInfo: raw.sessionInfo } : {}),
      ...(readHeaderControls(raw.headerControls) ? { headerControls: readHeaderControls(raw.headerControls) } : {}),
      ...("headerMotion" in raw ? { headerMotion: headerMotionOf(raw.headerMotion) } : {}),
      ...(readHeaderIconsStyle(raw.headerIcons) ? { headerIcons: readHeaderIconsStyle(raw.headerIcons) } : {}),
      ...(readTopRightLayout(raw.topRightLayout) ? { topRightLayout: readTopRightLayout(raw.topRightLayout) } : {}),
    };
  } catch {
    return {};
  }
}
let lastLook = "";
function saveLook(state: HeaderState): void {
  const look = JSON.stringify(lookOf(state));
  if (look === lastLook) return;
  lastLook = look;
  try {
    storage()?.setItem(LOOK_KEY, look);
  } catch {}
}
// One header a pane view (paneViewStore.ts); the page itself is the null view.
const store = viewStore<HeaderState>({ ...INITIAL, ...savedLook() });

/// Tests: the header as a new page starts it, before the App's first push (version 0). A test that
/// pushes header state calls it in teardown, so a later file's lower versions are not dropped as old.
export function resetHeaderStateForTests(): void {
  store.reset();
  stateSince.clear();
  pagePlaced.clear();
  appPlaces.clear();
}

/// The `moveReasons` object: each non-empty string reason by action id.
function moveReasonsOf(value: unknown): Record<string, string> {
  if (!value || typeof value !== "object" || Array.isArray(value)) return {};
  const reasons: Record<string, string> = {};
  for (const [id, reason] of Object.entries(value)) {
    if (typeof reason === "string" && reason.trim()) reasons[id] = reason;
  }
  return reasons;
}

/// Views whose chat's place is the page's own, not the App's: a Cloud v2 chat (cloudV2.ts) is a session of a bridge
/// harness on this Mac, so the App's `place` (and its move targets) say "This Mac" and offer the current Cloud's
/// moves for a chat that runs in Cloud. While a view is here its `place` reads none and its `moveTargets` none, so
/// every place control (machine chip, Session Info's machine row, the place and hybrid chips, the move card) draws
/// the chat's own machine (chatMachine.ts reads the summary, which says Cloud). The App's values are kept and come
/// back when the view leaves.
const pagePlaced = new Set<string | null>();
const appPlaces = new Map<string | null, Pick<HeaderState, "place" | "moveTargets">>();

function shownPlace(view: string | null, app: Pick<HeaderState, "place" | "moveTargets">) {
  return pagePlaced.has(view) ? { place: undefined, moveTargets: [] } : app;
}

/// Says whether the view's chat has its place from the page (`own`), not from the App's `place`.
export function setPagePlace(own: boolean, view: string | null = null): void {
  if (pagePlaced.has(view) === own) return;
  if (own) pagePlaced.add(view);
  else pagePlaced.delete(view);
  const current = store.get(view);
  const app = appPlaces.get(view) ?? { place: current.place, moveTargets: current.moveTargets };
  appPlaces.set(view, app);
  const { place, moveTargets } = shownPlace(view, app);
  const { place: _, ...rest } = current;
  store.set({ ...rest, ...(place ? { place } : {}), moveTargets }, view);
}

/// The App's state (a `pane.tabState` reply or a `headerState` push); fields it leaves out keep their value.
export function setHeaderState(value: unknown, view: string | null = null): void {
  const current = store.get(view);
  const raw = (value ?? {}) as {
    pinned?: unknown;
    sideTabs?: unknown;
    lit?: unknown;
    floatingChat?: unknown;
    inspector?: unknown;
    headerControls?: unknown;
    headerMotion?: unknown;
    headerIcons?: unknown;
    topRightLayout?: unknown;
    pullRequest?: unknown;
    workspace?: unknown;
    moves?: unknown;
    moveReasons?: unknown;
    moveTargets?: unknown;
    terminalSwitch?: unknown;
    place?: unknown;
    evacuate?: unknown;
    version?: unknown;
  };
  const version = typeof raw.version === "number" ? raw.version : current.version;
  if (version < current.version) return;
  // The App's own place and move targets, kept whether the view shows them or not (setPagePlace).
  const appBefore = appPlaces.get(view) ?? { place: current.place, moveTargets: current.moveTargets };
  const appNext: HeaderState = {
    pinned: typeof raw.pinned === "boolean" ? raw.pinned : current.pinned,
    sideTabs: typeof raw.sideTabs === "boolean" ? raw.sideTabs : current.sideTabs,
    lit: Array.isArray(raw.lit) ? raw.lit.filter((id): id is string => typeof id === "string") : current.lit,
    floatingChat: typeof raw.floatingChat === "boolean" ? raw.floatingChat : current.floatingChat,
    // `inspector` is the wire name the App sends (AgentPaneHeaderState.swift); kept so either side of the rename agrees.
    sessionInfo: typeof raw.inspector === "boolean" ? raw.inspector : current.sessionInfo,
    headerControls: readHeaderControls(raw.headerControls) ?? current.headerControls,
    headerMotion: "headerMotion" in raw ? headerMotionOf(raw.headerMotion) : current.headerMotion,
    headerIcons: readHeaderIconsStyle(raw.headerIcons) ?? current.headerIcons,
    topRightLayout: readTopRightLayout(raw.topRightLayout) ?? current.topRightLayout,
    pullRequest: "pullRequest" in raw ? pullRequestOf(raw.pullRequest) : current.pullRequest,
    workspace: "workspace" in raw ? workspaceOf(raw.workspace) : current.workspace,
    moves: Array.isArray(raw.moves) ? raw.moves.filter((id): id is string => typeof id === "string") : current.moves,
    // Read with `moves`: a reply that names the moves and no reasons offers them all.
    moveReasons: Array.isArray(raw.moves) ? moveReasonsOf(raw.moveReasons) : current.moveReasons,
    moveTargets: Array.isArray(raw.moveTargets)
      ? raw.moveTargets.flatMap((target: unknown): HeaderMoveTarget[] => {
          const row = (target ?? {}) as Record<string, unknown>;
          if (typeof row.id !== "string" || !row.id || typeof row.label !== "string") return [];
          const kind = row.kind === "local" ? "local" : "cloud";
          // Only this Mac's row may come without a name: the page names it.
          if (!row.label && kind !== "local") return [];
          return [
            {
              id: row.id,
              label: row.label,
              kind,
              ...(typeof row.status === "string" && row.status ? { status: row.status } : {}),
              ...(typeof row.reason === "string" && row.reason.trim() ? { reason: row.reason } : {}),
            },
          ];
        })
      : appBefore.moveTargets,
    terminalSwitch: typeof raw.terminalSwitch === "boolean" ? raw.terminalSwitch : current.terminalSwitch,
    place: "place" in raw ? placeOf(raw.place) : appBefore.place,
    evacuate: "evacuate" in raw ? evacuateOf(raw.evacuate) : current.evacuate,
    version,
  };
  appPlaces.set(view, { place: appNext.place, moveTargets: appNext.moveTargets });
  const { place: _place, ...unplaced } = appNext;
  const shown = shownPlace(view, appNext);
  const next: HeaderState = {
    ...unplaced,
    ...(shown.place ? { place: shown.place } : {}),
    moveTargets: shown.moveTargets,
  };
  if (sameHeaderState(next, current)) return;
  // The App's own reply or push (version 1 and up) is what the next page load starts from.
  if (version > 0) saveLook(next);
  const pr = next.pullRequest;
  if (pr && stateSince.get(pr.url)?.state !== pr.state) stateSince.set(pr.url, { state: pr.state, at: Date.now() });
  store.set(next, view);
}

/// The App's workspace, if it has a string title; a count that is not a whole number of chats reads 0.
function workspaceOf(value: unknown): HeaderWorkspace | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as { title?: unknown; chats?: unknown };
  if (typeof raw.title !== "string") return undefined;
  const chats = typeof raw.chats === "number" && Number.isInteger(raw.chats) && raw.chats > 0 ? raw.chats : 0;
  return { title: raw.title, chats };
}

/// The App's pull request, if it has the fields the chip reads and an https link.
export function pullRequestOf(value: unknown): HeaderPullRequest | undefined {
  const raw = (value ?? {}) as Partial<Record<keyof HeaderPullRequest, unknown>>;
  const checks = (raw.checks ?? {}) as Partial<Record<keyof HeaderPullRequest["checks"], unknown>>;
  if (typeof raw.url !== "string" || !raw.url.startsWith("https://") || typeof raw.number !== "number")
    return undefined;
  const text = (value: unknown) => (typeof value === "string" ? value : "");
  return {
    url: raw.url,
    number: raw.number,
    title: text(raw.title),
    ...(typeof raw.headSha === "string" && /^[a-f0-9]{40}$/i.test(raw.headSha) ? { headSha: raw.headSha } : {}),
    state: typeof raw.state === "string" ? raw.state : "open",
    review: text(raw.review),
    mergeable: text(raw.mergeable),
    checkList: (Array.isArray(raw.checkList) ? raw.checkList : []).flatMap((check: unknown): HeaderCheck[] => {
      const row = (check ?? {}) as Record<string, unknown>;
      if (typeof row.name !== "string") return [];
      const url = typeof row.url === "string" && row.url.startsWith("https://") ? row.url : undefined;
      return [
        {
          name: row.name,
          state: text(row.state),
          ...(url ? { url } : {}),
          ...(row.onBase === true ? { onBase: true } : {}),
        },
      ];
    }),
    checks: {
      state: typeof checks.state === "string" ? checks.state : "none",
      passed: typeof checks.passed === "number" ? checks.passed : 0,
      total: typeof checks.total === "number" ? checks.total : 0,
      failingOnBase: typeof checks.failingOnBase === "number" ? checks.failingOnBase : 0,
    },
  };
}

export const headerState = (view: string | null = null): HeaderState => store.get(view);

/// The live header state.
export const useHeaderState = (): HeaderState => store.use();

/// The folder part of the header's slash path (Settings > Agent Chat > Header Path,
/// `agentPane.display.headerBreadcrumb`; Taste Board #20): the chat's repository, then its branch, each
/// only when the chat knows it. A worktree's path names its repository (projectRepos.ts
/// `guessProjectRepo`), else the folder's own name stands in; the chat's own branch wins over one read
/// from the path. Empty for a chat with no folder of its own (none, this Mac's private agent-home
/// folder, or a Cloud chat's fresh `~/chats/<chat>`: folderlessCloud.ts `chatOwnFolder`), so the header
/// draws the plain title and never a private folder's generated name.
export function headerBreadcrumb(chat: {
  cwd?: string;
  worktree?: string;
  branch?: string;
  cloud?: boolean;
}): string[] {
  const cloud = chat.cloud === true;
  const folder = chatOwnFolder(chat.worktree, cloud) ?? chatOwnFolder(chat.cwd, cloud) ?? "";
  if (!folder) return [];
  const repo = guessProjectRepo(folder);
  const name = repo?.name ?? folder.split("/").pop() ?? "";
  const branch = chat.branch?.trim() || repo?.branch;
  return [name, branch].filter((part): part is string => Boolean(part && part !== "/"));
}

function sameStringArray(a: readonly string[], b: readonly string[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function sameStringRecord(a: Readonly<Record<string, string>>, b: Readonly<Record<string, string>>): boolean {
  if (a === b) return true;
  let aCount = 0;
  for (const key in a) {
    if (!Object.hasOwn(a, key) || a[key] === undefined) continue;
    aCount += 1;
    if (b[key] !== a[key]) return false;
  }
  let bCount = 0;
  for (const key in b) {
    if (Object.hasOwn(b, key) && b[key] !== undefined) bCount += 1;
  }
  return aCount === bCount;
}

function sameMoveTargets(a: readonly HeaderMoveTarget[], b: readonly HeaderMoveTarget[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const x = a[i]!;
    const y = b[i]!;
    if (x === y) continue;
    if (x.id !== y.id || x.label !== y.label || x.status !== y.status || x.kind !== y.kind || x.reason !== y.reason) {
      return false;
    }
  }
  return true;
}

function samePullRequest(a: HeaderPullRequest | undefined, b: HeaderPullRequest | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if (
    a.url !== b.url ||
    a.number !== b.number ||
    a.title !== b.title ||
    a.headSha !== b.headSha ||
    a.state !== b.state ||
    a.review !== b.review ||
    a.mergeable !== b.mergeable ||
    a.checks.state !== b.checks.state ||
    a.checks.passed !== b.checks.passed ||
    a.checks.total !== b.checks.total ||
    a.checks.failingOnBase !== b.checks.failingOnBase ||
    a.checkList.length !== b.checkList.length
  ) {
    return false;
  }
  for (let i = 0; i < a.checkList.length; i += 1) {
    const x = a.checkList[i]!;
    const y = b.checkList[i]!;
    if (x === y) continue;
    if (x.name !== y.name || x.state !== y.state || x.url !== y.url || x.onBase !== y.onBase) return false;
  }
  return true;
}

function sameWorkspace(a: HeaderWorkspace | undefined, b: HeaderWorkspace | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return a.title === b.title && a.chats === b.chats;
}

function sameHeaderState(a: HeaderState, b: HeaderState): boolean {
  if (a === b) return true;
  return (
    a.pinned === b.pinned &&
    a.sideTabs === b.sideTabs &&
    a.floatingChat === b.floatingChat &&
    a.sessionInfo === b.sessionInfo &&
    a.headerControls === b.headerControls &&
    a.headerMotion === b.headerMotion &&
    a.headerIcons === b.headerIcons &&
    a.topRightLayout === b.topRightLayout &&
    a.terminalSwitch === b.terminalSwitch &&
    a.version === b.version &&
    sameStringArray(a.lit, b.lit) &&
    sameStringArray(a.moves, b.moves) &&
    sameStringRecord(a.moveReasons, b.moveReasons) &&
    sameMoveTargets(a.moveTargets, b.moveTargets) &&
    sameWorkspace(a.workspace, b.workspace) &&
    samePullRequest(a.pullRequest, b.pullRequest) &&
    sameJsonValue(a.place, b.place) &&
    sameJsonValue(a.evacuate, b.evacuate)
  );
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
