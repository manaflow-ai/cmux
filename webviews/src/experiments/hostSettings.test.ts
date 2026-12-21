import { afterEach, describe, expect, test } from "bun:test";
import { experimentArm } from "./experiment";
import { settingArms, switchFor } from "./hostSettings";
import { setExperimentSwitches } from "./switches";
import { menuStyleV2 } from "../ui/menuStyleV2.experiment";
import { menuRowStates } from "../ui/menuRowStates.experiment";
import { trayFoldHeadLook } from "../agent-session/acpmux/subagents/trayFoldHead.experiment";
import { jumpUpButton } from "../agent-session/acpmux/jumpUp.experiment";
import { fileKindIcon } from "../agent-session/acpmux/chips/fileKindIcon.experiment";

afterEach(() => setExperimentSwitches({}));

describe("Settings switches pick experiment arms", () => {
  test("a switch that is off runs the default arm", () => {
    expect(settingArms()).toEqual({});
    expect(experimentArm(menuStyleV2, { overrides: {}, stored: {} })).toBe("off");
    expect(experimentArm(menuRowStates, { overrides: {}, stored: {} })).toBe("off");
    expect(experimentArm(trayFoldHeadLook, { overrides: {}, stored: {} })).toBe("crown");
  });

  test("the composer hat switch is on by default; turned off it keeps the earlier look", () => {
    setExperimentSwitches({ composerHatGroups: false });
    expect(settingArms()).toEqual({ "subagent-tray-fold-head": "tally" });
    expect(experimentArm(trayFoldHeadLook, { overrides: {}, stored: {} })).toBe("tally");
    // The gallery's override still wins over a switch turned off.
    expect(experimentArm(trayFoldHeadLook, { overrides: { "subagent-tray-fold-head": "summary" }, stored: {} })).toBe(
      "summary",
    );
    // An off switch that is off by default changes nothing.
    setExperimentSwitches({ menuStyleV2: false });
    expect(settingArms()).toEqual({});
  });

  test("an on switch runs its arm, and the gallery's override still wins", () => {
    setExperimentSwitches({
      menuStyleV2: true,
      menuRowStates: true,
      composerHatGroups: true,
      glassToolbarGroups: true,
    });
    expect(settingArms()).toEqual({
      "menu-style-v2": "v2",
      "menu-row-states": "on",
      "subagent-tray-fold-head": "crown",
    });
    expect(experimentArm(menuStyleV2, { overrides: {}, stored: {} })).toBe("v2");
    expect(experimentArm(menuStyleV2, { overrides: { "menu-style-v2": "v2-glass" }, stored: {} })).toBe("v2-glass");
    expect(experimentArm(trayFoldHeadLook, { overrides: {}, stored: {} })).toBe("crown");
  });

  test("the arms are kept until a switch changes, then follow it", () => {
    const first = settingArms();
    expect(settingArms()).toBe(first);
    // A push that changes nothing keeps the store's object, so the kept arms stay.
    setExperimentSwitches({});
    expect(settingArms()).toBe(first);
    setExperimentSwitches({ menuStyleV2: true });
    expect(settingArms()).toEqual({ "menu-style-v2": "v2" });
    expect(experimentArm(menuStyleV2, { overrides: {}, stored: {} })).toBe("v2");
    setExperimentSwitches({});
    expect(settingArms()).toEqual({});
    expect(experimentArm(menuStyleV2, { overrides: {}, stored: {} })).toBe("off");
  });

  test("the debug key is read again when its value changes", () => {
    const storage = new Map<string, string>();
    const saved = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      value: { getItem: (key: string) => storage.get(key) ?? null },
    });
    try {
      expect(experimentArm(menuStyleV2, { overrides: {} })).toBe("off");
      storage.set("cmux.experiments", JSON.stringify({ "menu-style-v2": "v2" }));
      expect(experimentArm(menuStyleV2, { overrides: {} })).toBe("v2");
      storage.set("cmux.experiments", "{not json");
      expect(experimentArm(menuStyleV2, { overrides: {} })).toBe("off");
    } finally {
      if (saved) Object.defineProperty(globalThis, "localStorage", saved);
      else delete (globalThis as { localStorage?: unknown }).localStorage;
    }
  });

  test("Settings > Advanced > Experiments > Jump Up Button turns on the jump-up arm, off by default", () => {
    expect(experimentArm(jumpUpButton, { overrides: {}, stored: {} })).toBe("off");
    setExperimentSwitches({ jumpUp: true });
    expect(settingArms()).toEqual({ "jump-up": "on" });
    expect(experimentArm(jumpUpButton, { overrides: {}, stored: {} })).toBe("on");
    // The gallery's override still wins over the switch.
    expect(experimentArm(jumpUpButton, { overrides: { "jump-up": "off" }, stored: {} })).toBe("off");
    setExperimentSwitches({ jumpUp: false });
    expect(settingArms()).toEqual({});
    expect(experimentArm(jumpUpButton, { overrides: {}, stored: {} })).toBe("off");
    expect(switchFor("jump-up")).toBe("jumpUp");
  });

  test("Settings > Advanced > Experiments > File Language Icons turns on lang-brand, off by default", () => {
    expect(experimentArm(fileKindIcon, { overrides: {}, stored: {} })).toBe("typed");
    setExperimentSwitches({ fileLanguageIcons: true });
    expect(settingArms()).toEqual({ "file-kind-icon": "lang-brand" });
    expect(experimentArm(fileKindIcon, { overrides: {}, stored: {} })).toBe("lang-brand");
    // The gallery's override still wins over the switch.
    expect(experimentArm(fileKindIcon, { overrides: { "file-kind-icon": "lang-mono" }, stored: {} })).toBe("lang-mono");
    setExperimentSwitches({ fileLanguageIcons: false });
    expect(settingArms()).toEqual({});
    expect(experimentArm(fileKindIcon, { overrides: {}, stored: {} })).toBe("typed");
    expect(switchFor("file-kind-icon")).toBe("fileLanguageIcons");
  });

  test("each menu experiment has one switch", () => {
    expect(switchFor("menu-style-v2")).toBe("menuStyleV2");
    expect(switchFor("menu-row-states")).toBe("menuRowStates");
    expect(switchFor("subagent-tray-fold-head")).toBe("composerHatGroups");
    expect(switchFor("glass-toolbar")).toBeUndefined();
  });
});

test("an arm reads its default with no localStorage at all, on the first lookup", async () => {
  const saved = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  Object.defineProperty(globalThis, "localStorage", { value: undefined, configurable: true, writable: true });
  try {
    const { experimentArm } = await import(`./experiment?fresh=${Date.now()}`);
    const { tunableValue } = await import(`./tunable?fresh=${Date.now()}`);
    expect(() => experimentArm(menuStyleV2)).not.toThrow();
    expect(typeof tunableValue).toBe("function");
  } finally {
    if (saved) Object.defineProperty(globalThis, "localStorage", saved);
    else delete (globalThis as { localStorage?: unknown }).localStorage;
  }
});

test("an inaccessible storage getter falls through without overriding host or Settings choices", () => {
  const saved = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  let reads = 0;
  const refuse = () => {
    reads += 1;
    throw new DOMException("Access denied", "SecurityError");
  };
  Object.defineProperty(globalThis, "localStorage", { configurable: true, get: refuse });
  try {
    expect(experimentArm(menuStyleV2, { overrides: {}, settings: {} })).toBe("off");
    expect(reads).toBe(1);
    expect(experimentArm(menuStyleV2, { overrides: { "menu-style-v2": "v2" }, settings: {} })).toBe("v2");
    expect(experimentArm(menuStyleV2, { overrides: {}, settings: { "menu-style-v2": "v2" } })).toBe("v2");
    expect(reads).toBe(1);

    // Storage becoming available again must still make the debug override visible.
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      value: { getItem: () => JSON.stringify({ "menu-style-v2": "v2" }) },
    });
    expect(experimentArm(menuStyleV2, { overrides: {}, settings: {} })).toBe("v2");

    // Refusal by getItem itself also falls through, even after a cached debug value.
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      value: { getItem: refuse },
    });
    expect(experimentArm(menuStyleV2, { overrides: {}, settings: {} })).toBe("off");
    expect(reads).toBe(2);
  } finally {
    if (saved) Object.defineProperty(globalThis, "localStorage", saved);
    else delete (globalThis as { localStorage?: unknown }).localStorage;
  }
});
