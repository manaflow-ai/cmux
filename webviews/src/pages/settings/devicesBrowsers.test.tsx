// Settings > Devices' "Allow my signed-in browsers": off by default, it says what a browser can do here and which
// account it applies to, sends one `cmux.settings.devices.join_consent` per press, and shows only the host's answer
// (acpmux's record). Its group is the host's `devices_browsers`, shown whether or not this Mac is on a team.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { mockDevicesBrowsers, mockDevicesJoin } from "./mockProvider";

const restore = installDom();
afterAll(() => restore());
const { changeValue, renderPage, settle } = await import("./testing");

const SURFACE = "signedInBrowsers";
const group = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-devices-group="browsers"]');
const toggle = (container: HTMLElement) =>
  group(container)!.querySelector<HTMLButtonElement>(`[data-devices-join-consent="${SURFACE}"] [role="switch"]`)!;
const checked = (container: HTMLElement) => toggle(container).getAttribute("aria-checked");
type Page = Awaited<ReturnType<typeof renderPage>>;
const sent = (page: Page) =>
  page.provider.log.filter((entry) => entry.op === "cmux.settings.devices.join_consent").map((entry) => entry.params);

test("before the host's first read there is no browsers group", async () => {
  const page = await renderPage({ path: "/settings/devices" });
  await settle();
  expect(group(page.container)).toBeNull();
  page.unmount();
});

test("it starts off, names the account and says what a browser can do, with no team group needed", async () => {
  const page = await renderPage({ path: "/settings/devices", mock: { devicesBrowsers: mockDevicesBrowsers } });
  await settle();
  expect(checked(page.container)).toBe("false");
  expect(group(page.container)!.querySelector("[data-devices-join]")!.textContent).toBe(
    "For browsers signed in as you@example.com",
  );
  expect(group(page.container)!.textContent).toContain("everything you can do on this Mac");
  expect(page.container.querySelector('[data-devices-group="join"]')).toBeNull();
  page.unmount();
});

test("each press sends one write for this surface alone, and the switch shows the host's answer", async () => {
  const page = await renderPage({
    path: "/settings/devices",
    mock: { devicesJoin: mockDevicesJoin, devicesBrowsers: mockDevicesBrowsers },
  });
  await settle();
  await act(async () => toggle(page.container).click());
  await settle();
  expect(checked(page.container)).toBe("true");
  await act(async () => toggle(page.container).click());
  await settle();
  expect(checked(page.container)).toBe("false");
  expect(sent(page)).toEqual([
    { surface: SURFACE, on: true },
    { surface: SURFACE, on: false },
  ]);
  const team = [...page.container.querySelectorAll('[data-devices-group="join"] [role="switch"]')];
  expect(team.map((item) => item.getAttribute("aria-checked"))).toEqual(["false", "false", "false"]);
  page.unmount();
});

test("a write the host refuses leaves the switch as acpmux has it and says why", async () => {
  const page = await renderPage({
    path: "/settings/devices",
    mock: { devicesBrowsers: mockDevicesBrowsers },
    setup: (provider) => {
      provider.joinConsentReplyError = "Still off: Touch ID was cancelled.";
    },
  });
  await settle();
  await act(async () => toggle(page.container).click());
  await settle();
  expect(checked(page.container)).toBe("false");
  expect(group(page.container)!.querySelector('[role="alert"]')?.textContent).toBe(
    "Still off: Touch ID was cancelled.",
  );
  page.unmount();
});

test("on a Mac that is not joined the group says so and its switch does nothing", async () => {
  const joined = "This Mac is not joined to your cmux account, so browsers can't reach it.";
  const page = await renderPage({
    path: "/settings/devices",
    mock: { devicesBrowsers: { ...mockDevicesBrowsers, joined, known: false } },
  });
  await settle();
  expect(group(page.container)!.textContent).toContain(joined);
  expect(toggle(page.container).hasAttribute("disabled")).toBe(true);
  await act(async () => toggle(page.container).click());
  await settle();
  expect(sent(page)).toEqual([]);
  page.unmount();
});

test("while acpmux's record is unknown, Turn Off still sends the off, for browsers alone", async () => {
  const page = await renderPage({
    path: "/settings/devices",
    mock: {
      devicesJoin: mockDevicesJoin,
      devicesBrowsers: { ...mockDevicesBrowsers, known: false, revoke_all: "Turn Off", error: "Not read." },
    },
  });
  await settle();
  const off = group(page.container)!.querySelector<HTMLButtonElement>('[data-devices-join-action="revokeAll"]')!;
  expect(off.textContent).toBe("Turn Off");
  await act(async () => off.click());
  await settle();
  expect(sent(page)).toEqual([{ surface: SURFACE, on: false }]);
  page.unmount();
});

test("Settings search finds the switch, with and without the team's group, and draws only the group it matched", async () => {
  for (const devicesJoin of [undefined, mockDevicesJoin]) {
    const page = await renderPage({
      path: "/settings/general",
      mock: { devicesJoin, devicesBrowsers: mockDevicesBrowsers },
    });
    await settle();
    const search = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
    for (const query of ["signed-in browsers", "browser access", "Allow my signed-in browsers"]) {
      await changeValue(search, query);
      const hits = page.container.querySelectorAll(`[data-search-results] [data-row-key="devices.join.${SURFACE}"]`);
      expect(hits.length).toBeGreaterThan(0);
      expect(page.container.querySelector('[data-devices-group="join"]')).toBeNull();
    }
    page.unmount();
  }
});

test("a deep link reveals and focuses the switch", async () => {
  const page = await renderPage({
    path: `/settings/devices?focus=devices.join.${SURFACE}`,
    mock: { devicesBrowsers: mockDevicesBrowsers },
  });
  await settle();
  const active = document.activeElement as HTMLElement;
  expect(active.closest("[data-devices-join-consent]")?.getAttribute("data-devices-join-consent")).toBe(SURFACE);
  page.unmount();
});
