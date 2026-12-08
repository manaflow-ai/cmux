// The Ghostty config diagnostics are not a Settings card (2026-12-08: "what is the point of this?"):
// Terminal draws no "Not Applied from Your Ghostty Config" group, even when a host still sends the
// old `ghostty_diagnostics` list. The app logs the lines cmux does not apply, and
// `cmux ghostty diagnostics` prints them on demand.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { CATEGORY_CARDS } from "./categories";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

test("no Settings category places a Ghostty diagnostics card", () => {
  expect(CATEGORY_CARDS as readonly string[]).not.toContain("ghosttyDiagnostics");
});

test("Terminal shows no Ghostty diagnostics group, even from an older host's list", async () => {
  const page = await renderPage({ path: "/settings/terminal" });
  const old = {
    kind: "keybind-action",
    name: "toggle_quick_terminal",
    file: "~/.config/ghostty/config",
    line: 2,
    reason: "later",
    replacement: null,
  };
  await act(async () => page.provider.setHost({ ...page.provider.host, ghostty_diagnostics: [old] } as typeof page.provider.host));
  await settle();
  expect(page.container.querySelector('[data-card="ghostty-diagnostics"]')).toBeNull();
  expect(page.container.textContent).not.toContain("Not Applied from Your Ghostty Config");
  expect(page.container.textContent).not.toContain("toggle_quick_terminal");
  page.unmount();
});
