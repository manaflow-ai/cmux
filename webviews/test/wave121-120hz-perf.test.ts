import { afterEach, describe, expect, test } from "bun:test";
import { setMcpSettingsOpener } from "../src/agent-session/acpmux/cloudOptions/mcpSettingsOpener";
import {
  computerUseState,
  sentWords,
  setComputerUseState,
} from "../src/agent-session/acpmux/computerUse/computerUseState";
import {
  deviceChats,
  devicePushCount,
  resetDeviceChatsForTests,
  setDeviceChats,
  subscribeDeviceChats,
} from "../src/agent-session/acpmux/newtab/deviceChats";
import { recentlyClosed, setRecentlyClosed } from "../src/agent-session/acpmux/newtab/recentlyClosed";
import {
  DEFAULT_EDITED_FILES,
  readEditedFilesSettings,
  setEditedFilesSettings,
} from "../src/agent-session/acpmux/turnChanges/settings";
import {
  experimentSwitchOff,
  experimentSwitchOn,
  experimentSwitches,
  setExperimentSwitches,
  subscribeExperimentSwitches,
} from "../src/experiments/switches";
import {
  configureThemeSlots,
  defineSlot,
  registerSlotVariant,
  resetSlotsForTest,
  selectedSlotVariant,
  slotVariantIds,
} from "../src/slots/registry";

afterEach(() => {
  setMcpSettingsOpener(undefined);
  setEditedFilesSettings(DEFAULT_EDITED_FILES);
  setRecentlyClosed([]);
  resetDeviceChatsForTests();
  setExperimentSwitches({});
  setComputerUseState(undefined);
  resetSlotsForTest();
});

describe("Wave 121 120Hz perf regressions", () => {
  test("setExperimentSwitches diffs without intermediate arrays/Sets and preserves identity on no-op", () => {
    let calls = 0;
    const stop = subscribeExperimentSwitches(() => {
      calls += 1;
    });
    try {
      setExperimentSwitches({ alpha: true, beta: false, ignored: "yes" });
      expect(calls).toBe(1);
      const snap = experimentSwitches();
      expect(experimentSwitchOn("alpha")).toBe(true);
      expect(experimentSwitchOff("beta")).toBe(true);
      expect(experimentSwitchOn("ignored")).toBe(false);

      // Identical payload keeps snapshot identity and skips notify
      setExperimentSwitches({ beta: false, alpha: true, ignored: 123 });
      expect(calls).toBe(1);
      expect(experimentSwitches()).toBe(snap);

      // Removing a key notifies
      setExperimentSwitches({ alpha: true });
      expect(calls).toBe(2);
      expect(experimentSwitchOff("beta")).toBe(false);
    } finally {
      stop();
    }
  });

  test("recentlyClosed and deviceChats parse valid entries in one pass without flatMap/spreads", () => {
    setRecentlyClosed([
      { id: "1", kind: "terminal", title: "zsh", detail: "~/proj", icon: "term", closedAt: 100 },
      { id: "2", kind: "agent", title: "chat", available: false },
      { id: "3", kind: "unknown", title: "skip" },
      null,
    ]);
    expect(recentlyClosed()).toEqual([
      { id: "1", kind: "terminal", title: "zsh", detail: "~/proj", icon: "term", closedAt: 100, available: true },
      { id: "2", kind: "agent", title: "chat", closedAt: 0, available: false },
    ]);
    expect("detail" in recentlyClosed()[1]!).toBe(false);

    let notified = 0;
    const stop = subscribeDeviceChats(() => {
      notified += 1;
    });
    try {
      setDeviceChats([
        { key: "c1", harness: "claude", title: "Hello", updatedAt: 50 },
        { key: "c2", harness: "codex", parent: "c1" },
        { key: 123, harness: "bad" },
      ]);
      expect(notified).toBe(1);
      expect(devicePushCount()).toBe(1);
      expect(deviceChats()).toEqual([
        { key: "c1", harness: "claude", title: "Hello", updatedAt: 50 },
        { key: "c2", harness: "codex", parent: "c1", updatedAt: 0 },
      ]);
      expect("parent" in deviceChats()[0]!).toBe(false);
    } finally {
      stop();
    }
  });

  test("computerUseState sentWords concatenates pasted attachments without flatMap", () => {
    expect(sentWords("hello")).toBe("hello");
    expect(
      sentWords("check this", [
        { id: "1", kind: "pasted", text: "first paste", label: "p1" } as never,
        { id: "2", kind: "image", label: "img" } as never,
        { id: "3", kind: "pasted", text: "", label: "empty" } as never,
        { id: "4", kind: "pasted", text: "second paste", label: "p2" } as never,
      ]),
    ).toBe("check this\n\nfirst paste\n\nsecond paste");

    setComputerUseState("ready");
    expect(computerUseState()).toBe("ready");
    setComputerUseState("ready");
    expect(computerUseState()).toBe("ready");
  });

  test("turnChanges settings and mcpSettingsOpener handle defaults and no-ops", () => {
    expect(readEditedFilesSettings(null)).toEqual(DEFAULT_EDITED_FILES);
    expect(readEditedFilesSettings({ show: "collapsed", maxRows: 10, scope: "session" })).toEqual({
      show: "collapsed",
      maxRows: 10,
      scope: "session",
    });
    setEditedFilesSettings({ show: "never", maxRows: 5, scope: "turn" });
    const fn = () => {};
    setMcpSettingsOpener(fn);
    setMcpSettingsOpener(fn);
  });

  test("slots registry uses Object.hasOwn, avoids spread on absent slotVariantIds, and tracks theme slots", () => {
    const slot = defineSlot("chat.thinkingIndicator");
    expect(slotVariantIds(slot.id)).toEqual([]);
    const Comp = () => null;
    registerSlotVariant(slot, slot.defaultVariant, Comp);
    registerSlotVariant(slot, "alt-look", Comp);
    expect(slotVariantIds(slot.id)).toEqual([slot.defaultVariant, "alt-look"]);

    configureThemeSlots({ [slot.id]: "alt-look" });
    expect(selectedSlotVariant(slot)).toBe("alt-look");
    configureThemeSlots({ [slot.id]: "alt-look" }); // no-op
    expect(selectedSlotVariant(slot)).toBe("alt-look");
    configureThemeSlots(undefined);
    expect(selectedSlotVariant(slot)).toBe(slot.defaultVariant);
  });
});
