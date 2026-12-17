// Lawrence, 2026-11-15: "sometimes logos in settings doesnt load fast". Each category icon in the sidebar
// is a CSS mask over the host's drawing of its SF Symbol (`symbol-bold/<name>`, MenuSymbolImages): one
// request per icon that the browser makes only when it first paints the row. The page reported its first
// frame before those answers came, so the sidebar showed with empty icon slots and the icons popped in.
// Worse, a parked spare drew its sidebar before any claim, when the host had no drawing to give: those
// requests failed, WebKit kept the failures, and most rows of a page claimed from the pool never showed an
// icon. The page now loads every icon once claimed, masks the rows with them only then, and its paint
// report waits for them.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
// The page as the app serves it (`cmux-page:`, where the host draws the symbols); jsdom keeps its http
// address, which sessionStorage needs.
const served = window.location;
(globalThis as Record<string, unknown>).location = new Proxy(served, {
  get: (target, key) => (key === "protocol" ? "cmux-page:" : Reflect.get(target, key, target)),
});

/** An image the test answers: decoded only once the test says so. */
const decoded = new Set<string>();
const pending: Array<() => void> = [];
class HeldImage {
  src = "";
  decode(): Promise<void> {
    return new Promise((resolve) =>
      pending.push(() => {
        decoded.add(this.src);
        resolve();
      }),
    );
  }
}
(globalThis as Record<string, unknown>).Image = HeldImage;

const { act } = await import("react");
const { createMockClient } = await import("./mockProvider");
const { mountSettingsPage } = await import("./mount");
const { PAINT_AFTER_NAME } = await import("../shared/paintGate");

const scope = globalThis as Record<string, unknown>;
let unmount: (() => void) | undefined;
afterEach(() => {
  act(() => unmount?.());
  unmount = undefined;
  document.body.replaceChildren();
  delete scope[PAINT_AFTER_NAME];
});

test("Settings renders every sidebar category icon inline on the first frame", async () => {
  const root = document.createElement("div");
  document.body.append(root);
  await act(async () => {
    void mountSettingsPage(root, createMockClient().client).then((stop) => (unmount = stop));
  });
  const gate = scope[PAINT_AFTER_NAME] as Promise<unknown> | undefined;
  expect(gate).toBeDefined();
  await act(async () => {
    await gate;
  });
  const svgs = [...document.querySelectorAll<SVGElement>(".section-icon svg.icon")];
  expect(svgs.length).toBeGreaterThan(15);
  expect(document.querySelectorAll(".section-symbol").length).toBe(0);
  expect(pending.length).toBe(0);
});
