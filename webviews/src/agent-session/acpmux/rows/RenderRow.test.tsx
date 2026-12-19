import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import type { AcpmuxRow } from "../model";
import { RenderRow } from "./RenderRow";

const renderTool = {
  id: "render-1",
  title: "mcp__cmux__render",
  kind: "other",
  status: "completed",
  inputSummary: JSON.stringify({ html: "<html><head><title>Replay card</title></head><body>Demo</body></html>" }),
};

test("a replayed render row stays visible when its native frame is unavailable", () => {
  const row = {
    id: "render:render-1",
    version: 1,
    at: 1_000,
    kind: "render",
    items: [{ kind: "tool", text: "", tool: renderTool }],
  } as unknown as AcpmuxRow;
  const html = renderToStaticMarkup(<RenderRow row={row} expanded={false} onToggleActivity={() => {}} />);
  expect(html).toContain("acpmux-render-card");
  expect(html).toContain("Replay card");
  // With a frame the demo is live and offers Replay; without one the card keeps a disabled Run.
  expect(html).toMatch(/acpmux-render-card-run|aria-label="Replay"/);
});
