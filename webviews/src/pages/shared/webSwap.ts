// WEB-SWAP (plans/cmux-next/web-ota.md, "The safe point"): a page's answer when a web update is
// ready to reload it in place. The host (WebUpdates+SafePoint.swift) asks every served page
// `window.cmuxWebSwap.hold()` once nobody has touched cmux for a while; the update swaps in only
// when every page answers null. A page answers why not while a reload would lose or disturb what
// it holds: a hold a component registered (a prompt being sent, chips the host does not keep yet),
// a field with text the page does not keep itself, an input method composing, a selection, a
// focused field that does not come back, a caret that would move, an open menu or dialog, or a
// scroller away from where the page opens. It fails closed: a page that keeps nothing itself
// waits while any of its fields holds text.
//
// Installed with the desktop layer, so every first-party page answers. A page without it (or one
// that does not answer) keeps the update waiting.

import { prepareSwap, startSwapRestore, swapRestored, type SwapProbe } from "./swapHandoff";

/** Why a reload now would lose or disturb something, or null/undefined when it would not. */
export type WebSwapHold = () => string | null | undefined;

/** On a scroller whose place the page keeps and restores itself (`kept`, the chat transcript), or
 * that opens at its end (`end`, a timeline): the latter holds only while it is away from its end. */
export const WEB_SWAP_KEPT_SCROLL = "data-cmux-swap-scroll";
/** On the part of a page whose fields' text survives a reload (the composer keeps its draft). */
export const WEB_SWAP_KEPT_TEXT = "data-cmux-swap-kept";
/** On the part of a page that restores its own focus after a swap (the composer, `takeWebSwapFocus`). */
export const WEB_SWAP_FOCUS = "data-cmux-swap-focus";
/** sessionStorage (it survives a reload): the focus owner to give the keyboard back to, and when. */
export const WEB_SWAP_FOCUS_KEY = "cmux.webSwap.focus";
/** A stash older than this is from a look that did not swap: it is ignored. */
export const WEB_SWAP_FOCUS_FRESH_MS = 10_000;
/** What counts as an open menu, popover or dialog (as SessionInfo reads it). */
const OPEN_POPUP =
  'dialog[open], [role="dialog"], [role="alertdialog"], [role="menu"], .ui-popup, [aria-haspopup]:not([aria-haspopup="false"])[aria-expanded="true"], [role="combobox"][aria-expanded="true"]';

const holds = new Set<WebSwapHold>();
const composing = new WeakSet<Document>();

/** Holds swaps while `hold` answers a reason; returns the release (call it on unmount). */
export function holdWebSwap(hold: WebSwapHold): () => void {
  holds.add(hold);
  return () => void holds.delete(hold);
}

/** Holds a chat's wake state carries back, so a hidden-chat release need not keep the page for them:
 * shell mode and its text (the composer's `shell` and `shellText`). A web swap still waits on them. */
export const WAKE_CARRIED_HOLDS: ReadonlySet<string> = new Set(["composer.shell"]);
const NO_CARRIED_HOLDS: ReadonlySet<string> = new Set();
const TEXT_INPUT_TYPE_RE = /^(text|search|url|tel|email|password|number|)$/;

function registeredPageHold(doc: Document, carried: ReadonlySet<string> = NO_CARRIED_HOLDS): string | null {
  for (const hold of holds) {
    const reason = hold();
    if (reason && !carried.has(reason)) return reason;
  }
  if (composing.has(doc)) return "ime";
  return null;
}

function unkeptFieldHold(doc: Document, edited = false): string | null {
  const fields = doc.querySelectorAll<HTMLElement>("input, textarea, [contenteditable]");
  for (let i = 0; i < fields.length; i += 1) {
    const field = fields[i]!;
    if (field.closest(`[${WEB_SWAP_KEPT_TEXT}]`) || !isEditable(field)) continue;
    if ((field as HTMLInputElement).readOnly || (field as HTMLInputElement).disabled) continue;
    const text = isTextField(field) ? field.value : field.textContent;
    // Clearing an existing queued prompt is an edit too, even though it leaves no text.
    if (text?.trim() || (edited && isTextField(field) && field.value !== field.defaultValue)) return "field";
  }
  return null;
}

/** Edits a chat's wake state does not carry: registered unsaved state (sends, drafts not yet saved,
 * composition) and any edited field outside the kept composer, such as a queued message being edited.
 * Every hidden-chat release keeps such a page (`holdsEdits`): nothing typed is lost. */
export function pageEditHold(doc: Document = document): string | null {
  return registeredPageHold(doc, WAKE_CARRIED_HOLDS) || unkeptFieldHold(doc, true);
}

/** What a hidden page cannot hand back in its wake state: registered unsaved state (including
 * sends and New Tab drafts/attachments), composition, open popups and other edited fields. */
export function pageReleaseHold(doc: Document = document): string | null {
  return (
    registeredPageHold(doc) ||
    selectionHold(doc) ||
    (doc.querySelector(OPEN_POPUP) ? "popup" : null) ||
    unkeptFieldHold(doc, true) ||
    unkeptScrollHold(doc)
  );
}

function selectionHold(doc: Document): string | null {
  const selection = doc.defaultView?.getSelection();
  const active = doc.activeElement;
  if (isTextField(active)) {
    if (active.selectionStart !== active.selectionEnd) return "selection";
  } else if (selection && !selection.isCollapsed) {
    return "selection";
  }
  return null;
}

function unkeptScrollHold(doc: Document): string | null {
  const elements = doc.querySelectorAll<HTMLElement>("*");
  for (let i = 0; i < elements.length; i += 1) {
    const element = elements[i]!;
    const kept = element.getAttribute(WEB_SWAP_KEPT_SCROLL);
    if (kept === "kept") continue;
    if (kept === "end") {
      if (element.scrollHeight - element.clientHeight - element.scrollTop > 2) return "scroll";
      continue;
    }
    if (Math.abs(element.scrollTop) > 1 || Math.abs(element.scrollLeft) > 1) return "scroll";
  }
  return null;
}

/** The page's answer: null when a reload now keeps everything it holds, else why not. */
export function webSwapHold(doc: Document = document): string | null {
  const registered = registeredPageHold(doc) || selectionHold(doc);
  if (registered) return registered;
  const selection = doc.defaultView?.getSelection();
  const active = doc.activeElement;
  if (active && isEditable(active)) {
    if (!active.closest(`[${WEB_SWAP_FOCUS}]`)) return "focus";
    if (!caretAtEnd(active, selection)) return "caret";
  }
  if (doc.querySelector(OPEN_POPUP)) return "popup";
  const field = unkeptFieldHold(doc);
  if (field) return field;
  return unkeptScrollHold(doc);
}

/** After a swap: whether the focus owner `key` had the keyboard, read once (the composer focuses itself). */
export function takeWebSwapFocus(key: string, now = Date.now()): boolean {
  let stash: string | null = null;
  try {
    stash = sessionStorage.getItem(WEB_SWAP_FOCUS_KEY);
    if (!stash) return false;
    const { owner, at } = JSON.parse(stash) as { owner?: unknown; at?: unknown };
    if (owner !== key) return false;
    sessionStorage.removeItem(WEB_SWAP_FOCUS_KEY);
    return typeof at === "number" && now - at < WEB_SWAP_FOCUS_FRESH_MS;
  } catch {
    return false;
  }
}

/** The part of `doc` that has the keyboard and takes it back after a swap. Only a page that has the
 * keyboard (`hasFocus()`): an unfocused chat keeps its DOM focus in its composer too, and taking it
 * back there pulled the caret into that chat after a swap (cmux#50535's after-run). */
function focusOwner(doc: Document): string | null | undefined {
  if (!doc.hasFocus()) return null;
  return doc.activeElement?.closest(`[${WEB_SWAP_FOCUS}]`)?.getAttribute(WEB_SWAP_FOCUS);
}

/** Answers the host's ask (`window.cmuxWebSwap`) and tracks input method composition. Once per document. */
export function installWebSwap(doc: Document = document): void {
  const view = doc.defaultView as
    | (Window & {
        cmuxWebSwap?: { hold(): string | null; prepare(): boolean; restored(): Promise<SwapProbe | null> };
      })
    | null;
  if (!view || view.cmuxWebSwap) return;
  // GRACEFUL-SWAP (swapHandoff.ts): a document the host swapped in stays invisible over the host's
  // still of the page until it is the page it was.
  startSwapRestore(doc);
  view.addEventListener("compositionstart", () => composing.add(doc), { capture: true });
  view.addEventListener("compositionend", () => composing.delete(doc), { capture: true });
  view.cmuxWebSwap = {
    hold() {
      const reason = webSwapHold(doc);
      if (reason) return reason;
      // The reload comes next: the focus owner gets the keyboard back once the page is up again.
      const owner = focusOwner(doc);
      try {
        if (owner) view.sessionStorage.setItem(WEB_SWAP_FOCUS_KEY, JSON.stringify({ owner, at: Date.now() }));
        else if (view.sessionStorage.getItem(WEB_SWAP_FOCUS_KEY) !== null) {
          view.sessionStorage.removeItem(WEB_SWAP_FOCUS_KEY);
        }
      } catch {
        // No storage: the page comes back without the keyboard, which loses nothing.
      }
      return null;
    },
    // The host reloads the page into new web next (PageWebView+GracefulSwap.swift): its state goes
    // over to the new document, and the focus owner takes the keyboard back there.
    prepare() {
      const owner = focusOwner(doc);
      try {
        if (owner) view.sessionStorage.setItem(WEB_SWAP_FOCUS_KEY, JSON.stringify({ owner, at: Date.now() }));
      } catch {
        // No storage: the hand-off below fails too, and the page reloads as before.
      }
      return prepareSwap(doc);
    },
    restored: swapRestored,
  };
}

type TextField = HTMLInputElement | HTMLTextAreaElement;

function isTextField(element: Element | null): element is TextField {
  if (!element) return false;
  if (element.tagName === "TEXTAREA") return true;
  if (element.tagName !== "INPUT") return false;
  // Only the input types with a caret; a checkbox or button keeps nothing a reload loses.
  return TEXT_INPUT_TYPE_RE.test((element as HTMLInputElement).type ?? "");
}

function isEditable(element: Element): boolean {
  if (isTextField(element) || (element as HTMLElement).isContentEditable === true) return true;
  const editable = element.getAttribute("contenteditable");
  return editable === "" || editable === "true" || editable === "plaintext-only";
}

/** Whether the caret sits after all of the field's text (where a restored draft puts it). */
function caretAtEnd(element: Element, selection: Selection | null | undefined): boolean {
  if (isTextField(element)) return element.selectionEnd === element.value.length;
  if (!selection?.focusNode || !element.contains(selection.focusNode)) return true;
  const after = element.ownerDocument.createRange();
  after.setStart(selection.focusNode, selection.focusOffset);
  after.setEnd(element, element.childNodes.length);
  return after.toString() === "";
}
