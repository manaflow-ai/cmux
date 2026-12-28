// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { useMachineShare } from "./MachineShareAction";
import { settleReact } from "../../../test/support/domTeardown";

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

test("useMachineShare deduplicates same-tick share/recheck clicks and drops stale outcomes after refusal change or unmount", async () => {
  const container = installDom();
  let calls = 0;
  let shared = 0;
  let retries = 0;
  const resolvers: Array<{ resolve: (v: unknown) => void; reject: (e: unknown) => void }> = [];
  const call = () => {
    calls += 1;
    return new Promise((resolve, reject) => {
      resolvers.push({ resolve, reject });
    });
  };

  function Harness({ error }: { error: string }) {
    const action = useMachineShare(
      { machine: "dev-box", call },
      { code: "agent_session.team_vm_blocked", error },
      () => {
        retries += 1;
      },
      () => {
        shared += 1;
      },
    );
    return (
      <div>
        {action.button}
        {action.retry && (
          <button type="button" data-retry="" onClick={action.retry}>
            Retry
          </button>
        )}
        <output>{action.line ?? ""}</output>
      </div>
    );
  }

  await act(async () => {
    root = createRoot(container);
    root.render(<Harness error="first" />);
  });

  // Same-tick double-click on Share with Me calls share.call only once.
  const shareBtn = container.querySelector<HTMLButtonElement>("[data-machine-share='share']")!;
  await act(async () => {
    shareBtn.click();
    shareBtn.click();
  });
  expect(calls).toBe(1);

  // Switch refusal before the first call resolves: resolving it must NOT invoke onShared.
  await act(async () => {
    root!.render(<Harness error="second" />);
  });
  await act(async () => {
    resolvers[0]!.resolve({});
    await Promise.resolve();
  });
  expect(shared).toBe(0);

  // Trigger share on the second refusal and reject with forbidden so Retry (recheck) appears.
  const shareBtn2 = container.querySelector<HTMLButtonElement>("[data-machine-share='share']")!;
  await act(async () => {
    shareBtn2.click();
  });
  expect(calls).toBe(2);
  await act(async () => {
    resolvers[1]!.reject({ code: "machine.creator_or_admin" });
    await Promise.resolve();
  });

  const retryBtn = container.querySelector<HTMLButtonElement>("[data-retry]")!;
  expect(retryBtn).not.toBeNull();

  // Same-tick double-click on Retry deduplicates recheck.
  await act(async () => {
    retryBtn.click();
    retryBtn.click();
  });
  expect(calls).toBe(3);

  // Unmount while recheck is pending: resolving must not invoke onRetry or onShared.
  await act(async () => {
    root!.unmount();
    root = undefined;
  });
  await act(async () => {
    resolvers[2]!.resolve({});
    await Promise.resolve();
  });
  expect(shared).toBe(0);
  expect(retries).toBe(0);
});
