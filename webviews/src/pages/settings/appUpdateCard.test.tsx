// Updates > App Update: the card shows the host's update status (host lists `app_update`), follows
// it live, draws the download's bar, and its buttons send cmux.settings.app_update.run. A host
// with no updater shows no card.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import type { AppUpdateState, ClassicSwitch, PreviousBuild } from "./ops";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="app-update"]');
const downloading: AppUpdateState = {
  title: "App Update",
  phase: "downloading",
  status: "Downloading Update",
  detail: "57.3 MB of 257.1 MB · 22%",
  progress: 0.22,
  actions: [{ id: "cancel_download", title: "Cancel", prominent: false }],
};
const ready: AppUpdateState = {
  ...downloading,
  phase: "ready",
  status: "Update Ready",
  detail: null,
  progress: undefined,
  actions: [{ id: "install", title: "Restart to Update", prominent: true }],
};

async function show(state: AppUpdateState | null) {
  const page = await renderPage({ path: "/settings/updates" });
  await act(async () => page.provider.setHost({ ...page.provider.host, app_update: state }));
  await settle();
  return page;
}

test("no updater: no card", async () => {
  const page = await show(null);
  expect(card(page.container)).toBeNull();
  page.unmount();
});

test("a download shows its bytes, its bar and Cancel", async () => {
  const page = await show(downloading);
  const element = card(page.container)!;
  expect(element.dataset.phase).toBe("downloading");
  expect(element.textContent).toContain("57.3 MB of 257.1 MB");
  const bar = element.querySelector<HTMLProgressElement>("[data-app-update-progress]")!;
  expect(bar.value).toBe(22);
  expect(element.querySelector('[data-app-update="cancel_download"]')).not.toBeNull();
  page.unmount();
});

test("the staged update offers one Restart to Update, which sends install", async () => {
  const page = await show(downloading);
  await act(async () => page.provider.setHost({ ...page.provider.host, app_update: ready }));
  await settle();
  const element = card(page.container)!;
  expect(element.querySelector("[data-app-update-progress]")).toBeNull();
  const restart = element.querySelector<HTMLButtonElement>('[data-app-update="install"]')!;
  expect(restart.textContent).toBe("Restart to Update");
  await act(async () => restart.click());
  await settle();
  expect(page.provider.log).toContainEqual({ op: "cmux.settings.app_update.run", params: { action: "install" } });
  page.unmount();
});

test("a staged update lists what's in it, grouped by area, each PR linked with its number and author", async () => {
  const page = await show({
    ...ready,
    prs: {
      title: "What's in this build",
      other: "Other",
      internalCount: 1,
      groups: [
        {
          area: "Mac app",
          items: [
            {
              pr: 12,
              title: "Pinned tabs keep their order",
              author: "lawrence",
              url: "https://github.com/manaflow-ai/cmux/pull/12",
              build: "999",
            },
            {
              pr: 11,
              title: "Rows fade on hover",
              author: "austin",
              url: "https://github.com/manaflow-ai/cmux/pull/11",
              build: "998",
            },
          ],
        },
        {
          area: null,
          items: [
            {
              pr: 10,
              title: "Faster cold start",
              author: null,
              url: "https://github.com/manaflow-ai/cmux/pull/10",
              build: "998",
            },
          ],
        },
      ],
    },
  });
  const list = card(page.container)!.querySelector<HTMLDetailsElement>("[data-app-update-prs]")!;
  expect(list.querySelector("summary")!.textContent).toBe("What's in this build (3)");
  const areas = [...list.querySelectorAll<HTMLElement>("[data-app-update-prs-area]")];
  expect(areas.map((area) => area.dataset.appUpdatePrsArea)).toEqual(["Mac app", ""]);
  expect(areas[0].querySelector("h4")!.textContent).toBe("Mac app");
  const link = areas[0].querySelector<HTMLAnchorElement>('[data-app-update-pr="12"]')!;
  expect(link.getAttribute("href")).toBe("https://github.com/manaflow-ai/cmux/pull/12");
  expect(link.parentElement!.textContent).toBe("Pinned tabs keep their order #12 · lawrence");
  expect(areas[1].querySelector("h4")!.textContent).toBe("Other");
  expect(areas[1].textContent).toContain("Faster cold start #10");
  page.unmount();
});

test("no PRs: no list", async () => {
  const page = await show(ready);
  expect(card(page.container)!.querySelector("[data-app-update-prs]")).toBeNull();
  page.unmount();
});

const previous: PreviousBuild = {
  build: "3418",
  version: "1.0.0-nightly.3418",
  date: "2026-11-20",
  commit: "d7ce54c2",
  commit_url: "https://github.com/manaflow-ai/cmux/commit/d7ce54c2",
  title: "Go Back to Previous Build",
  action: "Go Back",
  detail: "Restarts once into 1.0.0-nightly.3418, kept on this Mac. Settings and sessions stay.",
  build_label: "Build 3418",
  refusal: null,
};

async function showPrevious(kept: PreviousBuild | null, refusal?: string, on = true) {
  const page = await renderPage({
    path: "/settings/updates",
    mock: { previousBuild: kept, previousBuildRefusal: refusal, values: { "labs.previousBuild": on } },
  });
  await act(async () => page.provider.setHost({ ...page.provider.host, app_update: ready }));
  await settle();
  return page;
}

test("Go Back to Previous Build names the kept build and sends rollback with its number", async () => {
  const page = await showPrevious(previous);
  const row = card(page.container)!.querySelector<HTMLElement>('[data-previous-build="3418"]')!;
  expect(row.textContent).toContain("Build 3418");
  expect(row.textContent).toContain("2026-11-20");
  expect(row.querySelector<HTMLAnchorElement>("[data-previous-build-commit]")!.href).toContain("d7ce54c2");
  const go = row.querySelector<HTMLButtonElement>("[data-previous-build-go]")!;
  expect(go.disabled).toBe(false);
  await act(async () => go.click());
  await settle();
  expect(page.provider.log).toContainEqual({ op: "cmux.settings.app_update.rollback", params: { build: "3418" } });
  page.unmount();
});

test("a rollback the host would refuse: Go Back is off and the reason shows", async () => {
  const page = await showPrevious({ ...previous, refusal: "1.0.0-nightly.3418 cannot read the sessions store." });
  const row = card(page.container)!.querySelector<HTMLElement>("[data-previous-build]")!;
  expect(row.querySelector<HTMLButtonElement>("[data-previous-build-go]")!.disabled).toBe(true);
  expect(row.querySelector("[data-previous-build-refusal]")!.textContent).toContain("cannot read the sessions store");
  page.unmount();
});

test("a refusal at click time shows under the row and the button comes back", async () => {
  const page = await showPrevious(previous, "Another switch is already running.");
  const row = card(page.container)!.querySelector<HTMLElement>("[data-previous-build]")!;
  await act(async () => row.querySelector<HTMLButtonElement>("[data-previous-build-go]")!.click());
  await settle();
  expect(row.querySelector("[data-previous-build-refusal]")!.textContent).toContain(
    "Another switch is already running.",
  );
  expect(row.querySelector<HTMLButtonElement>("[data-previous-build-go]")!.disabled).toBe(false);
  page.unmount();
});

test("nothing kept: no Go Back row", async () => {
  const page = await showPrevious(null);
  expect(card(page.container)!.querySelector("[data-previous-build]")).toBeNull();
  page.unmount();
});

test("the schedule shows Last Updated inline in the hero and omits Next Check", async () => {
  const page = await show({
    ...ready,
    schedule: [
      { id: "lastUpdated", label: "Last Updated", value: "Today at 9:12 PM" },
      { id: "nextCheck", label: "Next Check", value: "Soon" },
    ],
  });
  const element = card(page.container)!;
  expect(element.querySelector('[data-app-update-schedule="lastUpdated"]')?.textContent).toBe("Today at 9:12 PM");
  expect(element.querySelector('[data-app-update-schedule="nextCheck"]')).toBeNull();
  expect(element.textContent).toContain("Last Updated");
  page.unmount();
});

test("no schedule: no schedule rows", async () => {
  const page = await show(ready);
  expect(card(page.container)!.querySelector("[data-app-update-schedule]")).toBeNull();
  page.unmount();
});

test("labs.previousBuild off (the default): no Go Back row even with a kept build", async () => {
  const page = await showPrevious(previous, undefined, false);
  expect(card(page.container)!.querySelector("[data-previous-build]")).toBeNull();
  page.unmount();
});

const classic: ClassicSwitch = {
  version: "0.65.2",
  title: "Switch to cmux Classic",
  detail: "Replaces this app with cmux Classic 0.65.2. Your Classic workspaces come back as you left them.",
  action: "Switch to Classic",
  refusal: null,
};

async function showClassic(row: ClassicSwitch | null, answer?: string) {
  const page = await renderPage({ path: "/settings/updates", mock: { classicSwitch: row, classicSwitchAnswer: answer } });
  await act(async () => page.provider.setHost({ ...page.provider.host, app_update: ready }));
  await settle();
  return page;
}

test("Switch to cmux Classic: the row shows without the Labs row and its button sends switch_classic", async () => {
  const page = await showClassic(classic);
  const row = card(page.container)!.querySelector<HTMLElement>('[data-classic-switch="0.65.2"]')!;
  expect(row.textContent).toContain("Switch to cmux Classic");
  expect(row.textContent).toContain("cmux Classic 0.65.2");
  const go = row.querySelector<HTMLButtonElement>("[data-classic-switch-go]")!;
  expect(go.disabled).toBe(false);
  await act(async () => go.click());
  await settle();
  expect(page.provider.log).toContainEqual({ op: "cmux.settings.app_update.switch_classic", params: {} });
  expect(row.querySelector("[data-classic-switch-refusal]")).toBeNull();
  page.unmount();
});

test("an app that did not replace Classic: no Switch to cmux Classic row", async () => {
  const page = await showClassic(null);
  expect(card(page.container)!.querySelector("[data-classic-switch]")).toBeNull();
  page.unmount();
});

test("a switch the host would refuse: the button is off and the reason shows", async () => {
  const page = await showClassic({ ...classic, refusal: "This build doesn't get updates, so it can't switch builds." });
  const row = card(page.container)!.querySelector<HTMLElement>("[data-classic-switch]")!;
  expect(row.querySelector<HTMLButtonElement>("[data-classic-switch-go]")!.disabled).toBe(true);
  expect(row.querySelector("[data-classic-switch-refusal]")!.textContent).toContain("can't switch builds");
  page.unmount();
});

test("the dialog's Cancel brings the button back with no reason; a failed switch shows why", async () => {
  const cancelled = await showClassic(classic, "cancelled");
  const row = card(cancelled.container)!.querySelector<HTMLElement>("[data-classic-switch]")!;
  await act(async () => row.querySelector<HTMLButtonElement>("[data-classic-switch-go]")!.click());
  await settle();
  expect(row.querySelector<HTMLButtonElement>("[data-classic-switch-go]")!.disabled).toBe(false);
  expect(row.querySelector("[data-classic-switch-refusal]")).toBeNull();
  cancelled.unmount();

  const failed = await showClassic(classic, "Couldn't switch to cmux Classic: it didn't download.");
  const failedRow = card(failed.container)!.querySelector<HTMLElement>("[data-classic-switch]")!;
  await act(async () => failedRow.querySelector<HTMLButtonElement>("[data-classic-switch-go]")!.click());
  await settle();
  expect(failedRow.querySelector("[data-classic-switch-refusal]")!.textContent).toContain("Couldn't switch to cmux Classic");
  expect(failedRow.querySelector<HTMLButtonElement>("[data-classic-switch-go]")!.disabled).toBe(false);
  failed.unmount();
});

test("a stable build ignores the nightly default setting, hides Nightly in the hero, and locks the channel row", async () => {
  const page = await renderPage({
    path: "/settings/updates",
    mock: { values: { "updates.channel": "canary" } },
  });
  await act(async () =>
    page.provider.setHost({
      ...page.provider.host,
      app_update: {
        title: "App Update",
        phase: "idle",
        status: "You have 2.0.0 (117).",
        detail: null,
        track: "stable",
        supports_rings: false,
        channel_locked_label: "Stable",
        channel_locked_reason: "This build follows the fixed stable feed.",
        actions: [{ id: "check", title: "Check Now", prominent: false }],
      },
    }),
  );
  await settle();
  const element = card(page.container)!;
  expect(element.querySelector(".update-hero-title")?.textContent).toContain("cmux");
  expect(element.querySelector(".update-hero-title")?.textContent).not.toContain("Nightly");
  expect(element.querySelector("[data-channel]")?.getAttribute("data-channel")).toBe("stable");
  const channelRow = page.container.querySelector<HTMLElement>('[data-row-key="updates.channel"]')!;
  expect(channelRow.hasAttribute("data-channel-locked")).toBe(true);
  expect(channelRow.textContent).toContain("This build follows the fixed stable feed.");
  const rowControl = channelRow.querySelector<HTMLElement>(".row-control")!;
  expect(rowControl.textContent).toContain("Stable");
  expect(rowControl.textContent).not.toContain("Nightly");
  expect(rowControl.textContent).not.toContain("Canary");
  const control = channelRow.querySelector<HTMLElement>("button, select, input")!;
  expect(control.hasAttribute("disabled") || control.getAttribute("aria-disabled") === "true").toBe(true);

  await act(async () => {
    channelRow
      .querySelector(".row-title")!
      .dispatchEvent(new window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 60 }));
  });
  const resetItem = [...document.querySelectorAll<HTMLButtonElement>("[role=menuitem]")].find(
    (item) => item.textContent === "Reset to Default",
  )!;
  expect(resetItem.disabled).toBe(true);
  page.unmount();
});

test("an RC build shows Release Candidate in the locked channel control instead of Stable", async () => {
  const page = await renderPage({
    path: "/settings/updates",
    mock: { values: { "updates.channel": "nightly" } },
  });
  await act(async () =>
    page.provider.setHost({
      ...page.provider.host,
      app_update: {
        title: "App Update",
        phase: "idle",
        status: "You have 2.0.0-rc.1 (118).",
        detail: null,
        track: "rc",
        supports_rings: false,
        channel_locked_label: "Release Candidate",
        channel_locked_reason: "This build follows the fixed release candidate feed.",
        actions: [{ id: "check", title: "Check Now", prominent: false }],
      },
    }),
  );
  await settle();
  const element = card(page.container)!;
  expect(element.querySelector(".update-hero-title")?.textContent).toContain("cmux RC");
  expect(element.querySelector("[data-channel]")?.getAttribute("data-channel")).toBe("rc");
  const channelRow = page.container.querySelector<HTMLElement>('[data-row-key="updates.channel"]')!;
  expect(channelRow.hasAttribute("data-channel-locked")).toBe(true);
  const rowControl = channelRow.querySelector<HTMLElement>(".row-control")!;
  expect(rowControl.textContent).toContain("Release Candidate");
  expect(rowControl.textContent).not.toContain("Stable");
  const control = channelRow.querySelector<HTMLElement>("button, select, input")!;
  expect(control.hasAttribute("disabled") || control.getAttribute("aria-disabled") === "true").toBe(true);
  page.unmount();
});

test("a newer-than-latest check shows the host status instead of Up to date", async () => {
  const page = await show({
    title: "App Update",
    phase: "newer_than_latest",
    status: "Newer Than Latest Release",
    detail: "You have 2.0.0 (117); the latest on this feed is 0.65.2.",
    track: "stable",
    supports_rings: false,
    actions: [{ id: "check", title: "Check Now", prominent: false }],
  });
  const element = card(page.container)!;
  expect(element.textContent).toContain("Newer Than Latest Release");
  expect(element.textContent).toContain("0.65.2");
  expect(element.textContent).not.toContain("Up to date");
  page.unmount();
});
