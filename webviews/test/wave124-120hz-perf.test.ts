import { afterEach, describe, expect, test } from "bun:test";
import { setPreviewComposerLook } from "../src/agent-session/acpmux/composerLook";
import {
  configureSentLook,
  recipientPlace,
  targetChat,
} from "../src/agent-session/acpmux/conversation/sentMessageLineModel";
import { machineLink, readMachineLink, setMachineLink } from "../src/agent-session/acpmux/machineLink";
import {
  readRemoteControl,
  remoteControl,
  setRemoteControl,
  toggleRemoteControl,
} from "../src/agent-session/acpmux/remoteControl";
import {
  DEFAULT_SENDER_ICON_LOOK,
  SENDER_ICON_BADGE_KEY,
  SENDER_ICON_CORNER_KEY,
  SENDER_ICON_LEAD_KEY,
  configureSenderIconLook,
  resolveSenderIconLook,
  senderIconLook,
} from "../src/agent-session/acpmux/subagents/senderIconLook";
import { SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import { getToolMentionTile, registerToolMentionTiles } from "../src/agent-session/acpmux/toolMentionTileStore";
import { SetupCardStore } from "../src/pages/setup-card/store";
import type { PageClient } from "../src/pages/shared/pageClient";

afterEach(() => {
  setMachineLink(null);
  setRemoteControl(null);
  setPreviewComposerLook(undefined);
  configureSentLook("sentence");
  configureSenderIconLook({});
});

describe("Wave 124 120Hz perf regressions", () => {
  test("remoteControl reuses singleton ON/OFF states and rolls back on failure", async () => {
    const a = readRemoteControl({ on: true });
    const b = readRemoteControl({ on: true });
    expect(a).toBe(b);
    expect(readRemoteControl({ on: false })).toBe(readRemoteControl({ on: false }));
    setRemoteControl({ on: false });
    expect(remoteControl()).toEqual({ on: false });
    await toggleRemoteControl(true, async () => {
      throw new Error("denied");
    });
    expect(remoteControl()).toEqual({ on: false });
  });

  test("machineLink parses optional fields without conditional spreads", () => {
    const minimal = readMachineLink({ machine: "box", link: "ssh", words: "Connected" });
    expect(minimal).toEqual({ machine: "box", link: "ssh", words: "Connected" });
    expect("status" in minimal!).toBe(false);
    expect("detail" in minimal!).toBe(false);
    expect("retryAt" in minimal!).toBe(false);

    setMachineLink({ machine: "box", link: "ssh", words: "Reconnecting", status: "resuming", retryAt: 1000 });
    expect(machineLink()).toEqual({
      machine: "box",
      link: "ssh",
      words: "Reconnecting",
      status: "resuming",
      retryAt: 1000,
    });
  });

  test("sentMessageLineModel hoisted regexes and single host-target lookup", () => {
    configureSentLook("quote");
    configureSentLook("invalid");
    expect(recipientPlace("peer/worker", undefined)).toEqual({ name: "worker", host: "peer" });
    expect(recipientPlace("reports:leo", undefined)).toEqual({ name: "reports:leo" });

    const store = new SubsessionStore();
    store.set([
      {
        sessionId: "s-1",
        name: "peer/worker",
        peer: "peer",
        status: "running",
      } as never,
    ]);
    expect(targetChat(store, "peer:worker")).toBe("s-1");
    expect(targetChat(store, "other:worker")).toBeUndefined();
  });

  test("senderIconLook resolves via direct equality without .find closures", () => {
    expect(resolveSenderIconLook({})).toEqual(DEFAULT_SENDER_ICON_LOOK);
    configureSenderIconLook({
      [SENDER_ICON_LEAD_KEY]: "session",
      [SENDER_ICON_BADGE_KEY]: "robot",
      [SENDER_ICON_CORNER_KEY]: "top-left",
    });
    expect(senderIconLook()).toEqual({ lead: "session", badge: "robot", corner: "top-left" });
  });

  test("SetupCardStore, toolMentionTileStore, and composerLook COW notifications", async () => {
    const fakeClient = {
      call: async () => ({ done: true }),
      subscribe: async () => () => {},
    } as unknown as PageClient;
    const store = new SetupCardStore(fakeClient);
    let emits = 0;
    const stop = store.subscribe(() => {
      emits += 1;
    });
    try {
      await store.start();
      expect(emits).toBe(1);
      expect(store.getSnapshot()).toEqual({ done: true } as never);
      store.stop();
    } finally {
      stop();
    }

    registerToolMentionTiles({ "computer-use": "data:cu", "browser-use": "data:bu" });
    expect(getToolMentionTile("computer-use")).toBe("data:cu");
    setPreviewComposerLook("studio");
  });
});
