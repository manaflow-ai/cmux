// Measured launches mirror the page's restore milestones to the app's process-start clock.
const BRIDGE_STAGES = {
  "cmux-chat:snapshot-paint": "snapshot_painted",
  "cmux-chat:composer-live": "composer_visible",
  "cmux-chat:transcript-read": "transcript_read",
  "cmux-chat:paint-gate-open": "paint_gate_open",
  "cmux-chat:heights-released": "heights_released",
  "cmux-chat:snapshot-hold-band": "snapshot_waiting_for_rows",
  "cmux-chat:snapshot-swap": "snapshot_removed",
} as const;

type Report = (method: string, params: Record<string, unknown>) => Promise<unknown>;
type MeasuredWindow = Window & { __cmuxLaunchMeasured?: boolean };

export function markChatLaunchGate(
  name: "transcript-read" | "paint-gate-open" | "heights-released",
  view: MeasuredWindow = window,
): void {
  if (view.__cmuxLaunchMeasured !== true) return;
  const mark = `cmux-chat:${name}`;
  if (view.performance.getEntriesByName(mark, "mark").length === 0) view.performance.mark(mark);
}

export function watchChatLaunchStages(report: Report, view: MeasuredWindow = window): void {
  if (view.__cmuxLaunchMeasured !== true || typeof PerformanceObserver !== "function") return;
  const seen = new Set<string>();
  // Buffered includes the copy's paint before the page module mounted.
  const observer = new PerformanceObserver((events) => {
    for (const entry of events.getEntries()) {
      if (!Object.hasOwn(BRIDGE_STAGES, entry.name)) continue;
      const stage = BRIDGE_STAGES[entry.name as keyof typeof BRIDGE_STAGES];
      if (seen.has(stage)) continue;
      seen.add(stage);
      void report("pane.launchChatStage", { stage, epochMs: view.performance.timeOrigin + entry.startTime }).catch(
        () => undefined,
      );
    }
    if (seen.size === Object.keys(BRIDGE_STAGES).length) observer.disconnect();
  });
  observer.observe({ type: "mark", buffered: true });
}
