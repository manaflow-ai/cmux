// Pure DOM builder for the read-only task-list checkbox (shared with src/ui/TaskCheckbox.tsx).
// Lets ProseMirror decorations in the Markdown page create the exact same accessible checkbox DOM
// without pulling `react-dom/server` (~414 kB raw) into `markdown-page.mjs`.

const SVG_NS = "http://www.w3.org/2000/svg";

/** The SVG check path every task box draws (markdown-task-checkbox.css sizes and colors it). */
export const TASK_CHECKBOX_PATH_D = "M3 7.2 5.7 10 11 4.3";

/**
 * Builds the read-only task-list checkbox element matching Base UI's `<Checkbox.Root readOnly>`
 * markup (`src/ui/TaskCheckbox.tsx`), with `contentEditable = "false"` for ProseMirror widgets.
 */
export function createTaskCheckboxElement(doc: Document, checked: boolean): HTMLElement {
  const span = doc.createElement("span");
  span.setAttribute(checked ? "data-checked" : "data-unchecked", "");
  span.setAttribute("data-readonly", "");
  span.setAttribute("role", "checkbox");
  span.setAttribute("tabindex", "0");
  span.setAttribute("aria-checked", checked ? "true" : "false");
  span.setAttribute("aria-readonly", "true");
  span.className = checked ? "is-checked cmux-markdown-checkbox" : "cmux-markdown-checkbox";
  span.contentEditable = "false";

  if (checked) {
    const svg = doc.createElementNS(SVG_NS, "svg");
    svg.setAttribute("class", "cv-checkbox__check");
    svg.setAttribute("viewBox", "0 0 14 14");
    svg.setAttribute("aria-hidden", "true");
    svg.setAttribute("focusable", "false");
    const path = doc.createElementNS(SVG_NS, "path");
    path.setAttribute("d", TASK_CHECKBOX_PATH_D);
    svg.append(path);
    span.append(svg);
  }
  return span;
}
