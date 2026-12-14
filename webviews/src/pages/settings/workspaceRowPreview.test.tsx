import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, ops, renderPage } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("WorkspaceRowPreview", () => {
  test("renders live preview and toggles metadata fields via compact chips", async () => {
    page = await renderPage({
      path: "/settings/sidebar",
      mock: {
        values: {
          "sidebar.workspaceRow.directory": true,
          "sidebar.workspaceRow.branch": false,
          "sidebar.workspaceRow.agentStatus": true,
          "sidebar.workspaceRow.pullRequest": false,
          "sidebar.workspaceRow.notification": false,
          "workspaceColors.indicatorStyle": "leftRail",
        },
      },
    });

    const preview = page.container.querySelector("[data-workspace-row-preview]")!;
    expect(preview).not.toBeNull();
    expect(preview.querySelector(".ws-preview-card")?.getAttribute("data-color-style")).toBe("leftRail");
    expect(preview.textContent).toContain("~/Projects/cmux");
    expect(preview.textContent).not.toContain("feat/settings");
    expect(preview.textContent).toContain("Working");

    const branchChip = preview.querySelector<HTMLButtonElement>('[data-row-key="sidebar.workspaceRow.branch"]')!;
    expect(branchChip.getAttribute("aria-checked")).toBe("false");
    await click(branchChip);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "sidebar.workspaceRow.branch", value: true }]);
    expect(preview.textContent).toContain("feat/settings");
  });
});
