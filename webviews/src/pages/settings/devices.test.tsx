// Settings > Devices: the page draws the host's state (every text localized by the host) and sends
// each gesture as one `cmux.settings.devices.run`. Secondary actions (Copy fingerprint, Rename,
// Remove) live in the native row overflow menu, Cloud VMs are excluded from Other Devices, and
// relays are omitted.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { CloudMachine } from "../cloud/ops";
import { mockDevicesState } from "./mockProvider";
import { cloudMachinesQuery } from "./sectionQueries";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, click } = await import("./testing");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="devices"]')!;
const nonRefresh = <Run extends { action: string }>(runs: readonly Run[]) =>
  runs.filter((run) => run.action !== "refresh");

async function open() {
  const page = await renderPage({ path: "/settings/devices" });
  await settle();
  return page;
}

async function openDeviceMenu(row: HTMLElement) {
  await click(row.querySelector<HTMLButtonElement>("[data-menu]")!);
}

test("the card shows this Mac cleanly with no Connected badge and reads again when it opens", async () => {
  const page = await open();
  const element = card(page.container);
  expect(page.provider.deviceRuns[0]).toEqual({ action: "refresh" });
  // No redundant "Connected" pill badge when healthy.
  expect(element.querySelector("[data-devices-header]")).toBeNull();
  const self = element.querySelector<HTMLElement>('[data-devices-group="this"] [data-device="dev-mac-studio"]')!;
  expect(self.querySelector("[data-device-name]")!.textContent).toBe("Studio Mac");
  expect(self.querySelector("[data-device-badge]")).toBeNull();
  expect(self.textContent).toContain("Mac");
  // This Mac has no access picker of its own.
  expect(self.querySelector("[data-device-access]")).toBeNull();
  // No sign-in button while signed in, and no relays group.
  expect(element.querySelector('[data-devices-action="signIn"]')).toBeNull();
  expect(element.querySelector('[data-devices-group="relays"]')).toBeNull();
  page.unmount();
});

test("Mac rows expose Share or active View screen and omit disabled View screen on offline Macs", async () => {
  const page = await open();
  const self = card(page.container).querySelector<HTMLElement>('[data-device="dev-mac-studio"]')!;
  const share = self.querySelector<HTMLButtonElement>('[data-device-action="shareScreen"]')!;
  expect(share.getAttribute("aria-label")).toBe("Share");
  expect(share.textContent).toContain("Share");
  await click(share);
  const offline = card(page.container).querySelector<HTMLElement>('[data-device="dev-macbook"]')!;
  expect(offline.querySelector('[data-device-action="viewScreen"]')).toBeNull();
  expect(offline.querySelector('[data-device-action="shareScreen"]')).toBeNull();
  expect(offline.querySelector("[data-device-name]")!.textContent).toBe("MacBook Pro");
  // Online Mac exposes View screen.
  const state = mockDevicesState();
  await act(async () =>
    page.provider.setDevices({
      ...state,
      others: state.others.map((device) =>
        device.id === "dev-macbook"
          ? {
              ...device,
              online: true,
              presence: "Online",
              screenAction: { kind: "view", title: "View screen", disabled: false },
            }
          : device,
      ),
    }),
  );
  await settle();
  const onlineMac = card(page.container).querySelector<HTMLElement>('[data-device="dev-macbook"]')!;
  const view = onlineMac.querySelector<HTMLButtonElement>('[data-device-action="viewScreen"]')!;
  expect(view.textContent).toContain("View screen");
  page.unmount();
});

test("other devices show inline presence, exclude Cloud VMs, and send setAccess", async () => {
  const page = await open();
  const state = mockDevicesState();
  await act(async () =>
    page.provider.setDevices({
      ...state,
      others: [
        ...state.others,
        {
          ...state.others[1]!,
          id: "cloud-vm-1",
          name: "cmux-cloud-us-west",
          kind: "cloud",
        },
      ],
    }),
  );
  await settle();
  const element = card(page.container);
  const others = element.querySelector<HTMLElement>('[data-devices-group="others"]')!;
  // Cloud VMs are excluded from Settings > Devices.
  expect(others.querySelector('[data-device="cloud-vm-1"]')).toBeNull();
  const phone = others.querySelector<HTMLElement>('[data-device="dev-iphone"]')!;
  const laptop = others.querySelector<HTMLElement>('[data-device="dev-macbook"]')!;
  expect(phone.querySelector('[data-device-presence="online"]')!.textContent).toBe("Online");
  expect(laptop.querySelector('[data-device-presence="offline"]')!.textContent).toBe("Offline · seen 5 minutes ago");
  expect(laptop.querySelector("[data-device-shares]")!.textContent).toBe("Shares Mac Screen");
  const select = phone.querySelector<HTMLSelectElement>("[data-device-access] select")!;
  expect(select.value).toBe("full");
  expect([...select.options].map((option) => option.textContent)).toEqual([
    "No access",
    "Ask each time",
    "View only",
    "Full control",
  ]);
  await changeValue(select, "view");
  expect(nonRefresh(page.provider.deviceRuns)).toEqual([{ action: "setAccess", id: "dev-iphone", scope: "view" }]);
  expect(
    card(page.container).querySelector<HTMLSelectElement>('[data-device="dev-iphone"] [data-device-access] select')!
      .value,
  ).toBe("view");
  page.unmount();
});

test("overflow menu Copy fingerprint, Rename, and Remove work with no trailing ellipses", async () => {
  const page = await open();
  const self = card(page.container).querySelector<HTMLElement>('[data-device="dev-mac-studio"]')!;
  await openDeviceMenu(self);
  const copyItem = document.querySelector<HTMLElement>('[data-value="copyFingerprint"]')!;
  expect(copyItem.textContent).toBe("Copy fingerprint");
  const renameItem = document.querySelector<HTMLElement>('[data-value="rename"]')!;
  const removeItem = document.querySelector<HTMLElement>('[data-value="remove"]')!;
  expect(renameItem.textContent).toBe("Rename");
  expect(removeItem.textContent).toBe("Remove");
  await click(copyItem);
  expect(page.provider.clipboard).toBe("1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f809");

  const phone = () => card(page.container).querySelector<HTMLElement>('[data-device="dev-iphone"]')!;
  await openDeviceMenu(phone());
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="rename"]')!);
  const field = phone().querySelector<HTMLInputElement>("[data-device-rename] input")!;
  expect(field.value).toBe("Aziz's iPhone");
  await changeValue(field, "  Pocket  ");
  await click(phone().querySelector('[data-device-action="saveName"]')!);
  expect(nonRefresh(page.provider.deviceRuns)).toEqual([{ action: "rename", id: "dev-iphone", name: "Pocket" }]);
  expect(phone().querySelector("[data-device-name]")!.textContent).toBe("Pocket");
  expect(phone().querySelector("[data-device-rename]")).toBeNull();

  const laptop = () => card(page.container).querySelector<HTMLElement>('[data-device="dev-macbook"]');
  await openDeviceMenu(laptop()!);
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!);
  const confirm = laptop()!.querySelector<HTMLElement>("[data-devices-confirm]")!;
  expect(confirm.textContent).toContain("Remove MacBook Pro?");
  await click(confirm.querySelector('[data-devices-confirm-action="cancel"]')!);
  expect(laptop()!.querySelector("[data-devices-confirm]")).toBeNull();
  await openDeviceMenu(laptop()!);
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!);
  await click(laptop()!.querySelector('[data-devices-confirm-action="confirm"]')!);
  expect(nonRefresh(page.provider.deviceRuns).at(-1)).toEqual({ action: "remove", id: "dev-macbook" });
  expect(laptop()).toBeNull();
  page.unmount();
});

test("the sharing switch sends setSharing and Allowed matches Computer Use checkmark style", async () => {
  const page = await open();
  const group = () => card(page.container).querySelector<HTMLElement>('[data-devices-group="sharing"]')!;
  const granted = group().querySelector<HTMLElement>('[data-devices-permission="screenRecording"]')!;
  expect(granted.textContent).toContain("Allowed");
  expect(granted.querySelector('.computer-use-status-text[data-granted="true"]')).not.toBeNull();
  expect(granted.querySelector(".devices-status-pill")).toBeNull();
  expect(granted.querySelector("button")).toBeNull();
  await click(
    group().querySelector('[data-devices-permission="accessibility"] [data-devices-action="openPermission"]')!,
  );
  expect(nonRefresh(page.provider.deviceRuns)).toEqual([{ action: "openPermission", id: "accessibility" }]);
  const toggle = group().querySelector<HTMLButtonElement>('[data-devices-sharing] [role="switch"]')!;
  expect(toggle.getAttribute("aria-checked")).toBe("true");
  await click(toggle);
  expect(nonRefresh(page.provider.deviceRuns).at(-1)).toEqual({ action: "setSharing", on: false });
  expect(group().querySelector("[data-devices-permission]")).toBeNull();
  expect(group().querySelector('[role="switch"]')!.getAttribute("aria-checked")).toBe("false");
  page.unmount();
});

test("the agents switch is off by default and sends setAgentsMayShare", async () => {
  const page = await open();
  const row = () =>
    card(page.container).querySelector<HTMLElement>('[data-devices-group="sharing"] [data-devices-agents]')!;
  expect(row().textContent).toContain("My agents can turn screen sharing and control on my machines");
  const toggle = () => row().querySelector<HTMLButtonElement>('[role="switch"]')!;
  expect(toggle().getAttribute("aria-checked")).toBe("false");
  await click(toggle());
  expect(nonRefresh(page.provider.deviceRuns).at(-1)).toEqual({ action: "setAgentsMayShare", on: true });
  expect(toggle().getAttribute("aria-checked")).toBe("true");
  page.unmount();
});

test("recent activity renders cleanly in a card when history entries exist", async () => {
  const page = await open();
  const history = card(page.container).querySelector<HTMLElement>('[data-devices-group="history"]')!;
  expect(history).not.toBeNull();
  const ended = history.querySelector<HTMLElement>('[data-history="h3"]')!;
  expect(ended.textContent).toContain("Ended");
  expect(ended.textContent).toContain("Aziz's iPhone");
  expect(ended.textContent).toContain("Oct 19, 2026 at 4:12 PM");
  page.unmount();
});

test("a change from the host shows without a reload; Sign In shows when the host offers it", async () => {
  const page = await open();
  const state = mockDevicesState();
  await act(async () =>
    page.provider.setDevices({
      ...state,
      status: { text: "Not signed in", tone: "neutral" },
      signIn: "Sign In Again",
      error: "This Mac was removed from your devices.",
      thisDevice: null,
      sharing: null,
      others: [],
      history: [],
    }),
  );
  await settle();
  const element = card(page.container);
  expect(element.querySelector("[data-devices-status]")!.textContent).toBe("Not signed in");
  expect(element.querySelector("[data-devices-state-error]")!.textContent).toBe(
    "This Mac was removed from your devices.",
  );
  expect(element.querySelector('[data-devices-group="this"]')).toBeNull();
  expect(element.querySelector('[data-devices-group="sharing"]')).toBeNull();
  expect(element.querySelector('[data-devices-empty="others"]')!.textContent).toContain("No other devices yet");
  expect(element.querySelector('[data-devices-group="history"]')).toBeNull();
  await click(element.querySelector('[data-devices-action="signIn"]')!);
  expect(nonRefresh(page.provider.deviceRuns)).toEqual([{ action: "signIn" }]);
  expect(card(page.container).querySelector('[data-devices-action="signIn"]')).toBeNull();
  page.unmount();
});

test("without a device hub the card shows only the status text", async () => {
  const page = await open();
  await act(async () =>
    page.provider.setDevices({ ...mockDevicesState(), available: false, status: { text: "Off", tone: "neutral" } }),
  );
  await settle();
  const element = card(page.container);
  expect(element.querySelector("[data-devices-status]")!.textContent).toBe("Off");
  expect(element.querySelector("[data-devices-group]")).toBeNull();
  expect(element.querySelector("button")).toBeNull();
  page.unmount();
});

test("a host without a devices provider draws nothing", async () => {
  const page = await renderPage({
    path: "/settings/devices",
    mock: { failing: { "cmux.settings.devices.state": "cmux.page.unavailable" } },
  });
  await settle();
  expect(card(page.container).childElementCount).toBe(0);
  page.unmount();
});

test("each device draws its Settings outline glyph and dims when offline", async () => {
  const page = await open();
  const state = mockDevicesState();
  await act(async () =>
    page.provider.setDevices({
      ...state,
      others: [
        ...state.others,
        { ...state.others[1]!, id: "dev-mini", name: "Mac mini", kind: "mac-mini" },
        { ...state.others[1]!, id: "dev-old", name: "Old Mac", kind: null },
        { ...state.others[1]!, id: "dev-new", name: "New Mac", kind: "vision-pro" },
      ],
    }),
  );
  await settle();
  const element = card(page.container);
  const glyphHost = (id: string) => element.querySelector<HTMLElement>(`[data-device="${id}"] .devices-glyph-host`);
  expect(glyphHost("dev-mac-studio")!.getAttribute("data-symbol")).toBe("macstudio");
  expect(glyphHost("dev-iphone")!.getAttribute("data-symbol")).toBe("iphone");
  expect(glyphHost("dev-macbook")!.getAttribute("data-symbol")).toBe("macbook.gen2");
  expect(glyphHost("dev-mini")!.getAttribute("data-symbol")).toBe("macmini");
  expect(glyphHost("dev-old")!.getAttribute("data-device")).toBe("generic");
  expect(glyphHost("dev-new")!.getAttribute("data-device")).toBe("generic");
  expect(glyphHost("dev-macbook")!.hasAttribute("data-offline")).toBe(true);
  expect(glyphHost("dev-iphone")!.hasAttribute("data-offline")).toBe(false);
  page.unmount();
});

function mockCloudMachine(id: string, name: string, status: CloudMachine["status"]): CloudMachine {
  return {
    id,
    team: "team_test",
    creator: "user_test",
    name,
    size: { cpu: 4, memory_mb: 8192, disk_mb: 32768 },
    status,
    image: { id: "cmux-ubuntu-latest", daemon_version: null },
    host: null,
    classic: false,
    created_at: 1_700_000_000_000,
    last_active_at: null,
    idle_policy: { idle_seconds: 1800 },
    error: null,
    revision: "1",
  };
}

test("Other Devices excludes cmux Cloud VMs by kind, cloud machine metadata, and legacy lease records while keeping personal devices", async () => {
  const page = await open();
  const state = mockDevicesState();
  await act(async () => {
    page.store.queryClient.setQueryData(cloudMachinesQuery(page.store).queryKey, [
      mockCloudMachine("vm_chats_7", "cloud-chats-7", "running"),
      mockCloudMachine("vm_chats_8", "cloud-chats-8", "paused"),
      mockCloudMachine("vm_auto_demo", "auto-demo", "paused"),
    ]);
    page.provider.setDevices({
      ...state,
      others: [
        {
          ...state.others[1]!,
          id: "dev-mbp-171",
          name: "MacBook Pro (171)",
          platform: "Mac",
          platformKey: "macos",
          kind: "macbook",
        },
        // Personal Mac that happens to share a name with a Cloud VM stays visible.
        {
          ...state.others[1]!,
          id: "dev-personal-mac-named-auto-demo",
          name: "auto-demo",
          platform: "Mac",
          platformKey: "macos",
          kind: "macbook",
        },
        // User's own Linux / Tailscale devices stay visible (even with cloud/lease-like names).
        {
          ...state.others[1]!,
          id: "dev-home-linux",
          name: "home-ubuntu",
          platform: "Linux",
          platformKey: "linux",
          kind: "linux-desktop",
          online: true,
          presence: "Online",
        },
        {
          ...state.others[1]!,
          id: "dev-tailscale-cloud-dev",
          name: "cloud-dev",
          platform: "Linux",
          platformKey: "linux",
          kind: "linux-server",
        },
        {
          ...state.others[1]!,
          id: "dev-lease-server",
          name: "lease-server",
          platform: "Linux",
          platformKey: "linux",
          kind: null,
        },
        // cmux Cloud VM stamped with kind="cloud".
        {
          ...state.others[1]!,
          id: "cloud-kind-vm",
          name: "my-custom-sandbox",
          platform: "Linux",
          platformKey: "linux",
          kind: "cloud",
          online: true,
          presence: "Online",
        },
        // Legacy cmux Cloud VMs registered before kind="cloud" was stamped (matched via cloud.machine.list).
        {
          ...state.others[1]!,
          id: "hub-cloud-chats-7",
          name: "cloud-chats-7",
          platform: "Linux",
          platformKey: "linux",
          kind: null,
          online: true,
          presence: "Online",
        },
        {
          ...state.others[1]!,
          id: "hub-cloud-chats-8",
          name: "cloud-chats-8",
          platform: "Linux",
          platformKey: "linux",
          kind: "linux-desktop",
          online: false,
        },
        {
          ...state.others[1]!,
          id: "hub-auto-demo",
          name: "auto-demo",
          platform: "Linux",
          platformKey: "linux",
          kind: null,
          online: false,
        },
        // Deleted legacy ephemeral lease VMs (no longer in cloud.machine.list).
        {
          ...state.others[1]!,
          id: "hub-lease-18a",
          name: "lease-lease_18a_b166cc4a",
          platform: "Linux",
          platformKey: "linux",
          kind: null,
          online: false,
        },
        {
          ...state.others[1]!,
          id: "hub-lease-18g",
          name: "lease-lease_18g_77cf0b4c",
          platform: "Linux",
          platformKey: "linux",
          kind: "linux-desktop",
          online: false,
        },
      ],
    });
  });
  await settle();
  const others = card(page.container).querySelector<HTMLElement>('[data-devices-group="others"]')!;
  const renderedIds = [...others.querySelectorAll<HTMLElement>(".devices-device[data-device]")].map((row) =>
    row.getAttribute("data-device"),
  );
  expect(renderedIds).toEqual([
    "dev-mbp-171",
    "dev-personal-mac-named-auto-demo",
    "dev-home-linux",
    "dev-tailscale-cloud-dev",
    "dev-lease-server",
  ]);
  page.unmount();
});

test("Other Devices shows the empty callout when only cmux Cloud VMs are present", async () => {
  const page = await open();
  const state = mockDevicesState();
  await act(async () => {
    page.provider.setDevices({
      ...state,
      others: [
        {
          ...state.others[1]!,
          id: "cloud-only-1",
          name: "cloud-chats-7",
          platform: "Linux",
          platformKey: "linux",
          kind: "cloud",
        },
        {
          ...state.others[1]!,
          id: "cloud-only-lease",
          name: "lease-lease_18m_31e50a0a",
          platform: "Linux",
          platformKey: "linux",
          kind: null,
        },
      ],
    });
  });
  await settle();
  const others = card(page.container).querySelector<HTMLElement>('[data-devices-group="others"]')!;
  expect(others.querySelectorAll("[data-device]").length).toBe(0);
  expect(others.querySelector('[data-devices-empty="others"]')).not.toBeNull();
  page.unmount();
});
