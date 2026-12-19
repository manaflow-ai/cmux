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
  test("renders faithful sidebar preview and toggles metadata fields via native switches", async () => {
    page = await renderPage({
      path: "/settings/sidebar",
      mock: {
        values: {
          "sidebar.workspaceRow.directory": true,
          "sidebar.workspaceRow.branch": false,
          "sidebar.workspaceRow.agentStatus": true,
          "sidebar.workspaceRow.pullRequest": true,
          "sidebar.workspaceRow.notification": false,
          "workspaceColors.indicatorStyle": "leftRail",
        },
      },
    });

    const preview = page.container.querySelector("[data-workspace-row-preview]")!;
    expect(preview).not.toBeNull();
    expect(preview.querySelector(".ws-preview-card[data-active]")?.getAttribute("data-color-style")).toBe("leftRail");
    expect(preview.querySelector("[data-ws-preview-directory]")?.textContent).toContain("~/Projects/cmux");
    expect(preview.querySelector("[data-ws-preview-branch]")).toBeNull();
    expect(preview.querySelector("[data-ws-preview-pr]")?.textContent).toContain("#83011");
    expect(preview.querySelector("[data-ws-preview-status] svg")).not.toBeNull();
    // Faithful cmux sidebar row: never renders a "Working" text pill.
    expect(preview.textContent).not.toContain("Working");

    const branchSwitch = preview.querySelector<HTMLButtonElement>(
      '[data-row-key="sidebar.workspaceRow.branch"] [role="switch"]',
    )!;
    expect(branchSwitch.getAttribute("aria-checked")).toBe("false");
    await click(branchSwitch);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "sidebar.workspaceRow.branch", value: true }]);
    expect(preview.querySelector("[data-ws-preview-branch]")?.textContent).toContain("feat/settings");
  });
});
