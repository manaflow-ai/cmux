// The edited-files card's code goes clear under its sticky file name, as macOS 26's scroll edge does under
// a toolbar (Lucas, 2026-11-25: the code read through the name in a see-through window). Chromium, the
// pane's engine, cannot blur the page's own pixels under a backdrop-filter over a see-through window
// (ui/glass/glass.css, CHROMIUM OVER THE WINDOW GLASS), and a fill strong enough to hide the code was a slab.
// So each file's lines fade out where they pass under its name: the body that slides under a stuck name
// carries `data-under` and `--stack-under` (how far it is under, px), and EditedFilesCard.css masks it there.

import { createSharedResizeObserver } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// On a file's body while part of it lies under its file name.
export const UNDER_ATTRIBUTE = "data-under";
/// The px of the body under its file name's bottom edge.
export const UNDER_PROPERTY = "--stack-under";

const NOOP = () => {};
const PASSIVE_SCROLL_OPTIONS: AddEventListenerOptions = { passive: true };
const CHILD_LIST_OPTIONS: MutationObserverInit = { childList: true };

/// How far a body whose top is at `bodyTop` lies under a name whose bottom is at `nameBottom` (one
/// coordinate space), px: 0 while the name is in its place above the body.
export function underName(nameBottom: number, bodyTop: number): number {
  return Math.max(0, Math.round(nameBottom - bodyTop));
}

/// Marks each file body in `stack` that lies under its name, on scroll and on every layout change (a file
/// opened or closed, lines painted, the card resized). Reads every rect first, then writes what changed,
/// once a frame. Returns the remover.
export function installStackEdge(stack: HTMLElement): () => void {
  // A window with no frames (a test DOM) gets nothing.
  if (typeof requestAnimationFrame === "undefined") return NOOP;
  type FileEntry = { file: HTMLElement; name: HTMLElement | null; body: HTMLElement | null; nextUnder: number };
  let entries: FileEntry[] = [];
  let entriesDirty = true;
  const writtenUnder = new WeakMap<HTMLElement, number>();
  const collectEntries = () => {
    entriesDirty = false;
    const files = stack.querySelectorAll<HTMLElement>(".cv-edit-diff");
    const next: FileEntry[] = [];
    for (let i = 0; i < files.length; i += 1) {
      const file = files[i]!;
      next.push({
        file,
        name: file.querySelector<HTMLElement>(":scope > .cv-edit-diff__header"),
        body: file.querySelector<HTMLElement>(":scope > .cv-edit-diff__body"),
        nextUnder: -1,
      });
    }
    entries = next;
  };
  let frame = 0;
  const update = () => {
    frame = 0;
    if (entriesDirty) {
      collectEntries();
    } else {
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        if (!entry.file.isConnected) {
          collectEntries();
          break;
        }
        if (!entry.name || !entry.name.isConnected)
          entry.name = entry.file.querySelector<HTMLElement>(":scope > .cv-edit-diff__header");
        if (!entry.body || !entry.body.isConnected)
          entry.body = entry.file.querySelector<HTMLElement>(":scope > .cv-edit-diff__body");
      }
    }
    // Phase 1: measure every entry in place with zero per-frame array/object allocations.
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      const { name, body } = entry;
      if (!body) {
        entry.nextUnder = -1;
        continue;
      }
      entry.nextUnder =
        !name || body.hidden ? 0 : underName(name.getBoundingClientRect().bottom, body.getBoundingClientRect().top);
    }
    // Phase 2: apply only changed style/attribute writes.
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      const body = entry.body;
      const under = entry.nextUnder;
      if (!body || under < 0) continue;
      const prev = writtenUnder.get(body);
      if (prev === under) continue;
      writtenUnder.set(body, under);
      if (under > 0) {
        body.style.setProperty(UNDER_PROPERTY, `${under}px`);
        if (!body.hasAttribute(UNDER_ATTRIBUTE)) body.setAttribute(UNDER_ATTRIBUTE, "");
      } else {
        if (body.style.getPropertyValue(UNDER_PROPERTY)) body.style.removeProperty(UNDER_PROPERTY);
        if (body.hasAttribute(UNDER_ATTRIBUTE)) body.removeAttribute(UNDER_ATTRIBUTE);
      }
    }
  };
  const doc = stack.ownerDocument;
  let pending = false;
  const schedule = () => {
    if (isPageHidden(doc)) {
      pending = true;
      return;
    }
    if (!frame) frame = requestAnimationFrame(update);
  };
  const scheduleDirty = () => {
    entriesDirty = true;
    schedule();
  };
  stack.addEventListener("scroll", schedule, PASSIVE_SCROLL_OPTIONS);
  const resize = createSharedResizeObserver(scheduleDirty);
  resize.observe(stack);
  const observed = new Set<Element>();
  const watch = () => {
    entriesDirty = true;
    const { children } = stack;
    if (observed.size === 0) {
      for (let i = 0; i < children.length; i += 1) {
        const section = children[i]!;
        resize.observe(section);
        observed.add(section);
      }
      return;
    }
    const next = new Set<Element>();
    for (let i = 0; i < children.length; i += 1) next.add(children[i]!);
    for (const prev of observed) {
      if (!next.has(prev)) {
        resize.unobserve(prev);
        observed.delete(prev);
      }
    }
    for (const section of next) {
      if (!observed.has(section)) {
        resize.observe(section);
        observed.add(section);
      }
    }
  };
  watch();
  const sections =
    typeof MutationObserver === "undefined"
      ? null
      : new MutationObserver(() => {
          watch();
          schedule();
        });
  sections?.observe(stack, CHILD_LIST_OPTIONS);
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      if (frame) {
        cancelAnimationFrame(frame);
        frame = 0;
        pending = true;
      }
    } else if (pending) {
      pending = false;
      schedule();
    }
  }, doc);
  schedule();
  return () => {
    stopVisibility();
    stack.removeEventListener("scroll", schedule);
    resize.disconnect();
    observed.clear();
    entries = [];
    sections?.disconnect();
    if (frame) {
      cancelAnimationFrame(frame);
      frame = 0;
    }
  };
}
