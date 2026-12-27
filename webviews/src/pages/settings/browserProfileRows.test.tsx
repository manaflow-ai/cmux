// Settings > Browser Profiles: a row shows it opens (chevron, aria-expanded, keyboard focus), the
// profile new tabs open in carries a Default badge (not whichever one is named "Default"), any other
// can become it (Set as Default, the space default the new-tab cascade reads), the built-in one has
// no Delete, the Icon field says what it takes and opens the app's picker, and the actions wrap.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

const lastRun = (page: Awaited<ReturnType<typeof renderPage>>) =>
  page.provider.log.filter((entry) => entry.op === "cmux.app.action.run").at(-1)?.params;

test("each profile row is a disclosure button with a chevron that opens its editor", async () => {
  const page = await renderPage({ path: "/settings/browser" });
  const row = page.container.querySelector<HTMLElement>('[data-profile="p-work"]')!;
  const toggle = row.querySelector<HTMLButtonElement>("button.host-toggle")!;
  expect(toggle.getAttribute("aria-expanded")).toBe("false");
  expect(toggle.querySelector(".host-toggle-chevron")).not.toBeNull();
  await act(async () => toggle.click());
  expect(toggle.getAttribute("aria-expanded")).toBe("true");
  const form = row.querySelector<HTMLElement>(".host-form")!;
  expect(toggle.getAttribute("aria-controls")).toBe(form.id);
  page.unmount();
});

test("the Default badge marks the profile new tabs open in, and Set as Default moves it", async () => {
  const page = await renderPage({ path: "/settings/browser" });
  const badged = () =>
    [...page.container.querySelectorAll<HTMLElement>("[data-profile]")]
      .filter((row) => row.querySelector("[data-default-badge]"))
      .map((row) => row.dataset.profile);
  expect(badged()).toEqual(["p-default"]);
  const work = page.container.querySelector<HTMLElement>('[data-profile="p-work"]')!;
  await act(async () => work.querySelector<HTMLButtonElement>(".host-toggle")!.click());
  await act(async () => work.querySelector<HTMLButtonElement>("[data-set-default]")!.click());
  await settle();
  expect(lastRun(page)).toEqual({
    action: "browserProfile.setSpaceDefault",
    args: {},
    target: "browser-profile:p-work",
  });
  expect(badged()).toEqual(["p-work"]);
  // The new-tab profile offers no Set as Default; the built-in one does again, and clears the space's pick.
  expect(work.querySelector("[data-set-default]")).toBeNull();
  const builtIn = page.container.querySelector<HTMLElement>('[data-profile="p-default"]')!;
  await act(async () => builtIn.querySelector<HTMLButtonElement>(".host-toggle")!.click());
  await act(async () => builtIn.querySelector<HTMLButtonElement>("[data-set-default]")!.click());
  await settle();
  expect(lastRun(page)).toEqual({
    action: "browserProfile.clearSpaceDefault",
    args: {},
    target: "browser-profile:p-default",
  });
  expect(badged()).toEqual(["p-default"]);
  page.unmount();
});

test("the badge follows the app's answer, not the profile named Default", async () => {
  const page = await renderPage({
    path: "/settings/browser",
    setup: (provider) => {
      provider.host = {
        ...provider.host,
        browser_profiles: [
          {
            id: "default",
            name: "Default",
            color: null,
            icon: null,
            is_default: true,
            is_new_tab_default: false,
            source: null,
          },
          {
            id: "p-a",
            name: "Agents",
            color: null,
            icon: null,
            is_default: false,
            is_new_tab_default: true,
            source: null,
          },
        ],
      };
    },
  });
  const badge = page.container.querySelectorAll("[data-default-badge]");
  expect(badge.length).toBe(1);
  expect(badge[0]!.closest<HTMLElement>("[data-profile]")!.dataset.profile).toBe("p-a");
  page.unmount();
});

test("only a profile other than the built-in one can be deleted, through the app's confirming action", async () => {
  const page = await renderPage({ path: "/settings/browser" });
  const builtIn = page.container.querySelector<HTMLElement>('[data-profile="p-default"]')!;
  await act(async () => builtIn.querySelector<HTMLButtonElement>(".host-toggle")!.click());
  expect(builtIn.querySelector("[data-delete-profile]")).toBeNull();
  const work = page.container.querySelector<HTMLElement>('[data-profile="p-work"]')!;
  await act(async () => work.querySelector<HTMLButtonElement>(".host-toggle")!.click());
  await act(async () => work.querySelector<HTMLButtonElement>("[data-delete-profile]")!.click());
  await settle();
  expect(lastRun(page)).toEqual({ action: "browserProfile.delete", args: {}, target: "browser-profile:p-work" });
  page.unmount();
});

test("the Icon field says what it takes and Choose… opens the app's icon picker", async () => {
  const page = await renderPage({ path: "/settings/browser" });
  const work = page.container.querySelector<HTMLElement>('[data-profile="p-work"]')!;
  await act(async () => work.querySelector<HTMLButtonElement>(".host-toggle")!.click());
  const field = work.querySelector<HTMLInputElement>('input[aria-label="Icon"]')!;
  expect(field.placeholder).toBe("Emoji or SF Symbol name");
  await act(async () => work.querySelector<HTMLButtonElement>("[data-choose-icon]")!.click());
  await settle();
  // No icon argument: the app's setIcon opens its picker.
  expect(lastRun(page)).toEqual({ action: "browserProfile.setIcon", args: {}, target: "browser-profile:p-work" });
  page.unmount();
});

test("the row shows keyboard focus, and the profile actions wrap instead of clipping", () => {
  const css = readFileSync(new URL("./styles.css", import.meta.url), "utf8");
  expect(css).toMatch(/\.host-toggle:focus-visible\s*\{[^}]*outline:/);
  expect(css).toMatch(/\.profile-actions\s*\{[^}]*flex-wrap:\s*wrap/);
  expect(css).toMatch(/\.host-toggle\[aria-expanded="true"\] \.host-toggle-chevron\s*\{[^}]*rotate:\s*0deg/);
});
