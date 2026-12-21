import { describe, expect, test } from "bun:test";
import { fileKind, kindTotals, missingTests, orderByKind } from "../src/fileKinds";
import { basenameOf, createLanguageDetector, shebangLanguage } from "../src/diff-languages/detect";
import {
  applyLoadedViewed,
  beginViewedLoad,
  blobFingerprint,
  fileDiffFingerprint,
  patchFingerprint,
  recordViewedChange,
} from "../src/viewed-files";
import { patchHunks, readChangeSet } from "../src/agent-session/acpmux/changes/model";
import { agentText, HEAD_CHARS, readsAsAgent, TAIL_CHARS } from "../src/agent-session/acpmux/agentText";
import { cleanCommand, commandAction } from "../src/agent-session/acpmux/conversation/commandActions";

describe("wave 54: fileKinds parity & edge cases", () => {
  test("classifies edge-case paths including Unicode case expansion and trailing dots", () => {
    expect(fileKind("")).toBe("code");
    expect(fileKind("/")).toBe("code");
    expect(fileKind(".")).toBe("code");
    expect(fileKind("./.")).toBe("code");
    expect(fileKind("a/./b/.")).toBe("code");
    expect(fileKind("docs/./guide.txt/.")).toBe("docs");
    expect(fileKind("tests/helper.ts/")).toBe("tests");
    // Turkish İ expands from 1 UTF-16 code unit to 2 on toLowerCase(); extension must still parse.
    expect(fileKind("İ.md")).toBe("docs");
    expect(fileKind("İ.ts")).toBe("code");
    expect(fileKind(".snap")).toBe("generated");
    expect(fileKind("Resources/en/GENERATED.md")).toBe("docs");
    expect(fileKind("api.generated.md")).toBe("generated");
    expect(fileKind("Tests/Fixtures/data.ts")).toBe("mocks");
    expect(fileKind("bun.lock")).toBe("generated");
    expect(fileKind("LICENSE")).toBe("docs");
    expect(fileKind("changelog.ts")).toBe("code");
    expect(fileKind("src/foo.ts", new Set(["src/foo.ts"]))).toBe("generated");
  });

  test("orderByKind keeps identity when single-kind and stably orders mixed kinds", () => {
    const uniform = [{ p: "src/a.ts" }, { p: "src/b.ts" }];
    expect(orderByKind(uniform, (x) => x.p)).toBe(uniform);

    const mixed = [
      { p: "bun.lock", id: 1 },
      { p: "docs/a.md", id: 2 },
      { p: "src/a.test.ts", id: 3 },
      { p: "src/b.ts", id: 4 },
      { p: "src/a.ts", id: 5 },
      { p: "evals/q.json", id: 6 },
      { p: "mocks/m.ts", id: 7 },
    ];
    const ordered = orderByKind(mixed, (x) => x.p);
    expect(ordered.map((x) => x.id)).toEqual([4, 5, 3, 7, 2, 6, 1]);

    const totals = kindTotals([
      { path: "src/a.ts", additions: 10, deletions: 2 },
      { path: "src/b.ts", additions: 5, deletions: 1 },
      { path: "docs/readme.md", additions: 3 },
    ]);
    expect(totals).toEqual([
      { kind: "code", files: 2, additions: 15, deletions: 3 },
      { kind: "docs", files: 1, additions: 3, deletions: 0 },
    ]);
    expect(missingTests([{ path: "src/a.ts" }])).toBe(true);
    expect(missingTests([{ path: "src/a.ts" }, { path: "src/a.test.ts" }])).toBe(false);
  });
});

describe("wave 54: diff-languages/detect parity & edge cases", () => {
  test("basenameOf, shebangLanguage, and createLanguageDetector precedence", () => {
    expect(basenameOf("a/b/c.ts")).toBe("c.ts");
    expect(basenameOf("a\\b\\Cargo.lock ")).toBe("Cargo.lock");
    expect(basenameOf("plain.txt")).toBe("plain.txt");

    expect(shebangLanguage("#!/usr/bin/env -S python3.12")).toBe("python");
    expect(shebangLanguage("#!/bin/bash")).toBe("shellscript");
    expect(shebangLanguage("not a shebang")).toBeUndefined();
    expect(shebangLanguage(undefined)).toBeUndefined();

    const loadable = new Set([
      "typescript",
      "tsx",
      "rust",
      "python",
      "json",
      "jsonc",
      "dotenv",
      "docker",
      "make",
      "shellscript",
      "my-custom",
    ]);
    const detect = createLanguageDetector({
      isLoadable: (lang) => loadable.has(lang),
      extensionMap: {
        ts: "typescript",
        TS: "typescript",
        tsx: "tsx",
        rs: "rust",
        "component.ts": "typescript",
      },
      custom: [{ id: "my-custom", aliases: ["myalias"], extensions: [".myx"], filenames: ["MyCustomFile"] }],
      overrides: { filenames: { "special.rs": "text" }, extensions: { ".ovr": "myalias" } },
    });

    expect(detect({ path: "src/special.rs", parsedLanguage: "rust" })).toBe("text");
    expect(detect({ path: "src/a.ovr" })).toBe("my-custom");
    expect(detect({ path: "dir/MyCustomFile" })).toBe("my-custom");
    expect(detect({ path: "dir/a.myx" })).toBe("my-custom");
    expect(detect({ path: "src/a.ts", parsedLanguage: "typescript" })).toBe("typescript");
    expect(detect({ path: "src/UPPER.TS" })).toBe("typescript");
    expect(detect({ path: "config/.env.local" })).toBe("dotenv");
    expect(detect({ path: "Dockerfile.prod" })).toBe("docker");
    expect(detect({ path: "Containerfile.dev" })).toBe("docker");
    expect(detect({ path: "Makefile.in" })).toBe("make");
    expect(detect({ path: "tsconfig.base.json" })).toBe("jsonc");
    expect(detect({ path: ".eslintrc.json" })).toBe("jsonc");
    expect(detect({ path: ".bashrc.local" })).toBe("shellscript");
    expect(detect({ path: "scripts/run", firstLine: "#!/usr/bin/env python3" })).toBe("python");
    expect(detect({ path: "unknown_no_ext", firstLine: "hello" })).toBe("text");
  });
});

describe("wave 54: viewed-files streaming FNV-1a parity", () => {
  test("patchFingerprint, blobFingerprint, hunkStructureFingerprint, and applyLoadedViewed", () => {
    const withModes =
      "diff --git a/x.ts b/x.ts\nold mode 100644\nnew mode 100755\nindex 1111111..2222222 100755\n--- a/x.ts\n+++ b/x.ts\n@@ -1,2 +1,2 @@\n-old\n+new\n";
    const sameContentDifferentHeader =
      "diff --git a/x.ts b/x.ts\nindex 9999999..8888888 100644\n@@ -1,2 +1,2 @@\n-old\n+new\n";
    expect(patchFingerprint(withModes)).toBe(patchFingerprint(sameContentDifferentHeader));
    expect(patchFingerprint("@@ -1,1 +1,1 @@\n-a\n+b")).toHaveLength(8);

    // Metadata-only patch ignores volatile index line
    const metaA = "diff --git a/a.bin b/a.bin\nnew file mode 100644\nindex aaa..bbb\nBinary files differ\n";
    const metaB = "diff --git a/a.bin b/a.bin\nnew file mode 100644\nindex ccc..ddd\nBinary files differ\n";
    expect(patchFingerprint(metaA)).toBe(patchFingerprint(metaB));

    // blobFingerprint orders index line before mode lines even when mode appears earlier in header
    expect(blobFingerprint(withModes)).toMatch(/^blob:[0-9a-f]{8}$/);
    expect(blobFingerprint("@@ -1 +1 @@\n+a")).toBeUndefined();
    expect(blobFingerprint("diff --git a/a b/b\nrename from a\nrename to b\n")).toBeUndefined();

    const diffObj = {
      name: "a.ts",
      type: "change",
      hunks: [
        {
          deletionStart: 1,
          deletionCount: 1,
          additionStart: 1,
          additionCount: 1,
          hunkContent: [{ type: "change", lines: ["x", null, undefined, 42] }],
        },
      ],
    };
    expect(fileDiffFingerprint(diffObj)).toMatch(/^[0-9a-f]{8}$/);

    let session = beginViewedLoad("repo:scope");
    session = recordViewedChange(session, { kind: "set", entry: { path: "a.ts", fingerprint: "local-a" } });
    session = recordViewedChange(session, { kind: "clear", path: "b.ts" });
    const loaded = applyLoadedViewed(session, "repo:scope", [
      { path: "a.ts", fingerprint: "remote-a" },
      { path: "b.ts", fingerprint: "remote-b" },
      { path: "c.ts", fingerprint: "remote-c" },
    ])!;
    expect(loaded.viewedByPath.get("a.ts")?.fingerprint).toBe("local-a");
    expect(loaded.viewedByPath.has("b.ts")).toBe(false);
    expect(loaded.viewedByPath.get("c.ts")?.fingerprint).toBe("remote-c");
    expect(applyLoadedViewed(session, "other:scope", [])).toBeNull();
  });
});

describe("wave 54: changes/model patchHunks & readChangeSet parity", () => {
  test("handles CRLF, trimmed blank context, no-newline trailer, and omitted counts", () => {
    expect(patchHunks(undefined)).toEqual([]);
    expect(patchHunks("")).toEqual([]);
    expect(patchHunks("\n")).toEqual([]);

    const crlfPatch =
      "@@ -1,3 +1,3 @@\r\n" +
      " ctx1\r\n" +
      "\r\n" +
      "-old\r\n" +
      "+new\r\n" +
      "\\ No newline at end of file\r\n" +
      "@@ -10 +10 @@\r\n" +
      "-a\r\n" +
      "+b\r\n";
    const hunks = patchHunks(crlfPatch);
    expect(hunks).toHaveLength(2);
    expect(hunks[0]!.lines).toEqual([
      { type: "context", text: "ctx1", oldLine: 1, newLine: 1 },
      { type: "context", text: "", oldLine: 2, newLine: 2 },
      { type: "del", text: "old", oldLine: 3 },
      { type: "add", text: "new", newLine: 3 },
    ]);
    expect(hunks[1]!.lines).toEqual([
      { type: "del", text: "a", oldLine: 10 },
      { type: "add", text: "b", newLine: 10 },
    ]);

    const cs = readChangeSet(
      {
        root: "/repo",
        files: [null, { path: "" }, { path: "a.ts", status: "bogus", additions: 3, deletions: -2, binary: true }],
      },
      "uncommitted",
    )!;
    expect(cs.files).toHaveLength(1);
    expect(cs.files[0]).toMatchObject({ path: "a.ts", status: "modified", additions: 3, deletions: 0, binary: true });
  });
});

describe("wave 54: agentText YARR prefilter parity & edge cases", () => {
  test("detects all 9 signal types, Unicode whitespace, adjacent lines, and head/tail slicing", () => {
    expect(readsAsAgent("const x: number = 1;\nexport function foo() { return { a: 2 }; }")).toBe(false);
    expect(readsAsAgent("From now: we should ship")).toBe(false);
    expect(readsAsAgent("From the team: thanks")).toBe(false);

    const adjacent =
      "\nFrom Codex: done\nSent-by: host/s1\n\u00a0Trace-ID: tr_1\n\u3000## Handoff\n🤖 Generated with [Codex](https://openai.com)\nCo-Authored-By: Claude <c@a.com>\nAgent-ID: a1\nVerdict: ship\n[message 1 of 2] from Alice";
    const parsed = agentText(adjacent);
    expect(parsed.from).toBe("Codex");
    expect(parsed.signals).toEqual([
      "header",
      "sent-by",
      "trace",
      "handoff",
      "generated",
      "coauthor",
      "session",
      "receipt",
      "relayed",
    ]);

    // Signals in middle beyond HEAD_CHARS and before TAIL_CHARS are ignored; tail signal is found.
    const filler = "const line = 1;\n".repeat(Math.ceil((HEAD_CHARS + TAIL_CHARS) / 16) + 20);
    const big = `plain start\n${filler.slice(0, HEAD_CHARS + 50)}From IgnoredMiddle: nope\n${filler}Verdict: block\n`;
    const bigRes = agentText(big);
    expect(bigRes.signals).toEqual(["receipt"]);
    expect(bigRes.from).toBeUndefined();
  });
});

describe("wave 54: commandActions fast-path & equality parity", () => {
  test("preserves commandAction and cleanCommand semantics across pipelines, sed, loops, and flags", () => {
    expect(commandAction("git status --short")?.key).toBe("command.git.status");
    expect(commandAction("cat src/a.ts | head -20")?.files).toEqual(["src/a.ts"]);
    expect(commandAction("cat src/a.ts | sed -n '1,20p;s/foo/bar/g'")?.files).toEqual(["src/a.ts"]);
    expect(commandAction("cat src/a.ts | sed -n 's/foo/bar/w out.txt'")).toBeUndefined();
    expect(commandAction('git commit -m "feat: line 1\n\nbody line 2"')).toMatchObject({
      key: "command.git.commitMessage",
      values: { message: "feat: line 1" },
    });
    expect(commandAction("for i in 1 2 3; do git status; done")).toMatchObject({
      key: "command.git.status",
      loop: true,
    });
    expect(commandAction("cd /repo && sleep 2 && git status")).toMatchObject({
      key: "command.git.status",
      more: true,
    });
    expect(cleanCommand('cd /repo && python3 -c "import os\nprint(1)\n"')).toContain("…");
    expect(cleanCommand("echo a && echo b\necho c")).toBe("echo a && echo b…");
  });
});
