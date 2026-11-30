// The agent pane's native context menu (CmuxNextAgentPane AgentPaneContextMenu) acts on the
// message under the pointer: on `contextmenu`, before WebKit asks the host for its menu, the page
// reports that message (its text, an agent reply's Markdown, its turn's fork point, Retry and its
// links) and the selected transcript text under the pointer to the host's `cmuxAgentContextMenu`
// handler, or null when there is neither. On an image that opens on click (`data-open-image`) the
// report adds `openImage`, and the menu's Open Image clicks it (`openReportedImage`). The host uses
// one report for one menu. On a code block, a command, a path or a link the report adds that
// `part` (menuParts.ts), even outside a prompt or reply (a tool row); with a selection, only a link.
import { Lexer, lexer, type Token, walkTokens } from "marked";
import { turnRows } from "../diff";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { findSession } from "../sessionIndex";
import { menuPartAt, type MenuPart } from "./menuParts";
import { retryHelps, sendCause } from "../sendFailure";
import { withoutSkillDollars } from "../slashCommands";
import { currentLanguage, type Translate } from "../i18n";
import { replyMenuTime } from "./relativeTime";
import { selectionText } from "./chipCopy";
import { onVisualViewport } from "../../../ui/visualViewportBox";
import { composerSettingsSnapshot } from "../composerSettings";
import { markPopupWithin } from "../../../ui/popupWithin";
import {
  sendPromptAgainMenu,
  sendPromptAgainTarget,
  type SendPromptAgainMenu,
  type SendPromptAgainState,
} from "./sendPromptAgain";

export const MESSAGE_MENU_HANDLER = "cmuxAgentContextMenu";

export type MessageMenuTarget = {
  /// The transcript row id, used by the native menu's Pin as chapter seam.
  rowId?: string;
  /// The session that owns the transcript row. Native actions reject a stale menu after a chat switch.
  sessionId?: string;
  text: string;
  markdown?: string;
  /// A reply's localized date and time, shown as its menu's non-interactive header.
  replyTime?: string;
  forkSeq?: number;
  /// The chat opens a side chat through `forkSeq` (the chat menu's New side chat, from this turn).
  sideChat?: true;
  /// A prompt that was not sent: its row, for Retry (`chat.retryPrompt`).
  retryRowId?: string;
  /// The latest successful turn can send its original prompt again, optionally on another model.
  sendPromptAgain?: SendPromptAgainMenu;
  /// The message's web links and images, each once, for Open Link.
  links?: string[];
  /// A prompt I sent with attachments: where `agentPane.attachmentView` draws them now, for the
  /// menu's Attachments Inline / Attachments at Top pair (Leo, 2026-11-27: "it should be toggleable
  /// one or the other"). The same setting as Settings' Attachment View and the composer's right-click.
  attachmentView?: "inline" | "strip";
};

/// Whether a sent prompt carries any attachment: an image, a recorded non-text part, a file.
export function promptHasAttachments(row: AcpmuxRow): boolean {
  return Boolean(
    row.images?.length || row.retryAttachments?.length || row.inlineParts?.some((part) => part.kind !== "text"),
  );
}

/// What the page reports on `contextmenu`: the message under the pointer, and the selected
/// transcript text when the pointer is inside it (Quote in Reply, Search the Web...).
export type MessageMenuReport = Partial<MessageMenuTarget> & {
  selection?: string;
  openImage?: true;
  /// The pointer is on an image (a reply's, one I sent, the gallery's): the menu's Copy Image,
  /// Save Image As…, Quick Look and Show in Finder act on it (imageMenuActions.ts).
  image?: true;
  part?: MenuPart;
  /// The message's More button (MessageActions.tsx MessageMore), in CSS px: the host opens the
  /// menu a right-click on the message opens under it, now (the report is the right-click's).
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

/// A native menu action may run after its page report. Require the selected and drawn sessions to
/// still agree with that report before applying an action to a transcript row.
export function messageMenuSessionMatches(
  requestedSessionId: string,
  selectedSessionId: string | undefined,
  drawnSessionId: string | undefined,
): boolean {
  return (
    requestedSessionId.length > 0 && requestedSessionId === selectedSessionId && requestedSessionId === drawnSessionId
  );
}

/// Whether the chat's own machine forks it, not the pane's acpmux: a Cloud or SSH chat's page talks to
/// the app's wire (RemoteAcpmuxWire), which serves no `acp.session.fork` (no `canFork`), and that
/// machine opens side chats (`sideChatOnMachine`). Fork from here, the chat menu's Fork and Fork
/// Conversation fork there through the turn and open the fork beside the chat, as `/fork` does
/// (cmux#65863). RED before (cmux#66587): a Cloud chat's replies offered no Fork at all, only Try
/// another approach, which read as "this chat cannot fork".
export const forksOnMachine = (snapshot: Pick<AcpmuxSnapshot, "canFork" | "sideChatOnMachine">) =>
  !snapshot.canFork && snapshot.sideChatOnMachine === true;

/// Whether the chat can fork at all here: the pane's acpmux serves forks (a chat on another computer
/// that acpmux holds forks there: it forwards the fork, `fork_through.rs`) or the chat's own machine
/// does (`forksOnMachine`), and the pane is connected.
const forkServed = (snapshot: AcpmuxSnapshot) =>
  (Boolean(snapshot.canFork) || forksOnMachine(snapshot)) &&
  snapshot.connection !== "disconnected" &&
  !snapshot.connection.startsWith("connecting");

/// Whether a pick of another harness's model can fork the chat onto it in place (forkHold.ts, App.tsx
/// `chat.switchModel`): acpmux serves forks, and a chat on another computer (a peer's, a Cloud machine's)
/// too, which acpmux forwards to that machine's daemon. A connection that drops for a moment keeps
/// the pick; the send then fails and the composer keeps the message. The same daemons that serve
/// Continue In… (`canHandoff`), the gate a started chat's model menu has had for its harness rail, so
/// the chats that list other harnesses' models are the ones whose pick of one forks in place.
export const switchForks = (snapshot: AcpmuxSnapshot) => Boolean(snapshot.canFork && snapshot.canHandoff);

/// Whether a turn can be forked now: acpmux serves the fork (`forkServed`) and no turn is running.
/// The turn footer's Fork shows on the same rule. The whole chat forks while it works too
/// (`forkToTarget`).
export const canFork = (snapshot: AcpmuxSnapshot) => forkServed(snapshot) && !snapshot.isWorking;

/// Whether the Fork under a finished turn's footer or a prompt can show now. Claude and Codex fork
/// through any finished turn (`forksAnyTurn`), also while a later turn runs: a turn an agent's
/// message or a background finish started would otherwise hide every earlier turn's Fork until it
/// ended (Leo, 2026-11-21: "inconsistent forking button appearing that is somehow dependent on
/// future tool calls?"). Another agent forks only at a chat's end, so it waits for the idle chat.
export const canForkTurn = (snapshot: AcpmuxSnapshot) =>
  forkServed(snapshot) && (!snapshot.isWorking || forksAnyTurn(snapshot));

/// Why Fork Conversation from the app (the palette's step, the chat's right-click menu, its
/// shortcut: `chat.forkTo`) cannot fork the chat now, or undefined when it can: "unavailable" when
/// acpmux, the connection or the chat's machine does not serve the fork, "nothingYet" before the
/// chat's first turn (a Claude chat with none has no conversation to copy). A working chat forks
/// now, as it is: the person never waits for its turn to end (2026-10-21).
export function forkRefusal(snapshot: AcpmuxSnapshot): "unavailable" | "nothingYet" | undefined {
  if (!forkServed(snapshot)) return "unavailable";
  if (!snapshot.isWorking && latestForkSeq(snapshot.rows) === undefined) return "nothingYet";
  return undefined;
}

/// What Fork Conversation forks: a working chat as it is now (`live`: acpmux copies its running
/// turn cut off there and leaves the chat's turn running), else the chat through its latest
/// finished turn. Undefined when there is nothing to fork yet.
export function forkToTarget(snapshot: AcpmuxSnapshot): { live: true } | { throughSeq: number } | undefined {
  if (snapshot.isWorking) return { live: true };
  const throughSeq = latestForkSeq(snapshot.rows);
  return throughSeq === undefined ? undefined : { throughSeq };
}

/// Whether every completed turn can be forked: acpmux forks a Claude or Codex chat through any of
/// them (`hub/fork_at.rs`, cx-yqiv, cx-a7r); other agents fork only at a chat's end.
/// acpmux says so per chat (`forksAnyTurn` on its session row: the harness cuts a conversation at a
/// turn, by kind), so a Claude Code profile under its own family name (`claude-sr2`) forks every turn
/// too; only an older acpmux that does not say is read by family.
/// A row without the field is unknown (acpmux built it while its configuration was being written,
/// or it is older): the chat's last known answer stands, else the family's, never a false.
export function forksAnyTurn(snapshot: Pick<AcpmuxSnapshot, "summary" | "sessions" | "sessionId">): boolean {
  const id = snapshot.summary?.sessionId ?? snapshot.sessionId;
  const listed = id ? findSession(snapshot.sessions ?? [], id)?.forksAnyTurn : undefined;
  if (id && listed !== undefined) knownForksAnyTurn.set(id, listed);
  return listed ?? (id ? knownForksAnyTurn.get(id) : undefined) ?? familyForksAnyTurn(snapshot.summary?.family);
}

/// Each chat's last `forksAnyTurn` acpmux gave, for a later row that leaves it out. A boolean per
/// chat opened in this page.
const knownForksAnyTurn = new Map<string, boolean>();

/// Tests: forget every remembered answer.
export function resetKnownForksAnyTurnForTests(): void {
  knownForksAnyTurn.clear();
}

/// An older acpmux's answer: only the `claude` and `codex` families fork through any turn.
export const familyForksAnyTurn = (family: string | undefined) => family === "claude" || family === "codex";

/// Every turn a fork can start from, newest first: its seq and the prompt that began it (on one
/// line). A steer later in the turn does not rename it, nor does a prompt that failed or is still
/// pending; a turn begun without text (an image only) is left out rather than shown under another
/// turn's prompt.
export function forkablePrompts(
  rows: readonly { kind: string; seq?: number; text?: string; failed?: boolean; pending?: boolean }[],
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

/// The chat menu's Fork submenu's earlier turns: up to eight, newest first, after From here (the
/// latest turn). The latest turn is left out by its seq, not by position: an image-only latest turn
/// is not in `forkablePrompts`, so the first entry is then an earlier turn.
export function earlierForkPrompts(
  rows: readonly { kind: string; seq?: number; text?: string; failed?: boolean; pending?: boolean }[],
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

/// The message a transcript row shows (`data-row-id`; a copy folded into "Worked for" ends in
/// `:fold`), or undefined for a row that is not a prompt or a reply. `sideChat`: the chat opens a
/// side chat (the chat menu shows New side chat), so a turn that forks opens one too. `shown`: the
/// rows of the subagent view the pane shows instead of the chat (App.tsx `childRows`), where its
/// footer's More finds the subagent's reply; a subagent's message offers no Fork and no rail mark.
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
  // Pinning remains valid for an older completed turn while a later one works. Fork eligibility
  // is a separate concern: a working chat cannot offer Fork from here, but its completed summary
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
    // A prompt copies as its bubble reads: a Codex skill `/name`, not `/$name` as sent.
    row.kind === "user"
      ? { rowId: id, ...(sessionId ? { sessionId } : {}), text: withoutSkillDollars(row.text, snapshot.commands) }
      : {
          ...(markRowId ? { rowId: markRowId } : {}),
          ...(sessionId ? { sessionId } : {}),
          text: plainText(row.text),
          markdown: row.text,
          replyTime: replyMenuTime(row.at, Date.now(), currentLanguage()),
        };
  if (forkSeq !== undefined) target.forkSeq = forkSeq;
  if (forkSeq !== undefined && sideChat) target.sideChat = true;
  // A prompt too large to send is refused the same way again: no Retry, Edit takes an attachment out.
  if (row.kind === "user" && row.failed && retryHelps(sendCause(row.delivery))) target.retryRowId = row.id;
  if (row.kind === "user" && promptHasAttachments(row))
    target.attachmentView = composerSettingsSnapshot().attachmentView === "inline" ? "inline" : "strip";
  const links = webLinks(row.text);
  if (links.length > 0) target.links = links;
  return target;
}

/// A message of a subagent's view: its text to copy, read aloud or reply to, and its links.
function childMenuTarget(snapshot: AcpmuxSnapshot, row: AcpmuxRow): MessageMenuTarget {
  const sessionId = snapshot.sessionId ?? snapshot.summary?.sessionId;
  const text = row.text ?? "";
  const target: MessageMenuTarget = {
    ...(sessionId ? { sessionId } : {}),
    // A prompt copies and resends as written; a reply copies as plain text, its Markdown beside it.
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

/// The http(s) links and images in a message's Markdown (bare URLs too), each once, in reading
/// order. Anything else (javascript:, file:, relative paths) is not offered.
export function webLinks(markdown: string): string[] {
  const links: string[] = [];
  void walkTokens(lexer(markdown), (token) => {
    if (token.type !== "link" && token.type !== "image") return;
    const href = String(token.href);
    if (/^https?:\/\//i.test(href) && !links.includes(href)) links.push(href);
  });
  return links;
}

/// Markdown as a person reads it: the words, code and links' text without the syntax, one block
/// per paragraph, list items on their own lines.
export function plainText(markdown: string): string {
  return blocks(lexer(markdown)).join("\n\n").trim();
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
      case "html":
        return token.text.replace(/<[^>]*>/g, "").trim() ? [token.text.replace(/<[^>]*>/g, "").trim()] : [];
      default:
        return "tokens" in token && token.tokens ? [inline(token.tokens)] : "text" in token ? [String(token.text)] : [];
    }
  });
}

/// One line of inline Markdown (a table cell) as a person reads it; `---` or `# x` stay text.
export function inlinePlainText(markdown: string): string {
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
          return "";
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

/// A ref for a message menu's opener (More, Fork): when the opener unmounts while its menu is open, its
/// row lets go of the open menu's mark at once, as the `:has([data-popup-open])` it replaces did. A
/// stable function, so React calls it only at mount and unmount.
export function releaseMessagePopupOnUnmount(anchor: Element | null) {
  if (!anchor) return;
  return () => {
    if (openPopup?.anchor === anchor) clearMessagePopup();
  };
}

/// Whether a host shows this page's message menu (its More button would do nothing without one).
export const hasMessageMenuHost = () => menuHandler() !== undefined;

/// More (…) on row `rowId`'s action row: asks the host for the menu a right-click on that message
/// opens, with the same report, shown under `anchor`. False when the row is not a message or no
/// host shows the menu.
export function openForkMenu(throughSeq: number, anchor?: Element): boolean {
  const handler = menuHandler();
  if (!handler) return false;
  const at = anchor ?? document.body;
  // Where the anchor shows under a trackpad pinch, so the App's menu opens under it.
  const { left, top, right, bottom } = onVisualViewport(at.getBoundingClientRect(), at.ownerDocument.defaultView);
  // Its opener stays lit while the destination menu is open, as More's does; the host reports the close.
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
    handler.postMessage({ ...message, popUp: { left, top, right, bottom }, popupId } satisfies MessageMenuReport);
  } catch {
    clearMessagePopup();
    return false;
  }
  return true;
}

let reportedImage: HTMLElement | undefined;
let reportedPicture: HTMLImageElement | undefined;

/// The image the last report named, for one image action: its source, its name (alt text) and the
/// file a reply read it from (`data-image-path`). Undefined when the report named none; it is used up.
export function takeReportedPicture(): { src: string; name: string; path?: string } | undefined {
  const picture = reportedPicture;
  reportedPicture = undefined;
  const src = picture?.currentSrc || picture?.getAttribute("src") || "";
  if (!picture || !src) return undefined;
  const path = picture.closest<HTMLElement>("[data-image-path]")?.getAttribute("data-image-path") || undefined;
  return { src, name: picture.getAttribute("alt") ?? "", ...(path ? { path } : {}) };
}

/// Open Image: opens the image the last report named as its click does; false when it named none.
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
    // A read-only transcript (a guest's) has no owner menu: nothing is reported from inside it.
    if (target?.closest?.("[data-read-only-transcript]")) return;
    const rowId = target?.closest?.("[data-row-id]")?.getAttribute("data-row-id");
    const message = (rowId && source?.(rowId)) || undefined;
    reportedImage = target?.closest?.<HTMLElement>("[data-open-image]") ?? undefined;
    const picture = reportedImage?.querySelector("img") ?? target?.closest?.("img") ?? undefined;
    reportedPicture = picture && (picture.currentSrc || picture.getAttribute("src")) ? picture : undefined;
    const selection = selectionAt(doc, target);
    // A selection stands for the part under it, except a link: WebKit selects on right-click, and a
    // link keeps Open Link and Copy Link (Leo, 2026-11-09: "feel like this should have a copy link button").
    const pointed = menuPartAt(target);
    const part = !selection ? pointed : pointed?.link ? { link: pointed.link } : undefined;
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
  const closed = (event: Event) => {
    if ((event as CustomEvent<unknown>).detail === openPopup?.id) clearMessagePopup();
  };
  doc.defaultView?.addEventListener("cmux-message-menu-closed", closed);
  doc.addEventListener("contextmenu", report, true);
  return () => {
    doc.removeEventListener("contextmenu", report, true);
    doc.defaultView?.removeEventListener("cmux-message-menu-closed", closed);
    if (menuHandler === handler) {
      menuHandler = () => undefined;
      clearMessagePopup();
    }
  };
}

/// The selected transcript text when the right-click is inside the selection; nothing for a
/// collapsed or blank selection, a right-click elsewhere, or text in the composer (an editable
/// field, whose own Cut, Copy and Paste the menu keeps).
function selectionAt(doc: Document, target: Element | null): string | undefined {
  const selection = doc.getSelection();
  if (!target || !selection || selection.isCollapsed || selection.rangeCount === 0) return undefined;
  const editable = '[contenteditable]:not([contenteditable="false"]), textarea, input';
  if (target.closest?.(editable)) return undefined;
  const range = selection.getRangeAt(0);
  // A range can cross from the transcript into the composer. Reporting it would offer Quote in
  // Reply / Ask About This with text the user did not select from the message, so reject any
  // selection whose endpoint is in an editable field just like a right-click in that field.
  const endpointIsEditable = (node: Node | null) => {
    const element = node?.nodeType === 1 ? (node as Element) : node?.parentElement;
    return Boolean(element?.closest?.(editable));
  };
  if (endpointIsEditable(selection.anchorNode) || endpointIsEditable(selection.focusNode)) return undefined;
  if (!range.intersectsNode(target)) return undefined;
  // A cmux link chip copies and quotes as its link (chipCopy.ts).
  return selectionText(selection).trim() || undefined;
}
