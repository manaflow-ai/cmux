import { describe, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import {
  extractOxlintTargets,
  findOpenClosedFiles,
  scriptTargetDrift,
  typecheckTargets,
} from "../scripts/check-closed-kit";

const WEBVIEWS = join(dirname(fileURLToPath(import.meta.url)), "..");
const OXLINT = join(WEBVIEWS, "node_modules/.bin/oxlint");

function runClosedOxlint(fixtureSource: string): { exitCode: number; output: string } {
  // Place the temporary fixture under webviews/ so TypeScript resolves webviews/node_modules (react, vite/client, bun).
  const dir = mkdtempSync(join(WEBVIEWS, ".closed-kit-test-"));
  try {
    const closedRuntimeRel = relative(dir, join(WEBVIEWS, "src/kit/closed")).replaceAll("\\", "/");
    const kitRel = relative(dir, join(WEBVIEWS, "src/kit")).replaceAll("\\", "/");
    const baseTsconfigRel = relative(dir, join(WEBVIEWS, "tsconfig.closed.json")).replaceAll("\\", "/");
    const fixtureFile = join(dir, "fixture.tsx");
    const tsconfigFile = join(dir, "tsconfig.json");
    writeFileSync(
      tsconfigFile,
      JSON.stringify({
        extends: baseTsconfigRel,
        include: [
          relative(dir, join(WEBVIEWS, "src/global.d.ts")).replaceAll("\\", "/"),
          relative(dir, join(WEBVIEWS, "src/kit/closed")).replaceAll("\\", "/"),
          "fixture.tsx",
        ],
      }),
    );
    writeFileSync(
      fixtureFile,
      `/** @jsxImportSource ${closedRuntimeRel} */\nimport { Glass } from "${kitRel}";\n${fixtureSource}\n`,
    );
    const proc = Bun.spawnSync(
      [
        OXLINT,
        "--tsconfig",
        tsconfigFile,
        "--type-aware",
        "--type-check",
        "-A",
        "all",
        "--disable-nested-config",
        "--no-ignore",
        fixtureFile,
      ],
      { cwd: WEBVIEWS, stdout: "pipe", stderr: "pipe" },
    );
    return {
      exitCode: proc.exitCode,
      output: `${proc.stdout.toString()}${proc.stderr.toString()}`,
    };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("check-closed-kit", () => {
  test("every product .tsx in closed directories carries the closed runtime pragma", () => {
    expect(findOpenClosedFiles()).toEqual([]);
  });

  test("package.json check:closed-kit oxlint targets stay in sync with tsconfig.closed.json", () => {
    const pkg = JSON.parse(readFileSync(join(WEBVIEWS, "package.json"), "utf8")) as {
      scripts: Record<string, string>;
    };
    const targets = typecheckTargets();
    expect(targets.length).toBeGreaterThan(0);
    expect(extractOxlintTargets(pkg.scripts["check:closed-kit"]!)).toEqual(targets);
    expect(scriptTargetDrift(pkg.scripts["check:closed-kit"]!, targets)).toEqual({ missing: [], extra: [] });
    expect(
      scriptTargetDrift("oxlint --tsconfig tsconfig.closed.json --type-aware --type-check -A all src/kit/closed", [
        "src/kit/closed",
        "src/kit/presets",
      ]),
    ).toEqual({ missing: ["src/kit/presets"], extra: [] });
  });

  test("findOpenClosedFiles flags a product .tsx without the pragma while ignoring tests and galleries", () => {
    const root = mkdtempSync(join(tmpdir(), "cmux-closed-pragma-"));
    try {
      mkdirSync(join(root, "src/kit/closed"), { recursive: true });
      mkdirSync(join(root, "src/closed-area"), { recursive: true });
      writeFileSync(
        join(root, "tsconfig.closed.json"),
        JSON.stringify({ include: ["src/kit/closed", "src/closed-area"] }),
      );
      writeFileSync(
        join(root, "src/closed-area/Good.tsx"),
        "/** @jsxImportSource ../kit/closed */\nexport const G = 1;\n",
      );
      writeFileSync(join(root, "src/closed-area/Bad.tsx"), "export const B = 1;\n");
      writeFileSync(join(root, "src/closed-area/Ok.test.tsx"), "export const T = 1;\n");
      writeFileSync(join(root, "src/closed-area/Ok.gallery.tsx"), "export const L = 1;\n");
      expect(findOpenClosedFiles(root)).toEqual(["src/closed-area/Bad.tsx"]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("oxlint --type-check enforces closed-kit doors and strict TypeScript diagnostics", () => {
    const ok = runClosedOxlint(`export function Ok() { return <Glass level="chip">ok</Glass>; }`);
    expect({ exitCode: ok.exitCode, output: ok.output }).toEqual({ exitCode: 0, output: expect.any(String) });

    const rawElement = runClosedOxlint(`export function Raw() { return <div />; }`);
    expect(rawElement.exitCode).not.toBe(0);
    expect(rawElement.output).toContain("TS2339");

    const rawStyle = runClosedOxlint(
      `export function Styled() { return <Glass style={{ borderRadius: 7 }}>x</Glass>; }`,
    );
    expect(rawStyle.exitCode).not.toBe(0);
    expect(rawStyle.output).toContain("TS2322");

    const rawClass = runClosedOxlint(`export function Classed() { return <Glass className="raw">x</Glass>; }`);
    expect(rawClass.exitCode).not.toBe(0);
    expect(rawClass.output).toContain("TS2322");

    const unusedExpect = runClosedOxlint(
      `export function Unused() { return (<>{/* @ts-expect-error should fail when unused */}<Glass level="chip">ok</Glass></>); }`,
    );
    expect(unusedExpect.exitCode).not.toBe(0);
    expect(unusedExpect.output).toContain("TS2578");

    const typeMismatch = runClosedOxlint(`export const bad: number = "not-a-number";`);
    expect(typeMismatch.exitCode).not.toBe(0);
    expect(typeMismatch.output).toContain("TS2322");
  }, 60_000);
});
