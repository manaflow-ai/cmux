import { expect, test } from "bun:test";
import { exposeRouteDrawn, finishAnimations, ROUTE_DRAWN_NAME, type RoutedRouter } from "./routeDrawn";

/** A router whose route change the test starts and ends. */
function fakeRouter() {
  const listeners = new Set<() => void>();
  const router: RoutedRouter & { resolve(): void } = {
    state: { status: "idle", isLoading: false },
    subscribe: (_event, listener) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    resolve() {
      router.state = { status: "idle", isLoading: false };
      for (const listener of Array.from(listeners)) listener();
    },
  };
  return { router, listeners };
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

function ask(target: Record<string, unknown>): { done: boolean; answer: Promise<void> } {
  const state = { done: false, answer: Promise.resolve() };
  state.answer = (target[ROUTE_DRAWN_NAME] as () => Promise<void>)().then(() => void (state.done = true));
  return state;
}

test("a route change under way answers when the router resolved it, after the page settled", async () => {
  const { router, listeners } = fakeRouter();
  const target: Record<string, unknown> = {};
  const order: string[] = [];
  exposeRouteDrawn(router, () => order.push("settle"), 10_000, target);
  // The host set the fragment, then asks: the router hears of it in a later task than the ask.
  const asked = ask(target);
  router.state = { status: "pending", isLoading: true };
  await tick();
  await tick();
  expect(asked.done).toBe(false);
  expect(order).toEqual([]);
  router.resolve();
  await tick();
  expect(asked.done).toBe(true);
  expect(order).toEqual(["settle"]);
  expect(listeners.size).toBe(0);
});

test("a page that already draws the route answers in the next task", async () => {
  const { router } = fakeRouter();
  const target: Record<string, unknown> = {};
  let settled = 0;
  exposeRouteDrawn(router, () => (settled += 1), 10_000, target);
  const asked = ask(target);
  expect(asked.done).toBe(false);
  await tick();
  await tick();
  expect(asked.done).toBe(true);
  expect(settled).toBe(1);
});

test("a route whose reads never answer is given up at the page's bound, once", async () => {
  const { router, listeners } = fakeRouter();
  router.state = { status: "pending", isLoading: true };
  const target: Record<string, unknown> = {};
  let settled = 0;
  exposeRouteDrawn(router, () => (settled += 1), 20, target);
  const asked = ask(target);
  // Its bound answers: without one this never returns.
  await asked.answer;
  expect(asked.done).toBe(true);
  expect(listeners.size).toBe(0);
  router.resolve();
  expect(settled).toBe(1);
});

test("only the named entrances are ended, and one that cannot end plays on", () => {
  const finished: string[] = [];
  const animation = (animationName: string | undefined, fails = false) => ({
    animationName,
    finish() {
      if (fails) throw new Error("no end");
      finished.push(animationName ?? "?");
    },
  });
  const doc = {
    getAnimations: () => [
      animation("settings-enter"),
      animation("settings-pop"),
      animation("spinner"),
      animation(undefined),
      animation("settings-enter", true),
    ],
  } as unknown as Document;
  finishAnimations(/^settings-(enter|pop)$/, doc);
  expect(finished).toEqual(["settings-enter", "settings-pop"]);
  // A document with no animation list (an old engine, a test DOM) is left alone.
  finishAnimations(/./, {} as Document);
});
