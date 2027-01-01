// Where a settings deep link or search jump lands (settingsLinks.ts): LinkLanding.tsx draws the
// line a missed link shows. Landing illuminates the target row or card with a non-blocking
// spotlight (surrounding groups and sibling rows softly dim while the target stays crisp and warm)
// and dissolves cleanly on auto-timeout, outside click, wheel scroll, or Escape.
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useEffect, useRef, useState } from "react";

/** How long the page waits for a target that draws after its reads arrive. */
export const LINK_TARGET_WAIT_MS = 4_000;
/** How long the spotlight highlight stays before fading out. */
export const LINK_HIGHLIGHT_MS = 2_600;
/** How long a landed target is held in view while the page above it is still growing. */
export const LINK_HOLD_MS = LINK_TARGET_WAIT_MS;
/** What the person does that ends the hold: the scroll is theirs from then on. */
const HOLD_RELEASES = ["wheel", "pointerdown", "keydown", "touchstart"] as const;
const NOOP = () => {};
/** Smooth fade-out window (slightly longer than --cmux-motion-large 240ms) before attributes clear. */
const SPOTLIGHT_FADE_MS = 280; // motion-allow: a timer that clears attributes after the CSS fade, not a duration anything plays

/** The element a target selector names: a card slot is `display: contents`, so its first child. */
export function linkTargetElement(root: ParentNode, selector: string): HTMLElement | null {
  const found = root.querySelector<HTMLElement>(selector);
  if (!found) return null;
  if (found.hasAttribute("data-card-slot")) return (found.firstElementChild as HTMLElement | null) ?? null;
  return found;
}

/** Highlights `target` once it draws (and scrolls to it when `scroll`); true when a required one never draws. */
export function useLinkLanding(
  target: string | null,
  required: boolean,
  scroll = required,
  landingKey?: string | number,
): boolean {
  const [absent, setAbsent] = useState(false);
  const lastTargetRef = useRef<string | null>(null);
  useEffect(() => {
    setAbsent(false);
    const sameTargetRepeat = target !== null && target === lastTargetRef.current;
    lastTargetRef.current = target;
    if (!target || typeof document === "undefined") return;
    // The category page, not the search results that stay mounted, hidden, beside it (SettingsApp).
    const root =
      document.querySelector(".content [data-category-page]") ?? document.querySelector(".content") ?? document;
    let cleared: ReturnType<typeof setTimeout> | undefined;
    let fadeOut: ReturnType<typeof setTimeout> | undefined;
    let landed: HTMLElement | null = null;
    let spotlightHost: HTMLElement | null = null;
    let dismissed = false;
    let stopHold = NOOP;
    let stopDeferredInitial = NOOP;

    const removeDismissListeners = () => {
      document.removeEventListener("pointerdown", onPointerDown, true);
      document.removeEventListener("keydown", onKeyDown, true);
      document.removeEventListener("wheel", onWheel, true);
    };

    const dismiss = () => {
      if (dismissed) return;
      dismissed = true;
      clearTimeout(cleared);
      removeDismissListeners();
      landed?.removeAttribute("data-link-target");
      if (spotlightHost) {
        spotlightHost.setAttribute("data-spotlight", "fading");
        const host = spotlightHost;
        fadeOut = setTimeout(() => {
          if (host.getAttribute("data-spotlight") === "fading") {
            host.removeAttribute("data-spotlight");
          }
        }, SPOTLIGHT_FADE_MS);
      }
    };

    const onPointerDown = (event: Event) => {
      const node = event.target as Node | null;
      if (!node || !landed) return;
      if (landed.contains(node)) return;
      // Keep the spotlight calm while interacting with a popup menu opened by the target row.
      if (node instanceof Element && node.closest(".ui-popup")) return;
      dismiss();
    };

    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") dismiss();
    };

    const onWheel = () => {
      dismiss();
    };

    // Cards above the target draw what they read after it lands (Settings > Cloud's Environment
    // Vault opens on one Loading row), and WebKit has no scroll anchoring (`overflow-anchor`), so the
    // target slid out of view: Change default size… opened Cloud without Default Machine Size on
    // screen. While the page settles the target is scrolled back each time the page's size changes,
    // until the person wheels, clicks or presses a key, or LINK_HOLD_MS passes.
    const hold = (element: HTMLElement) => {
      if (!(root instanceof Element)) return;
      const doc = root.ownerDocument;
      const block: ScrollLogicalPosition = scroll || !element.hasAttribute("data-row-key") ? "start" : "center";
      let sawVisibleSize = !isPageHidden(doc) && (root.clientWidth > 0 || root.clientHeight > 0);
      let pendingScroll = false;
      const stopResize = observeElementResize(root, () => {
        if (!element.isConnected) return;
        if (isPageHidden(doc)) {
          pendingScroll = true;
          return;
        }
        const rect = root.getBoundingClientRect();
        const hasSize = rect.width > 0 || rect.height > 0 || root.clientWidth > 0 || root.clientHeight > 0;
        if (hasSize) sawVisibleSize = true;
        else if (sawVisibleSize) return;
        pendingScroll = false;
        return () => {
          if (element.isConnected) element.scrollIntoView?.({ block });
        };
      });
      const stopVisibility = onPageVisibilityChange((hidden) => {
        if (!hidden && pendingScroll) {
          pendingScroll = false;
          if (element.isConnected) element.scrollIntoView?.({ block });
        }
      }, doc);
      const release = () => stopHold();
      const until = setTimeout(release, LINK_HOLD_MS);
      for (let i = 0; i < HOLD_RELEASES.length; i += 1) {
        document.addEventListener(HOLD_RELEASES[i]!, release, { capture: true, passive: true });
      }
      stopHold = () => {
        stopResize();
        stopVisibility();
        clearTimeout(until);
        for (let i = 0; i < HOLD_RELEASES.length; i += 1) {
          document.removeEventListener(HOLD_RELEASES[i]!, release, true);
        }
        stopHold = NOOP;
      };
    };

    const land = (): boolean => {
      const element = linkTargetElement(root, target);
      if (!element) return false;
      landed = element;
      spotlightHost = element.closest<HTMLElement>(".section");
      // A card scrolls itself to the top once its rows draw (its `reveal` prop) and a newly focused
      // SettingRow (.row[data-row-key]) centers itself via revealRow. Non-SettingRow targets (such
      // as BackgroundShelf) and repeat clicks on an already-focused row scroll here.
      const initialBlock: ScrollLogicalPosition | undefined = scroll
        ? "start"
        : element.hasAttribute("data-row-key") && (!element.classList.contains("row") || sameTargetRepeat)
          ? "center"
          : undefined;
      if (initialBlock) {
        const elementDoc = element.ownerDocument;
        if (isPageHidden(elementDoc)) {
          let done = false;
          let stop = NOOP;
          const revealNow = () => {
            if (done || isPageHidden(elementDoc)) return;
            done = true;
            stop();
            stopDeferredInitial = NOOP;
            if (element.isConnected) element.scrollIntoView?.({ block: initialBlock });
          };
          stop = onPageVisibilityChange((hidden) => {
            if (!hidden) revealNow();
          }, elementDoc);
          stopDeferredInitial = () => {
            done = true;
            stop();
            stopDeferredInitial = NOOP;
          };
          if (!isPageHidden(elementDoc)) revealNow();
        } else {
          element.scrollIntoView?.({ block: initialBlock });
        }
      }
      hold(element);
      element.setAttribute("data-link-target", "");
      spotlightHost?.setAttribute("data-spotlight", "active");
      document.addEventListener("pointerdown", onPointerDown, true);
      document.addEventListener("keydown", onKeyDown, true);
      document.addEventListener("wheel", onWheel, { capture: true, passive: true });
      cleared = setTimeout(dismiss, LINK_HIGHLIGHT_MS);
      return true;
    };

    const cleanup = () => {
      stopDeferredInitial();
      stopHold();
      clearTimeout(cleared);
      clearTimeout(fadeOut);
      removeDismissListeners();
      landed?.removeAttribute("data-link-target");
      spotlightHost?.removeAttribute("data-spotlight");
    };

    if (land()) return cleanup;
    const observer = new MutationObserver(() => {
      if (land()) {
        observer.disconnect();
        clearTimeout(giveUp);
      }
    });
    observer.observe(root, { childList: true, subtree: true });
    const giveUp = setTimeout(() => {
      observer.disconnect();
      if (required) setAbsent(true);
    }, LINK_TARGET_WAIT_MS);
    return () => {
      observer.disconnect();
      clearTimeout(giveUp);
      cleanup();
    };
  }, [target, required, scroll, landingKey]);
  return absent;
}
