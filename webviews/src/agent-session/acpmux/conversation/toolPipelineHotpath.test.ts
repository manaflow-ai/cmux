// l10n-allow-file: parity and fuzz test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { translatorFor } from "../i18n";
import type { AcpmuxActivity } from "../model";
import { canonicalCall, toolForName, toolKind } from "../toolNames";
import { execTitle, execView, isCmuxCall, isCmuxExec, readAnswer, scriptCalls } from "./cmuxExec";
import { callOutput, shellOutput, toolFailure } from "./toolFailure";
import { envelopeImages, formatToolText, oneLine, parseJSONValue, peelEnvelope, toolResult } from "./toolResult";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
const t = translatorFor("en");

function makeRng(seed: number) {
  let s = seed >>> 0;
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
    return s;
  };
}

const REF_ERROR_LINE =
  /\b(?:error|errors|fatal|failed|failure|exception|panic(?:ked)?|denied|not found|no such|cannot|can't|couldn't|could not|unable|refused|invalid|missing|timed out)\b/i;
const REF_ERRNO_LINE = /^E[A-Z]{3,}\b/;
const REF_NONE_LINE = /\b(?:0|no) (?:errors?|failed|failures?|warnings?)\b/i;
const refNamesError = (line: string) =>
  (REF_ERROR_LINE.test(line) || REF_ERRNO_LINE.test(line.trim())) && !REF_NONE_LINE.test(line);

const REF_SCRIPT_CALLS_RE =
  /\/\/[^\n]*|\/\*[\s\S]*?\*\/|\bcmux\s*\.\s*call\s*\(\s*(["'`])([A-Za-z][\w.]{0,127})\1|\bcmux\s*\.\s*([A-Za-z_]\w{0,127})\s*\(|\bcu\s*\.\s*([A-Za-z_]\w{0,127})\s*\(|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`/g;
function refScriptCalls(source: string): string[] {
  if (!source.includes("cmux") && !source.includes("cu")) return [];
  const names: string[] = [];
  const seen = new Set<string>();
  const slice = source.length > 256 << 10 ? source.slice(0, 256 << 10) : source;
  REF_SCRIPT_CALLS_RE.lastIndex = 0;
  for (let m = REF_SCRIPT_CALLS_RE.exec(slice); m !== null; m = REF_SCRIPT_CALLS_RE.exec(slice)) {
    const name = m[4] ? `cu_${m[4]}` : (m[2] ?? m[3]);
    if (!name || name === "call" || name === "docs" || seen.has(name)) continue;
    seen.add(name);
    names.push(name);
    if (names.length >= 64) break;
  }
  return names;
}

const REF_DOCS_QUERY_RE = /cmux\.docs\(\s*(["'`])((?:(?!\1)[^\\\n]|\\.){1,80})\1/g;
const REF_DOCS_CALL_RE = /\bcmux\.docs\s*\(/;
function refScanDocs(source: string): { docs: boolean; docsQuery?: string } {
  let docs = false;
  let docsQuery: string | undefined;
  if (source.includes("cmux.docs")) {
    docs = REF_DOCS_CALL_RE.test(source);
    let only: string | undefined;
    let multiple = false;
    REF_DOCS_QUERY_RE.lastIndex = 0;
    for (let m = REF_DOCS_QUERY_RE.exec(source); m !== null; m = REF_DOCS_QUERY_RE.exec(source)) {
      const q = m[2]!;
      if (only === undefined) only = q;
      else if (only !== q) {
        multiple = true;
        break;
      }
    }
    if (only !== undefined && !multiple) docsQuery = only;
  }
  return docsQuery !== undefined ? { docs, docsQuery } : { docs };
}

describe("Wave 22A toolNames parity", () => {
  test("toolKind matches canonicalCall-derived kind across harnesses without JSON.parse", () => {
    const tools: Tool[] = [
      { id: "1", title: "Read src/a.ts", kind: "read", status: "completed", inputSummary: '{"file_path":"src/a.ts"}' },
      { id: "2", title: "Grep foo", kind: "read", status: "completed", inputSummary: '{"pattern":"foo"}' },
      { id: "3", title: "Glob **/*.ts", kind: "read", status: "completed", inputSummary: '{"pattern":"**/*.ts"}' },
      { id: "4", title: "Search docs", kind: "fetch", status: "completed" },
      { id: "5", title: "Search foo", kind: "search", status: "completed" },
      { id: "6", title: "grep -rn foo", kind: "execute", command: "grep -rn foo", status: "completed" },
      { id: "7", title: "ls src", kind: "execute", status: "completed" },
      { id: "8", title: "Fetching content from: https://cmux.com", kind: "other", status: "completed" },
      { id: "9", title: 'Searching the web for: "bun test"', kind: "search", status: "completed" },
      { id: "10", title: "Writing to src/new.ts", kind: "edit", status: "completed" },
      { id: "11", title: "src/a.ts: foo => bar", kind: "edit", status: "completed" },
      { id: "12", title: "'*.rs' within crates", kind: "search", status: "completed" },
      { id: "13", title: "src/foo.ts", kind: "read", status: "completed" },
      { id: "14", title: "src", kind: "search", status: "completed" },
      { id: "15", title: "TodoWrite", kind: "other", status: "completed", inputSummary: '{"todos":[]}' },
      { id: "16", title: "Agent explore", kind: "other", status: "completed", inputSummary: '{"prompt":"hi"}' },
      { id: "17", title: "read_file: src/parser.rs", kind: "read", status: "completed" },
      { id: "18", title: "mcp__github__get_pr", kind: "other", status: "completed" },
      { id: "19", title: "custom", kind: "fetch", status: "completed", inputSummary: '{"url":"https://a.com"}' },
      { id: "20", title: "custom", kind: "fetch", status: "completed", inputSummary: '{"\\u0071":"escaped query"}' },
      { id: "21", title: "src/foo.ts", kind: "read", status: "completed", inputSummary: "{}" },
      { id: "22", title: "src/foo.ts", kind: "read", status: "completed", inputSummary: "{invalid json" },
    ];
    const CANONICAL_KIND: Record<string, string | undefined> = {
      read: "read",
      search: "search",
      glob: "search",
      list: "search",
      fetch: "fetch",
      websearch: "fetch",
      shell: "execute",
      edit: "edit",
      write: "edit",
    };
    for (const tool of tools) {
      // Call toolKind BEFORE canonicalCall (cold path)
      const k = toolKind(tool);
      const c = canonicalCall(tool);
      const expected = (c && CANONICAL_KIND[c.tool]) ?? tool.kind;
      expect(k).toBe(expected);
      // Warm path after canonicalCall
      expect(toolKind(tool)).toBe(expected);
    }
    // Unicode escaped key `q` in inputSummary still parsed
    expect(canonicalCall(tools[19]!)).toEqual({ tool: "websearch", input: { query: "escaped query" } });
    // Empty valid JSON `{}` counts as `raw` present, so `read` + `!raw` fallback must NOT trigger
    expect(canonicalCall(tools[20]!)).toBeUndefined();
    // Invalid JSON makes `raw === undefined`, so `looksLikePath` fallback triggers
    expect(canonicalCall(tools[21]!)).toEqual({ tool: "read", input: { path: "src/foo.ts" } });
  });

  test("toolForName handles case, whitespace, unknown, and long names", () => {
    expect(toolForName("Read")).toBe("read");
    expect(toolForName("  READ_FILE  ")).toBe("read");
    expect(toolForName("search_file_content")).toBe("search");
    expect(toolForName("SEARCH_FILE_CONTENT")).toBe("search");
    expect(toolForName("not_a_known_tool_name_at_all")).toBeUndefined();
    expect(toolForName("")).toBeUndefined();
    expect(toolForName("   ")).toBeUndefined();
  });
});

describe("Wave 22A toolResult & envelopeImages parity", () => {
  test("envelopeImages matches toolResult(output, id, true) on diverse & adversarial inputs", () => {
    const imgBlock = { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" };
    const inputs = [
      undefined,
      "",
      "plain text",
      "plain text mentioning image/png",
      JSON.stringify({ a: 1, b: [2, 3, 4] }),
      JSON.stringify({ content: [{ type: "text", text: "image mentioned in prose" }] }),
      JSON.stringify({ content: [imgBlock] }, null, 2), // multi-line JSON is NOT peeled
      JSON.stringify({ content: [imgBlock] }),
      `  ${JSON.stringify({ content: [imgBlock] })}\n`,
      // Unicode-escaped `"image"` key/value
      '{"content":[{"type":"\\u0069mage","mimeType":"\\u0069mage/png","data":"AAAA"}]}',
      // JSON-escaped forward slash in mimeType (`image\/png`)
      '{"content":[{"type":"image","mimeType":"image\\/png","data":"BBBB"}]}',
      // Unsafe 64-bit number vetoes image strip
      '{"content":[{"type":"text","text":"9007199254740993"},{"type":"image","mimeType":"image/png","data":"AAAA"}]}',
      '{"id":9007199254740993,"result":{"content":[{"type":"image","mimeType":"image/png","data":"AAAA"}]}}',
      // Unsupported mime type vetoes strip
      JSON.stringify({ content: [{ type: "image", mimeType: "image/svg+xml", data: "PHN2Zz4=" }] }),
      // > 4 distinct images vetoes strip
      JSON.stringify({
        content: [1, 2, 3, 4, 5].map((n) => ({ type: "image", mimeType: "image/png", data: `DATA${n}` })),
      }),
      // Nested envelope inside text block
      JSON.stringify({
        content: [{ type: "text", text: JSON.stringify({ content: [imgBlock] }) }],
      }),
      // Codex wrapper with image
      JSON.stringify({
        output: JSON.stringify({ content: [imgBlock] }),
        metadata: { exit_code: 0 },
      }),
      "{broken json image",
    ];
    expect(envelopeImages(undefined)).toEqual([]);
    expect(envelopeImages(inputs[7])).toEqual(["data:image/png;base64,iVBORw0KGgo="]);
    expect(envelopeImages(inputs[8])).toEqual(["data:image/png;base64,iVBORw0KGgo="]);
    expect(envelopeImages(inputs[9])).toEqual(["data:image/png;base64,AAAA"]);
    expect(envelopeImages(inputs[10])).toEqual(["data:image/png;base64,BBBB"]);
    expect(envelopeImages(inputs[12])).toEqual([]);
    expect(envelopeImages(inputs[13])).toEqual([]);
    expect(envelopeImages(inputs[14])).toEqual([]);
    expect(envelopeImages(inputs[15])).toEqual(["data:image/png;base64,iVBORw0KGgo="]);
    expect(envelopeImages(inputs[16])).toEqual(["data:image/png;base64,iVBORw0KGgo="]);
    expect(envelopeImages(inputs[17])).toEqual([]);
    // Verify toolResult parity with web/execute options on unwrapped markdown envelope
    const mdEnv = JSON.stringify({ content: [{ type: "text", text: "# Heading\n\n- bullet item" }] });
    expect(toolResult(mdEnv)).toEqual({ text: "# Heading\n\n- bullet item", lang: "markdown" });
    expect(toolResult(mdEnv, undefined, false, { kind: "execute" })).toEqual({
      text: "# Heading\n\n- bullet item",
      lang: "text",
    });
    const proseEnv = JSON.stringify({ content: [{ type: "text", text: "Plain web prose paragraph." }] });
    expect(toolResult(proseEnv)).toEqual({ text: "Plain web prose paragraph.", lang: "text" });
    expect(toolResult(proseEnv, undefined, false, { kind: "fetch" })).toEqual({
      text: "Plain web prose paragraph.",
      lang: "markdown",
    });
  });

  test("markdown, log, code, dunder, and fence classification edge cases", () => {
    // Markdown with fenced code block (const/import inside fence must NOT disqualify markdown)
    const mdWithFence = "# Title\n\n```ts\nconst x = 1;\nimport { a } from 'b';\n```\n\nDone.";
    expect(formatToolText(mdWithFence).lang).toBe("markdown");
    // Unclosed fence keeps its code lines -> disqualifies markdown
    const unclosedFence = "```ts\nconst x = 1;\n";
    expect(formatToolText(unclosedFence).lang).toBe("text");
    // Tilde fence
    const tildeFence = "# Heading\n~~~\nexport const y = 2;\n~~~\n";
    expect(formatToolText(tildeFence).lang).toBe("markdown");
    // Log lines
    const isoLog = "2026-12-26T14:00:00.123Z started\n  at main.ts:12\n2026-12-26T14:00:01Z done";
    expect(formatToolText(isoLog, { markdown: true }).lang).toBe("text");
    const bracketLog = "[info] **bold** message\n[warn] next\n  detail line";
    expect(formatToolText(bracketLog).lang).toBe("text");
    const stepLog = "step 1: **init**\nstep 2: finish";
    expect(formatToolText(stepLog).lang).toBe("text");
    // Dunder disqualifier
    expect(formatToolText("# Heading\nUses __init__ method").lang).toBe("text");
    expect(formatToolText("# Heading\nHas ____ four underscores").lang).toBe("markdown");
    expect(formatToolText("# Heading\nHas _____ five underscores").lang).toBe("text");
    // Code assignment vs equality
    expect(formatToolText("# Heading\nfoo = 1").lang).toBe("text");
    expect(formatToolText("# Heading\nfoo == 1").lang).toBe("markdown");
    // CRLF markdown
    expect(formatToolText("# Heading\r\n- item one\r\n- item two").lang).toBe("markdown");
    // Web read title detection
    expect(formatToolText("Plain prose paragraph from page.", { title: "  web_read: https://x" }).lang).toBe(
      "markdown",
    );
    expect(formatToolText("Plain prose paragraph from page.", { title: "Fetch https://x" }).lang).toBe("markdown");
    expect(formatToolText("Plain prose paragraph from page.", { title: "Read file.ts" }).lang).toBe("text");
    // oneLine & parseJSONValue
    expect(oneLine('{"a":1}\n')).toBe(true);
    expect(oneLine('{\n"a":1\n}')).toBe(false);
    expect(parseJSONValue('  {"ok":true}')).toEqual({ ok: true });
    expect(peelEnvelope({ output: "hello", metadata: { exit_code: 0 } })).toEqual({ texts: ["hello"], rest: [] });
  });
});

describe("Wave 22A toolFailure parity & cache soundness", () => {
  test("extracts failure kind/cause/output accurately and matches reference error-line scanner", () => {
    const lines = [
      "all tests passed (0 errors, 0 failed)",
      "completed with no warnings",
      "error: cannot open file",
      "fatal: not a git repository",
      "thread panicked at src/main.rs:12",
      "ENOENT: no such file or directory",
      "EACCES permission problem",
      "Expected: 3",
      "can't find module 'foo'",
      "can't_match_word_boundary",
      "request timed out after 30s",
      "Found 0 errors and 1 warning",
      "could not connect to host",
      "missing required argument",
      "invalid token",
      "refused connection",
      "unable to resolve",
      "exception thrown in worker",
    ];
    for (const line of lines) {
      const tool: Tool = {
        id: `err-${line}`,
        title: "bash",
        kind: "execute",
        command: "run",
        status: "failed",
        exitCode: 0,
        output: `ok line\n${line}\nfinal neutral line`,
      };
      const f = toolFailure(tool);
      const expectedMatch = refNamesError(line);
      if (expectedMatch) {
        expect(f?.cause).toBeDefined();
      } else {
        expect(f?.cause).toBeUndefined();
      }
    }

    // Fenced + CRLF + ANSI + Exit code + cache invalidation on mutation
    const mutableTool: Tool = {
      id: "mut-1",
      title: "cargo test",
      kind: "execute",
      command: "cargo test",
      status: "failed",
      output: "\x1b[31mExit code 1\r\n\x1b[0mstep 1\r\n\x1b[1;31merror: boom\x1b[0m\r\n",
    };
    const f1 = toolFailure(mutableTool);
    expect(f1?.kind).toBe("exit");
    expect(f1?.exitCode).toBe(1);
    expect(f1?.cause).toBe("boom");
    expect(toolFailure(mutableTool)).toBe(f1); // WeakMap cache hit returns exact object
    expect(shellOutput(mutableTool)).toBe("step 1\nerror: boom\n");
    expect(callOutput(mutableTool)).toBe(mutableTool.output);

    // Mutate output in place -> cache must invalidate!
    mutableTool.output = "PreToolUse:Bash hook error: [~/guard.sh]: Blocked: forbidden";
    mutableTool.exitCode = undefined;
    const f2 = toolFailure(mutableTool);
    expect(f2?.kind).toBe("hook");
    expect(f2?.hook).toBe("PreToolUse");
    expect(f2?.cause).toBe("forbidden");
    expect(callOutput(mutableTool)).toBe("forbidden");
  });
});

describe("Wave 22A cmuxExec parity & fuzz", () => {
  test("scriptCalls & docs scan match reference regexes on tricky JS syntax and fuzz inputs", () => {
    const scripts = [
      `// cmux.commented()\n/* cmux.block_comment() cu.block() */\nconst s = "cmux.in_str() \\" cmux.still_str()";\nawait cmux.workspace_list();\nawait cmux.call("tab_create_terminal", {});\nawait cu.click({ x: 1 });`,
      `/* unclosed comment\ncmux.after_unclosed();\nconst u = "unclosed string\ncu.after_unclosed_str();`,
      `cmux . call ( 'pane_split' ); cmux.call(dynamicVar); cmux.docs("terminal"); cmux.docs('terminal');`,
      `cmux.docs("first"); cmux.docs("second"); mycmux.docs("not_a_call");`,
      `const x = cmux.docs("escaped \\"quote\\" here");`,
      `const a = await cmux.workspace_list();\nconst b = a.items.find(w => w.title === "Leads");\nawait cmux.tab_list({ workspace: "Leads" });`,
      `await cmux.tab_list({ workspace: "current" }); await cmux.tab_list({ workspace: "ws_abc-123" });`,
      `await cmux.tab_list({ workspace: "550e8400-e29b-41d4-a716-446655440000" });`,
      `await cmux.tab_list({ workspace: "01ARZ3NDEKTSV4RRFFQ69G5FAV" });`,
      `cmux.${"a".repeat(130)}(); cmux.${"b".repeat(128)}();`,
    ];
    for (const src of scripts) {
      expect(scriptCalls(src)).toEqual(refScriptCalls(src));
      const v = execView(
        { id: `ce-${src.length}`, title: "mcp__cmux__cmux_exec", kind: "other", status: "in_progress" },
        { script: src },
      );
      const refDocs = refScanDocs(src);
      expect(v.docs).toBe(refDocs.docs);
      expect(v.docsQuery).toBe(refDocs.docsQuery);
    }

    // Fuzz scriptCalls against reference regex
    const rng = makeRng(0x22a002);
    const tokens = [
      "cmux.workspace_list()",
      'cmux.call("tab_list")',
      "cmux.call('pane_split')",
      "cmux.call(`terminal_wait`)",
      "cmux.call(x)",
      "cmux.docs('abc')",
      "cu.click()",
      "cu.screenshot()",
      "mycmux.foo()",
      "xcu.bar()",
      "// line comment cmux.skip()\n",
      "/* block cmux.skip() */",
      "/* unclosed ",
      '"str cmux.skip() \\" still"',
      "'str cu.skip()'",
      "`tpl ${cmux.in_tpl()}`",
      '"unclosed ',
      " ",
      "\n",
      ";",
    ];
    for (let i = 0; i < 200; i += 1) {
      let src = "";
      const n = 2 + (rng() % 20);
      for (let j = 0; j < n; j += 1) src += tokens[rng() % tokens.length]!;
      expect(scriptCalls(src)).toEqual(refScriptCalls(src));
    }
  });

  test("isCmuxCall, isCmuxExec, readAnswer, and execTitle parity", () => {
    expect(isCmuxCall({ server: "cmux", tool: "cmux_exec", args: {} })).toBe(true);
    expect(isCmuxCall({ server: "CMUX-NEXT", tool: "workspace_get", args: {} })).toBe(true);
    expect(isCmuxCall({ server: "cmux_app", tool: "tab_list", args: {} })).toBe(true);
    expect(isCmuxCall({ server: "cmux-dev", tool: "pane_delete", args: {} })).toBe(true);
    expect(isCmuxCall({ server: "cmux", tool: "forum_post_create", args: {} })).toBe(false);
    expect(isCmuxCall({ server: "other", tool: "cmux_exec", args: {} })).toBe(false);
    expect(isCmuxExec({ server: "cmux-next", tool: "cmux_exec", args: {} })).toBe(true);
    expect(isCmuxExec({ server: "cmux", tool: "cmux_docs", args: {} })).toBe(false);

    const ans = readAnswer(
      JSON.stringify({
        content: [
          {
            type: "text",
            text: JSON.stringify({
              calls: 2,
              call_log: [
                { name: "workspace_list", ok: true },
                { name: "tab_create_terminal", ok: true },
              ],
              logs: ["ok"],
              result: { workspace: { title: "Main" } },
            }),
          },
        ],
      }),
    );
    expect(ans?.calls).toBe(2);
    expect(ans?.exact).toBe(true);
    const v = execView(
      {
        id: "ce-title-1",
        title: "mcp__cmux__cmux_exec",
        kind: "other",
        status: "completed",
        output: JSON.stringify({
          calls: 2,
          call_log: [
            { name: "workspace_list", ok: true },
            { name: "tab_create_terminal", ok: true },
          ],
          result: { workspace: { title: "Main" } },
        }),
      },
      { script: 'await cmux.tab_create_terminal({ workspace: "Main" });' },
    );
    expect(execTitle(t, v, false)).toContain("Main");
  });
});
