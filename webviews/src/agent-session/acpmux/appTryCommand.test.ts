import { describe, expect, test } from "bun:test";
import { appTryCommand, appTryMessage } from "./appTryCommand";
import { CMUX_COMMANDS, cmuxCommandRefusal } from "./cmuxCommands";

describe("/try", () => {
  test("names the cmux app try command", () => {
    expect(appTryCommand("")).toBe("cmux app try status");
    expect(appTryCommand("71655")).toBe("cmux app try 71655");
    expect(appTryCommand("#71655")).toBe("cmux app try 71655");
    expect(appTryCommand("pr:71655 --dry-run")).toBe("cmux app try pr:71655 --dry-run");
    expect(appTryCommand("Undo")).toBe("cmux app try undo");
    expect(appTryCommand(". --stop")).toBe("cmux app try . --stop");
    expect(appTryCommand("feat/x-y")).toBe("cmux app try feat/x-y");
  });

  test("--app and --from take another copy, quoted when it has a space", () => {
    expect(appTryCommand('71655 --app "/Applications/cmux NIGHTLY 2.app"')).toBe(
      "cmux app try 71655 --app '/Applications/cmux NIGHTLY 2.app'",
    );
    expect(appTryCommand("71655 --from /Applications/cmux.app")).toBe(
      "cmux app try 71655 --from /Applications/cmux.app",
    );
  });

  test("anything else is not a try: it goes to the agent as typed", () => {
    expect(appTryCommand("the new sidebar")).toBeUndefined();
    expect(appTryCommand("71655 --app")).toBeUndefined();
    expect(appTryCommand("71655 --rm")).toBeUndefined();
    expect(appTryCommand('71655 "unclosed')).toBeUndefined();
    expect(appTryMessage("/try the new sidebar")).toBeUndefined();
    expect(appTryMessage("/tryhard 1")).toBeUndefined();
  });

  test("the prompt asks the agent to run it here", () => {
    expect(appTryMessage("/try 71655")).toContain("`cmux app try 71655` on this Mac");
    expect(appTryMessage("/try")).toContain("`cmux app try status`");
  });

  test("is in the menu, and refused in a chat that runs elsewhere", () => {
    const command = CMUX_COMMANDS.find((entry) => entry.name === "try")!;
    expect(command.action).toBe("appTry");
    const state = {
      summary: true,
      sideAvailable: true,
      canContinue: true,
      sideSessions: true,
      session: true,
      isSideSession: false,
      targets: [],
    };
    expect(cmuxCommandRefusal(command, "71655", state)).toBeUndefined();
    expect(cmuxCommandRefusal(command, "71655", { ...state, inCloud: true })).toBe("composer.cmuxTryHere");
    expect(cmuxCommandRefusal(command, "71655", { ...state, startsElsewhere: true })).toBe("composer.cmuxTryHere");
  });
});
