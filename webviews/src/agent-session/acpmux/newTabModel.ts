import { seedLastPicks } from "./lastPick";
import { readStartAs, type ChatStartPick } from "./chatStartPick";
import { seedCloudLastPick } from "./cloudLastPick";
import { seedNewChatModes } from "./newChatMode";
import { seedAddedRepos } from "./addedRepos";
import type { AcpmuxSnapshot } from "./model";
import { MAX_NEW_TAB_ENTRIES, omnibarContext, type OmnibarContext, type OmnibarRow } from "./omnibar";
import {
  activityTime,
  folded,
  listed,
  normalizedSessionEntry,
  sessionMark,
  type AcpmuxSessionEntry,
} from "./sessionList";
import { type StringKey, type Translate, translate } from "./i18n";
import { wholeNewTab } from "./newtab/sharedPart";
import { parseNewTabTemplate, type NewTabTemplate } from "./newtab/templates";
import { suggestionOrder, type SuggestionOrder } from "./newtab/suggestionOrder";
import { readClockStyle, type NewTabClockStyle } from "./newtab/clockModel";
import { isStartableProject, isCloudPick } from "./newtab/startedProject";
import { seedWarmNewTab } from "./newtab/warmSnapshot";
import { ageWithDate } from "./timeLabels";
import { replacedSince } from "./sessionIndex";

/// The three things a new tab can become (#16620). Order is the switch's order and Tab's cycle.
export const TAB_KINDS = ["terminal", "browser", "agent"] as const;
export type TabKind = (typeof TAB_KINDS)[number];
/// The chat an Agent submit starts: harness and model from the page's chips.
export type NewTabChat = { harness: string; model?: string };

/// Event the host dispatches on `window` for Focus Location Bar (Cmd-L).
export const FOCUS_LOCATION_EVENT = "acpmux-focus-location";

/// New tab page copy: keys of the pane's string table.
export const NEW_TAB_LABELS = {
  kinds: {
    terminal: "newTabPage.kind.terminal",
    browser: "newTabPage.kind.browser",
    agent: "newTabPage.kind.agent",
  } satisfies Record<TabKind, StringKey>,
  placeholder: {
    terminal: (t: Translate, folder: string) =>
      folder ? t("newTabPage.placeholder.terminalIn", { folder }) : t("newTabPage.placeholder.terminal"),
    browser: (t: Translate) => t("newTabPage.placeholder.browser"),
    agent: (t: Translate, agent: string) => t("newTabPage.placeholder.agent", { agent }),
  } satisfies Record<TabKind, (t: Translate, name: string) => string>,
  switchLabel: "newTabPage.switchLabel",
  /// `{kind}` is a tab kind's name, `{keys}` its shortcut.
  editShortcut: "newTabPage.editShortcut",
  open: "newTabPage.open",
  /// A refused open, by the kind that did not open.
  openFailedKind: {
    terminal: "newTabPage.openFailed.terminal",
    browser: "newTabPage.openFailed.browser",
    agent: "newTabPage.openFailed.agent",
  } satisfies Record<TabKind, StringKey>,
  openRetry: "retry.action",
  suggestions: "newTabPage.suggestions",
  rows: {
    tab: "newTabPage.row.tab",
    workspace: "newTabPage.row.workspace",
    session: "newTabPage.row.session",
    folder: "newTabPage.row.folder",
    command: "newTabPage.row.command",
    history: "newTabPage.row.history",
    run: "newTabPage.row.run",
    open: "newTabPage.row.open",
  } satisfies Record<Exclude<OmnibarRow["type"], "ask">, StringKey>,
  ask: "newTabPage.ask",
  allSessions: "newTabPage.allSessions",
  thisMac: "newTabPage.thisMac",
} as const;

/// The host handshake's data for a tab opened as a new tab page.
export type NewTabHost = {
  inputToken?: string;
  hotkeys: Partial<Record<TabKind, string>>;
  initialKind: TabKind;
  cwd?: string;
  host?: string;
  location?: string;
  /// Draft left by this window's previous new chat when its tab opened another (cmux#32276); taken once, never sent.
  draft?: string;
  /// Host-scanned project folders, listed before session-derived ones.
  projects?: string[];
  omnibar?: OmnibarContext;
  /// Debug Settings `newTab.layout`: "b" one-input screen (default), "a" Terminal | Browser | Agent page, kept until B passes dogfood (Q6).
  layout: "a" | "b";
  /// Extension drawn in the slot over the composer (`tabs.newTabApp`: app id with `cmux.newtab/1`, newtab/NewTabAppSlot.tsx); unset leaves the slot out. Never replaces the page.
  app?: string;
  /// Clock over the composer (`tabs.newTabClock.*`, newtab/NewTabClock.tsx); unset draws none.
  clock?: NewTabClockStyle;
  /// Saved template (`tabs.newTabTemplate`); unset follows `layout` (newtab/templates.ts).
  template?: NewTabTemplate;
  /// The agent last picked (decision Q3).
  lastAgent?: string;
  /// Project of the chat last picked and started (newtab/startedProject.ts).
  startedProject?: string;
  /// Folder or GitHub repo last used to start a Cloud chat (newtab/startedProject.ts).
  cloudStartedProject?: string;
  /// The home folder, so `~/path` reads as a folder.
  home?: string;
  /// false: leave the field unfocused (Cmd-L opened the page for the omnibar, cx-e2aa).
  focusesField?: boolean;
  /// The page is agent history (sidebar History dot, cx-zlnl), not New Tab.
  history?: boolean;
  /// The page lists only its own connection's chats, not the shared store (another machine's page, newtab/chatStore.ts).
  privateChatLists?: boolean;
  /// Chats start on another machine (inherited SSH or Cloud context: AgentPaneNewTab `warmedOnThisMac(false)`), known before the client connects, so a send naming `@computer-use` holds as that machine's setup, not this Mac's (CMUX-682).
  startsRemote?: boolean;
  /// false: Show All Chats on New Tab is off (`sidebar.showChats`); list recent chats only. Unset lists All chats where the template does.
  allChats?: false;
  /// Ranking of the rows under the field (newtab/screenModel.ts SuggestionOrder); unset is default.
  suggestionOrder?: SuggestionOrder;
  /// Where the new chat starts as the app knows it (AgentPaneNewTabStart); drawn on the first frame, replaced by the store's answer only if different.
  start?: NewTabStart;
  /// The chat a split left (Cmd+D, Cmd+Shift+D; AgentPaneNewTab `startAs`, chatStartPick.ts): the page starts on its agent, model and place.
  startAs?: ChatStartPick;
  /// true: parked New Tab spare (`NewTabSparePool`); stays hidden until adopted.
  parked?: boolean;
  /// true: one-time post-onboarding inline agent setup rows below the composer.
  postOnboardingAgents?: boolean;
};

/// A new chat's start: its folder, or none with Choose Folder… offered.
export type NewTabStart = { cwd?: string; chooseFolder: boolean };

function readNewTabStart(value: unknown): NewTabStart | undefined {
  if (typeof value !== "object" || value === null) return undefined;
  const { cwd, chooseFolder } = value as { cwd?: unknown; chooseFolder?: unknown };
  return {
    ...(typeof cwd === "string" && cwd.startsWith("/") ? { cwd } : {}),
    chooseFolder: chooseFolder === true,
  };
}

/// App drawn in this page's slot (`tabs.newTabApp`): none on history, and none for the visit (`adoptions`, one per Cmd-T adopt) whose app page failed (`goneAt`). The next adopt retries, including on a parked spare keeping its screen.
export function pickedNewTabApp(host: NewTabHost | undefined, goneAt: number | undefined, adoptions: number) {
  return host && !host.history && host.app && goneAt !== adoptions ? host.app : undefined;
}

const withClock = (clock: NewTabClockStyle | undefined) => (clock ? { clock } : {});

/// Reads `newTab` from the handshake: `true`, or `{hotkeys, kind, cwd, host}`; nil for a plain chat. A page's own part is joined with its shared part first (newtab/sharedPart.ts).
export function newTabHost(handshake: { newTab?: unknown; cwd?: unknown }): NewTabHost | undefined {
  const value = wholeNewTab(handshake.newTab);
  if (value !== true && (typeof value !== "object" || value === null)) return undefined;
  const object = (typeof value === "object" ? value : {}) as Record<string, unknown>;
  // App's copy of the last picks; the page's own storage did not outlive the launch.
  seedLastPicks(object.lastPicks);
  // Cloud's bucket rides in the same blob (AgentPaneLastPicks `cloud`, cloudLastPick.ts).
  seedCloudLastPick((object.lastPicks as { cloud?: unknown } | undefined)?.cloud);
  // The permission modes last picked for new chats ride there too (AgentPaneLastPicks `newChatModes`).
  seedNewChatModes((object.lastPicks as { newChatModes?: unknown } | undefined)?.newChatModes);
  // And the GitHub repositories added as projects, for the folder menu (AgentPaneLastPicks `addedRepos`).
  seedAddedRepos((object.lastPicks as { addedRepos?: unknown } | undefined)?.addedRepos);
  // Chats a page of this Mac listed last: the Chats list's first frame (newtab/warmSnapshot.ts).
  seedWarmNewTab(object.warm);
  const keys = (typeof object.hotkeys === "object" && object.hotkeys !== null ? object.hotkeys : {}) as Record<
    string,
    unknown
  >;
  const hotkeys: Partial<Record<TabKind, string>> = {};
  for (const kind of TAB_KINDS) if (typeof keys[kind] === "string" && keys[kind]) hotkeys[kind] = keys[kind] as string;
  const initialKind = TAB_KINDS.includes(object.kind as TabKind) ? (object.kind as TabKind) : "agent";
  const cwd =
    typeof object.cwd === "string" ? object.cwd : typeof handshake.cwd === "string" ? handshake.cwd : undefined;
  const omnibar = omnibarContext(object.omnibar);
  const template = parseNewTabTemplate(object.template);
  const order = suggestionOrder(object.suggestionOrder);
  const start = readNewTabStart(object.start);
  const startAs = readStartAs(object.startAs);
  return {
    hotkeys,
    initialKind,
    ...(cwd ? { cwd } : {}),
    ...(typeof object.host === "string" ? { host: object.host } : {}),
    ...(typeof object.location === "string" && object.location ? { location: object.location } : {}),
    ...(typeof object.draft === "string" && object.draft.trim() ? { draft: object.draft } : {}),
    ...(omnibar ? { omnibar } : {}),
    ...(Array.isArray(object.projects)
      ? {
          projects: object.projects
            .filter((path): path is string => typeof path === "string" && path.length > 0)
            .slice(0, MAX_NEW_TAB_ENTRIES),
        }
      : {}),
    layout: object.layout === "a" ? "a" : "b",
    ...(template ? { template } : {}),
    // `tabs.newTabApp` is sent only when valid by the manifest's pattern (Swift NewTabAppSetting.isValidID); not rechecked here.
    ...(typeof object.app === "string" && object.app ? { app: object.app } : {}),
    ...withClock(readClockStyle(object.clock)),
    ...(typeof object.lastAgent === "string" && object.lastAgent ? { lastAgent: object.lastAgent } : {}),
    ...(isStartableProject(typeof object.startedProject === "string" ? object.startedProject : undefined)
      ? { startedProject: object.startedProject as string }
      : {}),
    ...(isCloudPick(typeof object.cloudStartedProject === "string" ? object.cloudStartedProject : undefined)
      ? { cloudStartedProject: object.cloudStartedProject as string }
      : {}),
    ...(typeof object.home === "string" && object.home.startsWith("/") ? { home: object.home } : {}),
    ...(typeof object.inputToken === "string" && object.inputToken ? { inputToken: object.inputToken } : {}),
    ...(object.focusesField === false ? { focusesField: false } : {}),
    ...(object.history === true ? { history: true } : {}),
    ...(object.privateChatLists === true ? { privateChatLists: true } : {}),
    ...(object.startsRemote === true ? { startsRemote: true } : {}),
    ...(object.allChats === false ? { allChats: false as const } : {}),
    ...(order ? { suggestionOrder: order } : {}),
    ...(start ? { start } : {}),
    ...(startAs ? { startAs } : {}),
    ...(object.parked === true ? { parked: true } : {}),
    ...(object.postOnboardingAgents === true ? { postOnboardingAgents: true } : {}),
  };
}

/// Recent sessions shown (two rows of three).
export const RECENT_COUNT = 6;

/// Leading character that switches kind as typed, like `!` in Claude Code: `!` terminal command, `?` asks the agent. `@` stays with the composer's file mentions.
export const KIND_PREFIXES: Readonly<Record<string, TabKind>> = { "!": "terminal", "?": "agent" };

/// Kind a field edit switches to and the text kept: a prefix typed into an empty field switches and is consumed; else text stays.
export function prefixedEdit(previous: string, next: string): { kind: TabKind; text: string } | undefined {
  if (previous !== "" || next.length === 0) return undefined;
  const kind = KIND_PREFIXES[next[0]!];
  return kind ? { kind, text: next.slice(1) } : undefined;
}

/// `value` as literal Markdown text: ASCII punctuation escaped, line breaks kept (New Tab location escaping).
export function cycleKind(kind: TabKind, step = 1): TabKind {
  const index = TAB_KINDS.indexOf(kind);
  return TAB_KINDS[(index + step + TAB_KINDS.length) % TAB_KINDS.length]!;
}

type Ranked = { entry: AcpmuxSessionEntry; urgency: number; at: number; index: number };

/// Chats asking for input first, then newest; ties on the same millisecond break on durable ids so arrival order can't swap rows.
function compareRankedFields(aUrgency: number, aAt: number, aSessionId: string, b: Ranked): number {
  return aUrgency - b.urgency || b.at - aAt || aSessionId.localeCompare(b.entry.sessionId);
}

function insertBounded(top: Ranked[], count: number, candidate: Ranked): void {
  let at = top.length < count ? top.length : count - 1;
  while (at > 0) {
    const prev = top[at - 1]!;
    const cmp = compareRankedFields(candidate.urgency, candidate.at, candidate.entry.sessionId, prev);
    if (cmp > 0 || (cmp === 0 && candidate.index >= prev.index)) break;
    top[at] = prev;
    at -= 1;
  }
  top[at] = candidate;
}

export function recentSessions(
  sessions: readonly AcpmuxSnapshot["sessions"][number][],
  count = RECENT_COUNT,
  fold = true,
): AcpmuxSessionEntry[] {
  if (count <= 0) return [];
  // Snapshots already hold normalized entries; keep their identity so New Tab renders don't renormalize every chat. Gallery and older callers may pass raw summaries, so keep the fallback.
  // The page shows `count` of every listed chat (closed too: 10K at Leo's scale), and every New Tab page re-reads this on any chat change. So keep the best `count` in one pass without allocating an O(N) wrapper array.
  if (!fold) {
    const top: Ranked[] = [];
    for (let i = 0; i < sessions.length; i += 1) {
      const entry = normalizedSessionEntry(sessions[i] as AcpmuxSessionEntry & Record<string, unknown>);
      // A chat with nothing sent (a chip pick starts one) is not recent.
      if (!listed(entry) || entry.unsent) continue;
      const urgency = sessionMark(entry, false) === "input" ? 0 : 1;
      const at = activityTime(entry) ?? 0;
      if (top.length === count && compareRankedFields(urgency, at, entry.sessionId, top[count - 1]!) >= 0) continue;
      insertBounded(top, count, { entry, urgency, at, index: i });
    }
    return top.map((ranked) => ranked.entry);
  }
  // A child folds only under a parent shown here; under one past the cut it lists alone.
  // Every non-spawned entry in `shownTop` satisfies `!folded(entry, parents)`, so `shownTop[count - 1]`
  // is a monotonic upper bound: any spawned chat already worse than it can never enter the final `count`.
  const shownTop: Ranked[] = [];
  const spawnedCandidates: Ranked[] = [];
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = normalizedSessionEntry(sessions[i] as AcpmuxSessionEntry & Record<string, unknown>);
    if (!listed(entry) || entry.unsent) continue;
    const urgency = sessionMark(entry, false) === "input" ? 0 : 1;
    const at = activityTime(entry) ?? 0;
    if (shownTop.length === count && compareRankedFields(urgency, at, entry.sessionId, shownTop[count - 1]!) >= 0) {
      continue;
    }
    if (!entry.spawnedBy) {
      insertBounded(shownTop, count, { entry, urgency, at, index: i });
    } else {
      spawnedCandidates.push({ entry, urgency, at, index: i });
    }
  }
  if (spawnedCandidates.length === 0) return shownTop.map((ranked) => ranked.entry);
  const parents = new Set<string>();
  for (let i = 0; i < shownTop.length; i += 1) parents.add(shownTop[i]!.entry.sessionId);
  const merged = [...shownTop];
  for (let i = 0; i < spawnedCandidates.length; i += 1) {
    const candidate = spawnedCandidates[i]!;
    if (merged.length === count) {
      const last = merged[count - 1]!;
      const cmp = compareRankedFields(candidate.urgency, candidate.at, candidate.entry.sessionId, last);
      if (cmp > 0 || (cmp === 0 && candidate.index >= last.index)) continue;
    }
    if (folded(candidate.entry, parents)) continue;
    insertBounded(merged, count, candidate);
  }
  return merged.map((ranked) => ranked.entry);
}

/// A chat the recent rows may list: listed, with something sent.
const recentEligible = (entry: AcpmuxSessionEntry) => listed(entry) && !entry.unsent;
/// Recent rows' order (``recentSessions``): chats waiting on the person first, then newest.
const recentRank = (a: AcpmuxSessionEntry, b: AcpmuxSessionEntry) =>
  (sessionMark(a, false) === "input" ? 0 : 1) - (sessionMark(b, false) === "input" ? 0 : 1) ||
  (activityTime(b) ?? 0) - (activityTime(a) ?? 0) ||
  a.sessionId.localeCompare(b.sessionId);
const normalized = (session: AcpmuxSnapshot["sessions"][number]) =>
  normalizedSessionEntry(session as AcpmuxSessionEntry & Record<string, unknown>);

/// The first `room` chats in recent order, and whether that is every eligible chat. A list length change rebuilds this; at 11k chats a full `recentRank` sort (reading `sessionMark` per compare) cost 3 ms, so one pass keeping the best `room` gives the same result (test/new-tab-chat-list-dsa.test.ts, vs `recentTopBySort`).
export function recentTop(
  sessions: readonly AcpmuxSnapshot["sessions"][number][],
  room: number,
): { top: AcpmuxSessionEntry[]; complete: boolean } {
  const top: Ranked[] = [];
  let eligibleCount = 0;
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = normalized(sessions[i]!);
    if (!recentEligible(entry)) continue;
    eligibleCount += 1;
    if (room <= 0) continue;
    const urgency = sessionMark(entry, false) === "input" ? 0 : 1;
    const at = activityTime(entry) ?? 0;
    if (top.length === room && compareRankedFields(urgency, at, entry.sessionId, top[room - 1]!) >= 0) continue;
    insertBounded(top, room, { entry, urgency, at, index: i });
  }
  return { top: top.map((ranked) => ranked.entry), complete: eligibleCount <= room };
}

/// The old full sort of eligible chats: `recentTop`'s oracle.
export function recentTopBySort(
  sessions: readonly AcpmuxSnapshot["sessions"][number][],
  room: number,
): { top: AcpmuxSessionEntry[]; complete: boolean } {
  const all = sessions.map(normalized).filter(recentEligible).sort(recentRank);
  return { top: all.slice(0, room), complete: all.length <= room };
}

/// ``recentSessions`` kept at the cost of changed chats: holds the first `room` chats in recent order, and an in-place list (sessionIndex.ts `noteReplaced`) only moves changed chats in or within it, so a working chat's event is O(room). A chat leaving the held ones, falling back, a list of another length, or a held part too folded to fill the rows sorts again.
export class RecentChats {
  private last: readonly AcpmuxSnapshot["sessions"][number][] | undefined;
  private top: AcpmuxSessionEntry[] = [];
  /// The held chats are every chat the rows may list.
  private complete = true;
  private shown: AcpmuxSessionEntry[] = [];

  constructor(
    private readonly count = RECENT_COUNT,
    private readonly room = 64,
  ) {}

  of(sessions: readonly AcpmuxSnapshot["sessions"][number][]): AcpmuxSessionEntry[] {
    if (sessions === this.last) return this.shown;
    const previous = this.last;
    const replaced = previous && previous.length === sessions.length ? replacedSince(previous, sessions) : undefined;
    this.last = sessions;
    const patched = replaced ? this.patch(previous!, sessions, replaced) : false;
    if (patched === "same") return this.shown;
    if (!patched) ({ top: this.top, complete: this.complete } = recentTop(sessions, this.room));
    const shown = recentSessions(this.top, this.count);
    // Rows come from the held chats only if the parents they fold under (first `count` non-children) and the rows are all held; else read every chat.
    let enough = this.complete;
    if (!enough && shown.length >= this.count) {
      let nonSpawned = 0;
      for (let i = 0; i < this.top.length; i += 1) {
        if (!this.top[i]!.spawnedBy) {
          nonSpawned += 1;
          if (nonSpawned >= this.count) {
            enough = true;
            break;
          }
        }
      }
    }
    this.shown = enough ? shown : recentSessions(sessions, this.count);
    return this.shown;
  }

  /// Applies chats replaced at `positions` to the held ones: "same" if none is held or comes in, false if a whole sort is needed.
  private patch(
    previous: readonly AcpmuxSnapshot["sessions"][number][],
    sessions: readonly AcpmuxSnapshot["sessions"][number][],
    positions: readonly number[],
  ): boolean | "same" {
    let changed = false;
    for (let p = 0; p < positions.length; p += 1) {
      const position = positions[p]!;
      const before = previous[position];
      const after = sessions[position];
      if (!before || !after) return false;
      const was = normalized(before);
      const now = normalized(after);
      if (was.sessionId !== now.sessionId) return false;
      let held = -1;
      for (let i = 0; i < this.top.length; i += 1) {
        if (this.top[i]!.sessionId === now.sessionId) {
          held = i;
          break;
        }
      }
      if (held >= 0) {
        if (!recentEligible(now)) {
          if (!this.complete) return false;
          this.top.splice(held, 1);
        } else {
          // Falling back past the held last needs the chats after it.
          if (!this.complete && recentRank(now, this.top[held]!) > 0) return false;
          this.top[held] = now;
          let at = held;
          while (at > 0 && recentRank(now, this.top[at - 1]!) < 0) {
            this.top[at] = this.top[at - 1]!;
            at -= 1;
          }
          while (at + 1 < this.top.length && recentRank(this.top[at + 1]!, now) < 0) {
            this.top[at] = this.top[at + 1]!;
            at += 1;
          }
          this.top[at] = now;
        }
        changed = true;
        continue;
      }
      if (!recentEligible(now)) continue;
      const last = this.top[this.top.length - 1];
      if (!this.complete && last && recentRank(now, last) > 0) continue;
      let at = this.top.length;
      if (at === this.room) {
        this.complete = false;
        at -= 1;
      }
      while (at > 0 && recentRank(now, this.top[at - 1]!) < 0) {
        this.top[at] = this.top[at - 1]!;
        at -= 1;
      }
      this.top[at] = now;
      changed = true;
    }
    return changed ? true : "same";
  }
}

/// "now", "5m", "3h", "2d": the card's age, compact like the sidebar's.
export function ageLabel(updatedAt: number | undefined, now = Date.now(), t: Translate = translate): string {
  return ageWithDate(
    updatedAt,
    now,
    (_, translate, elapsedMs) => {
      // Rounded, as this card always was; the date switch is ageWithDate's.
      const minutes = Math.round(elapsedMs / 60_000);
      if (minutes < 1) return translate("age.now");
      if (minutes < 60) return translate("age.minutes", { n: minutes });
      const hours = Math.round(minutes / 60);
      return hours < 24 ? translate("age.hours", { n: hours }) : translate("age.days", { n: Math.round(hours / 24) });
    },
    t,
  );
}

const AGE_MINUTE = 60_000;
const AGE_DATE_AFTER_MINUTES = 7 * 24 * 60;

/// First shared wall-clock minute where `ageLabel(updatedAt, …)` changes (clock.ts useLabelClock); an unchanged "3h" minute wakes no label. Past a week the date is fixed.
export function nextAgeLabel(updatedAt: number, now: number): number {
  if (!Number.isFinite(updatedAt) || !updatedAt) return Infinity;
  const elapsed = Math.max(0, now - updatedAt);
  if (Math.floor(elapsed / AGE_MINUTE) >= AGE_DATE_AFTER_MINUTES) return Infinity;
  // ageLabel rounds; `round(x / size) >= n` once x reaches (n - 0.5) * size.
  const minutes = Math.round(elapsed / AGE_MINUTE);
  const hours = Math.round(minutes / 60);
  const nextMinutes =
    minutes < 60 ? minutes + 1 : hours < 24 ? 60 * hours + 30 : 60 * (24 * Math.round(hours / 24) + 12) - 30;
  const change = Math.min((nextMinutes - 0.5) * AGE_MINUTE, AGE_DATE_AFTER_MINUTES * AGE_MINUTE);
  return Math.max(now + AGE_MINUTE, Math.ceil((updatedAt + change) / AGE_MINUTE) * AGE_MINUTE);
}
