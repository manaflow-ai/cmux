import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { experimentSwitches, setExperimentSwitches } = await import("../../../experiments/switches");
const { setHeaderState } = await import("../header/headerState");
const { resetKeepCountCacheForTest, useSessionInfoCloud } = await import("./useSessionInfoCloud");
const { KEEP_COUNT_SWITCH } = await import("../keep-count/keepCount");
const { CLOUD_TOGGLE_SWITCH } = await import("./hybridModel");
import type { KeepCount } from "../keep-count/keepCount";
import type { SessionInfoCloudControl } from "./SessionInfoCloud";

const priorSwitches = experimentSwitches();
const host = dom.window.document.getElementById("root")!;
const root = createRoot(host);

afterAll(async () => {
  act(() => root.render(null));
  act(() => root.unmount());
  resetKeepCountCacheForTest();
  setExperimentSwitches(priorSwitches);
  setHeaderState({ place: undefined });
  delete (dom.window as unknown as { cmuxAcpmuxActions?: Record<string, unknown> }).cmuxAcpmuxActions;
  await teardownDom(saved, { window: dom.window, scope });
});

test("useSessionInfoCloud updates returned control once cloud.hybrid.keepCount resolves asynchronously", async () => {
  resetKeepCountCacheForTest();
  setExperimentSwitches({
    ...priorSwitches,
    [CLOUD_TOGGLE_SWITCH]: true,
    [KEEP_COUNT_SWITCH]: true,
  });
  setHeaderState({
    place: {
      mode: "local",
      at: "local",
      modes: ["local", "cloud"],
      keep: { lit: false, waiting: false, used: 1, total: 3 },
    },
  });

  let resolveKeepCount!: (value: KeepCount) => void;
  const keepCountCalls: Array<Record<string, unknown>> = [];
  (
    dom.window as unknown as {
      cmuxAcpmuxActions?: Record<string, (params: Record<string, unknown>) => Promise<unknown>>;
    }
  ).cmuxAcpmuxActions = {
    "cloud.hybrid.keepCount": (params) => {
      keepCountCalls.push(params);
      return new Promise<KeepCount>((resolve) => {
        resolveKeepCount = resolve;
      });
    },
  };

  let latestControl: SessionInfoCloudControl | undefined;
  function Probe() {
    latestControl = useSessionInfoCloud("session-keep-count");
    return null;
  }

  await act(async () => {
    root.render(<Probe />);
  });

  expect(keepCountCalls).toHaveLength(1);
  expect(latestControl).toBeDefined();
  expect(latestControl?.keepCount).toBeUndefined();

  const reply: KeepCount = {
    plan: "pro",
    kept: 1,
    slots: 3,
    hoursUsed: 4,
    hours: 40,
    window: "month",
    hoursLow: false,
    next: { do: "keeps", after: 2 },
  };
  await act(async () => {
    resolveKeepCount(reply);
    await Promise.resolve();
  });

  expect(latestControl?.keepCount).toEqual(reply);
});
