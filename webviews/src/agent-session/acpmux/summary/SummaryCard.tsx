// Lazy shell for the chat summary card (SummaryCardPanel.tsx). Keeps SummaryBody, SubagentsTab,
// SubagentStatusList, WorkflowSummary, SourcesAddMenu, GalleryDialog, and EnvironmentSection out of
// pane.js's eager startup closure while preserving the reserved inline column width on frame 1.
import { useEffect, useState } from "react";
import { lazyChunk } from "../../../lazyChunk";
import { usePresence } from "../../../ui/presence";
import { SummaryColumnEdge } from "./SummaryColumnEdge";
import type { SummaryCardProps } from "./SummaryCardPanel";

type SummaryCardPanelModule = typeof import("./SummaryCardPanel");
let panelModule: SummaryCardPanelModule | undefined;
let panelLoad: Promise<SummaryCardPanelModule> | undefined;

/** Fetches the summary card panel chunk once. */
const loadSummaryCardPanel = lazyChunk((): Promise<SummaryCardPanelModule> => {
  if (!panelLoad) {
    panelLoad = import("./SummaryCardPanel").then(
      (module) => (panelModule = module),
      (error: unknown) => {
        panelLoad = undefined;
        throw error;
      },
    );
  }
  return panelLoad;
});

export function SummaryCard(props: SummaryCardProps) {
  const { card } = props;
  const presence = usePresence(card.shown, "right", { snapOn: card.column });
  const drawn = presence.present;
  const [panel, setPanel] = useState(panelModule);
  const wanted = drawn || card.shown || card.reserve;
  useEffect(() => {
    if (panel || !wanted) return;
    let live = true;
    void loadSummaryCardPanel().then(
      (loaded) => live && setPanel(() => loaded),
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [panel, wanted]);

  if (!drawn || !panel) {
    // Keep the column's width stable before the first row or chunk arrives: removing the invisible rail from the flex row would make the composer jump sideways.
    return card.reserve ? (
      <aside className="acpmux-summary-card acpmux-summary-card--reserve" aria-hidden="true" data-placement="inline">
        {/* Reserves the dragged width too, so the column never changes width when its rows arrive. */}
        <SummaryColumnEdge />
      </aside>
    ) : null;
  }

  return <panel.SummaryCardPanel {...props} presence={presence} />;
}
