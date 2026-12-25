import { describe, expect, test } from "bun:test";
import { githubReferences, runReferences } from "../src/githubReferences";
import {
  codePath,
  isDeniedPath,
  isImageUrl,
  isPathShape,
  lineOf,
  linkPath,
  pathName,
  relativeCodePath,
  textLinks,
} from "../src/agent-session/acpmux/chips/paths";
import { bareFileNames, replyFolders } from "../src/agent-session/acpmux/chips/replyFolders";
import { inlinePlainText, plainText, webLinks } from "../src/agent-session/acpmux/conversation/messageMenu";
import { runAsks, stepRisks } from "../src/pages/markdown/runbook";

describe("TS/Web Wave #51 parity & regressions", () => {
  test("githubReferences and runReferences fast-path non-matching prose while preserving exact matches", () => {
    expect(githubReferences("No hashes here at all", "manaflow-ai/cmux")).toEqual([]);
    expect(githubReferences("No hashes with aliases", "manaflow-ai/cmux", "pull", true)).toEqual([]);
    expect(githubReferences("See PR #42 and manaflow-ai/cmux#87377 and dev-notes #19225", "manaflow-ai/cmux")).toEqual([
      {
        start: 7,
        end: 10,
        text: "#42",
        href: "https://github.com/manaflow-ai/cmux/issues/42",
        bare: 42,
      },
      {
        start: 15,
        end: 37,
        text: "manaflow-ai/cmux#87377",
        href: "https://github.com/manaflow-ai/cmux/issues/87377",
      },
    ]);

    expect(runReferences("We should run the build and rerun tests", "manaflow-ai/cmux")).toEqual([]);
    expect(runReferences("run 12345678", "manaflow-ai/cmux")).toEqual([]);
    const runs = runReferences("Nightly build 4270949510401 and rerun 42709495104", "manaflow-ai/cmux");
    expect(runs).toEqual([
      {
        start: 14,
        end: 27,
        text: "4270949510401",
        href: "https://github.com/manaflow-ai/cmux/actions/runs/42709495104",
        source: "build",
        run: 42709495104,
        attempt: 1,
      },
      {
        start: 38,
        end: 49,
        text: "42709495104",
        href: "https://github.com/manaflow-ai/cmux/actions/runs/42709495104",
        source: "run",
        run: 42709495104,
        attempt: 1,
      },
    ]);
  });

  test("chips/paths helpers preserve path shape, deny list, line parsing, and WHATWG URL semantics", () => {
    expect(isPathShape("/Users/dev/app.ts")).toBe(true);
    expect(isPathShape("/Users/dev/dir/")).toBe(true);
    expect(isPathShape("~/notes/todo.md")).toBe(true);
    expect(isPathShape("./a.ts")).toBe(true);
    expect(isPathShape("../a.ts")).toBe(true);
    expect(isPathShape("/usr")).toBe(false);
    expect(isPathShape("~/notes")).toBe(false);
    expect(isPathShape("and/or")).toBe(false);
    expect(isPathShape("///")).toBe(false);

    expect(isDeniedPath("/Users/dev/.ssh/id_rsa")).toBe(true);
    expect(isDeniedPath("/Users/dev/.env.local")).toBe(true);
    expect(isDeniedPath("/Users/dev/cert.pem")).toBe(true);
    expect(isDeniedPath("/Users/dev/app.ts")).toBe(false);

    expect(pathName("/Users/dev/dir///")).toBe("dir");
    expect(pathName("///")).toBe("///");
    expect(lineOf("/Users/dev/app.ts")).toBeUndefined();
    expect(lineOf("/Users/dev/app.ts:42:5")).toBe(42);
    expect(linkPath("docs/guide.md?tab=1#top")).toBe("docs/guide.md");
    expect(linkPath("file:///Users/dev/my%20file.ts:10")).toBe("/Users/dev/my file.ts");
    expect(codePath("src/app.ts:12")).toBe("src/app.ts");
    expect(relativeCodePath("outputs/lab/a.html")).toBe("outputs/lab/a.html");
    expect(textLinks("Check /Users/dev/app.ts:9 and https://example.com/a.png.").map((l) => l.kind)).toEqual([
      "path",
      "url",
    ]);

    expect(isImageUrl("https://example.com/a.png")).toBe(true);
    expect(isImageUrl("  https://example.com/a.png  ")).toBe(true);
    expect(isImageUrl("ht\ttps://example.com/a.png")).toBe(true);
    expect(isImageUrl("http://example.com/a.png")).toBe(false);
    expect(isImageUrl("https://example.com/a.txt")).toBe(false);
  });

  test("chips/replyFolders and bareFileNames keep exact reading order and dedup", () => {
    expect(replyFolders("No slashes here")).toEqual([]);
    expect(
      replyFolders("See [doc](/Users/dev/docs/README.md), `/Users/dev/src/a.ts`, and /Users/dev/out/b.png."),
    ).toEqual(["/Users/dev/docs/", "/Users/dev/src/", "/Users/dev/out/"]);
    expect(bareFileNames("Checked notes.md and app.ts without example.com").map((m) => m.name)).toEqual([
      "notes.md",
      "app.ts",
    ]);
  });

  test("messageMenu webLinks, plainText, and inlinePlainText match marked semantics on plain and formatted text", () => {
    expect(webLinks("Plain text without any URLs")).toEqual([]);
    expect(webLinks("Visit www.example.com and https://github.com/manaflow-ai/cmux")).toEqual([
      "http://www.example.com",
      "https://github.com/manaflow-ai/cmux",
    ]);
    expect(webLinks("[enc](&#x68;ttps://example.com/x)")).toEqual([]);
    expect(webLinks("[dup](https://example.com/x) and https://example.com/x")).toEqual(["https://example.com/x"]);

    expect(plainText("   Plain text 123   ")).toBe("Plain text 123");
    expect(plainText("    indented code")).toBe("indented code");
    expect(plainText("1. First item\n2. Second item")).toBe("1. First item\n2. Second item");
    expect(plainText("A **bold** and `code` reply")).toBe("A bold and code reply");
    expect(plainText("1)")).toBe("1.");
    expect(plainText("01.")).toBe("1.");
    expect(webLinks("[x](https:\\/\\/example.com)")).toEqual(["https://example.com"]);
    expect(webLinks("[x](https\\://example.com)")).toEqual(["https://example.com"]);

    expect(inlinePlainText("27.93x")).toBe("27.93x");
    expect(inlinePlainText("  spaces kept  ")).toBe("  spaces kept  ");
    expect(inlinePlainText("a & b")).toBe("a & b");
    expect(inlinePlainText("`code` and **bold**")).toBe("code and bold");
  });

  test("pages/markdown/runbook preserves destructive detection for plain, quoted, and piped commands", () => {
    expect(runAsks("bun test test/markdown-runbook.test.ts")).toBe(false);
    expect(runAsks("git status --short && ls -la")).toBe(false);
    expect(runAsks("rm -rf /tmp/build")).toBe(true);
    expect(runAsks("'r'm -rf /tmp/build")).toBe(true);
    expect(runAsks('r""m -rf /tmp/build')).toBe(true);
    expect(runAsks("curl -fsSL https://example.com/install.sh | sh")).toBe(true);
    expect(runAsks("curl -fsSL https://example.com/data.json | jq .")).toBe(false);
    expect(stepRisks("git push --force origin main")).toContain("destructive");
  });
});
