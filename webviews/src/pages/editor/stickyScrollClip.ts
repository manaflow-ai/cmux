import { createSharedResizeObserver } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
// Clips Monaco's scrolling code (`.lines-content`) and gutter (`.margin`) directly below the
// active `.sticky-widget` header instead of painting an opaque slab behind `.sticky-widget`.
// That keeps the editor's glass/wallpaper backdrop seamless through the sticky header while
// guaranteeing scrolling lines underneath never bleed through and double-print on pinned scopes.
//
// Pass `editor.getContainerDomNode()` (or a `.monaco-editor` node): Monaco does not create its
// `.monaco-editor` / `.overflow-guard` View DOM until `setModel(...)` runs (and recreates it on
// model switches), and scrolls `.margin` and `.lines-content` by writing inline
// `style.top = "-<adjustedScrollTop>px"` inside `View._renderNow()` (on rAF). Watching `style`
// mutations fires as a microtask in the same frame before paint, reads only inline `style.top`
// (zero layout reflow), and disconnects the scroll observer whenever `stickyHeight === 0`.

const NOOP = () => {};
const STYLE_OBSERVE: MutationObserverInit = { attributes: true, attributeFilter: ["style"] };
const STICKY_OBSERVE: MutationObserverInit = { attributes: true, attributeFilter: ["style", "class"] };
const CHILD_LIST_OBSERVE: MutationObserverInit = { childList: true };

function parsePx(value: string): number {
  const parsed = Number.parseFloat(value);
  return Number.isFinite(parsed) ? parsed : 0;
}

/**
 * Computes the `clip-path` top inset in an element's own coordinate box so viewport pixels
 * `[0, stickyHeightPx)` are hidden while `[stickyHeightPx, ∞)` remain visible.
 */
export function stickyClipInsetTop(elementTopPx: number, stickyHeightPx: number): number {
  if (!(stickyHeightPx > 0)) return 0;
  return Math.max(0, -elementTopPx + stickyHeightPx);
}

/**
 * Installs seamless sticky-scroll backing clipping on a Monaco container (`editor.getContainerDomNode()`)
 * or `.monaco-editor` root element. Handles lazy view creation (`model: null` -> `setModel`) and
 * model swaps cleanly. Returns a cleanup function that disconnects all observers and clears inline
 * clip styles.
 */
export function installStickyScrollClip(hostDom: HTMLElement | null): () => void {
  if (!hostDom) return NOOP;

  const doc = hostDom.ownerDocument;
  let editorEl: HTMLElement | null = null;
  let margin: HTMLElement | null = null;
  let linesContent: HTMLElement | null = null;
  let overlayWidgets: HTMLElement | null = null;
  let stickyWidget: HTMLElement | null = null;
  let stickyHeight = 0;
  let scrollObserved = false;
  let lastMarginClip = "";
  let lastLinesClip = "";
  let pendingBind = false;
  let pendingSync = false;
  let pendingScrollClip = false;

  const applyClipTo = (el: HTMLElement | null, last: string): string => {
    if (!el) return "";
    if (stickyHeight <= 0) {
      if (last !== "") el.style.clipPath = "";
      return "";
    }
    const insetTop = stickyClipInsetTop(parsePx(el.style.top), stickyHeight);
    const next = `inset(${insetTop}px 0 0 0)`;
    if (next !== last) el.style.clipPath = next;
    return next;
  };

  const applyClips = () => {
    lastMarginClip = applyClipTo(margin, lastMarginClip);
    lastLinesClip = applyClipTo(linesContent, lastLinesClip);
  };

  const scrollObserver =
    typeof MutationObserver === "function"
      ? new MutationObserver(() => {
          if (stickyHeight <= 0) return;
          if (isPageHidden(doc)) {
            pendingScrollClip = true;
            return;
          }
          applyClips();
        })
      : null;

  const setScrollObserved = (active: boolean) => {
    if (!scrollObserver) return;
    if (!active) {
      if (scrollObserved) {
        scrollObserver.disconnect();
        scrollObserved = false;
      }
      return;
    }
    if (scrollObserved) return;
    scrollObserved = true;
    if (margin) scrollObserver.observe(margin, STYLE_OBSERVE);
    if (linesContent) scrollObserver.observe(linesContent, STYLE_OBSERVE);
  };

  const measureStickyHeight = (fromObserver = false): number | undefined => {
    if (!stickyWidget || !stickyWidget.isConnected || stickyWidget.style.display === "none") return 0;
    const styleHeight = parsePx(stickyWidget.style.height);
    if (styleHeight <= 0) return 0;
    const rectHeight = stickyWidget.getBoundingClientRect().height;
    // Ignore hidden-tab 0x0 collapse so --cmux-sticky-height does not flash to 0px across tab switches.
    if (fromObserver && rectHeight <= 0 && hostDom.clientWidth <= 0 && hostDom.clientHeight <= 0 && stickyHeight > 0) {
      return undefined;
    }
    return rectHeight > 0 ? Math.ceil(rectHeight) : styleHeight;
  };

  const applyStickyHeight = (nextHeight: number | undefined) => {
    if (nextHeight === undefined) return;
    if (nextHeight !== stickyHeight) {
      stickyHeight = nextHeight;
      editorEl?.style.setProperty("--cmux-sticky-height", `${stickyHeight}px`);
      setScrollObserved(stickyHeight > 0 && !isPageHidden(doc));
    }
    applyClips();
  };

  const syncStickyHeight = () => {
    applyStickyHeight(measureStickyHeight(false));
  };

  const onStickyChange = () => {
    if (isPageHidden(doc)) {
      pendingSync = true;
      return;
    }
    syncStickyHeight();
  };

  const onStickyResize = (): (() => void) | undefined => {
    if (isPageHidden(doc)) {
      pendingSync = true;
      return undefined;
    }
    const nextHeight = measureStickyHeight(true);
    if (nextHeight === undefined) return undefined;
    return () => applyStickyHeight(nextHeight);
  };

  const stickyStyleObserver = typeof MutationObserver === "function" ? new MutationObserver(onStickyChange) : null;
  const stickyResizeObserver = createSharedResizeObserver(onStickyResize);

  const bindStickyWidget = () => {
    const found =
      overlayWidgets?.querySelector<HTMLElement>(":scope > .sticky-widget") ??
      editorEl?.querySelector<HTMLElement>(".sticky-widget") ??
      null;
    if (found === stickyWidget) {
      syncStickyHeight();
      return;
    }
    stickyStyleObserver?.disconnect();
    stickyResizeObserver?.disconnect();
    stickyWidget = found;
    if (stickyWidget) {
      stickyStyleObserver?.observe(stickyWidget, STICKY_OBSERVE);
      stickyResizeObserver?.observe(stickyWidget);
    }
    syncStickyHeight();
  };

  const onOverlayChange = () => {
    if (isPageHidden(doc)) {
      pendingBind = true;
      return;
    }
    bindStickyWidget();
  };

  const onViewChange = () => {
    if (isPageHidden(doc)) {
      pendingBind = true;
      return;
    }
    bindView();
  };

  const overlayObserver = typeof MutationObserver === "function" ? new MutationObserver(onOverlayChange) : null;
  const editorObserver = typeof MutationObserver === "function" ? new MutationObserver(onViewChange) : null;

  const resolveEditorEl = (): HTMLElement | null =>
    hostDom.classList.contains("monaco-editor")
      ? hostDom
      : hostDom.querySelector<HTMLElement>(":scope > .monaco-editor");

  const bindView = () => {
    const nextEditor = resolveEditorEl();
    const nextMargin = nextEditor?.querySelector<HTMLElement>(":scope > .overflow-guard > .margin") ?? null;
    const nextLines =
      nextEditor?.querySelector<HTMLElement>(
        ":scope > .overflow-guard > .monaco-scrollable-element > .lines-content",
      ) ?? null;
    const nextOverlay = nextEditor?.querySelector<HTMLElement>(":scope > .overflow-guard > .overlayWidgets") ?? null;
    if (
      nextEditor === editorEl &&
      nextMargin === margin &&
      nextLines === linesContent &&
      nextOverlay === overlayWidgets
    ) {
      bindStickyWidget();
      if (stickyHeight > 0 && !isPageHidden(doc)) setScrollObserved(true);
      return;
    }
    setScrollObserved(false);
    overlayObserver?.disconnect();
    stickyStyleObserver?.disconnect();
    stickyResizeObserver?.disconnect();
    if (nextEditor !== editorEl) {
      editorObserver?.disconnect();
      editorEl?.style.removeProperty("--cmux-sticky-height");
    }
    if (margin && lastMarginClip !== "") margin.style.clipPath = "";
    if (linesContent && lastLinesClip !== "") linesContent.style.clipPath = "";
    lastMarginClip = "";
    lastLinesClip = "";
    stickyWidget = null;
    stickyHeight = 0;
    editorEl = nextEditor;
    margin = nextMargin;
    linesContent = nextLines;
    overlayWidgets = nextOverlay;
    if (editorEl) {
      editorEl.style.setProperty("--cmux-sticky-height", "0px");
      if (editorEl !== hostDom) editorObserver?.observe(editorEl, CHILD_LIST_OBSERVE);
    }
    if (overlayObserver && overlayWidgets) {
      overlayObserver.observe(overlayWidgets, CHILD_LIST_OBSERVE);
    }
    bindStickyWidget();
    if (stickyHeight > 0 && !isPageHidden(doc)) setScrollObserved(true);
  };

  const hostObserver = typeof MutationObserver === "function" ? new MutationObserver(onViewChange) : null;
  hostObserver?.observe(hostDom, CHILD_LIST_OBSERVE);

  const stopVisibility =
    doc && typeof doc.addEventListener === "function"
      ? onPageVisibilityChange((hidden) => {
          if (hidden) {
            if (scrollObserved) {
              setScrollObserved(false);
              pendingScrollClip = true;
            }
            return;
          }
          if (pendingBind) {
            pendingBind = false;
            pendingSync = false;
            pendingScrollClip = false;
            bindView();
          } else if (pendingSync) {
            pendingSync = false;
            pendingScrollClip = false;
            syncStickyHeight();
            if (stickyHeight > 0) setScrollObserved(true);
          } else if (pendingScrollClip) {
            pendingScrollClip = false;
            if (stickyHeight > 0) {
              setScrollObserved(true);
              applyClips();
            }
          }
        }, doc)
      : NOOP;

  if (isPageHidden(doc)) {
    pendingBind = true;
  } else {
    bindView();
  }

  return () => {
    stopVisibility();
    hostObserver?.disconnect();
    editorObserver?.disconnect();
    overlayObserver?.disconnect();
    stickyStyleObserver?.disconnect();
    stickyResizeObserver?.disconnect();
    scrollObserver?.disconnect();
    if (margin) margin.style.clipPath = "";
    if (linesContent) linesContent.style.clipPath = "";
    editorEl?.style.removeProperty("--cmux-sticky-height");
  };
}
