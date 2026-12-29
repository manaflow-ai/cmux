import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { userScrollIntent } from "./conversation/userScroll";
import { holdMomentum } from "./threadMinimap/momentumHold";

/// cmux:// links the page copies (the deep links contract). The host hands over this build's URL
/// scheme in the handshake (`linkScheme`, with the other bootstrap values); the page never hardcodes
/// `cmux://`, so a tagged build copies links that open in itself.

/// The Release scheme, for the mock page that runs without a cmux host.
export const FALLBACK_LINK_SCHEME = "cmux";

/// An RFC 3986 scheme.
const SCHEME = /^[A-Za-z][A-Za-z0-9+.-]*$/;
/// What a link can carry as a session or turn id (CmuxNextActions `DeepLink`): nothing to escape.
const TOKEN = /^[A-Za-z0-9._-]{1,200}$/;
/// What an outside harness can publish as its session id (DeepLink.isAgentSession).
export const AGENT_SESSION_TOKEN = /^(?!\.+$)[A-Za-z0-9._:-]{1,256}$/;

let scheme: string | undefined;

/// Sets the scheme from the host's handshake value, or `fallback` when it sent none.
export function setLinkScheme(value: unknown, fallback?: string): void {
  scheme = typeof value === "string" && SCHEME.test(value) ? value : fallback;
}

/// The scheme links are written in, or undefined before the host sent one.
export function linkScheme(): string | undefined {
  return scheme;
}

/// `<scheme>://settings/<path>` in this build's scheme (a tagged build answers only its own, so a hardcoded
/// `cmux://` would open Settings in another installed cmux, or nothing), the Release scheme before the handshake.
export function settingsLink(path = ""): string {
  return `${scheme ?? FALLBACK_LINK_SCHEME}://settings${path ? `/${path}` : ""}`;
}

/// Opens a cmux app link (`settingsLink(...)` and the like) through the host's link path, as a click on a drawn link
/// does. The anchor is in the document while it is clicked: a Chromium chat hears link clicks only on `window`
/// (PageChromiumDocumentScripts `navigationScript`), and a detached anchor's click never reaches it, so the link
/// opened nothing there (the environment picker's Cloud plan gate and the cloud-limit card's Settings buttons, 12-07). WebKit asks the host either way.
export function openAppLink(href: string): void {
  const link = document.createElement("a");
  link.href = href;
  link.hidden = true;
  document.body.append(link);
  try {
    link.click();
  } finally {
    link.remove();
  }
}

/// The model picker's Add account (the columns' account card and the list menu's Account rows): Settings >
/// Models, where every account and provider is added (`<scheme>://settings/models`, DeepLink+AppLink
/// `#/settings/models`). The chat draws no sign-in sheet of its own.
export function openModelSettings(): void {
  openAppLink(settingsLink("models"));
}

/// `<scheme>://session/<sessionId>[#turn-<turnId>]`, or undefined without a scheme or for an id a
/// link cannot carry.
export function sessionLink(sessionId: string, turnId?: string): string | undefined {
  if (!scheme || !TOKEN.test(sessionId)) return undefined;
  if (turnId === undefined) return `${scheme}://session/${sessionId}`;
  if (!TOKEN.test(turnId)) return undefined;
  return `${scheme}://session/${sessionId}#turn-${turnId}`;
}

/// The class a revealed turn's row wears for a moment (cc-pane-transcript owns its look).
export const REVEALED_TURN_CLASS = "acpmux-turn-revealed";
/// How long a revealed row keeps the class.
export const REVEALED_TURN_MS = 1600;
/// How long a link's turn is waited for before the page gives up quietly: the row renders once the
/// session attaches, which a new tab's first connect can take a moment for.
export const REVEAL_WAIT_MS = 5000;

/// The `revealTurn` value that scrolls to and highlights one message: the harness message id
/// acpmux reports on the message's chunks (`agent_message_chunk.messageId`), which a
/// `cmux://agent/<harness>/<session>?message=<id>` link carries.
export const MESSAGE_REVEAL = "message:";

/// The message a reveal names, or undefined for a turn.
export const revealedMessage = (value: string) =>
  value.startsWith(MESSAGE_REVEAL) ? value.slice(MESSAGE_REVEAL.length) || undefined : undefined;

/// The row a link scrolled to stays centered through the momentum of a fling under way
/// (holdMomentum), read from where it draws, so rows that land above move the hold with it.
function holdCentered(row: HTMLElement): void {
  const scroller = row.closest<HTMLElement>(".acpmux-scroll");
  if (!scroller) return;
  holdMomentum(scroller, () => {
    if (!row.isConnected) return scroller.scrollTop;
    const box = row.getBoundingClientRect();
    const view = scroller.getBoundingClientRect();
    const by = box.top + box.height / 2 - (view.top + view.height / 2);
    return Math.max(0, Math.min(scroller.scrollHeight - scroller.clientHeight, scroller.scrollTop + by));
  });
}

/// Marks a row without moving the virtual transcript a second time.
function markRow(row: HTMLElement): true {
  row.classList.add(REVEALED_TURN_CLASS);
  setTimeout(() => row.classList.remove(REVEALED_TURN_CLASS), REVEALED_TURN_MS);
  return true;
}

/// Scrolls the transcript row of turn `turnId` (`data-turn-id`) into view and marks it briefly.
/// False, and nothing moves, when no row carries that turn.
export function scrollToTurn(turnId: string, root: ParentNode = document): boolean {
  for (const row of root.querySelectorAll<HTMLElement>("[data-turn-id]")) {
    if (row.dataset.turnId !== turnId) continue;
    row.scrollIntoView({ block: "center" });
    holdCentered(row);
    return markRow(row);
  }
  return false;
}

/// Scrolls the transcript row `rowId` (`data-row-id`) into view and marks it briefly. False, and
/// nothing moves, when the row is not on screen. The copy a "Worked for" fold draws of the row
/// wears the same id with `:fold` after it (turns.ts), and is the same row to a reader.
export function scrollToRow(rowId: string, root: ParentNode = document): boolean {
  for (const row of root.querySelectorAll<HTMLElement>("[data-row-id]")) {
    if (row.dataset.rowId !== rowId && row.dataset.rowId !== `${rowId}:fold`) continue;
    row.scrollIntoView({ block: "center" });
    holdCentered(row);
    return markRow(row);
  }
  return false;
}

/// Pending reveals belong to one explicit request, and end on the reader's next input.
function revealIntent(root: ParentNode) {
  const node = (root as HTMLElement).closest?.(".acpmux-scroll") ?? root.querySelector<HTMLElement>(".acpmux-scroll");
  return node ? userScrollIntent(node as HTMLElement) : undefined;
}

/// A pending reveal wakes only when rows change or mount, never on an interval.
let retryReveal: (() => void) | undefined;
export function notifyRevealRowsChanged(): void {
  retryReveal?.();
}

const ROW_OBSERVER_INIT: MutationObserverInit = {
  childList: true,
  subtree: true,
  attributes: true,
  attributeFilter: ["data-row-id", "data-turn-id"],
};

function observeRows(root: ParentNode, changed: () => void): () => void {
  const node = root as Node;
  const doc = node.ownerDocument ?? (node as Document);
  const visibilityDoc = doc && typeof doc.addEventListener === "function" ? doc : undefined;
  const Observer = doc?.defaultView?.MutationObserver ?? MutationObserver;
  const observer = new Observer(changed);
  let active = true;
  let observing = false;
  const startObserve = () => {
    if (!active || observing || isPageHidden(visibilityDoc)) return;
    observer.observe(node, ROW_OBSERVER_INIT);
    observing = true;
  };
  const stopObserve = () => {
    if (!observing) return;
    observer.disconnect();
    observing = false;
  };
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (!active) return;
    if (hidden) stopObserve();
    else {
      startObserve();
      changed();
    }
  }, visibilityDoc);
  startObserve();
  return () => {
    active = false;
    stopObserve();
    stopVisibility();
  };
}

/// VirtualTranscript places the row from layout.tops before paint. Mounting only adds its highlight;
/// it must never center the DOM row later, after the reader has already seen that placement.
function markWhenDrawn(
  rowId: string,
  root: ParentNode,
  { waitMs = REVEAL_WAIT_MS, stale }: { waitMs?: number; stale?: () => boolean } = {},
): () => void {
  let stopRows: (() => void) | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe: (() => void) | undefined;
  const stop = () => {
    stopRows?.();
    stopRows = undefined;
    clearTimeout(timer);
    unsubscribe?.();
  };
  const attempt = () => {
    if (stale?.()) return stop();
    const row = root.querySelector<HTMLElement>(
      `[data-row-id=${JSON.stringify(rowId)}], [data-row-id=${JSON.stringify(`${rowId}:fold`)}]`,
    );
    if (!row) return;
    stop();
    markRow(row);
  };
  stopRows = observeRows(root, attempt);
  timer = setTimeout(stop, waitMs);
  unsubscribe = revealIntent(root)?.subscribe(stop);
  attempt();
  return stop;
}

let pendingReveal: (() => void) | undefined;
/// The wait for a revealed row to be drawn, which outlives the reveal that asked for it.
let pendingMark: (() => void) | undefined;

/// Runs now and when rows change. A later request or manual input cancels the pending reveal.
function revealWhenShown(
  root: ParentNode,
  attempt: () => boolean,
  { waitMs = REVEAL_WAIT_MS }: { waitMs?: number; pollMs?: number } = {},
): Promise<boolean> {
  pendingReveal?.();
  pendingMark?.();
  pendingMark = undefined;
  return new Promise((resolve) => {
    let stopRows: (() => void) | undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    const finish = (revealed: boolean) => {
      stopRows?.();
      stopRows = undefined;
      clearTimeout(timer);
      unsubscribe?.();
      if (retryReveal === check) retryReveal = undefined;
      if (pendingReveal === cancel) pendingReveal = undefined;
      resolve(revealed);
    };
    const cancel = () => finish(false);
    const check = () => {
      if (unsubscribe === undefined) unsubscribe = revealIntent(root)?.subscribe(cancel);
      if (attempt()) finish(true);
    };
    pendingReveal = cancel;
    retryReveal = check;
    stopRows = observeRows(root, check);
    timer = setTimeout(cancel, waitMs);
    check();
  });
}

/// Scrolls to turn `turnId` once its row renders: now when it is there, else as soon as it appears,
/// giving up quietly after `waitMs`. A later reveal replaces a pending one. Resolves whether it
/// scrolled.
export function revealTurnWhenShown(
  turnId: string,
  root: ParentNode = document,
  options: { waitMs?: number; pollMs?: number } = {},
): Promise<boolean> {
  return revealWhenShown(root, () => scrollToTurn(turnId, root), options);
}

/// Brings message `messageId`'s row in once the chat has it (a link's `message=<id>`): the
/// transcript replays when the tab opens, so the message can take a moment, and the row itself may
/// be far above the view, where no element exists to scroll to. `show` asks the transcript for the
/// row and answers which row it asked for (App.tsx `showMessage`), undefined while the chat has
/// none; this marks that row once it is drawn. `chat` names the chat the row belongs to, so a pane
/// the reader moves to another chat within the wait drops the row instead of scrolling in whatever
/// wears its id there (row ids start over with each session). Gives up quietly, leaving the view
/// where it is, when the chat never has that message: another machine's transcript, or one this
/// session never saw.
export function revealMessageWhenShown(
  messageId: string,
  show: (messageId: string) => string | undefined,
  root: ParentNode = document,
  options: { waitMs?: number; pollMs?: number; chat?: () => string | undefined } = {},
): Promise<boolean> {
  const { chat } = options;
  return revealWhenShown(
    root,
    () => {
      const rowId = show(messageId);
      if (rowId === undefined) return false;
      // The chat that answered with this row, read now that there is one.
      const asked = chat?.();
      pendingMark = markWhenDrawn(rowId, root, { ...options, stale: () => chat?.() !== asked });
      return true;
    },
    options,
  );
}
