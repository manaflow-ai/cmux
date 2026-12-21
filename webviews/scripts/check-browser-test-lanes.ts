import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import { changedWebviewsFiles } from "./changed-files-scope.mjs";
import { checkFrameReadsSource } from "./check-frame-reads";
import {
  isStringLiteral,
  parseOxcRaw,
  runOxcWorkers,
  stringLikeText,
  walkOxc,
  type IndexedItem,
  type OxcNode,
  type ParsedOxcFile,
} from "./oxcAst";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const helper = path.join(root, "test/support/requireBrowserLane");
const browserModule = /^(?:@playwright\/test|playwright(?:-core|-chromium|-webkit|-firefox)?)(?:\/|$)/;
const ASCII_CHAR_ESCAPE =
  /\\(?:u(?:00[0-7][0-9a-fA-F]|\{0*[0-7]?[0-9a-fA-F]\})|x[0-7][0-9a-fA-F]|0?[1-7][0-7]|1[0-7][0-7]|\r?\n)/;

function isNonExecutableStatement(stmt: OxcNode): boolean {
  if (
    stmt.type === "ImportDeclaration" ||
    stmt.type === "TSTypeAliasDeclaration" ||
    stmt.type === "TSInterfaceDeclaration"
  ) {
    return true;
  }
  if (stmt.type === "ExportNamedDeclaration") {
    const decl = stmt.declaration as OxcNode | null | undefined;
    if (decl && (decl.type === "TSTypeAliasDeclaration" || decl.type === "TSInterfaceDeclaration")) {
      return true;
    }
  }
  if (
    stmt.type === "ExportDefaultDeclaration" &&
    (stmt.declaration as OxcNode | null | undefined)?.type === "TSInterfaceDeclaration"
  ) {
    return true;
  }
  return false;
}

/** Parse imports without loading any test module (including its module-level engine probes). */
export function checkBrowserLaneSource(file: string, text: string, onParsed?: (ast: ParsedOxcFile) => void): string[] {
  const hasEscape = ASCII_CHAR_ESCAPE.test(text);
  if (!text.includes("playwright") && !hasEscape) return [];
  const parsed = parseOxcRaw(file, text);
  const mod = parsed.module;

  // Fast Rust-side module metadata check: avoids deserializing `parsed.program` whenever static
  // imports/exports and dynamic imports already prove no browser module is imported (and `require`
  // cannot appear).
  let importsBrowser = false;
  for (const imp of mod.staticImports) {
    if (browserModule.test(imp.moduleRequest.value)) {
      importsBrowser = true;
      break;
    }
  }
  if (!importsBrowser) {
    for (const exp of mod.staticExports) {
      for (const entry of exp.entries) {
        if (entry.moduleRequest && browserModule.test(entry.moduleRequest.value)) {
          importsBrowser = true;
          break;
        }
      }
      if (importsBrowser) break;
    }
  }
  const needsProgramForBrowserCheck =
    !importsBrowser &&
    (mod.dynamicImports.length > 0 ||
      text.includes("require") ||
      /\bexport\s+(?:type\s+)?\{\s*\}\s*from\b/.test(text) ||
      hasEscape);
  if (!importsBrowser && !needsProgramForBrowserCheck) return [];

  const program = parsed.program;
  if (onParsed) onParsed({ program, source: text });
  if (!importsBrowser) {
    walkOxc(program as unknown as OxcNode, (node) => {
      let specifier: OxcNode | null | undefined;
      if (
        node.type === "ImportDeclaration" ||
        node.type === "ExportNamedDeclaration" ||
        node.type === "ExportAllDeclaration" ||
        node.type === "ImportExpression"
      ) {
        specifier = node.source as OxcNode | null | undefined;
      } else if (
        node.type === "CallExpression" &&
        (node.callee as OxcNode | undefined)?.type === "Identifier" &&
        (node.callee as OxcNode).name === "require"
      ) {
        specifier = (node.arguments as OxcNode[])[0];
      } else if (node.type === "TSExternalModuleReference") {
        specifier = node.expression as OxcNode | undefined;
      }
      const specText = stringLikeText(specifier);
      if (specText !== undefined && browserModule.test(specText)) {
        importsBrowser = true;
        return false;
      }
    });
    if (!importsBrowser) return [];
  }

  let guardBinding: string | undefined;
  const body = program.body as unknown as OxcNode[];
  for (const statement of body) {
    if (statement.type !== "ImportDeclaration" || !isStringLiteral(statement.source as OxcNode | undefined)) continue;
    const modText = (statement.source as OxcNode).value as string;
    const resolved = path.resolve(path.dirname(file), modText).replace(/\.[cm]?[jt]s$/, "");
    if (resolved !== helper || statement.importKind === "type") continue;
    const specifiers = (statement.specifiers as OxcNode[] | undefined) ?? [];
    for (const binding of specifiers) {
      if (binding.type !== "ImportSpecifier" || binding.importKind === "type") continue;
      const imported = binding.imported as OxcNode;
      const importedName = imported.type === "Identifier" ? (imported.name as string) : (imported.value as string);
      if (importedName === "requireBrowserLane") {
        guardBinding = (binding.local as OxcNode).name as string;
      }
    }
  }

  const executable = body.filter((statement) => !isNonExecutableStatement(statement));
  const statement = executable[0];
  const expr = statement?.type === "ExpressionStatement" ? (statement.expression as OxcNode) : undefined;
  const call = expr?.type === "AwaitExpression" ? (expr.argument as OxcNode) : undefined;
  if (
    guardBinding &&
    executable.length === 1 &&
    call &&
    call.type === "CallExpression" &&
    (call.callee as OxcNode).type === "Identifier" &&
    (call.callee as OxcNode).name === guardBinding &&
    (call.arguments as OxcNode[]).length === 2
  ) {
    const [name, register] = call.arguments as OxcNode[];
    // A literal name and an inline callback cannot run setup while evaluating the arguments.
    if (
      stringLikeText(name) !== undefined &&
      (register!.type === "ArrowFunctionExpression" || register!.type === "FunctionExpression") &&
      (register!.params as OxcNode[]).length === 0 &&
      (register!.body as OxcNode).type === "BlockStatement"
    ) {
      return [];
    }
  }
  return [
    `${path.relative(root, file)}: browser imports require one top-level await requireBrowserLane("name", async () => { ... }); put all setup, probes, hooks and tests inside it`,
  ];
}

/**
 * A test that starts a Vite dev server warms it (test/support/warmDevServer.ts) before a browser
 * loads a page: Vite transforms each module on its first request, and a cold first load ran past
 * the 30 s navigation timeout on a busy CI runner (#20697, #20681).
 */
export function checkDevServerWarmSource(file: string, text: string): string[] {
  const inProcess = /\bawait\s+vite\.listen\(\)/.test(text);
  const spawned = text.includes("node_modules/.bin/vp") && /\[\s*"dev",/.test(text);
  if (!inProcess && !spawned) return [];
  // A server no browser loads (dev-server-stop: starting and stopping it) has nothing to warm.
  if (!/from "playwright"/.test(text)) return [];
  if (/\bwarm(?:Vite|Dev)Server\(|\bwarmGalleryFrame\(/.test(text)) return [];
  return [
    `${path.relative(root, file)}: starts a Vite dev server without warming it; call ${inProcess ? "warmViteServer(vite, page)" : "warmDevServer(base, page)"} from ./support/warmDevServer (or warmGalleryFrame from ./support/galleryFrame) once it listens`,
  ];
}

/**
 * Browser tests that still open a frame for every entry, each with why; remove a line when its test
 * moves to galleryFrame. Narrowed in batches by area; the files other lanes' open PRs change wait
 * for those PRs.
 */
export const EVERY_ENTRY_PENDING = new Map<string, string>([]);

/**
 * A browser test opens a gallery frame for its own entry alone (test/support/galleryFrame.ts):
 * `/gallery/frame.html` without `entryPath` loads every gallery entry first, about 2,300 modules a
 * test file, and timed tests out on a busy CI runner (#23080). A test that needs the whole registry
 * says why in a `// gallery-frame-every-entry: <reason>` comment.
 */
export function checkGalleryFrameSource(file: string, text: string): string[] {
  const name = path.relative(root, file);
  const pending = EVERY_ENTRY_PENDING.has(name);
  if (!/^import\b[^;]*\bfrom "playwright";/m.test(text))
    return pending ? [`${name}: opens no browser now; remove it from EVERY_ENTRY_PENDING`] : [];
  if (/^\s*\/\/ gallery-frame-every-entry: \S/m.test(text))
    return pending ? [`${name}: says why it opens every entry; remove it from EVERY_ENTRY_PENDING`] : [];
  const errors = text
    .split("\n")
    .flatMap((line, index) =>
      /frame\.html/.test(line) && !/entryPath/.test(line)
        ? [
            `${name}:${index + 1}: opens a gallery frame without entryPath, so it loads every gallery entry; use galleryFrame(entry, params) and warmGalleryFrame(vite, entry) from ./support/galleryFrame, or say why it needs them all in a "// gallery-frame-every-entry: <reason>" comment`,
          ]
        : [],
    );
  if (!pending) return errors;
  return errors.length ? [] : [`${name}: opens its frames narrowed now; remove it from EVERY_ENTRY_PENDING`];
}

const WORKER_TAG = "check-browser-test-lanes";
const GLOBAL_INPUTS = [
  "webviews/scripts/check-browser-test-lanes.ts",
  "webviews/scripts/check-frame-reads.ts",
  "webviews/scripts/oxcAst.ts",
  "webviews/package.json",
  "webviews/bun.lock",
];

function isBrowserLaneTarget(relFromWebviews: string): boolean {
  const parts = relFromWebviews.split("/");
  if (parts[0] !== "test" && parts[0] !== "src") return false;
  const name = parts.at(-1) ?? "";
  return /[._](?:test|spec)\.[cm]?[jt]sx?$/.test(name);
}

/** Under `CMUX_WEB_LINT_CHANGED_FILES`, return only changed test/spec files under `test/` or `src/`, or null for a full scan. */
export function changedBrowserLaneFiles(listPath: string | undefined): string[] | null {
  const changed = changedWebviewsFiles(listPath, GLOBAL_INPUTS);
  if (changed === null) return null;
  return changed.filter(isBrowserLaneTarget).map((rel) => path.join(root, rel));
}

function scanBrowserLanesBatch(batch: readonly IndexedItem<string>[]): Array<[number, string[]]> {
  const out: Array<[number, string[]]> = [];
  for (const { index, item: file } of batch) {
    const text = readFileSync(file, "utf8");
    let sharedAst: ParsedOxcFile | undefined;
    const fileErrors = [
      ...checkBrowserLaneSource(file, text, (ast) => {
        sharedAst = ast;
      }),
      ...checkDevServerWarmSource(file, text),
      ...checkGalleryFrameSource(file, text),
      ...checkFrameReadsSource(file, text, sharedAst),
    ];
    if (fileErrors.length) out.push([index, fileErrors]);
  }
  return out;
}

if (
  !isMainThread &&
  parentPort &&
  workerData &&
  typeof workerData === "object" &&
  (workerData as { __oxcWorker?: string }).__oxcWorker === WORKER_TAG
) {
  const { items } = workerData as { items: IndexedItem<string>[] };
  parentPort.postMessage(scanBrowserLanesBatch(items));
} else if (import.meta.main) {
  const scopedFiles = changedBrowserLaneFiles(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  const files: string[] = [];
  if (scopedFiles !== null) {
    files.push(...scopedFiles);
  } else {
    function collect(directory: string) {
      for (const entry of readdirSync(directory, { withFileTypes: true })) {
        const file = path.join(directory, entry.name);
        if (entry.isDirectory()) collect(file);
        else if (/[._](?:test|spec)\.[cm]?[jt]sx?$/.test(entry.name)) {
          files.push(file);
        }
      }
    }
    collect(path.join(root, "test"));
    collect(path.join(root, "src"));
  }
  const indexedErrors =
    files.length === 0
      ? []
      : await runOxcWorkers({
          scriptUrl: import.meta.url,
          tag: WORKER_TAG,
          items: files,
          runInline: scanBrowserLanesBatch,
          merge: (parts) => parts.flat().sort((a, b) => a[0] - b[0]),
        });
  const errors: string[] = indexedErrors.flatMap(([, errs]) => errs);
  for (const name of EVERY_ENTRY_PENDING.keys())
    if (!existsSync(path.join(root, name))) errors.push(`${name}: is gone; remove it from EVERY_ENTRY_PENDING`);
  for (const error of errors) console.error(error);
  if (errors.length) process.exitCode = 1;
  else if (scopedFiles !== null) console.log(`Browser test lane imports checked (scoped: ${files.length} file(s)).`);
  else console.log("Browser test lane imports checked.");
}
