// What a chat has produced so far, read from its transcript's tool calls: the pull requests it
// opened, the files it wrote, its subagents, the wakeups it scheduled and the web pages it
// read. The summary card lists them (SummaryCard.tsx, SummaryBody.tsx).
import { toolFiles, type TurnFile } from "../diff";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { isSubagentGroup } from "../subagents/subagentRows";
import { mcpCall, mcpIsObservational, mcpPlainName } from "../conversation/mcpCalls";
import { editedPaths } from "../toolPaths";
import { cmuxLinkTarget } from "../conversation/cmuxLinks";
import { LayeredMap } from "../conversation/layeredMap";
import { notedKeptPrefix, PrefixFilter, PrefixFlatCache } from "../conversation/prefixFlatMap";
import {
  pullRequestSourceCommand,
  isMutatedSummaryRows,
  transcriptPullRequestsCached,
  transcriptSummaryVersion,
  type SummaryPullRequest,
} from "./transcriptPullRequests";

export type { PullRequestState, SummaryPullRequest } from "./transcriptPullRequests";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type SummarySubagent = { id: string; title: string; state: "running" | "done" | "failed" };
export type SummaryWakeup = {
  id: string;
  text: string;
  /// Claude's ScheduleWakeup (`wakeup`) or CronCreate (`cron`).
  kind: "wakeup" | "cron";
  cron?: string;
  /// When the call was made (epoch ms, the session's clock), when known.
  startedAt?: number;
  /// A wakeup's time: its call's start plus its `delaySeconds`.
  dueAt?: number;
  /// A cron job's `recurring` (Claude's default is true); false runs it once.
  recurring?: boolean;
  /// A later CronDelete named this job: when it ran.
  cancelledAt?: number;
  /// The call failed, so nothing was scheduled.
  failed?: true;
};
export type SummarySourceKind = "url" | "pullRequest" | "issue" | "file" | "mcp" | "image";
/// `image`: a pasted image's id in its prompt, its bytes when the prompt carried them, and the app
/// it was copied from when acpmux kept that (its Sources row reads "<source> screenshot 2").
export type SummarySource = {
  url?: string;
  label: string;
  kind?: SummarySourceKind;
  image?: { id: string; src?: string; source?: string };
};
export type SummaryBackgroundTask = {
  id: string;
  command: string;
  /// What the call says it does (Claude's Bash `description`), when it says.
  description?: string;
  state: "running" | "completed" | "failed" | "stopped";
  /// When its call started (epoch ms), for its elapsed time; absent for one known from its end only.
  startedAt?: number;
};
export type SessionSummary = {
  /// The chat's project folder; absent leaves Outputs unscoped.
  cwd?: string;
  scheduled: SummaryWakeup[];
  pullRequests: SummaryPullRequest[];
  outputs: TurnFile[];
  subagents: SummarySubagent[];
  sources: SummarySource[];
  backgroundTasks: SummaryBackgroundTask[];
};

const NONE: readonly never[] = [];
const EMPTY_SUBAGENTS: SummarySubagent[] = [];
const EMPTY_FILES: TurnFile[] = [];
const subagentGroups = new PrefixFilter<AcpmuxRow>(isSubagentGroup);

/// Non-pending tool calls that carry file diffs (`toolFiles` ignores pending and diff-less tools):
/// unchanged non-edit tool calls keep the exact same items array so `outputsFor` hits in O(1).
const diffToolReads = new PrefixFlatCache<AcpmuxRow, Tool>((row) => {
  if (row.kind !== "activity" || !row.items?.length) return NONE;
  let out: Tool[] | undefined;
  for (let i = 0; i < row.items.length; i += 1) {
    const tool = row.items[i]!.tool;
    if (tool && tool.status !== "pending" && tool.diffs && tool.diffs.length > 0) {
      if (!out) out = [tool];
      else out.push(tool);
    }
  }
  return out ?? NONE;
});

const diffFilesCache = new WeakMap<readonly Tool[], TurnFile[]>();
const scopedFilesCache = new WeakMap<readonly TurnFile[], Map<string, TurnFile[]>>();

/// `think` tool calls with a non-empty title (legacy Claude Task subagents): unchanged non-think
/// tool calls keep the exact same items array so `subagents` hits in O(1).
const thinkToolReads = new PrefixFlatCache<AcpmuxRow, Tool>((row) => {
  if (row.kind !== "activity" || !row.items?.length) return NONE;
  let out: Tool[] | undefined;
  for (let i = 0; i < row.items.length; i += 1) {
    const tool = row.items[i]!.tool;
    if (tool && tool.kind === "think" && tool.title.trim() !== "") {
      if (!out) out = [tool];
      else out.push(tool);
    }
  }
  return out ?? NONE;
});

const subagentsCache = new WeakMap<readonly AcpmuxRow[], WeakMap<readonly Tool[], SummarySubagent[]>>();

/// The session's own subagents, from its subagent groups (subagents/subagentFold.ts); records
/// from before acpmux reported subagents carry Claude's Task tool as a `think` tool call titled
/// with the subagent's description instead.
function subagents(rows: readonly AcpmuxRow[]): SummarySubagent[] {
  const mutated = isMutatedSummaryRows(rows);
  let groups: readonly AcpmuxRow[];
  let thinkTools: readonly Tool[];
  if (mutated) {
    const g: AcpmuxRow[] = [];
    const t: Tool[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (isSubagentGroup(row)) g.push(row);
      if (row.kind === "activity" && row.items?.length) {
        for (let j = 0; j < row.items.length; j += 1) {
          const tool = row.items[j]!.tool;
          if (tool && tool.kind === "think" && tool.title.trim() !== "") t.push(tool);
        }
      }
    }
    groups = g;
    thinkTools = t;
  } else {
    groups = subagentGroups.read(rows).items;
    thinkTools = thinkToolReads.read(rows).items;
  }
  if (groups.length === 0 && thinkTools.length === 0) return EMPTY_SUBAGENTS;
  let byThink = subagentsCache.get(groups);
  const cached = byThink?.get(thinkTools);
  if (cached) return cached;
  const out: SummarySubagent[] = [];
  for (let i = 0; i < groups.length; i += 1) {
    const list = groups[i]!.subagents;
    if (!list) continue;
    for (let j = 0; j < list.length; j += 1) {
      const agent = list[j]!;
      out.push({
        id: agent.id,
        title: agent.name,
        state: agent.state === "running" ? "running" : agent.state === "completed" ? "done" : "failed",
      });
    }
  }
  for (let i = 0; i < thinkTools.length; i += 1) {
    const tool = thinkTools[i]!;
    out.push({
      id: tool.id,
      title: tool.title,
      state: tool.status === "completed" ? "done" : tool.status === "failed" ? "failed" : "running",
    });
  }
  if (!byThink) subagentsCache.set(groups, (byThink = new WeakMap()));
  byThink.set(thinkTools, out);
  return out;
}

/// A tool call's input: `inputSummary` carries its `rawInput` as JSON. Parsed once per call: each
/// summary reads the input of every background shell again, and a chat of 28,408 of them parsed
/// each one three times per summary. A call is never edited in place (direct.ts `mergeToolItem` and
/// `markBackgroundCall` make a new one); the text is checked all the same. Callers only read it.
const EMPTY_FIELDS: Record<string, unknown> = Object.freeze({});

function startsLikeJsonObjectOrArray(text: string): boolean {
  let i = 0;
  const len = text.length;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 10 && c !== 13) return c === 123 || c === 91;
    i += 1;
  }
  return false;
}

function input(tool: Tool): Record<string, unknown> {
  const kept = inputs.get(tool);
  if (kept && kept.text === tool.inputSummary) return kept.fields;
  const raw = tool.inputSummary;
  let fields: Record<string, unknown> = EMPTY_FIELDS;
  if (raw && startsLikeJsonObjectOrArray(raw)) {
    try {
      const value: unknown = JSON.parse(raw);
      if (value && typeof value === "object") fields = value as Record<string, unknown>;
    } catch {
      // Not JSON: no fields.
    }
  }
  inputs.set(tool, { text: raw, fields });
  return fields;
}
const inputs = new WeakMap<Tool, { text: string | undefined; fields: Record<string, unknown> }>();

const field = (value: unknown) => (typeof value === "string" && value.trim() ? value.trim() : undefined);

/// Claude Code clamps a wakeup's delay to one minute ... one hour.
const WAKEUP_DELAY_SECONDS = { min: 60, max: 3600 };

const SCHEDULING = /^(ScheduleWakeup|CronCreate)\b/;

const CRON_DELETE = /^CronDelete\b/;

function isWordOrDash(code: number): boolean {
  return (
    (code >= 48 && code <= 57) ||
    (code >= 65 && code <= 90) ||
    (code >= 97 && code <= 122) ||
    code === 95 ||
    code === 45
  );
}

function containsBoundedId(text: string, id: string): boolean {
  const idLen = id.length;
  if (idLen === 0) return true;
  const textLen = text.length;
  let at = text.indexOf(id);
  while (at >= 0) {
    const beforeOk = at === 0 || !isWordOrDash(text.charCodeAt(at - 1));
    const end = at + idLen;
    const afterOk = end === textLen || !isWordOrDash(text.charCodeAt(end));
    if (beforeOk && afterOk) return true;
    at = text.indexOf(id, at + 1);
  }
  return false;
}

/// Wakeups and cron jobs the agent scheduled for itself (Claude's ScheduleWakeup and CronCreate),
/// named by their reason or prompt, with a cron job's schedule, when each was made and, for a
/// wakeup, when it is due; a cron job a later CronDelete named carries when it was removed. A
/// failed call is kept, marked, so it reads as failed rather than ahead (session-info/scheduled.ts).
/// From the calls already picked out: the scheduling calls and the CronDelete calls, in transcript order.
function scheduledFrom(scheduling: readonly Tool[], cronDeletes: readonly Tool[]): SummaryWakeup[] {
  // CronDelete names the job by the id its CronCreate's result printed.
  const deletes: { id: string; at: number | undefined }[] = [];
  for (let i = 0; i < cronDeletes.length; i += 1) {
    const tool = cronDeletes[i]!;
    if (tool.status === "failed") continue;
    const id = field(input(tool).id);
    if (id) deletes.push({ id, at: tool.startedAt });
  }
  return scheduling.map((tool): SummaryWakeup => {
    const fields = input(tool);
    const kind = tool.title.startsWith("ScheduleWakeup") ? "wakeup" : "cron";
    const delay = typeof fields.delaySeconds === "number" ? fields.delaySeconds : undefined;
    const startedAt = tool.startedAt;
    const dueAt =
      kind === "wakeup" && startedAt !== undefined && delay !== undefined && Number.isFinite(delay)
        ? startedAt + Math.min(WAKEUP_DELAY_SECONDS.max, Math.max(WAKEUP_DELAY_SECONDS.min, delay)) * 1000
        : undefined;
    const output = tool.output ?? "";
    let deleted: { id: string; at: number | undefined } | undefined;
    if (kind === "cron" && output) {
      for (let i = 0; i < deletes.length; i += 1) {
        const entry = deletes[i]!;
        if (containsBoundedId(output, entry.id)) {
          deleted = entry;
          break;
        }
      }
    }
    const cron = field(fields.cron);
    return {
      id: tool.id,
      text: field(fields.reason) ?? field(fields.prompt) ?? tool.title,
      kind,
      ...(cron ? { cron } : {}),
      ...(startedAt !== undefined ? { startedAt } : {}),
      ...(dueAt !== undefined ? { dueAt } : {}),
      ...(typeof fields.recurring === "boolean" ? { recurring: fields.recurring } : {}),
      ...(deleted ? { cancelledAt: deleted.at ?? startedAt ?? 0 } : {}),
      ...(tool.status === "failed" ? { failed: true as const } : {}),
    };
  });
}

const GITHUB_REFERENCE_URL = /^https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/(pull|issues)\/(\d+)(?:\/[^\s]*)?$/;
const GITHUB_SOURCE_URL = /^https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/(?:pull|issues)\/(\d+)/;
const sourceKey = (source: SummarySource) => {
  if (source.image) return `image:${source.image.id}`;
  const url = source.url;
  if (url && url.startsWith("https://github.com/") && (url.includes("/pull/") || url.includes("/issues/"))) {
    const github = GITHUB_SOURCE_URL.exec(url);
    if (github) return `github:${github[1]!.toLowerCase()}/${github[2]!.toLowerCase()}#${github[3]}`;
  }
  return `${source.kind ?? "url"}:${url ?? source.label}`;
};
// Revision ownership lets old summaries go when their producer and snapshots release them.
const summaryCache = new WeakMap<object, { repository?: string | null; cwd?: string; summary: SessionSummary }[]>();
const normalizedPath = (path: string) => {
  const absolute = path.startsWith("/");
  const parts: string[] = [];
  for (const part of path.split("/")) {
    if (!part || part === ".") continue;
    if (part === "..") {
      if (parts.length > 0 && parts.at(-1) !== "..") parts.pop();
      else if (!absolute) parts.push(part);
      continue;
    }
    parts.push(part);
  }
  const compact = `${absolute ? "/" : ""}${parts.join("/")}`;
  return compact || (absolute ? "/" : ".");
};

/// Outputs belong to the chat's project folder. Relative tool paths are already rooted there;
/// absolute paths must stay under `cwd`, so scratch files such as `/tmp/m1076.txt` never appear.
export function projectPathAllowed(path: string, cwd?: string): boolean {
  if (!path || path.startsWith("~")) return false;
  if (!path.startsWith("/")) return !path.split("/").includes("..");
  if (!cwd) return false;
  const root = normalizedPath(cwd);
  const normalized = normalizedPath(path);
  if (root === "/") return true;
  return normalized === root || normalized.startsWith(`${root}/`);
}

export function filesInProject(files: readonly TurnFile[], cwd?: string): TurnFile[] {
  if (files.length === 0) return [];
  const root = cwd ? normalizedPath(cwd) : undefined;
  const rootPrefix = root && root !== "/" ? `${root}/` : undefined;
  const out: TurnFile[] = [];
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    const path = file.canonical ?? file.path;
    if (!path || path.startsWith("~")) continue;
    if (!path.startsWith("/")) {
      if (!path.split("/").includes("..")) out.push(file);
      continue;
    }
    if (!root) continue;
    if (root === "/") {
      out.push(file);
      continue;
    }
    const normalized = normalizedPath(path);
    if (normalized === root || normalized.startsWith(rootPrefix!)) out.push(file);
  }
  return out;
}

function outputsFor(rows: readonly AcpmuxRow[], cwd?: string): TurnFile[] {
  if (isMutatedSummaryRows(rows)) {
    const diffTools: Tool[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (row.kind !== "activity" || !row.items?.length) continue;
      for (let j = 0; j < row.items.length; j += 1) {
        const tool = row.items[j]!.tool;
        if (tool && tool.status !== "pending" && tool.diffs && tool.diffs.length > 0) diffTools.push(tool);
      }
    }
    if (diffTools.length === 0) return EMPTY_FILES;
    const files = toolFiles(diffTools, { known: true });
    return cwd === undefined ? files : filesInProject(files, cwd);
  }
  const diffTools = diffToolReads.read(rows).items;
  if (diffTools.length === 0) return EMPTY_FILES;
  let files = diffFilesCache.get(diffTools);
  if (!files) {
    files = toolFiles(diffTools, { known: true });
    diffFilesCache.set(diffTools, files);
  }
  if (cwd === undefined) return files;
  let byCwd = scopedFilesCache.get(files);
  const cached = byCwd?.get(cwd);
  if (cached) return cached;
  const scoped = filesInProject(files, cwd);
  if (!byCwd) scopedFilesCache.set(files, (byCwd = new Map()));
  byCwd.set(cwd, scoped);
  return scoped;
}

/// What one row, or one call in it, gives Sources before the chat's pull requests are known: a
/// source as it lists, or a link, with its parts when it is a GitHub pull request or issue (what
/// it lists as depends on what the chat did to that pull request, `sources`).
type SourceFind =
  | { source: SummarySource }
  | { url: string; label: string; github: { owner: string; repo: string; path: string; number: string } };

/// A row's finds and their place in it: a call's index / 1000 in its activity row, else 0.
type SourcePart = { at: number; finds: readonly SourceFind[] };

/// Characters forbidden immediately before a scheme (`(?<![\w.+-])`).
function isSchemeBoundaryBlock(code: number): boolean {
  return (
    (code >= 48 && code <= 57) ||
    (code >= 65 && code <= 90) ||
    (code >= 97 && code <= 122) ||
    code === 95 ||
    code === 46 ||
    code === 43 ||
    code === 45
  );
}

/// Characters allowed in a `cmux-<suffix>` scheme (`[a-z0-9-]`).
function isCmuxSchemeChar(code: number): boolean {
  return (code >= 97 && code <= 122) || (code >= 48 && code <= 57) || code === 45;
}

/// Characters that terminate a URL (`[\s"'<>)]`), matching JS RegExp `\s` identically.
function isUrlStopChar(code: number): boolean {
  if (
    code === 32 ||
    (code >= 9 && code <= 13) ||
    code === 34 ||
    code === 39 ||
    code === 41 ||
    code === 60 ||
    code === 62
  )
    return true;
  if (code < 0xa0) return false;
  return (
    code === 0xa0 ||
    code === 0x1680 ||
    (code >= 0x2000 && code <= 0x200a) ||
    code === 0x2028 ||
    code === 0x2029 ||
    code === 0x202f ||
    code === 0x205f ||
    code === 0x3000 ||
    code === 0xfeff
  );
}

type UrlDedupe = { first: string | undefined; set: Set<string> | undefined };

/// The web and cmux app links in `text`, in order, deduplicated per raw URL within one call
/// (identical URLs from the same row/tool share the same `order` and collapse in `sources`).
/// Uses an `indexOf("://")` scanner instead of a lookbehind regex (`matchAll`), avoiding
/// Yarr lookbehind backtracking and match-array allocations on large tool outputs.
function linkFinds(text: string, finds: SourceFind[] = [], dedupe?: UrlDedupe): SourceFind[] {
  let pos = text.indexOf("://");
  if (pos < 0) return finds;
  const len = text.length;
  const seen = dedupe ?? { first: undefined, set: undefined };
  while (pos >= 0) {
    let schemeStart = -1;
    let isHttp = false;
    if (
      pos >= 5 &&
      text.charCodeAt(pos - 1) === 115 &&
      text.charCodeAt(pos - 2) === 112 &&
      text.charCodeAt(pos - 3) === 116 &&
      text.charCodeAt(pos - 4) === 116 &&
      text.charCodeAt(pos - 5) === 104
    ) {
      schemeStart = pos - 5;
      isHttp = true;
    } else if (
      pos >= 4 &&
      text.charCodeAt(pos - 1) === 112 &&
      text.charCodeAt(pos - 2) === 116 &&
      text.charCodeAt(pos - 3) === 116 &&
      text.charCodeAt(pos - 4) === 104
    ) {
      schemeStart = pos - 4;
      isHttp = true;
    } else if (pos >= 4) {
      let s = pos;
      while (s > 0 && isCmuxSchemeChar(text.charCodeAt(s - 1))) s -= 1;
      const schemeLen = pos - s;
      if (
        schemeLen >= 4 &&
        text.charCodeAt(s) === 99 &&
        text.charCodeAt(s + 1) === 109 &&
        text.charCodeAt(s + 2) === 117 &&
        text.charCodeAt(s + 3) === 120 &&
        (schemeLen === 4 || (schemeLen >= 6 && text.charCodeAt(s + 4) === 45))
      ) {
        schemeStart = s;
      }
    }
    if (schemeStart < 0 || (schemeStart > 0 && isSchemeBoundaryBlock(text.charCodeAt(schemeStart - 1)))) {
      pos = text.indexOf("://", pos + 3);
      continue;
    }
    let end = pos + 3;
    while (end < len && !isUrlStopChar(text.charCodeAt(end))) end += 1;
    if (end === pos + 3) {
      pos = text.indexOf("://", pos + 3);
      continue;
    }
    let strippedEnd = end;
    while (strippedEnd > schemeStart) {
      const c = text.charCodeAt(strippedEnd - 1);
      if (c === 46 || c === 44 || c === 59 || c === 58 || c === 33 || c === 63) strippedEnd -= 1;
      else break;
    }
    const urlLen = strippedEnd - schemeStart;
    if (seen.first !== undefined && urlLen === seen.first.length && text.startsWith(seen.first, schemeStart)) {
      pos = text.indexOf("://", end);
      continue;
    }
    const url = text.slice(schemeStart, strippedEnd);
    let duplicate = false;
    if (seen.first === undefined) {
      seen.first = url;
    } else if (seen.set === undefined) {
      seen.set = new Set([seen.first, url]);
    } else if (seen.set.has(url)) {
      duplicate = true;
    } else {
      seen.set.add(url);
    }
    if (!duplicate) {
      if (!isHttp) {
        if (cmuxLinkTarget(url)) finds.push({ source: { url, label: url, kind: "url" } });
      } else {
        let labelStart = pos + 3 - schemeStart;
        if (url.startsWith("www.", labelStart)) labelStart += 4;
        const labelEnd = url.length > labelStart && url.charCodeAt(url.length - 1) === 47 ? url.length - 1 : url.length;
        const label = url.slice(labelStart, labelEnd);
        if (url.startsWith("https://github.com/")) {
          const q = url.indexOf("?");
          const h = url.indexOf("#");
          const cut = q >= 0 && h >= 0 ? (q < h ? q : h) : q >= 0 ? q : h;
          const normalizedUrl = cut >= 0 ? url.slice(0, cut) : url;
          const reference = GITHUB_REFERENCE_URL.exec(normalizedUrl);
          if (reference) {
            const [, owner, repo, path, number] = reference;
            finds.push({ url, label, github: { owner: owner!, repo: repo!, path: path!, number: number! } });
          } else {
            finds.push({ source: { url, label, kind: "url" } });
          }
        } else {
          finds.push({ source: { url, label, kind: "url" } });
        }
      }
    }
    pos = text.indexOf("://", end);
  }
  return finds;
}

function hasHttpScheme(text: string): boolean {
  return text.includes("https://") || text.includes("http://");
}

/// What a finished call gives Sources: the links in its title, command, input and output, a fetch
/// without one by its title, the files it read and its MCP tool. Read once per call: Session Info
/// made the summary again on every call's start and end, and read every finished call's whole
/// output for links each time (Leo, a chat of 28,408 background shells: "dam this is really slow on
/// the sesion info"). A call is never edited in place (direct.ts `mergeToolItem` makes a new one).
function toolSourceFinds(item: Tool): readonly SourceFind[] {
  if (item.status !== "completed" || (item.exitCode ?? 0) !== 0) return NONE;
  const kept = toolFinds.get(item);
  if (kept) return kept;
  const finds: SourceFind[] = [];
  const call = mcpCall(item);
  if (!call || mcpIsObservational(call)) {
    const inputFields = input(item);
    const inputCommandValue = inputFields.command;
    const inputCommandArray = Array.isArray(inputCommandValue);
    const inputCommand =
      field(inputCommandValue) ??
      (inputCommandArray
        ? inputCommandValue
            .map(String)
            .map((part) => (/\s/.test(part) ? JSON.stringify(part) : part))
            .join(" ")
        : undefined);
    const rawCommand = item.command ? item.command : inputCommandArray ? "" : (inputCommand ?? "");
    // Only sanitize shell commands that can possibly contain a URL (`://`) or a backslash line continuation.
    const command =
      rawCommand && (rawCommand.includes("://") || rawCommand.includes("\\\n"))
        ? pullRequestSourceCommand(rawCommand)
        : "";
    const title = item.command || inputCommand ? command : item.title;
    // When raw input carries a shell command, scanning the JSON would reintroduce URLs from
    // --body/--body-file payloads that the command sanitizer intentionally removed.
    const inputText = inputCommand ? "" : (item.inputSummary ?? "");
    const outputText = item.output ?? "";
    const dedupe: UrlDedupe = { first: undefined, set: undefined };
    if (title) linkFinds(title, finds, dedupe);
    if (command && command !== title) linkFinds(command, finds, dedupe);
    if (inputText) linkFinds(inputText, finds, dedupe);
    if (outputText) linkFinds(outputText, finds, dedupe);
    if (
      item.kind === "fetch" &&
      !hasHttpScheme(title) &&
      !hasHttpScheme(command) &&
      !hasHttpScheme(inputText) &&
      !hasHttpScheme(outputText)
    )
      finds.push({ source: { label: item.title } });
    if (item.kind === "read")
      for (const path of editedPaths(item)) finds.push({ source: { label: path, kind: "file" } });
    if (call) finds.push({ source: { label: mcpPlainName(call), kind: "mcp" } });
  }
  const stored = finds.length === 0 ? NONE : finds;
  toolFinds.set(item, stored);
  return stored;
}
const toolFinds = new WeakMap<Tool, readonly SourceFind[]>();

/// What one row gives Sources, its finished reply read once per row object (`replyParts`).
function sourceParts(row: AcpmuxRow): readonly SourcePart[] {
  if (row.kind === "user") {
    // The person's own sent images only: another agent's or the Chief's prompt is not what they
    // pasted, and a prompt that failed to send gave the agent nothing.
    if (row.untyped || row.from || row.failed || !row.images?.length) return NONE;
    const finds = row.images.map((image): SourceFind => ({
      source: {
        label: image.name ?? "",
        kind: "image",
        image: { id: image.id, src: image.src, ...(image.source ? { source: image.source.name } : {}) },
      },
    }));
    return [{ at: 0, finds }];
  }
  if (row.kind === "assistant") {
    if (row.streaming) return NONE;
    const kept = replyParts.get(row);
    if (kept && kept.text === row.text) return kept.parts;
    const finds = linkFinds(row.text ?? "");
    const parts = finds.length ? [{ at: 0, finds }] : NONE;
    replyParts.set(row, { text: row.text, parts });
    return parts;
  }
  if (row.kind !== "activity") return NONE;
  const parts: SourcePart[] = [];
  for (const [toolIndex, item] of (row.items ?? []).entries()) {
    const finds = item.tool ? toolSourceFinds(item.tool) : NONE;
    if (finds.length) parts.push({ at: toolIndex / 1000, finds });
  }
  return parts;
}
const replyParts = new WeakMap<AcpmuxRow, { text: string | undefined; parts: readonly SourcePart[] }>();

/// Each row's finds, read again only past the rows an update kept; a page of older rows read
/// again finds each row's and call's finds kept (`replyParts`, `toolFinds`).
const sourceReads = new PrefixFlatCache<AcpmuxRow, SourcePart>(sourceParts);

type SeenSourceSlot = { readonly source: SummarySource; readonly order: number; readonly index: number };

type SourcesState = {
  readonly itemsLen: number;
  readonly fromRef: WeakRef<readonly number[]>;
  readonly fromLen: number;
  readonly firstRowIndex: number;
  readonly lastRowIndex: number;
  readonly prRef: WeakRef<readonly SummaryPullRequest[]>;
  readonly prLen: number;
  readonly knownBase: ReadonlyMap<string, SummaryPullRequest>;
  readonly knownOverlay: LayeredMap<SummaryPullRequest>;
  readonly changedIdentities: ReadonlySet<string>;
  readonly seenBase: ReadonlyMap<string, SeenSourceSlot>;
  readonly seenOverlay: LayeredMap<SeenSourceSlot>;
  readonly list: SummarySource[];
  readonly maxOrder: number;
};

const EMPTY_SOURCES: SummarySource[] = [];
const EMPTY_PR_KEY: readonly SummaryPullRequest[] = Object.freeze([]);
const EMPTY_KNOWN_MAP: ReadonlyMap<string, SummaryPullRequest> = new Map();
const EMPTY_CHANGED_SET: ReadonlySet<string> = new Set();
const EMPTY_SEEN_MAP: ReadonlyMap<string, SeenSourceSlot> = new Map();
const sourcesByItems = new WeakMap<readonly SourcePart[], WeakMap<readonly SummaryPullRequest[], SourcesState>>();
const SOURCES_RECENT_CAP = 4;
let sourcesRecent: { itemsRef: WeakRef<readonly SourcePart[]>; prRef: WeakRef<readonly SummaryPullRequest[]> }[] = [];

type PrLookup = {
  readonly knownPullRequests: ReadonlyMap<string, SummaryPullRequest>;
  readonly changedIdentities: ReadonlySet<string>;
};
const prLookupCache = new WeakMap<readonly SummaryPullRequest[], PrLookup>();
const EMPTY_PR_LOOKUP: PrLookup = { knownPullRequests: EMPTY_KNOWN_MAP, changedIdentities: EMPTY_CHANGED_SET };

function prLookupFor(pullRequests: readonly SummaryPullRequest[]): PrLookup {
  if (pullRequests.length === 0) return EMPTY_PR_LOOKUP;
  const cached = prLookupCache.get(pullRequests);
  if (cached) return cached;
  const knownPullRequests = new Map<string, SummaryPullRequest>();
  const changedIdentities = new Set<string>();
  for (let i = 0; i < pullRequests.length; i += 1) {
    const pr = pullRequests[i]!;
    const identity = `${pr.repo.toLowerCase()}#${pr.number}`;
    knownPullRequests.set(identity, pr);
    if ((pr.changed || pr.opened) && pr.kind !== "issue") changedIdentities.add(identity);
  }
  const lookup = { knownPullRequests, changedIdentities };
  prLookupCache.set(pullRequests, lookup);
  return lookup;
}

function getKnownPr(
  identity: string,
  knownBase: ReadonlyMap<string, SummaryPullRequest>,
  knownOverlay: LayeredMap<SummaryPullRequest>,
  pendingKnown?: Map<string, SummaryPullRequest>,
): SummaryPullRequest | undefined {
  return (
    pendingKnown?.get(identity) ??
    (knownOverlay.size > 0 ? knownOverlay.get(identity) : undefined) ??
    knownBase.get(identity)
  );
}

function resolveFindOverlay(
  find: SourceFind,
  knownBase: ReadonlyMap<string, SummaryPullRequest>,
  knownOverlay: LayeredMap<SummaryPullRequest>,
  changedIdentities: ReadonlySet<string>,
  pendingKnown?: Map<string, SummaryPullRequest>,
): { source: SummarySource; key: string } | undefined {
  if ("source" in find) return { source: find.source, key: sourceKey(find.source) };
  const { owner, repo, path, number } = find.github;
  const identity = `${owner}/${repo}`.toLowerCase() + `#${number}`;
  const known = getKnownPr(identity, knownBase, knownOverlay, pendingKnown);
  if (known?.changed || known?.opened || changedIdentities.has(identity)) return undefined;
  const canonical = `https://github.com/${owner}/${repo}/${path}/${number}`;
  const pr = path === "pull" || known?.kind === "pullRequest";
  return {
    source: {
      url: pr ? (known?.url ?? canonical) : canonical,
      label: pr || known?.kind === "issue" ? (known?.title ?? `${owner}/${repo} #${number}`) : find.label,
      kind: pr ? "pullRequest" : "issue",
    },
    key: `github:${identity}`,
  };
}

function storeSourcesState(
  items: readonly SourcePart[],
  state: SourcesState,
  prKey: readonly SummaryPullRequest[],
): void {
  let byPrItems = sourcesByItems.get(items);
  if (!byPrItems) sourcesByItems.set(items, (byPrItems = new WeakMap()));
  byPrItems.set(prKey, state);

  const live: typeof sourcesRecent = [{ itemsRef: new WeakRef(items), prRef: new WeakRef(prKey) }];
  for (let i = 0; i < sourcesRecent.length && live.length < SOURCES_RECENT_CAP; i += 1) {
    const entry = sourcesRecent[i]!;
    const derefItems = entry.itemsRef.deref();
    const derefPr = entry.prRef.deref();
    if (derefItems && derefPr && (derefItems !== items || derefPr !== prKey)) live.push(entry);
  }
  sourcesRecent = live;
}

function findSourcesTailPredecessor(
  items: readonly SourcePart[],
  from: readonly number[],
  prKey: readonly SummaryPullRequest[],
): SourcesState | undefined {
  let best: SourcesState | undefined;
  for (let i = 0; i < sourcesRecent.length; i += 1) {
    const entry = sourcesRecent[i]!;
    const prevItems = entry.itemsRef.deref();
    const prevPr = entry.prRef.deref();
    if (!prevItems || !prevPr) continue;
    if (prevItems.length > items.length || prevPr.length > prKey.length) continue;
    if (prevItems === items && prevPr === prKey) continue;
    if (prevItems.length === 0 && prevPr.length === 0) continue;
    const prevState = sourcesByItems.get(prevItems)?.get(prevPr);
    if (!prevState || prevState.fromLen !== prevItems.length) continue;
    if (prevItems !== items) {
      if (prevItems.length > 0 && notedKeptPrefix(prevItems, items) !== prevItems.length) continue;
      if (
        prevItems.length > 0 &&
        (from[0] !== prevState.firstRowIndex || from[prevItems.length - 1] !== prevState.lastRowIndex)
      )
        continue;
    } else if (prevState.fromRef.deref() !== from) {
      continue;
    }
    if (prevPr !== prKey && prevPr.length > 0 && notedKeptPrefix(prevPr, prKey) !== prevPr.length) continue;
    if (!best || prevItems.length + prevPr.length > best.itemsLen + best.prLen) best = prevState;
  }
  return best;
}

function extendSourcesState(
  prev: SourcesState,
  items: readonly SourcePart[],
  from: readonly number[],
  prKey: readonly SummaryPullRequest[],
): SourcesState | undefined {
  const startPart = prev.itemsLen;
  const startPr = prev.prLen;
  if (startPart < items.length) {
    const firstNewOrder = from[startPart]! + items[startPart]!.at;
    if (firstNewOrder < prev.maxOrder) return undefined;
  }

  let pendingKnown: Map<string, SummaryPullRequest> | undefined;
  if (startPr < prKey.length) {
    pendingKnown = new Map();
    for (let i = startPr; i < prKey.length; i += 1) {
      const pr = prKey[i]!;
      // Mutated/opened PRs or PRs updating an existing identity can hide or relabel earlier Sources.
      if (pr.changed || pr.opened) return undefined;
      const identity = `${pr.repo.toLowerCase()}#${pr.number}`;
      if (getKnownPr(identity, prev.knownBase, prev.knownOverlay, pendingKnown)) return undefined;
      const prOrder = pr.firstTouched ?? pr.touched ?? Number.MAX_SAFE_INTEGER;
      if (prOrder < prev.maxOrder) return undefined;
      pendingKnown.set(identity, pr);
    }
  }

  const baseLen = prev.list.length;
  let nextList: SummarySource[] | undefined;
  const appended: SummarySource[] = [];
  const updates = new Map<string, SeenSourceSlot>();
  let maxOrder = prev.maxOrder;

  const addIncremental = (source: SummarySource, order: number, key: string): boolean => {
    const prior =
      updates.get(key) ?? (prev.seenOverlay.size > 0 ? prev.seenOverlay.get(key) : undefined) ?? prev.seenBase.get(key);
    if (prior) {
      if (order < prior.order) return false;
      if (source.kind === "pullRequest" && prior.source.kind !== "pullRequest") {
        const promoted: SeenSourceSlot = { source, order: prior.order, index: prior.index };
        updates.set(key, promoted);
        if (prior.index >= baseLen) {
          appended[prior.index - baseLen] = source;
        } else {
          if (!nextList) nextList = prev.list.slice();
          nextList[prior.index] = source;
        }
      }
      return true;
    }
    if (order < maxOrder) return false;
    const slotIndex = baseLen + appended.length;
    appended.push(source);
    updates.set(key, { source, order, index: slotIndex });
    maxOrder = order;
    return true;
  };

  for (let index = startPart; index < items.length; index += 1) {
    const part = items[index]!;
    const order = from[index]! + part.at;
    if (order < maxOrder) return undefined;
    const finds = part.finds;
    for (let f = 0; f < finds.length; f += 1) {
      const resolved = resolveFindOverlay(
        finds[f]!,
        prev.knownBase,
        prev.knownOverlay,
        prev.changedIdentities,
        pendingKnown,
      );
      if (!resolved) continue;
      if (!addIncremental(resolved.source, order, resolved.key)) return undefined;
    }
  }

  if (startPr < prKey.length) {
    for (let i = startPr; i < prKey.length; i += 1) {
      const pr = prKey[i]!;
      const ambiguous = pr.mentioned && !pr.kind;
      const source: SummarySource = {
        url: ambiguous ? `https://github.com/${pr.repo}/issues/${pr.number}` : pr.url,
        label: pr.title ?? (ambiguous ? `${pr.repo}#${pr.number}` : `${pr.repo} #${pr.number}`),
        kind: ambiguous ? "url" : (pr.kind ?? "pullRequest"),
      };
      const order = pr.firstTouched ?? pr.touched ?? Number.MAX_SAFE_INTEGER;
      if (!addIncremental(source, order, `github:${pr.repo.toLowerCase()}#${pr.number}`)) return undefined;
    }
  }

  let finalList: SummarySource[];
  if (nextList) {
    for (let i = 0; i < appended.length; i += 1) nextList.push(appended[i]!);
    finalList = nextList;
  } else if (appended.length > 0) {
    finalList = prev.list.concat(appended);
  } else {
    finalList = prev.list;
  }
  const seenOverlay = updates.size > 0 ? prev.seenOverlay.with(updates) : prev.seenOverlay;
  const knownOverlay = pendingKnown && pendingKnown.size > 0 ? prev.knownOverlay.with(pendingKnown) : prev.knownOverlay;
  return {
    itemsLen: items.length,
    fromRef: new WeakRef(from),
    fromLen: from.length,
    firstRowIndex: from.length > 0 ? from[0]! : -1,
    lastRowIndex: from.length > 0 ? from[from.length - 1]! : -1,
    prRef: new WeakRef(prKey),
    prLen: prKey.length,
    knownBase: prev.knownBase,
    knownOverlay,
    changedIdentities: prev.changedIdentities,
    seenBase: prev.seenBase,
    seenOverlay,
    list: finalList,
    maxOrder,
  };
}

/// Read-only PR/issue references, tool sources, settled reply URLs and the images the person
/// pasted into their prompts, in transcript encounter order; each appears once. The rows' finds are
/// kept (`sourceReads`); what a GitHub link lists as is decided here, from the chat's pull requests.
function sources(rows: readonly AcpmuxRow[], pullRequests: readonly SummaryPullRequest[]): SummarySource[] {
  const mutated = isMutatedSummaryRows(rows);
  let readItems: readonly SourcePart[];
  let readFrom: readonly number[];
  if (mutated) {
    const items: SourcePart[] = [];
    const from: number[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const parts = sourceParts(rows[i]!);
      for (let j = 0; j < parts.length; j += 1) {
        items.push(parts[j]!);
        from.push(i);
      }
    }
    readItems = items;
    readFrom = from;
  } else {
    const read = sourceReads.read(rows);
    readItems = read.items;
    readFrom = read.from;
  }
  if (readItems.length === 0 && pullRequests.length === 0) return EMPTY_SOURCES;
  const prKey = pullRequests.length === 0 ? EMPTY_PR_KEY : pullRequests;
  if (!mutated) {
    const cached = sourcesByItems.get(readItems)?.get(prKey);
    if (cached && cached.fromRef.deref() === readFrom) return cached.list;

    const predecessor = findSourcesTailPredecessor(readItems, readFrom, prKey);
    if (predecessor) {
      const extended = extendSourcesState(predecessor, readItems, readFrom, prKey);
      if (extended) {
        storeSourcesState(readItems, extended, prKey);
        return extended.list;
      }
    }
  }

  const { knownPullRequests, changedIdentities } = prLookupFor(pullRequests);
  const seen = new Map<string, { key: string; source: SummarySource; order: number; sequence: number }>();
  let sequence = 0;
  let needsSort = false;
  let maxOrder = -Infinity;
  const add = (source: SummarySource, order: number, key: string) => {
    const prior = seen.get(key);
    if (prior) {
      if (order < prior.order) {
        prior.order = order;
        needsSort = true;
      }
      if (source.kind === "pullRequest" && prior.source.kind !== "pullRequest") {
        prior.source = source;
      }
      return;
    }
    if (order < maxOrder) needsSort = true;
    else maxOrder = order;
    seen.set(key, { key, source, order, sequence: sequence++ });
  };

  for (let index = 0; index < readItems.length; index += 1) {
    const part = readItems[index]!;
    const order = readFrom[index]! + part.at;
    const finds = part.finds;
    for (let f = 0; f < finds.length; f += 1) {
      const resolved = resolveFindOverlay(finds[f]!, knownPullRequests, EMPTY_PR_OVERLAY, changedIdentities);
      if (resolved) add(resolved.source, order, resolved.key);
    }
  }
  // Add shorthand-only references after transcript URLs have been encountered, so a URL earlier
  // in the same reply keeps its position while PR evidence still promotes an issue-form link.
  for (let i = 0; i < pullRequests.length; i += 1) {
    const pr = pullRequests[i]!;
    if (!pr.changed && !pr.opened) {
      const ambiguous = pr.mentioned && !pr.kind;
      const source: SummarySource = {
        // GitHub redirects /issues/N to the PR when N is a PR; a bare number proves neither kind.
        url: ambiguous ? `https://github.com/${pr.repo}/issues/${pr.number}` : pr.url,
        label: pr.title ?? (ambiguous ? `${pr.repo}#${pr.number}` : `${pr.repo} #${pr.number}`),
        kind: ambiguous ? "url" : (pr.kind ?? "pullRequest"),
      };
      add(
        source,
        pr.firstTouched ?? pr.touched ?? Number.MAX_SAFE_INTEGER,
        `github:${pr.repo.toLowerCase()}#${pr.number}`,
      );
    }
  }

  const list: SummarySource[] = [];
  const slotMap = new Map<string, SeenSourceSlot>();
  if (needsSort) {
    const entries = [...seen.values()].sort((a, b) => a.order - b.order || a.sequence - b.sequence);
    maxOrder = entries.length > 0 ? entries[entries.length - 1]!.order : -Infinity;
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      list.push(entry.source);
      slotMap.set(entry.key, { source: entry.source, order: entry.order, index: i });
    }
  } else {
    let i = 0;
    for (const entry of seen.values()) {
      list.push(entry.source);
      slotMap.set(entry.key, { source: entry.source, order: entry.order, index: i });
      i += 1;
    }
  }
  if (!mutated) {
    const state: SourcesState = {
      itemsLen: readItems.length,
      fromRef: new WeakRef(readFrom),
      fromLen: readFrom.length,
      firstRowIndex: readFrom.length > 0 ? readFrom[0]! : -1,
      lastRowIndex: readFrom.length > 0 ? readFrom[readFrom.length - 1]! : -1,
      prRef: new WeakRef(prKey),
      prLen: prKey.length,
      knownBase: knownPullRequests,
      knownOverlay: EMPTY_PR_OVERLAY,
      changedIdentities,
      seenBase: slotMap.size > 0 ? slotMap : EMPTY_SEEN_MAP,
      seenOverlay: EMPTY_SEEN_OVERLAY,
      list,
      maxOrder,
    };
    storeSourcesState(readItems, state, prKey);
  }
  return list;
}

const EMPTY_PR_OVERLAY = LayeredMap.empty<SummaryPullRequest>();
const EMPTY_SEEN_OVERLAY = LayeredMap.empty<SeenSourceSlot>();

/// The pull requests the chat opened.
export const sessionPullRequests = (rows: readonly AcpmuxRow[]) =>
  transcriptPullRequestsCached(rows).filter((pr) => pr.opened && pr.kind !== "issue");

type BackgroundEnd = { toolCallId: string; command: string; state: SummaryBackgroundTask["state"] };

/// Shell calls only: a subagent's Agent call can run in the background too.
const backgroundShell = (tool: Tool) =>
  tool.kind === "execute" && (input(tool).run_in_background === true || !!tool.background);

function backgroundTaskFromTool(
  tool: Tool,
  endedState: SummaryBackgroundTask["state"] | undefined,
): SummaryBackgroundTask {
  const fields = input(tool);
  const description = field(fields.description);
  return {
    id: tool.id,
    command: field(fields.command) ?? tool.title,
    ...(description ? { description } : {}),
    state: endedState ?? (tool.status === "failed" ? "failed" : "running"),
    ...(tool.startedAt !== undefined ? { startedAt: tool.startedAt } : {}),
  };
}

/// The chat's background shells, the ended ones too (the Background tasks panel lists them).
export const transcriptBackgroundTasks = (rows: readonly AcpmuxRow[]) => background(rows).tasks;

/// The background shells and the count of scheduled wakeups in `rows`, from one pass: what Session
/// Info's Background tasks lists from a transcript (the palette's Show Background Tasks, App.tsx).
export function transcriptBackground(rows: readonly AcpmuxRow[]): TranscriptBackground {
  const found = background(rows);
  const kept = backgroundResults.get(found);
  if (kept) return kept;
  // The failed calls scheduled nothing; the ended ones still list, under "N finished".
  let scheduled = 0;
  for (let i = 0; i < found.wakeups.length; i += 1) if (!found.wakeups[i]!.failed) scheduled += 1;
  const result = { tasks: found.tasks, scheduled };
  backgroundResults.set(found, result);
  return result;
}

type BackgroundState = {
  readonly itemsLen: number;
  readonly tasks: SummaryBackgroundTask[];
  readonly wakeups: SummaryWakeup[];
  readonly launchedCount: number;
  readonly duplicateShellIds: boolean;
  readonly indexBase: ReadonlyMap<string, number>;
  readonly indexOverlay: LayeredMap<number>;
  readonly endedBase: ReadonlyMap<string, SummaryBackgroundTask["state"]>;
  readonly endedOverlay: LayeredMap<SummaryBackgroundTask["state"]>;
};

const EMPTY_BG_INDEX_BASE: ReadonlyMap<string, number> = new Map();
const EMPTY_BG_ENDED_BASE: ReadonlyMap<string, SummaryBackgroundTask["state"]> = new Map();
const EMPTY_BG_INDEX_OVERLAY = LayeredMap.empty<number>();
const EMPTY_BG_ENDED_OVERLAY = LayeredMap.empty<SummaryBackgroundTask["state"]>();

const EMPTY_BACKGROUND: BackgroundState = {
  itemsLen: 0,
  tasks: [],
  wakeups: [],
  launchedCount: 0,
  duplicateShellIds: false,
  indexBase: EMPTY_BG_INDEX_BASE,
  indexOverlay: EMPTY_BG_INDEX_OVERLAY,
  endedBase: EMPTY_BG_ENDED_BASE,
  endedOverlay: EMPTY_BG_ENDED_OVERLAY,
};

const BG_RECENT_CAP = 4;
let bgRecent: WeakRef<readonly BackgroundPart[]>[] = [];

function storeBackgroundState(items: readonly BackgroundPart[], state: BackgroundState): void {
  backgroundFound.set(items, state);
  const live: WeakRef<readonly BackgroundPart[]>[] = [new WeakRef(items)];
  for (let i = 0; i < bgRecent.length && live.length < BG_RECENT_CAP; i += 1) {
    const ref = bgRecent[i]!;
    const deref = ref.deref();
    if (deref && deref !== items) live.push(ref);
  }
  bgRecent = live;
}

function findBackgroundTailPredecessor(items: readonly BackgroundPart[]): BackgroundState | undefined {
  let best: BackgroundState | undefined;
  for (let i = 0; i < bgRecent.length; i += 1) {
    const prevItems = bgRecent[i]!.deref();
    if (!prevItems || prevItems.length === 0 || prevItems.length >= items.length) continue;
    const prevState = backgroundFound.get(prevItems);
    if (!prevState) continue;
    if (notedKeptPrefix(prevItems, items) !== prevItems.length) continue;
    if (!best || prevItems.length > best.itemsLen) best = prevState;
  }
  return best;
}

function extendBackgroundState(prev: BackgroundState, items: readonly BackgroundPart[]): BackgroundState | undefined {
  if (prev.duplicateShellIds || prev.tasks.length !== prev.launchedCount) return undefined;
  const start = prev.itemsLen;
  // Fall back to full single-pass build if any newly appended part touches scheduling/cronDelete.
  for (let i = start; i < items.length; i += 1) {
    const kind = items[i]!.kind;
    if (kind === "scheduling" || kind === "cronDelete") return undefined;
  }
  const baseLen = prev.tasks.length;
  let nextTasks: SummaryBackgroundTask[] | undefined;
  const appended: SummaryBackgroundTask[] = [];
  const indexUpdates = new Map<string, number>();
  const endUpdates = new Map<string, SummaryBackgroundTask["state"]>();

  const getIndex = (id: string) =>
    indexUpdates.get(id) ??
    (prev.indexOverlay.size > 0 ? prev.indexOverlay.get(id) : undefined) ??
    prev.indexBase.get(id);
  const hasEnded = (id: string) =>
    endUpdates.has(id) || (prev.endedOverlay.size > 0 && prev.endedOverlay.has(id)) || prev.endedBase.has(id);

  for (let i = start; i < items.length; i += 1) {
    const part = items[i]!;
    if (part.kind === "shell") {
      const id = part.tool.id;
      if (getIndex(id) !== undefined || hasEnded(id)) return undefined;
      indexUpdates.set(id, baseLen + appended.length);
      appended.push(backgroundTaskFromTool(part.tool, undefined));
    } else if (part.kind === "end") {
      const { toolCallId, state } = part.end;
      const idx = getIndex(toolCallId);
      if (idx === undefined) return undefined;
      endUpdates.set(toolCallId, state);
      if (idx >= baseLen) {
        const task = appended[idx - baseLen]!;
        if (task.state !== state) appended[idx - baseLen] = { ...task, state };
      } else {
        const cur = nextTasks ? nextTasks[idx]! : prev.tasks[idx]!;
        if (cur.state !== state) {
          if (!nextTasks) nextTasks = prev.tasks.slice();
          nextTasks[idx] = { ...cur, state };
        }
      }
    }
  }

  let tasks: SummaryBackgroundTask[];
  if (nextTasks) {
    for (let i = 0; i < appended.length; i += 1) nextTasks.push(appended[i]!);
    tasks = nextTasks;
  } else if (appended.length > 0) {
    tasks = prev.tasks.concat(appended);
  } else {
    tasks = prev.tasks;
  }
  return {
    itemsLen: items.length,
    tasks,
    wakeups: prev.wakeups,
    launchedCount: tasks.length,
    duplicateShellIds: false,
    indexBase: prev.indexBase,
    indexOverlay: indexUpdates.size > 0 ? prev.indexOverlay.with(indexUpdates) : prev.indexOverlay,
    endedBase: prev.endedBase,
    endedOverlay: endUpdates.size > 0 ? prev.endedOverlay.with(endUpdates) : prev.endedOverlay,
  };
}

function buildBackgroundState(items: readonly BackgroundPart[]): BackgroundState {
  const shells: Tool[] = [];
  const ends: BackgroundEnd[] = [];
  const scheduling: Tool[] = [];
  const cronDeletes: Tool[] = [];
  const ended = new Map<string, SummaryBackgroundTask["state"]>();
  for (let i = 0; i < items.length; i += 1) {
    const part = items[i]!;
    if (part.kind === "shell") shells.push(part.tool);
    else if (part.kind === "end") {
      ends.push(part.end);
      ended.set(part.end.toolCallId, part.end.state);
    } else if (part.kind === "scheduling") scheduling.push(part.tool);
    else cronDeletes.push(part.tool);
  }

  const tasks: SummaryBackgroundTask[] = [];
  const indexMap = new Map<string, number>();
  let duplicateShellIds = false;
  for (let i = 0; i < shells.length; i += 1) {
    const tool = shells[i]!;
    if (indexMap.has(tool.id)) duplicateShellIds = true;
    indexMap.set(tool.id, i);
    tasks.push(backgroundTaskFromTool(tool, ended.get(tool.id)));
  }
  for (let i = 0; i < ends.length; i += 1) {
    const end = ends[i]!;
    if (!indexMap.has(end.toolCallId)) {
      tasks.push({ id: end.toolCallId, command: end.command, state: end.state });
    }
  }
  const wakeups = scheduling.length === 0 ? [] : scheduledFrom(scheduling, cronDeletes);
  return {
    itemsLen: items.length,
    tasks,
    wakeups,
    launchedCount: shells.length,
    duplicateShellIds,
    indexBase: indexMap.size > 0 ? indexMap : EMPTY_BG_INDEX_BASE,
    indexOverlay: EMPTY_BG_INDEX_OVERLAY,
    endedBase: ended.size > 0 ? ended : EMPTY_BG_ENDED_BASE,
    endedOverlay: EMPTY_BG_ENDED_OVERLAY,
  };
}

/// Shells the agent ran in the background (Claude's Bash `run_in_background`, or a call it moved
/// there, cx-ncc.84), running until their call or a background task row says how they ended, and
/// the wakeups it scheduled (`scheduledFrom`), from one pass. The pane and Session Info call this on
/// every snapshot: only the rows after the last kept one are read again
/// (conversation/prefixFlatMap.ts), and unchanged `items` reuse the previous result in O(1).
function background(rows: readonly AcpmuxRow[]): BackgroundState {
  if (isMutatedSummaryRows(rows)) {
    const items: BackgroundPart[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const parts = backgroundParts(rows[i]!);
      for (let j = 0; j < parts.length; j += 1) items.push(parts[j]!);
    }
    return items.length === 0 ? EMPTY_BACKGROUND : buildBackgroundState(items);
  }
  const read = backgroundReads.read(rows);
  if (read.items.length === 0) return EMPTY_BACKGROUND;
  const kept = backgroundFound.get(read.items);
  if (kept) return kept;
  const predecessor = findBackgroundTailPredecessor(read.items);
  const state =
    (predecessor ? extendBackgroundState(predecessor, read.items) : undefined) ?? buildBackgroundState(read.items);
  storeBackgroundState(read.items, state);
  return state;
}

export type TranscriptBackground = { tasks: SummaryBackgroundTask[]; scheduled: number };

/// What one row gives `transcriptBackground`, in its order: its background shells, its scheduling
/// and CronDelete calls, and how a background shell ended.
type BackgroundPart = { kind: "shell" | "scheduling" | "cronDelete"; tool: Tool } | { kind: "end"; end: BackgroundEnd };

const backgroundParts = (row: AcpmuxRow): readonly BackgroundPart[] => {
  let parts: BackgroundPart[] | undefined;
  if (row.kind === "activity") {
    const items = row.items;
    if (items && items.length > 0) {
      let ends: BackgroundEnd[] | undefined;
      for (let i = 0; i < items.length; i += 1) {
        const tool = items[i]!.tool;
        if (!tool) continue;
        if (backgroundShell(tool)) (parts ??= []).push({ kind: "shell", tool });
        if (SCHEDULING.test(tool.title)) (parts ??= []).push({ kind: "scheduling", tool });
        if (CRON_DELETE.test(tool.title)) (parts ??= []).push({ kind: "cronDelete", tool });
        if (tool.background && tool.background.state !== "running") {
          (ends ??= []).push({
            toolCallId: tool.id,
            command: tool.command ?? tool.title,
            state: tool.background.state,
          });
        }
      }
      if (row.backgroundTask) {
        (parts ??= []).push({ kind: "end", end: row.backgroundTask });
      } else if (ends) {
        for (let i = 0; i < ends.length; i += 1) (parts ??= []).push({ kind: "end", end: ends[i]! });
      }
    } else if (row.backgroundTask) {
      return [{ kind: "end", end: row.backgroundTask }];
    }
  } else if (row.backgroundTask) {
    return [{ kind: "end", end: row.backgroundTask }];
  }
  return parts ?? NONE;
};

/// The last `transcriptBackground` passes (each pane reads it per snapshot) and their answers,
/// keyed on `read.items` so unchanged snapshots hit in O(1) even across fresh `PrefixFlat` wrappers.
const backgroundReads = new PrefixFlatCache<AcpmuxRow, BackgroundPart>((row) => backgroundParts(row));
const backgroundFound = new WeakMap<readonly BackgroundPart[], BackgroundState>();
const backgroundResults = new WeakMap<BackgroundState, TranscriptBackground>();

const filteredPrCache = new WeakMap<
  readonly SummaryPullRequest[],
  { inspector?: SummaryPullRequest[]; card?: SummaryPullRequest[] }
>();

function filteredPullRequestsFor(
  pullRequests: readonly SummaryPullRequest[],
  inspector: boolean,
): SummaryPullRequest[] {
  if (pullRequests.length === 0) return [];
  let entry = filteredPrCache.get(pullRequests);
  const cached = inspector ? entry?.inspector : entry?.card;
  if (cached) return cached;
  const out: SummaryPullRequest[] = [];
  for (let i = 0; i < pullRequests.length; i += 1) {
    const pr = pullRequests[i]!;
    if (pr.kind === "issue") continue;
    if (!inspector && pr.mentioned) continue;
    out.push(pr);
  }
  if (!entry) filteredPrCache.set(pullRequests, (entry = {}));
  if (inspector) entry.inspector = out;
  else entry.card = out;
  return out;
}

/// The chat's background shells still running (the running turn's line counts them, WorkingFor.tsx).
export const runningBackgroundTasks = (rows: readonly AcpmuxRow[]) =>
  transcriptBackgroundTasks(rows).filter((task) => task.state === "running");

/// What the chat made. With `repository` (the chat folder's `owner/name`, or null when it has
/// none), Session Info's Changes: its pull requests include the ones the agent only named in a
/// reply, a bare `#N` in that repository among them; without it, only the ones it opened or touched.
export function sessionSummary(rows: readonly AcpmuxRow[], repository?: string | null, cwd?: string): SessionSummary {
  const producerRevision = transcriptSummaryVersion(rows);
  const cached = producerRevision ? (summaryCache.get(producerRevision) ?? []) : [];
  const match = cached.find((entry) => entry.repository === repository && entry.cwd === cwd);
  if (match) return match.summary;
  // Each part reads again only the rows an update changed and reuses unchanged derived arrays in O(1).
  const found = background(rows);
  const inspector = repository !== undefined;
  // The summary card reads only the commands, and lists no mention.
  const folder = repository ?? undefined;
  const pullRequests = transcriptPullRequestsCached(rows, { folder, replies: inspector });
  const result = {
    ...(cwd ? { cwd } : {}),
    scheduled: found.wakeups,
    pullRequests: filteredPullRequestsFor(pullRequests, inspector),
    outputs: outputsFor(rows, cwd),
    subagents: subagents(rows),
    sources: sources(rows, pullRequests),
    backgroundTasks: found.tasks,
  };
  if (producerRevision) {
    cached.push({ repository, cwd, summary: result });
    summaryCache.set(producerRevision, cached);
  }
  return result;
}
