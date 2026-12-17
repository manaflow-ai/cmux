// The first-user journey (scripts/first-user-journey/run.mjs) imports page modules inside
// page.evaluate by a "/src/..." string, which no type check or bundler sees. When
// BUNDLED_MODEL_CATALOG moved out of modelCatalogData.ts into bundledModelCatalog.ts (#82895), the
// journey kept importing the old module, read `undefined.harnesses`, and the nightly workflow went red
// before walking a cell. This test reads every such import and the members the journey reads from it,
// and checks the module still exports each one, so a move fails here on the PR instead.
import { expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";

const webviews = path.resolve(import.meta.dir, "..");
const journey = fs.readFileSync(path.join(webviews, "scripts/first-user-journey/run.mjs"), "utf8");
/** The journey with its quoted strings emptied, so `"native.not_connected"` or `"mock.ts"` read as no member use. */
const journeyCode = journey.replace(/(["'`])(?:\\.|(?!\1)[^\\\n])*\1/g, '""');

/** The names a module exports, read from its source (declarations and export lists). */
function exportedNames(source: string): Set<string> {
  const names = new Set<string>();
  for (const match of source.matchAll(
    /export\s+(?:declare\s+)?(?:async\s+)?(?:const|let|var|function\*?|class|enum)\s+([A-Za-z_$][\w$]*)/g,
  )) {
    names.add(match[1]);
  }
  for (const match of source.matchAll(/export\s*\{([^}]*)\}/g)) {
    for (const part of match[1].split(",")) {
      const name = part
        .trim()
        .split(/\s+as\s+/)
        .pop()
        ?.trim();
      if (name) names.add(name);
    }
  }
  return names;
}

/** Every `const x = await import("/src/...")` and `const { a, b } = await import("/src/...")` in the journey, with the members it reads. */
function journeyImports(): { module: string; members: string[] }[] {
  const found: { module: string; members: string[] }[] = [];
  for (const match of journey.matchAll(/const\s+([A-Za-z_$][\w$]*)\s*=\s*await\s+import\("(\/src\/[^"]+)"\)/g)) {
    const [, binding, module] = match;
    const members = [
      ...new Set(
        [...journeyCode.matchAll(new RegExp(`\\b${binding}\\.([A-Za-z_$][\\w$]*)`, "g"))].map((use) => use[1]),
      ),
    ];
    found.push({ module, members });
  }
  for (const match of journey.matchAll(/const\s*\{([^}]*)\}\s*=\s*await\s+import\("(\/src\/[^"]+)"\)/g)) {
    const members = match[1]
      .split(",")
      .map((part) => part.trim().split(/\s*:\s*/)[0])
      .filter(Boolean);
    found.push({ module: match[2], members });
  }
  return found;
}

test("the journey reads its page modules' bundled catalog from the module that exports it", () => {
  const imports = journeyImports();
  expect(imports.some(({ members }) => members.includes("BUNDLED_MODEL_CATALOG"))).toBe(true);
});

test("every member the first-user journey reads from an in-page import is exported by that module", () => {
  const missing: string[] = [];
  for (const { module, members } of journeyImports()) {
    const file = path.join(webviews, module);
    if (!fs.existsSync(file)) {
      missing.push(`${module} (no such file)`);
      continue;
    }
    const exported = exportedNames(fs.readFileSync(file, "utf8"));
    for (const member of members) if (!exported.has(member)) missing.push(`${module} has no export ${member}`);
  }
  expect(missing).toEqual([]);
});
