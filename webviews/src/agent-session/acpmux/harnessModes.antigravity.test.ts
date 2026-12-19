import { describe, expect, test } from "bun:test";
import { harnessFamilyMenu, harnessModeMenu, harnessModeName, highestMode, shownModes } from "./harnessModes";

// Antigravity's levels as its own app names them, over the ACP modes `agy acp` reports plus acpmux's `full-access`.
describe("Antigravity mode menu", () => {
  const reported = [
    { id: "default", name: "Default" },
    { id: "accept-edits", name: "Accept edits" },
    { id: "auto", name: "Auto" },
    { id: "plan", name: "Plan" },
    { id: "full-access", name: "Full access" },
  ];

  test("names the levels Request review, Accept edits, Auto, Turbo and Plan", () => {
    const menu = harnessModeMenu(
      "antigravity",
      "agy",
      reported.map((m) => m.id),
    );
    expect(shownModes(menu, reported).map((m) => m.name)).toEqual([
      "Request review",
      "Accept edits",
      "Auto",
      "Turbo",
      "Plan",
    ]);
  });

  test("Turbo is the highest level and says it runs outside the sandbox", () => {
    const top = highestMode("antigravity", "agy");
    expect(top?.id).toBe("full-access");
    expect(top?.description).toMatch(/outside the sandbox/);
    expect(harnessModeName("antigravity", "agy", "auto")).toBe("Auto");
    expect(harnessFamilyMenu(undefined, "agy")?.rows.find((r) => r.id === "auto")?.description).toMatch(/sandbox/);
  });

  test("other families keep their own menus", () => {
    expect(harnessFamilyMenu("gemini", "gemini")).toBeUndefined();
    expect(harnessModeName("claude", "claude", "bypassPermissions")).toBe("Bypass permissions");
  });
});
