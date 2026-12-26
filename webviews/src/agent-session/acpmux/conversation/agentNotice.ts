// A tool's or reconciler's notice to a chat (manaflow-ai/cmuxterm-hq#6380): a base-red watch's
// FIRE, an autoland's LANDED, an outbox relay's warning. acpmux stamps it on the prompt's
// `user_message` / `queued` record as provenance kind `notice` (prompt_provenance.rs `marked`):
// `{kind: "notice", from: "fromAgent", fromName: SENDER, to, notice: {sender, host?, severity, title,
// links?}}`. The prompt's text is what the model reads, rendered by the sending CLI:
//
//   [notice from base-red-watch on ci-mini-3 · FIRE] cmux-next fast tier failed on 3 PRs
//   <body>
//   Links: https://github.com/manaflow-ai/cmux/pull/32827 (#32827), ...
//
// (` · WARN` for a warning, no tag for info; `on HOST` only with a host; the Links line only with
// links.) The transcript draws it as one received line (IncomingMessageCard.tsx): the severity's
// mark, the sender, its machine, the title; the body behind the chevron without that head or the
// Links line, which the line and the links already say.
//
// Before senders switch to `acpmux send --notice`, tell-coordinator (leo-workspace
// tools/coord_inbox.py `deliver`) sends `[tell-coordinator from SENDER on HOST] FIRE …` as plain
// text through `acpmux send` at a shell; `legacyNotice` reads that head (only from a shell's or the
// outbox's `acpmux send`, never a prompt the person typed in the pane) so today's pages read too.

import type { NoticeBodyLook } from "./noticeLook";

export type NoticeSeverity = "info" | "warn" | "fire";
export type NoticeLink = { url: string; label?: string };

export type AgentNotice = {
  sender: string;
  host?: string;
  severity: NoticeSeverity;
  title: string;
  links: readonly NoticeLink[];
  /// cmux's own notice (a background command's end): its sender is an internal component, never
  /// named on the line, and no chat of the list stands behind it. Its `sender` is what the chip
  /// says: a background task's own description, else empty (Leo, 2026-11-12, on such a notice's
  /// chip: "should this really be labelled as \"cmux\"?").
  system?: true;
  /// A background task's end: with no description of its own, its chip reads "Background task"
  /// (IncomingMessageCard.tsx `SenderChip`); any other system notice has no chip.
  task?: true;
  /// A background task's end whose subagent ended first, so it came to the lead (acpmux
  /// hub/bg_notify.rs `orphan_display`): `none` draws nothing (it went well and wrote nothing),
  /// `line` is one quiet line with its output behind it and no Details. The agent reads it whole.
  orphan?: "none" | "line";
  /// How many more notices went in with this one (a digest of notices, incomingMessage.ts): the
  /// line names this one, the most severe, and counts the rest.
  more?: number;
  /// How many times its condition came (acpmux notice_read.rs `condition_key`, hub/inbox.rs
  /// `notice`), when more than once: the line reads "×3, last 09:40Z", one row for them all.
  repeats?: number;
  /// When the newest of those came (ms).
  lastAt?: number;
};

const SEVERITIES: readonly string[] = ["info", "warn", "fire"];

/// The names cmux's own parts sign their notices with. The reader never sees them: cmux's
/// components are cmux to the person (user, 2026-11-09: "generally in gui we should not mention
/// stuff like \"acpmux\"").
const NOTICE_CACHE_GEN = 256;
const NOTICE_CACHE_MAX_LEN = 4096;
let noticeBodyCurr = new Map<string, string>();
let noticeBodyPrev = new Map<string, string>();
let linkLabelCurr = new Map<string, string>();
let linkLabelPrev = new Map<string, string>();

function bodyCacheGet(key: string): string | undefined {
  const hit = noticeBodyCurr.get(key);
  if (hit !== undefined) return hit;
  const old = noticeBodyPrev.get(key);
  if (old !== undefined) {
    if (noticeBodyCurr.size >= NOTICE_CACHE_GEN) {
      noticeBodyPrev = noticeBodyCurr;
      noticeBodyCurr = new Map();
    }
    noticeBodyCurr.set(key, old);
  }
  return old;
}

function bodyCacheSet(key: string, value: string): void {
  if (key.length > NOTICE_CACHE_MAX_LEN) return;
  if (noticeBodyCurr.size >= NOTICE_CACHE_GEN) {
    noticeBodyPrev = noticeBodyCurr;
    noticeBodyCurr = new Map();
  }
  noticeBodyCurr.set(key, value);
}

function linkCacheGet(key: string): string | undefined {
  const hit = linkLabelCurr.get(key);
  if (hit !== undefined) return hit;
  const old = linkLabelPrev.get(key);
  if (old !== undefined) {
    if (linkLabelCurr.size >= NOTICE_CACHE_GEN) {
      linkLabelPrev = linkLabelCurr;
      linkLabelCurr = new Map();
    }
    linkLabelCurr.set(key, old);
  }
  return old;
}

function linkCacheSet(key: string, value: string): void {
  if (key.length > NOTICE_CACHE_MAX_LEN) return;
  if (linkLabelCurr.size >= NOTICE_CACHE_GEN) {
    linkLabelPrev = linkLabelCurr;
    linkLabelCurr = new Map();
  }
  linkLabelCurr.set(key, value);
}

function isJsWs(c: number): boolean {
  if (c <= 32) return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
  if (c < 160) return false;
  return (
    c === 0xa0 ||
    c === 0xfeff ||
    (c >= 0x2000 && c <= 0x200a) ||
    c === 0x2028 ||
    c === 0x2029 ||
    c === 0x202f ||
    c === 0x205f ||
    c === 0x3000 ||
    c === 0x1680
  );
}

function equalsAsciiLower(text: string, start: number, len: number, target: string): boolean {
  if (len !== target.length) return false;
  for (let i = 0; i < len; i += 1) {
    let c = text.charCodeAt(start + i);
    if (c >= 65 && c <= 90) c += 32;
    if (c !== target.charCodeAt(i)) return false;
  }
  return true;
}

/// Whether a sender's name is one of cmux's own parts ("acpmux", "optchat", "cmux-tui", "cmuxd").
export function isSystemSender(name: string): boolean {
  let s = 0;
  let e = name.length;
  while (s < e && isJsWs(name.charCodeAt(s))) s += 1;
  while (e > s && isJsWs(name.charCodeAt(e - 1))) e -= 1;
  const len = e - s;
  if (len === 6) return equalsAsciiLower(name, s, 6, "acpmux");
  if (len === 7) return equalsAsciiLower(name, s, 7, "optchat");
  if (len === 8) return equalsAsciiLower(name, s, 8, "cmux-tui");
  if (len === 5) return equalsAsciiLower(name, s, 5, "cmuxd");
  return false;
}

/// The name a sender reads as: cmux's own parts read as nothing (the chip names what a notice is,
/// never the app), any other its own name.
export const shownSender = (name: string) => (isSystemSender(name) ? "" : name);

/// A system notice's body as the reader sees it: without the `Task bg-…: COMMAND` line (the title
/// already names the command; the id is the model's handle) and the `(bg_output reads all of it.)`
/// hint, which names a tool only the model calls (acpmux hub/bg_notify.rs `end_body`).
/// A body that only says the title again (tell-coordinator gave a title-only notice its title as
/// its body) is none: the opened notice shows its title then (`openedNoticeText`).
export function shownNoticeBody(notice: AgentNotice, body: string): string {
  if (saysTitle(body, notice.title)) return "";
  if (!notice.system) return body;
  const lines = body.split("\n");
  let start = 0;
  let end = lines.length;
  if (start < end && TASK_LINE.test(lines[0]!)) start = 1;
  // "Last 20 lines of its output:" says what the lines below it already show.
  let lead = -1;
  for (let i = start; i < end; i += 1) {
    if (OUTPUT_LEAD.test(lines[i]!.trim())) {
      lead = i;
      break;
    }
  }
  // The lines acpmux writes for the model, wherever they fall: the hint, and an orphan end's
  // "This task end is for your …" (it comes after the hint, so the hint is not always last).
  while (end > start) {
    if (end - 1 === lead) {
      end -= 1;
      continue;
    }
    const last = lines[end - 1]!.trim();
    if (!BG_HINT.test(last) && !ORPHAN_LINE.test(last)) break;
    end -= 1;
  }
  if (start >= end) return "";
  if (!body.includes(": ")) {
    let out = "";
    let first = true;
    for (let i = start; i < end; i += 1) {
      if (i === lead) continue;
      if (!first) out += "\n";
      out += lines[i]!;
      first = false;
    }
    return out.trim();
  }
  return withoutRestatementsRange(lines, start, end, lead);
}

/// The lines without one that only says again an item listed above it: a tool that prints a list
/// and then each item as its own machine-read line (router-review's `Follow-ups:` list, then a
/// `router-review: follow-up: ITEM` line each) shows each item once.
const EMPH_RE = /[*_`]/g;
const WS_COLLAPSE_RE = /\s+/g;
const TITLE_SPLIT_RE = /^(.*\S)[ \t]+(\([^()\n]{1,80}\))$/;
const HTTPS_URL_RE = /^https:\/\/\S+$/;
const LINKS_SEP_RE = /, (?=https:\/\/)/;
const SENTENCE_END_RE = /^(.+?)[.!?](?=\s|$)/;
const LEAD_PUNCT_RE = /^[.!?]/;
const LEAD_NL_RE = /^\n+/;
const GH_PR_ISSUE_RE = /^https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/(?:pull|issues)\/(\d+)(?:[/?#]|$)/;
const GH_RUN_RE = /^https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/actions\/runs\/(\d+)(?:[/?#]|$)/;
const SEVERITY_SET: ReadonlySet<string> = new Set(SEVERITIES);

function withoutRestatementsRange(lines: readonly string[], start: number, end: number, skipIdx: number): string {
  const items: string[] = [];
  let out = "";
  let first = true;
  for (let i = start; i < end; i += 1) {
    if (i === skipIdx) continue;
    const text = lines[i]!;
    const item = LIST_ITEM.exec(text)?.[1];
    if (item) {
      items.push(plainItem(item));
      if (!first) out += "\n";
      out += text;
      first = false;
      continue;
    }
    if (items.length > 0 && text.includes(": ")) {
      const said = TOOL_LINE.exec(text)?.[1];
      if (said) {
        const plain = plainItem(said);
        if (plain.length >= 8) {
          let restated = false;
          for (let j = 0; j < items.length; j += 1) {
            const listed = items[j]!;
            if (listed.startsWith(plain) || plain.startsWith(listed)) {
              restated = true;
              break;
            }
          }
          if (restated) continue;
        }
      }
    }
    if (!first) out += "\n";
    out += text;
    first = false;
  }
  return out.trim();
}

/// An item's words without Markdown's emphasis and its spacing.
const plainItem = (text: string) => text.replace(EMPH_RE, "").replace(WS_COLLAPSE_RE, " ").trim();

const TASK_LINE = /^Task \S+: /;
const OUTPUT_LEAD = /^Last \d+ lines? of its output:$/;
/// A bulleted or numbered line, and its text.
const LIST_ITEM = /^\s*(?:[-*•]|\d+[.)])\s+(\S.*)$/;
/// A tool's labelled line, `NAME: KIND: TEXT`, and its text.
const TOOL_LINE = /^[\w.-]+: [\w-]+: (\S.*)$/;

const BG_HINT = /^\(bg_output reads all of it\.\)$/;
const ORPHAN_LINE = /^This task end is for your .+, which started the task and has ended, so it comes to you\.$/;
const NO_OUTPUT = /^It wrote no output\.$/;

/// How an orphan task end draws (`AgentNotice.orphan`): acpmux's own word (`display`), else, for
/// a record from before it said, read from the notice and the text: one for a subagent that went
/// well and wrote nothing draws nothing.
function hasNoOutputLine(text: string): boolean {
  if (!text.includes("It wrote no output.")) return false;
  let start = 0;
  const len = text.length;
  while (start <= len) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    if (NO_OUTPUT.test(text.slice(start, end).trim())) return true;
    if (nl < 0) break;
    start = nl + 1;
  }
  return false;
}

function orphanDisplay(
  provenance: Record<string, unknown>,
  severity: string,
  text: string | undefined,
): AgentNotice["orphan"] {
  if (provenance.display === "none" || provenance.display === "line") return provenance.display;
  if (!provenance.forSubagent || typeof provenance.forSubagent !== "object") return undefined;
  const quiet = severity === "info" && text !== undefined && hasNoOutputLine(text);
  return quiet ? "none" : "line";
}

/// A notice signed by `sender`: cmux's own parts are marked and named by what the notice is, a
/// background task by its description (`task`), anything else by nothing.
function signed(sender: string, task?: { description?: string }): Pick<AgentNotice, "sender" | "system" | "task"> {
  if (!isSystemSender(sender)) return { sender };
  return { sender: task?.description ?? "", system: true, ...(task && { task: true }) };
}

/// A system notice's text is a background task's end: acpmux names its task (`bgTaskId`), or, in a
/// record from before it did, its body starts `Task ID: COMMAND` (hub/bg_notify.rs `notice_body`).
function taskOf(
  provenance: Record<string, unknown> | undefined,
  bodyOrRaw: string,
  isRaw = false,
): { description?: string } | undefined {
  const description = line(provenance?.bgTaskDescription, 64);
  if (typeof provenance?.bgTaskId === "string") return description ? { description } : {};
  const body = isRaw ? noticeBody(bodyOrRaw) : bodyOrRaw;
  if (TASK_LINE.test(body.trimStart())) return description ? { description } : {};
  return undefined;
}
/// A host name as acpmux accepts one: letters, digits, `.`, `-` or `_`, 1 to 64.
const HOST = /^[A-Za-z0-9._-]{1,64}$/;

const line = (value: unknown, max: number): string | undefined => {
  if (typeof value !== "string") return undefined;
  const text = value.replace(WS_COLLAPSE_RE, " ").trim();
  return text && text.length <= max ? text : undefined;
};

/// A title as one line of at most `TITLE_MAX` characters. A longer one keeps its end (a
/// background command's `(exit 2)`) and loses the middle, cut with `…`: it is still the notice's.
const TITLE_MAX = 200;
function noticeTitle(value: unknown): string | undefined {
  const text = line(value, Number.MAX_SAFE_INTEGER);
  if (!text || text.length <= TITLE_MAX) return text;
  const end = titleParts(text).end;
  const keep = end ? ` ${end}` : "";
  return `${text.slice(0, TITLE_MAX - keep.length - 1).trimEnd()}…${keep}`;
}

/// A title split where its line may cut it: what it is about (`lead`, cut first), and the outcome in
/// parentheses that ends it (`(exit 2)`, `(signal 9)`), which the line always shows whole.
export function titleParts(title: string): { lead: string; end?: string } {
  if (!title.endsWith(")")) return { lead: title };
  const split = TITLE_SPLIT_RE.exec(title);
  return split ? { lead: split[1]!, end: split[2]! } : { lead: title };
}

/// The notice a `notice` provenance carries, or undefined when it names no sender, severity or
/// title (an older or broken record: the prompt then reads as its sender's message).
export function provenanceNotice(provenance: Record<string, unknown>, text?: string): AgentNotice | undefined {
  const raw = provenance.notice;
  if (!raw || typeof raw !== "object") return undefined;
  const notice = raw as Record<string, unknown>;
  const sender = line(notice.sender, 64) ?? line(provenance.fromName, 64);
  const title = noticeTitle(notice.title);
  const severity = typeof notice.severity === "string" && SEVERITY_SET.has(notice.severity) ? notice.severity : "";
  if (!sender || !title || !severity) return undefined;
  const host = typeof notice.host === "string" && HOST.test(notice.host) ? notice.host : undefined;
  const links: NoticeLink[] = [];
  if (Array.isArray(notice.links)) {
    for (let i = 0; i < notice.links.length && links.length < 16; i += 1) {
      const link = notice.links[i] as { url?: unknown; label?: unknown } | null;
      if (!link || typeof link.url !== "string" || !HTTPS_URL_RE.test(link.url)) continue;
      const url = link.url;
      const label = line(link.label, 64);
      links.push({ url, ...(label && { label }) });
    }
  }
  const system = isSystemSender(sender);
  let outSender = sender;
  let isTask = false;
  let orphan: AgentNotice["orphan"];
  if (system) {
    const task = taskOf(provenance, text ?? "", true);
    outSender = task?.description ?? "";
    isTask = task !== undefined;
    orphan = orphanDisplay(provenance, severity, text);
  }
  const result: AgentNotice = {
    sender: outSender,
    severity: severity as NoticeSeverity,
    title,
    links,
  };
  if (system) result.system = true;
  if (isTask) result.task = true;
  if (host) result.host = host;
  if (orphan) result.orphan = orphan;
  return result;
}

/// The rendered head's first line: `[notice from SENDER( on HOST)?( · FIRE| · WARN)?] TITLE`.
const RENDERED_HEAD =
  /^\[notice from ([\w.@/:-]{1,64})(?: on ([A-Za-z0-9._-]{1,64}))?(?: · (FIRE|WARN))?\][ \t]+(\S[^\n]*)$/;
/// The rendered Links line: `Links: URL (LABEL), URL, …`.
const LINKS_LINE = /^Links:[ \t]+(https:\/\/\S+.*)$/;
/// One link of the Links line: its URL (parentheses in it kept), then its label in parentheses.
const LINK = /^(https:\/\/\S+?)(?: \(([^\n]{1,64})\))?$/;

/// The body of a notice prompt: its text without the rendered head line and the Links line, which
/// the row draws itself. Text in no such form is the body as it is.
export function noticeBody(text: string): string {
  const cached = bodyCacheGet(text);
  if (cached !== undefined) return cached;
  let body = text.trim();
  if (!body) {
    bodyCacheSet(text, "");
    return "";
  }
  if (body.charCodeAt(0) === 91 && body.startsWith("[notice from ")) {
    const nl = body.indexOf("\n");
    const first = nl < 0 ? body : body.slice(0, nl);
    if (RENDERED_HEAD.test(first)) {
      if (nl < 0) {
        bodyCacheSet(text, "");
        return "";
      }
      body = body.slice(nl + 1);
    }
  }
  const lastNl = body.lastIndexOf("\n");
  const lastLine = (lastNl < 0 ? body : body.slice(lastNl + 1)).trim();
  if (lastLine.charCodeAt(0) === 76 && lastLine.startsWith("Links:") && LINKS_LINE.test(lastLine)) {
    body = lastNl < 0 ? "" : body.slice(0, lastNl);
  }
  const res = body.trim();
  bodyCacheSet(text, res);
  return res;
}

/// A notice in the text alone, as the sending CLI renders it (an older acpmux kept no provenance),
/// with its body; undefined when the text does not start with that head.
export function renderedNotice(text: string): { notice: AgentNotice; body: string } | undefined {
  const c0 = text.charCodeAt(0);
  if (c0 !== 91 && c0 > 32 && c0 < 160) return undefined;
  const trimmed = text.trim();
  if (!trimmed.startsWith("[notice from ")) return undefined;
  const nl = trimmed.indexOf("\n");
  const first = nl < 0 ? trimmed : trimmed.slice(0, nl);
  const head = RENDERED_HEAD.exec(first);
  if (!head) return undefined;
  const [, sender, host, tag, title] = head as unknown as [
    string,
    string,
    string | undefined,
    string | undefined,
    string,
  ];
  const links: NoticeLink[] = [];
  let body = "";
  if (nl >= 0) {
    const rest = trimmed.slice(nl + 1);
    const lastNl = rest.lastIndexOf("\n");
    const lastLine = (lastNl < 0 ? rest : rest.slice(lastNl + 1)).trim();
    const last = lastLine.charCodeAt(0) === 76 && lastLine.startsWith("Links:") ? LINKS_LINE.exec(lastLine) : null;
    if (last) {
      // Links are `, `-separated, each starting https://, so a comma or parenthesis inside a URL stays.
      const payload = last[1]!;
      let pos = 0;
      while (pos < payload.length) {
        const sep = payload.indexOf(", https://", pos);
        const seg = (sep < 0 ? payload.slice(pos) : payload.slice(pos, sep)).trim();
        const link = LINK.exec(seg);
        if (link) links.push({ url: link[1]!, ...(link[2] && { label: link[2] }) });
        if (sep < 0) break;
        pos = sep + 2;
      }
      body = lastNl < 0 ? "" : rest.slice(0, lastNl).trim();
    } else {
      body = rest.trim();
    }
  }
  return {
    notice: {
      ...signed(sender, taskOf(undefined, body)),
      ...(host && { host }),
      severity: tag === "FIRE" ? "fire" : tag === "WARN" ? "warn" : "info",
      title: title.trim(),
      links,
    },
    body,
  };
}

/// tell-coordinator's head (coord_inbox.py `deliver`): `[tell-coordinator from SENDER on HOST(, sent
/// to X)?(, re Y)?] TEXT`.
const TELL_HEAD =
  /^\[tell-coordinator from ([\w.@/:-]{1,64}) on ([A-Za-z0-9._-]{1,64})(?:, [^\]\n]*)?\][ \t]+(\S[\s\S]*)$/;
/// The severity word a page starts with (base_red_watch.py: `FIRE …`, `WARN …`), and what follows it.
const SEVERITY_LEAD = /^(FIRE|WARN)\b[ \t]*[:!—–-]?[ \t]*(\S[\s\S]*)$/;

/// tell-coordinator's message: a page that starts FIRE or WARN is a notice (its first sentence the
/// title, the rest the body); any other is its sender's message, the head dropped.
export function legacyNotice(
  text: string,
): { notice: AgentNotice; body: string } | { sender: string; host: string; text: string } | undefined {
  const c0 = text.charCodeAt(0);
  if (c0 !== 91 && c0 > 32 && c0 < 160) return undefined;
  const trimmed = text.trim();
  if (!trimmed.startsWith("[tell-coordinator from ")) return undefined;
  const head = TELL_HEAD.exec(trimmed);
  if (!head) return undefined;
  const [, sender, host, rest] = head as unknown as [string, string, string, string];
  const lead = SEVERITY_LEAD.exec(rest.trim());
  if (!lead) return { sender, host, text: rest.trim() };
  const severity: NoticeSeverity = lead[1] === "FIRE" ? "fire" : "warn";
  const words = lead[2]!;
  const first = words.split("\n", 1)[0]!;
  // The first sentence: up to `.`, `!` or `?` before a space or the line's end.
  const sentence = /^(.+?)[.!?](?=\s|$)/.exec(first)?.[1] ?? first;
  const title = sentence.trim().length <= 200 ? sentence.trim() : first.trim();
  const body = words
    .slice(words.indexOf(sentence) + sentence.length)
    .replace(/^[.!?]/, "")
    .trim();
  return { notice: { ...signed(sender), host, severity, title, links: [] }, body };
}

/// Automated notices that older senders put in a prompt as plain text, with nothing in the record to
/// say so: the head each starts with, and the sender its line names. Leo, 2026-11-03, on
/// `[stall-reconciler] #31356 conflicts with main …` drawn as his own bubble: asked whether they could
/// show "as a quiet, collapsed row, like the background-task replies", he said "yeah let's"; and, on
/// hiding such things, "well there are cases (rare) that you would want to see it". So each is a
/// notice's line that opens to its whole text, never hidden. Read only where the prompt did not come
/// from the pane (`acpmux send` at a shell or its outbox, an adopted or watched Claude session's
/// history); a sender that can marks its prompt itself (`acpmux send --notice`). Add a sender here
/// only with its exact head and a test (conversation/automatedNotice.test.ts).
export const AUTOMATED_NOTICE_HEADS: readonly { readonly sender: string; readonly head: RegExp }[] = [
  // leo-workspace tools/conflict_notice.py and the stall reconciler's other steers.
  { sender: "stall-reconciler", head: /^\[stall-reconciler\][ \t]*:?[ \t]*/ },
  // leo-workspace tools/spend_guard.py `nudge_text`.
  { sender: "spend-guard", head: /^Spend guard \(stall reconciler\):[ \t]*/ },
  // Claude Code's Stop hook that blocked the stop, its feedback the next prompt.
  { sender: "hook", head: /^Stop hook feedback:[ \t]*/ },
];

/// The title and body of a notice's words: its first line's first sentence (up to `.`, `!` or `?`
/// before a space or the line's end) is the title, what follows it the body. A first line too long
/// for a title is cut there, and the body keeps every word, so nothing is lost behind the chevron.
function titled(words: string): { title: string; body: string } {
  const all = words.trim();
  const nl = all.indexOf("\n");
  const first = (nl < 0 ? all : all.slice(0, nl)).trim();
  const sentence = (SENTENCE_END_RE.exec(first)?.[1] ?? first).trim();
  if (sentence.length <= 200)
    return {
      title: sentence,
      body: all.slice(sentence.length).replace(LEAD_PUNCT_RE, "").trim(),
    };
  if (first.length <= 200) return { title: first, body: all.slice(first.length).trim() };
  return { title: `${first.slice(0, 199).trimEnd()}…`, body: all };
}

/// An automated notice in plain text (AUTOMATED_NOTICE_HEADS), as an info notice from its sender:
/// the title its first sentence, the body the rest. Undefined for text with no such head, or a head
/// with nothing after it.
export function automatedNotice(text: string): { notice: AgentNotice; body: string } | undefined {
  const trimmed = text.trim();
  if (!trimmed) return undefined;
  const c0 = trimmed.charCodeAt(0);
  if (c0 !== 91 && c0 !== 83) return undefined;
  for (let i = 0; i < AUTOMATED_NOTICE_HEADS.length; i += 1) {
    const { sender, head } = AUTOMATED_NOTICE_HEADS[i]!;
    const lead = head.exec(trimmed);
    if (!lead) continue;
    const words = trimmed.slice(lead[0].length).trim();
    if (!words) return undefined;
    const { title, body } = titled(words.replace(LEAD_NL_RE, ""));
    return { notice: { sender, severity: "info", title: title.replace(WS_COLLAPSE_RE, " "), links: [] }, body };
  }
  return undefined;
}

/// A link's chip label: a GitHub pull request or issue reads `#32827`, an Actions run `run 1234567`
/// (its id cut to seven digits), else its label, else its host and the path's last part.
/// Fast-path host/tail extraction for standard lowercase ASCII http(s) URLs; falls back to `new URL`.
function fastUrlLabel(raw: string): string | undefined {
  const len = raw.length;
  let hostStart = 0;
  if (raw.startsWith("https://")) hostStart = 8;
  else if (raw.startsWith("http://")) hostStart = 7;
  else return undefined;
  if (hostStart >= len) return undefined;
  let i = hostStart;
  let prevDot = true;
  while (i < len) {
    const c = raw.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35) break;
    if ((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 45) {
      prevDot = false;
      i += 1;
    } else if (c === 46 && !prevDot) {
      prevDot = true;
      i += 1;
    } else {
      return undefined;
    }
  }
  if (i === hostStart || prevDot) return undefined;
  const host = raw.slice(hostStart, i);
  if (i === len || raw.charCodeAt(i) !== 47) return host;
  let segStart = -1;
  let lastStart = -1;
  let lastEnd = -1;
  for (let p = i; p < len; p += 1) {
    const c = raw.charCodeAt(p);
    if (c === 63 || c === 35) break;
    if (c <= 32 || c >= 127 || c === 92 || c === 37) return undefined;
    if (c === 47) {
      if (segStart >= 0) {
        const segLen = p - segStart;
        if (
          (segLen === 1 && raw.charCodeAt(segStart) === 46) ||
          (segLen === 2 && raw.charCodeAt(segStart) === 46 && raw.charCodeAt(segStart + 1) === 46)
        ) {
          return undefined;
        }
        lastStart = segStart;
        lastEnd = p;
        segStart = -1;
      }
    } else if (segStart < 0) {
      segStart = p;
    }
  }
  if (segStart >= 0) {
    let pEnd = segStart;
    while (pEnd < len) {
      const c = raw.charCodeAt(pEnd);
      if (c === 63 || c === 35) break;
      pEnd += 1;
    }
    const segLen = pEnd - segStart;
    if (
      (segLen === 1 && raw.charCodeAt(segStart) === 46) ||
      (segLen === 2 && raw.charCodeAt(segStart) === 46 && raw.charCodeAt(segStart + 1) === 46)
    ) {
      return undefined;
    }
    lastStart = segStart;
    lastEnd = pEnd;
  }
  return lastStart >= 0 ? `${host}/…/${raw.slice(lastStart, lastEnd)}` : host;
}

export function noticeLinkLabel(link: NoticeLink): string {
  const rawUrl = link.url;
  if (!link.label) {
    const cached = linkCacheGet(rawUrl);
    if (cached !== undefined) return cached;
  }
  if (rawUrl.length > 19 && rawUrl.charCodeAt(8) === 103 && rawUrl.startsWith("https://github.com/")) {
    const github = GH_PR_ISSUE_RE.exec(rawUrl);
    if (github) {
      const out = `#${github[1]}`;
      if (!link.label) linkCacheSet(rawUrl, out);
      return out;
    }
    const run = GH_RUN_RE.exec(rawUrl);
    if (run) {
      const out = `run ${run[1]!.length > 7 ? `${run[1]!.slice(0, 7)}…` : run[1]}`;
      if (!link.label) linkCacheSet(rawUrl, out);
      return out;
    }
  }
  if (link.label) return link.label;
  let result = fastUrlLabel(rawUrl);
  if (result === undefined) {
    try {
      const url = new URL(rawUrl);
      const tail = url.pathname.split("/").filter(Boolean).at(-1);
      result = tail ? `${url.host}/…/${tail}` : url.host;
    } catch {
      result = rawUrl;
    }
  }
  linkCacheSet(rawUrl, result);
  return result;
}

/// A link destination as Markdown reads it whole: the characters that would end it or open another
/// (`(`, `)`, `<`, `>`, white space) percent-encoded, so a URL can never close its link early and
/// start another.
function destination(url: string): string {
  const len = url.length;
  let out = "";
  let seg = 0;
  for (let i = 0; i < len; i += 1) {
    const c = url.charCodeAt(i);
    if (c === 40 || c === 41 || c === 60 || c === 62 || c <= 32 || (c >= 160 && isJsWs(c))) {
      if (c > 32 && c < 160 && c !== 40 && c !== 41 && c !== 60 && c !== 62) continue;
      if (c <= 32 && !isJsWs(c)) continue;
      if (i > seg) out += url.slice(seg, i);
      out += `%${c.toString(16).toUpperCase().padStart(2, "0")}`;
      seg = i + 1;
    }
  }
  if (seg === 0) return url;
  return seg < len ? out + url.slice(seg) : out;
}

function escapeLinkLabel(label: string): string {
  const len = label.length;
  let out = "";
  let seg = 0;
  for (let i = 0; i < len; i += 1) {
    const c = label.charCodeAt(i);
    if (c === 91 || c === 93 || c === 92) {
      if (i > seg) out += label.slice(seg, i);
      out += `\\${label[i]!}`;
      seg = i + 1;
    }
  }
  if (seg === 0) return label;
  return seg < len ? out + label.slice(seg) : out;
}

/// The notice's body as the opened line shows it: its text, then its links on one line, each named
/// as its chip would be (`#32827`, `run 1902234…`), so the body never repeats the rendered head or
/// the raw Links line. Inside the message text, never a chip row of its own (design/chat-transcript.md:
/// "Never draw a PR chip row or any link-chip row on transcript messages").
export function noticeMarkdown(body: string, links: readonly NoticeLink[]): string {
  const len = links.length;
  if (!len) return body;
  let line = "";
  for (let i = 0; i < len; i += 1) {
    const link = links[i]!;
    if (i > 0) line += " · ";
    line += `[${escapeLinkLabel(noticeLinkLabel(link))}](${destination(link.url)})`;
  }
  return body ? `${body}\n\n${line}` : line;
}

/// What an opened notice says above its links (IncomingMessageCard.tsx). Its head (sender, machine,
/// severity) and title are the line's: the body, and a notice of a title alone its title, never "No
/// message text" (Leo, 2026-11-14, on spend-watch's one-line WARN that opened to that copy: "this is
/// weird"). A body never starts with its title again: a digest lists its titles, a title cut from a
/// long first line has that line whole in its body. Gallery versions (noticeLook.ts
/// `NoticeBodyLook`): `title-body`, the title whole above the body (a tool's notice); `wrap`, the
/// body alone, the line's title wrapping whole while open.
export function openedNoticeText(notice: AgentNotice, body: string, look: NoticeBodyLook = "body"): string {
  if (look === "wrap") return body;
  if (look === "title-body" && !notice.system && body) return `${notice.title}\n\n${body}`;
  return body || notice.title;
}

/// Whether `body` says `title` and nothing more, its runs of spaces and line breaks as one space, as
/// the title's are (`noticeTitle`). A title cut with `…` keeps the body that says it whole.
function saysTitle(body: string, title: string): boolean {
  const bLen = body.length;
  const tLen = title.length;
  let bi = 0;
  let bEnd = bLen;
  while (bi < bEnd && isJsWs(body.charCodeAt(bi))) bi += 1;
  while (bEnd > bi && isJsWs(body.charCodeAt(bEnd - 1))) bEnd -= 1;
  let ti = 0;
  while (bi < bEnd) {
    if (ti >= tLen) return false;
    const c = body.charCodeAt(bi);
    if (c <= 32 ? isJsWs(c) : c >= 160 && isJsWs(c)) {
      if (title.charCodeAt(ti) !== 32) return false;
      ti += 1;
      bi += 1;
      while (bi < bEnd && isJsWs(body.charCodeAt(bi))) bi += 1;
    } else {
      if (c !== title.charCodeAt(ti)) return false;
      ti += 1;
      bi += 1;
    }
  }
  return ti === tLen;
}

/// A notice's whole text as the transcript row keeps it for Find, Copy, export and the empty-row
/// check: its title, then what the opened line shows. Never empty: a notice of a title alone is
/// still a row.
export function noticeRowText(notice: AgentNotice, body: string): string {
  const rest = noticeMarkdown(body, notice.links);
  return rest ? `${notice.title}\n\n${rest}` : notice.title;
}
