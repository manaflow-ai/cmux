// Settings > Devices' pairing tickets: one button makes one ticket (the host copies its command; the page never
// gets the ticket), and each open ticket and paired computer has a Revoke that asks once more.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { mockDevicesPairing } from "./mockProvider";

const restore = installDom();
afterAll(() => restore());
const { click, renderPage, settle } = await import("./testing");

const group = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-devices-group="pairing"]');
const button = (container: HTMLElement, name: string) =>
  group(container)!.querySelector<HTMLButtonElement>(`[${name}]`)!;
const rows = (container: HTMLElement) =>
  [...group(container)!.querySelectorAll<HTMLElement>("[data-pairing-row]")].map((row) => row.dataset.pairingRow);

async function open(mock = {}) {
  const page = await renderPage({ path: "/settings/devices", mock: { devicesPairing: mockDevicesPairing, ...mock } });
  await settle();
  const sent = () => page.provider.log.filter((entry) => entry.op.startsWith("cmux.settings.pairing."));
  return { page, sent };
}

test("an app without pairing tickets shows no group", async () => {
  const page = await renderPage({ path: "/settings/devices" });
  await settle();
  expect(group(page.container)).toBeNull();
  page.unmount();
});

test("the group says what a ticket is for and how long it works, and reads again when it opens", async () => {
  const { page, sent } = await open();
  const element = group(page.container)!;
  expect(element.textContent).toContain("It works once, for 15 minutes");
  expect(sent().map((entry) => entry.op)).toEqual(["cmux.settings.pairing.refresh"]);
  expect(rows(page.container)).toEqual(["dv_mini"]);
  page.unmount();
});

test("one click makes one ticket and shows its use and its end", async () => {
  const { page, sent } = await open();
  await click(button(page.container, "data-pairing-make"));
  await settle();
  expect(sent().filter((entry) => entry.op === "cmux.settings.pairing.new")).toHaveLength(1);
  const status = group(page.container)!.querySelector('[role="status"]')!;
  expect(status.textContent).toContain("before 2:32 PM");
  expect(rows(page.container)).toEqual(["tk_new", "dv_mini"]);
  page.unmount();
});

test("Revoke asks once more, then ends that row only", async () => {
  const { page, sent } = await open();
  const revoke = () => sent().filter((entry) => entry.op === "cmux.settings.pairing.revoke");
  await click(button(page.container, 'data-pairing-revoke="dv_mini"'));
  expect(revoke()).toEqual([]);
  expect(button(page.container, 'data-pairing-revoke="dv_mini"').textContent).toBe("Revoke Now");
  expect(group(page.container)!.textContent).toContain("open connections close");
  await click(button(page.container, 'data-pairing-revoke="dv_mini"'));
  await settle();
  expect(revoke().map((entry) => entry.params)).toEqual([{ id: "dv_mini" }]);
  expect(rows(page.container)).toEqual([]);
  expect(group(page.container)!.textContent).toContain("No open tickets and no paired computers.");
  page.unmount();
});

test("the host's refusal of a click that is not the person's shows", async () => {
  const { page } = await open();
  page.provider.pairingRefusal = "Only a click by the person at this Mac can do this.";
  await act(async () => button(page.container, "data-pairing-make").click());
  await settle();
  expect(group(page.container)!.querySelector('[role="alert"]')!.textContent).toContain("Only");
  expect(rows(page.container)).toEqual(["dv_mini"]);
  page.unmount();
});
