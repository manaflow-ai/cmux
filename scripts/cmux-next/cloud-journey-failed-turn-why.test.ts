import { describe, expect, test } from "bun:test";
import { failedTurnWhy, type Exec } from "./cloud-journey";

const tail = (lines: unknown[]) => lines.map((l) => JSON.stringify(l)).join("\n");

describe("failedTurnWhy", () => {
  test("names the session's last turn_error", async () => {
    const exec: Exec = async () => ({ code: 0, stdout: tail([{ kind: "turn_error", error: "no sign-in" }]), stderr: "" });
    expect(await failedTurnWhy(exec, "s1", "")).toBe("no sign-in");
  });

  test("falls back to the last message", async () => {
    const exec: Exec = async () => ({ code: 0, stdout: "", stderr: "" });
    expect(await failedTurnWhy(exec, "s1", "partial reply")).toBe("partial reply");
  });

  // Run 46204103686 recorded only "acp wait exit 1: ": no turn_error and no message.
  test("with neither, names what the session recorded instead of nothing", async () => {
    const exec: Exec = async (command) =>
      command.includes("turn_error")
        ? { code: 0, stdout: "", stderr: "" }
        : { code: 0, stdout: tail([{ kind: "session_started" }, { kind: "turn_ended", reason: "cancelled" }]), stderr: "" };
    const why = await failedTurnWhy(exec, "s1", "  ");
    expect(why.startsWith("no turn_error recorded; session records")).toBe(true);
  });
});
