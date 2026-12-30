// The new tab screen's pure state (variant B, plans/cmux-next/new-tab.md sections 3-4): field
// rows for the typed text, the `!` conversion and chat cards. No React, no host.
import { intl } from "../../../ui/intl";
import { withoutInlineTokens } from "../attachments";
import type { AcpmuxSnapshot } from "../model";
import { ageLabel, recentSessions } from "../newTabModel";
import {
  EMPTY_OMNIBAR,
  foldedScore,
  foldedTexts,
  isWordBoundaryBefore,
  matchScore,
  omnibarRows,
  stripUrlPrefix,
  type OmnibarAction,
  type OmnibarContext,
  type OmnibarProfile,
  type OmnibarRow,
} from "../omnibar";
import { activityTime, listed, normalizedSessionEntry, sessionMark, type AcpmuxSessionEntry } from "../sessionList";
import { classifyNewTabInput, TERMINAL_PREFIX, type NewTabIntent } from "../newTabIntent";
import { resumeReference } from "../resumeCommand";
import { commandLikeness, isMultiline } from "./commandIntent";
import { type Translate, translate } from "../i18n";
import type { DeviceChat } from "./deviceChats";
import type { HarnessIconSpec } from "../../shared/harnessIcons";
import { DEFAULT_SUGGESTION_ORDER, type SuggestionOrder } from "./suggestionOrder";
import type { ScreenSections } from "./templates";
import { TOP_SITES } from "./topSites";
import { translateNewTab, type NewTabTranslate } from "./strings";
import { type FolderListing, launchRows, type LaunchAgent, type LaunchRow } from "./launchRows";

export type ScreenAgent = { id: string; name: string };

/// A row in the field's popover (omnibar, Leo 2026-10-12, over cx-e2aa's addresses-only rows): URL
/// completions, matching tabs and workspaces, "Search the web for …", "Ask <agent>". The top row is Return's.
export type ScreenRow =
  /// Search the web for `text` (the browser's search engine).
  | { type: "search"; text: string }
  | { type: "create"; kind: "terminal" | "browser" | "chat"; title: string }
  /// Load `url` (what `text` resolved to, or a top site that completes it).
  | { type: "open"; url: string; text: string }
  /// An open tab; `url` is a browser tab's page as `canonicalAddress` gives it.
  | { type: "tab"; id: string; title: string; detail?: string; icon?: string; url?: string }
  | { type: "workspace"; id: string; title: string; detail?: string }
  | { type: "history"; url: string; title?: string; icon?: string }
  /// A Commands palette action (Cmd-Shift-P) the host runs (`app.action`); `detail` is its section.
  | { type: "action"; id: string; title: string; detail?: string; keycaps?: string[]; symbol?: string }
  /// The text as a prompt to `harness`, named `agent` (its `model` when known).
  /// `mark`: the mark the row draws when it is not its harness's (the plan's included model shows its provider,
  /// Particle, while Claude Code runs it; cloudV2Inference.ts).
  | { type: "ask"; text: string; harness: string; agent: string; model?: string; mark?: string }
  /// Open in Profile… (Lawrence 2026-11-05): the field becomes a search of every browser profile,
  /// for the address `url` that `text` resolved to (``profileRows``).
  | { type: "inProfile"; url: string; text: string }
  /// Open `url` in a profile made for it: named `name` (the profile search), else the host's next
  /// default name ("Profile 3").
  | { type: "newProfile"; url: string; name?: string }
  /// Open `url` in the browser profile `id` (a row of the profile search).
  | { type: "profile"; url: string; id: string; name: string; color?: string }
  /// Start an agent in a folder (launchRows.ts): "Codex in ~/fun/cmux".
  | LaunchRow
  /// Run `command` in a terminal in the page's folder, as `!command` does (commandIntent.ts).
  | { type: "run"; command: string }
  /// Resume the chat `ref` names (resumeCommand.ts `resumeReference`): `/resume <ref>`, a pasted
  /// session id, `claude --resume <id>`. It runs `/resume <ref>`, the chat composer's command.
  | { type: "resume"; ref: string };

/// The omnibar's optional agent sources: folders and agents to start, and the disk's answer for a
/// typed path (``FolderListing``). No chats: the sidebar and All chats find them (Lucas 2026-11-18).
export type ScreenAgentSources = {
  translate?: NewTabTranslate;
  create?: readonly ("terminal" | "browser" | "chat")[];
  folders?: readonly string[];
  agents?: readonly LaunchAgent[];
  defaultAgent?: string;
  listing?: FolderListing;
};

/// Groups used to rank suggestions before the web search.
export type ScreenSection = "lead" | "open" | "start" | "pages" | "actions" | "web";

/// The group a suggestion belongs to.
export function rowSection(row: ScreenRow): ScreenSection {
  switch (row.type) {
    case "tab":
    case "workspace":
      return "open";
    case "launch":
      return "start";
    case "history":
      return "pages";
    case "action":
    case "create":
      return "actions";
    case "search":
      return "web";
    default:
      return "lead";
  }
}

/// The web search row searches the draft's words as `words` reads them, never an attachment's token
/// (#41016). A draft of attachments alone searches nothing.
export function searchWords(rows: readonly ScreenRow[], words: (text: string) => string): ScreenRow[] {
  const out: ScreenRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.type !== "search") {
      out.push(row);
      continue;
    }
    const text = words(row.text).trim();
    if (text) out.push({ ...row, text });
  }
  return out;
}

/// Rows for a draft with staged files: Ask rows only (Lucas 2026-11-26); a file goes to an agent.
export function attachedRows(rows: readonly ScreenRow[]): ScreenRow[] {
  return rows.filter((row) => row.type === "ask");
}

/// Rows for a draft using a skill or command: Ask rows (Lucas 2026-11-26) and the chat `/resume <ref>`
/// names. The draft is for an agent, so no file, address, search, tab or shell rows.
export function commandRows(rows: readonly ScreenRow[]): ScreenRow[] {
  return rows.filter((row) => row.type === "ask" || row.type === "resume");
}

/// The agent the Ask row names.
export type ScreenAsk = { harness: string; agent: string; model?: string; mark?: string };

/// Open tabs, workspaces and visited pages shown under Ask.
export const MAX_MATCH_ROWS = 4;
/// Every row, the web search and Ask included.
export const MAX_SUGGESTIONS = 8;
/// Addresses that complete the typed word ("reddit" to reddit.com).
export const MAX_COMPLETIONS = 3;
/// Shortest word an address completes: "go" or "no" stays a prompt.
const MIN_COMPLETION_LENGTH = 3;
/// Agent starts for text naming no agent (a path, a folder): the best two; named ("codex cmux")
/// they lead, up to launchRows' cap.
export const MAX_UNNAMED_LAUNCH_ROWS = 2;
/// Commands palette actions shown under the matches.
export const MAX_ACTION_ROWS = 3;
/// Chat cards under the field.
export const CHAT_CARD_COUNT = 3;

/// The catalog's agents in order, the remembered one first.
export function orderedAgents(agents: readonly ScreenAgent[], lastAgent?: string): ScreenAgent[] {
  const remembered = agents.find((agent) => agent.id === lastAgent);
  const rest = agents.filter((agent) => agent !== remembered);
  return remembered ? [remembered, ...rest] : rest;
}

/// The agent a prompt goes to before the user picks: the remembered one, else the first installed.
export function defaultHarness(agents: readonly ScreenAgent[], lastAgent?: string): string | undefined {
  return orderedAgents(agents, lastAgent)[0]?.id;
}

/// The matches the `minimal` order shows.
export const MINIMAL_MATCH_ROWS = 3;
/// Shorter text matches a name only at its start or a word's ("ff" is not "diffviewer").
const SUBSTRING_MATCH_LENGTH = 3;

/// Suggestions for the typed text; creation commands only when their names match.
export function screenRows(
  text: string,
  context: {
    omnibar: OmnibarContext;
    home?: string;
    ask?: ScreenAsk;
    order?: SuggestionOrder;
  } & ScreenAgentSources,
): ScreenRow[] {
  const intent =
    typingPort(text, context.home) ?? classifyNewTabInput(text, context.home ? { home: context.home } : {});
  return withProfileRows(navigationRows(text, intent, context), text, intent, context);
}

/// A typed web address gets Open in Profile… (with several profiles) and Open in New Profile under
/// its open row, when the host names profiles. Files, searches and prompts get none.
function withProfileRows(
  rows: ScreenRow[],
  text: string,
  intent: NewTabIntent,
  context: { omnibar: OmnibarContext; home?: string },
) {
  const profiles = context.omnibar.profiles;
  if (!profiles || !rows.length) return rows;
  if (intent.kind !== "url" || !HTTP_SCHEME_RE.test(intent.url)) return rows;
  const url = intent.url;
  const address = canonicalAddress(url);
  // Under the address's own row: its open row, or the open tab showing that page.
  const at = rows.findIndex(
    (row) => (row.type === "open" && row.url === url) || (row.type === "tab" && row.url === address),
  );
  const extra: ScreenRow[] = [
    ...(profiles.length > 1 ? [{ type: "inProfile", url, text: text.trim() } as const] : []),
    { type: "newProfile", url },
  ];
  const after = at < 0 ? 0 : at + 1;
  return [...rows.slice(0, after), ...extra, ...rows.slice(after)];
}

/// Rows for `query` (Open in Profile…): profiles whose name matches, best first (prefix, word start,
/// inside or in-order letters: "pnl" finds "Personal"), ties in the profiles' order; empty lists all.
/// Last, a new profile for `url`: named `query` if unused, else the host's default name.
export function profileRows(query: string, url: string, profiles: readonly OmnibarProfile[]): ScreenRow[] {
  const needle = query.trim();
  const folded = needle.toLocaleLowerCase();
  let taken = false;
  const scored: { profile: OmnibarProfile; index: number; score: number }[] = [];
  for (let i = 0; i < profiles.length; i += 1) {
    const profile = profiles[i]!;
    if (!taken && profile.name.trim().toLocaleLowerCase() === folded) taken = true;
    const score = needle ? profileScore(needle, profile.name) : 1;
    if (score > 0) scored.push({ profile, index: i, score });
  }
  scored.sort((a, b) => b.score - a.score || a.index - b.index);
  const out: ScreenRow[] = [];
  for (let i = 0; i < scored.length; i += 1) {
    const profile = scored[i]!.profile;
    out.push(
      profile.color
        ? { type: "profile", url, id: profile.id, name: profile.name, color: profile.color }
        : { type: "profile", url, id: profile.id, name: profile.name },
    );
  }
  out.push(needle && !taken ? { type: "newProfile", url, name: needle } : { type: "newProfile", url });
  return out;
}

/// How well `needle` names profile `name`: 3 prefix, 2 word start, 1 inside a word, 0.5 letters in
/// order ("wrk" for "Work"), else 0.
function profileScore(needle: string, name: string): number {
  const score = matchScore(needle, name);
  if (score > 0) return score;
  const hay = name.toLocaleLowerCase();
  const lowered = needle.toLocaleLowerCase();
  let at = 0;
  for (const letter of lowered) {
    if (letter.trim().length === 0) continue;
    at = hay.indexOf(letter, at);
    if (at < 0) return 0;
    at += 1;
  }
  return 0.5;
}

/// An address with its port still to come (`localhost:`): keeps the row it had a key ago so rows
/// don't jump while the port is typed (28 px down, up, down; agent-pane.new-tab#create-strip-narrow).
function typingPort(text: string, home?: string): { kind: "url"; url: string } | undefined {
  const trimmed = text.trim();
  if (!trimmed.endsWith(":") || trimmed.endsWith("::")) return undefined;
  const intent = classifyNewTabInput(trimmed.slice(0, -1), home ? { home } : {});
  return intent.kind === "url" && !intent.url.startsWith("file:") ? intent : undefined;
}

function navigationRows(
  text: string,
  intent: NewTabIntent,
  context: { omnibar: OmnibarContext; home?: string; ask?: ScreenAsk; order?: SuggestionOrder } & ScreenAgentSources,
): ScreenRow[] {
  // A pairing link offers nothing: no search, Ask, address or create row.
  if (intent.kind === "none" || intent.kind === "terminal" || intent.kind === "refused") return [];
  // A chat to resume leads (user 2026-11-20: "resuming claude sessions needs to 'just work'"). Typed
  // as `/resume <ref>` it is the one row: Ask would run the same command.
  const resumeRef = resumeReference(text);
  const resume: ScreenRow[] = resumeRef ? [{ type: "resume", ref: resumeRef }] : [];
  if (resume.length && text.trim().startsWith("/")) return resume;
  return [...resume, ...typedRows(text, intent, context)].slice(0, resume.length ? MAX_SUGGESTIONS : undefined);
}

function createActionId(kind: "terminal" | "browser" | "chat"): string {
  return kind === "terminal" ? "newSurface" : kind === "browser" ? "openBrowser" : "palette.newAgentChat";
}

/// Rows for typed text that is not only a chat to resume.
function typedRows(
  text: string,
  intent: Exclude<NewTabIntent, { kind: "none" | "terminal" | "refused" }>,
  context: { omnibar: OmnibarContext; home?: string; ask?: ScreenAsk; order?: SuggestionOrder } & ScreenAgentSources,
): ScreenRow[] {
  const order = context.order ?? DEFAULT_SUGGESTION_ORDER;
  const query = text.trim();
  const ask: ScreenRow[] = context.ask ? [{ type: "ask", text: query, ...context.ask }] : [];
  // Many lines are a prompt (Lucas 2026-11-17): Ask alone.
  if (intent.kind === "prompt" && isMultiline(query)) return ask;
  // A shell command gets a Run row: first when it reads as one (`ls`, `git status`), second when
  // it may be words (`open the settings`), after an agent's starts for its bare name (`claude`).
  const agentIds = context.agents
    ? foldedTexts(context.agents, "agentIds", (list) => list.map((agent) => agent.id))
    : EMPTY_STRINGS;
  const likeness =
    intent.kind === "prompt"
      ? commandLikeness(query, {
          agents: agentIds,
          recent: context.omnibar.commands,
        })
      : "prose";
  const run: ScreenRow[] = likeness === "prose" ? [] : [{ type: "run", command: query }];
  const createKinds = context.create;
  let actions: ScreenRow[];
  if (createKinds && createKinds.length > 0) {
    const createQuery = withoutInlineTokens(query).trim();
    const t = context.translate ?? translateNewTab;
    const actionIndex = context.omnibar.actions?.length ? getPreparedActions(context.omnibar.actions) : undefined;
    const creates: ScreenRow[] = [];
    const replaced = new Set<string>();
    for (let i = 0; i < createKinds.length; i += 1) {
      const kind = createKinds[i]!;
      const id = createActionId(kind);
      replaced.add(id);
      const label = t(`create.${kind}`);
      const action = actionIndex?.byId.get(id);
      const title = action?.title ?? label;
      const score = matchScore(
        createQuery,
        title,
        label,
        kind === "terminal" ? "new terminal tab" : "",
        ...(action?.keywords ?? EMPTY_STRINGS),
      );
      if (score >= 2 || (score > 0 && createQuery.length >= SUBSTRING_MATCH_LENGTH)) {
        creates.push({ type: "create", kind, title });
      }
    }
    const rawActions = actionRows(query, context.omnibar, MAX_ACTION_ROWS + replaced.size);
    actions = creates;
    for (let i = 0; i < rawActions.length && actions.length < MAX_ACTION_ROWS; i += 1) {
      const row = rawActions[i]!;
      if (row.type !== "action" || !replaced.has(row.id)) actions.push(row);
    }
    if (actions.length > MAX_ACTION_ROWS) actions.length = MAX_ACTION_ROWS;
  } else {
    actions = actionRows(query, context.omnibar, MAX_ACTION_ROWS);
  }
  const search: ScreenRow[] =
    intent.kind === "url" && intent.url.startsWith("file:") ? [] : [{ type: "search", text: query }];
  const open: ScreenRow[] = intent.kind === "url" ? [{ type: "open", url: intent.url, text: query }] : [];
  const completed = completions(query, context.omnibar);
  const rawFound: ScreenRow[] = [];
  if (open.length > 0) rawFound.push(open[0]!);
  for (let i = 0; i < completed.length; i += 1) rawFound.push(completed[i]!);
  const matched = matches(query, context.omnibar);
  for (let i = 0; i < matched.length; i += 1) rawFound.push(matched[i]!);
  const found = suggestions(rawFound, context.omnibar);
  // Leads above Ask: the address, the page a site's whole name or host-like word completes
  // ("reddit", "reddit.c"; "reddi" or "app" ask), or a tab or workspace named exactly that.
  const addressTop = open.length > 0 || namesSite(query, completed[0]);
  const top = addressTop ? found[0] : exactMatch(query, found, context.omnibar);
  const rest = top ? found.filter((row) => row !== top) : found;
  const cap = order === "minimal" ? MINIMAL_MATCH_ROWS : MAX_MATCH_ROWS;
  // Open tabs and workspaces, then agent starts, then visited pages, each ranked inside itself.
  // An agent named with a folder ("codex ~/fun/cmux") leads, but never over an address or exact name
  // ("claude" completing to claude.ai, a workspace named "codex").
  const agentFound = agentRows(query, context);
  const agent = top && agentFound.named ? { ...agentFound, named: false } : agentFound;
  const named = agent.named ? agent.launch : [];
  // Order before the sections: a sure command, named starts, then the lead (address or exact name,
  // Ask; web search with no agent). An agent's folder start and an exact tab or workspace keep Return over Run.
  const searchLeads = !ask.length && !top;
  const lead = searchLeads
    ? search
    : !ask.length
      ? [top!]
      : top
        ? order === "chat"
          ? [...ask, top]
          : [top, ...ask]
        : ask;
  const runLeads = (likeness === "command" || likeness === "agent") && !named.length && !(top && !addressTop);
  const head = runLeads
    ? [...run, ...lead]
    : named.length
      ? [...named, ...run, ...lead]
      : [...lead.slice(0, 1), ...run, ...lead.slice(1)];
  // The rows below share what is left of MAX_SUGGESTIONS (search counts): one per section in turn so
  // no section pushes out the others, each in its own order. Tabs, workspaces and pages share one cap.
  const kept = ranked(rest, context.omnibar.uses).slice(0, cap);
  const openKept: ScreenRow[] = [];
  const otherKept: ScreenRow[] = [];
  for (let i = 0; i < kept.length; i += 1) {
    const row = kept[i]!;
    if (rowSection(row) === "open") openKept.push(row);
    else otherKept.push(row);
  }
  const below = share(
    [openKept, agent.named ? [] : agent.launch.slice(0, MAX_UNNAMED_LAUNCH_ROWS), otherKept],
    MAX_SUGGESTIONS - head.length - search.length,
  );
  // No agent to ask: a question or word is searched; an address still opens first.
  return [...head, ...below, ...actions, ...(searchLeads ? [] : search)];
}

/// Up to `room` rows from `sections`, one per section in turn, listed section by section.
function share(sections: readonly (readonly ScreenRow[])[], room: number): ScreenRow[] {
  const counts: number[] = [];
  for (let i = 0; i < sections.length; i += 1) counts.push(0);
  for (let taken = 0, more = true; more && taken < room;) {
    more = false;
    for (let index = 0; index < sections.length && taken < room; index += 1) {
      if (counts[index]! >= sections[index]!.length) continue;
      counts[index]! += 1;
      taken += 1;
      more = true;
    }
  }
  const out: ScreenRow[] = [];
  for (let index = 0; index < sections.length; index += 1) {
    const rows = sections[index]!;
    const take = counts[index]!;
    for (let j = 0; j < take; j += 1) out.push(rows[j]!);
  }
  return out;
}

/// The agent starts the text names (launchRows.ts); `named` when it named an agent, so they lead.
function agentRows(
  query: string,
  context: ScreenAgentSources & { home?: string },
): { launch: ScreenRow[]; named: boolean } {
  if (!context.agents?.length) return { launch: [], named: false };
  const launch = launchRows(query, {
    agents: context.agents,
    folders: context.folders ?? [],
    ...(context.defaultAgent ? { defaultAgent: context.defaultAgent } : {}),
    ...(context.home ? { home: context.home } : {}),
    ...(context.listing ? { listing: context.listing } : {}),
  });
  return { launch: launch.rows, named: launch.named && launch.rows.length > 0 };
}

const EMPTY_STRINGS: readonly string[] = [];
const ACTION_INDEX_MIN_SIZE = 32;
const TOP_K_DIRECT_LIMIT = 16;

type PreparedActionIndex = {
  texts: readonly (readonly string[])[];
  useKeys: readonly string[];
  byId: ReadonlyMap<string, OmnibarAction>;
  wordStart1: ReadonlyMap<number, readonly number[]> | undefined;
  wordStart2: ReadonlyMap<number, readonly number[]> | undefined;
  trigrams: ReadonlyMap<string, readonly number[]> | undefined;
};

function pushUniqueIndex<K>(map: Map<K, number[]>, key: K, actionIndex: number): void {
  const list = map.get(key);
  if (list === undefined) {
    map.set(key, [actionIndex]);
  } else if (list[list.length - 1] !== actionIndex) {
    list.push(actionIndex);
  }
}

function buildActionIndex(list: readonly OmnibarAction[]): PreparedActionIndex {
  const n = list.length;
  const texts: string[][] = [];
  const useKeys: string[] = [];
  const byId = new Map<string, OmnibarAction>();
  const indexed = n > ACTION_INDEX_MIN_SIZE;
  const wordStart1 = indexed ? new Map<number, number[]>() : undefined;
  const wordStart2 = indexed ? new Map<number, number[]>() : undefined;
  const trigrams = indexed ? new Map<string, number[]>() : undefined;

  for (let i = 0; i < n; i += 1) {
    const action = list[i]!;
    if (!byId.has(action.id)) byId.set(action.id, action);
    useKeys.push(`action:${action.id}`);
    const kw = action.keywords;
    const folded: string[] = [action.title.toLowerCase()];
    for (let k = 0; k < kw.length; k += 1) folded.push(kw[k]!.toLowerCase());
    texts.push(folded);

    if (indexed) {
      for (let t = 0; t < folded.length; t += 1) {
        const text = folded[t]!;
        const len = text.length;
        for (let pos = 0; pos < len; pos += 1) {
          if (pos === 0 || isWordBoundaryBefore(text, pos - 1)) {
            const c0 = text.charCodeAt(pos);
            pushUniqueIndex(wordStart1!, c0, i);
            if (pos + 1 < len) {
              pushUniqueIndex(wordStart2!, (c0 << 16) | text.charCodeAt(pos + 1), i);
            }
          }
        }
        const maxTri = len - 3;
        for (let pos = 0; pos <= maxTri; pos += 1) {
          pushUniqueIndex(trigrams!, text.slice(pos, pos + 3), i);
        }
      }
    }
  }
  return { texts, useKeys, byId, wordStart1, wordStart2, trigrams };
}

function getPreparedActions(actions: readonly OmnibarAction[]): PreparedActionIndex {
  return foldedTexts(actions, "actionIndex", buildActionIndex);
}

function toActionRow(action: OmnibarAction): ScreenRow {
  return {
    type: "action",
    id: action.id,
    title: action.title,
    ...(action.detail ? { detail: action.detail } : {}),
    ...(action.keycaps ? { keycaps: action.keycaps } : {}),
    ...(action.symbol ? { symbol: action.symbol } : {}),
  };
}

/// Commands palette actions the text names, best first (palette order breaks ties): a title or
/// keyword starting with it, or for 3+ characters containing it.
export function actionRows(query: string, omnibar: OmnibarContext, limit = MAX_ACTION_ROWS): ScreenRow[] {
  const actions = omnibar.actions;
  if (!actions || !actions.length || !query || limit <= 0) return [];
  const needle = query.trim().toLowerCase();
  if (!needle) return [];
  const minScore = query.length >= SUBSTRING_MATCH_LENGTH ? 1 : 2;
  // Titles, keywords and inverted posting lists computed once per list, not per key (2,000 actions: foldedTexts).
  const prepared = getPreparedActions(actions);

  let candidates: readonly number[] | undefined;
  if (prepared.trigrams && needle.length >= 3) {
    const lastStart = needle.length - 3;
    for (let pos = 0; ; pos += 3) {
      const start = pos > lastStart ? lastStart : pos;
      const list = prepared.trigrams.get(needle.slice(start, start + 3));
      if (list === undefined) return [];
      if (candidates === undefined || list.length < candidates.length) {
        candidates = list;
        if (candidates.length === 1) break;
      }
      if (start === lastStart) break;
    }
  } else if (prepared.wordStart1 && minScore === 2) {
    if (needle.length === 1) {
      candidates = prepared.wordStart1.get(needle.charCodeAt(0));
      if (candidates === undefined) return [];
    } else if (needle.length === 2) {
      candidates = prepared.wordStart2!.get((needle.charCodeAt(0) << 16) | needle.charCodeAt(1));
      if (candidates === undefined) return [];
    }
  }

  const uses = omnibar.uses;
  const hasUses = uses !== undefined;
  const { texts, useKeys } = prepared;
  const count = candidates !== undefined ? candidates.length : actions.length;

  // Small limit (3 or 6 in the omnibar): keep only the top `limit` entries directly in sorted order
  // with zero full-list array allocations or O(N log N) sorting.
  if (limit <= TOP_K_DIRECT_LIMIT) {
    const topIdx: number[] = [];
    const topScore: number[] = [];
    const topUsed: number[] = [];
    for (let c = 0; c < count; c += 1) {
      const actionIndex = candidates !== undefined ? candidates[c]! : c;
      const folded = texts[actionIndex]!;
      let best = 0;
      for (let t = 0; t < folded.length; t += 1) {
        const s = foldedScore(needle, folded[t]!);
        if (s > best) {
          best = s;
          if (best === 3) break;
        }
      }
      if (best < minScore) continue;
      const len = topIdx.length;
      let used = 0;
      if (len === limit) {
        const worstScore = topScore[limit - 1]!;
        if (best < worstScore) continue;
        if (best === worstScore) {
          if (!hasUses) continue;
          used = uses[useKeys[actionIndex]!] ?? 0;
          if (used <= topUsed[limit - 1]!) continue;
        } else if (hasUses) {
          used = uses[useKeys[actionIndex]!] ?? 0;
        }
      } else if (hasUses) {
        used = uses[useKeys[actionIndex]!] ?? 0;
      }
      // Insert in descending (score, used), ascending index order (actionIndex strictly increases).
      let pos = len < limit ? len : limit - 1;
      while (pos > 0) {
        const ps = topScore[pos - 1]!;
        if (best > ps || (best === ps && used > topUsed[pos - 1]!)) {
          topIdx[pos] = topIdx[pos - 1]!;
          topScore[pos] = ps;
          topUsed[pos] = topUsed[pos - 1]!;
          pos -= 1;
        } else {
          break;
        }
      }
      topIdx[pos] = actionIndex;
      topScore[pos] = best;
      topUsed[pos] = used;
      if (!hasUses && topIdx.length === limit && topScore[limit - 1] === 3) break;
    }
    const out: ScreenRow[] = [];
    for (let i = 0; i < topIdx.length; i += 1) out.push(toActionRow(actions[topIdx[i]!]!));
    return out;
  }

  const matched: { index: number; score: number; used: number }[] = [];
  for (let c = 0; c < count; c += 1) {
    const actionIndex = candidates !== undefined ? candidates[c]! : c;
    const folded = texts[actionIndex]!;
    let best = 0;
    for (let t = 0; t < folded.length; t += 1) {
      const s = foldedScore(needle, folded[t]!);
      if (s > best) {
        best = s;
        if (best === 3) break;
      }
    }
    if (best >= minScore) {
      matched.push({ index: actionIndex, score: best, used: hasUses ? (uses[useKeys[actionIndex]!] ?? 0) : 0 });
    }
  }
  matched.sort((a, b) => b.score - a.score || b.used - a.used || a.index - b.index);
  const take = Math.min(limit, matched.length);
  const out: ScreenRow[] = [];
  for (let i = 0; i < take; i += 1) out.push(toActionRow(actions[matched[i]!.index]!));
  return out;
}

/// Whether `query` is a site's whole first name or reads as a host, for completion `row`.
function namesSite(query: string, row: ScreenRow | undefined): boolean {
  if (!row || (row.type !== "open" && row.type !== "history")) return false;
  const needle = bareAddress(query.toLowerCase());
  return needle.includes(".") || canonicalAddress(row.url).toLowerCase().startsWith(`${needle}.`);
}

/// The row named exactly what was typed, any case: a workspace name first, then a tab by its title
/// as the host sent it, then a tab in a workspace of that name (a terminal tab titled "~").
export function exactMatch(query: string, rows: readonly ScreenRow[], omnibar: OmnibarContext): ScreenRow | undefined {
  if (!rows.length) return undefined;
  const needle = foldLocaleFast(query);
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.type === "workspace" && foldLocaleFast(row.title.trim()) === needle) return row;
  }
  const tabById = omnibar.tabs.length > 0 ? getPreparedTabs(omnibar.tabs).byId : undefined;
  let workspaceMatch: ScreenRow | undefined;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.type !== "tab") continue;
    const entry = tabById?.get(row.id);
    if (foldLocaleFast(row.title.trim()) === needle || (entry !== undefined && entry.titleTrimLower === needle)) {
      return row;
    }
    if (workspaceMatch === undefined && entry !== undefined && entry.workspaceTrimLower === needle) {
      workspaceMatch = row;
    }
  }
  return workspaceMatch;
}

/// The row Return takes before Down or Ctrl-N: the top one. A question with no agent has the web
/// search on top.
export function defaultSelection(rows: readonly ScreenRow[]): number {
  return rows[0] ? 0 : -1;
}

/// The row Return takes, the one path Return, Send and the composer's hint read: the highlighted
/// `current` of `rows`; list closed, the top of `suggested` ("reddit" opens reddit.com); none
/// highlighted, the top one if the text is an address. Staged files make Return send a prompt
/// unless the row asks (``attachedRows``). Undefined: send the text as a prompt.
export function returnRow(
  rows: readonly ScreenRow[],
  suggested: readonly ScreenRow[],
  current: number,
  context: { address: boolean; attachments: number },
): { row: ScreenRow | undefined; takes: boolean } {
  const list = rows.length ? rows : suggested;
  const opensTop = !rows.length || (current < 0 && context.address);
  const row = opensTop ? list[defaultSelection(list)] : rows[current];
  const takes = !!row && (context.attachments === 0 || row.type === "ask");
  return { row, takes };
}

/// The inline address completion accepted by Right or End. Only a top row that is an address
/// extending the typed prefix qualifies: an open result or a visited page (as Chrome's omnibox).
/// Other rows stay explicit picks. Accepting only fills the field. Pure, so the field and tests
/// share the rule.
export function inlineCompletion(text: string, rows: readonly ScreenRow[]): string | undefined {
  const query = text.trim();
  const row = rows[0];
  const completion =
    row?.type === "open"
      ? row.text
      : row?.type === "history"
        ? canonicalAddress(row.url)
        : row?.type === "launch"
          ? row.fill
          : undefined;
  if (!query || !completion || completion.length <= query.length) return undefined;
  if (!completion.toLocaleLowerCase().startsWith(query.toLocaleLowerCase())) return undefined;
  return completion;
}

/// Whether Return on `text` with no row is an address (never a prompt). A `/name` naming one of
/// the agent's `commands` is a prompt (newTabIntent.ts `commands`).
export function isAddress(text: string, home?: string, commands?: ReadonlySet<string>): boolean {
  return classifyNewTabInput(text, { ...(home ? { home } : {}), ...(commands ? { commands } : {}) }).kind === "url";
}

/// Whether `text` is refused outright (an old pairing link): never a prompt, search or address;
/// Return only shows the refusal.
export function pairingLinkRefused(text: string): boolean {
  return classifyNewTabInput(text).kind === "refused";
}

const HTTP_SCHEME_RE = /^https?:/i;
const ABOUT_SCHEME_RE = /^about:/i;
const FILE_SCHEME_RE = /^file:/i;
const URL_SCHEME_RE = /^[a-z][a-z0-9+.-]*:/i;
const CHALLENGE_PARAM_RE = /_challenge$|^__cf_chl_/i;
const WHITESPACE_RE = /\s/;
const NON_WORD_RE = /[^\p{L}\p{N}]/gu;

function foldLocaleFast(text: string): string {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 128) return text.toLocaleLowerCase();
  }
  return text.toLowerCase();
}

type PreparedTab = {
  row: Extract<ScreenRow, { type: "tab" }>;
  titleTrimLower: string;
  workspaceTrimLower: string | undefined;
};

type PreparedTabs = {
  byId: ReadonlyMap<string, PreparedTab>;
  byUrl: ReadonlyMap<string, Extract<ScreenRow, { type: "tab" }>>;
  navigable: OmnibarContext["tabs"];
};

function getPreparedTabs(tabs: OmnibarContext["tabs"]): PreparedTabs {
  return foldedTexts(tabs, "screenTabs", (list) => {
    const byId = new Map<string, PreparedTab>();
    const byUrl = new Map<string, Extract<ScreenRow, { type: "tab" }>>();
    const navigable: OmnibarContext["tabs"] = [];
    for (let i = 0; i < list.length; i += 1) {
      const tab = list[i]!;
      const row = tabRow(tab);
      if (!byId.has(tab.id)) {
        byId.set(tab.id, {
          row,
          titleTrimLower: foldLocaleFast(tab.title.trim()),
          workspaceTrimLower: tab.workspace !== undefined ? foldLocaleFast(tab.workspace.trim()) : undefined,
        });
      }
      if (row.url && !byUrl.has(row.url)) byUrl.set(row.url, row);
      if (!blankPage(tab.title) && !blankPage(tab.detail)) navigable.push(tab);
    }
    return { byId, byUrl, navigable };
  });
}

type PreparedHistoryEntry = {
  canonical: string;
  canonicalLower: string;
  title: string | undefined;
  icon: string | undefined;
  row: ScreenRow;
};

type PreparedHistory = {
  httpEntries: readonly PreparedHistoryEntry[];
  byUrl: ReadonlyMap<string, PreparedHistoryEntry>;
  navigable: OmnibarContext["history"];
};

function getPreparedHistory(history: OmnibarContext["history"]): PreparedHistory {
  return foldedTexts(history, "screenHistory", (list) => {
    const httpEntries: PreparedHistoryEntry[] = [];
    const byUrl = new Map<string, PreparedHistoryEntry>();
    const navigable: OmnibarContext["history"] = [];
    for (let i = 0; i < list.length; i += 1) {
      const entry = list[i]!;
      const canonical = canonicalAddress(entry.url);
      const row = historyRowCanonical(entry, canonical);
      const prepared: PreparedHistoryEntry = {
        canonical,
        canonicalLower: canonical.toLowerCase(),
        title: entry.title,
        icon: entry.icon,
        row,
      };
      if (HTTP_SCHEME_RE.test(entry.url)) httpEntries.push(prepared);
      if (!byUrl.has(entry.url)) byUrl.set(entry.url, prepared);
      if (!blankPage(entry.url)) navigable.push(entry);
    }
    return { httpEntries, byUrl, navigable };
  });
}

function matches(query: string, omnibar: OmnibarContext): ScreenRow[] {
  // Tabs, workspaces and pages compete for rows (no chat, folder or command). A blank-page tab or
  // visit is nowhere to go (it showed as "about:blank workspace-N").
  const tabsIdx = omnibar.tabs.length > 0 ? getPreparedTabs(omnibar.tabs) : undefined;
  const histIdx = omnibar.history.length > 0 ? getPreparedHistory(omnibar.history) : undefined;
  if (!tabsIdx?.navigable.length && !omnibar.workspaces.length && !histIdx?.navigable.length) return [];
  const navigable: OmnibarContext = {
    ...EMPTY_OMNIBAR,
    tabs: tabsIdx ? tabsIdx.navigable : EMPTY_OMNIBAR.tabs,
    workspaces: omnibar.workspaces,
    history: histIdx ? histIdx.navigable : EMPTY_OMNIBAR.history,
  };
  const rows = omnibarRows(query, "browser", navigable);
  const allowSubstring = query.length >= SUBSTRING_MATCH_LENGTH;
  const needle = allowSubstring ? "" : query.trim().toLowerCase();
  const out: ScreenRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.type !== "tab" && row.type !== "workspace" && row.type !== "history") continue;
    if (!allowSubstring && !rowMatchesWordStart(needle, row)) continue;
    if (row.type === "tab") {
      const cached = tabsIdx?.byId.get(row.id);
      if (cached) out.push(cached.row);
    } else if (row.type === "workspace") {
      out.push({ type: "workspace", id: row.id, title: row.title, ...(row.detail ? { detail: row.detail } : {}) });
    } else {
      const cached = histIdx?.byUrl.get(row.url);
      out.push(cached && cached.title === row.title && cached.icon === row.icon ? cached.row : historyRow(row));
    }
  }
  return out;
}

/// Whether `row` matches `needle` at prefix or word start (score >= 2), as omnibarRows reads it.
function rowMatchesWordStart(needle: string, row: OmnibarRow): boolean {
  if (!needle) return false;
  if (row.type === "tab" || row.type === "workspace") {
    return (
      foldedScore(needle, row.title.toLowerCase()) >= 2 ||
      (row.detail !== undefined && foldedScore(needle, row.detail.toLowerCase()) >= 2)
    );
  }
  if (row.type === "history") {
    return (
      (row.title !== undefined && foldedScore(needle, row.title.toLowerCase()) >= 2) ||
      foldedScore(needle, stripUrlPrefix(row.url).toLowerCase()) >= 2
    );
  }
  return false;
}

/// Visited pages, then top sites, whose address starts with the typed word.
function completions(query: string, omnibar: OmnibarContext): ScreenRow[] {
  if (query.length < MIN_COMPLETION_LENGTH || WHITESPACE_RE.test(query)) return [];
  const needle = bareAddress(query.toLowerCase());
  const out: ScreenRow[] = [];
  let seen: Set<string> | undefined;
  if (omnibar.history.length > 0) {
    const entries = getPreparedHistory(omnibar.history).httpEntries;
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      if (!entry.canonicalLower.startsWith(needle)) continue;
      if (seen === undefined) seen = new Set<string>();
      else if (seen.has(entry.canonical)) continue;
      seen.add(entry.canonical);
      out.push(entry.row);
      if (out.length === MAX_COMPLETIONS) return out;
    }
  }
  for (let i = 0; i < TOP_SITES.length; i += 1) {
    const site = TOP_SITES[i]!;
    if (!site.startsWith(needle)) continue;
    if (seen?.has(site)) continue;
    if (seen === undefined) seen = new Set<string>();
    seen.add(site);
    out.push({ type: "open", url: `https://${site}`, text: site });
    if (out.length === MAX_COMPLETIONS) break;
  }
  return out;
}

/// `about:blank` and the other internal pages.
function blankPage(text: string | undefined): boolean {
  return !!text && ABOUT_SCHEME_RE.test(text.trim());
}

/// `reddit.com/r/x` for `https://www.reddit.com/r/x/`: what two addresses compare by.
const BARE_URL_SCHEME_RE = /^https?:\/\//i;
const WWW_PREFIX_RE = /^www\./i;

function bareAddress(url: string): string {
  let out = url.replace(BARE_URL_SCHEME_RE, "").replace(WWW_PREFIX_RE, "");
  if (out.length > 0 && out.charCodeAt(out.length - 1) === 47) out = out.slice(0, -1);
  return out;
}

/// `reddit.com` for `https://www.reddit.com/?solution=<token>&utm_source=x#top`: what pages compare
/// by and rows show. Scheme, `www.`, fragment, trailing slash and tracking or one-off token
/// parameters go; parameters naming the page stay.
export function canonicalAddress(url: string): string {
  const text = url.trim();
  let parsed: URL;
  try {
    parsed = new URL(URL_SCHEME_RE.test(text) ? text : `https://${text}`);
  } catch {
    return bareAddress(text.toLowerCase());
  }
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") return text;
  let query = "";
  if (parsed.search.length > 1) {
    const parameters = [...parsed.searchParams];
    let challenge = false;
    for (let i = 0; i < parameters.length; i += 1) {
      if (CHALLENGE_PARAM_RE.test(parameters[i]![0])) {
        challenge = true;
        break;
      }
    }
    const kept: [string, string][] = [];
    for (let i = 0; i < parameters.length; i += 1) {
      const pair = parameters[i]!;
      const name = pair[0];
      if (!NOISE_PARAMETER.test(name) && !(challenge && CHALLENGE_ANSWER.test(name))) kept.push(pair);
    }
    if (kept.length > 0) query = new URLSearchParams(kept).toString();
  }
  const hostname = parsed.hostname;
  const hostBase = hostname.startsWith("www.") ? hostname.slice(4) : hostname;
  const host = parsed.port ? `${hostBase}:${parsed.port}` : hostBase;
  const pathname = parsed.pathname;
  let pathEnd = pathname.length;
  while (pathEnd > 0 && pathname.charCodeAt(pathEnd - 1) === 47) pathEnd -= 1;
  const cleanPath = pathEnd === pathname.length ? pathname : pathname.slice(0, pathEnd);
  return query ? `${host}${cleanPath}?${query}` : `${host}${cleanPath}`;
}

/// Parameters that only track the click or carry a bot check's one-off answer (reddit's
/// `?solution=…&js_challenge=1`). An id, list, query, commit or page token names the page: it stays.
const NOISE_PARAMETER =
  /^(utm_\w+|fbclid|gclid|dclid|gbraid|wbraid|msclkid|yclid|twclid|igshid|mc_[ce]id|_ga|_gl|_hsenc|_hsmi|mkt_tok|ref_src|ref_url|si|spm|\w*_challenge|__cf_chl_\w+)$/i;
/// A bot check's answer, noise only beside the check's own parameter.
const CHALLENGE_ANSWER = /^(solution|token)$/i;

function shortHostFromCanonical(address: string, canonical: string): string {
  const trimmed = address.trim();
  if (FILE_SCHEME_RE.test(trimmed)) return trimmed.slice(7);
  for (let i = 0; i < canonical.length; i += 1) {
    const c = canonical.charCodeAt(i);
    if (c === 47 || c === 63) return canonical.slice(0, i);
  }
  return canonical;
}

/// The host a row shows for a page: `reddit.com`; a non-web page shows its path.
export function shortHost(address: string): string {
  const trimmed = address.trim();
  if (FILE_SCHEME_RE.test(trimmed)) return trimmed.slice(7);
  return shortHostFromCanonical(address, canonicalAddress(address));
}

const TITLE_SEPARATOR = /\s+[-|·—–]\s+/g;

function cleanTitleCanonical(title: string, url: string, canonical: string): string {
  TITLE_SEPARATOR.lastIndex = 0;
  const first = TITLE_SEPARATOR.exec(title);
  if (!first) return title;
  let last = first;
  for (let next = TITLE_SEPARATOR.exec(title); next !== null; next = TITLE_SEPARATOR.exec(title)) {
    last = next;
  }
  const host = shortHostFromCanonical(url, canonical);
  const colon = host.indexOf(":");
  const hostNoPort = colon < 0 ? host : host.slice(0, colon);
  const labels = hostNoPort.split(".");
  const site = labels.length > 1 ? labels[labels.length - 2] : labels[0];
  if (!site) return title;
  const head = title.slice(0, first.index).trim();
  const front = !canonical.includes("/") && !canonical.includes("?");
  if (front && head && head.toLowerCase().replace(NON_WORD_RE, "") === site) return head;
  const rest = title.slice(0, last.index).trim();
  if (
    rest &&
    title
      .slice(last.index + last[0].length)
      .toLowerCase()
      .replace(NON_WORD_RE, "") === site
  )
    return rest;
  return title;
}

/// A page's title minus its site's front-page tagline ("Reddit - The heart of the internet" is
/// "Reddit"; off it, "GitHub - owner/repo" stays) or trailing site name ("… : r/rust - Reddit").
export function cleanTitle(title: string, url: string): string {
  return cleanTitleCanonical(title, url, canonicalAddress(url));
}

/// One row per page and per tab or workspace, the first staying; a page an open tab shows is that tab.
function suggestions(rows: ScreenRow[], omnibar: OmnibarContext): ScreenRow[] {
  if (!rows.length) return [];
  const tabsByUrl = omnibar.tabs.length > 0 ? getPreparedTabs(omnibar.tabs).byUrl : undefined;
  const histByUrl = omnibar.history.length > 0 ? getPreparedHistory(omnibar.history).byUrl : undefined;
  const seen = new Set<string>();
  const out: ScreenRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    let row = rows[i]!;
    let canonicalUrl: string | undefined;
    if (row.type === "open" || row.type === "history") {
      canonicalUrl =
        row.type === "history"
          ? (histByUrl?.get(row.url)?.canonical ?? canonicalAddress(row.url))
          : canonicalAddress(row.url);
      const openTab = tabsByUrl?.get(canonicalUrl);
      if (openTab !== undefined) row = openTab;
    }
    if (row.type === "open" || row.type === "history") {
      const urlKey = `url:${canonicalUrl!}`;
      if (seen.has(urlKey)) continue;
      seen.add(urlKey);
    } else if (row.type === "tab") {
      const tabKey = `tab:${row.id}`;
      const urlKey = row.url ? `url:${row.url}` : undefined;
      if (seen.has(tabKey) || (urlKey !== undefined && seen.has(urlKey))) continue;
      seen.add(tabKey);
      if (urlKey !== undefined) seen.add(urlKey);
    } else if (row.type === "workspace") {
      const wsKey = `workspace:${row.id}`;
      if (seen.has(wsKey)) continue;
      seen.add(wsKey);
    } else {
      if (seen.has(row.type)) continue;
      seen.add(row.type);
    }
    out.push(row);
  }
  return out;
}

/// Open tabs, then workspaces, then pages. Inside each kind, the palette's pick history (`uses`,
/// the Commands palette's FrecencyStore) first, then arrival order.
function ranked(rows: ScreenRow[], uses?: Record<string, number>): ScreenRow[] {
  if (rows.length <= 1) return rows;
  const rank = (row: ScreenRow) => (row.type === "tab" ? 0 : row.type === "workspace" ? 1 : 2);
  const used = (row: ScreenRow) =>
    uses === undefined
      ? 0
      : row.type === "tab"
        ? (uses[`tab:${row.id}`] ?? 0)
        : row.type === "workspace"
          ? (uses[`workspace:${row.id}`] ?? 0)
          : 0;
  if (rows.length <= 1) return rows.slice();
  const decorated: { row: ScreenRow; index: number; used: number }[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    decorated.push({ row, index: i, used: used(row) });
  }
  decorated.sort((a, b) => rank(a.row) - rank(b.row) || b.used - a.used || a.index - b.index);
  const out: ScreenRow[] = [];
  for (let i = 0; i < decorated.length; i += 1) out.push(decorated[i]!.row);
  return out;
}

/// A browser tab by its page (clean title, host); another tab by its workspace and detail.
function tabRow(tab: OmnibarContext["tabs"][number]): Extract<ScreenRow, { type: "tab" }> {
  const icon = tab.icon ? { icon: tab.icon } : {};
  if (tab.kind === "browser") {
    const address = tab.detail ?? tab.title;
    const url = canonicalAddress(address);
    const title = tab.title === address ? url : cleanTitleCanonical(tab.title, address, url);
    return { type: "tab", id: tab.id, title, detail: shortHostFromCanonical(address, url), ...icon, url };
  }
  const detail = tab.workspace && tab.detail ? `${tab.workspace} · ${tab.detail}` : tab.workspace || tab.detail || "";
  return { type: "tab", id: tab.id, title: tab.title, ...(detail ? { detail } : {}), ...icon };
}

function historyRowCanonical(entry: OmnibarContext["history"][number], canonical: string): ScreenRow {
  return {
    type: "history",
    url: entry.url,
    ...(entry.title ? { title: cleanTitleCanonical(entry.title, entry.url, canonical) } : {}),
    ...(entry.icon ? { icon: entry.icon } : {}),
  };
}

function historyRow(entry: OmnibarContext["history"][number]): ScreenRow {
  return historyRowCanonical(entry, canonicalAddress(entry.url));
}

/// `!` typed into an empty field (or over a wholly selected one, a location the page put there):
/// shell mode, the rest of the edit as the command. Anything else stays as typed.
export function shellEntry(
  previous: string,
  next: string,
  previousWasSelected: boolean,
  hasAttachments = false,
): { command: string } | undefined {
  if (hasAttachments) return undefined;
  if (previous !== "" && !previousWasSelected) return undefined;
  if (!next.startsWith(TERMINAL_PREFIX)) return undefined;
  return { command: next.slice(TERMINAL_PREFIX.length).trimStart() };
}

export type ChatCard = {
  sessionId: string;
  /// A device chat from the acpmux chat index (`harness:sessionId`): opens through the host's shared
  /// Open Chat path (`chats.open`), not as an acpmux session.
  chatKey?: string;
  /// The harness chat's own id (a session's agent session id, a device chat key's `harness:` tail):
  /// the same under either source, so a session replacing its device row is not a new row.
  chatId?: string;
  title: string;
  harness?: string;
  /// The icon the chat set (acpmux `icon`), drawn over its harness mark.
  icon?: HarnessIconSpec;
  age: string;
  message?: string;
  /// `failed`: last turn failed (chat fine); `error`: it lost its agent.
  state: "idle" | "input" | "running" | "failed" | "error" | "unread";
  /// Its log is in acpmux's cold archive: drawn from the preview alone, badged Compressed; opening
  /// it restores the log.
  archived?: true;
  /// Chats its agent started (acpmux `spawnedBy`, a device chat's `parent`), newest first, listed
  /// under it only.
  children?: ChatCard[];
};

/// The newest chats, waiting-on-user first; a dropped chat is an error card. acpmux sessions come
/// first (live state, user-given name); the device chat index (All chats source) fills the rest,
/// newest first, skipping a chat a session card shows: same harness chat (`harness:id` holds the
/// session's agent session id; Leo 2026-10-13: each lane showed twice) or same title. With `fold`
/// (list layout) a chat another chat's agent started lists under it (`children`); the grid gives every chat a card.
function compareDeviceChats(collator: Intl.Collator, a: DeviceChat, b: DeviceChat): number {
  return b.updatedAt - a.updatedAt || collator.compare(a.key, b.key);
}

export function recentChatCards(
  sessions: AcpmuxSnapshot["sessions"],
  now = Date.now(),
  t: Translate = translate,
  device: DeviceChat[] = [],
  count = CHAT_CARD_COUNT,
  fold = true,
): ChatCard[] {
  const live = liveChatCards(sessions, now, t, count, fold);
  const need = Math.max(0, count - live.length);
  let cards: ChatCard[];
  if (need === 0 || device.length === 0) {
    cards = live;
  } else {
    const shown = new Set<string>();
    for (let i = 0; i < live.length; i += 1) shown.add(live[i]!.title.trim().toLowerCase());
    // Every session's, archived too: its transcript must not return as a device chat.
    const agents = new Set<string>();
    for (let i = 0; i < sessions.length; i += 1) {
      const id = normalizedSessionEntry(sessions[i] as Parameters<typeof normalizedSessionEntry>[0]).agentSessionId;
      if (id) agents.add(id);
    }
    const keyCollator = intl.Collator();
    let top: DeviceChat[] = [];
    if (need <= 32) {
      for (let i = 0; i < device.length; i += 1) {
        const chat = device[i]!;
        if (fold && chat.parent) continue;
        if (top.length === need && compareDeviceChats(keyCollator, chat, top[need - 1]!) >= 0) continue;
        const chatId = chat.key.slice(chat.key.indexOf(":") + 1);
        if (agents.has(chatId)) continue;
        if (shown.has((chat.title ?? "").trim().toLowerCase())) continue;
        let at = top.length === need ? need - 1 : top.length;
        top[at] = chat;
        while (at > 0 && compareDeviceChats(keyCollator, top[at]!, top[at - 1]!) < 0) {
          const tmp = top[at - 1]!;
          top[at - 1] = top[at]!;
          top[at] = tmp;
          at -= 1;
        }
      }
    } else {
      for (let i = 0; i < device.length; i += 1) {
        const chat = device[i]!;
        if (fold && chat.parent) continue;
        const chatId = chat.key.slice(chat.key.indexOf(":") + 1);
        if (agents.has(chatId)) continue;
        if (shown.has((chat.title ?? "").trim().toLowerCase())) continue;
        top.push(chat);
      }
      top.sort((a, b) => compareDeviceChats(keyCollator, a, b));
      if (top.length > need) top = top.slice(0, need);
    }
    if (top.length === 0) {
      cards = live;
    } else {
      cards = [...live];
      for (let i = 0; i < top.length; i += 1) {
        const chat = top[i]!;
        cards.push({
          sessionId: chat.key,
          chatKey: chat.key,
          chatId: chat.key.slice(chat.key.indexOf(":") + 1),
          title: chat.title ?? t("sidebar.newChat"),
          harness: chat.harness,
          age: ageLabel(chat.updatedAt, now, t),
          state: "idle",
        });
      }
    }
  }
  if (!fold || cards.length === 0) return cards;
  const parents = new Set<string>();
  for (let i = 0; i < cards.length; i += 1) {
    const card = cards[i]!;
    if (card.sessionId) parents.add(card.sessionId);
    if (card.chatKey) parents.add(card.chatKey);
  }
  const children = indexChildren(sessions, device, now, t, parents);
  if (children.size === 0) return cards;
  const childCollator = intl.Collator();
  return cards.map((card) => withChildren(card, children, childCollator));
}

/// The cards a template's page draws (`sections`): none, with no pass over the chats, when the page
/// lists none (Minimal, the default, and Composer). Leo 2026-11-18, on New Tab carding about 2,500
/// child chats behind Minimal: "We literally don't even have that as
/// a visible option at all anymore".
export function pageChatCards(
  sections: ScreenSections,
  sessions: AcpmuxSnapshot["sessions"],
  now: number,
  t: Translate,
  device: DeviceChat[],
): ChatCard[] {
  if (sections.chats === "none") return NO_CHAT_CARDS;
  return recentChatCards(sessions, now, t, device, sections.recent, sections.chats === "list");
}

const NO_CHAT_CARDS: ChatCard[] = [];

/// The stage layout's needs-you rows (NewTabScreen's suggestions card).
export const MAX_NEEDS_YOU = 3;

/// Chats waiting on the user (input, error or lost agent), newest first, picked from every chat
/// before the cap so newer idle chats never hide them (as `recentChatCards`' trimmed list would).
export function needsYouCards(
  sessions: AcpmuxSnapshot["sessions"],
  now: number,
  t: Translate,
  count = MAX_NEEDS_YOU,
): ChatCard[] {
  // One pass keeps waiting chats (sessionCard's state, without building a card); only those are
  // sorted and carded (greptile on #22119).
  const waiting: AcpmuxSnapshot["sessions"][number][] = [];
  for (let i = 0; i < sessions.length; i += 1) {
    const raw = sessions[i]!;
    const session = normalizedSessionEntry(raw as Parameters<typeof normalizedSessionEntry>[0]);
    if (session.indicator === "failed") {
      waiting.push(raw);
      continue;
    }
    const mark = sessionMark(session, false);
    if (mark === "input" || mark === "error") waiting.push(raw);
  }
  return liveChatCards(waiting, now, t, count, false);
}

function liveChatCards(
  sessions: AcpmuxSnapshot["sessions"],
  now: number,
  t: Translate,
  count: number,
  fold: boolean,
): ChatCard[] {
  const recent = recentSessions(sessions, count, fold);
  const out: ChatCard[] = [];
  for (let i = 0; i < recent.length; i += 1) out.push(sessionCard(recent[i]!, now, t));
  return out;
}

function sessionCard(session: AcpmuxSessionEntry, now: number, t: Translate): ChatCard {
  // Archived chat card shows only its cold preview: the last message.
  const cold = session.coldArchive;
  const message = cold ? (cold.last.at(-1)?.text ?? session.preview) : session.preview;
  return {
    sessionId: session.sessionId,
    title: session.displayTitle ?? session.sessionId,
    ...(session.agentSessionId ? { chatId: session.agentSessionId } : {}),
    ...(session.harness ? { harness: session.harness } : {}),
    ...(session.icon ? { icon: session.icon } : {}),
    age: ageLabel(activityTime(session), now, t),
    ...(message ? { message } : {}),
    state: session.indicator === "failed" ? "failed" : (sessionMark(session, false) ?? "idle"),
    ...(cold && { archived: true as const }),
  };
}

/// Child rows indexed once per snapshot so cards don't rescan all sessions.
type ChildCard = { parent: string; at: number; card: ChatCard };

/// Builds cards only for children of shown `parents`; child chats under cut parents cost one pass.
function indexChildren(
  sessions: AcpmuxSnapshot["sessions"],
  device: DeviceChat[],
  now: number,
  t: Translate,
  parents: ReadonlySet<string>,
): Map<string, ChildCard[]> {
  const indexed = new Map<string, ChildCard[]>();
  for (const raw of sessions) {
    const session = normalizedSessionEntry(raw as Parameters<typeof normalizedSessionEntry>[0]);
    if (!session.spawnedBy || !parents.has(session.spawnedBy)) continue;
    if (!listed(session) || sessionMark(session, false) === "input") continue;
    const child = { parent: session.spawnedBy, at: activityTime(session) ?? 0, card: sessionCard(session, now, t) };
    const bucket = indexed.get(session.spawnedBy);
    if (bucket) bucket.push(child);
    else indexed.set(session.spawnedBy, [child]);
  }
  for (const chat of device) {
    if (!chat.parent || !parents.has(chat.parent)) continue;
    const child = {
      parent: chat.parent,
      at: chat.updatedAt,
      card: {
        sessionId: chat.key,
        chatKey: chat.key,
        chatId: chat.key.slice(chat.key.indexOf(":") + 1),
        title: chat.title ?? t("sidebar.newChat"),
        harness: chat.harness,
        age: ageLabel(chat.updatedAt, now, t),
        state: "idle",
      } satisfies ChatCard,
    };
    const bucket = indexed.get(chat.parent);
    if (bucket) bucket.push(child);
    else indexed.set(chat.parent, [child]);
  }
  return indexed;
}

function withChildren(card: ChatCard, indexed: Map<string, ChildCard[]>, collator: Intl.Collator): ChatCard {
  const bySession = card.sessionId ? indexed.get(card.sessionId) : undefined;
  const byKey = card.chatKey && card.chatKey !== card.sessionId ? indexed.get(card.chatKey) : undefined;
  if (!bySession?.length && !byKey?.length) return card;
  const merged: ChildCard[] = [];
  if (bySession) {
    for (let i = 0; i < bySession.length; i += 1) merged.push(bySession[i]!);
  }
  if (byKey) {
    for (let i = 0; i < byKey.length; i += 1) merged.push(byKey[i]!);
  }
  if (merged.length > 1) {
    merged.sort((a, b) => b.at - a.at || collator.compare(a.card.sessionId, b.card.sessionId));
  }
  const children: ChatCard[] = [];
  for (let i = 0; i < merged.length; i += 1) children.push(merged[i]!.card);
  return { ...card, children };
}
