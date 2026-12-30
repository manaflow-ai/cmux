// The composer of a drawn copy (paint.ts) takes clicks and typing before the live composer exists
// (Leo, 2026-11-22: "the point is settled content, and being able to show settled content any time
// you click on something. and to do everything fast. if it means a composer that's TECHNICALLY not
// wholly interactive as in it'd send data but you can click around on it and type in it, that's
// enough. that's the \"functionali-ish skeleton\" we want to aim for").
//
// The copy itself is inert, in a shadow root. Over its prompt this draws one plain editable field
// in the page's light DOM (outside `#root`, so the snapshot writer never sees it), in the copy's
// prompt's own font and padding: a click there puts the caret in it, and the host's readiness
// script (PageInputReadiness) sees an editable take focus, so the keys it queued since the click
// are typed into it at once instead of waiting for the bundle and the editor. It never sends:
// Enter is held (Shift-Enter is a line), and what it holds goes into the live prompt once that
// editor is up (live.ts `handOverSkeleton`). Shared by the boot script and the bundle: it imports
// only shared.ts and the focus route (which imports nothing).
import { focusRoute } from "../../../ui/focusRoute";
import { createSharedResizeObserver } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { SNAPSHOT_SKELETON_ATTRIBUTE, SNAPSHOT_TYPED_ATTRIBUTE } from "./shared";

/// The copy's prompt: the editor's editable as the page drew it, else its root (an editor not yet up),
/// else the prompt's box (`copyPrompt`).
const COPY_PROMPT = [
  '.acpmux-composer-prompt [contenteditable="true"]',
  ".acpmux-composer-prompt .acpmux-md-root",
] as const;
/// The copy's placeholder text, hidden once the field holds text.
const COPY_PLACEHOLDER = ".acpmux-composer-prompt .acpmux-md-placeholder";
/// The computed properties the field takes from the copy's prompt, so its text lands where the
/// live editor's will.
const COPIED = [
  "font-family",
  "font-size",
  "font-weight",
  "font-style",
  "line-height",
  "letter-spacing",
  "color",
  "caret-color",
  "padding-top",
  "padding-right",
  "padding-bottom",
  "padding-left",
  "text-align",
  "direction",
  "tab-size",
] as const;

/// The copy's prompt to stand in for, or undefined when there is none to stand in for: no prompt
/// drawn, a hidden one, or one holding a draft (the live editor restores that draft itself, and a
/// field over it would show it twice).
export function copyPrompt(copy: ParentNode): HTMLElement | undefined {
  const box = copy.querySelector(".acpmux-composer-prompt");
  if (!box || box.classList.contains("is-hidden")) return undefined;
  // The first of them with a size: an empty editable can lay out with no height (the copy writes no
  // field's text, so its empty line may be gone), and then the prompt's own box stands in for it.
  let prompt: HTMLElement | undefined;
  for (let i = 0; i <= COPY_PROMPT.length; i += 1) {
    const candidate = i < COPY_PROMPT.length ? copy.querySelector<HTMLElement>(COPY_PROMPT[i]!) : (box as HTMLElement);
    if (!candidate) continue;
    if (prompt === undefined) prompt = candidate;
    const rect = candidate.getBoundingClientRect();
    if (rect.width > 0 && rect.height > 0) {
      prompt = candidate;
      break;
    }
  }
  if (!prompt) return undefined;
  const draft = (box.querySelector(".acpmux-md-root")?.textContent ?? "").trim();
  return draft.length > 0 ? undefined : prompt;
}

/// Draws the field over `prompt` (in the copy, laid out and shown); returns it, or undefined when the
/// prompt has no size. Focuses it when nothing else in the page has focus, as the live composer
/// takes an idle focus when it is up (composerFocus.ts).
export function drawSkeleton(doc: Document, copy: ParentNode, prompt: HTMLElement): HTMLElement | undefined {
  const view = doc.defaultView;
  const rect = prompt.getBoundingClientRect();
  if (!view || !doc.body || rect.width <= 0 || rect.height <= 0) return undefined;
  const style = view.getComputedStyle(prompt);
  const field = doc.createElement("div");
  field.setAttribute(SNAPSHOT_SKELETON_ATTRIBUTE, "");
  // Plain text only: a paste brings no markup, as the live prompt's paste of text does.
  field.contentEditable = "plaintext-only";
  if (field.contentEditable !== "plaintext-only") field.contentEditable = "true";
  field.spellcheck = false;
  // In the tab order, as an editable is anyway (and focusable in engines that ask for it).
  field.tabIndex = 0;
  field.setAttribute("role", "textbox");
  field.setAttribute("aria-multiline", "true");
  const placeholder = copy.querySelector<HTMLElement>(COPY_PLACEHOLDER);
  // The prompt's own label as the page localized it, else its placeholder's words.
  const label = prompt.getAttribute("aria-label") ?? placeholder?.textContent?.trim();
  if (label) field.setAttribute("aria-label", label);
  let copied = "";
  for (let i = 0; i < COPIED.length; i += 1) {
    const name = COPIED[i]!;
    if (i > 0) copied += ";";
    copied += `${name}:${style.getPropertyValue(name)}`;
  }
  // The prompt's size, never more: the copy's composer box is a picture and never grows, so a field that grew down
  // from the prompt's line as its text wrapped drew its second line under the box, over the footer's controls,
  // until the live composer came (seconds in a busy app). Its text scrolls inside, the caret's line in view, as the
  // live prompt's does at its cap; the live composer grows to all of it at the handover.
  field.style.cssText =
    `${copied};position:fixed;` +
    "box-sizing:border-box;margin:0;border:0;outline:none;background:transparent;overflow:auto;" +
    "white-space:pre-wrap;overflow-wrap:anywhere;z-index:var(--layer-debug, 2147483000);";
  placeField(field, rect);
  // Each edit hides or shows both placeholders under it: the copy's, and the live prompt's (through the
  // root's attribute) once the copy is gone and the field waits over the live composer (live.ts
  // `handOverSkeleton`). Checked once at the handover, a word typed after it drew over the live
  // placeholder until the live editor came, seconds in a Cloud chat
  // (https://github.com/manaflow-ai/cmux/issues/66496).
  field.addEventListener("input", () => {
    const typed = (field.textContent ?? "").length > 0;
    if (placeholder) placeholder.style.visibility = typed ? "hidden" : "";
    doc.documentElement.toggleAttribute(SNAPSHOT_TYPED_ATTRIBUTE, typed);
  });
  // Track IME composition so `handOverSkeleton` never unmounts this field mid-composition.
  let composing = false;
  field.addEventListener("compositionstart", () => {
    composing = true;
    field.dataset.cmuxComposing = "1";
  });
  field.addEventListener("compositionupdate", () => {
    composing = true;
    field.dataset.cmuxComposing = "1";
  });
  field.addEventListener("compositionend", () => {
    composing = false;
    delete field.dataset.cmuxComposing;
  });
  // It never sends: Enter is held, a line only with Shift. The live composer sends once it is up.
  field.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing && event.keyCode !== 229 && !composing) {
      event.preventDefault();
    }
  });
  doc.body.appendChild(field);
  followShownPrompt(view, doc, field, prompt, style.getPropertyValue("caret-color"));
  const active = doc.activeElement;
  if (!active || active === doc.body || active === doc.documentElement)
    focusRoute(field, "system", "the chat's copy drew its prompt: an idle focus, as the live composer takes", {
      preventScroll: true,
    });
  return field;
}

/// Puts the field on `rect` (a prompt's box in the window), at the prompt's size and never more.
function placeField(field: HTMLElement, rect: { left: number; top: number; width: number; height: number }): void {
  field.style.left = `${rect.left}px`;
  field.style.top = `${rect.top}px`;
  field.style.width = `${rect.width}px`;
  field.style.height = `${rect.height}px`;
  field.style.maxHeight = `${rect.height}px`;
}

/// The live composer's prompt in the page's own root, laid out: the editable, else the editor's root
/// (an editor not yet up), else the prompt's box. Undefined when none shows.
function livePrompt(doc: Document): HTMLElement | undefined {
  const box = doc.getElementById("root")?.querySelector<HTMLElement>(".acpmux-composer-prompt");
  if (!box || box.classList.contains("is-hidden")) return undefined;
  for (let i = 0; i <= COPY_PROMPT.length; i += 1) {
    const candidate = i < COPY_PROMPT.length ? box.querySelector<HTMLElement>(COPY_PROMPT[i]!) : box;
    if (!candidate) continue;
    const rect = candidate.getBoundingClientRect();
    if (rect.width > 0 && rect.height > 0) return candidate;
  }
  return undefined;
}

/// Each drawn field's follower (`followShownPrompt`): `live` moves it onto the live prompt, `stop` ends it.
const followers = new WeakMap<HTMLElement, { live: () => void; stop: () => void }>();

/// Keeps the field, and so its caret, on the prompt that shows: the copy's while the copy shows, the
/// live composer's once the handover starts (live.ts `handOverSkeleton`: the copy is gone, or the live
/// composer shows through its hole). The field is `position: fixed` and was placed once, from the copy's
/// prompt as it painted: switching chats, the live composer then laid out somewhere else (another height,
/// a strip above it, the pane's own size), and the focused, transparent field blinked its caret where the
/// copy's prompt had been, over the empty transcript, until the live editor came (Leo, 2026-12-13: "there's
/// still this blinking placeholder caret when i switch to different chats because the text box is in some
/// other position"). With no prompt laid out to stand on, the caret is hidden rather than drawn anywhere.
/// Event-driven (window resize, the prompt's and its composer's size): nothing runs while nothing moves.
function followShownPrompt(view: Window, doc: Document, field: HTMLElement, copy: HTMLElement, caret: string): void {
  let live = false;
  let watched: HTMLElement | null | undefined;
  const watch = (target: HTMLElement | undefined) => {
    if (target === watched) return;
    watched = target;
    if (!observer) return;
    observer.disconnect();
    observer.observe(doc.documentElement);
    if (!target) return;
    observer.observe(target);
    const composer = target.closest<HTMLElement>(".acpmux-composer");
    if (composer) observer.observe(composer);
  };
  const planFit = ():
    | { disconnected: true }
    | { disconnected: false; target: HTMLElement | undefined; rect: DOMRect | undefined } => {
    if (!field.isConnected) return { disconnected: true };
    const target = live || !copy.isConnected ? livePrompt(doc) : copy;
    const rect = target?.getBoundingClientRect();
    return { disconnected: false, target, rect };
  };
  const applyFit = (
    plan: { disconnected: true } | { disconnected: false; target: HTMLElement | undefined; rect: DOMRect | undefined },
  ) => {
    if (plan.disconnected) {
      stop();
      return;
    }
    watch(plan.target);
    if (plan.target && plan.rect && plan.rect.width > 0 && plan.rect.height > 0) {
      placeField(field, plan.rect);
      field.style.caretColor = caret;
    } else {
      field.style.caretColor = "transparent";
    }
  };
  const visibilityDoc = doc && typeof doc.addEventListener === "function" ? doc : undefined;
  let pendingFit = false;
  const fit = () => {
    if (isPageHidden(visibilityDoc)) {
      pendingFit = true;
      return;
    }
    pendingFit = false;
    applyFit(planFit());
  };
  const observer =
    typeof (view as Window & typeof globalThis).ResizeObserver === "function"
      ? createSharedResizeObserver(() => {
          if (isPageHidden(visibilityDoc)) {
            pendingFit = true;
            return;
          }
          pendingFit = false;
          const plan = planFit();
          return () => applyFit(plan);
        })
      : undefined;
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden || !pendingFit) return;
    pendingFit = false;
    applyFit(planFit());
  }, visibilityDoc);
  const stop = () => {
    stopVisibility();
    view.removeEventListener("resize", fit);
    observer?.disconnect();
    followers.delete(field);
  };
  followers.set(field, {
    live: () => {
      live = true;
      fit();
    },
    stop,
  });
  view.addEventListener("resize", fit, { passive: true });
  watch(copy);
}

/// The handover started (live.ts `handOverSkeleton`): the field moves onto the live prompt and follows it.
export function followLivePrompt(field: HTMLElement): void {
  followers.get(field)?.live();
}

/// Removes the field and ends its follower.
export function dropSkeleton(field: HTMLElement): void {
  followers.get(field)?.stop();
  field.remove();
}

/// The field drawn over the copy's prompt, if one shows.
export function skeletonField(doc: Document): HTMLElement | null {
  return doc.querySelector<HTMLElement>(`[${SNAPSHOT_SKELETON_ATTRIBUTE}]`);
}
