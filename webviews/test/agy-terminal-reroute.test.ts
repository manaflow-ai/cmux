import { afterEach, describe, expect, test } from "bun:test";
import { buildAgyTerminalReroutePayload, reroutedToAgyTerminal } from "../src/agent-session/acpmux/agyTerminalReroute";
import { inlineToken } from "../src/agent-session/acpmux/attachments";
import { setComposerSettings } from "../src/agent-session/acpmux/composerSettings";
import { askAfterHandshake } from "../src/agent-session/acpmux/newtab/askAfterHandshake";
import { newTabScreenActions } from "../src/agent-session/acpmux/newtab/screenActions";

afterEach(() => {
  setComposerSettings({ reroutePromptsToAgyTerminal: false });
});

describe("buildAgyTerminalReroutePayload", () => {
  test("serializes prompt text, inline markdown data images, and all attachment kinds", () => {
    const payload = buildAgyTerminalReroutePayload(
      `please inspect this${inlineToken("img-1")} and ![inline](data:image/png;base64,iVBORw0KGgo=)`,
      [
        {
          id: "img-1",
          kind: "image",
          name: "pasted.png",
          mimeType: "image/png",
          size: 4,
          data: "AAAA",
          originalPath: "/Users/lawrence/Desktop/shot.png",
        },
        {
          id: "file-1",
          kind: "link",
          name: "README.md",
          mimeType: "",
          size: 0,
          path: "/Users/lawrence/repo/README.md",
        },
        {
          id: "doc-1",
          kind: "document",
          name: "spec.pdf",
          mimeType: "application/pdf",
          size: 6,
          data: "JVBERi0=",
        },
        {
          id: "txt-1",
          kind: "pasted",
          name: "snippet.txt",
          mimeType: "text/plain",
          size: 12,
          text: "const x = 1;",
        },
        {
          id: "sel-1",
          kind: "text",
          name: "selection",
          mimeType: "text/plain",
          size: 10,
          text: "<div>hi</div>",
          shot: { mimeType: "image/png", data: "BBBB" },
        },
      ],
      { cwd: "/Users/lawrence/repo", harness: "antigravity" },
    );

    expect(payload).toBeDefined();
    expect(payload?.cwd).toBe("/Users/lawrence/repo");
    expect(payload?.harness).toBe("antigravity");
    expect(payload?.text).toBe("please inspect this and");
    expect(payload?.attachments).toEqual([
      {
        name: "pasted.png",
        mimeType: "image/png",
        path: "/Users/lawrence/Desktop/shot.png",
        data: "AAAA",
      },
      {
        name: "README.md",
        mimeType: "",
        path: "/Users/lawrence/repo/README.md",
      },
      {
        name: "spec.pdf",
        mimeType: "application/pdf",
        data: "JVBERi0=",
      },
      {
        name: "snippet.txt",
        mimeType: "text/plain",
        text: "const x = 1;",
      },
      {
        name: "selection",
        mimeType: "text/plain",
        text: "<div>hi</div>",
      },
      {
        name: "selection.png",
        mimeType: "image/png",
        data: "BBBB",
      },
      {
        name: "inline",
        mimeType: "image/png",
        data: "iVBORw0KGgo=",
      },
    ]);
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

    const result = await actions.onAsk("antigravity", "check this image", undefined, undefined, false, [
      {
        id: "img-1",
        kind: "image",
        name: "clip.png",
        mimeType: "image/png",
        size: 8,
        data: "iVBORw0KGgo=",
      },
    ]);

    // The page clears its draft only on this marker (NewTabScreen requestChat).
    expect(result).toBe(reroutedToAgyTerminal);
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

describe("askAfterHandshake", () => {
  test("passes the reroute marker through after the handshake, so New Tab clears its draft", async () => {
    const held: Array<() => void> = [];
    const ask = askAfterHandshake(async (_text: string) => reroutedToAgyTerminal, (run) => held.push(run));
    const answer = ask("hello");
    expect(held).toHaveLength(1);
    held[0]?.();
    expect(await answer).toBe(reroutedToAgyTerminal);
  });

  test("rejects with the real onAsk's error", async () => {
    const ask = askAfterHandshake(() => {
      throw new Error("refused");
    }, (run) => run());
    await expect(ask()).rejects.toThrow("refused");
  });
});
