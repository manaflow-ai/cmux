"use client";

import { INITIAL_WORKSPACES, type DemoWorkspace } from "../live-demo/interactive-data";
import { InteractiveSidebar } from "../live-demo/interactive-sidebar";

const OTHER_WS: DemoWorkspace[] = INITIAL_WORKSPACES.filter((ws) => ws.id !== "workspace-22");
const noop = () => {};

/**
 * The real cmux NEXT sidebar (traffic lights, Chief, workspaces) for a scene
 * window, with the scene's own workspace on top and selected, so each scene
 * reads as a cmux window rather than a lone pane.
 */
export function SceneSidebar({
  id,
  title,
  status = "spinner",
}: {
  id: string;
  title: string;
  status?: DemoWorkspace["status"];
}) {
  const own: DemoWorkspace = {
    id,
    title,
    status,
    kind: "split",
    chatTabTitle: title,
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: [],
    messages: [],
  };
  return (
    <InteractiveSidebar
      workspaces={[own, ...OTHER_WS.filter((ws) => ws.id !== id)]}
      activeId={id}
      monet={false}
      activeBrowserTab={null}
      showNewTabRow={false}
      onToggleSidebar={noop}
      onSelectChief={noop}
      onSelectWorkspace={noop}
      onOpenNewTab={noop}
      onOpenPalette={noop}
    />
  );
}
