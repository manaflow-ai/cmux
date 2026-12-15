import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import { PRIVACY_GROUPS } from "./components/privacySectionKeys";

const restore = installDom();
afterAll(() => restore());
const { click, ops, renderPage, resetRow, rowElement } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("PrivacySectionCard", () => {
  test("renders live privacy posture summary and 2-column native switch grids for all 7 privacy toggles", async () => {
    page = await renderPage({ path: "/settings/privacy" });
    expect(page.container.querySelector("[data-privacy-section-card]")).not.toBeNull();
    expect(page.container.querySelector("[data-privacy-posture]")?.textContent).toContain("Diagnostics off");
    expect(page.container.querySelector("[data-privacy-counts]")?.textContent).toBe(
      "Local data 1/3 on · Network 2/4 on",
    );

    for (const group of PRIVACY_GROUPS) {
      for (const item of group.items) {
        const cell = rowElement(page.container, item.key);
        expect(cell.querySelector('[role="switch"]')).not.toBeNull();
        expect(page.container.querySelectorAll(`[data-row-key="${item.key}"]`).length).toBe(1);
      }
    }

    // Enable crash reports and verify posture updates live
    const telemetrySwitch = rowElement(page.container, "app.sendAnonymousTelemetry").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(telemetrySwitch);
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "app.sendAnonymousTelemetry", value: true }]);
    expect(page.container.querySelector("[data-privacy-posture]")?.textContent).toContain("Diagnostics sharing active");
    expect(page.container.querySelector("[data-privacy-counts]")?.textContent).toBe(
      "Local data 1/3 on · Network 3/4 on",
    );
  });

  test("supports right-click Reset to Default on compact privacy switches", async () => {
    page = await renderPage({
      path: "/settings/privacy",
      mock: { values: { "app.sendAnonymousTelemetry": true } },
    });
    await resetRow(page.container, "app.sendAnonymousTelemetry");
    expect(ops(page.provider, "cmux.settings.reset")).toEqual([{ key: "app.sendAnonymousTelemetry" }]);
  });
});
