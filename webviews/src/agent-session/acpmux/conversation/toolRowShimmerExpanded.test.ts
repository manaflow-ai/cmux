import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

test(".cv-row-shimmer inherits parent padding with border-box sizing so expanded is-whole-open rows never ghost above their title", () => {
  const css = readFileSync(path.join(import.meta.dir, "conversation.css"), "utf8");
  const rule = /\.cv-tool\.is-live\s+\.cv-row-shimmer\s*\{([^}]*)\}/.exec(css);
  expect(rule).not.toBeNull();
  const body = rule![1]!;
  expect(body).toMatch(/box-sizing:\s*border-box;/);
  expect(body).toMatch(/padding:\s*inherit;/);
});
