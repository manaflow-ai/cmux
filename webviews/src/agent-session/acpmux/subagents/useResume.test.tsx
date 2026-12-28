// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { RetryNote } from "./retryState";
import type { Subagent } from "./subagentFold";
import { useResumeRuns } from "./useResume";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const next: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(next)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, next);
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

const AGENT: Subagent = {
  id: "sub-1",
  parent: null,
  name: "Worker",
  state: "failed",
  startedAt: 1,
  endedAt: 2,
};

test("useResumeRuns deduplicates same-tick clicks, recovers from sync throws, and drops superseded answers", async () => {
  const container = installDom();
  let calls = 0;
  let throwSync = true;
  const resolvers: Array<(note: RetryNote | undefined) => void> = [];
  const resume = () => {
    calls += 1;
    if (throwSync) {
      throwSync = false;
      throw new Error("sync resume boom");
    }
    return new Promise<RetryNote | undefined>((resolve) => {
      resolvers.push(resolve);
    });
  };

  function Harness({ version }: { version: number }) {
    const runs = useResumeRuns();
    const state = runs.shown(AGENT.id, version);
    return (
      <div>
        <button type="button" data-resume="" onClick={() => runs.run(AGENT, version, resume)}>
          Resume
        </button>
        <output data-busy={String(Boolean(state?.busy))} data-key={state?.key ?? ""} />
      </div>
    );
  }

  await act(async () => {
    root = createRoot(container);
    root.render(<Harness version={1} />);
  });

  const btn = () => container.querySelector<HTMLButtonElement>("[data-resume]")!;
  const out = () => container.querySelector<HTMLElement>("output")!;

  // Sync throw settles with retry.failed and does not stay stuck busy.
  await act(async () => {
    btn().click();
    await Promise.resolve();
  });
  expect(calls).toBe(1);
  expect(out().dataset.busy).toBe("false");
  expect(out().dataset.key).toBe("retry.failed");

  // Same-tick double-click only calls resume once (does not stop & duplicate active wait).
  await act(async () => {
    const el = btn();
    el.click();
    el.click();
  });
  expect(calls).toBe(2);
  expect(resolvers).toHaveLength(1);
  expect(out().dataset.busy).toBe("true");

  // Advance version and trigger a new run; resolving the superseded run must not clear busy.
  await act(async () => {
    root!.render(<Harness version={2} />);
  });
  await act(async () => {
    btn().click();
  });
  expect(calls).toBe(3);
  expect(resolvers).toHaveLength(2);
  expect(out().dataset.busy).toBe("true");

  await act(async () => {
    resolvers[0]!("retry.gone");
    await Promise.resolve();
  });
  expect(out().dataset.busy).toBe("true");
  expect(out().dataset.key).toBe("");

  await act(async () => {
    resolvers[1]!("retry.nothingFailed");
    await Promise.resolve();
  });
  expect(out().dataset.busy).toBe("false");
  expect(out().dataset.key).toBe("retry.nothingFailed");

  // Accepting (undefined) keeps busy until version advances.
  await act(async () => {
    btn().click();
  });
  expect(calls).toBe(4);
  await act(async () => {
    resolvers[2]!(undefined);
    await Promise.resolve();
  });
  expect(out().dataset.busy).toBe("true");
  await act(async () => {
    root!.render(<Harness version={3} />);
  });
  expect(out().dataset.busy).toBe("false");
});
