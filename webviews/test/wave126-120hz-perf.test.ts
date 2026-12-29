import { afterEach, describe, expect, test } from "bun:test";
import {
  CHAT_LAYOUT,
  DEFAULT_CHAT_LAYOUT,
  applyChatLayout,
  configureChatLayout,
  resolveChatLayout,
} from "../src/agent-session/acpmux/chatLayout";
import { displayColumn } from "../src/agent-session/acpmux/chatWidth";
import { loadChiefFace, setChiefFaceHost } from "../src/agent-session/acpmux/chiefFace";
import { clearCloudModePick, cloudSendAgent, holdCloudModePick } from "../src/agent-session/acpmux/cloudModePick";
import { setMcpSettingsOpener } from "../src/agent-session/acpmux/cloudOptions/mcpSettingsOpener";
import { dismissFailure, isFailureDismissed } from "../src/agent-session/acpmux/conversation/dismissedFailures";
import { configureNoticeBodyLook, configureNoticeLook } from "../src/agent-session/acpmux/conversation/noticeLook";

afterEach(() => {
  setMcpSettingsOpener(undefined);
  configureNoticeLook("mark");
  configureNoticeBodyLook("body");
  configureChatLayout(null);
  clearCloudModePick();
  setChiefFaceHost(undefined);
});

describe("Wave 126 120Hz perf regressions", () => {
  test("chatLayout reuses DEFAULT_CHAT_LAYOUT singleton and skips redundant dataset writes", () => {
    expect(resolveChatLayout(null)).toBe(DEFAULT_CHAT_LAYOUT);
    expect(resolveChatLayout({})).toBe(DEFAULT_CHAT_LAYOUT);
    expect(
      resolveChatLayout({
        [CHAT_LAYOUT.composer.key]: "rounded",
        [CHAT_LAYOUT.header.key]: "full",
      }),
    ).toBe(DEFAULT_CHAT_LAYOUT);
    expect(
      resolveChatLayout({
        [CHAT_LAYOUT.composer.key]: "pill",
        [CHAT_LAYOUT.header.key]: "quiet",
      }),
    ).toEqual({ composer: "pill", header: "quiet" });

    const dataset: Record<string, string | undefined> = {};
    let writes = 0;
    const proxy = new Proxy(dataset, {
      set(target, prop, value) {
        writes += 1;
        target[String(prop)] = value;
        return true;
      },
      deleteProperty(target, prop) {
        writes += 1;
        delete target[String(prop)];
        return true;
      },
    });
    const fakeRoot = { dataset: proxy } as unknown as HTMLElement;
    applyChatLayout(fakeRoot, DEFAULT_CHAT_LAYOUT);
    expect(writes).toBe(0);
    applyChatLayout(fakeRoot, { composer: "pill", header: "quiet" });
    expect(writes).toBe(2);
    applyChatLayout(fakeRoot, { composer: "pill", header: "quiet" });
    expect(writes).toBe(2);
    applyChatLayout(fakeRoot, DEFAULT_CHAT_LAYOUT);
    expect(writes).toBe(4);
    applyChatLayout(fakeRoot, DEFAULT_CHAT_LAYOUT);
    expect(writes).toBe(4);
  });

  test("chatWidth reuses FULL_WIDTH_COLUMN singleton in fullWidth mode", () => {
    const a = displayColumn({ fullWidth: true, width: 800 } as never, 1);
    const b = displayColumn({ fullWidth: true, width: 960 } as never, 1.25);
    expect(a).toBe(b);
    expect(a).toEqual({ min: 0, max: Infinity });
  });

  test("cloudModePick builds cloudSendAgent without spread churn and skips unchanged clears", () => {
    holdCloudModePick("claude", "bypass");
    expect(cloudSendAgent("claude", "claude", "opus", true)).toEqual({
      harness: "claude",
      model: "opus",
      mode: "bypass",
      cloudOnly: true,
    });
    clearCloudModePick();
    clearCloudModePick();
    expect(cloudSendAgent("claude", "claude", undefined, false, null)).toEqual({
      harness: "claude",
    });
  });

  test("chiefFace parses reply once without Object.keys and drops empty replies", async () => {
    setChiefFaceHost(async (_method, params) => {
      if (params.chief === "empty") return { name: "   ", src: "https://not-data" };
      return { name: "  Chief  ", src: "data:image/png;base64,AAA", text: " C " };
    });
    expect(await loadChiefFace("empty")).toBeUndefined();
    expect(await loadChiefFace("leo")).toEqual({
      name: "Chief",
      src: "data:image/png;base64,AAA",
      text: "C",
    });
  });

  test("noticeLook, mcpSettingsOpener, and dismissedFailures preserve exact state semantics", () => {
    const opener = () => {};
    setMcpSettingsOpener(opener);
    setMcpSettingsOpener(opener);
    setMcpSettingsOpener(undefined);

    configureNoticeLook("tag");
    configureNoticeLook("invalid");
    configureNoticeBodyLook("wrap");
    configureNoticeBodyLook("invalid");

    expect(isFailureDismissed("chat-126", "row-1")).toBe(false);
    dismissFailure("chat-126", "row-1");
    expect(isFailureDismissed("chat-126", "row-1")).toBe(true);
  });
});
