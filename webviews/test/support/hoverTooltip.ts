// The text a ui/Tooltip shows when the mouse rests on `element`, read in jsdom: it hovers the element,
// waits for the tooltip's open delay, and reads `[role="tooltip"]`. ui/Tooltip positions and fades its
// popup with the page's styles and frame clock, so the window's Element, Node, getComputedStyle and a
// frame clock are global while it opens (as test/user-message-actions.test.tsx does), then restored.
import { act } from "react";

export async function hoverTooltip(element: Element): Promise<string | null> {
  const view = element.ownerDocument.defaultView!;
  const scope = globalThis as Record<string, unknown>;
  const extra: Record<string, unknown> = {
    Element: view.Element,
    Node: view.Node,
    getComputedStyle: view.getComputedStyle.bind(view),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(Date.now()), 0),
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
  };
  const before = Object.keys(extra).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, extra);
  const tooltip = () => element.ownerDocument.querySelector('[role="tooltip"]');
  try {
    await act(async () => {
      for (const type of ["pointerover", "pointerenter", "pointermove"])
        element.dispatchEvent(new view.PointerEvent(type, { bubbles: true, pointerType: "mouse" }));
      for (const type of ["mouseover", "mouseenter", "mousemove"])
        element.dispatchEvent(new view.MouseEvent(type, { bubbles: true }));
      // timeout: a test's wait for the tooltip's open delay; past it the caller's assertion fails.
      const deadline = Date.now() + 3000;
      while (!tooltip() && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 0));
    });
    return tooltip()?.textContent ?? null;
  } finally {
    await act(async () => {
      for (const type of ["pointerout", "pointerleave"])
        element.dispatchEvent(new view.PointerEvent(type, { bubbles: true, pointerType: "mouse" }));
      for (const type of ["mouseout", "mouseleave"])
        element.dispatchEvent(new view.MouseEvent(type, { bubbles: true }));
    });
    for (const [key, had, value] of before) {
      if (had) scope[key] = value;
      else delete scope[key];
    }
  }
}
