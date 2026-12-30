import { afterEach, describe, expect, test } from "bun:test";
import { extensionCommandsFrom } from "../src/agent-session/acpmux/composer/extensionCommands";
import { extensionMentionsFrom, mentionPrefixesFrom } from "../src/agent-session/acpmux/composer/extensionMentions";
import {
  dismissedRecapKeys,
  recapDismissed,
  rememberRecapDismissed,
  subscribeRecapDismissed,
} from "../src/agent-session/acpmux/conversation/recapDismissed";
import { subscribeColorScheme } from "../src/pages/changelog/colorScheme";
import { SlackConnectionController, validBotName, validConfigToken } from "../src/pages/settings/slackConnection";
import {
  DEVICE_SYMBOLS,
  deviceKindOfSymbol,
  knownDeviceKind,
  noteDeviceKinds,
  resetDeviceKinds,
} from "../src/ui/deviceKinds";
import { onPopupInsetChange, popupInsetOf, setPopupInsetTop } from "../src/ui/popupInset";

afterEach(() => {
  resetDeviceKinds();
  setPopupInsetTop(0, "tabRow");
  setPopupInsetTop(0, "find");
});

describe("Wave 129 120Hz perf regressions", () => {
  test("deviceKinds uses O(1) symbol lookup and skips redundant peer merges", () => {
    expect(deviceKindOfSymbol(DEVICE_SYMBOLS["mac-mini"])).toBe("mac-mini");
    expect(deviceKindOfSymbol("nonexistent")).toBeUndefined();

    noteDeviceKinds({
      device: "mac-mini",
      peers: [{ name: "box", url: "wss://box.example", health: { device: "linux-server" } }],
    });
    expect(knownDeviceKind()).toBe("mac-mini");
    expect(knownDeviceKind("box")).toBe("cloud");
    // Unchanged status should not fail or alter state
    noteDeviceKinds({
      device: "mac-mini",
      peers: [{ name: "box", url: "wss://box.example", health: { device: "linux-server" } }],
    });
    expect(knownDeviceKind("box")).toBe("cloud");
  });

  test("popupInset and recapDismissed notify via COW snapshots", () => {
    let insetCalls = 0;
    const stopInset = onPopupInsetChange(() => {
      insetCalls += 1;
    });
    setPopupInsetTop(36, "tabRow");
    setPopupInsetTop(24, "find");
    expect(popupInsetOf("tabRow")).toBe(36);
    expect(insetCalls).toBe(1);
    stopInset();

    let recapCalls = 0;
    const stopRecap = subscribeRecapDismissed(() => {
      recapCalls += 1;
    });
    rememberRecapDismissed("chat-129:1");
    expect(recapDismissed("chat-129:1")).toBe(true);
    expect(dismissedRecapKeys()).toContain("chat-129:1");
    expect(recapCalls).toBe(1);
    rememberRecapDismissed("chat-129:1");
    expect(recapCalls).toBe(1);
    stopRecap();
  });

  test("extensionCommands, extensionMentions, colorScheme, and SlackConnectionController", async () => {
    expect(
      extensionCommandsFrom({
        commands: [{ name: "deploy", insert: "/deploy ", description: "Deploy app", hint: "env", extension: "ext" }],
      }),
    ).toEqual([
      {
        name: "deploy",
        insert: "/deploy ",
        description: "Deploy app",
        hint: "env",
        extension: "ext",
        source: "extension",
      },
    ]);

    expect(mentionPrefixesFrom({ mentions: [{ prefix: "pr" }, { prefix: "pr" }, { prefix: "doc" }] })).toEqual([
      "pr",
      "doc",
    ]);
    expect(
      extensionMentionsFrom({
        mentions: [{ app: "gh", extension: "ext", prefix: "pr", id: "1", label: "#1", detail: "Open" }],
      }),
    ).toEqual([{ app: "gh", extension: "ext", prefix: "pr", id: "1", label: "#1", detail: "Open", insert: "#1" }]);

    const unsub = subscribeColorScheme(() => {});
    unsub();

    expect(validBotName("cmux-bot")).toBe(true);
    expect(validBotName("bad<name>")).toBe(false);
    expect(validConfigToken("xoxe.xoxp-1234567890")).toBe(true);

    const ctrl = new SlackConnectionController({
      call: async () => {
        const err = new Error("rate limited") as Error & { code?: string };
        err.code = "rate_limited";
        throw err;
      },
    });
    await ctrl.refresh();
    expect(ctrl.getSnapshot().error).toBe("rateLimited");
    ctrl.dispose();
  });
});
