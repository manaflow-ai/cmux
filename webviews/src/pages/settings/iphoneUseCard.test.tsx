// Settings > iPhone Use (plans/cmux-next/iphone-use.md): its own page, not part of Computer Use; the card
// draws iphoneUse.mode as a picker with a line per mode (written through cmux.settings.set) and the
// saved iPhone approvals from the host lists' `iphone_use`, live; Forget runs the app action
// `phone.approval.forget` with the phone's id.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import type { IPhoneUseState } from "./ops";
import { settingsPageActions } from "./ops";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

const PATH = "/settings/iphoneUse";
const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="iphone-use"]');
type Entry = { op: string; params: unknown };
const wrote = (log: Entry[], key: string, value: unknown) =>
  log.some(
    (entry) =>
      entry.op === "cmux.settings.set" &&
      (entry.params as { key: string }).key === key &&
      JSON.stringify((entry.params as { value: unknown }).value) === JSON.stringify(value),
  );
const ran = (log: Entry[], action: string, args?: Record<string, unknown>) =>
  log.some(
    (entry) =>
      entry.op === "cmux.app.action.run" &&
      (entry.params as { action: string }).action === action &&
      (args === undefined || JSON.stringify((entry.params as { args: unknown }).args) === JSON.stringify(args)),
  );
const saved: IPhoneUseState = {
  approvals: [
    { phone_id: "dev:00008160-001074203A080036", name: "Aziz's iPhone", decision: "always" },
    { phone_id: "dev:00008140-AAAA", name: "Work iPhone", decision: "deny" },
  ],
};

test("iPhone Use is its own page, and its mode row is drawn once", async () => {
  const page = await renderPage({ path: PATH });
  await settle();
  const element = card(page.container)!;
  expect(element).not.toBeNull();
  // Not part of Computer Use: that card is on its own page.
  expect(page.container.querySelector('[data-card="computer-use"]')).toBeNull();
  expect(page.container.querySelectorAll('[data-row-key="iphoneUse.mode"]')).toHaveLength(1);
  expect(element.textContent).toContain("iPhone Use");
  expect(element.textContent).toContain("What agents may do with the iPhones connected to this Mac.");
  page.unmount();
});

test("the mode picker lists every mode with its line, Approved Phones by default, and writes iphoneUse.mode", async () => {
  const page = await renderPage({ path: PATH });
  await settle();
  const element = card(page.container)!;
  const modes = [...element.querySelectorAll<HTMLElement>("[data-iphone-mode]")];
  expect(modes.map((mode) => mode.dataset.iphoneMode)).toEqual(["fullAccess", "approvedPhones", "askEveryTime", "off"]);
  expect(modes.map((mode) => mode.querySelector(".computer-use-mode-title")!.textContent)).toEqual([
    "Full Access",
    "Approved Phones",
    "Ask Every Time",
    "Off",
  ]);
  expect(modes[1]!.dataset.checked).toBe("");
  expect(modes[0]!.textContent).toContain("without asking");
  expect(modes[1]!.textContent).toContain("Each iPhone asks the first time");
  expect(modes[2]!.textContent).toContain("in each agent session");
  expect(modes[3]!.textContent).toContain("No agent sees or uses an iPhone");
  await act(async () => modes[3]!.querySelector<HTMLInputElement>("input")!.click());
  await settle();
  expect(wrote(page.provider.log, "iphoneUse.mode", "off")).toBe(true);
  page.unmount();
});

test("a mode in the file shows checked", async () => {
  const page = await renderPage({ path: PATH, mock: { values: { "iphoneUse.mode": "fullAccess" } } });
  await settle();
  expect(card(page.container)!.querySelector<HTMLElement>('[data-iphone-mode="fullAccess"]')!.dataset.checked).toBe("");
  page.unmount();
});

test("with no saved approvals the list says so", async () => {
  const page = await renderPage({ path: PATH });
  await settle();
  const element = card(page.container)!;
  expect(element.querySelector("[data-iphone-approvals]")!.textContent).toContain("No saved answers yet.");
  expect(element.querySelector("[data-iphone-approval]")).toBeNull();
  page.unmount();
});

test("saved iPhone approvals list each phone's answer, follow the host live, and Forget runs phone.approval.forget", async () => {
  expect(settingsPageActions).toContain("phone.approval.forget");
  const page = await renderPage({ path: PATH });
  await act(async () => page.provider.setHost({ ...page.provider.host, iphone_use: saved }));
  await settle();
  const element = card(page.container)!;
  const rows = [...element.querySelectorAll<HTMLElement>("[data-iphone-approval]")];
  expect(rows.map((row) => row.dataset.iphoneApproval)).toEqual(["dev:00008160-001074203A080036", "dev:00008140-AAAA"]);
  expect(rows[0]!.textContent).toContain("Aziz's iPhone");
  expect(rows[0]!.textContent).toContain("Always Allow");
  expect(rows[1]!.textContent).toContain("Never");
  await act(async () => element.querySelector<HTMLButtonElement>('[data-iphone-forget="dev:00008140-AAAA"]')!.click());
  await settle();
  expect(ran(page.provider.log, "phone.approval.forget", { phone: "dev:00008140-AAAA" })).toBe(true);
  expect(card(page.container)!.querySelector('[data-iphone-approval="dev:00008140-AAAA"]')).toBeNull();
  expect(card(page.container)!.querySelector('[data-iphone-approval="dev:00008160-001074203A080036"]')).not.toBeNull();
  page.unmount();
});

test("Computer Use no longer draws iPhone Use", async () => {
  const page = await renderPage({ path: "/settings/computerUse" });
  await settle();
  expect(page.container.querySelector('[data-card="computer-use"]')).not.toBeNull();
  expect(card(page.container)).toBeNull();
  expect(page.container.querySelectorAll('[data-row-key="iphoneUse.mode"]')).toHaveLength(0);
  page.unmount();
});

test("the Bluetooth status shows the iPhone and its one next step, with Allow Bluetooth only for that step", async () => {
  expect(settingsPageActions).toContain("phone.allowBluetooth");
  const page = await renderPage({ path: PATH });
  await settle();
  expect(card(page.container)!.querySelector("[data-iphone-status]")).toBeNull();
  const status = (line: string, allow: boolean, ready = false) => ({
    ...saved,
    status: { phone_name: "Aziz's iPhone", line, ready, allow_bluetooth: allow },
  });
  await act(async () =>
    page.provider.setHost({ ...page.provider.host, iphone_use: status("Allow cmux to use Bluetooth.", true) }),
  );
  await settle();
  let row = card(page.container)!.querySelector<HTMLElement>("[data-iphone-status]")!;
  expect(row.textContent).toContain("Aziz's iPhone");
  expect(row.querySelector("[data-iphone-status-line]")!.textContent).toBe("Allow cmux to use Bluetooth.");
  await act(async () => row.querySelector<HTMLButtonElement>("[data-iphone-allow-bluetooth]")!.click());
  await settle();
  expect(ran(page.provider.log, "phone.allowBluetooth", {})).toBe(true);
  await act(async () => page.provider.setHost({ ...page.provider.host, iphone_use: status("Ready.", false, true) }));
  await settle();
  row = card(page.container)!.querySelector<HTMLElement>("[data-iphone-status]")!;
  expect(row.dataset.iphoneReady).toBe("");
  expect(row.querySelector("[data-iphone-allow-bluetooth]")).toBeNull();
  // No setup window or wizard to open.
  expect(card(page.container)!.querySelector("[data-iphone-setup-open]")).toBeNull();
  page.unmount();
});

test("while Allow Bluetooth's answer is read the line says so with progress, and no button", async () => {
  const page = await renderPage({ path: PATH });
  await settle();
  const status = (line: string, allow: boolean, busy?: boolean) => ({
    ...saved,
    status: { phone_name: "Aziz's iPhone", line, ready: false, allow_bluetooth: allow, busy },
  });
  await act(async () =>
    page.provider.setHost({ ...page.provider.host, iphone_use: status("Allow cmux to use Bluetooth.", true) }),
  );
  await settle();
  let line = card(page.container)!.querySelector<HTMLElement>("[data-iphone-status-line]")!;
  expect(line.getAttribute("aria-busy")).toBeNull();
  expect(line.querySelector(".iphone-status-spinner")).toBeNull();
  await act(async () =>
    page.provider.setHost({ ...page.provider.host, iphone_use: status("Checking Bluetooth permission…", false, true) }),
  );
  await settle();
  line = card(page.container)!.querySelector<HTMLElement>("[data-iphone-status-line]")!;
  expect(line.textContent).toContain("Checking Bluetooth permission…");
  expect(line.getAttribute("aria-busy")).toBe("true");
  expect(line.querySelector(".iphone-status-spinner")).not.toBeNull();
  expect(card(page.container)!.querySelector("[data-iphone-allow-bluetooth]")).toBeNull();
  // The answer arrives: the next step, no progress.
  await act(async () => page.provider.setHost({ ...page.provider.host, iphone_use: status("Pair.", false, false) }));
  await settle();
  line = card(page.container)!.querySelector<HTMLElement>("[data-iphone-status-line]")!;
  expect(line.textContent).toBe("Pair.");
  expect(line.querySelector(".iphone-status-spinner")).toBeNull();
  page.unmount();
});

test("the setup checklist shows every step, marks the one to do now, and hides how-to lines of finished steps", async () => {
  const page = await renderPage({ path: PATH });
  await settle();
  const step = (id: string, state: "done" | "current" | "todo" | "unknown") => ({
    id,
    state,
    title: `${id} title`,
    detail: `${id} how-to`,
  });
  const steps = [
    step("trust", "done"),
    step("macBluetooth", "done"),
    step("allowBluetooth", "done"),
    step("pair", "current"),
    step("developerMode", "todo"),
    step("assistiveTouch", "todo"),
  ];
  await act(async () =>
    page.provider.setHost({
      ...page.provider.host,
      iphone_use: {
        ...saved,
        status: { phone_name: "Aziz's iPhone", line: "Pair.", ready: false, allow_bluetooth: false, steps },
      },
    }),
  );
  await settle();
  const items = [...card(page.container)!.querySelectorAll<HTMLElement>("[data-iphone-step]")];
  expect(items.map((item) => item.dataset.iphoneStep)).toEqual(steps.map((s) => s.id));
  expect(items.map((item) => item.dataset.state)).toEqual(steps.map((s) => s.state));
  const current = card(page.container)!.querySelectorAll('[aria-current="step"]');
  expect(current).toHaveLength(1);
  expect(current[0]!.textContent).toContain("pair how-to");
  page.unmount();
});

test("an app that sends no steps still shows the one status line and no checklist", async () => {
  const page = await renderPage({ path: PATH });
  await settle();
  await act(async () =>
    page.provider.setHost({
      ...page.provider.host,
      iphone_use: {
        ...saved,
        status: { phone_name: "Aziz's iPhone", line: "Pair.", ready: false, allow_bluetooth: false },
      },
    }),
  );
  await settle();
  expect(card(page.container)!.querySelector("[data-iphone-status-line]")!.textContent).toBe("Pair.");
  expect(card(page.container)!.querySelector("[data-iphone-step]")).toBeNull();
  page.unmount();
});

/** Cable and Bluetooth as the app sends them (IPhoneUsePage.connectionJSON): Automatic, Developer Mode off, so
 * Bluetooth is in use and Cable's checklist stops at Developer Mode. */
const connectionStatus = (active: "cable" | "bluetooth" = "bluetooth") => ({
  phone_name: "Aziz's iPhone",
  line: "Ready.",
  ready: true,
  allow_bluetooth: false,
  steps: [{ id: "trust", state: "done" as const, title: "Connect and trust", detail: "Plug in." }],
  connection: {
    preference: "automatic" as const,
    active,
    reason: active === "cable" ? ("cable_ready" as const) : ("cable_step" as const),
    line: active === "cable" ? "Using Cable: every step is done." : "Using Bluetooth: Developer Mode is off.",
    options: [
      {
        id: "cable" as const,
        title: "Cable",
        needs: "Live screen, real touches, buttons and keys over the USB cable, with no AssistiveTouch.",
        active: active === "cable",
        ready: active === "cable",
        steps: [
          { id: "xcode", state: "done" as const, title: "Install Xcode and open it once", detail: "Install Xcode." },
          { id: "trust", state: "done" as const, title: "Connect and trust", detail: "Plug in." },
          {
            id: "developerMode",
            state: active === "cable" ? ("done" as const) : ("current" as const),
            title: "Turn on Developer Mode",
            detail: "Settings > Privacy & Security > Developer Mode.",
          },
          {
            id: "developerTools",
            state: active === "cable" ? ("done" as const) : ("todo" as const),
            title: "Developer tools ready on the iPhone",
            detail: "Open Xcode.",
          },
        ],
      },
      {
        id: "bluetooth" as const,
        title: "Bluetooth",
        needs: "This Mac acts as a Bluetooth keyboard and pointer.",
        active: active === "bluetooth",
        ready: true,
      },
    ],
  },
});

test("the connection picker lists Automatic, Cable and Bluetooth, Automatic by default, and writes iphoneUse.connection", async () => {
  const page = await renderPage({ path: PATH });
  await settle();
  const element = card(page.container)!;
  expect(page.container.querySelectorAll('[data-row-key="iphoneUse.connection"]')).toHaveLength(1);
  const choices = [...element.querySelectorAll<HTMLElement>("[data-iphone-connection]")];
  expect(choices.map((choice) => choice.dataset.iphoneConnection)).toEqual(["automatic", "cable", "bluetooth"]);
  expect(choices.map((choice) => choice.querySelector(".computer-use-mode-title")!.textContent)).toEqual([
    "Automatic",
    "Cable",
    "Bluetooth",
  ]);
  expect(choices[0]!.dataset.checked).toBe("");
  await act(async () => choices[1]!.querySelector<HTMLInputElement>("input")!.click());
  await settle();
  expect(wrote(page.provider.log, "iphoneUse.connection", "cable")).toBe(true);
  page.unmount();
});

test("both connections show what each needs, the one in use, why, and Cable's own checklist", async () => {
  const page = await renderPage({ path: PATH });
  await act(async () =>
    page.provider.setHost({ ...page.provider.host, iphone_use: { ...saved, status: connectionStatus() } }),
  );
  await settle();
  const row = card(page.container)!.querySelector<HTMLElement>("[data-iphone-status]")!;
  expect(row.dataset.iphoneConnectionActiveId).toBe("bluetooth");
  expect(row.querySelector("[data-iphone-connection-line]")!.textContent).toBe(
    "Using Bluetooth: Developer Mode is off.",
  );
  const options = [...row.querySelectorAll<HTMLElement>("[data-iphone-connection-option]")];
  expect(options.map((option) => option.dataset.iphoneConnectionOption)).toEqual(["cable", "bluetooth"]);
  const [cable, bluetooth] = options;
  expect(cable!.dataset.active).toBeUndefined();
  expect(bluetooth!.dataset.active).toBe("");
  expect(row.querySelectorAll("[data-iphone-connection-active]")).toHaveLength(1);
  expect(bluetooth!.querySelector("[data-iphone-connection-active]")).not.toBeNull();
  expect(cable!.textContent).toContain("no AssistiveTouch");
  // Cable's checklist in order, Developer Mode the one to do now; Bluetooth keeps its line and its own steps.
  const cableSteps = [...cable!.querySelectorAll<HTMLElement>("[data-iphone-step]")];
  expect(cableSteps.map((step) => step.dataset.iphoneStep)).toEqual([
    "xcode",
    "trust",
    "developerMode",
    "developerTools",
  ]);
  expect(cableSteps.map((step) => step.dataset.state)).toEqual(["done", "done", "current", "todo"]);
  expect(bluetooth!.querySelector("[data-iphone-status-line]")!.textContent).toBe("Ready.");
  expect([...bluetooth!.querySelectorAll<HTMLElement>("[data-iphone-step]")].map((s) => s.dataset.iphoneStep)).toEqual([
    "trust",
  ]);

  // Cable ready: it is the one in use.
  await act(async () =>
    page.provider.setHost({ ...page.provider.host, iphone_use: { ...saved, status: connectionStatus("cable") } }),
  );
  await settle();
  const active = card(page.container)!.querySelector<HTMLElement>("[data-iphone-connection-option][data-active]")!;
  expect(active.dataset.iphoneConnectionOption).toBe("cable");
  expect(card(page.container)!.querySelector("[data-iphone-connection-line]")!.textContent).toBe(
    "Using Cable: every step is done.",
  );
  page.unmount();
});

/** The live screen's Camera row as the app sends it (IPhoneUsePage.cameraJSON). */
const camera = (
  state: "granted" | "not_determined" | "denied" | "restricted" | "unavailable",
  busy = false,
): NonNullable<NonNullable<IPhoneUseState["status"]>["camera"]> => ({
  state,
  title: "Live screen",
  line: busy ? "Answer the macOS dialog to allow Camera." : `Camera is ${state}.`,
  ready: state === "granted",
  busy,
  button: busy ? null : state === "not_determined" ? "allow" : state === "denied" ? "open_settings" : null,
  button_title: busy
    ? null
    : state === "not_determined"
      ? "Allow Camera"
      : state === "denied"
        ? "Open Camera Settings"
        : null,
});
const withCamera = (value: ReturnType<typeof camera> | null) => ({ ...connectionStatus(), camera: value });

test("Cable shows the live screen's Camera row, and Allow Camera runs phone.allowCamera only on a click", async () => {
  expect(settingsPageActions).toContain("phone.allowCamera");
  const page = await renderPage({ path: PATH });
  await act(async () =>
    page.provider.setHost({
      ...page.provider.host,
      iphone_use: { ...saved, status: withCamera(camera("not_determined")) },
    }),
  );
  await settle();
  const cable = card(page.container)!.querySelector<HTMLElement>('[data-iphone-connection-option="cable"]')!;
  const row = cable.querySelector<HTMLElement>("[data-iphone-camera]")!;
  expect(row.dataset.iphoneCamera).toBe("not_determined");
  expect(row.textContent).toContain("Live screen");
  // Only Cable carries it, and drawing it asks nothing.
  expect(card(page.container)!.querySelectorAll("[data-iphone-camera]")).toHaveLength(1);
  expect(ran(page.provider.log, "phone.allowCamera")).toBe(false);
  const button = row.querySelector<HTMLButtonElement>('[data-iphone-camera-button="allow"]')!;
  expect(button.textContent).toBe("Allow Camera");
  await act(async () => button.click());
  await settle();
  expect(ran(page.provider.log, "phone.allowCamera", {})).toBe(true);
  page.unmount();
});

test("the Camera row waits on the dialog, offers Settings when off, and no button when on or blocked", async () => {
  const page = await renderPage({ path: PATH });
  const show = async (value: ReturnType<typeof camera> | null) => {
    await act(async () =>
      page.provider.setHost({ ...page.provider.host, iphone_use: { ...saved, status: withCamera(value) } }),
    );
    await settle();
    return card(page.container)!.querySelector<HTMLElement>("[data-iphone-camera]");
  };
  const asking = (await show(camera("not_determined", true)))!;
  expect(asking.querySelector("[data-iphone-camera-line]")!.getAttribute("aria-busy")).toBe("true");
  expect(asking.querySelector("[data-iphone-camera-button]")).toBeNull();
  const denied = (await show(camera("denied")))!;
  expect(denied.querySelector<HTMLElement>("[data-iphone-camera-button]")!.dataset.iphoneCameraButton).toBe(
    "open_settings",
  );
  expect(denied.querySelector("[data-iphone-camera-button]")!.textContent).toBe("Open Camera Settings");
  for (const state of ["granted", "restricted", "unavailable"] as const) {
    const row = (await show(camera(state)))!;
    expect(row.querySelector("[data-iphone-camera-button]")).toBeNull();
    expect(row.textContent).toContain(`Camera is ${state}.`);
  }
  // No helper answered: no row.
  expect(await show(null)).toBeNull();
  page.unmount();
});
