// Unit tests for cmux-browser-host's snapshot shaping, condensing, and diffing
// (cmux-tui/crates/cmux-browser-host/js/snapshot.js). Runs in plain Node without
// launching a browser.
//
//   node --test tests/browser-parity/unit/snapshot.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const snapshotPath = path.resolve(here, "../../../cmux-tui/crates/cmux-browser-host/js/snapshot.js");
const snapshotSource = fs.readFileSync(snapshotPath, "utf8");

function loadSnapshot() {
  const ctx = { CmuxBrowserRepl: { core: { Locator: class {}, readCutNote: () => "" } } };
  const fn = new Function("globalThis", snapshotSource + "\nreturn globalThis.CmuxBrowserRepl.snapshot;");
  return fn(ctx);
}

const S = loadSnapshot();

test("shape folds punctuation edges and drops duplicate single-text children", () => {
  const raw = [
    {
      role: "main",
      children: [
        { role: "heading", level: 2, name: "Dashboard", children: ["Dashboard"] },
        { role: "link", ref: "e1", act: 1, name: "Item 1", url: "/1", children: ["Item 1"] },
        ") 10 points by",
        "|",
        "alice",
        { role: "listitem", children: [{ role: "button", ref: "e2", act: 1, name: "Save", children: ["Save"] }] },
        { role: "group", children: [{ role: "group", children: ["nested"] }] },
        { role: "generic", children: ["|"] },
      ],
    },
  ];
  const shaped = S.shape(raw, {});
  const lines = S.render(shaped, {});
  assert.deepEqual(lines, [
    "- main:",
    '  - heading "Dashboard" [level=2]',
    '  - link "Item 1" [ref=e1]',
    '  - text: "10 points by | alice"',
    '  - button "Save" [ref=e2]',
    '  - group: "nested"',
  ]);
});

test("diffLines handles identical trees, single edits, and shifted suffix ancestors", () => {
  const prev = [
    "- main:",
    "  - section:",
    '    - heading "Header" [level=2]',
    '    - button "Keep" [ref=e1]',
    "  - list:",
    '    - link "A" [ref=e2]',
    '    - link "B" [ref=e3]',
    "  - footer:",
    '    - link "Terms" [ref=e4]',
  ];
  assert.deepEqual(S.diffLines(prev, prev.slice()), []);

  // Single changed line inside list
  const changed = prev.slice();
  changed[6] = '    - link "B updated" [ref=e3]';
  assert.deepEqual(S.diffLines(prev, changed), [
    "  - main:",
    "    - list:",
    '~     - link "B updated" [ref=e3]',
  ]);

  // Insert in middle + edit in footer: exercises prefix, middle, and suffixShift
  const shifted = prev.slice();
  shifted.splice(6, 0, '    - link "Inserted" [ref=e9]');
  shifted[shifted.length - 1] = '    - link "Privacy" [ref=e4]';
  assert.deepEqual(S.diffLines(prev, shifted), [
    "  - main:",
    "    - list:",
    '+     - link "Inserted" [ref=e9]',
    "    - footer:",
    '~     - link "Privacy" [ref=e4]',
  ]);
});

test("condense collapses long homogeneous and periodic runs and matches Snapshot.toString", () => {
  const cards = [];
  for (let i = 0; i < 400; i++) {
    cards.push({
      role: "article",
      children: [
        { role: "heading", level: 3, name: `Card ${i}`, children: [`Card ${i}`] },
        { role: "link", ref: `e${i * 2 + 1}`, act: 1, name: `Open ${i}`, url: `/c/${i}`, vp: i < 5 ? 1 : undefined, children: [`Open ${i}`] },
        { role: "button", ref: `e${i * 2 + 2}`, act: 1, name: `Act ${i}`, vp: i < 5 ? 1 : undefined, children: [`Act ${i}`] },
      ],
    });
  }
  const shaped = S.shape([{ role: "main", name: "Feed", ref: "e0", children: cards }], {});
  const body = S.render(shaped, {});
  const direct = S.condense(shaped, 4000, {});
  const reused = S.condense(shaped, 4000, { _full: body });
  assert.deepEqual(reused, direct);
  assert.match(direct[direct.length - 1], /^# condensed to /);
  assert.ok(direct.some((l) => /more article/.test(l)), "expected repeating article run to collapse");

  const snap = new S.Snapshot({
    header: ["title: Feed", "url: https://example.test/"],
    body,
    nodes: shaped,
    trailer: [],
    previous: null,
    maxChars: 4000,
  });
  assert.ok(snap.toString().length <= 4000);
});

test("diffLines stays fast on large trees with zero or single-line changes", () => {
  const n = 20000;
  const lines = ["- main:"];
  for (let i = 0; i < n; i++) lines.push(`  - link "Item ${i}" [ref=e${i + 1}]`);
  const copy = lines.slice();
  const t0 = performance.now();
  assert.deepEqual(S.diffLines(lines, copy), []);
  const sameMs = performance.now() - t0;

  copy[10000] = '  - link "Item 9999 (updated)" [ref=e10000]';
  const t1 = performance.now();
  const diff = S.diffLines(lines, copy);
  const editMs = performance.now() - t1;
  assert.deepEqual(diff, ["  - main:", '~   - link "Item 9999 (updated)" [ref=e10000]']);
  assert.ok(sameMs < 200, `identical 20k diff took ${sameMs.toFixed(1)}ms`);
  assert.ok(editMs < 200, `single-edit 20k diff took ${editMs.toFixed(1)}ms`);
});
