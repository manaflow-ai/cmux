import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, renderPage, rowElement } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

describe("NotificationPreview", () => {
  test("renders live banner, Dock unread badge, and workspace attention preview on Notifications", async () => {
    page = await renderPage({ path: "/settings/notifications" });
    const preview = page.container.querySelector("[data-notification-preview]");
    expect(preview).not.toBeNull();
    expect(preview?.querySelector("[data-notif-dock-badge]")?.textContent).toBe("3");
    expect(preview?.querySelector("[data-notif-preview-text]")?.textContent).toContain("Finished refactoring");

    const pill = page.container.querySelector<HTMLElement>("[data-notif-ws-pill]")!;
    // Unset notifications.attention.color falls back to Theme Accent (AttentionHighlightLook.defaultColor)
    expect(pill.getAttribute("data-ring-color")).toBe("theme-accent");
    expect(pill.style.getPropertyValue("--notif-ring-color")).toBe("");
    // Sidebar unread dot uses real cmux notification blue (--cmux-status-unread / #3982f5)
    expect(pill.style.getPropertyValue("--notif-unread-color")).toBe("var(--cmux-status-unread, #3982f5)");

    // Toggle Dock unread badge OFF and verify badge disappears immediately
    const badgeSwitch = rowElement(page.container, "notifications.dockBadge").querySelector<HTMLButtonElement>(
      '[role="switch"]',
    )!;
    await click(badgeSwitch);
    expect(page.container.querySelector("[data-notif-dock-badge]")).toBeNull();
    expect(page.container.querySelector("[data-notif-aside-caption]")?.textContent).toContain("No Dock badge");

    // Set Show message previews to Never and verify private preview copy
    const previewSelect = rowElement(page.container, "notifications.showPreviews").querySelector<HTMLSelectElement>(
      "select",
    )!;
    await changeValue(previewSelect, "never");
    expect(page.container.querySelector("[data-notif-preview-text]")?.textContent).toBe("New notification");
  });

  test("reflects custom notifications.attention.color live alongside ring style and glow mark", async () => {
    page = await renderPage({
      path: "/settings/notifications",
      mock: {
        values: {
          "notifications.desktop": "never",
          "notifications.attention.style": "pulse",
          "notifications.attention.color": "#3b82f6",
          "notifications.attention.mark": "glow",
          "notifications.sound": "none",
        },
      },
    });
    expect(page.container.querySelector("[data-notif-banner]")?.hasAttribute("data-off")).toBe(true);
    expect(page.container.querySelector("[data-notif-banner-meta]")?.textContent).toContain("Banners off");
    expect(page.container.querySelector("[data-notif-banner-meta]")?.textContent).toContain("Sound muted");

    const pill = page.container.querySelector<HTMLElement>("[data-notif-ws-pill]")!;
    expect(pill.getAttribute("data-ring")).toBe("pulse");
    expect(pill.getAttribute("data-mark")).toBe("glow");
    expect(pill.getAttribute("data-ring-color")).toBe("#3B82F6");
    expect(pill.style.getPropertyValue("--notif-ring-color")).toBe("#3B82F6");
    expect(page.container.querySelector("[data-notif-aside-caption]")?.textContent).toContain("#3B82F6");
    expect(page.container.querySelector("[data-notif-ws-dot]")).toBeNull();
  });
});
