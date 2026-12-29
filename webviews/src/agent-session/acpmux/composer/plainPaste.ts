// Paste and Match Style in a page: the paste is its plain text and nothing else (Lawrence
// 2026-12-03: "cmd shift v and cmd option shift V should both be paste as normal text, make sure this
// is true in our composer and in the chat page thing"). No Markdown read into lists, no rich HTML, no
// picture or file chips, no Pasted text chip: the words, at the caret.
//
// Both keys are the Edit menu's Paste and Match Style (MainMenu.swift): ⇧⌘V, as in Chrome and Slack,
// and ⌥⇧⌘V, the macOS standard. The menu runs the web view's own plain paste, so the page gets one
// paste event; nothing on that event says it is a plain one (WebKit even hands it the HTML and the
// files). The page knows by what came just before it: the key (it reaches the page first) or the
// prompt menu's Paste as Plain Text (`markPlainPaste`, which goes through the host).
//
// One record per document, read by every field: the window hears the key and the paste before any
// field does (capture), and marks that paste event plain. A field asks `isPlainPaste(event)`; code
// that sees only the text (the composer's chip rule) asks `plainPasteRunning()`, and a paste handler
// with its own rules (pictures, files, Markdown) takes `plainPasteWords(event)` instead when it has some.
import { pasteIsOnlyFileNames } from "../attachments";
import { htmlText } from "../pasteText";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// How long after the key or the menu its paste still counts as plain: the menu's goes through the
/// host (`pane.edit`), which runs the web view's own paste.
export const PLAIN_PASTE_MS = 2000;

/// Paste and Match Style's keys: ⇧⌘V and ⌥⇧⌘V. A system menu key equivalent, not an app action:
/// the bridge sends no keycap for it (shortcuts.ts), and the page sees the key just before the web
/// view's paste it starts. By the key's position too, but only where the layout types no Latin letter
/// there: a non-Latin layout, or Option (which makes the key "◊"). On Dvorak that key is K: ⇧⌘K is not a paste.
export function isPasteAsPlainTextKey(
  event: Pick<KeyboardEvent, "key" | "code" | "metaKey" | "shiftKey" | "ctrlKey">,
): boolean {
  return isVKey(event) && event.metaKey && event.shiftKey && !event.ctrlKey;
}

const LATIN_LETTER_RE = /^[a-z]$/;

/// The V key: its letter, else its position when the layout types no Latin letter there.
function isVKey(event: Pick<KeyboardEvent, "key" | "code">): boolean {
  const key = event.key.toLowerCase();
  return key === "v" || (event.code === "KeyV" && !LATIN_LETTER_RE.test(key));
}

/// ⌘V alone: an ordinary paste, which ends a plain one still armed.
const isPlainPasteKeyOff = (event: KeyboardEvent) =>
  isVKey(event) && event.metaKey && !event.shiftKey && !event.ctrlKey;

type PlainPasteState = {
  /// When the key or the menu last armed a plain paste.
  armedAt: number;
  /// The plain paste being dispatched now, until the task after it.
  running?: Event;
};

const states = new WeakMap<Document, PlainPasteState>();
const plainEvents = new WeakSet<Event>();

/// Listens on `doc`'s window, once per document. Every field that pastes calls it on mount.
export function installPlainPaste(doc: Document = document): void {
  if (states.has(doc)) return;
  const state: PlainPasteState = { armedAt: -Infinity };
  states.set(doc, state);
  const view = doc.defaultView;
  if (!view) return;
  let attached = false;
  let clearTimer: number | undefined;
  const onKeyDown = (event: KeyboardEvent) => {
    if (event.isComposing) return;
    if (isPasteAsPlainTextKey(event)) state.armedAt = performance.now();
    else if (isPlainPasteKeyOff(event)) state.armedAt = -Infinity;
  };
  const onPaste = (event: Event) => {
    // A paste a page hands on (pasteAnywhere.ts) keeps what the one it came from was.
    const plain = plainEvents.has(event) || performance.now() - state.armedAt < PLAIN_PASTE_MS;
    state.armedAt = -Infinity;
    if (!plain) {
      state.running = undefined;
      return;
    }
    plainEvents.add(event);
    state.running = event;
    if (clearTimer !== undefined) view.clearTimeout(clearTimer);
    // A paste is dispatched in one task: the next one ends it.
    // timeout: clear plainPasteRunning flag on the next macrotask after paste dispatch
    clearTimer = view.setTimeout(() => {
      clearTimer = undefined;
      if (state.running === event) state.running = undefined;
    }, 0);
  };
  const attach = () => {
    if (attached) return;
    attached = true;
    view.addEventListener("keydown", onKeyDown, true);
    view.addEventListener("paste", onPaste, true);
  };
  const detach = () => {
    state.armedAt = -Infinity;
    state.running = undefined;
    if (clearTimer !== undefined) {
      view.clearTimeout(clearTimer);
      clearTimer = undefined;
    }
    if (!attached) return;
    attached = false;
    view.removeEventListener("keydown", onKeyDown, true);
    view.removeEventListener("paste", onPaste, true);
  };
  if (!isPageHidden(doc)) attach();
  onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
}

/// The prompt menu's Paste as Plain Text is starting: the next paste in `doc` is plain.
export function markPlainPaste(doc: Document = document): void {
  installPlainPaste(doc);
  states.get(doc)!.armedAt = performance.now();
}

/// Whether `event` is a Paste and Match Style paste.
export function isPlainPaste(event: Event): boolean {
  return plainEvents.has(event);
}

/// The words a Paste and Match Style paste puts in, its line breaks kept, or undefined: not that
/// paste, or a copy with no words (a file alone, or only its name), which pastes as it would. WebKit
/// withholds the text beside files: then it is the HTML's text.
export function plainPasteWords(event: ClipboardEvent): string | undefined {
  const data = event.clipboardData;
  if (!data || !isPlainPaste(event) || pasteIsOnlyFileNames(data)) return undefined;
  const text = data.getData("text/plain") || htmlText(data.getData("text/html"));
  return text || undefined;
}

/// A paste `from` handed on as `to` (a new event) keeps being plain.
export function carryPlainPaste(from: Event, to: Event): void {
  if (plainEvents.has(from)) plainEvents.add(to);
}

/// Whether a Paste and Match Style paste is being dispatched in `doc` now.
export function plainPasteRunning(doc: Document = document): boolean {
  return states.get(doc)?.running !== undefined;
}
