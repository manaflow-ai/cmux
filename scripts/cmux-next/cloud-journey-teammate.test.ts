import { describe, expect, test } from "bun:test";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { freshAccountIdentity, freshAccountSignUp, secondChatPlan } from "./cloud-journey";

describe("--fresh-account", () => {
  test("each run gets its own throwaway identity", () => {
    const a = freshAccountIdentity(1, () => 0.25);
    const b = freshAccountIdentity(2, () => 0.25);
    expect(a.email).toMatch(/^cmux-journey\+fresh-[0-9a-z-]+@example\.com$/);
    expect(a.email).not.toBe(b.email);
    expect(a.password.length).toBeGreaterThanOrEqual(12);
  });

  test("production's Stack project is refused before any call", async () => {
    await expect(freshAccountSignUp("prod")).rejects.toThrow(/dev Stack project only/);
  });
});

/** A stand-in `cmux` whose `link start-chat plan` answers what the shell script says, for the step's own judgement. */
function fakeCmux(planBody: string): { bin: string; done: () => void } {
  const dir = mkdtempSync(join(tmpdir(), "journey-plan-test-"));
  const bin = join(dir, "cmux");
  writeFileSync(bin, `#!/bin/bash
# args: link start-chat ACTION ...
pins="$CMUX_TUI_STATE_DIR/pins"
case "$3" in
  pin) echo "$5" >> "$pins"; echo '{"ok":true}' ;;
  plan) req="$5"; ${planBody} ;;
  *) exit 64 ;;
esac
`);
  chmodSync(bin, 0o755);
  return { bin, done: () => rmSync(dir, { recursive: true, force: true }) };
}

describe("second chat reuses the signed-in VM", () => {
  const first = { id: "vm_first", title: "cloud-chats" };

  test("passes when the second chat plans the first chat's machine and a retry keeps it", async () => {
    // A plan with the first machine listed (theirs, running, connected) reuses it; with none listed, a new one.
    const cmux = fakeCmux(`if echo "$req" | grep -q '"created_by":"user_1"'; then echo '{"ok":true,"machine":"vm_first"}'; else echo '{"ok":true,"machine":null,"new_name":"cloud-chats"}'; fi`);
    try {
      expect(await secondChatPlan(cmux.bin, "user_1/", first)).toContain("the same machine vm_first, which holds the login");
    } finally { cmux.done(); }
  });

  test("fails when the second chat gets a new machine", async () => {
    // The pinned key's retry answers its machine; any other send answers a new one.
    const cmux = fakeCmux(`key=$(echo "$req" | sed -E 's/.*"key":"([^"]+)".*/\\1/'); if grep -qx "$key" "$pins" 2>/dev/null; then echo '{"ok":true,"machine":"vm_first"}'; else echo '{"ok":true,"machine":null,"new_name":"cloud-chats-2"}'; fi`);
    try {
      await expect(secondChatPlan(cmux.bin, "user_1/", first)).rejects.toThrow(/second chat went to a new machine \(cloud-chats-2\), not the machine holding the login vm_first/);
    } finally { cmux.done(); }
  });
});
