import { expect, test } from "bun:test";
import "./testCatalog";
import { deviceFailure } from "./components/ChatGPTDevicePanel";

// Settings > Models > GitHub Copilot > Connect: the daemon refuses the Copilot device code. The
// refusal read as no answer, "Couldn't reach GitHub Copilot. Check your connection.", and Try
// again said the same. A refused sign-in now says Settings can't connect it.
test("a sign-in the daemon does not start says so, not that the network failed", () => {
  const text = deviceFailure("copilot", { phase: "failed", error: "unsupported" });
  expect(text).toBe("Settings can't connect GitHub Copilot yet.");
  expect(text).not.toContain("Couldn't reach");
});

test("a sign-in that got no answer still reads as a network failure", () => {
  expect(deviceFailure("copilot", { phase: "failed", error: "network" })).toBe(
    "Couldn't reach GitHub Copilot. Check your connection.",
  );
});
