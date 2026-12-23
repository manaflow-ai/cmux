// The keyboard while the app draws the transcript. A click in the app's transcript gives it the keyboard, and the keys it has
// no use for come here as `cmux-metal-rows` `{key}`: each runs as a key pressed in the page with nothing focused, as after a
// click in the page's own transcript, so a letter starts the prompt (composerFocus.ts), Cmd-V goes there
// (composer/pasteAnywhere.ts) and Esc counts (escapeStop.ts). The event is cancelled when the prompt has the page's focus
// after it, and the app gives the page the keyboard.
//
// The other way, in Metal only: the transcript's selection is the app's. A Copy with nothing selected in the page asks it to
// copy that (`{copy: true}`), and a press in the page takes it away (`{pressed: true}`), as a page has one selection.
import { useEffect } from "react";
import { isNamedKey } from "../composerFocus";
import { postNative } from "../native";
import { METAL_ROWS_EVENT } from "./asked";
import { useMetalOnly } from "./overTranscript";
import { METAL_ROWS_OP } from "./schema";

export type AppKey = Pick<KeyboardEventInit, "code" | "metaKey" | "repeat"> & { key: string };

const promptFocused = () => document.activeElement?.closest(".acpmux-composer-box") != null;

/** Runs `key`; true when the prompt has the page's focus after it. */
export function runAppKey(key: AppKey): boolean {
  if (promptFocused()) {
    // Typed right after the letter that went to the prompt, before the keyboard followed it.
    if (key.metaKey) return true;
    if (!isNamedKey(key.key)) return document.execCommand("insertText", false, key.key) || true;
    if (key.key === "Backspace") return document.execCommand("delete") || true;
  } else {
    // The press in the app's transcript was none in the page, which would have taken a field's focus.
    (document.activeElement as HTMLElement | null)?.blur?.();
  }
  const at = document.activeElement ?? document.body;
  at.dispatchEvent(new KeyboardEvent("keydown", { ...key, bubbles: true, cancelable: true }));
  return promptFocused();
}

/** Whether something in the page is selected: its text, or a field's. */
function pageSelects(): boolean {
  const field = document.activeElement;
  if (field && "selectionStart" in field && "selectionEnd" in field) return field.selectionStart !== field.selectionEnd;
  return document.getSelection()?.isCollapsed === false;
}

export function useAppKeys(): void {
  useEffect(() => {
    const run = (event: Event) => {
      const { key } = ((event as CustomEvent<unknown>).detail ?? {}) as { key?: AppKey };
      if (typeof key?.key === "string" && runAppKey(key)) event.preventDefault();
    };
    window.addEventListener(METAL_ROWS_EVENT, run);
    return () => window.removeEventListener(METAL_ROWS_EVENT, run);
  }, []);

  const only = useMetalOnly();
  useEffect(() => {
    if (!only) return;
    const copy = (event: Event) => {
      if (!event.defaultPrevented && !pageSelects()) void postNative(METAL_ROWS_OP, { copy: true });
    };
    // A control that keeps the selection prevents the press's default, as a menu does.
    const press = (event: MouseEvent) => {
      if (event.button === 0 && !event.defaultPrevented) void postNative(METAL_ROWS_OP, { pressed: true });
    };
    // The page's own transcript is there, unseen: words of it selected would be what a later Copy takes.
    const unseen = (node: Node | null) => {
      const at = node instanceof Element ? node : node?.parentElement;
      return at?.closest(".acpmux-scroll") != null && !at.closest(".acpmux-find");
    };
    const select = (event: Event) => {
      if (unseen(event.target as Node | null)) event.preventDefault();
    };
    const selected = document.getSelection();
    if (selected && unseen(selected.anchorNode)) selected.removeAllRanges();
    window.addEventListener("copy", copy);
    window.addEventListener("mousedown", press);
    window.addEventListener("selectstart", select);
    return () => {
      window.removeEventListener("copy", copy);
      window.removeEventListener("mousedown", press);
      window.removeEventListener("selectstart", select);
    };
  }, [only]);
}
