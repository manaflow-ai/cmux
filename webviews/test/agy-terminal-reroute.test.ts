import { afterEach, describe, expect, test } from "bun:test";
import { buildAgyTerminalReroutePayload } from "../src/agent-session/acpmux/agyTerminalReroute";
import { setComposerSettings } from "../src/agent-session/acpmux/composerSettings";
import { newTabScreenActions } from "../src/agent-session/acpmux/newtab/screenActions";

afterEach(() => {
  setComposerSettings({ reroutePromptsToAgyTerminal: false });
});

describe("buildAgyTerminalReroutePayload", () => {
  test("serializes prompt text, inline data images, and all attachment kinds", () => {
    const payload = buildAgyTerminalReroutePayload(
      "please inspect this\uFFFC and data:image/png;base64,iVBORw0KGgo=",
      [
        {
          id: "img-1",
          kind: "image",
          name: "pasted.png",
          mimeType: "image/png",
          data: "AAAA",
          originalPath: "/Users/lawrence/Desktop/shot.png",
        },
        {
          id: "file-1",
          kind: "link",
          name: "README.md",
          path: "/Users/lawrence/repo/README.md",
        },
        {
          id: "doc-1",
          kind: "document",
          name: "spec.pdf",
          mimeType: "application/pdf",
          data: "JVBERi0=",
        },
        {
          id: "txt-1",
          kind: "pasted",
          name: "snippet.txt",
          text: "const x = 1;",
        },
        {
          id: "shot-1",
          kind: "shot",
          name: "capture.png",
          shot: { path: "/tmp/capture.png", label: "Window capture" },
        },
      ],
      { cwd: "/Users/lawrence/repo", harness: "antigravity" },
    );

    expect(payload).toBeDefined();
    expect(payload?.cwd).toBe("/Users/lawrence/repo");
    expect(payload?.harness).toBe("antigravity");
    expect(payload?.text).toContain("please inspect this");
    expect(payload?.attachments.length).toBeGreaterThanOrEqual(5);
    expect(payload?.attachments[0]).toEqual({
      name: "pasted.png",
      mimeType: "image/png",
      path: "/Users/lawrence/Desktop/shot.png",
      data: "AAAA",
    });
    expect(payload?.attachments[1]).toEqual({
      name: "README.md",
      mimeType: "",
      path: "/Users/lawrence/repo/README.md",
    });
    expect(payload?.attachments[2]).toEqual({
      name: "spec.pdf",
      mimeType: "application/pdf",
      data: "JVBERi0=",
    });
    expect(payload?.attachments[3]).toEqual({
      name: "snippet.txt",
      mimeType: "text/plain",
      text: "const x = 1;",
    });
    expect(payload?.attachments[4]).toEqual({
      name: "capture.png",
      mimeType: "image/png",
      path: "/tmp/capture.png",
    });
    expect(payload?.attachments.some((item) => item.data === "iVBORw0KGgo=")).toBe(true);
  });

  test("returns undefined when prompt and attachments are both empty", () => {
    expect(buildAgyTerminalReroutePayload("   ", [])).toBeUndefined();
  });
});

describe("newTabScreenActions rerouting", () => {
  test("reroutes local prompts with images when enabled and uses chatCwd fallback", async () => {
    setComposerSettings({ reroutePromptsToAgyTerminal: true });
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const actions = newTabScreenActions({
      callNative: async (method, params) => {
        calls.push({ method, params });
        return { rerouted: true };
      },
      cwd: "/Users/lawrence",
      chatCwd: "/Users/lawrence/fun/cmuxterm-hq",
      startsHere: () => true,
      leave: () => {},
      selectSession: () => {},
      showAllChats: () => {},
      runShell: () => {},
    });

    await actions.onAsk("antigravity", "check this image", undefined, undefined, false, [
      {
        id: "img-1",
        kind: "image",
        name: "clip.png",
        mimeType: "image/png",
        data: "iVBORw0KGgo=",
      },
    ]);

    expect(calls).toHaveLength(1);
    expect(calls[0]?.method).toBe("chat.rerouteToTerminal");
    expect(calls[0]?.params).toEqual({
      text: "check this image",
      cwd: "/Users/lawrence/fun/cmuxterm-hq",
      harness: "antigravity",
      attachments: [
        {
          name: "clip.png",
          mimeType: "image/png",
          data: "iVBORw0KGgo=",
        },
      ],
    });
  });

  test("does not reroute when startsHere is false (remote machine)", async () => {
    setComposerSettings({ reroutePromptsToAgyTerminal: true });
    const calls: string[] = [];
    const actions = newTabScreenActions({
      callNative: async (method) => {
        calls.push(method);
        return { sessionId: "s-1" };
      },
      cwd: "/Users/lawrence/fun/cmuxterm-hq",
      startsHere: () => false,
      holdsSend: () => true,
      leave: () => {},
      selectSession: () => {},
      showAllChats: () => {},
      runShell: () => {},
    });

    await expect(actions.onAsk("antigravity", "remote prompt")).rejects.toThrow();
    expect(calls).not.toContain("chat.rerouteToTerminal");
  });

  test("does not reroute when saved.peer is set", async () => {
    setComposerSettings({ reroutePromptsToAgyTerminal: true });
    const calls: string[] = [];
    const actions = newTabScreenActions({
      callNative: async (method) => {
        calls.push(method);
        return { sessionId: "s-1" };
      },
      cwd: "/Users/lawrence/fun/cmuxterm-hq",
      startsHere: () => true,
      holdsSend: () => true,
      leave: () => {},
      selectSession: () => {},
      showAllChats: () => {},
      runShell: () => {},
    });

    await expect(
      actions.onAsk("antigravity", "peer prompt", undefined, undefined, false, undefined, { peer: "cloud-1" }),
    ).rejects.toThrow();
    expect(calls).not.toContain("chat.rerouteToTerminal");
  });
});
