// The web Session Info panel and sections load on demand when the drawer opens, keeping ~100+ kB
// of section components out of pane.js's initial boot graph (test/agent-pane-startup-graph.test.ts).
import { lazy, Suspense, type ComponentProps } from "react";
import type { MemoSessionInfoPanel as PanelType, MemoSessionInfoSections as SectionsType } from "./SessionInfo";

const PanelLoaded = lazy(() => import("./SessionInfo").then((module) => ({ default: module.MemoSessionInfoPanel })));
const SectionsLoaded = lazy(() =>
  import("./SessionInfo").then((module) => ({ default: module.MemoSessionInfoSections })),
);

export function LazySessionInfoPanel(props: ComponentProps<typeof PanelType>) {
  return (
    <Suspense fallback={null}>
      <PanelLoaded {...props} />
    </Suspense>
  );
}

export function LazySessionInfoSections(props: ComponentProps<typeof SectionsType>) {
  return <SectionsLoaded {...props} />;
}
