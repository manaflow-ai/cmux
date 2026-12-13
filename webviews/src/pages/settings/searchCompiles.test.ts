// The search results draw on every key, so the React Compiler must compile each of their components:
// a component it skips (for one construct it cannot compile, such as a write to a value the component
// holds) ships uncompiled, and each render makes every child's props again. Checks the file as the
// build compiles it (scripts/check-compiler-bails.mjs, `findBails`).
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { findBails } from "../../../scripts/check-compiler-bails.mjs";

test("the React Compiler compiles every component of the search results", () => {
  const file = path.join(import.meta.dir, "components/SearchResults.tsx");
  expect(findBails(file, readFileSync(file, "utf8"))).toEqual([]);
});
