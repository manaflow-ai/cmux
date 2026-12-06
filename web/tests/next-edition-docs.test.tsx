import { describe, expect, test } from "bun:test";
import { nextDocPages } from "../data/next-docs/pages";
import { nextDocSections } from "../data/next-docs/sections";
import { nextEditionDocHref } from "../app/[locale]/(landing)/docs/next/next-doc-view";

describe("cmux NEXT docs at /next/docs", () => {
  test("every cmux-next page is in exactly one sidebar section", () => {
    const listed = nextDocSections.flatMap((section) => section.slugs);
    expect(new Set(listed).size).toBe(listed.length);
    expect([...listed].sort()).toEqual(nextDocPages.map((page) => page.slug).sort());
  });

  test("pages link inside /next/docs", () => {
    expect(nextEditionDocHref("getting-started")).toBe("/next/docs");
    expect(nextEditionDocHref("layout")).toBe("/next/docs/layout");
  });

  test("the layout and notification pages lead the docs after Getting started", () => {
    expect(nextDocSections[1].slugs[0]).toBe("layout");
    expect(nextDocSections.flatMap((s) => s.slugs)).toContain("notifications");
  });
});
