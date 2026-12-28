// l10n-allow-file: test fixtures (made-up folders).
// Trust pressed here for a chat on another Mac only asks the person at that Mac (`agent-session-trust`
// answers `asked`). The pane says so, keeps the refused prompt, and sends it once that person allowed
// the folder; with no Allow it asks here again.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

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
  MouseEvent: dom.window.MouseEvent,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { useFolderTrustAsk } = await import("../src/agent-session/acpmux/useFolderTrustAsk");
const { TrustAsk } = await import("../src/agent-session/acpmux/TrustAsk");
type Hook = ReturnType<typeof useFolderTrustAsk>;

const host = dom.window.document.getElementById("root")!;
const root = createRoot(host);
afterAll(async () => {
  act(() => root.unmount());
  await teardownDom(saved, { window: dom.window, scope });
});

/// The other Mac: Trust there only asks, until `answer` is what the person there chose.
function otherMac() {
  const sets: string[] = [];
  let answer: "none" | "waits" | "allowed" | "declined" | "quiet" | "full" = "none";
  return {
    sets,
    answers: (next: typeof answer) => (answer = next),
    source: {
      get: async (cwd: string) =>
        answer === "allowed"
          ? { cwd, level: "trusted", decided: true }
          : { cwd, level: "unknown", decided: false, ...(answer === "waits" ? { asked: true } : {}) },
      set: async (cwd: string, level: string) => {
        sets.push(level);
        // The person there chose Not Now a moment ago: they are not asked again yet.
        if (answer === "quiet") throw Object.assign(new Error("trust.declined: no"), { reason: "trust.declined" });
        if (answer === "full") throw Object.assign(new Error("trust.full: no"), { reason: "trust.full" });
        answer = "waits";
        return { cwd, level: "unknown", asked: true };
      },
    },
  };
}

let shown: Hook | undefined;
function Pane({ mac, cwd }: { mac: ReturnType<typeof otherMac>; cwd: string }) {
  shown = useFolderTrustAsk(mac.source, { sessionId: "far-chat", cwd, family: "claude", prompts: 1 }, true, false);
  return shown.ask ? (
    <TrustAsk
      ask={shown.ask}
      agent="Claude Code"
      onTrust={shown.trust}
      onDistrust={shown.distrust}
      onUndo={shown.undo}
    />
  ) : null;
}

const button = () => host.querySelector<HTMLButtonElement>("button.acpmux-trust-ask-primary");

/// The pane's wait between two reads of the other Mac, cut short.
const wait = globalThis.setTimeout;
globalThis.setTimeout = ((run: () => void, ms?: number) => wait(run, ms === 3000 ? 5 : ms)) as typeof setTimeout;
afterAll(() => {
  globalThis.setTimeout = wait;
});
const readsPass = () => act(async () => void (await new Promise((done) => wait(done, 60))));

async function pressTrust(cwd: string) {
  const mac = otherMac();
  await act(async () => root.render(<Pane key={cwd} mac={mac} cwd={cwd} />));
  let sent = 0;
  await act(async () => {
    shown!.refused(Object.assign(new Error("untrusted"), { reason: "trust.pending", cwd }), () => (sent += 1));
  });
  await act(async () => button()!.click());
  return { mac, sent: () => sent };
}

test("Trust for another Mac's folder waits for the person there, then sends the prompt once", async () => {
  const { mac, sent } = await pressTrust("/far/allowed");
  expect(mac.sets).toEqual(["trusted"]);
  expect(shown!.ask?.state).toBe("asked");
  expect(shown!.trusted).toBe(false);
  expect(shown!.blocked?.reason).toBe("trust.asked");
  expect(host.textContent).toContain("Waiting for the person at the other Mac");
  expect(button()).toBeNull();
  await readsPass();
  expect(shown!.ask?.state).toBe("asked");
  expect(sent()).toBe(0);
  mac.answers("allowed");
  await readsPass();
  expect(shown!.trusted).toBe(true);
  expect(shown!.ask).toBeUndefined();
  expect(sent()).toBe(1);
});

test("Not Now at the other Mac brings the question back and says why", async () => {
  const { mac, sent } = await pressTrust("/far/declined");
  mac.answers("declined");
  await readsPass();
  expect(shown!.ask).toMatchObject({ state: "ask", declined: true });
  expect(host.textContent).toContain("The folder was not allowed on the other Mac");
  expect(sent()).toBe(0);
  await act(async () => button()!.click());
  expect(mac.sets).toEqual(["trusted", "trusted"]);
  expect(shown!.ask?.state).toBe("asked");
  mac.answers("allowed");
  await readsPass();
  expect(sent()).toBe(1);
});

test("Trust again soon after a Not Now says when the other Mac can be asked", async () => {
  const mac = otherMac();
  await act(async () => root.render(<Pane key="quiet" mac={mac} cwd="/far/quiet" />));
  await act(async () => {
    shown!.refused(Object.assign(new Error("untrusted"), { reason: "trust.pending", cwd: "/far/quiet" }), () => {});
  });
  mac.answers("quiet");
  await act(async () => button()!.click());
  expect(shown!.ask?.state).toBe("failed");
  expect(shown!.trusted).toBe(false);
  expect(host.textContent).toContain("You can ask there again in an hour");
});

test("Trust for a Mac with too many open questions says so", async () => {
  const mac = otherMac();
  await act(async () => root.render(<Pane key="full" mac={mac} cwd="/far/full" />));
  await act(async () => {
    shown!.refused(Object.assign(new Error("untrusted"), { reason: "trust.pending", cwd: "/far/full" }), () => {});
  });
  mac.answers("full");
  await act(async () => button()!.click());
  expect(shown!.ask?.state).toBe("failed");
  expect(host.textContent).toContain("too many questions waiting");
});

test("a chat opened while the question is out shows that it waits", async () => {
  const mac = otherMac();
  mac.answers("waits");
  await act(async () => root.render(<Pane key="reopened" mac={mac} cwd="/far/reopened" />));
  expect(shown!.ask?.state).toBe("asked");
  mac.answers("allowed");
  await readsPass();
  expect(shown!.trusted).toBe(true);
});
