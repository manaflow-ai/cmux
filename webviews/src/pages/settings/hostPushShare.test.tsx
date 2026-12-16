// A host push carries every host list, JSON-parsed (no object survives the bridge). The page keeps
// the lists that did not change as the objects it already held, so nothing that reads them draws
// again, and a push equal to what it holds leaves the page state as it was.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

const overBridge = <T,>(value: T): T => JSON.parse(JSON.stringify(value)) as T;

test("a host push keeps the lists it did not change", async () => {
  const page = await renderPage({ path: "/settings/devices" });
  const before = page.store.getSnapshot();
  const host = before.host!;
  const kept = Object.keys(host).filter(
    (key) =>
      key !== "machines" &&
      typeof host[key as keyof typeof host] === "object" &&
      host[key as keyof typeof host] !== null,
  );
  expect(kept.length).toBeGreaterThan(0);

  await act(async () => page.provider.setHost(overBridge({ ...page.provider.host, machines: [] })));
  await settle();
  const after = page.store.getSnapshot();
  expect(after.host).not.toBe(host);
  expect(after.host!.machines).toEqual([]);
  for (const key of kept)
    expect([key, after.host![key as keyof typeof host]]).toEqual([key, host[key as keyof typeof host]]);
  for (const key of kept)
    expect(after.host![key as keyof typeof host] === host[key as keyof typeof host] ? key : `${key} was replaced`).toBe(
      key,
    );

  await act(async () => page.provider.setHost(overBridge(page.provider.host)));
  await settle();
  expect(page.store.getSnapshot()).toBe(after);
  page.unmount();
});
