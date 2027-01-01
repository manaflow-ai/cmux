import { getMediaQuery, REDUCED_MOTION_QUERY } from "../mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../visibleInterval";
// The page's motion tokens (`--agent-motion-send`, `--agent-motion-move`, `--agent-motion-in`) as a node
// resolves them, read once and kept until something that sets them changes. A read of a custom property
// through getComputedStyle recalculates the whole page's style when it runs after a commit's writes: in a
// send's commit (the Enter's task) one such read cost 13.5 ms of a 99 ms task at 2,001 rows, and every
// later reader paid again after the next writes (cmuxterm-hq docs/findings/2026-11-23-agent-pane-send-paint.md).
//
// The tokens are constant per page and theme: the host's theme writes them inline on the root
// (agent-session/shared/theme.ts), the stylesheets in the head define the rest, and two attributes over a
// node change them for it (`data-chat-motion="minimal"`, frameBudget.ts; `data-send-entrance`, SEND-SLIM in
// composerStates.css). So a read is kept per node and name, keyed by those two attributes (read from the
// DOM, no style flush), and every kept read goes when the root's attributes, the head's sheets or the
// Reduce Motion setting change. `warmMotionTokens` reads a node's tokens at a quiet moment (an idle
// callback, after a frame), so the first send after a load or a theme change reads none either.

const MOTION_ROOT_ATTRIBUTES = [
  "style",
  "class",
  "data-agent-motion",
  "data-cmux-motion",
  "data-chat-motion",
  "data-reduced-motion",
  "data-send-pop",
  "data-send-rise",
  "data-send-entrance",
  "data-theme",
];
const NOOP = () => {};
const ROOT_ATTR_OBSERVER_OPTIONS: MutationObserverInit = {
  attributes: true,
  attributeFilter: MOTION_ROOT_ATTRIBUTES,
};
const HEAD_SHEET_OBSERVER_OPTIONS: MutationObserverInit = {
  childList: true,
  subtree: true,
  characterData: true,
  attributes: true,
};
const IDLE_REWARM_OPTIONS: IdleRequestOptions = { timeout: 500 };

function isSheetNode(node: Node | null): boolean {
  const el = node && node.nodeType === 1 ? (node as Element) : node?.parentElement;
  if (!el) return false;
  const tag = el.tagName;
  if (tag === "STYLE") return true;
  if (tag === "LINK") return (el.getAttribute("rel") ?? "").toLowerCase().includes("stylesheet");
  return false;
}

type TokenKey = {
  minimal: string;
  entrance: string;
  pop: string;
  rise: string;
  rootStyle: string;
  ownStyle: string;
};

type Kept = TokenKey & { epoch: number; value: string };

const epochs = new WeakMap<Document, { epoch: number }>();
const kept = new WeakMap<Element, Map<string, Kept>>();
const warm = new Map<Element, readonly string[]>();
let rewarm: (() => void) | undefined;
let pendingRewarmView: Window | undefined;
let stopRewarmVisibility: (() => void) | undefined;
let watchedRewarmDoc: Document | undefined;

/// The document's token epoch, watched from its first read: bumped when its root's attributes (the host's
/// inline tokens, `data-agent-motion`, a page-wide minimal motion), its head's sheets (a theme.css, a lazily
/// loaded chunk's CSS) or Reduce Motion change. Undefined where nothing can watch (no MutationObserver).
function epochOf(doc: Document): { epoch: number } | undefined {
  const known = epochs.get(doc);
  if (known) return known;
  const view = doc.defaultView;
  const Observer = (view as (Window & typeof globalThis) | null)?.MutationObserver;
  if (!view || !Observer || !doc.documentElement) return undefined;
  const state = { epoch: 0 };
  const bump = () => {
    state.epoch += 1;
    scheduleRewarm(view);
  };
  const root = doc.documentElement;
  const onMutation = (records?: MutationRecord[]) => {
    if (!records || records.length === 0) {
      bump();
      return;
    }
    for (let i = 0; i < records.length; i += 1) {
      const r = records[i]!;
      if (r.target === root || isSheetNode(r.target)) {
        bump();
        return;
      }
      const added = r.addedNodes;
      if (added && added.length > 0) {
        for (let j = 0; j < added.length; j += 1) {
          if (isSheetNode(added[j]!)) {
            bump();
            return;
          }
        }
      }
      const removed = r.removedNodes;
      if (removed && removed.length > 0) {
        for (let j = 0; j < removed.length; j += 1) {
          if (isSheetNode(removed[j]!)) {
            bump();
            return;
          }
        }
      }
    }
  };
  const observer = new Observer(onMutation);
  observer.observe(root, ROOT_ATTR_OBSERVER_OPTIONS);
  if (doc.head) observer.observe(doc.head, HEAD_SHEET_OBSERVER_OPTIONS);
  getMediaQuery(REDUCED_MOTION_QUERY, view)?.addEventListener?.("change", bump);
  epochs.set(doc, state);
  return state;
}

/// What over `node` changes its tokens without a sheet or the root changing: a chat's minimal motion and
/// its send entrance. Attribute reads only: no style or layout.
/// The root's inline style is in it too: the host's theme writes the tokens there, and a read in the same
/// task as that write (before the observer's callback) must see them.
function docHidden(doc: Document | null | undefined): boolean {
  return isPageHidden(doc);
}

function attrOf(el: Element | null, name: string): string {
  return el && typeof el.getAttribute === "function" ? (el.getAttribute(name) ?? "") : "";
}

const scratchKey: TokenKey = {
  minimal: "",
  entrance: "",
  pop: "",
  rise: "",
  rootStyle: "",
  ownStyle: "",
};

function readKeyInto(node: Element, doc: Document, out: TokenKey): void {
  const root = doc.documentElement;
  if (node === root && typeof node.getAttribute === "function") {
    out.minimal = node.getAttribute("data-chat-motion") === "minimal" ? "1" : "";
    out.entrance = node.getAttribute("data-send-entrance") ?? "";
    out.pop = node.getAttribute("data-send-pop") ?? "";
    out.rise = node.getAttribute("data-send-rise") ?? "";
    out.rootStyle = node.getAttribute("style") ?? "";
    out.ownStyle = "";
    return;
  }
  if (typeof node.getAttribute === "function" && "parentElement" in node) {
    let minimal = "";
    let entrance: string | null = null;
    let pop: string | null = null;
    let rise: string | null = null;
    let cur: Element | null = node;
    while (cur) {
      if (!minimal && cur.getAttribute("data-chat-motion") === "minimal") minimal = "1";
      if (entrance === null) {
        const v = cur.getAttribute("data-send-entrance");
        if (v !== null) entrance = v;
      }
      if (pop === null) {
        const v = cur.getAttribute("data-send-pop");
        if (v !== null) pop = v;
      }
      if (rise === null) {
        const v = cur.getAttribute("data-send-rise");
        if (v !== null) rise = v;
      }
      if (minimal && entrance !== null && pop !== null && rise !== null) break;
      cur = cur.parentElement;
    }
    out.minimal = minimal;
    out.entrance = entrance ?? "";
    out.pop = pop ?? "";
    out.rise = rise ?? "";
    out.rootStyle = attrOf(root, "style");
    out.ownStyle = node !== root ? (node.getAttribute("style") ?? "") : "";
    return;
  }
  out.minimal = node.closest('[data-chat-motion="minimal"]') ? "1" : "";
  out.entrance = attrOf(node.closest("[data-send-entrance]"), "data-send-entrance");
  out.pop = attrOf(node.closest("[data-send-pop]"), "data-send-pop");
  out.rise = attrOf(node.closest("[data-send-rise]"), "data-send-rise");
  out.rootStyle = attrOf(root, "style");
  out.ownStyle = node !== root ? attrOf(node, "style") : "";
}

function sameKey(known: Kept, key: TokenKey): boolean {
  return (
    known.minimal === key.minimal &&
    known.entrance === key.entrance &&
    known.pop === key.pop &&
    known.rise === key.rise &&
    known.rootStyle === key.rootStyle &&
    known.ownStyle === key.ownStyle
  );
}

/// The computed value of the custom property `name` on `node` (trimmed), read through getComputedStyle only
/// the first time for this node, name and key since the page's tokens last changed.
/// `doc` is the node's document (given by a caller that has it: the root, whose `ownerDocument` is the
/// document itself in a browser but not in every test's stand-in).
export function motionToken(
  node: Element,
  name: string,
  doc: Document | null | undefined = node.ownerDocument,
): string {
  // A stand-in node that cannot be watched or keyed (no document, no `closest`) reads every time.
  const state = doc && typeof node.closest === "function" ? epochOf(doc) : undefined;
  if (!state) return doc?.defaultView?.getComputedStyle(node).getPropertyValue(name).trim() ?? "";
  readKeyInto(node, doc!, scratchKey);
  let names = kept.get(node);
  const known = names?.get(name);
  if (known && known.epoch === state.epoch && sameKey(known, scratchKey)) return known.value;
  const value = doc?.defaultView?.getComputedStyle(node).getPropertyValue(name).trim() ?? "";
  if (!names) kept.set(node, (names = new Map()));
  names.set(name, {
    epoch: state.epoch,
    minimal: scratchKey.minimal,
    entrance: scratchKey.entrance,
    pop: scratchKey.pop,
    rise: scratchKey.rise,
    rootStyle: scratchKey.rootStyle,
    ownStyle: scratchKey.ownStyle,
    value,
  });
  return value;
}

/// Reads multiple custom properties on `node` with at most one `getComputedStyle(node)` call
/// across all cache-missed names, caching each result under the same epoch/key as `motionToken`.
export function motionTokens(
  node: Element,
  tokenNames: readonly string[],
  doc: Document | null | undefined = node.ownerDocument,
): string[] {
  if (tokenNames.length === 0) return [];
  const state = doc && typeof node.closest === "function" ? epochOf(doc) : undefined;
  if (!state) {
    const style = doc?.defaultView?.getComputedStyle(node);
    const out: string[] = [];
    for (let i = 0; i < tokenNames.length; i += 1) out.push(style?.getPropertyValue(tokenNames[i]!).trim() ?? "");
    return out;
  }
  readKeyInto(node, doc!, scratchKey);
  let names = kept.get(node);
  const out: string[] = [];
  let style: CSSStyleDeclaration | null | undefined;
  for (let i = 0; i < tokenNames.length; i += 1) {
    const name = tokenNames[i]!;
    const known = names?.get(name);
    if (known && known.epoch === state.epoch && sameKey(known, scratchKey)) {
      out.push(known.value);
      continue;
    }
    if (style === undefined) style = doc?.defaultView?.getComputedStyle(node) ?? null;
    const value = style?.getPropertyValue(name).trim() ?? "";
    if (!names) kept.set(node, (names = new Map()));
    names.set(name, {
      epoch: state.epoch,
      minimal: scratchKey.minimal,
      entrance: scratchKey.entrance,
      pop: scratchKey.pop,
      rise: scratchKey.rise,
      rootStyle: scratchKey.rootStyle,
      ownStyle: scratchKey.ownStyle,
      value,
    });
    out.push(value);
  }
  return out;
}

function teardownRewarmSchedule(): void {
  rewarm?.();
  rewarm = undefined;
  pendingRewarmView = undefined;
  stopRewarmVisibility?.();
  stopRewarmVisibility = undefined;
  watchedRewarmDoc = undefined;
}

function ensureRewarmVisibility(doc: Document): void {
  if (watchedRewarmDoc === doc && stopRewarmVisibility) return;
  stopRewarmVisibility?.();
  stopRewarmVisibility = undefined;
  watchedRewarmDoc = undefined;
  if (typeof doc.addEventListener !== "function") return;
  watchedRewarmDoc = doc;
  stopRewarmVisibility = onPageVisibilityChange((hidden) => {
    if (warm.size === 0) {
      teardownRewarmSchedule();
      return;
    }
    if (hidden) {
      if (rewarm) {
        rewarm();
        rewarm = undefined;
        pendingRewarmView = doc.defaultView ?? undefined;
      }
    } else if (pendingRewarmView) {
      const resumeView = pendingRewarmView;
      pendingRewarmView = undefined;
      scheduleRewarm(resumeView);
    }
  }, doc);
}

function warmNow(): void {
  for (const [node, names] of warm) {
    if (!node.isConnected) warm.delete(node);
    else if (!docHidden(node.ownerDocument)) motionTokens(node, names, node.ownerDocument);
  }
  if (warm.size === 0) teardownRewarmSchedule();
}

/// Reads the kept nodes' tokens again in an idle moment after the page's tokens changed.
function scheduleRewarm(view: Window): void {
  if (warm.size === 0) return;
  const doc = view.document;
  if (doc) ensureRewarmVisibility(doc);
  if (docHidden(doc)) {
    if (rewarm) {
      rewarm();
      rewarm = undefined;
    }
    pendingRewarmView = view;
    return;
  }
  if (rewarm) return;
  pendingRewarmView = undefined;
  const done = () => {
    rewarm = undefined;
    warmNow();
  };
  if (typeof view.requestIdleCallback === "function") {
    const id = view.requestIdleCallback(done, IDLE_REWARM_OPTIONS);
    rewarm = () => view.cancelIdleCallback(id);
  } else {
    const id = view.setTimeout(done, 50);
    rewarm = () => view.clearTimeout(id);
  }
}

/// Keeps `node`'s `names` read ahead of the moment that needs them (a send's commit): now, in an idle
/// moment, and again after each change of the page's tokens. Returns the call that stops it.
export function warmMotionTokens(node: Element, names: readonly string[]): () => void {
  const doc = node.ownerDocument;
  const view = doc?.defaultView;
  if (!view) return NOOP;
  warm.set(node, names);
  epochOf(doc);
  scheduleRewarm(view);
  return () => {
    if (warm.get(node) === names) warm.delete(node);
    if (warm.size === 0) teardownRewarmSchedule();
  };
}
