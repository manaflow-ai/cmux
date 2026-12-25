import { expect, test } from "bun:test";
import { DEFAULT_COMPOSER, readComposerSettings } from "../src/agent-session/acpmux/composerSettings";

test("composer spell checking is opt-in and off by default", () => {
  expect(DEFAULT_COMPOSER.spellChecking).toBe(false);
  expect(readComposerSettings({}).spellChecking).toBe(false);
  expect(readComposerSettings({ spellChecking: true }).spellChecking).toBe(true);
  expect(readComposerSettings({ spellChecking: "true" }).spellChecking).toBe(false);
});

test("machine load warnings are on by default and accept an explicit off value", () => {
  expect(DEFAULT_COMPOSER.showMachineLoadWarnings).toBe(true);
  expect(readComposerSettings({}).showMachineLoadWarnings).toBe(true);
  expect(readComposerSettings({ showMachineLoadWarnings: false }).showMachineLoadWarnings).toBe(false);
  expect(readComposerSettings({ showMachineLoadWarnings: "false" }).showMachineLoadWarnings).toBe(true);
});

test("attachments show inline by default; strip is chosen, both reads as inline", () => {
  expect(DEFAULT_COMPOSER.attachmentView).toBe("inline");
  expect(readComposerSettings({}).attachmentView).toBe("inline");
  expect(readComposerSettings({ attachmentView: "strip" }).attachmentView).toBe("strip");
  expect(readComposerSettings({ attachmentView: "inline" }).attachmentView).toBe("inline");
  expect(readComposerSettings({ attachmentView: "both" }).attachmentView).toBe("inline");
  for (const bad of ["Strip", "Both", "row", 1, true, null]) {
    expect(readComposerSettings({ attachmentView: bad }).attachmentView).toBe("inline");
  }
});

test("switching the attachment view round-trips and keeps the other settings", () => {
  // The host's push after each Settings change: the whole value with only attachmentView changed.
  let settings = readComposerSettings({ ...DEFAULT_COMPOSER, showDictation: false, spellChecking: true });
  const seen: string[] = [];
  for (const view of ["strip", "inline", "strip", "inline"] as const) {
    settings = readComposerSettings({ ...settings, attachmentView: view });
    seen.push(settings.attachmentView);
    expect(settings).toEqual({ ...DEFAULT_COMPOSER, showDictation: false, spellChecking: true, attachmentView: view });
  }
  expect(seen).toEqual(["strip", "inline", "strip", "inline"]);
});

test("the page's attachment view choice applies at once and asks the host to keep it", async () => {
  const settings = await import("../src/agent-session/acpmux/composerSettings");
  const writes: string[] = [];
  settings.registerAttachmentViewHost((view) => writes.push(view));
  try {
    settings.setAttachmentView("strip");
    settings.setAttachmentView("inline");
    expect(writes).toEqual(["strip", "inline"]);
  } finally {
    settings.registerAttachmentViewHost(undefined);
    settings.setComposerSettings(DEFAULT_COMPOSER);
  }
});

test("send-to-bottom defaults on and the composer toggle writes the host setting", async () => {
  const settings = await import("../src/agent-session/acpmux/composerSettings");
  const writes: [string, boolean][] = [];
  expect(readComposerSettings({}).scrollToBottomOnSend).toBe(true);
  expect(readComposerSettings({ scrollToBottomOnSend: false }).scrollToBottomOnSend).toBe(false);
  settings.registerComposerHost((method, show) => writes.push([method, show]));
  try {
    settings.setScrollToBottomOnSend(false);
    settings.setScrollToBottomOnSend(true);
    expect(writes).toEqual([
      ["pane.setScrollToBottomOnSend", false],
      ["pane.setScrollToBottomOnSend", true],
    ]);
  } finally {
    settings.registerComposerHost(undefined);
    settings.setComposerSettings(DEFAULT_COMPOSER);
  }
});

test("a rejected send-to-bottom write rolls back the optimistic choice", async () => {
  const settings = await import("../src/agent-session/acpmux/composerSettings");
  settings.setComposerSettings({ scrollToBottomOnSend: true });
  settings.registerComposerHost(() => Promise.reject(new Error("managed")));
  try {
    settings.setScrollToBottomOnSend(false);
    expect(settings.composerSettingsSnapshot().scrollToBottomOnSend).toBe(false);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(settings.composerSettingsSnapshot().scrollToBottomOnSend).toBe(true);
  } finally {
    settings.registerComposerHost(undefined);
    settings.setComposerSettings(DEFAULT_COMPOSER);
  }
});

test("a host snapshot wins over a late success from an older send-to-bottom write", async () => {
  const settings = await import("../src/agent-session/acpmux/composerSettings");
  let resolveWrite!: () => void;
  settings.setComposerSettings({ scrollToBottomOnSend: true });
  settings.registerComposerHost(() => new Promise<void>((resolve) => (resolveWrite = resolve)));
  try {
    settings.setScrollToBottomOnSend(false);
    expect(settings.composerSettingsSnapshot().scrollToBottomOnSend).toBe(false);
    settings.setComposerSettings({ scrollToBottomOnSend: true });
    resolveWrite();
    await Promise.resolve();
    expect(settings.composerSettingsSnapshot().scrollToBottomOnSend).toBe(true);
    // A stale success must not poison the confirmed value used by a later rejected write.
    settings.registerComposerHost(() => Promise.reject(new Error("managed")));
    settings.setScrollToBottomOnSend(false);
    await Promise.resolve();
    expect(settings.composerSettingsSnapshot().scrollToBottomOnSend).toBe(true);
  } finally {
    settings.registerComposerHost(undefined);
    settings.setComposerSettings(DEFAULT_COMPOSER);
  }
});

test("new chats start on this Mac by default; Cloud only when the setting says so", () => {
  expect(DEFAULT_COMPOSER.newChatsIn).toBe("local");
  expect(readComposerSettings({}).newChatsIn).toBe("local");
  expect(readComposerSettings({ newChatsIn: "cloud" }).newChatsIn).toBe("cloud");
  expect(readComposerSettings({ newChatsIn: "Cloud" }).newChatsIn).toBe("local");
  expect(readComposerSettings({ newChatsIn: true }).newChatsIn).toBe("local");
});

// agentPane.composerLook and agentPane.emptyChatComposerPosition: a cmuxProfile can carry both; the
// defaults are the page's behaviour before them (the standard composer; the composer at the bottom).
test("the composer look setting is auto by default; studio is the one set look", () => {
  expect(DEFAULT_COMPOSER.composerLook).toBe("auto");
  expect(readComposerSettings({}).composerLook).toBe("auto");
  expect(readComposerSettings({ composerLook: "studio" }).composerLook).toBe("studio");
  for (const bad of ["Studio", "codex", "claude", true, null])
    expect(readComposerSettings({ composerLook: bad }).composerLook).toBe("auto");
});

test("an empty chat's composer sits at the bottom by default; center only when the setting says so", () => {
  expect(DEFAULT_COMPOSER.emptyChatComposerPosition).toBe("bottom");
  expect(readComposerSettings({}).emptyChatComposerPosition).toBe("bottom");
  expect(readComposerSettings({ emptyChatComposerPosition: "center" }).emptyChatComposerPosition).toBe("center");
  for (const bad of ["Center", "middle", true])
    expect(readComposerSettings({ emptyChatComposerPosition: bad }).emptyChatComposerPosition).toBe("bottom");
});

test("composer vim keys are opt-in and off by default", () => {
  expect(DEFAULT_COMPOSER.composerVimKeys).toBe(false);
  expect(readComposerSettings({}).composerVimKeys).toBe(false);
  expect(readComposerSettings({ composerVimKeys: true }).composerVimKeys).toBe(true);
  expect(readComposerSettings({ composerVimKeys: "true" }).composerVimKeys).toBe(false);
});

test("followUpMode defaults to steer and setFollowUpMode applies at once and calls the host", async () => {
  const settings = await import("../src/agent-session/acpmux/composerSettings");
  const writes: string[] = [];
  expect(DEFAULT_COMPOSER.followUpMode).toBe("steer");
  expect(readComposerSettings({}).followUpMode).toBe("steer");
  expect(readComposerSettings({ followUpMode: "queue" }).followUpMode).toBe("queue");
  expect(readComposerSettings({ followUpMode: "other" }).followUpMode).toBe("steer");
  settings.registerFollowUpModeHost((mode) => writes.push(mode));
  try {
    settings.setFollowUpMode("queue");
    expect(settings.composerSettingsSnapshot().followUpMode).toBe("queue");
    settings.setFollowUpMode("steer");
    expect(settings.composerSettingsSnapshot().followUpMode).toBe("steer");
    expect(writes).toEqual(["queue", "steer"]);
  } finally {
    settings.registerFollowUpModeHost(undefined);
    settings.setComposerSettings(DEFAULT_COMPOSER);
  }
});

test("rejected follow-up changes restore the confirmed mode and respect newer snapshots", async () => {
  const settings = await import("../src/agent-session/acpmux/composerSettings");
  const mode = () => settings.composerSettingsSnapshot().followUpMode;
  const writes: { accept(): void; refuse(): void }[] = [];
  settings.registerFollowUpModeHost(
    () => new Promise<void>((accept, refuse) => writes.push({ accept, refuse: () => refuse(new Error("managed")) })),
  );
  try {
    settings.setComposerSettings({ followUpMode: "steer" });
    settings.setFollowUpMode("queue");
    settings.setFollowUpMode("steer");
    writes[0]!.accept();
    await Promise.resolve();
    expect(mode()).toBe("steer");
    writes[1]!.refuse();
    await Promise.resolve();
    expect(mode()).toBe("queue");

    settings.setFollowUpMode("steer");
    settings.setComposerSettings({ followUpMode: "steer" });
    writes[2]!.refuse();
    await Promise.resolve();
    expect(mode()).toBe("steer");

    settings.registerFollowUpModeHost(() => {
      throw new Error("bridge disconnected");
    });
    settings.setFollowUpMode("queue");
    expect(mode()).toBe("steer");
  } finally {
    settings.registerFollowUpModeHost(undefined);
    settings.setComposerSettings(DEFAULT_COMPOSER);
  }
});
