import { type RefObject, useLayoutEffect } from "react";
import { createSharedResizeObserver, observeElementResize, observeElementsResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

// The composer's controls row never cuts a label (Leo 2026-10-14: "Claude Opus …", "Medi…"). A
// narrower pane swaps whole units, never letters: the model, effort (its own chip, Leo 2026-10-15:
// "move it back out"; since Leo 2026-10-20 the model button's detail) and the permission mode each
// take a shorter form, and +, the access glyph, the mic, Send or Stop and every chevron always stay.
// Claude Code's Fast mode is a row of the model button's menu; Codex's bolt beside the mic never
// leaves (it is Codex's only speed control), as the mic never does.
//
// The steps are composer widths, in COMPOSER_FIT_STEPS. composerLocation.css applies them with
// container queries on the composer (`composer`, #20548), whose widths are literals that
// test/composer-fit-steps.test.ts holds to this table. This hook is the safety net for labels too
// long for their step (a long model name, a long mode in another language): it measures the row
// and, while its controls would not fit, applies the next steps too, writing each unit's form on
// the row (`data-fit-model="family"`).
//
// The quiet row under the box (ComposerFoot, #22285) takes no width step: the steps date from
// #20802's one row, where +, the prompt, the chips, the mic and Send shared the width, and #22285
// moved the mode, the model button and the ring into a row of their own. There the forms follow
// what this hook measures alone: the units' natural widths against the row's room, so a 410 px
// composer keeps "Opus 5.5  Medium" while it fits (live-qa 2026-10-21 read "Opus Med" with about
// 250 px of the row free) and shortens only when the row really runs out.
//
// A part of a unit carries the unit's name (`data-fit-part="model"`) and the forms it shows in
// (`data-fit-forms="full family"`). A part of another form is laid out of the row, absolute and
// invisible, so its width is still known: the decision never toggles to measure. It runs when the
// row is resized and when a control in it changes, never on a keystroke in the prompt.

/** The composer widths (px, at or under; about the pane less 36) where the composer's rows give up a unit. Shared with the
 *  location strip above the row (its owner reads the machine and folder steps). To retune the
 *  collapse, change a width here; composerLocation.css's container queries use the same numbers
 *  (test/composer-fit-steps.test.ts holds the two together). */
export const COMPOSER_FIT_STEPS = {
  /** The location strip tightens its gap and caps its controls' width. */
  locationTight: 480,
  /** The model button's effort shows the level's short name ("Med"). */
  effortShort: 470,
  /** The location strip's machine shows its laptop icon alone. */
  machineIconOnly: 460,
  /** The model shows its family ("Opus"). */
  modelFamily: 440,
  /** The permission mode's label goes; its glyph and chevron stay. */
  accessLabelHidden: 420,
  /** The model shows its harness mark alone, its name in its tooltip. */
  modelMark: 370,
  /** The location strip's folder name truncates in the middle. */
  folderMiddleTruncate: 340,
  /** The row's group gap narrows and the card reaches 10px from the pane's edges (#20548). */
  rowTight: 297,
  /** The New Tab card's model shows its harness mark alone, its name in its tooltip. Its row holds
   *  the whole name down to about here (it has no + or Plan); narrower, the name only
   *  shrank to a sliver and pushed the permission mode into the mic. */
  newTabModelMark: 297,
  /** The row tightens its gap and padding and narrows +. */
  barTight: 260,
  /** The effort leaves the row (it stays in the model menu): below this even "High" pushed +
   *  into the permission chevron (Leo 2026-11-27, a ~220 px New Tab card). */
  effortHidden: 240,
} as const;

export type FitUnit = "access" | "effort" | "mic" | "model";
export type FitForm = "full" | "short" | "family" | "icon" | "bare" | "hidden";

/** The row's steps: at its width (COMPOSER_FIT_STEPS) `unit` takes the form `to`. Labels shorten
 *  early and whole, a little before the row runs out of room: effort's short name, the model's
 *  family, the permission label (its glyph stays), and the model's mark alone (its name only while
 *  the row can hold it, #20548). The mic never leaves (Leo 2026-10-19, as Claude Code's): the prompt gives way instead. A row too long
 *  for its width's steps takes the next ones too, in this order.
 *  One table: the steps change here. */
export const ROW_FIT_STEPS: readonly { step: keyof typeof COMPOSER_FIT_STEPS; unit: FitUnit; to: FitForm }[] = [
  { step: "effortShort", unit: "effort", to: "short" },
  { step: "modelFamily", unit: "model", to: "family" },
  { step: "accessLabelHidden", unit: "access", to: "icon" },
  { step: "modelMark", unit: "model", to: "icon" },
  { step: "effortHidden", unit: "effort", to: "hidden" },
];

/** Past the width steps, steps the row takes only when it measures that it still runs out of room (a narrow pane at
 *  a large text size: Leo, 2026-12-08, "new tab page's composer gets messed up with its attachments and the
 *  permissions icon moving off"). The last label goes (the model button's effort, "Med"; an effort chip of its own
 *  keeps its short name, so it never draws a bare chevron), then the mode's chevron, so the shield stands alone. A
 *  row still too long after these wraps where its owner lets it (useRowWrap): never past its card's edge. */
export const ROW_LAST_STEPS: readonly { unit: FitUnit; to: FitForm }[] = [
  { unit: "effort", to: "hidden" },
  { unit: "access", to: "bare" },
];
/** Every extra step the row can take: the width steps, then the measured last ones. */
export const ROW_STEP_COUNT = ROW_FIT_STEPS.length + ROW_LAST_STEPS.length;

const UNITS: readonly FitUnit[] = ["access", "effort", "mic", "model"];
type Forms = Record<FitUnit, FitForm>;

/** Each unit's form in a pane `width` px wide that also took the first `extra` steps. */
export function fitForms(width: number, extra = 0, steps = ROW_FIT_STEPS): Forms {
  const forms: Forms = { access: "full", effort: "full", mic: "full", model: "full" };
  steps.forEach(({ step, unit, to }, index) => {
    if (index < extra || width <= COMPOSER_FIT_STEPS[step]) forms[unit] = to;
  });
  ROW_LAST_STEPS.forEach(({ unit, to }, index) => {
    if (steps.length + index < extra) forms[unit] = to;
  });
  return forms;
}

/** Room a lower step needs, past what it takes, before the row goes back to it. */
const LABELS_BACK = 4;

function px(value: string): number {
  return parseFloat(value) || 0;
}

type PartRule = {
  always: boolean;
  unit: FitUnit | null;
  forms: readonly string[];
};

function readPartRule(part: Element): PartRule {
  const unit = part.getAttribute("data-fit-part") as FitUnit | null;
  if (!unit || !UNITS.includes(unit)) return { always: true, unit: null, forms: [] };
  // A mic that is listening stays in the row (composerLocation.css): it is the way to stop.
  if (unit === "mic" && part.querySelector('[aria-pressed="true"]')) return { always: true, unit, forms: [] };
  return { always: false, unit, forms: (part.getAttribute("data-fit-forms") ?? "").split(/\s+/) };
}

function ruleShows(rule: PartRule, forms: Forms): boolean {
  if (rule.always || !rule.unit) return true;
  return rule.forms.includes(forms[rule.unit]);
}

/** Whether `part` takes room in the row now (the CSS lays a part of another form out of it). Layout
 *  alone decides: `position` and `display` never transition, while `visibility` can hold its old value
 *  for a frame (Reduce Motion's 0.01ms clamp, shared/desktop.css), which read a part as out of the row
 *  while it still took its room, so the fit chose a step from a row that was not there and flipped. */
function inRow(part: Element): boolean {
  const style = getComputedStyle(part);
  return style.position !== "absolute" && style.display !== "none";
}

/** The flex items of `container`, looking through `display: contents` wrappers. */
function items(container: Element): HTMLElement[] {
  const out: HTMLElement[] = [];
  const { children } = container;
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i];
    if (!(child instanceof HTMLElement)) continue;
    const style = getComputedStyle(child);
    if (style.display === "contents") {
      for (const nested of items(child)) out.push(nested);
    } else if (style.display !== "none" && style.position !== "absolute") {
      out.push(child);
    }
  }
  return out;
}

/** How many drawn px one of `bar`'s layout px is. A zoomed composer (New Tab's `--cmux-composer-zoom`) draws its
 *  boxes larger than its layout widths, and the engines disagree on which a measure reads: Chromium's client rects
 *  are drawn px and its clientWidth layout px, WebKit's are both layout px. The fit measures rects and divides by
 *  this, so the room and the controls are always in one unit; mixed, a 1.5x composer's row thought its controls
 *  1.5x wider than its room and gave up every label it had. */
function drawnScale(bar: HTMLElement): number {
  const layout = bar.offsetWidth;
  const drawn = bar.getBoundingClientRect().width;
  return layout > 0 && drawn > 0 ? drawn / layout : 1;
}

/** `element`'s width in layout px (drawnScale). */
function boxWidth(element: Element, scale: number): number {
  return element.getBoundingClientRect().width / scale;
}

type MeasuredPart = {
  element: Element;
  before: boolean;
  rule: PartRule;
  taken?: number;
};

type MeasuredRoom = {
  room: HTMLElement;
  label: HTMLElement;
  rule: PartRule;
  extra?: number;
};

type MeasuredItem =
  | { kind: "row"; row: MeasuredRow }
  | { kind: "fixed"; width: number }
  | { kind: "leaf"; baseWidth: number; parts: MeasuredPart[]; rooms: MeasuredRoom[] };

type MeasuredRow = {
  gap: number;
  items: MeasuredItem[];
};

/** Captures a row's layout geometry once so `fitStep` can evaluate all candidate steps without
 *  repeating `querySelectorAll`, `getComputedStyle`, or `getBoundingClientRect` per step. */
function measureRow(container: HTMLElement, scale: number): MeasuredRow {
  const children = items(container);
  const gap = px(getComputedStyle(container).columnGap);
  const measuredItems: MeasuredItem[] = [];
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    if (child.classList.contains("acpmux-chips")) {
      measuredItems.push({ kind: "row", row: measureRow(child, scale) });
      continue;
    }
    // A hidden item that may shrink (a footer item at rest) gives its
    // box up before a label goes: it counts at its min width, not the room it holds while there is some.
    const own = getComputedStyle(child);
    if (own.visibility === "hidden" && px(own.flexShrink) > 0) {
      measuredItems.push({ kind: "fixed", width: px(own.minWidth) });
      continue;
    }
    const baseWidth = boxWidth(child, scale);
    const parts: MeasuredPart[] = [];
    const ruleByElement = new Map<Element, PartRule>();
    for (const part of child.querySelectorAll("[data-fit-part]")) {
      const rule = readPartRule(part);
      ruleByElement.set(part, rule);
      parts.push({ element: part, before: inRow(part), rule });
    }
    // The mode chip hugs its label but the row keeps room for its longest mode (`.acpmux-mode-room`,
    // AccessMenu), so a mode pick never changes the row's forms (cmux#53226) and no blank gap sits
    // between the label and its chevron (cmux#68790).
    const rooms: MeasuredRoom[] = [];
    for (const roomEl of child.querySelectorAll<HTMLElement>(".acpmux-mode-room")) {
      const label = roomEl.closest<HTMLElement>("[data-fit-part]");
      if (!label) continue;
      const rule = ruleByElement.get(label) ?? readPartRule(label);
      rooms.push({ room: roomEl, label, rule });
    }
    measuredItems.push({ kind: "leaf", baseWidth, parts, rooms });
  }
  return { gap, items: measuredItems };
}

function evalRow(measured: MeasuredRow, then: Forms, scale: number, parentGaps: Map<Element, number>): number {
  let sum = measured.gap * Math.max(0, measured.items.length - 1);
  for (let i = 0; i < measured.items.length; i += 1) {
    const item = measured.items[i]!;
    if (item.kind === "row") {
      sum += evalRow(item.row, then, scale, parentGaps);
      continue;
    }
    if (item.kind === "fixed") {
      sum += item.width;
      continue;
    }
    let width = item.baseWidth;
    for (let j = 0; j < item.parts.length; j += 1) {
      const part = item.parts[j]!;
      if (part.before === ruleShows(part.rule, then)) continue;
      if (part.taken === undefined) {
        const parent = part.element.parentElement;
        let parentGap = 0;
        if (parent) {
          const cached = parentGaps.get(parent);
          if (cached !== undefined) {
            parentGap = cached;
          } else {
            parentGap = px(getComputedStyle(parent).columnGap);
            parentGaps.set(parent, parentGap);
          }
        }
        part.taken = boxWidth(part.element, scale) + parentGap;
      }
      width += part.before ? -part.taken : part.taken;
    }
    for (let j = 0; j < item.rooms.length; j += 1) {
      const entry = item.rooms[j]!;
      if (!ruleShows(entry.rule, then)) continue;
      if (entry.extra === undefined) {
        entry.extra = Math.max(0, boxWidth(entry.room, scale) - boxWidth(entry.label, scale));
      }
      width += entry.extra;
    }
    sum += width;
  }
  return sum;
}

/** The width a flex row's items take at `then`, gaps included. */
function row(container: HTMLElement, then: Forms, scale: number): number {
  const parentGaps = new Map<Element, number>();
  return evalRow(measureRow(container, scale), then, scale, parentGaps);
}

/**
 * The extra steps the row takes: the fewest whose controls fit `room`.
 * `wanted(step)` is the width the row takes at that step. Going back to a lower step than `now`
 * needs clear room, so a row resized across a boundary by a fraction of a pixel never flips.
 */
export function fitStep(
  now: number,
  wanted: (step: number) => number,
  room: number,
  last = ROW_FIT_STEPS.length,
): number {
  for (let step = 0; step < last; step++) {
    const need = wanted(step);
    if (step < now ? need <= room - LABELS_BACK : need <= room + 0.5) return step;
  }
  return last;
}

/** The width the row's steps follow: the composer's content box (the CSS's `composer` container,
 *  #20548), so a split pane, the New Tab card and the quick surface step down alike. */
function paneWidth(bar: HTMLElement): number {
  // The plain quiet row fits on its measured room alone (above): no composer width takes a step
  // there. ComposerFoot draws the same row in both footer looks and marks only the plain one, so with
  // the plain footer off the row takes the width steps as the one row always did. New Tab's row takes
  // them in either look (composerLocation.css keys its own guards on the same element and attribute).
  if (bar.classList.contains("acpmux-composer-foot") && bar.dataset.footerLook === "plain")
    return Number.POSITIVE_INFINITY;
  const composer = bar.closest<HTMLElement>(".acpmux-composer, .nt-composer, .acpmux-newtab");
  if (!composer) return bar.ownerDocument.documentElement.clientWidth;
  const style = getComputedStyle(composer);
  return composer.clientWidth - px(style.paddingLeft) - px(style.paddingRight);
}

/** The extra steps `bar` takes now (`data-fit-extra`). */
function stepOf(bar: HTMLElement): number {
  const step = Number(bar.dataset.fitExtra ?? 0);
  return Number.isInteger(step) && step >= 0 ? step : 0;
}

function rowStepWithWidth(bar: HTMLElement): { step: number; width: number } {
  const style = getComputedStyle(bar);
  const room = bar.clientWidth - px(style.paddingLeft) - px(style.paddingRight);
  const width = paneWidth(bar);
  const scale = drawnScale(bar);
  const parentGaps = new Map<Element, number>();
  const measured = measureRow(bar, scale);
  const step = fitStep(
    stepOf(bar),
    (candidate) => evalRow(measured, fitForms(width, candidate), scale, parentGaps),
    room,
    ROW_STEP_COUNT,
  );
  return { step, width };
}

/** The extra steps `bar`'s controls need past its width's to fit. */
export function rowStep(bar: HTMLElement): number {
  return rowStepWithWidth(bar).step;
}

/** The width `bar`'s controls take at its last step: the least it can be, with every label it can give up gone. */
export function rowLeast(bar: HTMLElement): number {
  return row(bar, fitForms(paneWidth(bar), ROW_STEP_COUNT), drawnScale(bar));
}

function show(bar: HTMLElement, step: number, width: number): void {
  if (step === 0) delete bar.dataset.fitExtra;
  else bar.dataset.fitExtra = String(step);
  const forms = fitForms(width, step);
  nameIcons(bar, forms);
  for (const unit of UNITS) {
    const name = `data-fit-${unit}`;
    const form = forms[unit];
    if (form === "full") {
      if (bar.hasAttribute(name)) bar.removeAttribute(name);
    } else if (bar.getAttribute(name) !== form) bar.setAttribute(name, form);
  }
}

/** A control whose label the row folds to its glyph names itself in a tooltip then, and only then
 *  (a tooltip names a control that shows no text): its wrapper's `data-fit-title`, on its button,
 *  while its unit (`data-fit-title-unit`) is in its icon form. */
function nameIcons(bar: HTMLElement, forms: Forms): void {
  for (const wrapper of bar.querySelectorAll<HTMLElement>("[data-fit-title]")) {
    const button = wrapper.querySelector<HTMLElement>(".acpmux-picker-button");
    const name = wrapper.dataset.fitTitle ?? "";
    if (!button) continue;
    const iconOnly = forms[wrapper.dataset.fitTitleUnit as FitUnit] === "icon";
    // `data-fit-titled` holds the tooltip this wrote; a title the page set itself is left alone.
    const ours = button.dataset.fitTitled;
    if (iconOnly && name && (ours !== undefined || !button.title)) {
      if (button.title !== name) button.title = name;
      button.dataset.fitTitled = name;
    } else if (ours !== undefined) {
      if (button.title === ours) button.removeAttribute("title");
      delete button.dataset.fitTitled;
    }
  }
}

/// `row` names which element `bar` points at (the box's row or the quiet row under it): a change
/// re-attaches the fit to the element the ref holds now, so a footer look toggled live still fits.
export function useRowFit(bar: RefObject<HTMLElement | null>, row?: unknown): void {
  useLayoutEffect(() => {
    const element = bar.current;
    if (!element) return;
    // The forms follow the composer's width too, so they are written on every pass.
    const doc = element.ownerDocument;
    let active = true;
    let pending = false;
    let frame = 0;
    let chipsDirty = false;
    let lastWidth = isPageHidden(doc) ? 0 : element.clientWidth;
    let sawPositiveWidth = lastWidth > 0;
    const fit = () => {
      frame = 0;
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const clientWidth = element.clientWidth;
      if (clientWidth <= 0 && sawPositiveWidth) return;
      if (chipsDirty) {
        chipsDirty = false;
        watchChips();
      }
      lastWidth = clientWidth;
      if (clientWidth > 0) sawPositiveWidth = true;
      const { step, width } = rowStepWithWidth(element);
      show(element, step, width);
    };
    const schedule = () => {
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
        }
        return;
      }
      if (typeof requestAnimationFrame !== "function") {
        fit();
        return;
      }
      if (!frame) frame = requestAnimationFrame(fit);
    };
    // Phase 1 reads layout cleanly; Phase 2 writes attributes pre-paint when the row's own width
    // changes (pane split/close/resize) so frame N paints already fitted without dirtying sibling
    // observers; chip-only resizes at the same width coalesce via rAF.
    const onResize = (): (() => void) | undefined => {
      if (!active) return undefined;
      if (isPageHidden(doc)) {
        pending = true;
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
        }
        return undefined;
      }
      const clientWidth = element.clientWidth;
      if (clientWidth <= 0 && sawPositiveWidth) return undefined;
      if (clientWidth !== lastWidth) {
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
        }
        pending = false;
        const nextWatched = chipsDirty ? readWatchedChips() : undefined;
        const { step, width } = rowStepWithWidth(element);
        return () => {
          if (!active || !element.isConnected) return;
          if (nextWatched) {
            chipsDirty = false;
            syncWatchedChips(nextWatched);
          }
          lastWidth = clientWidth;
          if (clientWidth > 0) sawPositiveWidth = true;
          show(element, step, width);
        };
      }
      return schedule;
    };
    if (isPageHidden(doc)) pending = true;
    else fit();
    // The row's own width (the pane), and a chip's (a new model or mode name, a chip that comes or goes).
    // The row's own items too, through `display: contents` wrappers (the quiet row's `.acpmux-chips`,
    // whose box a ResizeObserver never reports): a label that sets wider without the row resizing (a
    // font that loads late, Linux's wider metrics) runs the fit again, so the row never keeps a form
    // it no longer has room for (narrow-layouts `new-tab-wide-type`). The fit's own form changes
    // resize them as well; the next pass computes the same step (fitStep's LABELS_BACK keeps it from
    // flipping), so it settles. An item that leaves the row stops being observed; `disconnect` below
    // ends the rest.
    const resize = createSharedResizeObserver(onResize);
    resize.observe(element);
    const watched = new Set<Element>();
    const readWatchedChips = () =>
      new Set<Element>([...element.querySelectorAll(".acpmux-chips, .acpmux-composer-actions"), ...items(element)]);
    const syncWatchedChips = (now: Set<Element>) => {
      for (const old of watched)
        if (!now.has(old)) {
          resize.unobserve(old);
          watched.delete(old);
        }
      for (const item of now)
        if (!watched.has(item)) {
          resize.observe(item);
          watched.add(item);
        }
    };
    const watchChips = () => syncWatchedChips(readWatchedChips());
    watchChips();
    const mutation = new MutationObserver(() => {
      chipsDirty = true;
      schedule();
    });
    // A label drawn from `data-label` (a short name, the effort suffix) changes no text node.
    mutation.observe(element, {
      childList: true,
      subtree: true,
      characterData: true,
      attributes: true,
      attributeFilter: ["data-label", "data-fit-forms", "data-fit-title", "aria-pressed"],
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active) return;
      if (hidden) {
        if (frame) {
          pending = true;
          cancelAnimationFrame(frame);
          frame = 0;
        }
        return;
      }
      if (pending) {
        pending = false;
        fit();
      }
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      if (frame) cancelAnimationFrame(frame);
      resize.disconnect();
      mutation.disconnect();
    };
  }, [bar, row]);
}

/** Whether a row whose least width is `least` wraps onto a line of its own, beside neighbours that leave it `room`;
 *  `wrapped`, whether it does now. It unwraps only with LABELS_BACK px to spare, so a boundary never flaps. */
export function rowWraps(least: number, room: number, wrapped: boolean): boolean {
  return wrapped ? least > room - LABELS_BACK : least > room + 0.5;
}

/// A row that even its last step leaves too long moves onto a line of its own, never past its card's edge (the New
/// Tab card's bar: +, the mode and model, the mic and Send). `host` is the element whose CSS moves the row; it
/// takes `data-row-wrap`. `room(host)` is the width the row has on the shared line, measured from its neighbours,
/// never from the row itself: wrapped, the row is as wide as its own line, and its forms grow back there (useRowFit).
export function useRowWrap(
  bar: RefObject<HTMLElement | null>,
  hostOf: (bar: HTMLElement) => HTMLElement | null,
  room: (host: HTMLElement) => number,
  key?: unknown,
): void {
  useLayoutEffect(() => {
    const element = bar.current;
    const host = element ? hostOf(element) : null;
    if (!element || !host) return;
    const doc = host.ownerDocument;
    let active = true;
    let pending = false;
    let frame = 0;
    let lastHostWidth = isPageHidden(doc) ? 0 : host.clientWidth;
    let sawPositiveHostWidth = lastHostWidth > 0;
    const fit = () => {
      frame = 0;
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const hostWidth = host.clientWidth;
      if (hostWidth <= 0 && sawPositiveHostWidth) return;
      lastHostWidth = hostWidth;
      if (hostWidth > 0) sawPositiveHostWidth = true;
      const wraps = rowWraps(rowLeast(element), room(host), host.hasAttribute("data-row-wrap"));
      if (wraps !== host.hasAttribute("data-row-wrap")) host.toggleAttribute("data-row-wrap", wraps);
    };
    const schedule = () => {
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
        }
        return;
      }
      if (typeof requestAnimationFrame !== "function") {
        fit();
        return;
      }
      if (!frame) frame = requestAnimationFrame(fit);
    };
    if (isPageHidden(doc)) pending = true;
    else fit();
    // When hosted inside `.nt-screen` (whose border-box is locked to the pane viewport and never
    // changes height when `host` toggles `data-row-wrap`), observe the screen directly: Phase 1
    // measures room/least width, Phase 2 toggles `data-row-wrap` pre-paint without dirtying siblings.
    const boundary = host.closest<HTMLElement>(".nt-screen");
    let stopResize: () => void;
    if (boundary) {
      const stopBoundary = observeElementResize(boundary, () => {
        if (!active) return;
        if (isPageHidden(doc)) {
          pending = true;
          if (frame) {
            cancelAnimationFrame(frame);
            frame = 0;
          }
          return;
        }
        const hostWidth = host.clientWidth;
        if (hostWidth <= 0 && sawPositiveHostWidth) return;
        if (hostWidth !== lastHostWidth) {
          if (frame) {
            cancelAnimationFrame(frame);
            frame = 0;
          }
          pending = false;
          const wraps = rowWraps(rowLeast(element), room(host), host.hasAttribute("data-row-wrap"));
          return () => {
            if (!active || !host.isConnected) return;
            lastHostWidth = hostWidth;
            if (hostWidth > 0) sawPositiveHostWidth = true;
            if (wraps !== host.hasAttribute("data-row-wrap")) host.toggleAttribute("data-row-wrap", wraps);
          };
        }
      });
      const stopElement = observeElementResize(element, schedule);
      stopResize = () => {
        stopBoundary();
        stopElement();
      };
    } else {
      stopResize = observeElementsResize([host, element], schedule);
    }
    const mutation = new MutationObserver(schedule);
    mutation.observe(element, { childList: true, subtree: true, characterData: true });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active) return;
      if (hidden) {
        if (frame) {
          pending = true;
          cancelAnimationFrame(frame);
          frame = 0;
        }
        return;
      }
      if (pending) {
        pending = false;
        fit();
      }
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      if (frame) cancelAnimationFrame(frame);
      stopResize();
      mutation.disconnect();
      host.removeAttribute("data-row-wrap");
    };
  }, [bar, hostOf, room, key]);
}
