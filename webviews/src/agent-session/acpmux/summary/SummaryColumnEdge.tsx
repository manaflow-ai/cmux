import { SplitEdge } from "../../../ui/SplitEdge";

/// The inline column's left edge, its divider from the chat: drags like a split (ui/SplitEdge.tsx), setting the column width on the shell, where the header's push reads it.
export function SummaryColumnEdge() {
  return (
    <SplitEdge
      side="left"
      property="--acpmux-summary-column-width"
      storageKey="cmux.agentPane.summary.width"
      min={240}
      max={480}
      on="parent"
    />
  );
}
