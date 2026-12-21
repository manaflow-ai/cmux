import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import {
  changedWebviewsFiles,
  changedWebviewsFileStates,
  filterBaselineForFiles,
  readChangedRepoPaths,
} from "../scripts/changed-files-scope.mjs";
import { changedBrowserLaneFiles, checkBrowserLaneSource } from "../scripts/check-browser-test-lanes";
import { changedDuplicateBindingFiles } from "../scripts/check-duplicate-bindings.mjs";
import { changedIconScaleFiles, findTsxIcons, overBaseline as overIconBaseline } from "../scripts/check-icon-scale";
import { changedMenuGutterFiles, findMenuGutters } from "../scripts/check-menu-gutters";
import {
  changedUiReviewScope,
  failureCount as uiReviewFailureCount,
  scanScopedAsync as scanUiReviewScoped,
} from "../scripts/check-ui-review";
import {
  changedWholeListRowFiles,
  compareToBaseline as compareWholeListRows,
  findWholeListRows,
} from "../scripts/check-whole-list-rows";
import {
  changedFixedWaitFiles,
  compareToBaseline as compareFixedWaits,
  findFixedWaits,
} from "../scripts/check-fixed-waits";
import { changedPopupHoverFiles, findHoverRevealViolations } from "../scripts/check-popup-hover-reveals";
import {
  changedRefreshExportFiles,
  compareToBaseline as compareRefreshExports,
  findingsByFile as refreshFindingsByFile,
} from "../scripts/check-refresh-exports.mjs";
import {
  changedSurfaceBypassTargets,
  counts as surfaceCounts,
  findJsxBypasses,
  ratchetErrors as surfaceRatchetErrors,
} from "../scripts/check-surface-bypass";
import {
  changedUnboundedListMapFiles,
  compareToBaseline as compareUnboundedMaps,
  findUnboundedListMaps,
} from "../scripts/check-unbounded-list-maps";

const WEBVIEW_ROOT = path.resolve(import.meta.dir, "..");

let scratchDir = "";

function writeList(name: string, lines: readonly string[]): string {
  const file = path.join(scratchDir, name);
  writeFileSync(file, `${lines.join("\n")}\n`, "utf8");
  return file;
}

function runCheck(cmd: string[], listFile: string) {
  return spawnSync(cmd[0]!, cmd.slice(1), {
    cwd: WEBVIEW_ROOT,
    env: { ...process.env, CMUX_WEB_LINT_CHANGED_FILES: listFile },
    encoding: "utf8",
  });
}

beforeAll(() => {
  scratchDir = mkdtempSync(path.join(tmpdir(), "webviews-changed-scope-"));
});

afterAll(() => {
  if (scratchDir) rmSync(scratchDir, { recursive: true, force: true });
});

describe("changed-files-scope helper", () => {
  test("returns null when unset, missing, a directory, or touching a global input or helper itself", () => {
    expect(changedWebviewsFiles(undefined, [])).toBeNull();
    expect(changedWebviewsFiles(path.join(scratchDir, "missing.txt"), [])).toBeNull();
    // Directory path fails open to full-tree scan instead of throwing EISDIR.
    expect(changedWebviewsFiles(scratchDir, [])).toBeNull();

    const selfTouch = writeList("self.txt", ["webviews/scripts/changed-files-scope.mjs"]);
    expect(changedWebviewsFiles(selfTouch, [])).toBeNull();

    const globalTouch = writeList("global.txt", ["webviews/scripts/check-fixed-waits.ts"]);
    expect(changedWebviewsFiles(globalTouch, ["webviews/scripts/check-fixed-waits.ts"])).toBeNull();

    // Path normalization catches `./`, `//`, and `..` forms of global inputs.
    for (const alias of [
      "./webviews/scripts/check-fixed-waits.ts",
      "webviews//scripts/check-fixed-waits.ts",
      "webviews/src/../scripts/check-fixed-waits.ts",
    ]) {
      const aliasList = writeList(`alias-${alias.replace(/\W+/g, "_")}.txt`, [alias]);
      expect(changedWebviewsFiles(aliasList, ["./webviews/scripts/check-fixed-waits.ts"])).toBeNull();
    }
  });

  test("normalizes ./ and // paths, blocks traversal outside webviews, and deduplicates", () => {
    const list = writeList("mixed.txt", [
      "README.md",
      "./webviews//src/agent-session/acpmux/streamReveal.ts",
      "webviews/src/agent-session/../agent-session/acpmux/streamReveal.ts",
      "webviews/src/../../README.md",
      "webviews/../CLAUDE.md",
      "webviews/src/does-not-exist-anywhere.ts",
    ]);
    expect(changedWebviewsFiles(list, [])).toEqual(["src/agent-session/acpmux/streamReveal.ts"]);
  });

  test("readChangedRepoPaths and changedWebviewsFileStates partition existing vs missing and fail open on non-regular files", () => {
    const list = writeList("states.txt", [
      "README.md",
      "./webviews/src/agent-session/acpmux/streamReveal.ts",
      "webviews/src/deleted/Gone.tsx",
      "webviews/src/../../README.md",
    ]);
    // `webviews/src/../../README.md` normalizes to `README.md` and is deduplicated.
    expect(readChangedRepoPaths(list, [])).toEqual([
      "README.md",
      "webviews/src/agent-session/acpmux/streamReveal.ts",
      "webviews/src/deleted/Gone.tsx",
    ]);
    const states = changedWebviewsFileStates(list, []);
    expect(states).not.toBeNull();
    expect(states?.existing).toEqual(["src/agent-session/acpmux/streamReveal.ts"]);
    expect(states?.missing).toEqual(["src/deleted/Gone.tsx"]);

    // Directory path inside webviews/ fails open to full scan.
    const dirList = writeList("states-dir.txt", ["webviews/src"]);
    expect(changedWebviewsFileStates(dirList, [])).toBeNull();

    // Symlink inside webviews/ fails open to full scan.
    const linkTarget = path.join(scratchDir, "target.txt");
    writeFileSync(linkTarget, "hi\n", "utf8");
    const linkRel = `test/.tmp-scope-link-${process.pid}-${Date.now()}.ts`;
    const linkAbs = path.join(WEBVIEW_ROOT, linkRel);
    try {
      symlinkSync(linkTarget, linkAbs);
      const linkList = writeList("states-link.txt", [`webviews/${linkRel}`]);
      expect(changedWebviewsFileStates(linkList, [])).toBeNull();
    } finally {
      rmSync(linkAbs, { force: true });
    }
  });

  test("filterBaselineForFiles keeps only rows for scoped files", () => {
    const baseline = new Map([
      ["a.tsx\traw-button", 3],
      ["b.tsx\traw-button", 2],
    ]);
    const filtered = filterBaselineForFiles(baseline, new Set(["a.tsx"]), (k) => k.split("\t", 1)[0]!);
    expect([...filtered]).toEqual([["a.tsx\traw-button", 3]]);
  });
});

describe("CMUX_WEB_LINT_CHANGED_FILES scoping across the 5 per-file webviews checkers", () => {
  test("global-input fallback returns null for each checker", () => {
    expect(changedFixedWaitFiles(writeList("fw-b.txt", ["webviews/scripts/fixed-waits-baseline.tsv"]))).toBeNull();
    expect(changedFixedWaitFiles(writeList("fw-s.txt", ["webviews/scripts/check-fixed-waits.ts"]))).toBeNull();
    expect(
      changedUnboundedListMapFiles(writeList("ulm-b.txt", ["webviews/scripts/unbounded-list-maps-baseline.tsv"])),
    ).toBeNull();
    expect(
      changedUnboundedListMapFiles(writeList("ulm-s.txt", ["webviews/scripts/check-unbounded-list-maps.ts"])),
    ).toBeNull();
    expect(
      changedPopupHoverFiles(writeList("phr-s.txt", ["webviews/scripts/check-popup-hover-reveals.ts"])),
    ).toBeNull();
    expect(
      changedSurfaceBypassTargets(writeList("sb-b.txt", ["webviews/scripts/surface-bypass-baseline.jsonl"])),
    ).toBeNull();
    expect(changedSurfaceBypassTargets(writeList("sb-s.txt", ["webviews/scripts/check-surface-bypass.ts"]))).toBeNull();
    expect(changedRefreshExportFiles(writeList("re-c.txt", ["webviews/scripts/lint/refresh-exports.json"]))).toBeNull();
    expect(
      changedRefreshExportFiles(writeList("re-b.txt", ["webviews/scripts/refresh-exports-baseline.tsv"])),
    ).toBeNull();
    expect(changedRefreshExportFiles(writeList("re-p.txt", ["webviews/package.json"]))).toBeNull();

    // package.json / bun.lock updates (oxc-parser version bumps) trigger full scan on all 3 oxc checkers.
    for (const depFile of ["webviews/package.json", "webviews/bun.lock"]) {
      const list = writeList(`dep-${path.basename(depFile)}.txt`, [depFile]);
      expect(changedFixedWaitFiles(list)).toBeNull();
      expect(changedUnboundedListMapFiles(list)).toBeNull();
      expect(changedSurfaceBypassTargets(list)).toBeNull();
      expect(changedRefreshExportFiles(list)).toBeNull();
    }
  });

  test("check-refresh-exports excludes .d.ts, .d.mts, and .d.cts declaration files", () => {
    // Pass existing src/ files plus verify suffix regex directly via a clean list.
    const declOnly = writeList("re-decls.txt", [
      "webviews/src/vite-env.d.ts",
      "webviews/src/agent-session/acpmux/streamReveal.ts",
    ]);
    expect(changedRefreshExportFiles(declOnly)).toEqual(["src/agent-session/acpmux/streamReveal.ts"]);
  });

  test("each checker's target filter selects only its own scannable files", () => {
    const mixed = writeList("targets.txt", [
      "README.md",
      "webviews/test/check-fixed-waits.test.ts",
      "webviews/src/agent-session/acpmux/streamReveal.ts",
      "webviews/src/ui/Button.tsx",
      "webviews/src/agent-session/acpmux/AddAccountDialog.tsx",
      "webviews/src/agent-session/acpmux/conversation/QueuedTransient.gallery.tsx",
      "webviews/src/agent-session/acpmux/addAccount.css",
    ]);

    const fw = changedFixedWaitFiles(mixed);
    expect(fw?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual(["test/check-fixed-waits.test.ts"]);

    const ulm = changedUnboundedListMapFiles(mixed);
    expect(ulm?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual([
      "src/ui/Button.tsx",
      "src/agent-session/acpmux/AddAccountDialog.tsx",
    ]);

    const phr = changedPopupHoverFiles(mixed);
    expect(phr?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual(["src/agent-session/acpmux/addAccount.css"]);

    // src/ui/Button.tsx and *.gallery.tsx are exempt from surface-bypass
    const sb = changedSurfaceBypassTargets(mixed);
    expect(sb?.map((t) => t.file)).toEqual([
      "agent-session/acpmux/AddAccountDialog.tsx",
      "agent-session/acpmux/addAccount.css",
    ]);

    // test/ and *.gallery.tsx are skipped by refresh-exports
    expect(changedRefreshExportFiles(mixed)).toEqual([
      "src/agent-session/acpmux/streamReveal.ts",
      "src/ui/Button.tsx",
      "src/agent-session/acpmux/AddAccountDialog.tsx",
    ]);
  });

  test("scoped baseline comparison catches violations in scoped files without reporting untouched files", () => {
    // 1. fixed-waits
    const fwFile = path.join(WEBVIEW_ROOT, "test/scoped.test.ts");
    const fwFound = new Map([["test/scoped.test.ts", findFixedWaits(fwFile, "await Bun.sleep(50);\n")]]);
    const fwBase = filterBaselineForFiles(new Map([["test/untouched.test.ts", 4]]), new Set(["test/scoped.test.ts"]));
    const fwDiff = compareFixedWaits(fwFound, fwBase, () => true);
    expect(fwDiff.grew).toHaveLength(1);
    expect(fwDiff.shrank).toEqual([]);

    // 2. unbounded-list-maps
    const ulmFile = path.join(WEBVIEW_ROOT, "src/Scoped.tsx");
    const ulmFound = new Map([
      [
        "src/Scoped.tsx",
        findUnboundedListMaps(ulmFile, "export const A = ({ items }) => <ul>{items.map((x) => <li />)}</ul>;"),
      ],
    ]);
    const ulmBase = filterBaselineForFiles(new Map([["src/Untouched.tsx", 3]]), new Set(["src/Scoped.tsx"]));
    const ulmDiff = compareUnboundedMaps(ulmFound, ulmBase, () => true);
    expect(ulmDiff.grew).toHaveLength(1);
    expect(ulmDiff.shrank).toEqual([]);

    // 3. popup-hover-reveals
    expect(findHoverRevealViolations(".scoped-row:hover .scoped-actions { opacity: 1; }", "scoped.css")).toHaveLength(
      1,
    );

    // 4. surface-bypass
    const sbFindings = findJsxBypasses("scoped/Scoped.tsx", "export const A = () => <button>Go</button>;");
    const sbBase = filterBaselineForFiles(
      new Map([["untouched/Other.tsx\traw-button", 5]]),
      new Set(["scoped/Scoped.tsx"]),
      (k) => k.split("\t", 1)[0]!,
    );
    const sbErrors = surfaceRatchetErrors(surfaceCounts(sbFindings), sbBase, sbFindings, () => true);
    expect(sbErrors.some((e) => e.includes("scoped/Scoped.tsx raw-button"))).toBe(true);
    expect(sbErrors.some((e) => e.includes("untouched/Other.tsx"))).toBe(false);

    // 5. refresh-exports
    const reFound = refreshFindingsByFile(
      JSON.stringify({
        diagnostics: [
          {
            filename: "src/Scoped.tsx",
            code: "react-refresh(only-export-components)",
            message: "Fast refresh only works when a file only exports components.",
            labels: [{ span: { line: 2 } }],
          },
        ],
      }),
    );
    const reBase = filterBaselineForFiles(new Map([["src/Untouched.tsx", 2]]), new Set(["src/Scoped.tsx"]));
    const reDiff = compareRefreshExports(reFound, reBase, () => true);
    expect(reDiff.grew).toHaveLength(1);
    expect(reDiff.shrank).toEqual([]);
  });

  test("all 5 CLI checkers exit 0 cleanly when scoped to a clean TS file or non-webviews file", () => {
    const cleanTsList = writeList("clean-ts.txt", ["webviews/src/agent-session/acpmux/streamReveal.ts"]);
    const nonWebList = writeList("non-web.txt", ["README.md"]);
    const checks: Array<[string, string[]]> = [
      ["check-fixed-waits", ["bun", "scripts/check-fixed-waits.ts"]],
      ["check-unbounded-list-maps", ["bun", "scripts/check-unbounded-list-maps.ts"]],
      ["check-popup-hover-reveals", ["bun", "scripts/check-popup-hover-reveals.ts"]],
      ["check-surface-bypass", ["bun", "scripts/check-surface-bypass.ts"]],
      ["check-refresh-exports", ["node", "scripts/check-refresh-exports.mjs"]],
    ];
    for (const list of [cleanTsList, nonWebList]) {
      for (const [name, cmd] of checks) {
        const res = runCheck(cmd, list);
        expect(res.status, `${name}: ${res.stdout}\n${res.stderr}`).toBe(0);
        expect(res.stdout).toContain("scoped:");
      }
    }
  });
});

describe("CMUX_WEB_LINT_CHANGED_FILES scoping across the 6 remaining per-file webviews checkers", () => {
  test("global-input and cross-file fallbacks return null for each checker", () => {
    expect(changedIconScaleFiles(writeList("is-s.txt", ["webviews/scripts/check-icon-scale.ts"]))).toBeNull();
    expect(changedIconScaleFiles(writeList("is-b.txt", ["webviews/scripts/icon-scale-baseline.tsv"]))).toBeNull();
    expect(changedIconScaleFiles(writeList("is-pkg.txt", ["webviews/package.json"]))).toBeNull();

    expect(changedWholeListRowFiles(writeList("wlr-s.txt", ["webviews/scripts/check-whole-list-rows.ts"]))).toBeNull();
    expect(
      changedWholeListRowFiles(writeList("wlr-b.txt", ["webviews/scripts/whole-list-rows-baseline.tsv"])),
    ).toBeNull();
    expect(changedWholeListRowFiles(writeList("wlr-oxc.txt", ["webviews/scripts/oxcAstWalk.ts"]))).toBeNull();
    expect(changedWholeListRowFiles(writeList("wlr-rs.txt", ["webviews/scripts/ratchet-shrink.mjs"]))).toBeNull();

    expect(changedUiReviewScope(writeList("uir-s.txt", ["webviews/scripts/check-ui-review.ts"]))).toBeNull();
    expect(changedUiReviewScope(writeList("uir-a.txt", ["webviews/scripts/ui-review-allowlist.jsonl"]))).toBeNull();
    expect(changedUiReviewScope(writeList("uir-oxc.txt", ["webviews/scripts/oxcAst.ts"]))).toBeNull();
    // Any changed or deleted .xcstrings under webviews/src/ falls back to a full scan because translations affect callers.
    expect(changedUiReviewScope(writeList("uir-xc.txt", ["webviews/src/pages/diff/Localizable.xcstrings"]))).toBeNull();
    expect(changedUiReviewScope(writeList("uir-xc-del.txt", ["webviews/src/pages/diff/Deleted.xcstrings"]))).toBeNull();
    // An unrelated iOS .xcstrings file does NOT force a full webviews scan.
    expect(changedUiReviewScope(writeList("uir-ios-xc.txt", ["ios/Localizable.xcstrings"]))).toEqual({
      existingFiles: [],
      allowlistFiles: new Set(),
    });

    expect(changedMenuGutterFiles(writeList("mg-s.txt", ["webviews/scripts/check-menu-gutters.ts"]))).toBeNull();
    expect(changedMenuGutterFiles(writeList("mg-lock.txt", ["webviews/bun.lock"]))).toBeNull();

    expect(
      changedDuplicateBindingFiles(writeList("db-s.txt", ["webviews/scripts/check-duplicate-bindings.mjs"])),
    ).toBeNull();
    expect(changedDuplicateBindingFiles(writeList("db-lock.txt", ["webviews/bun.lock"]))).toBeNull();

    expect(
      changedBrowserLaneFiles(writeList("btl-s.txt", ["webviews/scripts/check-browser-test-lanes.ts"])),
    ).toBeNull();
    expect(changedBrowserLaneFiles(writeList("btl-fr.txt", ["webviews/scripts/check-frame-reads.ts"]))).toBeNull();
    expect(changedBrowserLaneFiles(writeList("btl-oxc.txt", ["webviews/scripts/oxcAst.ts"]))).toBeNull();
  });

  test("file filtering selects only each checker's valid target paths", () => {
    const mixed = writeList("mixed-remaining.txt", [
      "README.md",
      "webviews/test/check-fixed-waits.test.ts",
      "webviews/src/agent-session/acpmux/streamReveal.ts",
      "webviews/src/ui/Button.tsx",
      "webviews/src/agent-session/acpmux/AddAccountDialog.tsx",
      "webviews/src/agent-session/acpmux/conversation/QueuedTransient.gallery.tsx",
      "webviews/src/agent-session/acpmux/addAccount.css",
      "webviews/src/deleted/RemovedPanel.tsx",
    ]);

    const iconFiles = changedIconScaleFiles(mixed);
    expect(iconFiles?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual([
      "src/ui/Button.tsx",
      "src/agent-session/acpmux/AddAccountDialog.tsx",
      "src/agent-session/acpmux/addAccount.css",
    ]);

    const wlrFiles = changedWholeListRowFiles(mixed);
    expect(wlrFiles?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual([
      "src/ui/Button.tsx",
      "src/agent-session/acpmux/AddAccountDialog.tsx",
    ]);

    const uirScope = changedUiReviewScope(mixed);
    expect(uirScope?.existingFiles.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual([
      "src/agent-session/acpmux/streamReveal.ts",
      "src/ui/Button.tsx",
      "src/agent-session/acpmux/AddAccountDialog.tsx",
      "src/agent-session/acpmux/addAccount.css",
    ]);
    // Deleted target file is tracked in allowlistFiles so stale allowlist entries cannot slip through.
    expect(uirScope?.allowlistFiles.has("src/deleted/RemovedPanel.tsx")).toBe(true);
    expect(uirScope?.allowlistFiles.has("src/agent-session/acpmux/conversation/QueuedTransient.gallery.tsx")).toBe(
      false,
    );

    const mgFiles = changedMenuGutterFiles(mixed);
    expect(mgFiles?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual(["src/agent-session/acpmux/addAccount.css"]);

    const dbFiles = changedDuplicateBindingFiles(mixed);
    expect(dbFiles?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual([
      "src/agent-session/acpmux/streamReveal.ts",
      "src/ui/Button.tsx",
      "src/agent-session/acpmux/AddAccountDialog.tsx",
      "src/agent-session/acpmux/conversation/QueuedTransient.gallery.tsx",
    ]);

    const btlFiles = changedBrowserLaneFiles(mixed);
    expect(btlFiles?.map((f) => path.relative(WEBVIEW_ROOT, f))).toEqual(["test/check-fixed-waits.test.ts"]);
  });

  test("scoped baseline & allowlist checks catch violations and deleted allowlist entries without reporting untouched files", async () => {
    // 1. icon-scale
    const iconFound = findTsxIcons("scoped/Row.tsx", "<Check size={11} />\n");
    const iconBase = filterBaselineForFiles(
      new Map([["untouched/Old.tsx\t11", 3]]),
      new Set(["scoped/Row.tsx"]),
      (k) => k.split("\t", 1)[0]!,
    );
    expect(overIconBaseline(iconFound, iconBase)).toHaveLength(1);

    // 2. whole-list-rows
    const wlrFile = path.join(WEBVIEW_ROOT, "src/ScopedRow.tsx");
    const wlrFound = new Map([
      [
        "src/ScopedRow.tsx",
        findWholeListRows(wlrFile, "export function SessionRow({ sessions }) { return <div>{sessions.length}</div>; }"),
      ],
    ]);
    const wlrBase = filterBaselineForFiles(new Map([["src/UntouchedRow.tsx", 2]]), new Set(["src/ScopedRow.tsx"]));
    const wlrDiff = compareWholeListRows(wlrFound, wlrBase, () => true);
    expect(wlrDiff.grew).toHaveLength(1);
    expect(wlrDiff.shrank).toEqual([]);

    // 3. ui-review: deleted allowlist target is caught as stale even when omitted from allowlistFiles (ACMRT diff)
    const uirResult = await scanUiReviewScoped({ existingFiles: [], allowlistFiles: new Set() }, [
      {
        rule: "hand-set-role",
        file: "src/deleted/GoneDialog.tsx",
        fingerprint: "dialog|div|GoneDialog",
        owner: "test",
        why: "test",
      },
      {
        rule: "hand-set-role",
        file: "src/agent-session/acpmux/streamReveal.ts",
        fingerprint: "dialog|div|Untouched",
        owner: "test",
        why: "untouched existing file stays out of scoped allowlist",
      },
    ]);
    expect(uirResult.staleAllowlist.map((e) => e.file)).toEqual(["src/deleted/GoneDialog.tsx"]);
    expect(uiReviewFailureCount(uirResult)).toBe(1);

    // 4. menu-gutters
    expect(findMenuGutters("scoped.css", ".x-menu-item { gap: 10px; }")).toHaveLength(1);

    // 5. browser-test-lanes
    expect(
      checkBrowserLaneSource(path.join(WEBVIEW_ROOT, "test/bad.test.ts"), 'import { chromium } from "playwright";\n'),
    ).toHaveLength(1);
  });

  test("all 6 newly scoped CLI checkers exit 0 cleanly when scoped to a clean TS file or non-webviews file", () => {
    const cleanTsList = writeList("clean-ts-remaining.txt", ["webviews/src/agent-session/acpmux/streamReveal.ts"]);
    const nonWebList = writeList("non-web-remaining.txt", ["README.md"]);
    const checks: Array<[string, string[]]> = [
      ["check-icon-scale", ["bun", "scripts/check-icon-scale.ts"]],
      ["check-whole-list-rows", ["bun", "scripts/check-whole-list-rows.ts"]],
      ["check-ui-review", ["bun", "scripts/check-ui-review.ts"]],
      ["check-menu-gutters", ["bun", "scripts/check-menu-gutters.ts"]],
      ["check-duplicate-bindings", ["node", "scripts/check-duplicate-bindings.mjs"]],
      ["check-browser-test-lanes", ["bun", "scripts/check-browser-test-lanes.ts"]],
    ];
    for (const list of [cleanTsList, nonWebList]) {
      for (const [name, cmd] of checks) {
        const res = runCheck(cmd, list);
        expect(res.status, `${name}: ${res.stdout}\n${res.stderr}`).toBe(0);
        expect(res.stdout).toContain("scoped:");
      }
    }

    // Explicit CLI path argument bypasses CMUX_WEB_LINT_CHANGED_FILES in check-duplicate-bindings.mjs.
    const explicit = runCheck(
      ["node", "scripts/check-duplicate-bindings.mjs", "src/agent-session/acpmux/streamReveal.ts"],
      nonWebList,
    );
    expect(explicit.status, `${explicit.stdout}\n${explicit.stderr}`).toBe(0);
    expect(explicit.stdout).toContain("(1 files)");
    expect(explicit.stdout).not.toContain("scoped:");
  });
});
