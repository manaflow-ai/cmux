// Find in Chat's bar (chatFind.ts): the shared find pill (ui/FindPill.tsx, the web twin of the
// native one) with the query, where the reader is among the matches, and the steps. Enter and
// Cmd-G go to the next match, Shift-Enter and Shift-Cmd-G to the previous one, Escape closes.
import { observeElementResize, observeElementsResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useEffect, useLayoutEffect, useRef } from "react";
import { FindPill, type FindPillIconRole } from "../../../ui/FindPill";
import { findGlass } from "../../../ui/findGlass.experiment";
import { useExperimentArm } from "../../../experiments/useExperimentArm";
import { setPopupInsetTop } from "../../../ui/popupInset";
import { Icon } from "../icons/Icon";
import { useT } from "../i18n";
import { FIND_HIDE_EVENT, FIND_OPEN_EVENT, type FindBarState } from "./chatFind";

/** The native pill's icons (FindPillIcons in the browser and terminal). */
const ICONS: Record<FindPillIconRole, string> = {
  search: "browser.omnibox.search",
  previous: "browser.find.previous",
  next: "browser.find.next",
  close: "action.close",
};

/** The room kept between the bar and a popup that flips below it. */
const POPUP_CLEARANCE = 4;

/** `label` names the field (its placeholder too); Find in Chat by default. */
export function ChatFindBar({ find, label }: { find: FindBarState; label?: string }) {
  const t = useT();
  // The App's transient glass under the pill (experiments.findGlass, off by default: the page's glass).
  const hostGlass = useExperimentArm(findGlass) === "host";
  const field = useRef<HTMLInputElement>(null);
  const bar = useRef<HTMLDivElement>(null);
  // The bar is the top layer of its pane: while it shows, tooltips and hover cards keep below it,
  // flipping under their row instead of covering it (ui/popupInset.ts; Leo 2026-11-07: "we don't want
  // it to be coverable by other sorts of things. Like, for example, these hover previews").
  useLayoutEffect(() => {
    const node = bar.current;
    if (!node) return;
    const view = node.ownerDocument.defaultView;
    let resizeFrame = 0;
    let lastInset = -1;
    const preparePlace = (): (() => void) | undefined => {
      const rect = node.getBoundingClientRect();
      if (rect.height <= 0) return;
      const next = rect.bottom + POPUP_CLEARANCE;
      if (next === lastInset) return;
      return () => {
        lastInset = next;
        setPopupInsetTop(next, "findBar");
      };
    };
    const place = () => {
      resizeFrame = 0;
      preparePlace()?.();
    };
    const schedulePlace = () => {
      if (resizeFrame) return;
      if (view?.requestAnimationFrame) resizeFrame = view.requestAnimationFrame(place);
      else place();
    };
    place();
    const stopResize = observeElementResize(node, () => {
      if (resizeFrame && view?.cancelAnimationFrame) {
        view.cancelAnimationFrame(resizeFrame);
        resizeFrame = 0;
      }
      return preparePlace();
    });
    view?.addEventListener("resize", schedulePlace, { passive: true });
    return () => {
      if (resizeFrame && view?.cancelAnimationFrame) view.cancelAnimationFrame(resizeFrame);
      stopResize();
      view?.removeEventListener("resize", schedulePlace);
      setPopupInsetTop(0, "findBar");
    };
  }, []);
  // Opening, it tells the pane, so a Session Info with no room for the bar beside it steps aside; the
  // pane closes it when the person opens Session Info over it there.
  const { hide } = find;
  useEffect(() => {
    const shell = field.current?.closest(".acpmux-shell");
    shell?.dispatchEvent(new (shell.ownerDocument.defaultView?.Event ?? Event)(FIND_OPEN_EVENT));
  }, []);
  useEffect(() => {
    const shell = field.current?.closest(".acpmux-shell");
    shell?.addEventListener(FIND_HIDE_EVENT, hide);
    return () => shell?.removeEventListener(FIND_HIDE_EVENT, hide);
  }, [hide]);
  // The transcript keeps its top fade while the bar is open, with full ink over the bar's box
  // (conversation.css: --acpmux-find-x, --acpmux-find-y and --acpmux-find-width on the scroller),
  // measured before paint and again when the bar narrows, the pane resizes, or Session Info moves it
  // (its reach is a style on the shell, SessionInfo.tsx SESSION_INFO_CLEAR).
  useLayoutEffect(() => {
    const node = bar.current;
    const scroller = node?.closest<HTMLElement>(".acpmux-scroll");
    if (!node || !scroller) return;
    scroller.setAttribute("data-has-find", "");
    let lastX = "";
    let lastY = "";
    let lastW = "";
    const doc = node.ownerDocument;
    let frame = 0;
    let pending = false;
    const prepareMeasure = (): (() => void) | undefined => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const box = node.getBoundingClientRect();
      const view = scroller.getBoundingClientRect();
      if (box.width <= 0 || view.width <= 0) return;
      const x = `${box.left - view.left}px`;
      const y = `${box.top - view.top}px`;
      const w = `${box.width}px`;
      if (x === lastX && y === lastY && w === lastW) return;
      return () => {
        if (x !== lastX) {
          lastX = x;
          scroller.style.setProperty("--acpmux-find-x", x);
        }
        if (y !== lastY) {
          lastY = y;
          scroller.style.setProperty("--acpmux-find-y", y);
        }
        if (w !== lastW) {
          lastW = w;
          scroller.style.setProperty("--acpmux-find-width", w);
        }
      };
    };
    const scheduleMeasure = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (frame) return;
      frame = requestAnimationFrame(() => {
        frame = 0;
        prepareMeasure()?.();
      });
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
          pending = true;
        }
      } else if (pending) {
        pending = false;
        prepareMeasure()?.();
      }
    }, doc);
    prepareMeasure()?.();
    const stopResize = observeElementsResize([node, scroller], () => {
      if (frame) {
        cancelAnimationFrame(frame);
        frame = 0;
      }
      return prepareMeasure();
    });
    const shell = scroller.closest(".acpmux-shell");
    const moved = typeof MutationObserver === "function" ? new MutationObserver(scheduleMeasure) : undefined;
    if (shell) moved?.observe(shell, { attributes: true, attributeFilter: ["style"] });
    return () => {
      stopVisibility();
      if (frame) cancelAnimationFrame(frame);
      stopResize();
      moved?.disconnect();
      scroller.style.removeProperty("--acpmux-find-x");
      scroller.style.removeProperty("--acpmux-find-y");
      scroller.style.removeProperty("--acpmux-find-width");
      scroller.removeAttribute("data-has-find");
    };
  }, []);
  useLayoutEffect(() => {
    const input = field.current;
    if (!input) return;
    const doc = input.ownerDocument;
    const focusAndSelect = () => {
      if (isPageHidden(doc)) return false;
      input.focus();
      input.select();
      return true;
    };
    if (focusAndSelect()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!active || hidden) return;
      stop();
      stop = () => {};
      focusAndSelect();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  }, [find.focusRequest]);
  const count = find.matches.length;
  const status =
    !find.query || (find.pending && !count)
      ? ""
      : count
        ? t("find.count", { current: find.active + 1, total: count })
        : t("find.noResults");
  return (
    <div className="acpmux-find">
      <div className="acpmux-find__bar" ref={bar}>
        <FindPill
          query={find.query}
          onQueryChange={find.setQuery}
          status={status}
          noMatches={Boolean(find.query) && !find.pending && !count}
          canStep={count > 0}
          onNext={find.next}
          onPrevious={find.previous}
          onClose={find.hide}
          inputRef={field}
          hostGlass={hostGlass}
          labels={{
            placeholder: label ?? t("find.placeholder"),
            previous: t("find.previous"),
            next: t("find.next"),
            close: t("find.close"),
          }}
          icon={(role) => <Icon name={ICONS[role]} size={14} />}
        />
      </div>
    </div>
  );
}
