import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { TRUST_READ_TIMEOUT_MS, type TrustSource } from "./folderTrust";
import { useFolderTrustAsk } from "./useFolderTrustAsk";
import { settleReact } from "../../../test/support/domTeardown";

// rs-int-18 run 3 (also rs-chatp-3 run 1, rs-chatp-4 run 12, rs-chatp-6 run 4): a new chat in a Space whose
// computer is an SSH host sent one `acp.trust.get` and got "unknown, undecided" after 1997 ms, over the host's
// link. The pane waited TRUST_READ_TIMEOUT_MS (1500 ms) for it, took the late answer as "can't say", and drew
// no "Trust folder" card; the chat's start was then refused (`agent_session.untrusted_folder`). The timeout only
// stops Send waiting: the host's answer, whenever it comes, draws the question. The test fires the read's timer
// itself and answers the read after it, so the order is forced, with no wait.

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
/// The trust read's timers, fired by the test.
let readTimers: (() => void)[] = [];

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  readTimers = [];
  const real = dom.window.setTimeout.bind(dom.window);
  dom.window.setTimeout = ((handler: () => void, ms?: number) => {
    if (ms !== TRUST_READ_TIMEOUT_MS) return real(handler, ms);
    readTimers.push(handler);
    return readTimers.length;
  }) as typeof dom.window.setTimeout;
  dom.window.clearTimeout = (() => {}) as typeof dom.window.clearTimeout;
  for (const key of ["window", "document", "localStorage", "IS_REACT_ACT_ENVIRONMENT"]) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  act(() => root?.unmount());
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
});

const hostFolder = "/tmp/rs-proof-rs-int-18-4cab89";

/// The SSH host's trust source: each read waits until the test answers it.
function slowHost() {
  const pending: ((value: unknown) => void)[] = [];
  const source: TrustSource = {
    get: (cwd: string) =>
      new Promise((resolve) => {
        pending.push(() =>
          resolve({
            repo: null,
            via: null,
            level: "unknown",
            decided: false,
            harnesses: { claude: "unknown", codex: "unknown" },
            auto: null,
            cwd,
          }),
        );
      }),
    set: async () => ({}),
  };
  return { source, pending };
}

type View = { ask?: { state?: string; cwd?: string }; blocked?: { reason?: string } };

function render(source: TrustSource, view: View) {
  function Probe() {
    // A new chat on the host: no session yet, its stand-in agent, its folder chosen; a remote chat whose wire
    // answers the question (`acp.trust.set` listed) and whose folder is not on this Mac.
    const trust = useFolderTrustAsk(
      source,
      { cwd: hostFolder, family: "rs-proof-4cab89", prompts: 0, authority: "machine:ssh-523206a71168", visit: "v1" },
      true,
      false,
    );
    view.ask = trust.ask as View["ask"];
    view.blocked = trust.blocked;
    return null;
  }
  return <Probe />;
}

/// Lets the read's promise chain and React's updates run (no timer).
async function flush() {
  for (let turn = 0; turn < 5; turn += 1) await Promise.resolve();
}

test("a host's trust answer that comes after the read timeout still draws Trust folder", async () => {
  const { source, pending } = slowHost();
  const view: View = {};
  await act(async () => root!.render(render(source, view)));
  expect(pending.length).toBe(1);
  expect(view.ask).toBeUndefined();

  // 1500 ms pass with no answer: Send stops waiting, nothing is asked yet.
  await act(async () => {
    for (const fire of readTimers.splice(0)) fire();
    await flush();
  });
  expect(view.ask).toBeUndefined();
  expect(view.blocked).toBeUndefined();

  // The host answers at 1997 ms: the folder has no answer, so the chat asks before its first prompt.
  await act(async () => {
    pending[0]!(undefined);
    await flush();
  });
  expect(view.ask?.state).toBe("ask");
  expect(view.ask?.cwd).toBe(hostFolder);
  expect(view.blocked?.reason).toBe("trust.answerFirst");
  expect(pending.length).toBe(1);
});

test("a host's answer within the timeout draws Trust folder as before", async () => {
  const { source, pending } = slowHost();
  const view: View = {};
  await act(async () => root!.render(render(source, view)));
  await act(async () => {
    pending[0]!(undefined);
    await flush();
  });
  expect(view.ask?.state).toBe("ask");
  expect(view.ask?.cwd).toBe(hostFolder);
});
