// The pane loading mark's geometry (PaneMark.tsx draws it), in a plain module so the component file exports only
// components and keeps Fast Refresh.

/// The host's mark: every pane's loading mark (PaneLoadingMark.defaultSide and .defaultOpacity, so the
/// terminal beside this page shows the same one), StatusIndicatorSettings.thickness and the arc's
/// `status.indicator.arcLength`. paneMark.test.ts reads them from the Swift sources.
export const PANE_MARK = { side: 16, opacity: 0.6, thickness: 1.5, arc: 0.72 } as const;

/// The ring the host strokes: radius to the stroke's middle, and the dash that draws the arc.
export function paneRing(mark: { side: number; thickness: number; arc: number } = PANE_MARK) {
  const radius = (mark.side - mark.thickness) / 2;
  const circumference = 2 * Math.PI * radius;
  return { radius, dash: `${circumference * mark.arc} ${circumference}` };
}

/// Where the mark sits: the box the host's cover fills (the pane under the tab row it shares,
/// AgentPaneTabRow.belowTabRowFrame), with the mark in its middle.
export function paneMarkBox(tabRowHeight: number): {
  top: number;
  left: number;
  right: number;
  bottom: number;
} {
  return { top: Math.max(0, tabRowHeight), left: 0, right: 0, bottom: 0 };
}
