import { describe, expect, test } from "bun:test";
import { artifactLink } from "../app/[locale]/(landing)/deeplink/[kind]/deeplink-artifact";

describe("artifact links", () => {
  test("an id opens cmux://artifact/<id>", () => {
    const link = artifactLink({ id: "art_01a27db66dda7725" });
    expect(link.model?.href).toBe("cmux://artifact/art_01a27db66dda7725");
    expect(link.ignored).toEqual([]);
  });

  test("other parameters are ignored by name and the link still opens", () => {
    const link = artifactLink({ id: "art_1", utm_source: "github" });
    expect(link.model?.href).toBe("cmux://artifact/art_1");
    expect(link.ignored).toEqual(["utm_source"]);
  });

  test("a missing, repeated or unsafe id cannot open", () => {
    expect(artifactLink({}).missing).toEqual(["id"]);
    expect(artifactLink({ id: ["a", "b"] }).duplicates).toEqual(["id"]);
    for (const id of ["../etc", "a b", "a/b", "x".repeat(65), "javascript:alert(1)"]) {
      const link = artifactLink({ id });
      expect(link.model).toBeNull();
      expect(link.invalid).toEqual(["id"]);
    }
  });
});
