// The page's global keys, isolated in one narrow effect. Anywhere: Cmd-K opens the palette,
// Option-Up/Down move through the list (Option-Shift: the next unread), Escape closes the
// palette, then the editor, then the sheet, then clears the current message, then (narrow page)
// goes back to the list; Cmd-[ goes back to the list. Outside a text field
// (the keys of an issue list): j/k move the current message, r replies to it, t opens its thread,
// c copies its link, e resolves or reopens the thread. The listener is attached once and hibernated
// while the page is hidden; it calls the latest actions through an Effect Event, so no ref is written during render.
import { useEffect, useEffectEvent } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export interface HomeKeyActions {
  openPalette(): void;
  move(delta: 1 | -1, unreadOnly: boolean): void;
  /** `inField`: the key came from a text field (going back would drop what is typed). */
  escape(inField: boolean): boolean;
  /** Cmd-[: back to the list on the narrow page (false: nothing to go back to). */
  back(inField: boolean): boolean;
  /** j / k. */
  step(delta: 1 | -1): void;
  reply(): void;
  thread(): void;
  copyLink(): void;
  resolve(): void;
}

const editable = (target: EventTarget | null) =>
  target instanceof HTMLElement &&
  (target.isContentEditable ||
    target.closest("input, textarea, select, [contenteditable]:not([contenteditable='false'])") !== null);

export function useHomeKeys(actions: HomeKeyActions): void {
  const onKeyDown = useEffectEvent((event: KeyboardEvent) => {
    if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
    // A popup (menu, popover, picker, the palette) owns its own Escape and arrows; so does the
    // Chief editor page (its Back and Cancel leave it, never a stray Escape over typed text).
    if (event.target instanceof Element && event.target.closest(".ui-popup, .lg-palette, .lg-form, .chief-editor"))
      return;
    const key = event.key.toLowerCase();
    const plain = !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
    if (key === "k" && event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey) actions.openPalette();
    else if (event.altKey && !event.metaKey && !event.ctrlKey && (key === "arrowup" || key === "arrowdown"))
      actions.move(key === "arrowdown" ? 1 : -1, event.shiftKey);
    else if (
      key === "[" &&
      event.metaKey &&
      !event.shiftKey &&
      !event.altKey &&
      !event.ctrlKey &&
      actions.back(editable(event.target))
    ) {
      // handled
    } else if (plain && key === "escape" && actions.escape(editable(event.target))) {
      // handled
    } else if (plain && !editable(event.target) && (key === "j" || key === "k")) actions.step(key === "j" ? 1 : -1);
    else if (plain && !editable(event.target) && key === "r") actions.reply();
    else if (plain && !editable(event.target) && key === "t") actions.thread();
    else if (plain && !editable(event.target) && key === "c") actions.copyLink();
    else if (plain && !editable(event.target) && key === "e") actions.resolve();
    else return;
    event.preventDefault();
  });
  useEffect(() => {
    const listener = (event: KeyboardEvent) => onKeyDown(event);
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      window.addEventListener("keydown", listener);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      window.removeEventListener("keydown", listener);
    };
    if (!isPageHidden()) attach();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    });
    return () => {
      stopVisibility();
      detach();
    };
  }, []);
}
