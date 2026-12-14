// What a chat's page last showed, as markup, drawn in the next document's first frame before the
// bundle runs (Leo, 2026-11-07: "we need to make these after-restart things load a lot faster";
// "is there a paradigm here where we can think of it like we are, in effect, operating a kind of
// website"). The page writes it (capture.ts, writer.ts), the host keeps one per chat on disk
// (`chat.snapshot.put` / `chat.snapshot.get`, AgentPaneChatSnapshots.swift) and serves it to the
// next document as `__snapshot/chat.js`, and the page's first classic script paints it (boot.ts)
// in a shadow root over the live page, which takes over in one frame once it drew the chat
// (live.ts). Shared by the boot script and the bundle, so it imports nothing.

/// The shape's version: a snapshot of another version is never drawn.
export const SNAPSHOT_VERSION = 1;
/// The most markup one snapshot carries, in UTF-16 units (`String.length`). The visible window only:
/// the shell and the transcript rows in view, so this does not grow with the transcript.
export const SNAPSHOT_MAX_CHARS = 256 * 1024;
/// The global the host's `__snapshot/chat.js` sets: the stored snapshot, or null.
export const SNAPSHOT_GLOBAL = "__cmuxChatSnapshot";
/// The global the host's `__snapshot/chat.js` sets: the key of the theme the page gets now (the
/// host's `theme` event `key`, AgentPageEvent.swift).
export const SNAPSHOT_THEME_GLOBAL = "__cmuxChatSnapshotTheme";
/** The pane theme values the host gives the page now (AgentPaneChatSnapshots.swift `agentThemeGlobal`):
 * a copy drawn under another theme takes their `--agent-*` colors, which the page itself sets only after
 * its handshake. */
export const SNAPSHOT_AGENT_THEME_GLOBAL = "__cmuxChatSnapshotAgentTheme";
/// The global the boot script sets when it drew nothing: why (live.ts `chatSnapshotReport`).
export const SNAPSHOT_MISS_GLOBAL = "__cmuxChatSnapshotMiss";
/// The global the boot script sets once it drew one: when, in `performance.now()` time.
export const SNAPSHOT_SHOWN_GLOBAL = "__cmuxChatSnapshotShown";
/// The function the boot script defines and the host's `__snapshot/chat.js` calls once it set the
/// globals: that script loads `async`, so the document and the bundle never wait for the host's
/// answer, and the copy draws whenever it comes, before or after the bundle starts (boot.ts).
export const SNAPSHOT_BOOT_GLOBAL = "__cmuxChatSnapshotBoot";
/// The live page's side, which the boot script reads (live.ts): `drawn` once the page drew the chat
/// itself (a copy that comes later draws nothing), and `painted`, called when a copy draws after the
/// bundle started.
export const SNAPSHOT_LIVE_GLOBAL = "__cmuxChatSnapshotLive";
export type SnapshotLive = { drawn?: boolean; painted?: () => void };
/// The element the copy is drawn in (its shadow root holds the copy).
export const SNAPSHOT_HOST_TAG = "cmux-chat-snapshot";
/// The copy's stand-ins for `<html>` and `<body>`, which a shadow tree cannot hold: the page's own
/// rules for those are rewritten to these, with the same specificity.
export const SNAPSHOT_HTML_TAG = "cmux-snapshot-html";
export const SNAPSHOT_BODY_TAG = "cmux-snapshot-body";
/// `:root` in the copy's rules (a class, as `:root` is a pseudo-class: the same specificity).
export const SNAPSHOT_ROOT_CLASS = "cmux-snapshot-root";
/// An element of the copy that was scrolled: `top,left` in CSS pixels, and `,end` when it was scrolled to
/// its end (the transcript at its latest row, `0,0,end` when it fit its window), which the copy keeps at
/// its end in a window of another height (``SNAPSHOT_HEIGHT_SLACK``), as the live page keeps its latest
/// row there.
export const SNAPSHOT_SCROLL_ATTRIBUTE = "data-cmux-snapshot-scroll";
/// The plain field drawn over the copy's prompt, which takes clicks and typing until the live prompt is
/// up (skeleton.ts); it lives in the page's light DOM, outside `#root`.
export const SNAPSHOT_SKELETON_ATTRIBUTE = "data-cmux-snapshot-skeleton";
/// On the page's root while that field holds text: the live prompt's placeholder under it hides
/// (markdownField.css), however late the live composer mounts, so the two never draw over each other
/// (https://github.com/manaflow-ai/cmux/issues/66496).
export const SNAPSHOT_TYPED_ATTRIBUTE = "data-cmux-snapshot-typed";
/// On an element the next launch's first frame will not draw (a question only this page's memory holds,
/// such as a folder-trust ask a refusal raised): the copy leaves it out (capture.ts), so the copy the
/// next launch paints shows what its live page will, not an ask that page drops at the swap (the relaunch
/// copy drew a 91 px folder-trust ask the live page did not, and every row jumped when it swapped).
export const SNAPSHOT_TRANSIENT_ATTRIBUTE = "data-cmux-snapshot-transient";
/// A shadow root's adopted sheets, by index in the snapshot's `sheets`.
export const SNAPSHOT_SHEETS_ATTRIBUTE = "data-cmux-snapshot-sheets";
/// The page's stylesheet, a `<link>` to `pane.css` beside the page (build-agent-pane-web.sh). Its
/// `data-copy` names the copy's sheet beside it: the page's rules with ``shadowSelector`` applied
/// (scripts/agent-pane/snapshotCss.mjs), a file so every chat page of the renderer shares one parse.
export const PAGE_STYLE_ID = "cmux-pane-styles";
/// On the transcript's scroller while a hidden page has let go of its rows (VirtualTranscript.tsx HIDDEN
/// RELEASE): what it draws then is not the chat, so no copy is written from it (live.ts).
export const TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE = "data-rows-released";

/// `html`, `body` and `:root` in a selector, where they are a selector and not part of a name.
const PAGE_ROOTS = /(^|[\s,(>+~])(html|body)(?![-\w])|:root(?![-\w])/g;

/// The page's selectors for the copy's shadow tree: `html` and `body` name their stand-ins, `:root`
/// the root stand-in's class, each with its own specificity, so the copy cascades as the page did.
export function shadowSelector(selector: string): string {
  return selector.replace(PAGE_ROOTS, (_match, before: string | undefined, tag: string | undefined) =>
    tag ? `${before ?? ""}${tag === "html" ? SNAPSHOT_HTML_TAG : SNAPSHOT_BODY_TAG}` : `.${SNAPSHOT_ROOT_CLASS}`,
  );
}

export type SnapshotAttributes = Record<string, string>;

/// One chat's snapshot as the page writes it and the host stores it (opaque to the host).
export type ChatSnapshot = {
  v: number;
  /// `<main id="root">` as it was drawn, rows out of view left out.
  html: string;
  /// The viewport it was drawn at, in CSS pixels: markup laid out for another size is never drawn.
  width: number;
  height: number;
  /// `<html>`'s and `<body>`'s attributes then (the theme's variables, the look's data attributes).
  root: SnapshotAttributes;
  body: SnapshotAttributes;
  /// Adopted stylesheets of shadow roots in the markup, once each.
  sheets: string[];
  /// The page's other sheets then (the person's theme.css, sheets a chunk added), in order.
  styles: string[];
  /// The key of the theme it was drawn in (the host's `theme` event `key`).
  theme: string;
  /// When it was written (`Date.now()`).
  savedAt: number;
  /// The composer's prompt then, as text (restoredDraft.ts): the markup shows it, and the live
  /// composer holds it from its first frame so it stands where the copy drew it. Absent when empty.
  /// A write with no copy (`miss`) carries it too: the host keeps and serves it alone.
  draft?: string;
  /// `on` when the host had the chat on the row store as it was written (rows/chatSource.ts
  /// `chatRowsState`): the next launch's first open asks the switch and the hold from its first
  /// attach (`rememberedOn`). Absent otherwise; the host keeps it opaque, as the rest.
  rows?: "on";
};

/// Whether `value` is a snapshot this version draws.
export function isChatSnapshot(value: unknown): value is ChatSnapshot {
  const snapshot = value as Partial<ChatSnapshot> | null | undefined;
  return (
    typeof snapshot === "object" &&
    snapshot !== null &&
    snapshot.v === SNAPSHOT_VERSION &&
    typeof snapshot.html === "string" &&
    snapshot.html.length > 0 &&
    snapshot.html.length <= SNAPSHOT_MAX_CHARS &&
    typeof snapshot.width === "number" &&
    typeof snapshot.height === "number" &&
    typeof snapshot.root === "object" &&
    snapshot.root !== null &&
    typeof snapshot.body === "object" &&
    snapshot.body !== null &&
    Array.isArray(snapshot.sheets) &&
    Array.isArray(snapshot.styles) &&
    typeof snapshot.theme === "string" &&
    snapshot.theme.length > 0
  );
}

/// An element's attributes as a record.
export function attributesOf(element: Element): SnapshotAttributes {
  const out: SnapshotAttributes = {};
  for (const attribute of Array.from(element.attributes)) out[attribute.name] = attribute.value;
  return out;
}

/// How much taller or shorter the viewport may be than the one a copy was drawn at. The copy is the
/// page's own markup under its own rules, so it lays out at the new height as the live page will
/// (the composer stays at the bottom, the transcript keeps its scroll offset); a window restored a
/// tab row shorter than it was written (28 px on the fleet's chat-open restore) drew nothing before.
/// Rows are placed for the width, so the width must match.
export const SNAPSHOT_HEIGHT_SLACK = 64;

/// The appearance (`color-scheme`, `dark` or `light`) a style attribute's text sets, "" for none.
function schemeOf(doc: Document, style: string | undefined): string {
  if (!style) return "";
  const probe = doc.createElement("div");
  probe.setAttribute("style", style);
  return probe.style.colorScheme.trim();
}

/// Whether `snapshot` was drawn in the appearance (dark or light) the host gave this document before
/// page code ran (WebTheme's document-start apply sets `color-scheme` on `<html>`): a copy of another
/// theme of the same appearance draws in this one's colors (paint.ts layers the host's variables over
/// the copy's), as the pane's saved picture is drawn whenever its appearance matches.
export function sameAppearance(snapshot: ChatSnapshot, doc: Document): boolean {
  const now = doc.documentElement.style.colorScheme.trim();
  return now !== "" && now === schemeOf(doc, snapshot.root.style);
}

/// Whether `snapshot` was written in the theme the page gets now but at another size: the copy then
/// draws the pane's chrome only (``SNAPSHOT_CHROME_ONLY_ATTRIBUTE``). The chrome is the page's own markup
/// under its own rules, so it lays out at the new size as the live page will: the composer, its hat
/// (the running tray, held messages, questions), its context ring and its mode, model and effort pills
/// sit where the live composer will draw them. Only the transcript's rows, absolutely placed for the
/// width they were written at, are left out. A restart that brought the window or the sidebar back a
/// few points off drew no copy at all before, and the composer came up bare, then grew its chrome
/// (Leo, 2026-11-22: "agent chat skeleton for composer area not good enough. doesnt include hat,
/// context, permissions, etc still. nor cached view of those things").
export function fitsChromeOnly(snapshot: ChatSnapshot, doc: Document): boolean {
  const view = doc.defaultView;
  if (!view || fitsDocument(snapshot, doc)) return false;
  return (view as unknown as Record<string, unknown>)[SNAPSHOT_THEME_GLOBAL] === snapshot.theme;
}

/// Set on the copy's `<body>` stand-in when it draws the chrome only (``fitsChromeOnly``).
export const SNAPSHOT_CHROME_ONLY_ATTRIBUTE = "data-cmux-snapshot-chrome-only";
/// The rule a chrome-only copy adds: the transcript's rows, placed for another width, draw nothing; the
/// transcript's own box, the header and the bottom stack draw as written.
export const CHROME_ONLY_RULE = `[${SNAPSHOT_CHROME_ONLY_ATTRIBUTE}] .acpmux-row{visibility:hidden!important}`;

/// Whether `snapshot` was drawn for the document as it is now: the same width and a height within
/// ``SNAPSHOT_HEIGHT_SLACK``, and the theme the host gives the page now (its key, which the host's
/// `__snapshot/chat.js` set) or another theme of the same appearance. The key digests every value of
/// the theme, so nearly every update changes it (a token added or tuned): a copy was refused on the
/// first launch after an update, and a chat with no saved picture (a see-through page) showed its
/// loading state until the bundle ran (Leo, 2026-11-14: "terminal is instantly shown, then browser,
/// and then the agent chat after a bit"). Rows laid out for another width would draw at the wrong
/// places.
export function fitsDocument(snapshot: ChatSnapshot, doc: Document): boolean {
  return misfit(snapshot, doc) === undefined;
}

/// Why `snapshot` does not fit `doc` (``fitsDocument``), or undefined when it does.
export function misfit(snapshot: ChatSnapshot, doc: Document): string | undefined {
  const view = doc.defaultView;
  if (!view) return "no-window";
  const size = `${Math.round(view.innerWidth)}x${Math.round(view.innerHeight)}`;
  const drawn = `${Math.round(snapshot.width)}x${Math.round(snapshot.height)}`;
  const widthFits = Math.round(view.innerWidth) === Math.round(snapshot.width);
  const heightFits = Math.abs(view.innerHeight - snapshot.height) <= SNAPSHOT_HEIGHT_SLACK;
  // l10n-allow: a diagnostic code for the page's debug record (layoutWatch.ts), never shown in the pane.
  if (!widthFits || !heightFits) return `size ${size}, drawn at ${drawn}`;
  if (
    (view as unknown as Record<string, unknown>)[SNAPSHOT_THEME_GLOBAL] !== snapshot.theme &&
    !sameAppearance(snapshot, doc)
  )
    return "theme";
  return undefined;
}

/// The chat's load phase, on `<html>` as `data-chat-load`: "loading" while the saved copy shows (its
/// history drawn, the live page not yet up), "loaded" once the live page took over with the same history.
/// Leo, 2026-12-14: "you need to be able to set up loading/loaded states with history".
export const CHAT_LOAD_ATTRIBUTE = "data-chat-load";
export const CHAT_LOAD_CUE_ATTRIBUTE = "data-chat-load-cue";
export const CHAT_LOAD_CUE_CLASS = "acpmux-chat-load-cue";
export type ChatLoadPhase = "loading" | "loaded";

/// Adds the saved-history cue below the last copied transcript row. Its absolute position keeps the
/// spacer's scroll extent unchanged while the live page is still drawing underneath the copy.
export function appendChatLoadCue(root: ParentNode): HTMLElement | null {
  const spacer = root.querySelector<HTMLElement>(".acpmux-spacer");
  const thread = root.querySelector<HTMLElement>(".acpmux-thread");
  if (!spacer || !thread) return null;
  let last: HTMLElement | undefined;
  for (let index = thread.children.length - 1; index >= 0; index -= 1) {
    const child = thread.children[index];
    if (child.nodeType === 1 && (child as Element).matches(".acpmux-row[data-row-id]")) {
      last = child as HTMLElement;
      break;
    }
  }
  if (!last) return null;
  const cue = spacer.ownerDocument.createElement("div");
  cue.className = CHAT_LOAD_CUE_CLASS;
  cue.setAttribute(CHAT_LOAD_CUE_ATTRIBUTE, "");
  cue.setAttribute("aria-hidden", "true");
  const spacerBox = spacer.getBoundingClientRect();
  const lastBox = last.getBoundingClientRect();
  cue.style.top = `${Math.max(0, lastBox.bottom - spacerBox.top + 6)}px`;
  spacer.appendChild(cue);
  return cue;
}

/// Sets the phase on `doc`'s root and on the shadow copy's rewritten HTML root. The live root is the
/// public state, while the mirrored state lets the copied stylesheet keep its cue in sync.
export function setChatLoadPhase(doc: Document, phase: ChatLoadPhase): void {
  doc.documentElement.setAttribute(CHAT_LOAD_ATTRIBUTE, phase);
  doc
    .querySelector(SNAPSHOT_HOST_TAG)
    ?.shadowRoot?.querySelector(SNAPSHOT_HTML_TAG)
    ?.setAttribute(CHAT_LOAD_ATTRIBUTE, phase);
}

/// A capture-only query parameter (milliseconds, at most 10 000, off by default) that keeps the copy on
/// screen after the page is ready, long enough to film the loading state.
export const SNAPSHOT_LOAD_HOLD_QUERY = "cmux-chat-load-hold";
/// Marks a copy already scheduled for that hold, so it is held once.
export const SNAPSHOT_LOAD_HOLD_ATTRIBUTE = "data-cmux-chat-load-hold";
/// The same hold, set where a URL query cannot be (the pane reload takes no arguments): a page's own
/// localStorage key, in milliseconds, with the same 10 s cap and off by default.
export const SNAPSHOT_LOAD_HOLD_STORAGE_KEY = "cmux-chat-load-hold";
