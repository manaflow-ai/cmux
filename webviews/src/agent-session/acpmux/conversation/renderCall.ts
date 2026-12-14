// Tool calls that hand the transcript HTML to show live: `cmux mcp`'s `render` and T3 Code's
// `html_render`, under whatever prefix the harness gives an MCP tool (`mcp__cmux__render`,
// `cmux.render`, `cmux/render`). An ended turn draws each as a render card (RenderCard.tsx).
// A harness with no render tool writes the page in a ```cmux-render fence instead (renderFence).
// A render that names an earlier render's id updates that card in place (cx-ncc.94, `renderPages`).
import { createContext } from "react";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { documentName, type Artifact } from "./artifactPreview";
import { isCmuxExec, readAnswer } from "./cmuxExec";
import { mcpCall } from "./mcpCalls";
import { PrefixFlatCache } from "./prefixFlatMap";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type RenderPane = {
  html: string;
  /// Local `.html` path for file-backed panes (`render({ pair: [{ path }] })`), loaded via `render.load`.
  path?: string;
  /// Optional caption over one pane of a paired render card (for example "Before" / "After").
  label?: string;
};

export type RenderCall = {
  html: string;
  /// Local `.html` path for file-backed render calls (`render({ path })`), loaded via `render.load`.
  path?: string;
  /// Two pages shown side-by-side in one card (`render({ pair: [left, right] })`).
  pair?: [RenderPane, RenderPane];
  /// The card's heading, when the call names one.
  title?: string;
  /// The page's render id (`renderId`): the id an update named, else the page's own. A fence has none.
  id?: string;
  /// The call named an earlier render's id: it updates that card.
  update?: boolean;
};

/// A render card's frame height before the page reports one (RenderCard.tsx).
export const RENDER_FRAME_MIN_HEIGHT = 120;

/// The tool's own name at the end of its title; a trailing "(server)" note is allowed.
const NAME = /(?:^|[_./:\s])(?:html_)?render(?:\s*\([^)]*\))?$/i;
/// Code-mode `cmux_exec` calls that invoked `cmux.render(...)` record the page on `call_log[].shown`.
const EXEC_NAME = /(?:^|[_./:\s])cmux_exec(?:\s*\([^)]*\))?$/i;

/// Statuses of a call that did not render: it failed, or its turn was cancelled before it ran.
const NOT_RENDERED = new Set(["failed", "pending", "in_progress"]);

/// A `cmux mcp` refusal (`state: "not_run"`) in a call's output, for a harness that reports the
/// refused call as completed; a receipt says `rendered: true`.
const REFUSED = /"state"\s*:\s*"not_run"/;
const RENDERED = /"rendered"\s*:\s*true/;

/// Each tool call's render, read once: a snapshot keeps an unchanged call's object, and its input
/// can be a page of up to 1 MiB.
const calls = new WeakMap<Tool, RenderCall | null>();

/// The HTML a tool call renders, or nil for every other call and one that did not run.
export function renderCall(tool: Tool): RenderCall | undefined {
  let call = calls.get(tool);
  if (call === undefined) {
    call = readCall(tool) ?? null;
    calls.set(tool, call);
  }
  return call ?? undefined;
}

function readCall(tool: Tool): RenderCall | undefined {
  if (NOT_RENDERED.has(tool.status ?? "")) return undefined;
  const call = mcpCall(tool);
  if (call && isCmuxExec(call)) return readExecRender(tool.output);
  if (call && /^(?:html_)?render$/i.test(call.tool)) {
    if (tool.output && REFUSED.test(tool.output) && !RENDERED.test(tool.output)) return undefined;
    return buildRenderCall(isRecord(call.args) ? call.args : undefined, parseInput(tool.output));
  }
  const title = tool.title.trim();
  if (NAME.test(title)) {
    if (tool.output && REFUSED.test(tool.output) && !RENDERED.test(tool.output)) return undefined;
    return buildRenderCall(parseInput(tool.inputSummary), parseInput(tool.output));
  }
  if (EXEC_NAME.test(title) || isWrappedCmuxExec(tool, Boolean(call))) return readExecRender(tool.output);
  return undefined;
}

const MAX_EXEC_RENDER_CHARS = 1_000_000;
const MAX_NESTED_RENDER_NODES = 256;
const MAX_NESTED_RENDER_FANOUT = 64;
const WRAPPED_CMUX_EXEC_CALL = /(?:tools\.cmux\.)?cmux_exec\s*\(/;

/// A harness wrapper (such as OpenCode's code-mode `execute` tool) that runs `cmux_exec` without
/// naming `cmux_exec` in `tool.title`. Rejects shell commands, file/search/fetch tools, and
/// third-party MCP tools so external tool outputs cannot spoof a render card.
function isWrappedCmuxExec(tool: Tool, hasMcpCall: boolean): boolean {
  if (hasMcpCall || tool.command) return false;
  if (tool.kind && tool.kind !== "other") return false;
  if (tool.title.trim().toLowerCase() !== "execute") return false;
  return Boolean(tool.inputSummary && WRAPPED_CMUX_EXEC_CALL.test(tool.inputSummary));
}

function readExecRender(output: string | undefined): RenderCall | undefined {
  if (!output || output.length > MAX_EXEC_RENDER_CHARS) return undefined;
  const fromAnswer = pickShownRender(readAnswer(output)?.callLog);
  if (fromAnswer) return fromAnswer;
  if (!output.includes('"call_log"')) return undefined;
  return findNestedRender(parseInput(output), 0, { left: MAX_NESTED_RENDER_NODES });
}

function pickShownRender(
  log: readonly { name?: unknown; ok?: unknown; shown?: unknown }[] | undefined,
): RenderCall | undefined {
  if (!log) return undefined;
  for (let i = log.length - 1; i >= 0; i -= 1) {
    const entry = log[i];
    if (entry?.name === "render" && entry.ok === true && isRecord(entry.shown)) {
      const call = buildRenderCall(entry.shown);
      if (call) return call;
    }
  }
  return undefined;
}

function findNestedRender(value: unknown, depth: number, budget: { left: number }): RenderCall | undefined {
  if (depth > 4 || value == null || budget.left <= 0) return undefined;
  budget.left -= 1;
  if (typeof value === "string") {
    return value.length <= MAX_EXEC_RENDER_CHARS && value.includes('"call_log"')
      ? findNestedRender(parseInput(value), depth + 1, budget)
      : undefined;
  }
  if (Array.isArray(value)) {
    const stop = Math.max(0, value.length - MAX_NESTED_RENDER_FANOUT);
    for (let i = value.length - 1; i >= stop && budget.left > 0; i -= 1) {
      const call = findNestedRender(value[i], depth + 1, budget);
      if (call) return call;
    }
    return undefined;
  }
  if (!isRecord(value)) return undefined;
  if (Array.isArray(value.call_log)) {
    const call = pickShownRender(value.call_log);
    if (call) return call;
  }
  let seen = 0;
  for (const child of Object.values(value)) {
    if (seen >= MAX_NESTED_RENDER_FANOUT || budget.left <= 0) break;
    seen += 1;
    const call = findNestedRender(child, depth + 1, budget);
    if (call) return call;
  }
  return undefined;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function parsePane(item: unknown, outItem?: unknown): RenderPane | undefined {
  if (!isRecord(item)) return undefined;
  const label = typeof item.label === "string" && item.label.trim() ? item.label.trim() : undefined;
  if (typeof item.html === "string" && item.html.trim()) {
    return { html: item.html, ...(label ? { label } : {}) };
  }
  const outRec = isRecord(outItem) ? outItem : undefined;
  const path =
    typeof outRec?.path === "string" && outRec.path.trim()
      ? outRec.path.trim()
      : typeof item.path === "string" && item.path.trim()
        ? item.path.trim()
        : undefined;
  if (!path) return undefined;
  return { html: "", path, ...(label ? { label } : {}) };
}

function buildRenderCall(
  input: Record<string, unknown> | undefined,
  output?: Record<string, unknown>,
): RenderCall | undefined {
  const update = typeof input?.id === "string" && input.id ? input.id : undefined;
  // A persisted inline page is shown by path: its card keeps the id of the html it was persisted from.
  const outputId =
    typeof output?.id === "string" && output.id
      ? output.id
      : typeof input?.renderId === "string" && input.renderId
        ? input.renderId
        : undefined;
  if (Array.isArray(input?.pair) && input.pair.length === 2) {
    const outPair = Array.isArray(output?.pair) ? output.pair : undefined;
    const left = parsePane(input.pair[0], outPair?.[0]);
    const right = parsePane(input.pair[1], outPair?.[1]);
    if (!left || !right) return undefined;
    const title =
      typeof input.title === "string" && input.title.trim()
        ? input.title.trim()
        : left.label && right.label
          ? `${left.label} vs ${right.label}`
          : undefined;
    const seed = `${left.path ?? left.html}\0${right.path ?? right.html}`;
    return update
      ? { html: "", pair: [left, right], title, id: update, update: true }
      : { html: "", pair: [left, right], title, id: outputId ?? renderId(seed) };
  }
  const html = input?.html;
  if (typeof html === "string" && html.trim()) {
    // A call with no title of its own is named by its page's <title>, as a fence's card is.
    const title =
      typeof input?.title === "string" && input.title.trim()
        ? input.title.trim()
        : documentName({ kind: "html", lang: "html", code: html }) || undefined;
    return update ? { html, title, id: update, update: true } : { html, title, id: renderId(html) };
  }
  const path =
    typeof output?.path === "string" && output.path.trim()
      ? output.path.trim()
      : typeof input?.path === "string" && input.path.trim()
        ? input.path.trim()
        : undefined;
  if (!path) return undefined;
  const title =
    typeof input?.title === "string" && input.title.trim()
      ? input.title.trim()
      : path.split(/[\\/]/).pop() || undefined;
  return update
    ? { html: "", path, title, id: update, update: true }
    : { html: "", path, title, id: outputId ?? renderId(path) };
}

/// The id `cmux mcp`'s render returns for a page (cmux-tui render_tool.rs `render_id`): `r`, FNV-1a 32
/// of its UTF-8 bytes in 8 hex digits, then its byte length in hex.
export function renderId(html: string): string {
  let id = ids.get(html);
  if (id) return id;
  const bytes = new TextEncoder().encode(html);
  let hash = 0x811c9dc5;
  for (const byte of bytes) hash = Math.imul(hash ^ byte, 0x01000193) >>> 0;
  id = `r${hash.toString(16).padStart(8, "0")}${bytes.length.toString(16)}`;
  // A page's id is read on every snapshot: a bounded cache, not a growing one.
  if (ids.size >= 256) ids.clear();
  ids.set(html, id);
  return id;
}
const ids = new Map<string, string>();

function sameRenderContent(a: RenderCall, b: RenderCall): boolean {
  if (a.html !== b.html || a.path !== b.path) return false;
  if (!a.pair && !b.pair) return true;
  if (!a.pair || !b.pair) return false;
  return (
    a.pair[0].html === b.pair[0].html &&
    a.pair[0].path === b.pair[0].path &&
    a.pair[1].html === b.pair[1].html &&
    a.pair[1].path === b.pair[1].path
  );
}

/// A render card: the call that drew it (its key, a tool-call id), the render id it answers to (its
/// first page's), and every page it showed, oldest first.
export type RenderPage = { first: string; id: string; calls: RenderCall[] };

/// Each render call's card, by the call's tool-call id. A render without an id is always a card of
/// its own, even for a page the chat showed before. A render with an id (an update, cx-ncc.94) joins
/// the most recent card that answers to that id, which shows its last page; one that finds none is
/// its own card.
export function renderPages(rows: readonly AcpmuxRow[]): Map<string, RenderPage> {
  // Read on every snapshot: only the rows after the last kept one are read again
  // (prefixFlatMap.ts), so a snapshot costs the rows it changed.
  const found = renderCallReads.read(rows).items;
  const kept = lastPages.get(found);
  if (kept) return kept;
  // A kept prefix with no changed render calls retains the items array, even when another chat
  // rendered in between. When an activity row itself changes, its render calls can still be the
  // same; check a few recent lists without keeping their transcript or HTML alive.
  const live: WeakRef<readonly [string, RenderCall][]>[] = [];
  let same: Map<string, RenderPage> | undefined;
  for (const ref of recentPages) {
    const previous = ref.deref();
    if (!previous) continue;
    const pages = lastPages.get(previous);
    if (!pages) continue;
    live.push(ref);
    if (
      !same &&
      previous.length === found.length &&
      previous.every(([id, call], index) => id === found[index]![0] && call === found[index]![1])
    )
      same = pages;
  }
  const pages = same ?? buildRenderPages(found);
  ownedRenderPages.add(pages);
  lastPages.set(found, pages);
  recentPages = [new WeakRef(found), ...live].slice(0, 4);
  return pages;
}

function buildRenderPages(found: readonly [string, RenderCall][]): Map<string, RenderPage> {
  const pages = new Map<string, RenderPage>();
  const latest = new Map<string, RenderPage>();
  for (const [id, call] of found) {
    const card = call.update ? latest.get(call.id!) : undefined;
    if (card) {
      // The same page again (a new title) replaces the last; another page is the next version.
      const prev = card.calls.at(-1)!;
      if (sameRenderContent(prev, call)) card.calls[card.calls.length - 1] = call;
      else card.calls.push(call);
      pages.set(id, card);
      continue;
    }
    const page = { first: id, id: call.id!, calls: [call] };
    pages.set(id, page);
    latest.set(page.id, page);
  }
  return pages;
}
const renderCallReads = new PrefixFlatCache<AcpmuxRow, [string, RenderCall]>(rowRenderCalls);
/// The pages of each kept item list; a closed chat leaves no strongly held list or result here.
const lastPages = new WeakMap<readonly [string, RenderCall][], Map<string, RenderPage>>();
let recentPages: WeakRef<readonly [string, RenderCall][]>[] = [];
// Only maps built here have the immutable snapshot contract. Other callers can supply a map.
const ownedRenderPages = new WeakSet<Map<string, RenderPage>>();

/// One row's render calls with an id, by tool-call id.
function rowRenderCalls(row: AcpmuxRow): [string, RenderCall][] {
  if (row.kind !== "activity") return [];
  const found: [string, RenderCall][] = [];
  for (const item of row.items ?? []) {
    const call = item.tool && renderCall(item.tool);
    if (call?.id) found.push([item.tool!.id, call]);
  }
  return found;
}

/// The open chat's render pages (`renderPages`); unset where there is no transcript (a gallery).
export const RenderPages = createContext<Map<string, RenderPage> | undefined>(undefined);

// A render page is rebuilt when its calls change. Keep one projection per live page; aliases
// carry their own render key, but alternating aliases cannot accumulate a list per historical call.
const renderVersionLists = new WeakMap<RenderPage, { render: string; versions: readonly Artifact[] }>();

/// The pages a render card's Open lists as its versions, oldest first (`render` is the card's key);
/// nil for a document that is not a render card's (the fence versions apply, artifactVersions.ts).
export function renderVersions(pages: Map<string, RenderPage>, artifact: Artifact): readonly Artifact[] | undefined {
  const render = artifact.render;
  if (!render) return undefined;
  const page = pages.get(render);
  if (!page) return undefined;
  const owned = ownedRenderPages.has(pages);
  const cached = owned ? renderVersionLists.get(page) : undefined;
  if (cached?.render === render) return cached.versions;
  const versions: Artifact[] = page.calls.map((call) => ({ kind: "html", lang: "html", code: call.html, render }));
  if (owned) renderVersionLists.set(page, { render, versions });
  return versions;
}

function parseInput(summary: string | undefined): Record<string, unknown> | undefined {
  if (!summary) return undefined;
  try {
    const value: unknown = JSON.parse(summary);
    return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}

/// The fence language whose closed block draws as a render card in the reply (Markdown.tsx).
export const RENDER_FENCE = "cmux-render";

/// The page a reply's fence renders, or nil for every other fence. Its heading is the page's <title>.
export function renderFence(lang: string, code: string): RenderCall | undefined {
  if (lang.toLowerCase() !== RENDER_FENCE || !code.trim()) return undefined;
  const title = documentName({ kind: "html", lang: "html", code });
  return title ? { html: code, title } : { html: code };
}
