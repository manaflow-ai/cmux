// Layout, anchor pinning, natural size measurement, resize grips, and scroll-fade observers for
// the open 3-column model picker popover.
// Isolated from session state and row rendering so DOM measurement stays in one dedicated hook.
import type React from "react";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { UiVirtualAnchor } from "../../../ui/Popover";
import { startPopupResize, type PopupResizeAxes } from "../../../ui/popupResizeDrag";
import { reasoningChoices } from "../composerPickerModel";
import { isDefaultChoice } from "../defaultChoice";
import type { Translate } from "../i18n";
import {
  effortColumnWidth,
  type EffortLabel,
  fitMenuHeight,
  MODEL_MENU_MIN_HEIGHT,
  MODEL_MENU_MIN_WIDTH,
  menuNameFont,
  naturalMenuWidth,
  setModelMenuHeight,
  setModelMenuWidth,
  type TuneShape,
  tuneMetrics,
  useModelMenuHeight,
  useModelMenuWidth,
} from "../modelMenuWidth";
import { CHAT_COLUMN } from "../modelPickerLayout";
import { menuSizeNames, type QuickFamily, type QuickMenu } from "../quickModelMenuModel";
import { markFades } from "./avatarUtils";

/// The rows the menu's default height has room for (fitMenuHeight): six levels and Fast.
const DEFAULT_TUNE_SHAPE: TuneShape = { rows: 6, captions: 0, fast: true };

type NaturalSize = { key: string; width: number; effort?: number; height?: number };
const NATURAL_CACHE_MAX = 16;
const naturalCache = new Map<string, NaturalSize>();

function readNaturalCache(key: string): NaturalSize | undefined {
  return naturalCache.get(key);
}

function writeNaturalCache(entry: NaturalSize) {
  if (naturalCache.size >= NATURAL_CACHE_MAX) naturalCache.clear();
  naturalCache.set(entry.key, entry);
}

/// Whether `chip` sits in a row packed to its end (justify-content flex-end), where its start moves with
/// its width.
function rowPackedToEnd(chip: HTMLElement): boolean {
  const view = chip.ownerDocument.defaultView;
  let child: HTMLElement = chip;
  for (let row = chip.parentElement; row && view; row = row.parentElement) {
    const style = view.getComputedStyle(row);
    if (style.display === "contents") continue;
    const edges =
      (Number.parseFloat(style.paddingLeft) || 0) +
      (Number.parseFloat(style.paddingRight) || 0) +
      (Number.parseFloat(style.borderLeftWidth) || 0) +
      (Number.parseFloat(style.borderRightWidth) || 0);
    const drawn = row.getBoundingClientRect().width;
    const width = Number.parseFloat(style.width);
    const box = style.boxSizing === "border-box" ? width : width + edges;
    const scale = box > 0 ? drawn / box : 1;
    if (drawn - edges * scale - child.getBoundingClientRect().width <= 1) {
      child = row;
      continue;
    }
    if (!style.display.includes("flex")) return false;
    return ["flex-end", "end", "right"].includes(style.justifyContent);
  }
  return false;
}

/// Builds a pinned Floating UI virtual anchor outside the React hook so React Compiler never sees
/// getter literals or ref reads inside `useMemo`.
function createPinnedAnchor(
  chipRef: React.RefObject<HTMLButtonElement | null>,
  triggerRef: React.RefObject<HTMLButtonElement | null>,
): UiVirtualAnchor {
  let pin: { rect: DOMRect; width: number; height: number } | undefined;
  const anchor: UiVirtualAnchor = {
    getBoundingClientRect: () => {
      const chip = chipRef.current ?? triggerRef.current;
      const view = chip?.ownerDocument.defaultView;
      const size = { width: view?.innerWidth ?? 0, height: view?.innerHeight ?? 0 };
      if (pin && pin.width === size.width && pin.height === size.height) return pin.rect;
      const rect = chip?.getBoundingClientRect() ?? new DOMRect();
      pin = rect.width > 0 ? { rect, ...size } : undefined;
      return rect;
    },
  };
  Object.defineProperty(anchor, "contextElement", {
    enumerable: true,
    get: () => chipRef.current ?? triggerRef.current ?? undefined,
  });
  return anchor;
}

export function usePickerLayout(params: {
  chipRef: React.RefObject<HTMLButtonElement | null>;
  triggerRef: React.RefObject<HTMLButtonElement | null>;
  modelsListElement: HTMLDivElement | null;
  side: "top" | "bottom";
  list: readonly QuickFamily[];
  effort: QuickMenu["effort"];
  fast: QuickMenu["fast"];
  tuneHasLevels: boolean;
  t: Translate;
}) {
  const { chipRef, triggerRef, modelsListElement, side, list, effort, fast, tuneHasLevels, t } = params;

  // The chip's edge that stays put as its name changes.
  const [align, setAlign] = useState<"start" | "end">("start");
  useLayoutEffect(() => {
    const chip = chipRef.current ?? triggerRef.current;
    if (!chip) return;
    const box = chip.getBoundingClientRect();
    const column = chip.ownerDocument.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
    const left = column?.left ?? 0;
    const right = column?.right ?? chip.ownerDocument.defaultView?.innerWidth ?? box.right;
    const endHalf = box.left + box.width / 2 > (left + right) / 2;
    setAlign(rowPackedToEnd(chip) || endHalf ? "end" : "start");
  }, [chipRef, triggerRef]);

  // The menu stays where it opened: a pick renames the chip, and a changed name never moves the menu
  // under the pointer. A resized window places it again.
  const anchor = useMemo<UiVirtualAnchor>(() => createPinnedAnchor(chipRef, triggerRef), [chipRef, triggerRef]);

  // Column fades follow scroll, size, and row changes; observers tear down on unmount.
  const fadeWatch = useRef<(() => void) | null>(null);
  const bodyRef = useCallback((body: HTMLDivElement | null) => {
    fadeWatch.current?.();
    fadeWatch.current = null;
    if (!body || typeof ResizeObserver === "undefined" || typeof MutationObserver === "undefined") return;
    const lists = [...body.querySelectorAll<HTMLElement>(".acpmux-cols-list, .acpmux-cols-tune-scroll")];
    const all = () => lists.forEach(markFades);
    const sized = new ResizeObserver(all);
    const rows = new MutationObserver(all);
    for (const element of lists) {
      sized.observe(element);
      rows.observe(element, { childList: true });
    }
    all();
    fadeWatch.current = () => {
      sized.disconnect();
      rows.disconnect();
    };
  }, []);

  const sizeHold = useRef<ResizeObserver | null>(null);
  const popupRef = useRef<HTMLElement | null>(null);
  const [popupNode, setPopupNode] = useState<HTMLElement | null>(null);
  const frameRef = useCallback((frame: HTMLDivElement | null) => {
    sizeHold.current?.disconnect();
    sizeHold.current = null;
    const popup = frame?.parentElement;
    popupRef.current = popup ?? null;
    setPopupNode(popup ?? null);
    if (!frame || !popup || typeof ResizeObserver === "undefined") return;
    let height = 0;
    const observer = new ResizeObserver(() => {
      if (frame.style.height) return;
      const box = frame.getBoundingClientRect();
      if (box.height > height) {
        height = box.height;
        frame.style.minHeight = `min(${height}px, var(--acpmux-cols-max-height), var(--available-height, var(--acpmux-cols-max-height)))`;
      }
    });
    observer.observe(frame);
    sizeHold.current = observer;
  }, []);

  const ownWidth = useModelMenuWidth();
  const ownHeight = useModelMenuHeight();
  const [natural, setNatural] = useState<NaturalSize>();
  const dragging = useRef(false);

  const widthOf = useCallback(
    (popup: HTMLElement | null | undefined) => {
      if (!popup || dragging.current) return;
      const available = "var(--available-width, calc(100vw - 24px))";
      const column = popup.ownerDocument.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
      const room = column ? `min(${Math.max(0, column.width - 10)}px, ${available})` : available;
      popup.style.minWidth = `min(${ownWidth ? `${MODEL_MENU_MIN_WIDTH}px` : "var(--acpmux-cols-min-width)"}, ${room})`;
      if (ownWidth) {
        popup.style.width = `min(${ownWidth}px, ${room})`;
        popup.style.maxWidth = room;
        return;
      }
      popup.style.width = natural ? `min(${natural.width}em, ${room})` : "";
      popup.style.maxWidth = `min(40em, ${room})`;
    },
    [ownWidth, natural],
  );

  const heightOf = useCallback(
    (popup: HTMLElement | null | undefined) => {
      const frame = popup?.querySelector<HTMLElement>(":scope > .acpmux-cols-frame");
      if (!frame || dragging.current) return;
      if (ownHeight) {
        const size = `min(${ownHeight}px, var(--available-height, ${ownHeight}px))`;
        delete frame.dataset.fitHeight;
        frame.style.minHeight = "";
        frame.style.height = size;
        frame.style.maxHeight = size;
        return;
      }
      if (natural?.height) {
        const size = `min(${natural.height}px, var(--available-height, ${natural.height}px))`;
        frame.dataset.fitHeight = String(natural.height);
        frame.style.minHeight = "";
        frame.style.height = size;
        frame.style.maxHeight = size;
        return;
      }
      delete frame.dataset.fitHeight;
      frame.style.height = "";
      frame.style.maxHeight = "";
    },
    [ownHeight, natural],
  );

  useLayoutEffect(() => {
    heightOf(popupRef.current);
  }, [heightOf, popupNode]);

  const names = useMemo(() => menuSizeNames(list), [list]);
  const [fontLoads, setFontLoads] = useState(0);
  useEffect(() => {
    const fonts = popupNode?.ownerDocument.fonts;
    if (!fonts) return;
    const loaded = () => setFontLoads((count) => count + 1);
    fonts.addEventListener("loadingdone", loaded);
    let live = true;
    if (fonts.status !== "loaded") void fonts.ready.then(() => live && loaded());
    return () => {
      live = false;
      fonts.removeEventListener("loadingdone", loaded);
    };
  }, [popupNode]);
  const namesKey = `${names.join("\u0000")}\u0001${fontLoads}`;

  const effortLabels = useMemo(() => {
    const texts = new Set<string>();
    const providers = new Set<string>();
    for (const choice of effort?.levels ?? []) if (!isDefaultChoice(choice)) texts.add(choice.name);
    let anyFast = !!fast;
    for (const family of list)
      for (const model of [...family.models, ...family.more]) {
        if (model.canFast) anyFast = true;
        if (model.efforts?.length) {
          const levels = reasoningChoices(
            model.efforts.map((value) => ({ value })),
            { efforts: model.efforts, ...(model.defaultEffort ? { defaultEffort: model.defaultEffort } : {}) },
            t,
          );
          for (const choice of levels) texts.add(choice.name);
          if (family.ultracode && model.efforts.includes("xhigh")) texts.add(t("effort.level.ultracode"));
        }
        if ((model.offers?.length ?? 0) > 1)
          for (const offer of model.offers ?? []) providers.add(offer.provider ?? offer.name);
      }
    const labels: EffortLabel[] = [
      ...[...texts].map((text) => ({ text, mark: "check" as const })),
      ...[...providers].map((text) => ({ text, mark: "check" as const, provider: true })),
      ...(anyFast ? [{ text: t("picker.chipFast"), mark: "switch" as const }] : []),
    ];
    return labels;
  }, [list, effort?.levels, fast, t]);

  const effortKey = effortLabels
    .map((label) => label.text)
    .sort()
    .join("\u0000");

  useLayoutEffect(() => {
    widthOf(popupNode);
    const column = popupNode?.ownerDocument.querySelector(CHAT_COLUMN);
    if (!column || typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => widthOf(popupNode));
    observer.observe(column);
    return () => observer.disconnect();
  }, [widthOf, popupNode]);

  useLayoutEffect(() => {
    if (!modelsListElement) return;
    const key = `${namesKey}\u0001${effortKey}\u0001${menuNameFont(modelsListElement)}`;
    if (natural?.key === key) return;
    const cached = readNaturalCache(key);
    if (cached) {
      setNatural(cached);
      return;
    }
    const tune = modelsListElement
      .closest(".acpmux-cols-body")
      ?.querySelector<HTMLElement>(":scope > .acpmux-cols-tune");
    const effortWidth = effortColumnWidth(effortLabels, tune);
    const width = naturalMenuWidth(names, modelsListElement, effortWidth);
    const metrics = tuneMetrics(tune);
    const height = metrics ? fitMenuHeight(DEFAULT_TUNE_SHAPE, metrics) : undefined;
    const settled = (effortWidth !== undefined && height !== undefined) || effortLabels.length === 0;
    const menu = modelsListElement.closest<HTMLElement>(".acpmux-cols");
    const em = menu ? Number.parseFloat(getComputedStyle(menu).fontSize) : NaN;
    if (width && em > 0) {
      const next: NaturalSize = {
        key: settled ? key : `${key}\u0002`,
        width: width / em,
        ...(effortWidth ? { effort: effortWidth } : {}),
        ...(height ? { height } : {}),
      };
      if (settled) writeNaturalCache(next);
      setNatural(next);
    }
  }, [names, namesKey, effortLabels, effortKey, natural?.key, popupNode, tuneHasLevels, modelsListElement]);

  const startResize = (event: React.PointerEvent<HTMLDivElement>, axes: PopupResizeAxes) => {
    const popup = popupRef.current;
    const content = popup?.querySelector<HTMLElement>(":scope > .acpmux-cols-frame");
    if (!popup || !content) return;
    const doc = popup.ownerDocument;
    const view = doc.defaultView;
    const column = doc.querySelector(CHAT_COLUMN)?.getBoundingClientRect();
    const box = popup.getBoundingClientRect();
    startPopupResize(event, {
      popup,
      content,
      axes,
      fromEnd: align === "end",
      fromTop: side === "top",
      least: { width: MODEL_MENU_MIN_WIDTH, height: MODEL_MENU_MIN_HEIGHT },
      bound: {
        left: (column?.left ?? 0) + 5,
        right: (column?.right ?? view?.innerWidth ?? box.right) - 5,
        top: 5,
        bottom: (view?.innerHeight ?? box.bottom) - 5,
      },
      onStart: () => {
        dragging.current = true;
      },
      onEnd: (size) => {
        dragging.current = false;
        if (axes !== "height") {
          if (size.width !== undefined) setModelMenuWidth(size.width);
          widthOf(popup);
        }
        if (axes !== "width") {
          if (size.height !== undefined) setModelMenuHeight(size.height);
          else heightOf(popup);
        }
      },
    });
  };

  return {
    align,
    anchor,
    bodyRef,
    frameRef,
    natural,
    startResize,
    resetWidth: () => setModelMenuWidth(undefined),
    resetHeight: () => setModelMenuHeight(undefined),
  };
}
