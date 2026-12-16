// The annotation overlay places nothing on scroll (Leo, 2026-12-12: "bro why is the design a listener?
// dont do taht"): markers, the selection toolbar and the open comment editor are drawn in their words'
// scroller (AnnotationOverlay.tsx anchorable), so the browser moves them. This holds the overlay to
// that: no scroll listener, no fixed fallback placed again per scrolled frame.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const source = readFileSync(join(import.meta.dir, "AnnotationOverlay.tsx"), "utf8");

test("the annotation overlay registers no scroll listener", () => {
  expect(source).not.toMatch(/addEventListener\(\s*["'`]scroll(end)?["'`]/);
  expect(source).not.toMatch(/\bonScroll\s*[=:{]/);
});

test("every surface anchors: the body when it names no scroller, no fixed fallback", () => {
  expect(source).toMatch(/const box = scroller \?\? doc\.body;/);
  expect(source).not.toMatch(/out\.fixed = true/);
});
