import { useState, type CSSProperties } from "react";
import { DiagramViewer } from "../conversation/DiagramViewer";
import type { Charts, ChartView } from "./charts";

/// Wider than any card, so that nothing in it is made narrower, with none of a card's room around it.
const OUT_OF_SIGHT: CSSProperties = {
  position: "fixed",
  top: 0,
  left: 0,
  width: 8192,
  height: 0,
  minHeight: 0,
  padding: 0,
  overflow: "hidden",
  visibility: "hidden",
  pointerEvents: "none",
};

/// Where the app's charts are drawn, and the page's viewer of the one that was opened.
export function AppCharts({ charts, view, onClose }: { charts: Charts; view?: ChartView; onClose: () => void }) {
  const [mount] = useState(() => (node: HTMLElement | null) => charts.place(node));
  return (
    <>
      <div ref={mount} aria-hidden="true" className="cv-diagram__chart" style={OUT_OF_SIGHT} />
      {view && <OpenChart view={view} onClose={onClose} />}
    </>
  );
}

function OpenChart({ view: { svg, label, saved, save }, onClose }: { view: ChartView; onClose: () => void }) {
  const [done, setDone] = useState(saved);
  const onSave = () => void save().then((now) => now !== undefined && setDone(now));
  return <DiagramViewer svg={svg} title={label} saved={done} onSave={onSave} onClose={onClose} />;
}
