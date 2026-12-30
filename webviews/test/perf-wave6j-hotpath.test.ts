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

describe("perf wave 6J hot-path parity", () => {
  test("sentVideosOf and sentVideoFor preserve framed notes, shape, and first-entry fallback", async () => {
    const env = setupDom();
    try {
      const mod = await importWithDom(() => import("../src/agent-session/acpmux/conversation/sentVideos"));
      const videos = [
        { name: "clip.mov", path: "/a/clip.mov", length: "0:05", width: 1280, height: 720 },
        { name: "clip.mov", path: "/b/clip.mov", length: "0:05", width: 1280, height: 720 },
      ];
      expect(mod.sentVideoFor({ name: "clip.mov", path: "/b/clip.mov" }, videos)?.path).toBe("/b/clip.mov");
      expect(mod.sentVideoFor({ name: "clip.mov", path: "/missing/clip.mov" }, videos)?.path).toBe("/a/clip.mov");
      expect(mod.sentVideoFor({ name: "other.mov", path: "/a/other.mov" }, videos)).toBeUndefined();

      const extracted = mod.sentVideosOf({
        text: "Frames from the video demo.mp4 (0:12, 1920×1080), in order, at: 0s",
        images: [
          { id: "img-1", mimeType: "image/jpeg", name: "demo.mp4 frame at 0s", src: "data:image/jpeg;base64,AA" },
        ],
        inlineParts: [{ kind: "file", name: "demo.mp4", uri: "file:///tmp/demo.mp4", mimeType: "video/mp4" }],
      });
      expect(extracted).toHaveLength(1);
      expect(extracted[0]?.name).toBe("demo.mp4");
      expect(extracted[0]?.path).toBe("/tmp/demo.mp4");
      expect(extracted[0]?.width).toBe(1920);
      expect(extracted[0]?.height).toBe(1080);
      expect(extracted[0]?.poster?.id).toBe("img-1");

      const noPoster = mod.sentVideosOf({
        text: "Frames from the video quiet.mp4 (0:04, 640×480), in order, at: 0s",
        inlineParts: [{ kind: "file", name: "quiet.mp4", uri: "file:///tmp/quiet.mp4", mimeType: "video/mp4" }],
      });
      expect(noPoster).toHaveLength(1);
      expect("poster" in noPoster[0]!).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("summarizeConnectors, attachmentOnlyPrompt, inlineOrder, and agentLinkProps preserve exact output", async () => {
    const env = setupDom();
    try {
      const [connectorMod, bubbleMod, refMod] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/session-info/connectorState"),
          import("../src/agent-session/acpmux/conversation/bubbleParts"),
          import("../src/agent-session/acpmux/conversation/sessionRefModel"),
        ]),
      );
      expect(connectorMod.summarizeConnectors([{ status: "connected" }, { status: "failed" }])).toEqual({
        kind: "reconnect",
        count: 1,
      });
      expect(connectorMod.summarizeConnectors([{ status: "pending" }, { status: "connected" }], true)).toEqual({
        kind: "connecting",
        count: 1,
      });
      expect(connectorMod.summarizeConnectors([{ status: "pending" }, { status: "connected" }], false)).toEqual({
        kind: "loaded",
        count: 2,
      });

      const imgPart = { kind: "image" as const, id: "i1", mimeType: "image/png", src: "data:image/png;base64,AA" };
      const filePart = { kind: "file" as const, name: "doc.pdf", uri: "file:///tmp/doc.pdf" };
      const textPart = { kind: "text" as const, text: "hello" };
      expect(bubbleMod.attachmentOnlyPrompt({ text: "", inlineParts: [imgPart, filePart] })).toBe(true);
      expect(bubbleMod.attachmentOnlyPrompt({ text: "", inlineParts: [imgPart, textPart] })).toBe(false);
      expect(bubbleMod.inlineOrder([textPart, imgPart, filePart], [textPart, imgPart])).toEqual([
        textPart,
        imgPart,
        filePart,
      ]);

      const closedProps = refMod.agentLinkProps("q", null, undefined);
      expect("data-open-session" in closedProps).toBe(false);
      expect("data-open-session-sender" in closedProps).toBe(false);
      const openProps = refMod.agentLinkProps("q", { sessionId: "s-1" }, () => {}, true);
      expect(openProps["data-open-session"]).toBe("s-1");
      expect(openProps["data-open-session-sender"]).toBe("");
      const nonSenderProps = refMod.agentLinkProps("q", { sessionId: "s-2" }, () => {}, false);
      expect(nonSenderProps["data-open-session"]).toBe("s-2");
      expect("data-open-session-sender" in nonSenderProps).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("AgentMcpServers runs/words and store listeners preserve single- and multi-subscriber semantics", async () => {
    const env = setupDom();
    try {
      const [mcpMod, layoutMod, cloudMod] = await importWithDom(() =>
        Promise.all([
          import("../src/pages/settings/components/AgentMcpServers"),
          import("../src/agent-session/acpmux/chatLayout"),
          import("../src/agent-session/acpmux/cloudModePick"),
        ]),
      );
      expect(
        mcpMod.runs({
          agent: "claude",
          scope: "user",
          name: "s1",
          transport: "stdio",
          command: "npx",
          args: ["-y", "pkg"],
          url: null,
          headers: [],
          env: [],
          shadowed: false,
          file: "/tmp/a.json",
          enabled: true,
          removable: true,
        }),
      ).toBe("npx -y pkg");
      expect(
        mcpMod.runs({
          agent: "claude",
          scope: "user",
          name: "s2",
          transport: "stdio",
          command: "  uvx  ",
          args: [],
          url: null,
          headers: [],
          env: [],
          shadowed: false,
          file: "/tmp/a.json",
          enabled: true,
          removable: true,
        }),
      ).toBe("uvx");
      expect(mcpMod.words(`node "hello world" 'two words' --flag`)).toEqual([
        "node",
        "hello world",
        "two words",
        "--flag",
      ]);

      layoutMod.configureChatLayout({ "agentPane.display.layout.composer": "pill" });
      expect(env.dom.window.document.documentElement.dataset.chatComposer).toBe("pill");
      layoutMod.configureChatLayout({});
      expect(env.dom.window.document.documentElement.dataset.chatComposer).toBeUndefined();

      cloudMod.holdCloudModePick("claude", "plan");
      expect(cloudMod.cloudStartModePick("claude")).toEqual({ mode: "plan" });
      cloudMod.clearCloudModePick();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
