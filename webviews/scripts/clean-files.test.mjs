import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { cleanFiles } from "./clean-files.mjs";
import { intervalCleanup } from "./lint/effect-cleanup.mjs";

await test("receipt reuses only clean identical files and rechecks every shadow hit", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "clean-files-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, "keys");
  const cold = cleanFiles(file, ["compiler"], false);
  cold.run("a", "1", () => []);
  assert.deepEqual(
    cold.run("b", "2", () => ["red"]),
    ["red"],
  );
  assert.equal(cold.finish().avoided, 0);
  const warm = cleanFiles(file, ["compiler"], false);
  assert.deepEqual(
    warm.run("a", "1", () => assert.fail()),
    [],
  );
  for (const [name, source] of [
    ["a", "2"],
    ["b", "1"],
    ["b", "2"],
  ]) {
    assert.deepEqual(
      warm.run(name, source, () => ["red"]),
      ["red"],
    );
  }
  assert.equal(warm.finish().avoided, 1);
  const changed = cleanFiles(file, ["other compiler"], false);
  assert.throws(
    () =>
      changed.run("a", "1", () => {
        throw Error("parse");
      }),
    /parse/,
  );
  const shadow = cleanFiles(file, ["compiler"], true);
  assert.deepEqual(
    shadow.run("a", "1", () => ["unexpected"]),
    ["unexpected"],
  );
  assert.equal(shadow.finish().mismatches, 1);
  assert.deepEqual(
    cleanFiles(file, ["compiler"], false).run("a", "1", () => ["red"]),
    ["red"],
  );
  writeFileSync(file, "bad");
  assert.deepEqual(
    cleanFiles(file, ["compiler"], false).run("a", "1", () => ["red"]),
    ["red"],
  );
});

await test("interval rule visits both literal and escaped timers", () => {
  const visitors = (text) => intervalCleanup.create({ sourceCode: { text } });
  assert.deepEqual(visitors("other()"), {});
  assert.ok(visitors("window.setInterval()").CallExpression);
  assert.ok(visitors("set\\u0049nterval()").CallExpression);
});
