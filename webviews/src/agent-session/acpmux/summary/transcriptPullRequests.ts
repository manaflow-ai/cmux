// Pull requests created, mutated, settled, or mentioned across a chat transcript (cached per row).
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { LayeredMap } from "../conversation/layeredMap";
import { noteKeptPrefix, notedKeptPrefix, PrefixFlatCache } from "../conversation/prefixFlatMap";
import { isPureTextAppend, markPureTextAppend } from "../rowChanges";
import { shellCommands, isPullRequestCommand } from "./shellCommands";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type PullRequestState = "open" | "merged" | "closed";
export type SummaryPullRequest = {
  url: string;
  repo: string;
  number: number;
  /// An issue reference is kept in the same transcript stream for Sources, but never Changes.
  kind?: "pullRequest" | "issue";
  title?: string;
  state: PullRequestState;
  /// When the chat closed it (epoch ms), if the call says.
  closedAt?: number;
  /// The chat opened it (`gh pr create`, `glaeda-gh post pr`); false for one it only touched or named.
  opened: boolean;
  /// Opened or mutated pull requests belong in Changes.
  changed?: boolean;
  /// Only named, never acted on as a pull request: it may be an issue.
  mentioned?: boolean;
  /// The first transcript row that named it, for Sources' encounter order.
  firstTouched?: number;
  /// Where in the transcript the chat last touched or named it (rises with each row), for order.
  touched?: number;
};

const PR_URL = /https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/pull\/(\d+)/g;
const ISSUE_URL = /https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/issues\/(\d+)/g;
/// `--title "..."`, `--title '...'`, `--title=...` or `-t "..."` on a create line.
const TITLE = /(?:--title[= ]|-t )(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|(\S+))/;
const CREATE = /\bgh\s+pr\s+create\b|\bglaeda-gh\s+post\s+pr(?=\s|$)/;
const ISSUE_CALL = /\bgh\s+issue\s+([a-z][\w-]*)(?=\s|$)([^\n;&|]*)/g;
/// Writes sent through glaeda's broker are mutations even though they do not use `gh pr`.
const BROKER_CALL =
  /\bglaeda-gh\s+(?:[a-z][\w-]*\s+)*(pr-(?:comment|edit|close|reopen|merge|review|approve|request-changes|update-branch)|issue-(?:comment|edit|close|reopen|create|lock|unlock|delete|pin|unpin|transfer))(?=\s|$)([^\n;&|]*)/g;
/// One call that acts on a single pull request: a `gh pr` verb, `gh-merge-green`, or `glaeda-gh`
/// with a `pr` argument (`wait pr`, `status pr`, `checks pr`), up to the end of the call.
const CALL =
  /\b(?:gh\s+pr\s+([a-z][\w-]*)|gh-merge-green|glaeda-gh\s+(?:[a-z][\w-]*\s+)*?pr(?:\s+([a-z][\w-]*))?)(?=\s|$)([^\n;&|]*)/g;
/// `owner/repo#N`, not inside a path or URL.
const REPO_REF = /(?<![\w/.:#-])([\w-][\w.-]*)\/([\w.-]+)#(\d+)\b/g;
const OWNER_REPO_REF = /^([\w-][\w.-]*)\/([\w.-]+)#(\d+)$/;
const REPO_FLAG = /(?:^|\s)(?:-R|--repo)[= ]([\w.-]+\/[\w.-]+)(?=\s|$)/;
/// `repo #N` or `repo#N` in a reply.
const NAMED_REF = /(?<![\w/.#-])([\w][\w.-]*)( ?)#(\d+)\b/g;
/// A bare `#N` in a reply.
const BARE_REF = /(?<![\w/.#&-])#(\d+)\b/g;
const QUOTED = /"(?:[^"\\]|\\.)*"|'[^']*'/g;
const SHELL_WORD = String.raw`(?:\\[\s\S]|"(?:[^"\\]|\\.)*"|'[^']*'|[^\s\\;&|()"'])+`;
const PAYLOAD_VALUE = new RegExp(String.raw`(?<!\S)(?:--body(?:-file)?|--title|-b|-t)(?:=|\s+)(${SHELL_WORD})`, "g");
/// A heredoc's body (`<<EOF` … `EOF`, `<<'EOF'`, `<<-EOF`), up to its terminator line; the rest
/// of the opening line stays (it is often the command that reads it). Never `<<<` or a shift.
const HEREDOC = /(?<!<)<<-?[ \t]*(['"]?)([A-Za-z_]\w*)\1([^\n]*)\n[\s\S]*?\n[ \t]*\2(?=[ \t]*(?:\n|$))/g;
const FENCE = /```[\s\S]*?(?:```|$)/g;
/// `gh pr` and `gh-merge-green` flags that take no value; any other flag's next word is its value.
const SWITCHES = new Set([
  "--squash",
  "-s",
  "--merge",
  "-m",
  "--rebase",
  "-r",
  "--auto",
  "--admin",
  "--delete-branch",
  "-d",
  "--disable-auto",
  "--watch",
  "--web",
  "-w",
  "--draft",
  "--approve",
  "-a",
  "--comment",
  "-c",
  "--request-changes",
  "--fail-fast",
  "--required",
  "--undo",
  "--comments",
  "--name-only",
  "--patch",
  "--rebase",
  "--force",
  "--detach",
  "--yes",
  "--json-only",
]);
const SETTLES: Record<string, PullRequestState> = { merge: "merged", close: "closed", reopen: "open" };
const ISSUE_MUTATING = new Set("create edit comment close reopen lock unlock delete pin unpin transfer".split(" "));
const MUTATING = new Set("merge close edit comment review ready reopen lock unlock update-branch".split(" "));

const succeeded = (tool: Tool) => tool.status === "completed" && (tool.exitCode ?? 0) === 0;
const urlOf = (repo: string, number: number) => `https://github.com/${repo}/pull/${number}`;
const issueUrlOf = (repo: string, number: number) => `https://github.com/${repo}/issues/${number}`;
/// Keep quoted targets available, and retain a harmless word for other quoted data so
/// a nonempty loop iterable or command argument never disappears during sanitization.
const QUOTED_PR_URL = new RegExp(`^${PR_URL.source}(?:[/?#]\\S*)?$`);
const QUOTED_ISSUE_URL = new RegExp(`^${ISSUE_URL.source}(?:[/?#]\\S*)?$`);
const HASH_DIGIT = /#\d/;
// Characters that cannot join with a following token to extend or alter a PR/issue URL, `#N`, or fence.
const SAFE_BOUNDARY_END = /[\s,;!?)\]\n]$/;
const quotedTarget = (value: string) =>
  QUOTED_PR_URL.test(value) ||
  QUOTED_ISSUE_URL.test(value) ||
  OWNER_REPO_REF.test(value) ||
  /^#?\d+$/.test(value) ||
  /^[\w.-]+\/[\w.-]+$/.test(value);
const callText = (command: string) =>
  command
    .replace(PAYLOAD_VALUE, " ")
    .replace(HEREDOC, "$3\n")
    .replace(QUOTED, (quoted) => {
      const value = quoted.slice(1, -1);
      return quotedTarget(value) ? value : "__quoted_data__";
    })
    .replace(SHELL_COMMENT_RE, "$1");

/// Both consumers use the same executed branches and exclude quoted payloads.
export const pullRequestSourceCommand = (command: string): string => shellCommands(callText(command)).join("\n");

/// Only explicit JSON title fields or a `.title` query are title evidence.
const SHELL_COMMENT_RE = /(^|[ \t;&|])#.*$/gm;
const PR_WS_RE = /\s+/;
const HELP_FLAG_RE = /(?:^|\s)(?:--help|-h)(?=\s|$)/;
const UNESCAPE_CHAR_RE = /\\(.)/g;
const JQ_TITLE_RE = /(?:--jq|-q)(?:=|\s+)["']?\.title["']?(?=\s|$)/;

function outputTitle(tool: Tool): string | undefined {
  const output = tool.output?.trim();
  if (!output) return undefined;
  if (output.charCodeAt(0) === 123) {
    try {
      const value: unknown = JSON.parse(output);
      if (value && typeof value === "object" && typeof (value as { title?: unknown }).title === "string") {
        return (value as { title: string }).title.trim() || undefined;
      }
    } catch {
      // `gh pr view --jq .title` emits a plain line rather than JSON.
    }
  }
  if (tool.command && JQ_TITLE_RE.test(tool.command) && output.indexOf("\n") < 0) return output;
  return undefined;
}

/// `name`: a repository by its name (`glaeda #12`); one the transcript never names is the word
/// before a bare `#N` ("Merged #12") when `orFolder`, else nothing.
type Ref = { kind: "full"; repo: string } | { kind: "name"; name: string; orFolder: boolean } | { kind: "folder" };
/// What one row says about pull requests, before the folder and the transcript's repositories
/// resolve its `#N` and `repo #N`.
type Finding =
  | { how: "opened"; repo: string; number: number; title?: string; kind?: "pullRequest" | "issue" }
  | {
      how: "touched" | "mentioned";
      ref: Ref;
      number: number;
      changed?: boolean;
      title?: string;
      kind?: "pullRequest" | "issue";
    }
  | { how: "settle"; ref: Ref; number: number; state: PullRequestState; at?: number };

/// The pull request a call names: its first argument, after the flags and their values.
function callTarget(rest: string): { ref: Ref; number: number } | undefined {
  const repoFlag = REPO_FLAG.exec(rest)?.[1];
  const words = rest.trim().split(PR_WS_RE);
  for (let index = 0; index < words.length; index++) {
    const word = words[index]!;
    if (!word) continue;
    if (word.startsWith("-")) {
      if (!word.includes("=") && !SWITCHES.has(word)) index++;
      continue;
    }
    const url = QUOTED_PR_URL.exec(word);
    if (url) return { ref: { kind: "full", repo: url[1]! }, number: Number(url[2]) };
    const issue = QUOTED_ISSUE_URL.exec(word);
    if (issue) return { ref: { kind: "full", repo: issue[1]! }, number: Number(issue[2]) };
    const ref = OWNER_REPO_REF.exec(word);
    if (ref) return { ref: { kind: "full", repo: `${ref[1]}/${ref[2]}` }, number: Number(ref[3]) };
    const number = /^#?(\d+)$/.exec(word)?.[1];
    if (!number) return undefined;
    return { ref: repoFlag ? { kind: "full", repo: repoFlag } : { kind: "folder" }, number: Number(number) };
  }
  return undefined;
}

function toolFindings(tool: Tool): Finding[] {
  if (!succeeded(tool)) return NO_FINDINGS;
  const command = tool.command ?? "";
  if (!command) return NO_FINDINGS;
  // Fast reject when no PR/issue command, GitHub URL, owner/repo#N ref, or backslash line
  // continuation can exist in `command`: avoids 4 sanitization regexes + shell lexing on 99% of calls.
  if (
    !command.includes("gh") &&
    !command.includes("github.com/") &&
    !command.includes("#") &&
    !command.includes("\\\n")
  )
    return NO_FINDINGS;
  // Strip body/title payloads before URL and shorthand scans; those are data, not activity.
  const scanPlain = pullRequestSourceCommand(command);
  const calls: string[] = [];
  for (let start = 0; start <= scanPlain.length;) {
    const nl = scanPlain.indexOf("\n", start);
    const end = nl === -1 ? scanPlain.length : nl;
    const part = scanPlain.slice(start, end);
    if (isPullRequestCommand(part) && !HELP_FLAG_RE.test(part)) calls.push(part);
    if (nl === -1) break;
    start = nl + 1;
  }
  const found: Finding[] = [];
  let createCount = 0;
  for (let i = 0; i < calls.length; i += 1) {
    if (CREATE.test(calls[i]!)) createCount += 1;
  }
  if (createCount > 0) {
    const title = createCount === 1 ? TITLE.exec(command) : null;
    const text = title ? (title[1] ?? title[2] ?? title[3])?.replace(UNESCAPE_CHAR_RE, "$1") : undefined;
    // Shell output has no per-command boundary. Exclude explicit targets of other
    // calls, then require one distinct remaining URL per create. Ambiguous output
    // stays unclassified instead of attributing every viewed PR to a create.
    const otherTargets: { ref: Ref; number: number }[] = [];
    for (let i = 0; i < calls.length; i += 1) {
      const call = calls[i]!;
      if (CREATE.test(call)) continue;
      for (const match of call.matchAll(CALL)) {
        const target = callTarget(match[3] ?? "");
        if (target) otherTargets.push(target);
      }
    }
    const candidates = new Map<string, RegExpMatchArray>();
    for (const match of (tool.output ?? "").matchAll(PR_URL)) {
      if (
        otherTargets.some(
          (target) =>
            target.number === Number(match[2]) &&
            (target.ref.kind !== "full" || target.ref.repo.toLowerCase() === match[1]!.toLowerCase()),
        )
      )
        continue;
      candidates.set(`${match[1]!.toLowerCase()}#${match[2]}`, match);
    }
    if (candidates.size === createCount)
      for (const match of candidates.values())
        found.push({
          how: "opened",
          repo: match[1]!,
          number: Number(match[2]),
          ...(text ? { title: text } : {}),
        });
    // Continue scanning the same successful shell for later commands separated by &&/;.
  }
  // Preserve execution order across gh and broker lifecycle commands.
  for (const call of calls) {
    for (const match of call.matchAll(ISSUE_CALL)) {
      const action = match[1]!;
      const target = callTarget(match[2] ?? "");
      const mutating = ISSUE_MUTATING.has(action);
      const how = mutating ? "touched" : "mentioned";
      if (target) {
        found.push({
          how,
          ...target,
          ...(mutating ? { changed: true } : {}),
          kind: "issue",
          title: outputTitle(tool),
        });
      } else if (action === "create") {
        const output = tool.output;
        if (output) {
          const title = outputTitle(tool);
          for (const urlMatch of output.matchAll(ISSUE_URL)) {
            found.push({
              how,
              ref: { kind: "full" as const, repo: urlMatch[1]! },
              number: Number(urlMatch[2]),
              ...(mutating ? { changed: true } : {}),
              kind: "issue",
              title,
            });
          }
        }
      }
    }
    for (const match of call.matchAll(BROKER_CALL)) {
      const target = callTarget(match[2] ?? "");
      if (!target) continue;
      const issue = match[1]!.startsWith("issue-");
      found.push({
        how: "touched",
        ref: target.ref,
        number: target.number,
        changed: true,
        kind: issue ? "issue" : "pullRequest",
        ...(outputTitle(tool) ? { title: outputTitle(tool) } : {}),
      });
      const state = !issue && SETTLES[match[1]!.slice(3)];
      if (state) found.push({ how: "settle", ...target, state, at: tool.endedAt ?? tool.startedAt });
    }
    for (const match of call.matchAll(CALL)) {
      const action = match[1] ?? match[2];
      const target = callTarget(match[3] ?? "");
      if (!target) continue;
      const titleMatch = action === "edit" ? TITLE.exec(command) : undefined;
      const title = (action === "edit" && calls.length === 1 ? titleMatch : undefined)
        ? (titleMatch![1] ?? titleMatch![2] ?? titleMatch![3])?.replace(UNESCAPE_CHAR_RE, "$1")
        : action === "view" && calls.length === 1
          ? outputTitle(tool)
          : undefined;
      found.push({
        how: "touched",
        ref: target.ref,
        number: target.number,
        ...(match[0].startsWith("gh-merge-green") || (action && MUTATING.has(action)) ? { changed: true } : {}),
        ...(title ? { title } : {}),
      });
      const state = match[0].startsWith("gh-merge-green") ? "merged" : SETTLES[action ?? ""];
      if (state)
        found.push({
          how: "settle",
          ref: target.ref,
          number: target.number,
          state,
          at: tool.endedAt ?? tool.startedAt,
        });
    }
  }
  if (scanPlain.includes("/pull/")) {
    for (const match of scanPlain.matchAll(PR_URL))
      found.push({ how: "touched", ref: { kind: "full", repo: match[1]! }, number: Number(match[2]) });
  }
  if (scanPlain.includes("#")) {
    for (const match of scanPlain.matchAll(REPO_REF))
      found.push({
        how: "mentioned",
        ref: { kind: "full", repo: `${match[1]}/${match[2]}` },
        number: Number(match[3]),
      });
  }
  if (scanPlain.includes("/issues/")) {
    for (const match of scanPlain.matchAll(ISSUE_URL))
      found.push({ how: "mentioned", ref: { kind: "full", repo: match[1]! }, number: Number(match[2]), kind: "issue" });
  }
  return found.length === 0 ? NO_FINDINGS : found;
}

/// The pull requests a reply names: links, then `owner/repo#N`, then `repo #N`, then a bare `#N`.
function replyFindings(text: string): Finding[] {
  const hasPull = text.includes("/pull/");
  const hasIssues = text.includes("/issues/");
  const hasHashDigit = HASH_DIGIT.test(text);
  if (!hasPull && !hasIssues && !hasHashDigit) return NO_FINDINGS;
  const found: Finding[] = [];
  const mention = (ref: Ref, number: string, kind?: "pullRequest" | "issue") =>
    found.push({ how: "mentioned", ref, number: Number(number), kind });
  // Links and `owner/repo#N` first, then blanked so their numbers are not read again as `#N`.
  let rest = text;
  if (hasPull) {
    rest = rest.replace(PR_URL, (_, repo: string, number: string) => {
      mention({ kind: "full", repo }, number, "pullRequest");
      return " ";
    });
  }
  if (hasIssues) {
    rest = rest.replace(ISSUE_URL, (_, repo: string, number: string) => {
      mention({ kind: "full", repo }, number, "issue");
      return " ";
    });
  }
  if (!hasHashDigit) return found.length === 0 ? NO_FINDINGS : found;
  if (rest.includes("/")) {
    rest = rest.replace(REPO_REF, (_, owner: string, name: string, number: string) => {
      mention({ kind: "full", repo: `${owner}/${name}` }, number);
      return " ";
    });
  }
  // A code block's `#N` is code (a color, a fragment), not a pull request.
  if (rest.includes("```")) {
    rest = rest.replace(FENCE, " ");
  }
  if (!HASH_DIGIT.test(rest)) return found.length === 0 ? NO_FINDINGS : found;
  rest = rest.replace(NAMED_REF, (_, name: string, space: string, number: string) => {
    const word = name.toLowerCase();
    // `PR #5`, `PR#5`: the folder's.
    if (word === "pr" || word === "pull") mention({ kind: "folder" }, number, "pullRequest");
    else mention({ kind: "name", name: word, orFolder: space === " " }, number);
    return " ";
  });
  if (HASH_DIGIT.test(rest)) {
    for (const match of rest.matchAll(BARE_REF)) mention({ kind: "folder" }, match[1]!);
  }
  return found.length === 0 ? NO_FINDINGS : found;
}

/// Each row's findings, for the row object they were read from. A row's findings do not depend on
/// the options (a reply is only read when `replies` asks), so readers with and without `replies`
/// share them.
const cache = new WeakMap<AcpmuxRow, Finding[]>();
/// A tool call's findings, by call object. A running turn's activity row is a new object each time a
/// call is added or settles, but the calls it kept are the same objects: each row write (``OrderedRows.set``)
/// parsed every call of the row again, O(calls) per event and O(calls²) per turn. Calls are not
/// changed in place, so a kept call's findings are the same.
const toolCache = new WeakMap<Tool, Finding[]>();
function cachedToolFindings(tool: Tool): Finding[] {
  let kept = toolCache.get(tool);
  if (kept === undefined) {
    kept = toolFindings(tool);
    toolCache.set(tool, kept);
  }
  return kept;
}

// Shared by every row with none; frozen, since no reader may grow a row's list.
const NO_FINDINGS = Object.freeze([]) as unknown as Finding[];
/// Where an activity row's last call's findings start in its list, by row object (`activityFindings`).
const lastCallAt = new WeakMap<AcpmuxRow, number>();

/// An activity row's findings, from the same row's previous object when the new one kept its calls
/// in order: a running turn's row gains a call, or settles its last, on each event, and walking every
/// kept call through `toolCache` again was O(calls) WeakMap reads and a new array per event. Only the
/// calls past what was kept are read; the result is the list a walk of every call gives.
function activityFindings(row: AcpmuxRow, previous: AcpmuxRow | undefined): Finding[] {
  const items = row.items ?? [];
  let from = 0;
  let findings: Finding[] = NO_FINDINGS;
  const before = previous && previous !== row && previous.kind === "activity" ? previous.items : undefined;
  const kept = before ? cache.get(previous!) : undefined;
  if (before && kept && before.length > 0 && before.length <= items.length) {
    const last = before.length - 1;
    let same = true;
    for (let at = 0; at < last; at += 1)
      if (before[at]!.tool !== items[at]!.tool) {
        same = false;
        break;
      }
    if (same) {
      if (before[last]!.tool === items[last]!.tool) {
        from = before.length;
        findings = kept;
      } else {
        // The previous last call changed (it settled): its findings are read again, the rest kept.
        from = last;
        const cut = lastCallAt.get(previous!) ?? kept.length;
        findings = cut === kept.length ? kept : kept.slice(0, cut);
      }
    }
  }
  let own = false;
  let lastAt = findings.length;
  for (let at = from; at < items.length; at += 1) {
    lastAt = findings.length;
    const tool = items[at]!.tool;
    if (!tool) continue;
    const found = cachedToolFindings(tool);
    if (found.length === 0) continue;
    // A kept list is the previous row's own: copied once, never written.
    if (own) findings.push(...found);
    else {
      findings = [...findings, ...found];
      own = true;
    }
  }
  lastCallAt.set(row, items.length > from ? lastAt : (lastCallAt.get(previous!) ?? findings.length));
  return findings;
}

/// Returns true if the trailing non-whitespace token of `text` contains `#`, `/`, or `` ` ``
/// (characters that can participate in a PR/issue URL, `#N` reference, or fenced code block when
/// extended by a subsequent streaming chunk). Runs in O(trailing token length).
function trailingTokenHasPrMarker(text: string): boolean {
  for (let i = text.length - 1; i >= 0; i -= 1) {
    const c = text.charCodeAt(i);
    if (c === 32 || (c >= 9 && c <= 13)) return false;
    if (c === 35 || c === 47 || c === 96) return true;
  }
  return false;
}

const replyCache = new WeakMap<AcpmuxRow, Finding[]>();

function cachedReplyFindings(row: AcpmuxRow, previous?: AcpmuxRow): Finding[] {
  const kept = replyCache.get(row);
  if (kept !== undefined) return kept;
  const text = row.text ?? "";
  if (previous && previous.kind === "assistant") {
    const prevFindings = replyCache.get(previous);
    if (prevFindings !== undefined) {
      const prevText = previous.text ?? "";
      if (text === prevText) {
        markPureTextAppend(row, previous);
        replyCache.set(row, prevFindings);
        return prevFindings;
      }
      const pureAppend =
        text.length > prevText.length && (isPureTextAppend(row, previous) || text.startsWith(prevText));
      if (pureAppend) {
        markPureTextAppend(row, previous);
        if (SAFE_BOUNDARY_END.test(prevText) || !trailingTokenHasPrMarker(prevText)) {
          const delta = text.slice(prevText.length);
          if (!delta.includes("#") && !delta.includes("/") && !delta.includes("`")) {
            replyCache.set(row, prevFindings);
            return prevFindings;
          }
        }
      }
    }
  }
  const findings = replyFindings(text);
  replyCache.set(row, findings);
  return findings;
}

function rowFindings(row: AcpmuxRow, replies: boolean, previous?: AcpmuxRow): Finding[] {
  if (row.kind !== "activity" && !(replies && row.kind === "assistant")) return NO_FINDINGS;
  if (row.kind === "assistant" && row.streaming) return NO_FINDINGS;
  const kept = cache.get(row);
  if (kept) return kept;
  const findings = row.kind === "activity" ? activityFindings(row, previous) : cachedReplyFindings(row, previous);
  cache.set(row, findings);
  return findings;
}

// Live snapshots carry a producer-maintained PR activity revision. Reading it is O(1):
// deriving a fingerprint by walking the transcript in render would cost O(rows) per token.
const activityVersions = new WeakMap<readonly AcpmuxRow[], symbol>();
const commandVersions = new WeakMap<readonly AcpmuxRow[], symbol>();
const summaryVersions = new WeakMap<readonly AcpmuxRow[], object>();
export const markPullRequestActivityVersion = (rows: readonly AcpmuxRow[], version: symbol): void => {
  activityVersions.set(rows, version);
};
export const markPullRequestCommandVersion = (rows: readonly AcpmuxRow[], version: symbol): void => {
  commandVersions.set(rows, version);
};
export const markTranscriptSummaryVersion = (rows: readonly AcpmuxRow[], version: object): void => {
  summaryVersions.set(rows, version);
};
export const transcriptSummaryVersion = (rows: readonly AcpmuxRow[]): object | undefined => summaryVersions.get(rows);
const sf = (v: string | undefined) => (v === undefined ? "-" : `${v.length}:${v}`);
const refKey = (r: Ref) =>
  r.kind === "full" ? `F:${sf(r.repo)}` : r.kind === "name" ? `N:${sf(r.name)},${r.orFolder ? 1 : 0}` : "D";
const findingKey = (f: Finding): string =>
  f.how === "opened"
    ? `O:${sf(f.repo)},${f.number},${sf(f.title)},${sf(f.kind)}`
    : f.how === "settle"
      ? `S:${refKey(f.ref)},${f.number},${f.state},${f.at ?? "-"}`
      : `${f.how === "touched" ? "T" : "M"}:${refKey(f.ref)},${f.number},${f.changed === undefined ? "-" : f.changed ? 1 : 0},${sf(f.title)},${sf(f.kind)}`;
function findingsFingerprint(streaming: boolean, findings: readonly Finding[]): string {
  let out = `${streaming ? 1 : 0}|${findings.length}`;
  for (let i = 0; i < findings.length; i += 1) out += `|${findingKey(findings[i]!)}`;
  return out;
}
const fingerprints = new WeakMap<AcpmuxRow, string>();

// The producer asks only about the row it changed. A reply chunk with the same PR references
// leaves the revision alone; a new mention updates it without scanning historical replies.
/// PREVIOUS, the same row's object before this one, lets an activity row read only its new calls.
export function pullRequestRowKey(row: AcpmuxRow | undefined, replies = true, previous?: AcpmuxRow): string {
  if (!row) return "";
  // Streaming references may change the dock key, but settling identical text must change it too.
  const findings =
    row.kind === "assistant"
      ? replies
        ? cachedReplyFindings(row, previous)
        : NO_FINDINGS
      : rowFindings(row, replies, previous);
  if (findings.length === 0) return "";
  let fingerprint = fingerprints.get(row);
  if (fingerprint === undefined) {
    fingerprint = findingsFingerprint(row.streaming === true, findings);
    fingerprints.set(row, fingerprint);
  }
  return fingerprint;
}

export function transcriptPullRequestKey(rows: readonly AcpmuxRow[], replies = false): string | symbol {
  // Both consumers use producer revisions to avoid scanning historical rows on every token.
  const version = (replies ? activityVersions : commandVersions).get(rows);
  if (version !== undefined) return version;
  // Static/gallery rows have no producer. Their fallback keeps the same parsing semantics.
  const parts: string[] = [];
  for (let index = 0; index < rows.length; index += 1) {
    const fingerprint = pullRequestRowKey(rows[index]!, replies);
    if (fingerprint) parts.push(`${index}:${fingerprint}`);
  }
  return parts.join("\n");
}

export type TranscriptPullRequestOptions = {
  /// The chat folder's GitHub repository (`owner/name`), for a bare number.
  folder?: string;
  /// Read the agent's replies for mentions too (Session Info); the composer's pull request bars
  /// and the summary card need only the commands.
  replies?: boolean;
};

const EMPTY_BATCH: readonly (readonly Finding[])[] = Object.freeze([]);
const EMPTY_PULL_REQUESTS: readonly SummaryPullRequest[] = Object.freeze([]);

/// Guards `PrefixFlatCache` against callers/tests that mutate a `rows` array in place (`rows.push`):
/// immutable snapshots hit an O(1) WeakMap length check; once an array's length changes in place,
/// `mutatedRowArrays` marks it permanently so all summary readers bypass cached `PrefixFlat` entries.
const trackedRowLengths = new WeakMap<readonly AcpmuxRow[], number>();
const mutatedRowArrays = new WeakSet<readonly AcpmuxRow[]>();
export function isMutatedSummaryRows(rows: readonly AcpmuxRow[]): boolean {
  if (mutatedRowArrays.has(rows)) return true;
  const prevLen = trackedRowLengths.get(rows);
  if (prevLen === undefined) {
    trackedRowLengths.set(rows, rows.length);
    return false;
  }
  if (prevLen === rows.length) return false;
  mutatedRowArrays.add(rows);
  return true;
}

const prFindingRowsNoReplies = new PrefixFlatCache<AcpmuxRow, readonly Finding[]>((row) => {
  const findings = rowFindings(row, false);
  return findings.length > 0 ? [findings] : EMPTY_BATCH;
});
const prFindingRowsWithReplies = new PrefixFlatCache<AcpmuxRow, readonly Finding[]>((row) => {
  const findings = rowFindings(row, true);
  return findings.length > 0 ? [findings] : EMPTY_BATCH;
});

type PrFoldState = {
  readonly itemsLen: number;
  readonly fromRef: WeakRef<readonly number[]>;
  readonly fromLen: number;
  readonly firstRowIndex: number;
  readonly lastRowIndex: number;
  readonly folder: string | undefined;
  readonly known: ReadonlyMap<string, string>;
  readonly baseIndex: ReadonlyMap<string, number>;
  readonly indexOverlay: LayeredMap<number>;
  readonly list: readonly SummaryPullRequest[];
  readonly hasNameRef: boolean;
};

const prStatesByItems = new WeakMap<readonly (readonly Finding[])[], Map<string | undefined, PrFoldState>>();
const PR_RECENT_CAP = 4;
let prRecentNoReplies: WeakRef<readonly (readonly Finding[])[]>[] = [];
let prRecentWithReplies: WeakRef<readonly (readonly Finding[])[]>[] = [];

function repoNameLower(repo: string): string | undefined {
  const slash = repo.indexOf("/");
  if (slash < 0) return undefined;
  const nextSlash = repo.indexOf("/", slash + 1);
  const seg = nextSlash < 0 ? repo.slice(slash + 1) : repo.slice(slash + 1, nextSlash);
  return seg ? seg.toLowerCase() : undefined;
}

function resolveRef(ref: Ref, known: ReadonlyMap<string, string>, folder: string | undefined): string | undefined {
  return ref.kind === "full"
    ? ref.repo
    : ref.kind === "name"
      ? (known.get(ref.name) ?? (ref.orFolder ? folder : undefined))
      : folder;
}

function storePrState(items: readonly (readonly Finding[])[], state: PrFoldState, replies: boolean): void {
  let byItems = prStatesByItems.get(items);
  if (!byItems) prStatesByItems.set(items, (byItems = new Map()));
  byItems.set(state.folder, state);

  const ring = replies ? prRecentWithReplies : prRecentNoReplies;
  const live: WeakRef<readonly (readonly Finding[])[]>[] = [new WeakRef(items)];
  for (let i = 0; i < ring.length && live.length < PR_RECENT_CAP; i += 1) {
    const ref = ring[i]!;
    const deref = ref.deref();
    if (deref && deref !== items) live.push(ref);
  }
  if (replies) prRecentWithReplies = live;
  else prRecentNoReplies = live;
}

function findPrTailPredecessor(
  items: readonly (readonly Finding[])[],
  from: readonly number[],
  folder: string | undefined,
  replies: boolean,
): PrFoldState | undefined {
  const ring = replies ? prRecentWithReplies : prRecentNoReplies;
  let best: PrFoldState | undefined;
  for (let i = 0; i < ring.length; i += 1) {
    const prevItems = ring[i]!.deref();
    if (!prevItems || prevItems.length === 0 || prevItems.length >= items.length) continue;
    const prevState = prStatesByItems.get(prevItems)?.get(folder);
    if (!prevState || prevState.fromLen !== prevItems.length) continue;
    if (notedKeptPrefix(prevItems, items) !== prevItems.length) continue;
    if (from[0] !== prevState.firstRowIndex || from[prevItems.length - 1] !== prevState.lastRowIndex) continue;
    if (!best || prevItems.length > best.itemsLen) best = prevState;
  }
  return best;
}

function applyPrNote(
  prior: SummaryPullRequest | undefined,
  repo: string,
  number: number,
  how: "opened" | "touched" | "mentioned",
  at: number,
  title: string | undefined,
  changed: boolean,
  kind: "pullRequest" | "issue" | undefined,
  encounter: number,
  cloneOnMutate: boolean,
): SummaryPullRequest {
  if ((!kind && how !== "mentioned") || prior?.kind === "pullRequest") kind = "pullRequest";
  if (!kind && prior?.kind) kind = prior.kind;
  const url = kind === "issue" ? issueUrlOf(repo, number) : urlOf(repo, number);
  if (!prior) {
    return {
      url,
      repo,
      number,
      ...(kind ? { kind } : how !== "mentioned" ? { kind: "pullRequest" as const } : {}),
      ...(title ? { title } : {}),
      state: "open",
      opened: how === "opened",
      ...(changed || how === "opened" ? { changed: true } : {}),
      ...(how === "mentioned" ? { mentioned: true } : {}),
      firstTouched: encounter,
      touched: at,
    };
  }
  const pr = cloneOnMutate ? { ...prior } : prior;
  pr.url = url;
  pr.touched = at;
  if (kind) pr.kind = kind;
  else if (how !== "mentioned") pr.kind = "pullRequest";
  if (how !== "mentioned") delete pr.mentioned;
  if (how === "opened") pr.opened = true;
  if (changed || how === "opened") pr.changed = true;
  if (title) pr.title = title;
  return pr;
}

function applyPrSettle(
  pr: SummaryPullRequest,
  state: PullRequestState,
  at: number | undefined,
  cloneOnMutate: boolean,
): SummaryPullRequest {
  const next = cloneOnMutate ? { ...pr } : pr;
  next.state = state;
  if (next.state === "closed" && at !== undefined) next.closedAt = at;
  else if (next.state === "open") delete next.closedAt;
  return next;
}

function extendPrState(
  prev: PrFoldState,
  items: readonly (readonly Finding[])[],
  from: readonly number[],
  folder: string | undefined,
): PrFoldState | undefined {
  const startBatch = prev.itemsLen;
  let addedKnown: Map<string, string> | undefined;
  for (let b = startBatch; b < items.length; b += 1) {
    const findings = items[b]!;
    for (let f = 0; f < findings.length; f += 1) {
      const finding = findings[f]!;
      const repo = finding.how === "opened" ? finding.repo : finding.ref.kind === "full" ? finding.ref.repo : undefined;
      if (!repo) continue;
      const name = repoNameLower(repo);
      if (name && !prev.known.has(name) && !addedKnown?.has(name)) {
        // A newly discovered repository can change how an earlier `repo #N` ref resolves.
        if (prev.hasNameRef) return undefined;
        addedKnown ??= new Map();
        addedKnown.set(name, repo);
      }
    }
  }
  let known: ReadonlyMap<string, string> = prev.known;
  if (addedKnown) {
    const merged = new Map(prev.known);
    addedKnown.forEach((repo, name) => merged.set(name, repo));
    known = merged;
  }
  const baseLen = prev.list.length;
  let nextList: SummaryPullRequest[] | undefined;
  let mutated: Set<number> | undefined;
  const appended: SummaryPullRequest[] = [];
  const indexUpdates = new Map<string, number>();
  let hasNameRef = prev.hasNameRef;

  const readAt = (idx: number): SummaryPullRequest =>
    idx >= baseLen ? appended[idx - baseLen]! : nextList ? nextList[idx]! : prev.list[idx]!;
  const isMutable = (idx: number): boolean => idx >= baseLen || (mutated !== undefined && mutated.has(idx));
  const writeAt = (idx: number, pr: SummaryPullRequest): void => {
    if (idx >= baseLen) {
      appended[idx - baseLen] = pr;
      return;
    }
    if (!nextList) nextList = prev.list.slice();
    nextList[idx] = pr;
    (mutated ??= new Set()).add(idx);
  };

  for (let b = startBatch; b < items.length; b += 1) {
    const findings = items[b]!;
    const index = from[b]!;
    const at = index + 1;
    for (let f = 0; f < findings.length; f += 1) {
      const finding = findings[f]!;
      const encounter = index + f / 1000;
      if (finding.how === "opened") {
        if (finding.number <= 0) continue;
        const identity = `${finding.repo.toLowerCase()}#${finding.number}`;
        const idx =
          indexUpdates.get(identity) ??
          (prev.indexOverlay.size > 0 ? prev.indexOverlay.get(identity) : undefined) ??
          prev.baseIndex.get(identity);
        if (idx === undefined) {
          const created = applyPrNote(
            undefined,
            finding.repo,
            finding.number,
            "opened",
            at,
            finding.title,
            true,
            finding.kind,
            encounter,
            false,
          );
          indexUpdates.set(identity, baseLen + appended.length);
          appended.push(created);
        } else {
          const updated = applyPrNote(
            readAt(idx),
            finding.repo,
            finding.number,
            "opened",
            at,
            finding.title,
            true,
            finding.kind,
            encounter,
            !isMutable(idx),
          );
          writeAt(idx, updated);
        }
        continue;
      }
      if (finding.ref.kind === "name") hasNameRef = true;
      const repo = resolveRef(finding.ref, known, folder);
      if (finding.how !== "settle") {
        if (!repo || finding.number <= 0) continue;
        const identity = `${repo.toLowerCase()}#${finding.number}`;
        const idx =
          indexUpdates.get(identity) ??
          (prev.indexOverlay.size > 0 ? prev.indexOverlay.get(identity) : undefined) ??
          prev.baseIndex.get(identity);
        if (idx === undefined) {
          const created = applyPrNote(
            undefined,
            repo,
            finding.number,
            finding.how,
            at,
            finding.title,
            finding.changed === true,
            finding.kind,
            encounter,
            false,
          );
          indexUpdates.set(identity, baseLen + appended.length);
          appended.push(created);
        } else {
          const updated = applyPrNote(
            readAt(idx),
            repo,
            finding.number,
            finding.how,
            at,
            finding.title,
            finding.changed === true,
            finding.kind,
            encounter,
            !isMutable(idx),
          );
          writeAt(idx, updated);
        }
        continue;
      }
      if (repo) {
        const identity = `${repo.toLowerCase()}#${finding.number}`;
        const idx =
          indexUpdates.get(identity) ??
          (prev.indexOverlay.size > 0 ? prev.indexOverlay.get(identity) : undefined) ??
          prev.baseIndex.get(identity);
        if (idx !== undefined) {
          writeAt(idx, applyPrSettle(readAt(idx), finding.state, finding.at, !isMutable(idx)));
        }
      } else {
        const total = baseLen + appended.length;
        for (let idx = 0; idx < total; idx += 1) {
          const pr = readAt(idx);
          if (pr.number === finding.number) {
            writeAt(idx, applyPrSettle(pr, finding.state, finding.at, !isMutable(idx)));
          }
        }
      }
    }
  }

  let finalList: readonly SummaryPullRequest[];
  if (nextList) {
    for (let i = 0; i < appended.length; i += 1) nextList.push(appended[i]!);
    finalList = nextList;
  } else if (appended.length > 0) {
    finalList = prev.list.concat(appended);
    noteKeptPrefix(finalList, prev.list, prev.list.length);
  } else {
    finalList = prev.list;
  }
  const indexOverlay = indexUpdates.size > 0 ? prev.indexOverlay.with(indexUpdates) : prev.indexOverlay;
  return {
    itemsLen: items.length,
    fromRef: new WeakRef(from),
    fromLen: from.length,
    firstRowIndex: from[0]!,
    lastRowIndex: from[from.length - 1]!,
    folder,
    known,
    baseIndex: prev.baseIndex,
    indexOverlay,
    list: finalList,
    hasNameRef,
  };
}

function foldPrStateFull(
  items: readonly (readonly Finding[])[],
  from: readonly number[],
  folder: string | undefined,
): PrFoldState {
  // Every repository the transcript names, by its name, for `repo #N`.
  const known = new Map<string, string>();
  const learn = (repo: string) => {
    const name = repoNameLower(repo);
    if (name && !known.has(name)) known.set(name, repo);
  };
  if (folder) learn(folder);
  for (let b = 0; b < items.length; b += 1) {
    const findings = items[b]!;
    for (let f = 0; f < findings.length; f += 1) {
      const finding = findings[f]!;
      if (finding.how === "opened") learn(finding.repo);
      else if (finding.ref.kind === "full") learn(finding.ref.repo);
    }
  }

  // Issues and pull requests share a number space. Keep one record per repository/number so an
  // `/issues/N` mention and a later (or earlier) PR reference cannot leave duplicate Sources.
  const indexMap = new Map<string, number>();
  const list: SummaryPullRequest[] = [];
  let hasNameRef = false;

  for (let b = 0; b < items.length; b += 1) {
    const findings = items[b]!;
    const index = from[b]!;
    const at = index + 1;
    for (let f = 0; f < findings.length; f += 1) {
      const finding = findings[f]!;
      const encounter = index + f / 1000;
      if (finding.how === "opened") {
        if (finding.number <= 0) continue;
        const identity = `${finding.repo.toLowerCase()}#${finding.number}`;
        const idx = indexMap.get(identity);
        if (idx === undefined) {
          indexMap.set(identity, list.length);
          list.push(
            applyPrNote(
              undefined,
              finding.repo,
              finding.number,
              "opened",
              at,
              finding.title,
              true,
              finding.kind,
              encounter,
              false,
            ),
          );
        } else {
          applyPrNote(
            list[idx]!,
            finding.repo,
            finding.number,
            "opened",
            at,
            finding.title,
            true,
            finding.kind,
            encounter,
            false,
          );
        }
        continue;
      }
      if (finding.ref.kind === "name") hasNameRef = true;
      const repo = resolveRef(finding.ref, known, folder);
      if (finding.how !== "settle") {
        if (!repo || finding.number <= 0) continue;
        const identity = `${repo.toLowerCase()}#${finding.number}`;
        const idx = indexMap.get(identity);
        if (idx === undefined) {
          indexMap.set(identity, list.length);
          list.push(
            applyPrNote(
              undefined,
              repo,
              finding.number,
              finding.how,
              at,
              finding.title,
              finding.changed === true,
              finding.kind,
              encounter,
              false,
            ),
          );
        } else {
          applyPrNote(
            list[idx]!,
            repo,
            finding.number,
            finding.how,
            at,
            finding.title,
            finding.changed === true,
            finding.kind,
            encounter,
            false,
          );
        }
        continue;
      }
      if (repo) {
        const identity = `${repo.toLowerCase()}#${finding.number}`;
        const idx = indexMap.get(identity);
        if (idx !== undefined) applyPrSettle(list[idx]!, finding.state, finding.at, false);
      } else {
        // Without a repository (no `-R`, no folder), a merge names every one with its number.
        for (let idx = 0; idx < list.length; idx += 1) {
          const pr = list[idx]!;
          if (pr.number === finding.number) applyPrSettle(pr, finding.state, finding.at, false);
        }
      }
    }
  }
  return {
    itemsLen: items.length,
    fromRef: new WeakRef(from),
    fromLen: from.length,
    firstRowIndex: from[0]!,
    lastRowIndex: from[from.length - 1]!,
    folder,
    known,
    baseIndex: indexMap,
    indexOverlay: LayeredMap.empty<number>(),
    list,
    hasNameRef,
  };
}

/// Cached read-only view of the chat's pull requests for internal summary consumers that never
/// mutate the returned array (e.g. `sessionSummary.ts`).
export function transcriptPullRequestsCached(
  rows: readonly AcpmuxRow[],
  { folder, replies = false }: TranscriptPullRequestOptions = {},
): readonly SummaryPullRequest[] {
  if (isMutatedSummaryRows(rows)) {
    const items: (readonly Finding[])[] = [];
    const from: number[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const findings = rowFindings(rows[i]!, replies);
      if (findings.length > 0) {
        items.push(findings);
        from.push(i);
      }
    }
    if (items.length === 0) return EMPTY_PULL_REQUESTS;
    return foldPrStateFull(items, from, folder).list;
  }
  const read = (replies ? prFindingRowsWithReplies : prFindingRowsNoReplies).read(rows);
  if (read.items.length === 0) return EMPTY_PULL_REQUESTS;
  const cached = prStatesByItems.get(read.items)?.get(folder);
  if (cached && cached.fromRef.deref() === read.from) return cached.list;
  const predecessor = findPrTailPredecessor(read.items, read.from, folder, replies);
  const state =
    (predecessor ? extendPrState(predecessor, read.items, read.from, folder) : undefined) ??
    foldPrStateFull(read.items, read.from, folder);
  storePrState(read.items, state, replies);
  return state.list;
}

/// The chat's pull requests in the order it first touched or named them.
export function transcriptPullRequests(
  rows: readonly AcpmuxRow[],
  options: TranscriptPullRequestOptions = {},
): SummaryPullRequest[] {
  return transcriptPullRequestsCached(rows, options).slice();
}
