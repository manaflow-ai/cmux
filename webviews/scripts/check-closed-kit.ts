/**
 * The closed kit's list holds (RFD 0040): every product .tsx in a directory tsconfig.closed.json lists
 * opens with the closed runtime's pragma (`/** @jsxImportSource <path to src/kit/closed> *\/`), so a file
 * added to a closed directory is closed too, not only the files that were there the day it closed. The
 * pragma is what shuts the doors (src/kit/closed/jsx-runtime.ts); the type-check step in
 * `bun run check:closed-kit` (`oxlint --tsconfig tsconfig.closed.json --type-aware --type-check`) is what
 * fails on a raw element, `style` or `className`. Tests and galleries (*.test.tsx, *.gallery.tsx) render
 * raw elements to inspect what a piece drew, so they stay open.
 */
import { readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
export const CLOSED_RUNTIME = join(ROOT, "src/kit/closed");
const PRAGMA = /^\/\*\* @jsxImportSource (\S+) \*\//;

/** tsconfig.closed.json's `include`, with its // comments dropped. */
export function closedIncludeEntries(root = ROOT): string[] {
  const text = readFileSync(join(root, "tsconfig.closed.json"), "utf8").replace(/^\s*\/\/.*$/gm, "");
  return (JSON.parse(text) as { include: string[] }).include;
}

/** Every non-.d.ts entry in tsconfig.closed.json's `include` that oxlint --type-check must target. */
export function typecheckTargets(root = ROOT): string[] {
  return closedIncludeEntries(root).filter((entry) => !entry.endsWith(".d.ts"));
}

/** Directories under src/ that must be closed (excluding the closed runtime itself and ambient files). */
export function closedDirectories(root = ROOT): string[] {
  const closedRuntime = join(root, "src/kit/closed");
  return closedIncludeEntries(root).filter(
    (entry) =>
      entry.startsWith("src/") &&
      resolve(root, entry) !== closedRuntime &&
      statSync(resolve(root, entry)).isDirectory(),
  );
}

function productTsx(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    if (statSync(path).isDirectory()) return productTsx(path);
    return name.endsWith(".tsx") && !name.includes(".test.") && !name.includes(".gallery.") ? [path] : [];
  });
}

export function findOpenClosedFiles(root = ROOT): string[] {
  const closedRuntime = join(root, "src/kit/closed");
  const open: string[] = [];
  for (const dir of closedDirectories(root)) {
    for (const file of productTsx(join(root, dir))) {
      const pragma = PRAGMA.exec(readFileSync(file, "utf8"));
      if (!pragma || resolve(dirname(file), pragma[1]) !== closedRuntime) open.push(relative(root, file));
    }
  }
  return open;
}

/** Extract positional path arguments passed to `oxlint ...` inside a package.json script command. */
export function extractOxlintTargets(scriptBody: string): string[] | undefined {
  const match = /(?:^|&&|\|\||;)\s*(?:(?:bunx|npx|bun\s+x)\s+)?oxlint\b([^&|;]*)/.exec(scriptBody);
  if (!match) return undefined;
  const tokens = match[1].trim().split(/\s+/).filter(Boolean);
  const takesValue = new Set(["--tsconfig", "-A", "--allow", "-W", "--warn", "-D", "--deny", "-c", "--config"]);
  const targets: string[] = [];
  for (let i = 0; i < tokens.length; i++) {
    const token = tokens[i]!;
    if (takesValue.has(token)) {
      i++;
      continue;
    }
    if (token.startsWith("-")) continue;
    targets.push(token);
  }
  return targets;
}

/** Verify package.json's `check:closed-kit` oxlint targets match tsconfig.closed.json's `include` entries. */
export function scriptTargetDrift(
  scriptBody: string,
  expectedTargets: readonly string[],
): {
  missing: string[];
  extra: string[];
} {
  const actual = extractOxlintTargets(scriptBody);
  if (!actual) return { missing: [], extra: [] };
  const actualSet = new Set(actual);
  const expectedSet = new Set(expectedTargets);
  return {
    missing: expectedTargets.filter((target) => !actualSet.has(target)),
    extra: actual.filter((target) => !expectedSet.has(target)),
  };
}

function main(): void {
  const open = findOpenClosedFiles(ROOT);
  if (open.length > 0) {
    console.error(
      `closed kit: ${open.length} file(s) in a closed directory (tsconfig.closed.json) do not open with the closed runtime's pragma:`,
    );
    for (const file of open)
      console.error(
        `  ${file}: first line \`/** @jsxImportSource ${relative(dirname(join(ROOT, file)), CLOSED_RUNTIME)} */\``,
      );
    process.exit(1);
  }

  const pkg = JSON.parse(readFileSync(join(ROOT, "package.json"), "utf8")) as {
    scripts?: Record<string, string>;
  };
  const scriptBody = pkg.scripts?.["check:closed-kit"] ?? "";
  const expected = typecheckTargets(ROOT);
  const drift = scriptTargetDrift(scriptBody, expected);
  if (drift.missing.length > 0 || drift.extra.length > 0) {
    console.error("closed kit: package.json `check:closed-kit` oxlint targets drifted from tsconfig.closed.json:");
    if (drift.missing.length > 0) console.error(`  missing from package.json: ${drift.missing.join(" ")}`);
    if (drift.extra.length > 0) console.error(`  extra in package.json: ${drift.extra.join(" ")}`);
    process.exit(1);
  }

  console.log(
    `closed kit: every product .tsx in ${closedDirectories(ROOT).length} closed director(ies) carries the pragma`,
  );
}

if (import.meta.main) main();
