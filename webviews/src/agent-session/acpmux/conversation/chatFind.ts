// Find in Chat: matches of a query in the transcript's prompts, replies and work (each tool call's
// title, command, output and edit diffs), the one the reader is on, and the highlights over the
// rows on screen (CSS custom highlights, so the rendered rows are never rewritten). The transcript
// is virtualized: matches come from the rows' text, and a row draws its highlights once it mounts.
// The current match opens what hides it: its turn's "Worked for" fold (App.tsx) and, through
// FindReveal, the tool group or call that holds it (cx-ncc.70).
import {
  createContext,
  useCallback,
  useContext,
  useDeferredValue,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { joinedFindCursor } from "./joinedFindCursor";
import { commandFolder } from "./commandFolder";
import { execParts, execText, execView, isCmuxExec } from "./cmuxExec";
import { cleanText, mcpCall, mcpOutputResult, prettyOutput, type McpCall } from "./mcpCalls";
import { acpmuxMcpSends } from "./acpmuxMcpSends";
import { agentMessage } from "./agentMessages";
import { dispatchCall, dispatchDestination, type DispatchCall } from "./dispatchCalls";
import { subsessionCall } from "./subsessionCalls";
import { argsSource, fieldsText, inputFields, opensToFields, requestText } from "./toolInputFields";
import { fileCard, fileCardText } from "./fileResults";
import { plainText } from "./messageMenu";
import { drawnPromptText, type PasteJoin } from "./promptCollapse";
import { bubbleParts } from "./bubbleParts";
import { sentPromptFindText } from "./sentUIPickModel";
import { chiefEnvelope } from "./chiefEnvelope";
import { sentPasteJoin } from "./sentPasteJoin.experiment";
import { experimentArm } from "../../../experiments/experiment";
import { type AttachmentView, composerSettingsSnapshot, useComposerSettings } from "../composerSettings";
import { drawnThought } from "./thoughts";
import { callOutput, rowFailed, shellOutput, toolFailure } from "./toolFailure";
import { agentCall } from "./agentCalls";
import { toolResult } from "./toolResult";
import { withoutLinks } from "./webSourceList";
import { stripsEnvelopeImages } from "../toolImages";
import { foldFind } from "../../../find/fold";
import { isRunPart } from "./runPartId";
import { rowsDrawnNow } from "../liveThought";
import { keptPrefix, keptSuffix } from "./prefixFlatMap";
import { clearAdaptiveFind, paintAdaptiveFind, type FindColors } from "../../../ui/findPaint";

export { foldFind };

/** One match: the `occurrence`th match of the query in row `rowIndex`. */
export type FindMatch = { rowIndex: number; rowId: string; occurrence: number };

export type FindMatchesCache = {
  needle: string;
  /// How prompts drew when these matches were found (`promptLook`): another look redoes every row.
  look: string;
  rows: readonly AcpmuxRow[];
  matches: FindMatch[];
};

export type FindMatchesResult = {
  matches: FindMatch[];
  cache: FindMatchesCache;
  /** Number of rows whose searchable text was inspected for this result. */
  scannedRows: number;
};

/** The highlight names conversation.css styles. */
export const FIND_HIGHLIGHT = "acpmux-find";
export const FIND_ACTIVE_HIGHLIGHT = "acpmux-find-active";
/// The theme's find highlight (conversation.css's fallback rules), fit to the surface under each
/// match: a prompt's bubble, a card, a command's output, the transcript (ui/findPaint.ts; Leo
/// 2026-11-07: "the inner highlight, I feel like needs to be a bit more, like distinguishable").
const CHAT_FIND_COLORS: FindColors = {
  match: "color-mix(in srgb, var(--agent-highlight, #f5c542) 40%, transparent)",
  current: "var(--agent-highlight, #f5c542)",
  currentInk: "var(--agent-highlight-text, #1d1d1f)",
};
/// Dispatched on the pane's shell when Find in Chat's bar opens (ChatFindBar.tsx): where the chat has
/// no room for the bar beside Session Info, the panel steps aside (session-info/SessionInfo.tsx
/// findBarCramped) instead of covering it.
export const FIND_OPEN_EVENT = "acpmux-find-open";
/// Dispatched on the pane's shell to close Find in Chat's bar: the person opened Session Info over it
/// where the chat has no room for both.
export const FIND_HIDE_EVENT = "acpmux-find-hide";

/// Prompts, replies, and another agent's message waiting in the queue (QUEUED_MESSAGE, its text),
/// which the transcript draws in the group of waiting messages (pendingMessages.ts).
const SEARCHED_KINDS = new Set(["user", "assistant", "queuedMessage"]);

function joinNonEmpty2(a: string | false | undefined, b: string | false | undefined): string {
  if (a && b) return `${a}\n${b}`;
  return a || b || "";
}

function joinNonEmpty3(
  a: string | false | undefined,
  b: string | false | undefined,
  c: string | false | undefined,
): string {
  let out = a || "";
  if (b) out = out ? `${out}\n${b}` : b;
  if (c) out = out ? `${out}\n${c}` : c;
  return out;
}

/** What a tool call or thought draws: a thought's text, or a call's command (else its title) and
 * output. Group and run summaries are not counted, so they are not highlighted (`data-find-skip`). */
/// An MCP call draws its pretty request and response (McpCallRows.tsx); other output draws
/// without the context a host injects into it, as ToolRow does.
function drawnText(item: AcpmuxActivity): string {
  const tool = item.tool;
  // A thought draws its headings without their marks (ThoughtRow.tsx, thoughts.ts thoughtParts).
  if (!tool) return item.kind === "thought" ? drawnThought(item.text) : item.text;
  // A dispatch or message card draws its words, never its call's input (DispatchCard.tsx,
  // MessageCard.tsx): Find reads those, from either harness's shape.
  const dispatch = dispatchCall(item);
  if (dispatch) return dispatchText(dispatch);
  const message = !tool.command && !acpmuxMcpSends(tool) ? agentMessage(tool) : undefined;
  // Its text draws as Markdown (AgentMessageBody.tsx), so Find reads its words, not its marks.
  if (message) return joinNonEmpty2(message.to, message.text ? plainText(message.text) : undefined);
  const call = mcpCall(tool);
  // A finished call's envelope images show in its strip, not its text (toolImages.ts).
  const strip = stripsEnvelopeImages(tool);
  // A cmux script draws its script, calls, result and logs (McpCallRows.tsx CmuxExecDetails).
  const failure = call ? toolFailure(tool) : undefined;
  if (call && isCmuxExec(call) && failure?.kind !== "hook") {
    const parts = execParts(execView(tool, call.args), cleanText);
    return execText(parts, parts.rawResponse ? prettyOutput(tool.output, strip) : undefined);
  }
  if (call) {
    const output = failure?.kind === "hook" ? failure.output : tool.output;
    const result = mcpOutputResult(output, strip, call.tool);
    const text = result?.lang === "markdown" ? plainText(result.text) : result?.text;
    // Arguments that open as labeled fields are read as their values (ToolDetail.tsx); any other
    // shape, and a hook's refusal, as the pretty request.
    const source = argsSource(tool);
    const fields = failure?.kind === "hook" || drawnAsCard(item, call) ? undefined : inputFields(call.args, source);
    return joinNonEmpty2(fields ? fieldsText(fields, plainText) : requestText(call.args, source), text);
  }
  // A subagent's card draws its report, then its prompt (AgentCallCard.tsx); its line is a summary.
  const agent = agentCall(tool);
  if (agent) {
    return joinNonEmpty2(
      agent.report ? plainText(agent.report) : undefined,
      agent.prompt ? plainText(agent.prompt) : undefined,
    );
  }
  const shell = tool.kind === "execute" && Boolean(tool.command);
  // A shell draws its output without Claude Code's leading "Exit code N" line (toolFailure.ts), which
  // its Shell block says once, at its end. Other output reads as ToolRow draws it: out of its envelope,
  // without injected context (toolResult.ts), and Markdown as its words, without the marks
  // (messageMenu.ts plainText).
  // A search's links line is its sources chip's, not its body's (webSourceList.ts withoutLinks).
  const called = shell ? undefined : callOutput(tool);
  const raw = called && withoutLinks(tool, called);
  const result = shell || !raw ? undefined : toolResult(raw, cleanText, strip, tool);
  // A finished read or file search draws its card: a read's lines, a search's files and matching
  // lines, never its input fields (FileResultCard.tsx).
  const card = shell || rowFailed(tool) ? undefined : fileCard(tool, result?.text);
  if (card) return joinNonEmpty2(tool.title, fileCardText(card));
  const output = shell
    ? shellOutput(tool)
    : !result
      ? raw
      : result.lang === "markdown"
        ? plainText(result.text)
        : result.text;
  // A call that is not a shell or an edit opens to its input's fields, over its output when it has
  // any (ToolRow.tsx).
  const fields =
    !shell && opensToFields(tool, rowFailed(tool) ? toolFailure(tool) : undefined)
      ? inputFields(tool.inputSummary)
      : undefined;
  // The command as its rows draw it, without a leading `cd <folder> &&` (commandFolder).
  return joinNonEmpty3(
    (tool.command && commandFolder(tool.command).rest) || tool.title,
    fields ? fieldsText(fields, plainText) : undefined,
    output,
  );
}

/** An MCP call a card draws instead of the MCP row (toolGroups.ts): a sub-session, a sent or
 * another agent's message. Its Raw keeps the request as it came, which Find reads. */
const drawnAsCard = (item: AcpmuxActivity, call: McpCall) =>
  Boolean(acpmuxMcpSends(item.tool!) || agentMessage(item.tool!) || subsessionCall(item.tool!, call));

/** A dispatch card's words, as DispatchCard.tsx draws them opened. */
function dispatchText(call: DispatchCall): string {
  let out = call.title ?? call.briefId ?? "";
  if (call.text) out = out ? `${out}\n${call.text}` : call.text;
  if (call.summary && call.summary !== call.text) out = out ? `${out}\n${call.summary}` : call.summary;
  if (call.from) out = out ? `${out}\n${call.from}` : call.from;
  const dest = dispatchDestination(call);
  if (dest) out = out ? `${out}\n${dest}` : dest;
  if (call.stopCondition) out = out ? `${out}\n${call.stopCondition}` : call.stopCondition;
  if (call.briefId) out = out ? `${out}\n${call.briefId}` : call.briefId;
  return out;
}

/** A call's edits' new text, which draws in @pierre/diffs' shadow root, past the page's highlights. */
function diffText(item: AcpmuxActivity): string {
  const diffs = item.tool?.diffs;
  if (!diffs || diffs.length === 0) return "";
  if (diffs.length === 1) return diffs[0]!.newText;
  let out = diffs[0]!.newText;
  for (let i = 1; i < diffs.length; i += 1) out += `\n${diffs[i]!.newText}`;
  return out;
}

/** What Find reads of one tool call or thought. */
export const activityText = (item: AcpmuxActivity) => `${drawnText(item)}\n${diffText(item)}`;

// Find reveal hooks run in each tool row while the bar is open. Activity snapshots are immutable,
// so reuse their case-folded text instead of rebuilding long command output and diffs per render.
const searchableActivityTextCache = new WeakMap<AcpmuxActivity, string>();

function searchableActivityText(item: AcpmuxActivity): string {
  const cached = searchableActivityTextCache.get(item);
  if (cached !== undefined) return cached;
  const text = foldFind(activityText(item));
  searchableActivityTextCache.set(item, text);
  return text;
}

/// What a prompt's bubble draws depends on (bubbleParts.ts): the pane's attachment view, which
/// moves attachments to the band and so joins the words on either side, and the paste join.
type PromptLook = { view: AttachmentView; join: PasteJoin };
const promptLook = (view: AttachmentView = composerSettingsSnapshot().attachmentView): PromptLook => ({
  view,
  join: experimentArm(sentPasteJoin),
});
const lookKey = (look: PromptLook) => `${look.view}\n${look.join}`;

/** What Find reads of a row: a prompt's or reply's text, or its tool calls'. Diffs come last, so
 * the drawn matches keep their order and a diff's match lands on the row's last drawn one. */
function rowText(row: AcpmuxRow, look: PromptLook): string | undefined {
  // A prompt its bubble draws in its parts' order, in the pane's attachment view: the words it
  // draws, and a text file's body where its chip opens to it (the chip opens to a match,
  // InlinePromptContent.tsx PromptTextFile). One whose parts are only for its bands draws its
  // recorded text, as any prompt does, and a Chief's draws its own bubble (ChiefPromptBubble.tsx),
  // as the row's estimate reads it (model.ts).
  const parts =
    row.kind === "user" && row.from !== "chief" && !chiefEnvelope(row.text) ? bubbleParts(row, look.view) : undefined;
  if (parts) return drawnPromptText(parts, look.join);
  // A legacy prompt's inspector picks draw as their chips (PromptText.tsx PromptTyped): Find reads
  // their reports, not the names and fences they went with.
  if (row.kind === "user" && row.text && row.from !== "chief" && !chiefEnvelope(row.text))
    return sentPromptFindText(row.text);
  if (SEARCHED_KINDS.has(row.kind)) return row.text;
  const items = row.items;
  if (!items || items.length === 0) return undefined;
  if (items.length === 1) return `${drawnText(items[0]!)}\n${diffText(items[0]!)}`;
  let out = drawnText(items[0]!);
  for (let i = 1; i < items.length; i += 1) out += `\n${drawnText(items[i]!)}`;
  for (let i = 0; i < items.length; i += 1) out += `\n${diffText(items[i]!)}`;
  return out;
}

// Rows are immutable snapshots. Keep the assembled, case-folded search text by row identity so
// typing a query does not rebuild every tool output and edit diff on every keystroke. A weak map
// lets old transcript snapshots disappear as virtualization/history replacement releases them.
// A prompt's text depends on how it draws (`PromptLook`), so the entry keeps the look it was read in.
const searchableTextCache = new WeakMap<AcpmuxRow, { look: string; text: string | undefined }>();

function searchableText(row: AcpmuxRow, look: PromptLook, key: string): string | undefined {
  const cached = searchableTextCache.get(row);
  if (cached?.look === key) return cached.text;
  const raw = rowText(row, look);
  const text = raw === undefined ? undefined : foldFind(raw);
  searchableTextCache.set(row, { look: key, text });
  return text;
}

/** Every match of `query` (case-insensitive) in the prompts, replies and work of `rows`, in order.
 * Prompts read as they draw in attachment view `view` (the pane's, by default). While Find is open it
 * runs on every rows change, a streamed token too: the rows `rows` kept of `previous.rows` come from
 * the client's note (prefixFlatMap.ts `keptPrefix`, a walk only where none was said), and the kept
 * matches are found by binary search and handed back whole when the changed rows found the same,
 * so an update costs the rows it changed, not a walk of the chat (0.3 ms at 100k rows, 8.6 ms at 1M before). */
export function findMatchesIncremental(
  rows: readonly AcpmuxRow[],
  query: string,
  previous?: FindMatchesCache,
  view?: AttachmentView,
): FindMatchesResult {
  const needle = foldFind(query);
  const look = promptLook(view);
  const key = lookKey(look);
  if (!needle) {
    return { matches: [], cache: { needle, look: key, rows, matches: [] }, scannedRows: 0 };
  }

  const sameLook = previous !== undefined && previous.look === key;
  const same = sameLook && previous.needle === needle;

  if (same) {
    const prefix = keptPrefix(previous.rows, rows);
    if (prefix === rows.length && rows.length === previous.rows.length) {
      return {
        matches: previous.matches,
        cache: { needle, look: key, rows, matches: previous.matches },
        scannedRows: 0,
      };
    }

    const remaining = Math.min(rows.length, previous.rows.length) - prefix;
    const suffix = remaining > 0 ? Math.min(remaining, keptSuffix(previous.rows, rows)) : 0;
    const keepPrefix = matchesBefore(previous.matches, prefix);
    const middleEnd = rows.length - suffix;
    const middle: FindMatch[] = [];
    for (let rowIndex = prefix; rowIndex < middleEnd; rowIndex += 1) {
      const row = rows[rowIndex]!;
      const text = searchableText(row, look, key);
      if (!text) continue;
      let occurrence = 0;
      for (let at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + needle.length))
        middle.push({ rowIndex, rowId: row.id, occurrence: occurrence++ });
    }

    if (suffix === 0) {
      // The changed rows found what they found before (a token that adds no match, the common update):
      // the last matches, not a copy of every match in the chat.
      const matches = sameMatches(previous.matches, keepPrefix, middle)
        ? previous.matches
        : keepPrefix > 0
          ? previous.matches.slice(0, keepPrefix).concat(middle)
          : middle;
      return { matches, cache: { needle, look: key, rows, matches }, scannedRows: middleEnd - prefix };
    }

    // Older-history prepend (or middle edit with kept suffix): scan only the changed span and shift
    // retained suffix matches by the row delta instead of rescanning the whole transcript.
    const prevSuffixStartRow = previous.rows.length - suffix;
    const suffixMatchStart = matchesBefore(previous.matches, prevSuffixStartRow);
    const delta = rows.length - previous.rows.length;
    if (
      delta === 0 &&
      suffixMatchStart - keepPrefix === middle.length &&
      sameMatchesSpan(previous.matches, keepPrefix, middle)
    ) {
      return {
        matches: previous.matches,
        cache: { needle, look: key, rows, matches: previous.matches },
        scannedRows: middleEnd - prefix,
      };
    }

    const matches: FindMatch[] = [];
    for (let i = 0; i < keepPrefix; i += 1) matches.push(previous.matches[i]!);
    for (let i = 0; i < middle.length; i += 1) matches.push(middle[i]!);
    for (let i = suffixMatchStart; i < previous.matches.length; i += 1) {
      const m = previous.matches[i]!;
      matches.push(delta === 0 ? m : { rowIndex: m.rowIndex + delta, rowId: m.rowId, occurrence: m.occurrence });
    }
    return { matches, cache: { needle, look: key, rows, matches }, scannedRows: middleEnd - prefix };
  }

  // Monotone query narrowing (e.g. typing "r" -> "re" -> "ret" -> "retry"):
  // Any row in the kept prefix that had no match for `previous.needle` cannot contain `needle`.
  if (sameLook && previous.needle.length > 0 && needle.includes(previous.needle)) {
    const prefix = keptPrefix(previous.rows, rows);
    const matches: FindMatch[] = [];
    let scannedRows = 0;
    let lastRowIndex = -1;
    for (let i = 0; i < previous.matches.length; i += 1) {
      const rowIndex = previous.matches[i]!.rowIndex;
      if (rowIndex >= prefix) break;
      if (rowIndex === lastRowIndex) continue;
      lastRowIndex = rowIndex;
      scannedRows += 1;
      const row = rows[rowIndex]!;
      const text = searchableText(row, look, key);
      if (!text) continue;
      let occurrence = 0;
      for (let at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + needle.length))
        matches.push({ rowIndex, rowId: row.id, occurrence: occurrence++ });
    }
    for (let rowIndex = prefix; rowIndex < rows.length; rowIndex += 1) {
      scannedRows += 1;
      const row = rows[rowIndex]!;
      const text = searchableText(row, look, key);
      if (!text) continue;
      let occurrence = 0;
      for (let at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + needle.length))
        matches.push({ rowIndex, rowId: row.id, occurrence: occurrence++ });
    }
    return { matches, cache: { needle, look: key, rows, matches }, scannedRows };
  }

  const matches: FindMatch[] = [];
  for (let rowIndex = 0; rowIndex < rows.length; rowIndex += 1) {
    const row = rows[rowIndex]!;
    const text = searchableText(row, look, key);
    if (!text) continue;
    let occurrence = 0;
    for (let at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + needle.length))
      matches.push({ rowIndex, rowId: row.id, occurrence: occurrence++ });
  }
  return { matches, cache: { needle, look: key, rows, matches }, scannedRows: rows.length };
}

/// Whether `matches[from .. from + span.length)` equals `span`, match for match.
function sameMatchesSpan(matches: readonly FindMatch[], from: number, span: readonly FindMatch[]): boolean {
  for (let i = 0; i < span.length; i += 1) {
    const a = matches[from + i]!;
    const b = span[i]!;
    if (a.rowIndex !== b.rowIndex || a.rowId !== b.rowId || a.occurrence !== b.occurrence) return false;
  }
  return true;
}

/// Whether `matches` from `from` on are `tail`, match for match.
function sameMatches(matches: readonly FindMatch[], from: number, tail: readonly FindMatch[]): boolean {
  if (matches.length - from !== tail.length) return false;
  return sameMatchesSpan(matches, from, tail);
}

/// How many of `matches` (in row order) lie in rows before `row`.
function matchesBefore(matches: readonly FindMatch[], row: number): number {
  let lo = 0;
  let hi = matches.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (matches[mid]!.rowIndex < row) lo = mid + 1;
    else hi = mid;
  }
  return lo;
}

/** `findMatchesIncremental` as it was: it walked `rows` against `previous.rows` for the kept prefix and
 * filtered every match, O(rows) per update. Kept as the oracle (test/chat-find-kept-prefix.test.ts). */
export function findMatchesByWalk(
  rows: readonly AcpmuxRow[],
  query: string,
  previous?: FindMatchesCache,
  view?: AttachmentView,
): FindMatchesResult {
  const needle = foldFind(query);
  const look = promptLook(view);
  const key = lookKey(look);
  if (!needle) {
    return { matches: [], cache: { needle, look: key, rows, matches: [] }, scannedRows: 0 };
  }

  const same = previous?.needle === needle && previous.look === key;
  let prefix = 0;
  if (same) {
    while (prefix < rows.length && prefix < previous.rows.length && rows[prefix] === previous.rows[prefix]) prefix += 1;
  }

  if (same && prefix === rows.length && rows.length === previous.rows.length) {
    return { matches: previous.matches, cache: { needle, look: key, rows, matches: previous.matches }, scannedRows: 0 };
  }

  const matches = same ? previous.matches.filter(({ rowIndex }) => rowIndex < prefix) : [];
  for (let rowIndex = prefix; rowIndex < rows.length; rowIndex += 1) {
    const row = rows[rowIndex];
    const text = searchableText(row, look, key);
    if (!text) continue;
    let occurrence = 0;
    for (let at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + needle.length))
      matches.push({ rowIndex, rowId: row.id, occurrence: occurrence++ });
  }
  return { matches, cache: { needle, look: key, rows, matches }, scannedRows: rows.length - prefix };
}

export function findMatches(rows: readonly AcpmuxRow[], query: string, view?: AttachmentView): FindMatch[] {
  return findMatchesIncremental(rows, query, undefined, view).matches;
}

export type FindViewportAnchor = {
  /** Top/resting row ID in the viewport when scrolled up; `null` means at latest (bottom). */
  rowId?: string | null;
  /** Visible row IDs currently on screen (oldest to newest) when scrolled up. */
  visibleRowIds?: readonly string[] | null;
};

export type UseChatFindOptions = {
  /** Reads the transcript's viewport anchor when starting a search (`null` = following at latest). */
  readAnchor?: () => FindViewportAnchor | null | undefined;
  /** Drawn transcript rows, used to map a folded/merged/joined viewport row ID back to `rows`. */
  shownRows?: readonly AcpmuxRow[];
};

export type ChatFind = {
  open: boolean;
  query: string;
  /** The query that `matches` and `active` reflect (lags `query` while `pending` is true). */
  settledQuery?: string;
  matches: FindMatch[];
  /** The index in `matches` of the current match; 0 when there are none. */
  active: number;
  /** Opens the bar, with `text` as the query when given. Bumps `focusRequest`. */
  show: (text?: string) => void;
  hide: () => void;
  setQuery: (query: string) => void;
  next: () => void;
  previous: () => void;
  /** Changes on each `show`, so the bar focuses its field again. */
  focusRequest: number;
  /** True while the deferred match scan is catching up to the latest urgent keystroke. */
  pending?: boolean;
};

/** What a find bar (ChatFindBar) reads: the chat's find, or another view's (the changes view). */
export type FindBarState = Omit<ChatFind, "matches"> & { matches: readonly unknown[] };

/// No matches while the bar is closed: one value, so the find a closed bar hands the transcript
/// keeps its identity as the rows change (VirtualTranscript skips a render its props do not change).
const NO_MATCHES: FindMatch[] = [];

/// Locates `id` (or its source rows when `id` is a fold/card/joined drawn row) in `rows`, returning
/// the highest matching index or -1 when absent.
function locateAnchorRowId(rows: readonly AcpmuxRow[], id: string, shownRows?: readonly AcpmuxRow[]): number {
  for (let i = rows.length - 1; i >= 0; i -= 1) {
    if (rows[i]!.id === id) return i;
  }
  if (id.endsWith(":fold")) {
    const base = id.slice(0, -":fold".length);
    for (let i = rows.length - 1; i >= 0; i -= 1) {
      if (rows[i]!.id === base) return i;
    }
  }
  if (shownRows) {
    const drawn = shownRows.find((row) => row.id === id);
    const sources = drawn?.merged ?? drawn?.joined;
    if (sources?.length) {
      const sourceSet = new Set(sources);
      for (let i = rows.length - 1; i >= 0; i -= 1) {
        if (sourceSet.has(rows[i]!.id)) return i;
      }
    }
  }
  return -1;
}

/** Resolves a viewport anchor to the target row index in `rows` (defaulting to the latest row). */
export function resolveAnchorRowIndex(
  rows: readonly AcpmuxRow[],
  anchor: FindViewportAnchor | null | undefined,
  shownRows?: readonly AcpmuxRow[],
): number {
  if (rows.length === 0) return -1;
  if (!anchor) return rows.length - 1;
  const visible = anchor.visibleRowIds;
  if (visible && visible.length > 0) {
    for (let i = visible.length - 1; i >= 0; i -= 1) {
      const found = locateAnchorRowId(rows, visible[i]!, shownRows);
      if (found >= 0) return found;
    }
  }
  if (anchor.rowId) {
    const found = locateAnchorRowId(rows, anchor.rowId, shownRows);
    if (found >= 0) return found;
  }
  return rows.length - 1;
}

/** Picks the initial active match index for a new query: the most recent match at or before
 * `anchorRowIndex` (so a reader at the bottom lands on the newest match and a scrolled reader
 * lands on a visible or nearest-above match), falling back to the nearest match below when all
 * matches lie after `anchorRowIndex`. */
export function initialMatchIndex(matches: readonly FindMatch[], anchorRowIndex?: number): number {
  const count = matches.length;
  if (count === 0) return 0;
  if (anchorRowIndex === undefined || anchorRowIndex < 0) return count - 1;
  if (anchorRowIndex >= matches[count - 1]!.rowIndex) return count - 1;
  let lo = 0;
  let hi = count;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (matches[mid]!.rowIndex <= anchorRowIndex) lo = mid + 1;
    else hi = mid;
  }
  return lo > 0 ? lo - 1 : 0;
}

/** Preserves the reader's active match identity `(rowId, occurrence)` across asynchronous row
 * updates (older history prepends or streamed tail appends) so the viewport does not jump. */
export function reconcileMatchIndex(
  matches: readonly FindMatch[],
  pinned: FindMatch | undefined,
  fallbackAnchorRowIndex?: number,
): number {
  const count = matches.length;
  if (count === 0) return 0;
  if (!pinned) return initialMatchIndex(matches, fallbackAnchorRowIndex);
  let sameRowBest = -1;
  for (let i = 0; i < count; i += 1) {
    const match = matches[i]!;
    if (match.rowId !== pinned.rowId) continue;
    if (match.occurrence === pinned.occurrence) return i;
    if (match.occurrence < pinned.occurrence || sameRowBest < 0) sameRowBest = i;
  }
  if (sameRowBest >= 0) return sameRowBest;
  return initialMatchIndex(matches, fallbackAnchorRowIndex);
}

function createChatFindCaches() {
  let matchesCache: FindMatchesCache | undefined;
  let settledMatch: { needle: string; epoch: number; match: FindMatch } | undefined;
  return {
    find(drawn: readonly AcpmuxRow[], query: string, attachmentView: Parameters<typeof findMatchesIncremental>[3]) {
      const result = findMatchesIncremental(drawn, query, matchesCache, attachmentView);
      matchesCache = result.cache;
      return result.matches;
    },
    resolveCurrent(
      open: boolean,
      matches: readonly FindMatch[],
      drawn: readonly AcpmuxRow[],
      anchor: FindViewportAnchor | null,
      shownRows: readonly AcpmuxRow[] | undefined,
      stepped: { needle: string; epoch: number; match: FindMatch } | null,
      settledNeedle: string,
      epoch: number,
    ): number {
      if (!open || matches.length === 0) {
        settledMatch = undefined;
        return 0;
      }
      const preferred =
        stepped && stepped.needle === settledNeedle && stepped.epoch === epoch
          ? stepped.match
          : settledMatch && settledMatch.needle === settledNeedle && settledMatch.epoch === epoch
            ? settledMatch.match
            : undefined;
      const index = preferred
        ? reconcileMatchIndex(matches, preferred, resolveAnchorRowIndex(drawn, anchor, shownRows))
        : initialMatchIndex(matches, resolveAnchorRowIndex(drawn, anchor, shownRows));
      const chosen = matches[index];
      settledMatch = chosen ? { needle: settledNeedle, epoch, match: chosen } : undefined;
      return index;
    },
  };
}

/** The find state of a transcript of `rows`. */
export function useChatFind(rows: readonly AcpmuxRow[], options?: UseChatFindOptions): ChatFind {
  const [open, setOpen] = useState(false);
  const [query, setQueryState] = useState("");
  const [focusRequest, setFocusRequest] = useState(0);
  const [anchor, setAnchor] = useState<FindViewportAnchor | null>(null);
  const [epoch, setEpoch] = useState(0);
  const [stepped, setStepped] = useState<{ needle: string; epoch: number; match: FindMatch } | null>(null);
  const [findCaches] = useState(createChatFindCaches);
  const openRef = useRef(open);
  const queryRef = useRef(query);
  const readAnchorRef = useRef(options?.readAnchor);
  const shownRows = options?.shownRows;
  useLayoutEffect(() => {
    openRef.current = open;
    queryRef.current = query;
    readAnchorRef.current = options?.readAnchor;
  }, [open, query, options?.readAnchor]);
  // A prompt reads as its bubble draws in the pane's attachment view, so switching it finds again.
  const { attachmentView } = useComposerSettings();
  // Pre-warm `searchableTextCache` in short slices from newest rows backwards as soon as the bar
  // opens, so the first typed character usually hits a warm cache instead of stalling on cold text.
  useEffect(() => {
    if (!open || query !== "" || rows.length === 0) return;
    const look = promptLook(attachmentView);
    const key = lookKey(look);
    const snapshot = rowsDrawnNow(rows);
    let cursor = snapshot.length - 1;
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const runSlice = () => {
      timer = undefined;
      if (cancelled) return;
      // timeout: 4ms main-thread slice budget for cancellable idle searchable-text pre-warming
      const deadline = performance.now() + 4;
      while (cursor >= 0) {
        searchableText(snapshot[cursor]!, look, key);
        cursor -= 1;
        if (performance.now() >= deadline) break;
      }
      // timeout: yield to the event loop between 4ms idle cache-warming slices
      if (!cancelled && cursor >= 0) timer = setTimeout(runSlice, 0);
    };
    // timeout: start 4ms idle cache-warming slices after the find bar commits
    timer = setTimeout(runSlice, 0);
    return () => {
      cancelled = true;
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [open, query, rows, attachmentView]);
  // Defer the O(rows) transcript scan so typing in Find echoes in the input on the urgent frame
  // without stalling behind a full-transcript search pass.
  const deferredQuery = useDeferredValue(query);
  const pending = open && query !== deferredQuery;
  const settledQuery = open ? deferredQuery : "";
  const settledNeedle = useMemo(() => foldFind(settledQuery), [settledQuery]);
  const searchState = useMemo(() => {
    if (!open) return { rows, matches: NO_MATCHES };
    // While Find is open the pane draws every output update (ChatFindScope.tsx); a running
    // command's output from before it opened is in liveToolOutput.ts, not `rows`.
    const drawn = rowsDrawnNow(rows);
    return { rows: drawn, matches: findCaches.find(drawn, deferredQuery, attachmentView) };
  }, [open, rows, deferredQuery, attachmentView, findCaches]);
  const matches = searchState.matches;
  const current = useMemo(
    () => findCaches.resolveCurrent(open, matches, searchState.rows, anchor, shownRows, stepped, settledNeedle, epoch),
    [findCaches, open, matches, searchState.rows, anchor, shownRows, stepped, settledNeedle, epoch],
  );
  const count = matches.length;
  // Where focus was when the bar opened, so closing it puts the reader back there.
  const opener = useRef<HTMLElement | null>(null);
  const show = useCallback((text?: string) => {
    const focused = document.activeElement;
    if (focused instanceof HTMLElement && !focused.closest(".acpmux-find")) opener.current = focused;
    if (text || !openRef.current) {
      setAnchor(readAnchorRef.current?.() ?? null);
      setEpoch((value) => value + 1);
      setStepped(null);
    }
    setOpen(true);
    if (text) setQueryState(text);
    setFocusRequest((request) => request + 1);
  }, []);
  const hide = useCallback(() => {
    setOpen(false);
    const target = opener.current;
    opener.current = null;
    // Only from the bar itself (or nowhere), so Hide Find from a menu leaves the composer alone.
    const focused = document.activeElement;
    const fromBar = !focused || focused === document.body || focused.closest(".acpmux-find");
    if (fromBar && target?.isConnected) target.focus({ preventScroll: true });
  }, []);
  const setQuery = useCallback((next: string) => {
    if (next === "") {
      setStepped(null);
    } else if (queryRef.current === "") {
      setAnchor(readAnchorRef.current?.() ?? null);
    }
    setQueryState(next);
  }, []);
  const step = useCallback(
    (by: number) => {
      if (!count) return;
      const nextIndex = (Math.min(current, count - 1) + by + count) % count;
      setOpen(true);
      setStepped({ needle: settledNeedle, epoch, match: matches[nextIndex]! });
    },
    [count, current, epoch, matches, settledNeedle],
  );
  const next = useCallback(() => step(1), [step]);
  const previous = useCallback(() => step(-1), [step]);
  return useMemo(
    () => ({
      open,
      query,
      settledQuery,
      matches,
      active: current,
      pending,
      show,
      hide,
      setQuery,
      next,
      previous,
      focusRequest,
    }),
    [open, query, settledQuery, matches, current, pending, show, hide, setQuery, next, previous, focusRequest],
  );
}

/** The transcript row that draws the current match (`id` and whether it is an edited-files card)
 * and the query, while Find shows one; ToolRows passes it to that row only. `repaint` redraws the
 * highlights once a part opens (only that part re-renders otherwise). */
export type FindRevealTarget = {
  rowId: string;
  card: boolean;
  needle: string;
  repaint: () => void;
  /** Opens the part that holds this call instead of the parts whose text holds `needle` (a count on
   * the running line, WorkingFor.tsx). */
  toolId?: string;
  /** The match's own row when `rowId` draws it inside itself (a message in the group of waiting
   * messages, PendingMessagesCard.tsx): only that one opens. */
  matchRowId?: string;
};
export const FindReveal = createContext<FindRevealTarget | undefined>(undefined);

/// A grouped message keeps its own Find/highlight target even though its outer row scrolls in.
export const findMemberRowId = (row: AcpmuxRow | undefined, target: string | undefined): string | undefined =>
  target && (row?.pendingMessages || row?.laneNoticeBatch) && row.id !== target && row.joined?.includes(target)
    ? target
    : undefined;

/** Whether `row` draws match row `rowId` itself: the row, its copy in an open fold, or the run
 * that absorbed it (turns.ts `mergeShortNotes`). A closed fold's line with only the step's calls
 * (`partial`) does not: the match may be in an edit it leaves to the edited-files card. */
export const isFindRow = (row: AcpmuxRow, rowId: string) =>
  (!row.ended && (row.id === rowId || Boolean(row.joined?.includes(rowId)))) ||
  (row.id === `${rowId}:fold` && !row.partial);

/** Whether `row` is the edited-files card (turns.ts) that merges edit `rowId`. */
const isCardOf = (row: AcpmuxRow, rowId: string) => Boolean(row.ended) && (row.merged ?? [row.id]).includes(rowId);

/** Whether `row` is the one `reveal` names. */
export const isRevealRow = (row: AcpmuxRow, reveal: Pick<FindRevealTarget, "rowId" | "card">) =>
  (row.id === reveal.rowId || Boolean(row.joined?.includes(reveal.rowId))) && Boolean(row.ended) === reveal.card;

/// The id suffix of the part of a run that ended after a prompt the person sent (turns.ts
/// `afterSends`): what was still going left its run for one under the prompt, which names the rows
/// it came from in `joined`.
export const AFTER_SEND = ":after:";

/** Where the transcript draws match row `rowId`: the row or its fold copy (isFindRow), else the
 * edited-files card that holds it (an edit after the answer is only there); -1 while hidden. A row a
 * prompt sent mid-turn split (AFTER_SEND), or a long run cut into parts (RUN_PART), draws in several
 * places: `holds` picks the one with the match. Any other row draws in one place, the first, as before. */
export function findRowIndex(rows: readonly AcpmuxRow[], rowId: string, holds?: (row: AcpmuxRow) => boolean): number {
  const at = rows.findIndex((row) => isFindRow(row, rowId));
  if (at < 0) return rows.findIndex((row) => isCardOf(row, rowId));
  if (!holds || holds(rows[at]!)) return at;
  for (let next = at + 1; next < rows.length; next += 1)
    if (
      (rows[next]!.id.includes(AFTER_SEND) || isRunPart(rows[next]!)) &&
      isFindRow(rows[next]!, rowId) &&
      holds(rows[next]!)
    )
      return next;
  return at;
}

/** Whether `row`'s work holds `needle` (folded as Find folds it) or call `toolId`: the part of a
 * split row a match or a count's reveal goes to (findRowIndex). */
export const rowHolds =
  (target: { needle?: string; toolId?: string }) =>
  (row: AcpmuxRow): boolean =>
    target.toolId !== undefined
      ? Boolean(row.items?.some((item) => item.tool?.id === target.toolId))
      : target.needle
        ? Boolean(row.items?.some((item) => searchableActivityText(item).includes(foldFind(target.needle!))))
        : true;

/** Whether `item` holds what Find reveals: the call it names, else a match in its text. A windowed
 * list (stepWindow.ts) keeps such a step mounted, so its match is drawn and counted. */
export const revealsItem = (reveal: FindRevealTarget, item: AcpmuxActivity): boolean =>
  reveal.toolId !== undefined ? item.tool?.id === reveal.toolId : searchableActivityText(item).includes(reveal.needle);

/** Calls `open` when the current match is in `items`, so a closed group or call shows it. */
export function useFindReveal(items: readonly AcpmuxActivity[], open: () => void) {
  const reveal = useContext(FindReveal);
  const hit = Boolean(reveal && items.some((item) => revealsItem(reveal, item)));
  const openRef = useRef(open);
  useLayoutEffect(() => {
    openRef.current = open;
  }, [open]);
  useLayoutEffect(() => {
    if (!hit) return;
    openRef.current();
    reveal?.repaint();
  }, [hit, reveal]);
}

type HighlightRegistry = { set(name: string, value: unknown): void; delete(name: string): void };

function registry(): HighlightRegistry | undefined {
  return (globalThis.CSS as unknown as { highlights?: HighlightRegistry } | undefined)?.highlights;
}

/** Clears the find highlights. */
export function clearFindHighlights() {
  const highlights = registry();
  highlights?.delete(FIND_HIGHLIGHT);
  highlights?.delete(FIND_ACTIVE_HIGHLIGHT);
  clearAdaptiveFind(FIND_HIGHLIGHT);
}

/**
 * Highlights `query` in the rows mounted under `root` (elements with `data-row-id`), and `active`
 * apart from the rest. A match that spans formatting (a bold word inside it) is not drawn. Returns
 * the active match's range when its row is mounted (its last match when the drawn text has fewer
 * than the row's text, such as a link's hidden address).
 */
/// Whether text in `element` is outside Find: under a `data-find-skip`, unless a `data-find-keep`
/// nearer to it brings it back (a tool's notice's title on its line, whose line is a summary that
/// Find skips: IncomingMessageCard.tsx).
export function findSkipped(element: Element | null | undefined): boolean {
  const skip = element?.closest("[data-find-skip]");
  if (!skip) return false;
  const keep = element?.closest("[data-find-keep]");
  return !keep || !skip.contains(keep);
}

type AlternativeCounts = { primary: number; fallback: number; hasFallback: boolean };

/** Single-pass DOM walk for one mounted `[data-row-id]` element: tracks `data-find-skip`,
 * `data-find-keep`, `data-find-member`, `data-find-join`, and `data-find-fallback` top-down in
 * O(1) attribute checks instead of multiple `Element.closest()` walks per text node. */
/// Resolves skip and join state for `row` relative to `root` using attribute checks instead of CSS `closest()`.
function rowAncestorState(
  row: HTMLElement,
  root: HTMLElement,
  rootSkipped: boolean,
  rootJoin: Element | null,
): { skipped: boolean; join: Element | null } {
  let skipped = rootSkipped;
  let join = rootJoin;
  // Fast path: `row` is a direct child of `root` (or one wrapper inside `.acpmux-spacer`).
  const chain: Element[] = [];
  for (let cur: Element | null = row; cur && cur !== root; cur = cur.parentElement) chain.push(cur);
  for (let i = chain.length - 1; i >= 0; i -= 1) {
    const el = chain[i]!;
    if (!el.hasAttributes()) continue;
    if (el.hasAttribute("data-find-keep")) skipped = false;
    else if (el.hasAttribute("data-find-skip")) skipped = true;
    if (el.hasAttribute("data-find-join")) join = el;
  }
  return { skipped, join };
}

function collectRowHighlightRanges(
  row: HTMLElement,
  root: HTMLElement,
  rootSkipped: boolean,
  rootJoin: Element | null,
  needle: string,
): Range[] {
  // Fast row-level precheck: if the row's entire text does not contain `needle`, no text run in it can match.
  const rowText = row.textContent;
  if (!rowText || !foldFind(rowText).includes(needle)) return [];
  const { skipped: rowSkipped, join: rowJoin } = rowAncestorState(row, root, rootSkipped, rootJoin);
  const rowIsMember = row.hasAttribute("data-find-member");
  let alternatives: Map<string, AlternativeCounts> | undefined;
  let hasAnyFallback = false;
  const candidates: { range: Range; pair?: string; kind?: "primary" | "fallback" }[] = [];
  let joinOwner: Element | null = null;
  let joinNodes: Node[] = [];

  const getCounts = (pair: string): AlternativeCounts => {
    alternatives ??= new Map();
    let entry = alternatives.get(pair);
    if (!entry) {
      entry = { primary: 0, fallback: 0, hasFallback: false };
      alternatives.set(pair, entry);
    }
    return entry;
  };

  const scanMatchedRun = (anchorNode: Node, text: string, firstAt: number, joined?: Node[]) => {
    // Only matched runs need an ancestor walk to resolve their presentation.
    const presentation = anchorNode.parentElement?.closest<HTMLElement>("[data-find-primary], [data-find-fallback]");
    const pair = presentation?.dataset.findPrimary ?? presentation?.dataset.findFallback;
    const kind = presentation?.hasAttribute("data-find-primary") ? "primary" : "fallback";
    const counts = pair === undefined ? undefined : getCounts(pair);
    let locate: ((at: number, end: boolean) => [Node, number]) | undefined;
    for (let at = firstAt; at >= 0; at = text.indexOf(needle, at + needle.length)) {
      const range = document.createRange();
      if (!joined) {
        range.setStart(anchorNode, at);
        range.setEnd(anchorNode, at + needle.length);
      } else {
        locate ??= joinedFindCursor(joined);
        range.setStart(...locate(at, false));
        range.setEnd(...locate(at + needle.length, true));
      }
      if (counts) counts[kind]++;
      candidates.push({ range, pair, kind });
    }
  };

  const scanSingle = (node: Node) => {
    const raw = node.textContent;
    if (!raw) return;
    const text = foldFind(raw);
    const at = text.indexOf(needle);
    if (at < 0) return;
    scanMatchedRun(node, text, at);
  };

  const flushJoin = () => {
    const len = joinNodes.length;
    if (len === 0) return;
    if (len === 1) {
      scanSingle(joinNodes[0]!);
    } else {
      let combined = "";
      for (let i = 0; i < len; i += 1) combined += joinNodes[i]!.textContent ?? "";
      const text = foldFind(combined);
      const at = text.indexOf(needle);
      if (at >= 0) scanMatchedRun(joinNodes[0]!, text, at, joinNodes);
    }
    joinNodes = [];
    joinOwner = null;
  };

  const visit = (parent: Node, skipped: boolean, activeJoin: Element | null, underNonMemberRow: boolean) => {
    for (let child = parent.firstChild; child; child = child.nextSibling) {
      if (child.nodeType === 3) {
        if (skipped) continue;
        if (activeJoin) {
          if (activeJoin === joinOwner) {
            joinNodes.push(child);
          } else {
            flushJoin();
            joinOwner = activeJoin;
            joinNodes = [child];
          }
        } else {
          if (joinNodes.length) flushJoin();
          scanSingle(child);
        }
        continue;
      }
      if (child.nodeType !== 1) continue;
      const el = child as HTMLElement;
      if (!el.hasAttributes()) {
        visit(el, skipped, activeJoin, underNonMemberRow);
        continue;
      }
      const hasRowId = el.hasAttribute("data-row-id");
      const isMember = el.hasAttribute("data-find-member");
      // A member row drawn inside this one (`data-find-member`) counts its own matches, never twice.
      if (isMember && hasRowId && underNonMemberRow) continue;
      if (el.hasAttribute("data-find-fallback")) {
        const key = el.dataset.findFallback;
        if (key !== undefined) {
          getCounts(key).hasFallback = true;
          hasAnyFallback = true;
        }
      }
      const nextSkipped = el.hasAttribute("data-find-keep")
        ? false
        : el.hasAttribute("data-find-skip")
          ? true
          : skipped;
      const nextJoin = el.hasAttribute("data-find-join") ? el : activeJoin;
      const nextUnderNonMember = hasRowId && !isMember ? false : underNonMemberRow;
      visit(el, nextSkipped, nextJoin, nextUnderNonMember);
    }
  };

  visit(row, rowSkipped, rowJoin, !rowIsMember);
  flushJoin();

  if (!hasAnyFallback || !alternatives) return candidates.map(({ range }) => range);
  // Alternate presentations share one indexed value. Prefer Markdown only when its light-DOM
  // ranges cover every Raw occurrence of this query. Otherwise use Raw for the whole value:
  // mixing copies by ordinal would misidentify a hidden URL preceding a visible occurrence.
  return candidates
    .filter(({ pair, kind }) => {
      const counts = pair === undefined ? undefined : alternatives!.get(pair);
      if (!counts?.hasFallback) return true;
      return kind === (counts.primary === counts.fallback ? "primary" : "fallback");
    })
    .map(({ range }) => range);
}

export function paintFindHighlights(
  root: HTMLElement,
  query: string,
  active?: { rowId: string; card: boolean; occurrence: number },
): Range | undefined {
  const highlights = registry();
  const Highlight = (globalThis as unknown as { Highlight?: new (...ranges: Range[]) => unknown }).Highlight;
  const needle = foldFind(query);
  if (!highlights || !Highlight || !needle) {
    clearFindHighlights();
    return undefined;
  }
  const all: Range[] = [];
  let current: Range | undefined;
  const rootSkipped = findSkipped(root);
  const rootJoin = root.closest("[data-find-join]");
  for (const row of root.querySelectorAll<HTMLElement>("[data-row-id]")) {
    const ranges = collectRowHighlightRanges(row, root, rootSkipped, rootJoin, needle);
    if (ranges.length) all.push(...ranges);
    // The row that draws the match (an edit and its edited-files card share an id).
    if (active && row.dataset.rowId === active.rowId && (row.dataset.rowCard === "true") === active.card) {
      if (ranges.length) current = ranges[Math.min(active.occurrence, ranges.length - 1)];
    }
  }
  if (all.length === 0) {
    clearFindHighlights();
    return undefined;
  }
  highlights.set(FIND_HIGHLIGHT, new Highlight(...all.filter((range) => range !== current)));
  if (current) highlights.set(FIND_ACTIVE_HIGHLIGHT, new Highlight(current));
  else highlights.delete(FIND_ACTIVE_HIGHLIGHT);
  paintAdaptiveFind(root.ownerDocument, FIND_HIGHLIGHT, CHAT_FIND_COLORS, all, current ? [current] : []);
  return current;
}
