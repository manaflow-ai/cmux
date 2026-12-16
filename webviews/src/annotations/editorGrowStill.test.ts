// Growing the comment editor a line moves nothing but its own free edge (Leo, 2026-12-16, in the
// response-annotation box: "i also saw a weird layout shift as the annotation text input box grows in
// size!"). Placed above its words, the editor's `top` is its bottom edge minus its height: when the
// height glides and the top jumps, the bottom edge swings for the length of the glide.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const css = readFileSync(join(import.meta.dir, "annotations.css"), "utf8");

function transitionOf(selector: string): string[] {
  const start = css.indexOf(`${selector} {`);
  expect(start).toBeGreaterThanOrEqual(0);
  const block = css.slice(start, css.indexOf("\n}", start));
  const match = /transition:([^;]*);/.exec(block);
  expect(match).not.toBeNull();
  return match![1]!
    .split(",")
    .map((part) => part.trim().replace(/\s+/g, " "))
    .filter(Boolean);
}

test("the editor's top glides with its height, on the same duration and curve", () => {
  const parts = transitionOf(".cv-annotation-layer .cv-annotation-editor");
  const height = parts.find((part) => part.startsWith("height "));
  const top = parts.find((part) => part.startsWith("top "));
  expect(height).toBeDefined();
  expect(top).toBeDefined();
  expect(top!.replace(/^top /, "")).toBe(height!.replace(/^height /, ""));
});

test("the editor's body height glides with the editor's, so the field's buttons keep their place", () => {
  const parts = transitionOf(".cv-annotation-editor__body");
  expect(parts.some((part) => part.startsWith("height "))).toBe(true);
});
