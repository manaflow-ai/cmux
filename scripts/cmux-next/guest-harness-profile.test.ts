import { expect, test } from "bun:test";
import { mkdtempSync, readFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { writeGuestHarnessProfile } from "./guest-harness-profile";

// Leo: "what else do we need for moving to cloud and back to work?" The Auto journey's VM turn starts this profile's
// script; with a literal-quoted path in it every VM turn failed (run 47037378179).
test("the profile names the script by its real path, with no shell quotes left in it", () => {
  const home = mkdtempSync(path.join(os.tmpdir(), "ghp-"));
  const cmd = `c=/usr/bin/true; ${writeGuestHarnessProfile("auto-journey", ".cmux/auto-journey-agent.sh")}`;
  const r = Bun.spawnSync(["/bin/sh", "-c", cmd], { env: { HOME: home, PATH: "/usr/bin:/bin" } });
  expect(r.exitCode).toBe(0);
  const toml = readFileSync(path.join(home, ".config/cmux/harnesses/auto-journey.toml"), "utf8");
  expect(toml).toBe(
    `schema = 1\nid = "auto-journey"\nprotocol = "acp"\ncommand = "/usr/bin/true"\n` +
      `args = ["acp", "cli-agent", "--", "${home}/.cmux/auto-journey-agent.sh"]\n`,
  );
  expect(toml).not.toContain("'");
});

test("a name or path that would need shell quoting is refused, not spliced", () => {
  expect(() => writeGuestHarnessProfile("a b", ".cmux/x.sh")).toThrow();
  expect(() => writeGuestHarnessProfile("x", ".cmux/x'.sh")).toThrow();
});
