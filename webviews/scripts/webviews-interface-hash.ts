#!/usr/bin/env bun
/// <reference types="bun" />
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import ts from "typescript";
import {
  compareModuleVersions,
  hashModuleSource,
  type FileCutoffComparison,
  type ModuleHashes,
} from "./interface-hash/hasher";

export interface InterfaceHashCliArgs {
  base: string;
  head: string | null;
  files: string[] | null;
  json: boolean;
  verifyTsc: number | null;
  help: boolean;
}

const TS_JS_EXT_RE = /\.(ts|tsx|mts|js|jsx|mjs)$/;

export function parseInterfaceHashArgs(argv: string[]): InterfaceHashCliArgs {
  const args: InterfaceHashCliArgs = {
    base: "origin/feat-cmux-next",
    head: null,
    files: null,
    json: false,
    verifyTsc: null,
    help: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const token = argv[i]!;
    if (token === "--help" || token === "-h") {
      args.help = true;
    } else if (token === "--base" && argv[i + 1]) {
      args.base = argv[++i]!;
    } else if (token === "--head" && argv[i + 1]) {
      args.head = argv[++i]!;
    } else if (token === "--files" && argv[i + 1]) {
      const next = argv[++i]!;
      const parts = next
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean);
      args.files = [...(args.files ?? []), ...parts];
    } else if (token === "--json") {
      args.json = true;
    } else if (token === "--verify-tsc" && argv[i + 1]) {
      const n = Number.parseInt(argv[++i]!, 10);
      if (!Number.isFinite(n) || n < 1) throw new Error("Invalid --verify-tsc value");
      args.verifyTsc = n;
    } else {
      throw new Error(`Unknown argument: ${token}`);
    }
  }
  return args;
}

function readGitBlob(repoRoot: string, ref: string, repoRelPath: string): string | null {
  const proc = Bun.spawnSync(["git", "-C", repoRoot, "show", `${ref}:${repoRelPath}`], {
    stdout: "pipe",
    stderr: "pipe",
  });
  return proc.exitCode === 0 ? proc.stdout.toString("utf8") : null;
}

function getChangedTsFiles(repoRoot: string, base: string, head: string | null): string[] {
  const cmd = head
    ? ["git", "-C", repoRoot, "diff", "--no-renames", "--name-only", base, head]
    : ["git", "-C", repoRoot, "diff", "--no-renames", "--name-only", base];
  const proc = Bun.spawnSync(cmd, { stdout: "pipe", stderr: "pipe" });
  if (proc.exitCode !== 0) {
    throw new Error(`git diff failed: ${proc.stderr.toString("utf8").trim()}`);
  }
  return proc.stdout
    .toString("utf8")
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l.startsWith("webviews/") && TS_JS_EXT_RE.test(l));
}

/**
 * Emit a module's isolated `.d.ts` declaration text via the TypeScript compiler API.
 * Used for differential soundness verification against `interfaceHash`.
 */
export function emitIsolatedDts(filePath: string, sourceText: string): string {
  const absPath = path.resolve("/virtual", filePath);
  const host = ts.createCompilerHost({
    target: ts.ScriptTarget.ES2022,
    module: ts.ModuleKind.ESNext,
    jsx: ts.JsxEmit.ReactJSX,
    declaration: true,
    emitDeclarationOnly: true,
    removeComments: true,
    isolatedDeclarations: false,
    skipLibCheck: true,
    noResolve: true,
  });
  const origGetSourceFile = host.getSourceFile.bind(host);
  host.getSourceFile = (name, langVersion) => {
    if (path.resolve(name) === absPath) {
      return ts.createSourceFile(name, sourceText, langVersion, true);
    }
    return origGetSourceFile(name, langVersion);
  };
  host.fileExists = (name) => path.resolve(name) === absPath;
  host.readFile = (name) => (path.resolve(name) === absPath ? sourceText : undefined);

  let emitted = "";
  host.writeFile = (name, data) => {
    if (name.endsWith(".d.ts")) emitted = data;
  };

  const program = ts.createProgram(
    [absPath],
    {
      target: ts.ScriptTarget.ES2022,
      module: ts.ModuleKind.ESNext,
      jsx: ts.JsxEmit.ReactJSX,
      declaration: true,
      emitDeclarationOnly: true,
      removeComments: true,
      skipLibCheck: true,
      noResolve: true,
    },
    host,
  );
  program.emit();
  return emitted.replace(/\r\n/g, "\n").trim();
}

export interface TscDifferentialReport {
  commitsAnalyzed: number;
  filesCompared: number;
  semanticCutoffs: number;
  interfaceCutoffs: number;
  interfaceChanges: number;
  falseCutoffs: number;
  falseCutoffDetails: Array<{ commit: string; filePath: string; verdict: string }>;
  totalHashMs: number;
}

/**
 * Differential soundness verification against real commits on `webviews/src/`:
 * whenever our hasher reports `semantic-cutoff` or `interface-cutoff`, independently emit
 * `.d.ts` via TypeScript's compiler for both `before` and `after` and assert they match!
 */
export function verifyAgainstTscHistory(repoRoot: string, commitCount: number): TscDifferentialReport {
  const log = Bun.spawnSync(
    ["git", "-C", repoRoot, "log", "-n", String(commitCount), "--no-merges", "--format=%H", "--", "webviews/src/"],
    { stdout: "pipe", stderr: "pipe" },
  );
  if (log.exitCode !== 0) {
    throw new Error(`git log failed: ${log.stderr.toString("utf8").trim()}`);
  }
  const commits = log.stdout.toString("utf8").split("\n").filter(Boolean);

  let filesCompared = 0;
  let semanticCutoffs = 0;
  let interfaceCutoffs = 0;
  let interfaceChanges = 0;
  let totalHashMs = 0;
  const falseCutoffDetails: Array<{ commit: string; filePath: string; verdict: string }> = [];

  for (const sha of commits) {
    const diff = Bun.spawnSync(
      [
        "git",
        "-C",
        repoRoot,
        "diff",
        "--no-renames",
        "--diff-filter=M",
        "--name-only",
        `${sha}^1`,
        sha,
        "--",
        "webviews/src/",
      ],
      { stdout: "pipe", stderr: "pipe" },
    );
    if (diff.exitCode !== 0) continue;
    const files = diff.stdout
      .toString("utf8")
      .split("\n")
      .map((l) => l.trim())
      .filter((l) => TS_JS_EXT_RE.test(l));

    for (const repoRel of files) {
      const beforeText = readGitBlob(repoRoot, `${sha}^1`, repoRel);
      const afterText = readGitBlob(repoRoot, sha, repoRel);
      if (beforeText === null || afterText === null) continue;

      filesCompared++;
      const cmp = compareModuleVersions(repoRel, beforeText, afterText);
      totalHashMs += cmp.before.parseMs + cmp.after.parseMs;

      if (cmp.verdict === "semantic-cutoff") {
        semanticCutoffs++;
      } else if (cmp.verdict === "interface-cutoff") {
        interfaceCutoffs++;
      } else if (cmp.verdict === "interface-changed") {
        interfaceChanges++;
      }

      if (cmp.verdict === "semantic-cutoff" || cmp.verdict === "interface-cutoff") {
        const dtsBefore = emitIsolatedDts(repoRel, beforeText);
        const dtsAfter = emitIsolatedDts(repoRel, afterText);
        if (dtsBefore !== dtsAfter) {
          falseCutoffDetails.push({ commit: sha.slice(0, 12), filePath: repoRel, verdict: cmp.verdict });
        }
      }
    }
  }

  return {
    commitsAnalyzed: commits.length,
    filesCompared,
    semanticCutoffs,
    interfaceCutoffs,
    interfaceChanges,
    falseCutoffs: falseCutoffDetails.length,
    falseCutoffDetails,
    totalHashMs: +totalHashMs.toFixed(2),
  };
}

function printHelp(): void {
  console.log(`webviews-interface-hash: Salsa-style early-cutoff AST semantic & public-interface hasher

Usage:
  bun scripts/webviews-interface-hash.ts [options]

Options:
  --base <ref>          Base git ref to compare against (default: origin/feat-cmux-next)
  --head <ref>          Head git ref (default: working tree)
  --files <a,b,...>     Explicit files to hash or compare
  --json                Emit structured JSON output
  --verify-tsc <N>      Differentially verify cutoffs against tsc .d.ts emission over last N commits
  -h, --help            Show this help message`);
}

function main(): number {
  const args = parseInterfaceHashArgs(process.argv.slice(2));
  if (args.help) {
    printHelp();
    return 0;
  }

  const webviewsRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
  const repoRoot = path.resolve(webviewsRoot, "..");

  if (args.verifyTsc !== null) {
    const report = verifyAgainstTscHistory(repoRoot, args.verifyTsc);
    if (args.json) {
      console.log(JSON.stringify(report, null, 2));
    } else {
      console.log(
        `Early-Cutoff Differential Proof (${report.commitsAnalyzed} commits, ${report.filesCompared} modified src files):`,
      );
      console.log(`  Semantic cutoffs (comment/fmt only):    ${report.semanticCutoffs}`);
      console.log(`  Interface cutoffs (impl body only):     ${report.interfaceCutoffs}`);
      console.log(`  Interface changes (public API changed): ${report.interfaceChanges}`);
      console.log(`  False cutoffs vs tsc .d.ts oracle:      ${report.falseCutoffs}`);
      console.log(`  Total AST hash time:                    ${report.totalHashMs} ms`);
    }
    return report.falseCutoffs > 0 ? 1 : 0;
  }

  const files = args.files ?? getChangedTsFiles(repoRoot, args.base, args.head);
  const comparisons: FileCutoffComparison[] = [];
  const singleHashes: ModuleHashes[] = [];

  for (const f of files) {
    const repoRel = f.startsWith("webviews/") ? f : `webviews/${f.replace(/^\.\//, "")}`;
    const beforeText = readGitBlob(repoRoot, args.base, repoRel);
    const afterText = args.head
      ? readGitBlob(repoRoot, args.head, repoRel)
      : (() => {
          try {
            return readFileSync(path.join(repoRoot, repoRel), "utf8");
          } catch {
            return null;
          }
        })();

    if (beforeText !== null && afterText !== null) {
      comparisons.push(compareModuleVersions(repoRel, beforeText, afterText));
    } else if (afterText !== null) {
      singleHashes.push(hashModuleSource(repoRel, afterText));
    }
  }

  if (args.json) {
    console.log(JSON.stringify({ base: args.base, head: args.head ?? "WORKTREE", comparisons, singleHashes }, null, 2));
    return 0;
  }

  for (const c of comparisons) {
    console.log(
      `${c.verdict.padEnd(18)} ${c.filePath} (iface=${c.after.interfaceHash.slice(0, 10)}, sem=${c.after.semanticHash.slice(0, 10)}) — ${c.reason}`,
    );
  }
  for (const h of singleHashes) {
    console.log(
      `${"new-file".padEnd(18)} ${h.filePath} (iface=${h.interfaceHash.slice(0, 10)}, sem=${h.semanticHash.slice(0, 10)}, exports=${h.exportedSymbols.length})`,
    );
  }
  return 0;
}

if (import.meta.main) {
  try {
    process.exitCode = main();
  } catch (err: unknown) {
    console.error(`webviews-interface-hash error: ${err instanceof Error ? err.message : String(err)}`);
    process.exitCode = 2;
  }
}
