import { expect, test } from "bun:test";
import {
  composerCommand,
  cmuxCommandRefusal,
  CMUX_COMMANDS,
  harnessTakesToo,
} from "../src/agent-session/acpmux/cmuxCommands";

const state = {
  summary: true,
  sideAvailable: true,
  canContinue: true,
  sideSessions: true,
  session: true,
  isSideSession: false,
  sideFork: undefined as "unavailable" | "nothingYet" | undefined,
  targets: [{ id: "codex", name: "Codex" }],
};
const refusal = (text: string, overrides: Partial<typeof state> = {}) => {
  const command = composerCommand(text, "claude");
  expect(command?.kind).toBe("cmux");
  if (command?.kind !== "cmux") throw new Error("Missing owned command");
  return cmuxCommandRefusal(command.command, command.args, { ...state, ...overrides });
};

test("owned commands are recognized independently of menu availability, even with attachments", () => {
  for (const command of CMUX_COMMANDS) expect(composerCommand(`/${command.name}`, "claude", 1)?.kind).toBe("cmux");
  expect(composerCommand("/unknown", "claude")).toBeUndefined();
  expect(composerCommand("/forked", "claude")).toBeUndefined();
});

test("disabled and malformed commands return reasons rather than dispatching", () => {
  expect(refusal("/side", { sideAvailable: false })).toBe("composer.cmuxSideUnavailable");
  expect(refusal("/side question", { sideAvailable: false })).toBe("composer.cmuxSideUnavailable");
  expect(refusal("/side", { sideFork: "unavailable" })).toBe("composer.cmuxForkBusy");
  expect(refusal("/side", { sideFork: "nothingYet" })).toBe("notice.forkNothingYet");
  // /fork is /side by another name (cmux#65863): it refuses for the same reasons, in the same words.
  expect(refusal("/fork", { sideAvailable: false })).toBe("composer.cmuxSideUnavailable");
  expect(refusal("/fork", { sideFork: "unavailable" })).toBe("composer.cmuxForkBusy");
  expect(refusal("/fork", { sideFork: "nothingYet" })).toBe("notice.forkNothingYet");
  expect(refusal("/continue codex", { canContinue: false })).toBe("composer.cmuxContinueBusy");
  expect(refusal("/status", { summary: false })).toBe("composer.cmuxStatusUnavailable");
  expect(refusal("/btw question", { sideSessions: false })).toBe("composer.cmuxBtwDisabled");
  expect(refusal("/btw")).toBe("composer.cmuxBtwQuestion");
  expect(refusal("/continue nope")).toBe("composer.cmuxContinueUnknown");
  expect(refusal("/btw question", { session: false })).toBe("composer.cmuxUnavailable");
});

test("/side and /fork take a prompt for the side chat and work while the chat's turn runs (#38042)", () => {
  for (const name of ["side", "fork"]) {
    expect(refusal(`/${name}`)).toBeUndefined();
    expect(refusal(`/${name} sketch a second approach`)).toBeUndefined();
  }
});

test("/fork and /side are one command: both fork the chat into a side chat (cmux#65863)", () => {
  const fork = composerCommand("/fork", "codex");
  const side = composerCommand("/side", "codex");
  if (fork?.kind !== "cmux" || side?.kind !== "cmux") throw new Error("Missing owned command");
  expect(fork.command.action).toBe("side");
  expect(fork.command.action).toBe(side.command.action);
  expect(fork.command.descriptionKey).toBe(side.command.descriptionKey);
  expect(composerCommand("/fork look at the tests", "claude")).toMatchObject({
    kind: "cmux",
    args: "look at the tests",
    command: { name: "fork", action: "side" },
  });
});

test("valid commands retain their actions", () => {
  for (const text of ["/import", "/side", "/fork", "/status", "/continue", "/continue Codex", "/btw question"])
    expect(refusal(text)).toBeUndefined();
});

test("Claude terminal-only commands retain their harness and attachment boundary", () => {
  expect(composerCommand("/logout", "claude")?.kind).toBe("cliOnly");
  expect(composerCommand("/logout", "codex")).toBeUndefined();
  expect(composerCommand("/logout", "claude", 1)).toBeUndefined();
});

test("GUI commands the harness also takes are cmux's, never refused, and sent as typed without a host", () => {
  for (const text of ["/model", "/model opus", "/fast", "/context", "/plan", "/plan explain"]) {
    expect(refusal(text)).toBeUndefined();
    const command = composerCommand(text, "claude");
    if (command?.kind !== "cmux") throw new Error(`Missing owned command for ${text}`);
    expect(harnessTakesToo(command.command)).toBe(true);
  }
  for (const text of ["/import", "/status", "/btw question", "/side", "/fork", "/continue"]) {
    const command = composerCommand(text, "claude");
    if (command?.kind !== "cmux") throw new Error(`Missing owned command for ${text}`);
    expect(harnessTakesToo(command.command)).toBe(false);
  }
  // A bare Claude `/model` opens cmux's picker; it is no longer a terminal-only command.
  expect(composerCommand("/model", "claude")?.kind).toBe("cmux");
  expect(composerCommand("/config", "claude")?.kind).toBe("cliOnly");
});
