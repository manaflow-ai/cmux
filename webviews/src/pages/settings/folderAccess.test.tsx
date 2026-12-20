// Settings > Devices > Folder Access: the read grants acpmux keeps (a folder, or all reads) with the
// machine that holds each; Remove sends `cmux.settings.read_grants.revoke` and the row goes with the
// host's re-read lists.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

const group = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-devices-group="folder-access"]');
const grants = [
  { id: "g1", machine: "cloud-a", folder: "~/Projects/app", all: false },
  { id: "g2", machine: "vm-2", folder: null, all: true },
];

test("a host that sends no read grants shows no Folder Access group", async () => {
  const page = await renderPage({ path: "/settings/devices" });
  await settle();
  expect(group(page.container)).toBeNull();
  page.unmount();
});

test("Folder Access lists each folder or All reads with its machine, and Remove revokes", async () => {
  const page = await renderPage({ path: "/settings/devices", mock: { readGrants: grants } });
  await settle();
  const element = group(page.container)!;
  expect(element.querySelector(".group-title")!.textContent).toBe("Folder Access");
  const titles = [...element.querySelectorAll("[data-read-grant] .row-title")].map((n) => n.textContent);
  expect(titles).toEqual(["~/Projects/app", "All reads"]);
  const machines = [...element.querySelectorAll("[data-read-grant] .row-help")].map((n) => n.textContent);
  expect(machines).toEqual(["cloud-a", "vm-2"]);
  await act(async () => element.querySelector<HTMLButtonElement>('[data-read-grant-remove="g1"]')!.click());
  await settle();
  expect(
    page.provider.log.filter((entry) => entry.op === "cmux.settings.read_grants.revoke").map((e) => e.params),
  ).toEqual([{ id: "g1" }]);
  expect(
    [...group(page.container)!.querySelectorAll("[data-read-grant]")].map((n) => n.getAttribute("data-read-grant")),
  ).toEqual(["g2"]);
  page.unmount();
});

test("with no grants left it says nothing reads without asking", async () => {
  const page = await renderPage({ path: "/settings/devices", mock: { readGrants: [] } });
  await settle();
  expect(group(page.container)!.textContent).toContain("No machine reads here without asking.");
  page.unmount();
});
