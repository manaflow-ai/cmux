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
const SYSTEM_SENDERS = new Set(["acpmux", "optchat", "cmux-tui", "cmuxd"]);

/// Whether a sender's name is one of cmux's own parts.
export const isSystemSender = (name: string) => SYSTEM_SENDERS.has(name.trim().toLowerCase());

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
  if (lines[0] && TASK_LINE.test(lines[0])) lines.shift();
  // "Last 20 lines of its output:" says what the lines below it already show.
  const lead = lines.findIndex((text) => OUTPUT_LEAD.test(text.trim()));
  if (lead >= 0) lines.splice(lead, 1);
  // The lines acpmux writes for the model, wherever they fall: the hint, and an orphan end's
  // "This task end is for your …" (it comes after the hint, so the hint is not always last).
  const forModel = (text: string) => BG_HINT.test(text) || ORPHAN_LINE.test(text);
  while (lines.length && forModel(lines.at(-1)!.trim())) lines.pop();
  return withoutRestatements(lines).join("\n").trim();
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

function withoutRestatements(lines: readonly string[]): string[] {
  const items: string[] = [];
  const out: string[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const text = lines[i]!;
    const item = LIST_ITEM.exec(text)?.[1];
    if (item) {
      items.push(plainItem(item));
      out.push(text);
      continue;
    }
    if (items.length === 0 || !text.includes(": ")) {
      out.push(text);
      continue;
    }
    const said = TOOL_LINE.exec(text)?.[1];
    if (!said) {
      out.push(text);
      continue;
    }
    const plain = plainItem(said);
    let restated = false;
    if (plain.length >= 8) {
      for (let j = 0; j < items.length; j += 1) {
        const listed = items[j]!;
        if (listed.startsWith(plain) || plain.startsWith(listed)) {
          restated = true;
          break;
        }
      }
    }
    if (!restated) out.push(text);
  }
  return out;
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
function taskOf(provenance: Record<string, unknown> | undefined, body: string): { description?: string } | undefined {
  const description = line(provenance?.bgTaskDescription, 64);
  if (typeof provenance?.bgTaskId === "string" || TASK_LINE.test(body.trimStart()))
    return description ? { description } : {};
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
  const orphan = system ? orphanDisplay(provenance, severity, text) : undefined;
  return {
    ...(system ? signed(sender, taskOf(provenance, noticeBody(text ?? ""))) : { sender }),
    ...(host && { host }),
    severity: severity as NoticeSeverity,
    title,
    links,
    ...(orphan && { orphan }),
  };
}

/// A notice acpmux no longer sends, still in an older chat's log: the row draws nothing. The chat
/// store budget's (acpmux hub/session_budget_watch.rs) was housekeeping: its store is compressed
/// by itself, losslessly, with nothing for the agent or the person to do, and it came again at each
/// doubling (Leo, 2026-12-15: "it feels pointless to keep warning too"). The store's size is the
/// status card's Chat store row now.
export function retiredNotice(notice: AgentNotice): boolean {
  return Boolean(notice.system) && /^Chat store budget passed\b/.test(notice.title);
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
  let body = text.trim();
  if (!body) return "";
  if (body.startsWith("[notice from ")) {
    const nl = body.indexOf("\n");
    const first = nl < 0 ? body : body.slice(0, nl);
    if (RENDERED_HEAD.test(first)) {
      if (nl < 0) return "";
      body = body.slice(nl + 1);
    }
  }
  const lastNl = body.lastIndexOf("\n");
  const lastLine = (lastNl < 0 ? body : body.slice(lastNl + 1)).trim();
  if (lastLine.startsWith("Links:") && LINKS_LINE.test(lastLine)) {
    body = lastNl < 0 ? "" : body.slice(0, lastNl);
  }
  return body.trim();
}

/// A notice in the text alone, as the sending CLI renders it (an older acpmux kept no provenance),
/// with its body; undefined when the text does not start with that head.
export function renderedNotice(text: string): { notice: AgentNotice; body: string } | undefined {
  const trimmed = text.trim();
  if (!trimmed.startsWith("[notice from ")) return undefined;
  const lines = trimmed.split("\n");
  const head = RENDERED_HEAD.exec(lines[0] ?? "");
  if (!head) return undefined;
  const [, sender, host, tag, title] = head as unknown as [
    string,
    string,
    string | undefined,
    string | undefined,
    string,
  ];
  const last = lines.length > 1 ? LINKS_LINE.exec(lines.at(-1)!.trim()) : null;
  // Links are `, `-separated, each starting https://, so a comma or parenthesis inside a URL stays.
  const links: NoticeLink[] = [];
  if (last) {
    const parts = last[1]!.split(LINKS_SEP_RE);
    for (let i = 0; i < parts.length; i += 1) {
      const link = LINK.exec(parts[i]!.trim());
      if (link) links.push({ url: link[1]!, ...(link[2] && { label: link[2] }) });
    }
  }
  return {
    notice: {
      ...signed(sender, taskOf(undefined, noticeBody(text))),
      ...(host && { host }),
      severity: tag === "FIRE" ? "fire" : tag === "WARN" ? "warn" : "info",
      title: title.trim(),
      links,
    },
    body: noticeBody(text),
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
  const head = TELL_HEAD.exec(text.trim());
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
export function noticeLinkLabel(link: NoticeLink): string {
  if (link.url.startsWith("https://github.com/")) {
    const github = GH_PR_ISSUE_RE.exec(link.url);
    if (github) return `#${github[1]}`;
    const run = GH_RUN_RE.exec(link.url);
    if (run) return `run ${run[1]!.length > 7 ? `${run[1]!.slice(0, 7)}…` : run[1]}`;
  }
  if (link.label) return link.label;
  try {
    const url = new URL(link.url);
    const tail = url.pathname.split("/").filter(Boolean).at(-1);
    return tail ? `${url.host}/…/${tail}` : url.host;
  } catch {
    return link.url;
  }
}

/// A link destination as Markdown reads it whole: the characters that would end it or open another
/// (`(`, `)`, `<`, `>`, white space) percent-encoded, so a URL can never close its link early and
/// start another.
const destination = (url: string) =>
  url.replace(/[()<>\s]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase().padStart(2, "0")}`);

/// The notice's body as the opened line shows it: its text, then its links on one line, each named
/// as its chip would be (`#32827`, `run 1902234…`), so the body never repeats the rendered head or
/// the raw Links line. Inside the message text, never a chip row of its own (design/chat-transcript.md:
/// "Never draw a PR chip row or any link-chip row on transcript messages").
export function noticeMarkdown(body: string, links: readonly NoticeLink[]): string {
  if (!links.length) return body;
  const line = links
    .map((link) => `[${noticeLinkLabel(link).replace(/[[\]\\]/g, "\\$&")}](${destination(link.url)})`)
    .join(" · ");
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
const saysTitle = (body: string, title: string) => body.replace(/\s+/g, " ").trim() === title;

/// A notice's whole text as the transcript row keeps it for Find, Copy, export and the empty-row
/// check: its title, then what the opened line shows. Never empty: a notice of a title alone is
/// still a row.
export function noticeRowText(notice: AgentNotice, body: string): string {
  const rest = noticeMarkdown(body, notice.links);
  return rest ? `${notice.title}\n\n${rest}` : notice.title;
}
