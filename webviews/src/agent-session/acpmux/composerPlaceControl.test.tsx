// The place control (App.tsx `placeControl`: Local, Cloud, Auto) in a started chat's composer, beside its
// model and mode switches. It used to reach only the location strip, which shows before the first send,
// so a started chat had no way to turn AutoCloud on or off (Leo: "remember we need to be able to toggle a
// chat on and off of autocloud"; leo-workspace#15226 readback, 1 of 7).
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import type { Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../../test/support/importWithDom";
import { settleReact } from "../../../test/support/domTeardown";

const { createRoot } = await importWithDom(() => import("react-dom/client"));
const { Composer } = await importWithDom(() => import("./Composer"));
const { assistant, chat, user } = await importWithDom(() => import("../../gallery/fixtures/acpmux"));
const { setChatDisplay } = await importWithDom(() => import("./chatDisplay"));

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "IS_REACT_ACT_ENVIRONMENT",
  "ResizeObserver",
] as const;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  setChatDisplay({});
});

const Chips = () => <span data-test-chips="" />;

async function draw(snapshot: ReturnType<typeof chat>): Promise<HTMLElement> {
  dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window as unknown as Record<string, unknown>;
  for (const key of KEYS) {
    saved.set(key, scope[key]);
    scope[key] = key === "window" ? dom.window : key === "IS_REACT_ACT_ENVIRONMENT" ? true : win[key];
  }
  for (const key of ["requestAnimationFrame", "cancelAnimationFrame", "getComputedStyle"] as const)
    scope[key] = (win[key] as (...args: unknown[]) => unknown).bind(dom.window);
  scope.ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  const container = dom.window.document.getElementById("root") as unknown as HTMLElement;
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <Composer
        snapshot={snapshot}
        chips={Chips}
        placeControl={<span data-test-place="" />}
        onSend={() => true}
        onStop={() => undefined}
      />,
    );
  });
  return container;
}

test("a started chat draws its place control once, after its model and mode chips", async () => {
  const page = await draw(chat([user("Add retries", 2), assistant("Done.", 1)]));
  const places = page.querySelectorAll("[data-test-place]");
  expect(places.length).toBe(1);
  const chips = page.querySelector("[data-test-chips]")!;
  expect(chips.compareDocumentPosition(places[0]!) & 4).toBe(4);
});

test("a new chat does not draw the started chat's place control", async () => {
  const page = await draw(chat([]));
  expect(page.querySelectorAll("[data-test-place]").length).toBe(0);
});

// Leo, 2026-12-04: "for these pickers i think we can get rid of them on the bottom and only have it in session
// info", then "machine and local". Session Info's machine row (MachineRowMenu.tsx) picks the machine and the place.
test("a started chat's bottom row draws no machine chip, even with AutoCloud's lab on", async () => {
  setChatDisplay({ "labs.autoCloud": true });
  const page = await draw(chat([user("Add retries", 2), assistant("Done.", 1)]));
  expect(page.querySelector(".acpmux-machine-chip-slot")).toBeNull();
  expect(page.querySelector(".acpmux-machine-chip")).toBeNull();
});
