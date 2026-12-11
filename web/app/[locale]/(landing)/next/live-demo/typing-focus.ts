/**
 * The demo draws cmux's amber caret in its composers. A browser sends keys to the element
 * that has focus, not to the one that shows a caret, so a composer shows its caret only while
 * its input has focus (or the tour types into it), and takes focus when the visitor opens it.
 * A caret without focus made typed letters reach the page itself, where a browser's
 * single-key shortcuts (link hints on `f`, find on `/`) ran instead (issue 79080).
 */

/** Whether a composer that just opened may take focus from `active`: never from a text field. */
export function mayTakeTypingFocus(active: Element | null): boolean {
  if (!active) return true;
  if ((active as HTMLElement).isContentEditable) return false;
  const tag = active.tagName;
  if (tag === "TEXTAREA" || tag === "SELECT") return false;
  if (tag !== "INPUT") return true;
  const type = ((active as HTMLInputElement).type || "text").toLowerCase();
  return ["button", "checkbox", "color", "file", "image", "radio", "range", "reset", "submit"].includes(type);
}

/** Whether a composer draws its amber caret: it is empty and either has focus or the tour drives it. */
export function showsComposerCaret(state: { empty: boolean; focused: boolean; tourDriven: boolean }): boolean {
  return state.empty && (state.focused || state.tourDriven);
}
