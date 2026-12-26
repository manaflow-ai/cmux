// Settings > Cloud > Machines says so when an action fails: a Pause that did not happen leaves a
// machine running, and the row looked the same as before the click.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import type { CloudMachine, CloudSnapshot } from "../cloud/ops";

const restore = installDom();
afterAll(restore);
const { click, renderCard, settle } = await import("./testing");
const { CloudMachinesCard } = await import("./components/CloudSectionCards");
const { pageError } = await import("../shared/pageClient");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const machine = { id: "vm_1", name: "builder", status: "running", revision: "1" } as unknown as CloudMachine;

async function pauseWith(answer: () => Promise<unknown>) {
  let reads = 0;
  page = await renderCard(
    <CloudMachinesCard
      machines={[machine]}
      snapshots={[]}
      archives={[]}
      plan={null}
      hasPlan
      onMutated={() => (reads += 1)}
    />,
  );
  Object.assign(page.store.cloudCalls, { call: answer });
  const pause = [...page.container.querySelectorAll("button")].find((b) => b.textContent === "Pause")!;
  await click(pause);
  await act(async () => settle());
  return { pause, reads: () => reads, alert: () => page!.container.querySelector("[role=alert]") };
}

test("a Pause that fails says the machine may still be running, and reads the machines again", async () => {
  const shown = await pauseWith(() => Promise.reject(new Error("upstream said no")));
  expect(shown.alert()?.textContent).toBe("Couldn't pause builder. It may still be running.");
  expect(shown.alert()?.getAttribute("aria-description")).toBe("upstream said no");
  expect(shown.reads()).toBe(1);
  expect(shown.pause.disabled).toBe(false);
});

test("the next try takes the old failure away", async () => {
  const shown = await pauseWith(() => Promise.reject(new Error("no")));
  Object.assign(page!.store.cloudCalls, { call: () => Promise.resolve({}) });
  await click(shown.pause);
  await act(async () => settle());
  expect(shown.alert()).toBeNull();
});

test("a sheet the person closed is not a failure", async () => {
  const shown = await pauseWith(() => Promise.reject(pageError("cmux.page.cancelled", "closed")));
  expect(shown.alert()).toBeNull();
});

test("a snapshot's Delete that fails says it may still be there", async () => {
  const snapshot = {
    id: "snap_1",
    name: "before the upgrade",
    size_mb: 1024,
    archive_of: { name: "old builder" },
  } as unknown as CloudSnapshot;
  page = await renderCard(
    <CloudMachinesCard machines={[]} snapshots={[]} archives={[snapshot]} plan={null} hasPlan onMutated={() => {}} />,
  );
  Object.assign(page.store.cloudCalls, { call: () => Promise.reject(new Error("no")) });
  const button = (text: string) =>
    [...page!.container.querySelectorAll("button")].find((b) => b.textContent?.startsWith(text))!;
  await click(button("Archived"));
  await click(button("Delete"));
  await act(async () => settle());
  expect(page.container.querySelector("[role=alert]")?.textContent).toBe(
    "Couldn't delete old builder. It may still be there.",
  );
});
