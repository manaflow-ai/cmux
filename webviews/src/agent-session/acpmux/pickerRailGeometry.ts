export type PickerRailElement = {
  style: { setProperty(name: string, value: string, priority?: string): void; removeProperty(name: string): void };
};
export type PickerRailBox = { clientWidth: number; scrollWidth: number };

/** Pure Phase-1 planner for a narrow picker rail's quantized width.
 *  Returns `undefined` when the container is hidden (`clientWidth <= 0`) so callers preserve the last width,
 *  `null` when no quantized width is needed, or the quantized pixel width string. */
export function planQuantizePickerRail(
  container: PickerRailBox,
  viewport: PickerRailBox,
  narrow: boolean,
): string | null | undefined {
  if (!narrow) return null;
  const available = container.clientWidth;
  if (available <= 0) return undefined;
  if (viewport.scrollWidth <= available) return null;
  const cells = Math.max(1, Math.floor((available - 12 + 4) / 36));
  return `${cells * 36 - 4 + 12}px`;
}

/** Keep a narrow picker rail's scroll endpoints on complete 32px marks plus 4px gaps. */
export function quantizePickerRail(
  rail: PickerRailElement,
  container: PickerRailBox,
  viewport: PickerRailBox,
  narrow: boolean,
): void {
  const next = planQuantizePickerRail(container, viewport, narrow);
  if (next === undefined) return;
  if (next === null) rail.style.removeProperty("width");
  else rail.style.setProperty("width", next, "important");
}
