import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Node", dom.window.Node);
  bind("Event", dom.window.Event);
  bind("CustomEvent", dom.window.CustomEvent);
  return { dom, saved };
}

describe("Wave 5S hot-path allocation & key-omission parity", () => {
  test("vimKeys, popupSize, and peerStatuses preserve exact optional key omission", async () => {
    const env = setupDom();
    try {
      const { handleVimKey } = await importWithDom(() => import("../src/agent-session/acpmux/composer/vimKeys"));
      const { popupSize } = await importWithDom(() => import("../src/ui/PopupResize"));
      const { peerStatusFromStatus } = await importWithDom(() => import("../src/agent-session/acpmux/chatUnavailable"));

      const res = handleVimKey({ mode: "normal", pending: "" }, { key: "i" }, "hello", 2);
      expect(res.handled).toBe(true);
      expect(res.state.mode).toBe("insert");
      expect("value" in res).toBe(false);

      const size = popupSize("wave5s-unset-popup");
      expect(size).toEqual({});
      expect("width" in size).toBe(false);
      expect("height" in size).toBe(false);

      const peers = peerStatusFromStatus({
        peers: [
          { name: "peer-a", connected: true },
          { name: "peer-b", state: "offline", lastSeen: 1000, attempts: 2 },
        ],
      });
      expect(peers["peer-a"]).toEqual({ connected: true });
      expect("state" in peers["peer-a"]!).toBe(false);
      expect("lastSeen" in peers["peer-a"]!).toBe(false);
      expect(peers["peer-b"]).toEqual({ state: "offline", lastSeen: 1000, attempts: 2 });
      expect("connected" in peers["peer-b"]!).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("parseAccountRow and sideQuestionPrompt preserve exact shapes", async () => {
    const env = setupDom();
    try {
      const { parseAccountRow } = await importWithDom(() => import("../src/pages/shared/signIn/accountSignIn"));
      const { sideQuestionPrompt } = await importWithDom(
        () => import("../src/agent-session/acpmux/needsYou/needsYouModel"),
      );

      const row = parseAccountRow({ id: "gh-1", family: "github", name: "octocat", signedIn: true });
      expect(row).toEqual({
        id: "gh-1",
        family: "github",
        name: "octocat",
        signedIn: true,
        default: false,
        builtin: false,
      });
      expect(row && "email" in row).toBe(false);
      expect(row && "plan" in row).toBe(false);
      expect(parseAccountRow({ id: "x", family: "unknown", name: "bad" })).toBeUndefined();

      const prompt = sideQuestionPrompt(
        {
          id: "ny-1",
          kind: "approval",
          sessionId: "s-1",
          ask: "Run deploy?",
          who: { name: "Claude", chief: false },
          at: 100,
          answers: [],
        },
        "Is it safe?",
      );
      expect(prompt).toContain("The ask (approval): Run deploy?");
      expect(prompt).toContain("My question: Is it safe?");
      expect(prompt).not.toContain("Details:");
      expect(prompt).not.toContain("Choices:");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
