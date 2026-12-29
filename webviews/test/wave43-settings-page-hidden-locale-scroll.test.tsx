// l10n-allow-file: regression test for SettingsPage hidden-tab locale-change scroll restore.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "../src/pages/settings/testDom";
import type { Rendered } from "../src/pages/settings/testing";

const restore = installDom();
afterAll(() => restore());

const { renderPage } = await import("../src/pages/settings/testing");
const { installCatalog, setLocale } = await import("../src/pages/settings/strings");

let page: Rendered | null = null;
afterEach(() => {
  Object.defineProperty(navigator, "languages", { configurable: true, get: () => ["en"] });
  setLocale("en");
  page?.unmount();
  page = null;
});

test("SettingsPage defers scroll offset restoration on hidden locale change and restores once visible", async () => {
  let hidden = false;
  Object.defineProperty(document, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  installCatalog({ ja: {} });

  page = await renderPage({ path: "/settings/general" });
  const content = document.querySelector<HTMLElement>(".settings .content")!;
  const sidebar = document.querySelector<HTMLElement>(".settings .sidebar-scroll-viewport")!;
  expect(content).toBeTruthy();
  expect(sidebar).toBeTruthy();
  content.scrollTop = 10;
  sidebar.scrollTop = 5;
  // A no-op languagechange that resolves to the same locale must not freeze stale scroll offsets.
  await act(async () => {
    window.dispatchEvent(new Event("languagechange"));
  });

  content.scrollTop = 240;
  sidebar.scrollTop = 95;

  // Hide the tab and switch app language via languagechange (remounts RouterProvider under the new key).
  hidden = true;
  document.dispatchEvent(new Event("visibilitychange"));
  Object.defineProperty(navigator, "languages", { configurable: true, get: () => ["ja"] });
  await act(async () => {
    window.dispatchEvent(new Event("languagechange"));
  });

  const remountedContent = document.querySelector<HTMLElement>(".settings .content")!;
  const remountedSidebar = document.querySelector<HTMLElement>(".settings .sidebar-scroll-viewport")!;
  expect(remountedContent).not.toBe(content);
  expect(remountedContent.scrollTop).toBe(0);
  expect(remountedSidebar.scrollTop).toBe(0);

  // Becoming visible restores both preserved scroll offsets.
  hidden = false;
  await act(async () => {
    document.dispatchEvent(new Event("visibilitychange"));
  });
  expect(remountedContent.scrollTop).toBe(240);
  expect(remountedSidebar.scrollTop).toBe(95);
});
