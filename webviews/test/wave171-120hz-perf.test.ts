import { describe, expect, test } from "bun:test";
import { traitLine } from "../src/pages/settings/lookDescriptions";

describe("Wave 171 — traitLine zero-array parity", () => {
  test('matches map(trim).filter(Boolean).join(" · ") across edge cases', () => {
    expect(traitLine(undefined)).toBeNull();
    expect(traitLine([])).toBeNull();
    expect(traitLine(["", "   ", "\t\n"])).toBeNull();
    expect(traitLine(["  Dark  "])).toBe("Dark");
    expect(traitLine(["  Dark ", "", "  Compact  ", "   ", "Crisp"])).toBe("Dark · Compact · Crisp");
  });
});
