// The place control (App.tsx `placeControl`: Local, Cloud, Auto) is not in a started chat's composer: where a chat
// runs, and moving it, is Session Info's machine row (session-info/EnvironmentSection.tsx, MachineRowMenu). Leo,
// 2026-12-04: "uhhh we dont need any of the machine stuff in the composer. but the session info row can have that".
// Before that it sat beside the model chip (leo-workspace#15226: "remember we need to be able to toggle a chat on and
// off of autocloud"), which Session Info's row still does.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import type { Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../../test/support/importWithDom";
import { settleReact } from "../../../test/support/domTeardown";

const { createRoot } = await importWithDom(() => import("react-dom/client"));
const { Composer } = await importWithDom(() => import("./Composer"));
const { assistant, chat, user } = await importWithDom(() => import("../../gallery/fixtures/acpmux"));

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

test("a started chat's composer draws no place control and no machine chip", async () => {
  const page = await draw(chat([user("Add retries", 2), assistant("Done.", 1)]));
  expect(page.querySelector("[data-test-chips]")).not.toBeNull();
  expect(page.querySelectorAll("[data-test-place]").length).toBe(0);
  expect(page.querySelectorAll('[data-menu="Machine"], .acpmux-machine-chip-slot').length).toBe(0);
});

test("a new chat does not draw the started chat's place control", async () => {
  const page = await draw(chat([]));
  expect(page.querySelectorAll("[data-test-place]").length).toBe(0);
});
