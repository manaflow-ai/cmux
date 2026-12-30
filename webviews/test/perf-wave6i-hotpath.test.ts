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
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 6I hot-path parity", () => {
  test("rowLayout and dev-host/host preserve exact parity without spreads or ??=", async () => {
    const env = setupDom();
    try {
      const [{ readLayout, writeLayout, removeLine }, { devHostParams, devHostReply }] = await importWithDom(() =>
        Promise.all([import("../src/pages/settings/rowLayout"), import("../src/dev-host/host")]),
      );

      const layout = readLayout([
        ["icon", "name", "directory", "working"],
        ["branch", "ports"],
      ]);
      expect(layout).not.toBeNull();
      expect(writeLayout(layout!)).toEqual([
        ["icon", "name", "directory", "working"],
        ["branch", "ports"],
      ]);
      expect(removeLine(layout!, 0).lines).toEqual([[], ["branch", "ports"]]);

      const host = devHostParams("#endpoint=ws://127.0.0.1:9000&token=secret&newtab=1&machine=mac");
      expect(host?.endpoint).toBe("ws://127.0.0.1:9000");
      expect(host?.newTab).toBe(true);
      const reply = devHostReply(host!, { id: "1", method: "cmux.agent.handshake" });
      expect("ok" in reply && reply.ok).toBe(true);
      if ("ok" in reply && reply.ok) {
        const value = reply.value as Record<string, unknown>;
        expect(value.newTab).toBe(true);
        expect(value.machineName).toBe("mac");
        expect("sessionMustExist" in value).toBe(false);
      }
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("producedLinks and pendingSteerModel preserve exact parity without spreads or intermediate arrays", async () => {
    const env = setupDom();
    try {
      const [{ producedLinks }, { takeBackSteer }] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/session-info/producedLinks"),
          import("../src/agent-session/acpmux/conversation/pendingSteerModel"),
        ]),
      );

      const links = producedLinks(
        [
          {
            id: "r1",
            version: 1,
            at: 1,
            kind: "assistant",
            text: "Opened https://github.com/manaflow-ai/cmux/pull/42 and merged https://github.com/manaflow-ai/cmux/pull/42",
          },
        ],
        "manaflow-ai/cmux",
      );
      expect(links).toHaveLength(1);
      expect(links[0]!.kind).toBe("pullRequest");
      expect(links[0]!.merged).toBe(true);

      let restoredText = "";
      const outcome = await takeBackSteer(
        {
          id: "u1",
          version: 1,
          at: 1,
          kind: "user",
          text: "follow up",
          steer: "waiting",
          steerPromptId: "p1",
          images: [{ id: "img1", mimeType: "image/png" }],
        },
        {
          withdraw: async () => true,
          attachments: async () => [
            { id: "a1", kind: "image", name: "a.png", mimeType: "image/png", size: 3, data: "abc" },
          ],
          restore: (text) => {
            restoredText = text;
          },
        },
      );
      expect(outcome).toBe("back");
      expect(restoredText).toBe("follow up");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
