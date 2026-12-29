// The agent pane's native context menu (CmuxNextAgentPane AgentPaneContextMenu) acts on the message under the pointer.
// On `contextmenu`, before WebKit asks for its menu, the page reports to the host's `cmuxAgentContextMenu` handler
// the message (text, reply Markdown, fork point, Retry, links) and any selected transcript text, or null.
// An image that opens on click (`data-open-image`) adds `openImage` (`openReportedImage`).
// A code block, command, path or link adds its `part` (menuParts.ts), even in a tool row; with a selection, only a link.
// A table, an error or any other row's text adds its copies to the part (copyBlock.ts), unless text was selected first.
import { Lexer, lexer, type Token, walkTokens } from "marked";
import { fastInlinePlainText, fastPlainText, fastWebLinks, LinearLheadingTokenizer } from "./fastMarkedLex";
import { turnRows } from "../diff";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { findSession } from "../sessionIndex";
import { menuPartAt, type MenuPart } from "./menuParts";
import { copyBlockAt, type CopyBlock } from "./copyBlock";
import { retryHelps, sendCause } from "../sendFailure";
import { withoutSkillDollars } from "../slashCommands";
import { currentLanguage, type Translate } from "../i18n";
import { replyMenuTime } from "./relativeTime";
import { selectionText } from "./chipCopy";
import { onVisualViewport } from "../../../ui/visualViewportBox";
import { markPopupWithin } from "../../../ui/popupWithin";
import {
  sendPromptAgainMenu,
  sendPromptAgainTarget,
  type SendPromptAgainMenu,
  type SendPromptAgainState,
} from "./sendPromptAgain";

export const MESSAGE_MENU_HANDLER = "cmuxAgentContextMenu";

export type MessageMenuTarget = {
  /// The transcript row id, for the native menu's Pin as chapter seam.
  rowId?: string;
  /// The session owning the row; native actions reject a stale menu after a chat switch.
  sessionId?: string;
  text: string;
  markdown?: string;
  /// A reply's localized date and time, the menu's non-interactive header.
  replyTime?: string;
  forkSeq?: number;
  /// The chat opens a side chat through `forkSeq` (New side chat, from this turn).
  sideChat?: true;
  /// An unsent prompt's row, for Retry (`chat.retryPrompt`).
  retryRowId?: string;
  /// The latest successful turn can resend its prompt, optionally on another model.
  sendPromptAgain?: SendPromptAgainMenu;
  /// The message's web links and images, each once, for Open Link.
  links?: string[];
  /// Where `agentPane.attachmentView` draws a sent prompt's attachments, for the menu's Attachments Inline / at Top pair
  /// (Leo, 2026-11-27: "it should be toggleable one or the other"). Same setting as Settings and the composer's right-click.
  attachmentView?: "inline" | "strip";
};

/// Whether a sent prompt carries an attachment: image, recorded non-text part, or file.
export function promptHasAttachments(row: AcpmuxRow): boolean {
  return Boolean(
    row.images?.length || row.retryAttachments?.length || row.inlineParts?.some((part) => part.kind !== "text"),
  );
}

/// What the page reports on `contextmenu`: the message under the pointer, plus the selected
/// transcript text if the pointer is inside it.
export type MessageMenuReport = Partial<MessageMenuTarget> & {
  selection?: string;
  openImage?: true;
  /// The pointer is on an image: Copy Image, Save Image As…, Quick Look and Show in Finder act on it (imageMenuActions.ts).
  image?: true;
  part?: MenuPart;
  /// The message's More button (MessageActions.tsx MessageMore), in CSS px: the host opens the right-click menu under it now.
  popUp?: { left: number; top: number; right: number; bottom: number };
  /// Identifies the native popup until the host reports its dismissal.
  popupId?: string;
};

export function withSendPromptAgain(
  target: MessageMenuTarget | undefined,
  rowId: string,
  state: SendPromptAgainState,
  t: Translate,
): MessageMenuTarget | undefined {
  if (sendPromptAgainTarget(state)?.messageId !== rowId) return target;
  const again = sendPromptAgainMenu(state, t);
  return again ? { ...(target ?? { text: "" }), sessionId: again.sessionId, sendPromptAgain: again } : target;
}

/// A native action may run after its page report: require the selected and drawn sessions to still match the report.
export function messageMenuSessionMatches(
  requestedSessionId: string,
  selectedSessionId: string | undefined,
  drawnSessionId: string | undefined,
): boolean {
  return (
    requestedSessionId.length > 0 && requestedSessionId === selectedSessionId && requestedSessionId === drawnSessionId
  );
}

/// Whether acpmux can fork the chat here: it serves forks and the pane is connected. A chat on another computer
/// is forwarded there (`fork_through.rs`).
const forkServed = (snapshot: AcpmuxSnapshot) =>
  Boolean(snapshot.canFork) && snapshot.connection !== "disconnected" && !snapshot.connection.startsWith("connecting");

/// Whether picking another harness's model can fork the chat onto it in place (forkHold.ts, App.tsx `chat.switchModel`):
/// acpmux serves forks and handoff (`canHandoff`, as Continue In…), including peer and Cloud chats, forwarded to that daemon.
/// A brief disconnect keeps the pick; the send then fails and the composer keeps the message.
export const switchForks = (snapshot: AcpmuxSnapshot) => Boolean(snapshot.canFork && snapshot.canHandoff);

/// Whether a turn can be forked now: `forkServed` and no turn running. The turn footer's Fork uses the same rule.
export const canFork = (snapshot: AcpmuxSnapshot) => forkServed(snapshot) && !snapshot.isWorking;

/// Whether the Fork under a finished turn or prompt can show. Claude and Codex fork through any finished turn
/// (`forksAnyTurn`), even while a later one runs (Leo, 2026-11-21: "inconsistent forking button appearing that is
/// somehow dependent on future tool calls?"). Other agents fork only at a chat's end, so wait for idle.
export const canForkTurn = (snapshot: AcpmuxSnapshot) =>
  forkServed(snapshot) && (!snapshot.isWorking || forksAnyTurn(snapshot));

/// Why Fork Conversation (`chat.forkTo`: palette, chat menu, shortcut) cannot fork now, else undefined: "unavailable" when
/// acpmux, the connection or the chat's machine does not serve it; "nothingYet" before the first turn.
/// A working chat forks as it is (2026-10-21).
export function forkRefusal(snapshot: AcpmuxSnapshot): "unavailable" | "nothingYet" | undefined {
  if (!forkServed(snapshot)) return "unavailable";
  if (!snapshot.isWorking && latestForkSeq(snapshot.rows) === undefined) return "nothingYet";
  return undefined;
}

/// What Fork Conversation forks: a working chat as it is (`live`: acpmux copies the running turn cut off there),
/// else the chat through its latest finished turn; undefined if nothing yet.
export function forkToTarget(snapshot: AcpmuxSnapshot): { live: true } | { throughSeq: number } | undefined {
  if (snapshot.isWorking) return { live: true };
  const throughSeq = latestForkSeq(snapshot.rows);
  return throughSeq === undefined ? undefined : { throughSeq };
}

/// Whether every completed turn can be forked: Claude and Codex through any turn (`hub/fork_at.rs`, cx-yqiv, cx-a7r);
/// others only at the end. acpmux reports it per chat (`forksAnyTurn` on the session row, by kind, so `claude-sr2` works);
/// only an older acpmux is read by family. A row without the field is unknown: the chat's last known answer stands, else the family's, never false.
export function forksAnyTurn(snapshot: Pick<AcpmuxSnapshot, "summary" | "sessions" | "sessionId">): boolean {
  const id = snapshot.summary?.sessionId ?? snapshot.sessionId;
  const listed = id ? findSession(snapshot.sessions ?? [], id)?.forksAnyTurn : undefined;
  if (id && listed !== undefined) rememberKnownForksAnyTurn(id, listed);
  if (listed !== undefined) return listed;
  const cached = id ? readKnownForksAnyTurn(id) : undefined;
  return cached ?? familyForksAnyTurn(snapshot.summary?.family);
}

export const MAX_KNOWN_FORKS_ANY_TURN = 512;

/// Each chat's last `forksAnyTurn` from acpmux, for later rows that omit it; bounded in LRU order.
const knownForksAnyTurn = new Map<string, boolean>();

function rememberKnownForksAnyTurn(id: string, value: boolean): void {
  knownForksAnyTurn.delete(id);
  knownForksAnyTurn.set(id, value);
  while (knownForksAnyTurn.size > MAX_KNOWN_FORKS_ANY_TURN) {
    const oldest = knownForksAnyTurn.keys().next().value;
    if (oldest === undefined) break;
    knownForksAnyTurn.delete(oldest);
  }
}

function readKnownForksAnyTurn(id: string): boolean | undefined {
  const value = knownForksAnyTurn.get(id);
  if (value !== undefined) {
    knownForksAnyTurn.delete(id);
    knownForksAnyTurn.set(id, value);
  }
  return value;
}

/// Tests: forget every remembered answer.
export function resetKnownForksAnyTurnForTests(): void {
  knownForksAnyTurn.clear();
}

/// An older acpmux's answer: only `claude` and `codex` fork through any turn.
export const familyForksAnyTurn = (family: string | undefined) => family === "claude" || family === "codex";

/// Every turn a fork can start from, newest first: seq and the one-line prompt that began it. Failed or pending prompts,
/// later steers, and text-less turns (image only) are left out.
export function forkablePrompts(
  rows: readonly {
    kind: string;
    seq?: number;
    text?: string;
    failed?: boolean;
    pending?: boolean;
  }[],
) {
  const prompts: { seq: number; text: string }[] = [];
  let prompt: string | undefined;
  for (const row of rows) {
    if (row.kind === "user" && (row.failed || row.pending)) continue;
    if (row.kind === "user" && prompt === undefined) prompt = row.text?.trim().replace(/\s+/g, " ") ?? "";
    else if (row.kind === "turnSummary") {
      if (row.seq !== undefined && prompt) prompts.push({ seq: row.seq, text: prompt });
      prompt = undefined;
    }
  }
  return prompts.reverse();
}

/// The chat menu's Fork submenu's earlier turns: up to eight, newest first, after From here. The latest turn is excluded
/// by seq, not position, since an image-only latest turn is not in `forkablePrompts`.
export function earlierForkPrompts(
  rows: readonly {
    kind: string;
    seq?: number;
    text?: string;
    failed?: boolean;
    pending?: boolean;
  }[],
) {
  const latest = latestForkSeq(rows);
  return forkablePrompts(rows)
    .filter((prompt) => prompt.seq !== latest)
    .slice(0, 8);
}

/// The latest completed turn's summary event: the one turn a fork goes through unless the chat
/// `forksAnyTurn` (`acp.session.fork` refuses another agent's earlier turn).
export function latestForkSeq(rows: readonly { kind: string; seq?: number }[]): number | undefined {
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "turnSummary" && row.seq !== undefined) return row.seq;
  }
  return undefined;
}

/// The message a transcript row shows (`data-row-id`; a copy folded into "Worked for" ends in `:fold`), undefined if not a
/// prompt or reply. `sideChat`: the chat opens side chats, so a turn fork does too. `shown`: subagent-view rows
/// (App.tsx `childRows`); its messages offer no Fork or rail mark.
export function messageMenuTarget(
  snapshot: AcpmuxSnapshot,
  rowId: string,
  sideChat = false,
  shown?: readonly AcpmuxRow[],
): MessageMenuTarget | undefined {
  const id = rowId.endsWith(":fold") ? rowId.slice(0, -":fold".length) : rowId;
  const row = (shown ?? snapshot.rows).find((candidate) => candidate.id === id);
  if (!row?.text || (row.kind !== "user" && row.kind !== "assistant")) return undefined;
  if (shown) return childMenuTarget(snapshot, row);
  // Pinning stays valid for an older completed turn while a later one works; Fork does not. The completed summary
  // still owns the rail chapter marker shown by PinButton.
  const completedTurnSeq = turnRows(snapshot.rows, id).find((candidate) => candidate.kind === "turnSummary")?.seq;
  const forkSeq =
    canForkTurn(snapshot) &&
    completedTurnSeq !== undefined &&
    (forksAnyTurn(snapshot) || completedTurnSeq === latestForkSeq(snapshot.rows))
      ? completedTurnSeq
      : undefined;
  // Assistant bodies mark the turn's summary row in the rail. Prompts keep their own user row.
  const markRowId =
    row.kind === "user" ? id : completedTurnSeq !== undefined ? `summary-${completedTurnSeq}` : undefined;
  const sessionId = snapshot.sessionId ?? snapshot.summary?.sessionId;
  const target: MessageMenuTarget =
    // A prompt copies as its bubble reads: Codex skill `/name`, not `/$name`.
    row.kind === "user"
      ? {
          rowId: id,
          ...(sessionId ? { sessionId } : {}),
          text: withoutSkillDollars(row.text, snapshot.commands),
        }
      : {
          ...(markRowId ? { rowId: markRowId } : {}),
          ...(sessionId ? { sessionId } : {}),
          text: plainText(row.text),
          markdown: row.text,
          replyTime: replyMenuTime(row.at, Date.now(), currentLanguage()),
        };
  if (forkSeq !== undefined) target.forkSeq = forkSeq;
  if (forkSeq !== undefined && sideChat) target.sideChat = true;
  // A prompt too large to send fails the same way again: no Retry; Edit removes an attachment.
  if (row.kind === "user" && row.failed && retryHelps(sendCause(row.delivery))) target.retryRowId = row.id;
  const links = webLinks(row.text);
  if (links.length > 0) target.links = links;
  return target;
}

/// A subagent-view message: its text to copy, read aloud or reply to, and its links.
function childMenuTarget(snapshot: AcpmuxSnapshot, row: AcpmuxRow): MessageMenuTarget {
  const sessionId = snapshot.sessionId ?? snapshot.summary?.sessionId;
  const text = row.text ?? "";
  const target: MessageMenuTarget = {
    ...(sessionId ? { sessionId } : {}),
    // A prompt copies as written; a reply as plain text, with its Markdown beside it.
    text: row.kind === "user" ? text : plainText(text),
    ...(row.kind === "assistant" && {
      markdown: text,
      replyTime: replyMenuTime(row.at, Date.now(), currentLanguage()),
    }),
  };
  const links = webLinks(text);
  if (links.length > 0) target.links = links;
  return target;
}

/// The http(s) links and images in a message's Markdown (bare URLs too), each once, in reading order.
/// Other schemes and relative paths are not offered.
const MAY_HAVE_WEB_LINK = /https?\\?:\\?\/\\?\/|www\.|&/i;
const HTTP_HREF = /^https?:\/\//i;
const HTML_TAG_RE = /<[^>]*>/g;
const HTML_BR_RE = /^<br\s*\/?>$/i;
const INLINE_PLAIN_SPECIAL = /[`*_[\]<>~\\&!"'@\r\n]|https?:\/\/|www\./i;
const BLOCK_PLAIN_SPECIAL = /[`*_[\]<>~\\&!"'@#+=|\-\r\n]|^\s*\d+[.)](?:\s|$)|https?:\/\/|www\./i;
const sharedMenuLexerOptions = { gfm: true, tokenizer: new LinearLheadingTokenizer() };

export function webLinks(markdown: string): string[] {
  if (!MAY_HAVE_WEB_LINK.test(markdown)) return [];
  const fast = fastWebLinks(markdown);
  if (fast !== null) return fast;
  const links: string[] = [];
  const seen = new Set<string>();
  void walkTokens(lexer(markdown, sharedMenuLexerOptions), (token) => {
    if (token.type !== "link" && token.type !== "image") return;
    const href = String(token.href);
    if (HTTP_HREF.test(href) && !seen.has(href)) {
      seen.add(href);
      links.push(href);
    }
  });
  return links;
}

/// Markdown as read: words, code and link text without syntax, one block per paragraph, list items per line.
export function plainText(markdown: string): string {
  if (!markdown) return "";
  if (!BLOCK_PLAIN_SPECIAL.test(markdown)) return markdown.trim();
  const fast = fastPlainText(markdown);
  if (fast !== null) return fast;
  return blocks(lexer(markdown, sharedMenuLexerOptions)).join("\n\n").trim();
}

function blocks(tokens: Token[]): string[] {
  return tokens.flatMap((token): string[] => {
    switch (token.type) {
      case "space":
      case "hr":
        return [];
      case "code":
        return [token.text];
      case "list":
        return [
          (token.items as { tokens: Token[] }[])
            .map(
              (item, index) =>
                `${token.ordered ? `${(Number(token.start) || 1) + index}.` : "-"} ${blocks(item.tokens).join("\n")}`,
            )
            .join("\n"),
        ];
      case "blockquote":
        return blocks(token.tokens ?? []);
      case "table":
        return [
          [token.header, ...token.rows]
            .map((cells: { tokens: Token[] }[]) => cells.map((cell) => inline(cell.tokens)).join("\t"))
            .join("\n"),
        ];
      case "html": {
        const stripped = token.text.replace(HTML_TAG_RE, "").trim();
        return stripped ? [stripped] : [];
      }
      default:
        return "tokens" in token && token.tokens ? [inline(token.tokens)] : "text" in token ? [String(token.text)] : [];
    }
  });
}

/// One line of inline Markdown (a table cell) as read; `---` or `# x` stay text.
export function inlinePlainText(markdown: string): string {
  if (!markdown || !INLINE_PLAIN_SPECIAL.test(markdown)) return markdown;
  const fast = fastInlinePlainText(markdown);
  if (fast !== null) return fast;
  return inline(Lexer.lexInline(markdown));
}

function inline(tokens: Token[]): string {
  return tokens
    .map((token) => {
      switch (token.type) {
        case "br":
          return "\n";
        case "image":
          return token.text;
        case "html":
          return HTML_BR_RE.test(token.raw.trim()) ? "\n" : "";
        case "codespan":
        case "escape":
          return token.text;
        default:
          return "tokens" in token && token.tokens ? inline(token.tokens) : "text" in token ? String(token.text) : "";
      }
    })
    .join("");
}

type MessageSource = (rowId: string) => MessageMenuTarget | undefined;
let source: MessageSource | undefined;

/// The page's reader of its current transcript (App sets it once its client connects).
export function setMessageMenuSource(next: MessageSource | undefined) {
  source = next;
}

type Handler = { postMessage(body: unknown): void };

const webkitHandler = () =>
  (window as unknown as { webkit?: { messageHandlers?: Record<string, Handler | undefined> } }).webkit
    ?.messageHandlers?.[MESSAGE_MENU_HANDLER];
/// Where reports go: the handler `installMessageMenuReporter` was given.
let menuHandler: () => Handler | undefined = () => undefined;
/// The open menu's opener: lit (`data-popup-open`), its row marked (ui/popupWithin.ts) until the host reports the close.
let openPopup: { id: string; anchor: Element; unmark: () => void } | undefined;

function clearMessagePopup() {
  openPopup?.anchor.removeAttribute("data-popup-open");
  openPopup?.unmark();
  openPopup = undefined;
}

/// A ref for a message menu's opener (More, Fork): if it unmounts while its menu is open, its row releases the mark
/// at once, as the old `:has([data-popup-open])` did. Stable, so React calls it only at mount and unmount.
export function releaseMessagePopupOnUnmount(anchor: Element | null) {
  if (!anchor) return;
  return () => {
    if (openPopup?.anchor === anchor) clearMessagePopup();
  };
}

/// Whether a host shows this page's message menu (More does nothing without one).
export const hasMessageMenuHost = () => menuHandler() !== undefined;

/// More (…) on row `rowId`'s action row: asks the host for the right-click menu of that message, with the same
/// report, under `anchor`. False when the row is not a message or no host shows the menu.
export function openForkMenu(throughSeq: number, anchor?: Element): boolean {
  const handler = menuHandler();
  if (!handler) return false;
  const at = anchor ?? document.body;
  // The anchor's position under a trackpad pinch, so the App's menu opens under it.
  const { left, top, right, bottom } = onVisualViewport(at.getBoundingClientRect(), at.ownerDocument.defaultView);
  // Its opener stays lit while the menu is open, as More's does; the host reports the close.
  clearMessagePopup();
  const popupId = anchor ? crypto.randomUUID() : undefined;
  if (anchor && popupId) {
    anchor.setAttribute("data-popup-open", "");
    openPopup = { id: popupId, anchor, unmark: markPopupWithin(anchor) };
  }
  try {
    handler.postMessage({
      forkDestinations: throughSeq,
      popUp: { left, top, right, bottom },
      ...(popupId ? { popupId } : {}),
    });
  } catch {
    clearMessagePopup();
    return false;
  }
  return true;
}

export function openMessageMenu(rowId: string, anchor: Element): boolean {
  if (anchor.closest("[data-read-only-transcript]")) return false;
  const message = source?.(rowId);
  const handler = menuHandler();
  if (!message || !handler) return false;
  reportedImage = undefined;
  reportedPicture = undefined;
  const { left, top, right, bottom } = onVisualViewport(
    anchor.getBoundingClientRect(),
    anchor.ownerDocument.defaultView,
  );
  clearMessagePopup();
  const popupId = crypto.randomUUID();
  anchor.setAttribute("data-popup-open", "");
  openPopup = { id: popupId, anchor, unmark: markPopupWithin(anchor) };
  try {
    handler.postMessage({
      ...message,
      popUp: { left, top, right, bottom },
      popupId,
    } satisfies MessageMenuReport);
  } catch {
    clearMessagePopup();
    return false;
  }
  return true;
}

let reportedImage: HTMLElement | undefined;
/// The last right button press found text selected (`installMessageMenuReporter`); a keyboard menu counts as one.
let selectedBeforeRightClick = true;
let reportedPicture: HTMLImageElement | undefined;

/// The image the last report named, for one image action: source, name (alt text) and the reply's file
/// (`data-image-path`). Undefined if none; it is used up.
export function takeReportedPicture(): { src: string; name: string; path?: string } | undefined {
  const picture = reportedPicture;
  reportedPicture = undefined;
  const src = picture?.currentSrc || picture?.getAttribute("src") || "";
  if (!picture || !src) return undefined;
  const path = picture.closest<HTMLElement>("[data-image-path]")?.getAttribute("data-image-path") || undefined;
  return { src, name: picture.getAttribute("alt") ?? "", ...(path ? { path } : {}) };
}

/// Open Image: opens the image the last report named as its click does; false if none.
export function openReportedImage(): boolean {
  const image = reportedImage;
  reportedImage = undefined;
  image?.click();
  return Boolean(image);
}

/// Reports the message under the pointer on every `contextmenu` in `doc` (capture, so a row that
/// stops the event still reports). Returns the remover.
export function installMessageMenuReporter(
  doc: Document,
  handler: () => Handler | undefined = webkitHandler,
): () => void {
  menuHandler = handler;
  const report = (event: Event) => {
    const target = event.target as Element | null;
    // A read-only transcript (a guest's) has no owner menu: report nothing from inside it.
    if (target?.closest?.("[data-read-only-transcript]")) return;
    const rowId = target?.closest?.("[data-row-id]")?.getAttribute("data-row-id");
    const message = (rowId && source?.(rowId)) || undefined;
    reportedImage = target?.closest?.<HTMLElement>("[data-open-image]") ?? undefined;
    const picture = reportedImage?.querySelector("img") ?? target?.closest?.("img") ?? undefined;
    reportedPicture = picture && (picture.currentSrc || picture.getAttribute("src")) ? picture : undefined;
    const selection = selectionAt(doc, target);
    // A selection stands for the part under it, except a link: WebKit selects on right-click, and a link keeps Open Link
    // and Copy Link (Leo, 2026-11-09: "feel like this should have a copy link button").
    const pointed = menuPartAt(target);
    const kept = !selection ? pointed : pointed?.link ? { link: pointed.link } : undefined;
    // The block's copies (copyBlock.ts): Copy Table, Copy Error, else Copy Text on a row that is not a message. A
    // selection made before the right-click stands for them; the word WebKit selects on the right-click itself does not.
    const block = !selection || !selectedBeforeRightClick ? copyBlockAt(target, Boolean(message?.text)) : undefined;
    selectedBeforeRightClick = true;
    const part = withCopyBlock(kept, block);
    const body: MessageMenuReport | null =
      message || selection || reportedImage || reportedPicture || part
        ? {
            ...message,
            ...(selection ? { selection } : {}),
            ...(reportedImage ? { openImage: true as const } : {}),
            ...(reportedPicture ? { image: true as const } : {}),
            ...(part ? { part } : {}),
          }
        : null;
    handler()?.postMessage(body);
  };
  // Whether text was selected when the right button went down, before WebKit selects the word under it.
  const down = (event: Event) => {
    const mouse = event as MouseEvent;
    if (mouse.button !== 2 && !(mouse.button === 0 && mouse.ctrlKey)) return;
    const selection = doc.getSelection();
    selectedBeforeRightClick = Boolean(selection && !selection.isCollapsed && selection.toString().trim());
  };
  const closed = (event: Event) => {
    if ((event as CustomEvent<unknown>).detail === openPopup?.id) clearMessagePopup();
  };
  doc.defaultView?.addEventListener("cmux-message-menu-closed", closed);
  doc.addEventListener("mousedown", down, true);
  doc.addEventListener("contextmenu", report, true);
  return () => {
    doc.removeEventListener("mousedown", down, true);
    doc.removeEventListener("contextmenu", report, true);
    doc.defaultView?.removeEventListener("cmux-message-menu-closed", closed);
    if (menuHandler === handler) {
      menuHandler = () => undefined;
      clearMessagePopup();
    }
  };
}

/// The part under the pointer with the block's copies added; undefined when neither has any.
export function withCopyBlock(part: MenuPart | undefined, block: CopyBlock | undefined): MenuPart | undefined {
  if (!block) return part;
  // A code card, a command or its output already copies what it shows: no Copy Text over it.
  const text =
    part?.code !== undefined || part?.command !== undefined || part?.output !== undefined ? undefined : block.text;
  const merged: MenuPart = {
    ...part,
    ...(block.table ? { table: block.table } : {}),
    ...(block.tableMarkdown ? { tableMarkdown: block.tableMarkdown } : {}),
    ...(block.error ? { error: block.error } : {}),
    ...(text ? { text } : {}),
  };
  return Object.keys(merged).length > 0 ? merged : undefined;
}

/// The selected transcript text when the right-click is inside it; nothing for a collapsed or blank selection, a
/// right-click elsewhere, or composer text (an editable field keeps its own Cut, Copy, Paste).
function selectionAt(doc: Document, target: Element | null): string | undefined {
  const selection = doc.getSelection();
  if (!target || !selection || selection.isCollapsed || selection.rangeCount === 0) return undefined;
  const editable = '[contenteditable]:not([contenteditable="false"]), textarea, input';
  if (target.closest?.(editable)) return undefined;
  const range = selection.getRangeAt(0);
  // A range can cross from transcript into composer; reject any selection with an editable endpoint, as a right-click
  // there, so Quote in Reply / Ask About This never gets text not selected from the message.
  const endpointIsEditable = (node: Node | null) => {
    const element = node?.nodeType === 1 ? (node as Element) : node?.parentElement;
    return Boolean(element?.closest?.(editable));
  };
  if (endpointIsEditable(selection.anchorNode) || endpointIsEditable(selection.focusNode)) return undefined;
  if (!range.intersectsNode(target)) return undefined;
  // A cmux link chip copies and quotes as its link (chipCopy.ts).
  return selectionText(selection).trim() || undefined;
}
