import { expect, test } from "bun:test";
import { INSTALL_COMMANDS } from "./harnessRows";

// ask-c328aebd40: "it says gemini cli instead of antigravity cli". Antigravity installs its own CLI
// (agy) with Google's installer, never the Gemini CLI's npm package.
test("Antigravity installs agy with Google's installer", () => {
  const command = INSTALL_COMMANDS.antigravity;
  expect(command).toBeDefined();
  expect(command).toContain("https://antigravity.google/cli/install.sh");
  expect(command).not.toContain("@google/gemini-cli");
  expect(INSTALL_COMMANDS.gemini).toContain("@google/gemini-cli");
});
