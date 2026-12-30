import { useEffect, useRef, useState } from "react";
import { prefersReducedMotion } from "../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { titleKey } from "./model";
import type { ChangelogFocus } from "./store";

const DEFAULT_FOCUS_MARK_MS = 1600;

function lessMotion(): boolean {
  const gate = document.documentElement.dataset.cmuxMotion;
  return gate === "off" || gate === "reduced" || prefersReducedMotion(window);
}

/** Scrolls `focus` into view once per click (its `n`), when `ready`: the first row titled
    `entry` (centered), else the first `area` section (the newest day's, at the top), and marks
    it with `data-focus` for `focusMarkMs`. Defers scroll/mark while the page is hidden and
    replays once when visible. */
export function useFocusScroll(
  focus: ChangelogFocus | undefined,
  ready: boolean,
  listed: boolean,
  pinned: readonly number[],
  focusMarkMs = DEFAULT_FOCUS_MARK_MS,
) {
  const main = useRef<HTMLElement>(null);
  const handled = useRef<string>(undefined);
  const mark = useRef<{ el: HTMLElement; timer: ReturnType<typeof setTimeout> }>(undefined);
  const [, setVisibleTick] = useState(0);
  const key = focus ? `${focus.area ?? ""}\n${focus.entry ?? ""}\n${focus.n ?? ""}` : undefined;
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- intentionally runs each render until focus is handled.
  useEffect(() => {
    const root = main.current;
    if (!focus || !key || !ready || !root || handled.current === key) return;
    const entry = focus.entry ? titleKey(focus.entry) : undefined;
    let row: HTMLElement | undefined;
    if (entry) {
      const candidates = root.querySelectorAll<HTMLElement>(".cls-row[data-entry]");
      for (let i = 0; i < candidates.length; i += 1) {
        const el = candidates[i]!;
        if (el.dataset.entry === entry) {
          row = el;
          break;
        }
      }
    }
    let area: HTMLElement | undefined;
    if (!row && focus.area) {
      const areas = root.querySelectorAll<HTMLElement>(".cls-area[data-area]");
      for (let i = 0; i < areas.length; i += 1) {
        const el = areas[i]!;
        if (el.dataset.area === focus.area) {
          area = el;
          break;
        }
      }
    }
    const target = row ?? area;
    // The days are drawn a render after the list mounts, the focused change's day a render after it
    // is found: until then the focus waits (a change no day lists falls back to its area's section).
    if (!row) {
      if (listed) return;
      for (let i = 0; i < pinned.length; i += 1) {
        if (!root.querySelector(`.cls-day[data-index="${pinned[i]!}"]`)) return;
      }
    }
    if (isPageHidden(root.ownerDocument)) {
      const stop = onPageVisibilityChange((hidden) => {
        if (!hidden) {
          stop();
          setVisibleTick((tick) => tick + 1);
        }
      }, root.ownerDocument);
      if (!isPageHidden(root.ownerDocument)) {
        stop();
        setVisibleTick((tick) => tick + 1);
      }
      return stop;
    }
    handled.current = key;
    if (!target) return;
    target.scrollIntoView?.({ block: row ? "center" : "start", behavior: lessMotion() ? "auto" : "smooth" });
    if (mark.current) {
      clearTimeout(mark.current.timer);
      mark.current.el.removeAttribute("data-focus");
    }
    target.setAttribute("data-focus", "");
    const timer = setTimeout(() => {
      target.removeAttribute("data-focus");
      mark.current = undefined;
    }, focusMarkMs);
    mark.current = { el: target, timer };
    // Each render until it is handled: the focused day mounts a render after it is found.
  });
  useEffect(() => () => clearTimeout(mark.current?.timer), []);
  return main;
}
