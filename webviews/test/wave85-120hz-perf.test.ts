import { describe, expect, test } from "bun:test";
import { withRowIds } from "../src/pages/cloud/environmentModel";
import { verifiedLooks } from "../src/pages/settings/customizeChecklist";

describe("Wave 85 — environmentModel withRowIds zero-Set fast path", () => {
  test("preserves existing ids without Set allocation and fills missing ids from previous slots", () => {
    const full = [
      { id: "r1", name: "A" },
      { id: "r2", name: "B" },
    ];
    const cloned = withRowIds(full);
    expect(cloned).toEqual(full);
    expect(cloned).not.toBe(full);

    const filled = withRowIds(
      [{ name: "A" }, { id: "r2", name: "B" }, { name: "C" }],
      [{ id: "prev-0" }, { id: "r2" }, { id: "r2" }],
    );
    expect(filled[0]!.id).toBe("prev-0");
    expect(filled[1]!.id).toBe("r2");
    expect(filled[2]!.id).toBeDefined();
    expect(filled[2]!.id).not.toBe("r2");
  });
});

describe("Wave 85 — customizeChecklist verifiedLooks single-pass filtering", () => {
  test("excludes waiting entries and malformed setups, returning sorted verified looks", () => {
    const index = {
      repository: "manaflow-ai/cmux-examples",
      root: "examples",
      ref: "main",
      entries: [{ path: "looks/pending", needs: ["icon"] }],
    } as unknown as Parameters<typeof verifiedLooks>[0];
    const setups = new Map<string, string>([
      ["looks/zeta", JSON.stringify({ id: "zeta", name: "Zeta", tagline: "Z" })],
      ["looks/pending", JSON.stringify({ id: "pending", name: "Pending" })],
      ["looks/alpha", JSON.stringify({ id: "alpha", name: "Alpha" })],
      ["looks/bad", "{broken"],
      ["other/ignored", JSON.stringify({ id: "x", name: "X" })],
    ]);
    const looks = verifiedLooks(index, setups);
    expect(looks.map((l) => l.id)).toEqual(["alpha", "zeta"]);
    expect(looks[0]!.reference).toBe("manaflow-ai/cmux-examples/examples/looks/alpha@main");
  });
});
