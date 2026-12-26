import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { PlanBuildCard } from "./PlanBuildCard";
import type { PlanBuild, PlanBuildReply } from "./planBuild";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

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

const makeBuild = (buildId: string, turnsEnded = 2): PlanBuild => ({
  buildId,
  target: "compare",
  builds: [
    { sessionId: `${buildId}-c1`, name: "Claude", harness: "claude", branch: `cmux/${buildId}-a`, state: "done" },
    { sessionId: `${buildId}-c2`, name: "Codex", harness: "codex", branch: `cmux/${buildId}-b`, state: "done" },
  ],
  archived: [],
  turnsEnded,
});

const makeReply = (buildId: string, keptSessionId?: string): PlanBuildReply => ({
  buildId,
  keptSessionId,
  builds: [
    { sessionId: `${buildId}-c1`, added: 5, removed: 1, files: [{ path: "src/a.ts", added: 5, removed: 1 }] },
    { sessionId: `${buildId}-c2`, added: 2, removed: 0, files: [{ path: "src/b.ts", added: 2, removed: 0 }] },
  ],
});

test("switching builds clears prior kept/error state and drops late compare/keep responses from the old build", async () => {
  const container = installDom();
  root = createRoot(container);
  let resolveOldCompare!: (value: unknown) => void;
  let rejectOldKeep!: (reason: unknown) => void;
  const b1 = makeBuild("b1");
  const b2 = makeBuild("b2");

  await act(async () =>
    root!.render(
      <PlanBuildCard
        build={b1}
        sessionId="s1"
        onOpen={() => {}}
        compare={() =>
          new Promise((resolve) => {
            resolveOldCompare = resolve;
          })
        }
        keep={() =>
          new Promise((_, reject) => {
            rejectOldKeep = reject;
          })
        }
      />,
    ),
  );
  // Start keep on b1, then switch to b2 before b1's compare or keep settles.
  await act(async () => container.querySelector<HTMLButtonElement>(".acpmux-plan-builds-keep")!.click());
  expect(container.querySelector<HTMLButtonElement>(".acpmux-plan-builds-keep")!.disabled).toBe(true);

  await act(async () =>
    root!.render(
      <PlanBuildCard
        build={b2}
        sessionId="s1"
        onOpen={() => {}}
        compare={async () => makeReply("b2")}
        keep={async () => makeReply("b2", "b2-c1")}
      />,
    ),
  );
  // b2 starts fresh: Keep buttons are enabled and no alert shows.
  expect(container.querySelectorAll<HTMLButtonElement>(".acpmux-plan-builds-keep")).toHaveLength(2);
  expect(container.querySelector<HTMLButtonElement>(".acpmux-plan-builds-keep")!.disabled).toBe(false);
  expect(container.querySelector('[role="alert"]')).toBeNull();

  // Late compare (with keptSessionId!) and late keep rejection from b1 must not leak onto b2.
  await act(async () => {
    resolveOldCompare(makeReply("b1", "b1-c1"));
    rejectOldKeep(new Error("old keep failed"));
    await Promise.resolve();
  });
  expect(container.querySelector('[role="alert"]')).toBeNull();
  expect(container.querySelector(".acpmux-plan-builds")?.hasAttribute("data-kept")).toBe(false);
  expect(container.querySelectorAll<HTMLButtonElement>(".acpmux-plan-builds-keep")).toHaveLength(2);
});

test("a compare refresh during an in-flight keep does not strand keeping or drop keep's keptSessionId", async () => {
  const container = installDom();
  root = createRoot(container);
  let resolveKeep!: (value: unknown) => void;
  const b1 = makeBuild("b1", 1);

  await act(async () =>
    root!.render(
      <PlanBuildCard
        build={b1}
        sessionId="s1"
        onOpen={() => {}}
        compare={async () => makeReply("b1")}
        keep={() =>
          new Promise((resolve) => {
            resolveKeep = resolve;
          })
        }
      />,
    ),
  );
  await act(async () => container.querySelector<HTMLButtonElement>(".acpmux-plan-builds-keep")!.click());
  expect(container.querySelector<HTMLButtonElement>(".acpmux-plan-builds-keep")!.disabled).toBe(true);

  // turnsEnded updates while keep() is still in flight, triggering a compare() refresh.
  await act(async () =>
    root!.render(
      <PlanBuildCard
        build={makeBuild("b1", 2)}
        sessionId="s1"
        onOpen={() => {}}
        compare={async () => makeReply("b1")}
        keep={() =>
          new Promise((resolve) => {
            resolveKeep = resolve;
          })
        }
      />,
    ),
  );

  await act(async () => {
    resolveKeep(makeReply("b1", "b1-c1"));
    await Promise.resolve();
  });
  expect(container.querySelector(".acpmux-plan-builds")?.hasAttribute("data-kept")).toBe(true);
  expect(container.querySelectorAll(".acpmux-plan-builds-keep")).toHaveLength(0);
});
