import { readFileSync, readdirSync, writeFileSync, existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { shrinkVerdict } from "./ratchet-shrink.mjs";

/**
 * One-clock ratchet (src/layout/motionOwner.ts; Leo, 2026-12-12: "the layout moves as one, not multiple
 * motions ... look for how we can fix these entire classes of bugs"). A change of layout has one owner
 * animation; what moves with it is placed from what the owner draws (layout, or `followDrawn`), never by
 * a second animation timed to match. A second animation built to run "with" the first drifts from it: WebKit
 * starts it a frame apart, a retarget restarts one and not the other (the composer's text 1 to 1.7 px off
 * after each key, an attachment's 9 to 20 px drop, the shipped list's rows in two steps).
 *
 * The two ways such a clock was built, each counted per file under webviews/src (tests excluded):
 * - copying an animation's start time onto another (`a.startTime = b.startTime`, or passing
 *   `x.animation.startTime` on), the "same startTime" sync;
 * - reading a field growth's curve off its event (`detail.progress`, `detail.duration`, `detail.easing`)
 *   to animate something else on it.
 * A file fails with more than its row in one-clock-baseline.tsv (no row: 0), and with fewer until the row
 * is lowered (`--update-baseline`, which never raises one). Rows whose file is gone pass and are dropped.
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const baselinePath = path.join(root, "scripts/one-clock-baseline.tsv");
const PATTERNS: readonly RegExp[] = [
  /\.startTime\s*=\s*[\w.?!()]*\.startTime\b/g,
  /\bstartTime\s*:\s*[\w.?!]*\banimation\.startTime\b/g,
  /\bdetail\.(?:progress|duration|easing)\b/g,
];

function* sources(dir: string): Generator<string> {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      if (entry.name === "node_modules" || entry.name === "generated") continue;
      yield* sources(full);
    } else if (/\.(ts|tsx)$/.test(entry.name) && !/\.(test|spec|gallery)\.tsx?$/.test(entry.name)) {
      yield full;
    }
  }
}

/** Each counted use in `text`, as its line number and the matched text. */
export function clockCopies(text: string): { line: number; text: string }[] {
  const found: { line: number; text: string }[] = [];
  for (const pattern of PATTERNS)
    for (const match of text.matchAll(pattern)) {
      const line = text.slice(0, match.index).split("\n").length;
      found.push({ line, text: match[0] });
    }
  return found.sort((a, b) => a.line - b.line);
}

function readBaseline(): Map<string, number> {
  const rows = new Map<string, number>();
  if (!existsSync(baselinePath)) return rows;
  for (const line of readFileSync(baselinePath, "utf8").split("\n")) {
    if (!line.trim() || line.startsWith("#")) continue;
    const [file, count] = line.split("\t");
    if (file && count) rows.set(file, Number(count));
  }
  return rows;
}

if (import.meta.main) {
  const update = process.argv.includes("--update-baseline");
  const baseline = readBaseline();
  const counts = new Map<string, { line: number; text: string }[]>();
  for (const file of sources(path.join(root, "src"))) {
    const found = clockCopies(readFileSync(file, "utf8"));
    if (found.length) counts.set(path.relative(root, file), found);
  }
  const errors: string[] = [];
  const shrank: string[] = [];
  for (const [file, found] of counts) {
    const allowed = baseline.get(file) ?? 0;
    if (found.length > allowed)
      errors.push(
        `${file}: ${found.length} second-clock uses (baseline ${allowed}): ${found
          .map((use) => `line ${use.line} \`${use.text}\``)
          .join(", ")}. Place the box from what the owner draws (src/layout/motionOwner.ts followDrawn) instead.`,
      );
  }
  for (const [file, allowed] of baseline) {
    const now = counts.get(file)?.length ?? 0;
    if (existsSync(path.join(root, file)) && now < allowed)
      shrank.push(`baseline can shrink: ${file} ${allowed} -> ${now} (run with --update-baseline)`);
  }
  if (update) {
    if (errors.length) {
      console.error(errors.join("\n"));
      console.error("check-one-clock: --update-baseline never raises a row");
      process.exit(1);
    }
    const rows = [...baseline]
      .filter(([file]) => existsSync(path.join(root, file)))
      .map(([file, allowed]) => [file, Math.min(allowed, counts.get(file)?.length ?? 0)] as const)
      .filter(([, count]) => count > 0)
      .sort(([a], [b]) => a.localeCompare(b));
    writeFileSync(
      baselinePath,
      `# file\tsecond-clock uses allowed (only ever lowered; scripts/check-one-clock.ts)\n${rows.map(([file, count]) => `${file}\t${count}`).join("\n")}\n`,
    );
    process.exit(0);
  }
  if (errors.length) console.error(errors.join("\n"));
  if (shrank.length) console.error(shrank.join("\n"));
  const shrinkFails = shrinkVerdict("check-one-clock", shrank);
  if (errors.length || shrinkFails) process.exit(1);
  console.log(`check-one-clock: ok (${counts.size} file(s) at their baseline)`);
}
