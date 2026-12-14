import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

const css = readFileSync(new URL("./chatLoad.css", import.meta.url), "utf8");

test("the chat load cue is phase keyed and stays out of layout", () => {
  expect(css).toContain(':root[data-chat-load="loading"] .acpmux-shell::before');
  expect(css).toContain(':root[data-chat-load="loaded"] .acpmux-shell::before');
  expect(css).toMatch(/position:\s*absolute/);
  expect(css).toMatch(/inset:\s*0\s+0\s+auto/);
  expect(css).toMatch(/pointer-events:\s*none/);
  expect(css).not.toMatch(/animation|transition/);
});

test("the live phase clears the loading edge", () => {
  const selector = ':root[data-chat-load="loaded"] .acpmux-shell::before';
  const start = css.lastIndexOf(selector);
  const loaded = start < 0 ? "" : css.slice(start, css.indexOf("}", start));
  expect(loaded).toMatch(/block-size:\s*0/);
  expect(loaded).toMatch(/box-shadow:\s*none/);
});
