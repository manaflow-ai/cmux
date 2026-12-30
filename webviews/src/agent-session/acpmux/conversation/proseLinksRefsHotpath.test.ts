import { describe, expect, test } from "bun:test";
import {
  codePath,
  foreignFileId,
  foreignFileIds,
  isDeniedPath,
  isImagePath,
  isPathShape,
  isTemplatePath,
  lineOf,
  linkPath,
  relativeCodePath,
  textLinks,
  type TextLink,
} from "../chips/paths";
import { bareFileNames, isBareFileName, replyFolders } from "../chips/replyFolders";
import {
  commitReferences,
  forgetRepositories,
  githubReferences,
  mentionedRepository,
  rememberRepositories,
  runReferences,
  type CommitReference,
  type GithubReference,
  type RunReference,
} from "../../../githubReferences";
import {
  conversationHrefId,
  createHelperLinkIndex,
  helperCodeTarget,
  helperLinksKey,
  helperReferences,
  isHelperIdText,
  type HelperLinkIndex,
  type HelperLinkTarget,
  type HelperReference,
} from "./helperLinks";
import { proseIds } from "./proseIds";
import { scanProseFlags } from "./proseScan";
import { cmuxLinkTarget, type CmuxLinkTarget } from "./cmuxLinks";

// ============================================================================
// Reference regex oracles (exact pre-Wave-20A semantics) for equivalence + fuzz
// ============================================================================

const REF_TEXT_LINK =
  /(?<![\w/.:~@+-])(?:(file:\/\/(?:localhost)?\/[^\s<>()"'`]+)|((?:~|\.{1,2})?\/(?:[\w.@+-]+\/)+(?:[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}(?::\d+(?::\d+)?)?(?![\w/])|(?![\w@+-]|\.\w)))|(https?:\/\/[A-Za-z0-9][^\s<>()"'`]*)|(\.?[\w@+-]+\/(?:[\w.@+-]+\/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}:\d+(?::\d+)?(?![\w/])))/g;
const REF_TRAILING_PUNCT = /[.,;:!?*_]+$/;
const REF_HTTP_HOST = /^https?:\/\/[^/?#]*[A-Za-z0-9]/;
const REF_STRIP_LINE = /:\d+(?::\d+)?$/;
const REF_LINE_SUFFIX = /:(\d+)(?::\d+)?$/;
const REF_FOREIGN_FILE = /(?<![\w/])(?:libfile_[A-Za-z0-9]{8,}|(?:sediment|file-service):\/\/[\w.-]*[\w-])/g;
const REF_COMPILER_CODE = /^\.?[\w@+-]+\/(?:[\w.@+-]+\/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}:\d+(?::\d+)?$/;
const REF_ABS_CODE = /^(?:~|\.{1,2})?\/[^\t\n`'"<>|*?$;&(){}[\]]+$/;
const REF_REL_CODE = /^\.?[\w@+-]+\/(?:[\w.@+-]+\/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}$/;
const REF_FILE_URL = /^file:\/\//i;
const REF_SCHEME = /^[A-Za-z][A-Za-z0-9+.-]*:/;
const REF_TEMPLATE = /\$\{|\{\{|[<>*]/;
const REF_IMAGE = /\.(?:png|jpe?g|gif|webp)$/i;
const REF_DENIED_FOLDER = /\/(?:\.ssh|\.gnupg|Library\/Keychains|\.aws|\.config\/gh)(?:\/|$)/;

function refStripLine(p: string): string {
  return p.includes(":") ? p.replace(REF_STRIP_LINE, "") : p;
}
function refLineOf(v: string): number | undefined {
  const m = REF_LINE_SUFFIX.exec(v);
  const line = m && Number(m[1]);
  return line && line > 0 && line <= 10_000_000 ? line : undefined;
}
function refSafeDecode(t: string): string {
  if (!t.includes("%")) return t;
  try {
    return decodeURIComponent(t);
  } catch {
    return t;
  }
}
function refLinkPath(href: string): string | undefined {
  if (REF_TEMPLATE.test(refSafeDecode(href))) return undefined;
  if (REF_FILE_URL.test(href)) {
    try {
      const url = new URL(href);
      if (url.host && url.host !== "localhost") return undefined;
      return refStripLine(decodeURIComponent(url.pathname));
    } catch {
      return undefined;
    }
  }
  if (href.startsWith("//") || href.startsWith("#") || href.startsWith("?") || REF_SCHEME.test(href)) return undefined;
  const head = href.split(/[?#]/, 1)[0]!;
  const path = refStripLine(refSafeDecode(head));
  return path || undefined;
}
function refCodePath(text: string): string | undefined {
  const value = text.trim();
  if (REF_FILE_URL.test(value)) {
    const p = refLinkPath(value);
    return p && isPathShape(p) ? p : undefined;
  }
  if (REF_COMPILER_CODE.test(value)) return refStripLine(value);
  if (!REF_ABS_CODE.test(value) || value.includes(" -")) return undefined;
  const p = refStripLine(value);
  return isPathShape(p) ? p : undefined;
}
function refTextLinks(text: string): TextLink[] {
  const out: TextLink[] = [];
  for (const match of text.matchAll(REF_TEXT_LINK)) {
    let value = match[0];
    if (match[1] || match[3]) value = value.replace(REF_TRAILING_PUNCT, "");
    const start = match.index!;
    const end = start + value.length;
    if (match[3]) {
      if (REF_HTTP_HOST.test(value)) out.push({ kind: "url", start, end, value });
      continue;
    }
    if (match[4]) {
      out.push({ kind: "path", start, end, value, path: refStripLine(value), line: refLineOf(value) });
      continue;
    }
    const path = match[1] ? refLinkPath(value) : refStripLine(value);
    const line = refLineOf(value);
    if (path && isPathShape(path)) out.push({ kind: "path", start, end, value, path, ...(line ? { line } : {}) });
  }
  return out;
}
function refForeignFileIds(text: string, max = Infinity) {
  const out: { start: number; end: number; value: string }[] = [];
  for (const m of text.matchAll(REF_FOREIGN_FILE)) {
    out.push({ start: m.index!, end: m.index! + m[0].length, value: m[0] });
    if (out.length > max) break;
  }
  return out;
}

const REF_BARE_NAME_SRC = String.raw`[\w@+-][\w.@+-]*\.(?:png|jpe?g|gif|webp|svg|heic|mp4|mov|webm|m4a|mp3|wav|pdf|html?|txt|log|md|json|jsonl|csv|tsv|ya?ml|toml|xml|zip|gz|tgz|tar|dmg|ipa|crash|ips|trace|diff|patch|swift|ts|tsx|js|jsx|mjs|css|rs|py|sh|go|rb|cc|cpp|hpp|mm|zig|sql|plist|xcstrings|strings)`;
const REF_BARE_NAME = new RegExp(String.raw`(?<![\w/.:~@+-])${REF_BARE_NAME_SRC}(?![\w/@+-]|\.\w|:\d)`, "gi");
const REF_WHOLE_NAME = new RegExp(String.raw`^${REF_BARE_NAME_SRC}$`, "i");
function refBareFileNames(text: string) {
  const out: { start: number; end: number; name: string }[] = [];
  REF_BARE_NAME.lastIndex = 0;
  for (let m = REF_BARE_NAME.exec(text); m; m = REF_BARE_NAME.exec(text)) {
    out.push({ start: m.index, end: m.index + m[0].length, name: m[0] });
  }
  return out;
}

const REF_GH_REFERENCE =
  /(?<![\w./&-])(?:(?<repository>[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*)(?<qualifiedNumber>#[1-9][0-9]{0,9})|(?<spaced>[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?(?:\/[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?)?) (?<spacedNumber>#[1-9][0-9]{0,9})|(?<bareNumber>#[1-9][0-9]{0,9}))(?![\w])/g;
const REF_COMMIT =
  /(?<![\w./#&:@-])(?:(?<repository>[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*)@)?(?<sha>(?=[0-9a-f]*[a-f])(?=[0-9a-f]*[0-9])[0-9a-f]{7,40})(?![\w-])/g;
const REF_RUN =
  /(?<![\w./#&:@-])(?<word>nightly(?:-next)?(?:\s+build)?|build|(?:re)?run(?:\s+id)?)(?<gap>:?\s+#?)(?<number>[1-9][0-9]{8,13})(?![\w-]|[.,]\d)/gi;
const REF_CODE = /^[ \t]*(`{3,}|~{3,})[\s\S]*?(?:^[ \t]*\1|(?![\s\S]))|(`+)[^`]*?\2/gm;
const REF_GH_URL = /(?<![\w.-])(?:https?:\/\/)?(?:www\.)?github\.com\/([A-Za-z0-9][\w.-]*\/[A-Za-z0-9][\w.-]*)/g;
const REF_NOT_OWNERS = new Set([
  "about",
  "apps",
  "codespaces",
  "collections",
  "contact",
  "customer-stories",
  "enterprise",
  "enterprises",
  "explore",
  "features",
  "issues",
  "join",
  "login",
  "logout",
  "marketplace",
  "new",
  "notifications",
  "orgs",
  "organizations",
  "pricing",
  "pulls",
  "search",
  "security",
  "settings",
  "site",
  "sponsors",
  "topics",
  "trending",
  "users",
]);

function refGithubRefs(text: string, repository?: string, kind: "issues" | "pull" = "issues"): GithubReference[] {
  const out: GithubReference[] = [];
  for (const match of text.matchAll(REF_GH_REFERENCE)) {
    const groups = match.groups!;
    const start = match.index!;
    const end = start + match[0].length;
    const spaced = groups.spaced;
    if (spaced !== undefined) {
      const number = groups.spacedNumber!.slice(1);
      const shaped = /[A-Za-z]/.test(spaced) && /[-_.0-9]/.test(spaced);
      if (spaced.includes("/") && shaped) {
        out.push({ start, end, text: match[0], href: `https://github.com/${spaced}/${kind}/${number}` });
      } else if (repository && !shaped) {
        const at = end - number.length - 1;
        out.push({
          start: at,
          end,
          text: match[0].slice(at - start),
          href: `https://github.com/${repository}/${kind}/${number}`,
          bare: Number(number),
        });
      }
      continue;
    }
    const repo = groups.repository ?? repository;
    const number = groups.qualifiedNumber ?? groups.bareNumber;
    if (!repo || !number) continue;
    out.push({
      start,
      end,
      text: match[0],
      href: `https://github.com/${repo}/${kind}/${number.slice(1)}`,
      ...(groups.bareNumber ? { bare: Number(number.slice(1)) } : {}),
    });
  }
  return out;
}

function refCommitRefs(text: string, repository?: string, bare = false): CommitReference[] {
  const out: CommitReference[] = [];
  for (const match of text.matchAll(REF_COMMIT)) {
    const repo = match.groups?.repository ?? repository;
    const sha = match.groups!.sha!;
    if (!repo && !bare) continue;
    out.push({
      start: match.index!,
      end: match.index! + match[0].length,
      text: match[0],
      sha,
      href: repo ? `https://github.com/${repo}/commit/${sha}` : "",
    });
  }
  return out;
}

function refRunRefs(text: string, repository?: string): RunReference[] {
  const out: RunReference[] = [];
  for (const match of text.matchAll(REF_RUN)) {
    const number = match.groups!.number!;
    const build = !/run/i.test(match.groups!.word!);
    let run = number;
    let attempt = 1;
    if (build) {
      if (number.length < 11 || number.endsWith("00")) continue;
      run = number.slice(0, -2);
      attempt = Number(number.slice(-2));
    } else if (number.length > 12) continue;
    const start = match.index! + match.groups!.word!.length + match.groups!.gap!.length;
    const repo = build ? "manaflow-ai/cmux" : repository;
    if (!repo) continue;
    out.push({
      start,
      end: start + number.length,
      text: number,
      source: build ? "build" : "run",
      run: Number(run),
      attempt,
      href: `https://github.com/${repo}/actions/runs/${run}${attempt > 1 ? `/attempts/${attempt}` : ""}`,
    });
  }
  return out;
}

function refMentionedRepo(text: string): string | undefined {
  if (!text.includes("#") && !text.includes("github.com")) return undefined;
  const prose = text.replace(REF_CODE, " ");
  let at = -1;
  let repository: string | undefined;
  for (const ref of refGithubRefs(prose)) {
    at = ref.start;
    repository = ref.text.slice(0, ref.text.indexOf("#")).trim();
  }
  for (const match of prose.matchAll(REF_GH_URL)) {
    if (match.index! < at || REF_NOT_OWNERS.has(match[1]!.split("/")[0]!.toLowerCase())) continue;
    at = match.index!;
    repository = match[1]!.replace(/\.+$/, "").replace(/\.git$/, "");
  }
  return repository;
}

const REF_HELPER_TOKEN =
  /(?<![\w./#&:@-])(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{7,40})(?![\w-])/gi;
const REF_UUID_OR_HEX = /^(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{7,40})$/i;
function refHelperReferences(text: string, helpers: HelperLinkIndex): HelperReference[] {
  const found: HelperReference[] = [];
  for (const m of text.matchAll(REF_HELPER_TOKEN)) {
    const h = helpers.resolve(m[0]);
    if (h) found.push({ start: m.index!, end: m.index! + m[0].length, text: m[0], helper: h });
  }
  const lits = new Set<string>();
  for (const t of helpers.targets) {
    for (const id of t.ids) {
      const s = id.trim();
      if (s.length < 7 || REF_UUID_OR_HEX.test(s)) continue;
      if (!/\d/.test(s) || /[\s/:#?=@\\]/.test(s)) continue;
      lits.add(s);
    }
  }
  const sorted = [...lits].sort((a, b) => b.length - a.length);
  if (sorted.length) {
    const esc = (v: string) => v.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const re = new RegExp(`(?<![\\w./#&:@-])(?:${sorted.map(esc).join("|")})(?![\\w-])`, "gi");
    for (const m of text.matchAll(re)) {
      const h = helpers.resolve(m[0]);
      if (h) found.push({ start: m.index!, end: m.index! + m[0].length, text: m[0], helper: h });
    }
  }
  if (found.length <= 1) return found;
  found.sort((a, b) => a.start - b.start || b.end - a.end);
  return found.filter((ref, idx, all) => idx === 0 || ref.start >= all[idx - 1]!.end);
}

// Deterministic xorshift32 PRNG for reproducible fuzzing.
function makeRng(seed: number) {
  let s = seed | 0;
  return () => {
    s ^= s << 13;
    s ^= s >>> 17;
    s ^= s << 5;
    return (s >>> 0) / 0x100000000;
  };
}

describe("chips/paths.ts zero-regex equivalence + edge cases", () => {
  const edgeCases = [
    "",
    "plain text without slashes",
    "and/or true/false 12/26",
    "/Users/dev/project/src/app.ts:42:5 and ~/notes/todo.md.",
    "./a/b.ts ../parent/dir/ /a/b/file.ts:10:abc /a/b/file.ts:10abc /a/b/file.ts:10/foo",
    "/a/b/file.tar.gz /a/b/file.ts.verylongextension123 /a/b/c/.. /a/b/c/.hidden /a/b/c/not-a-file",
    "src/app.ts:12 src/app.ts:12:4 src/app.ts:12:abc src/app.ts:12abc .github/workflows/ci.yml:99",
    "example.com/a.js:1 ../foo.ts:10 ./foo.ts:10",
    "https://github.com/manaflow-ai/cmux/pull/89509., http://a/b?x=1#y file:///Users/dev/a%20b.md:4 file://localhost/tmp/x.log",
    "file://otherhost/tmp/x.log http://[bad]/foo/bar.ts foo:https://example.com bar=https://example.com/ok",
    "https://... http://a... (https://x.com/test!)",
    "base64+slash/test+abc/def.ts a/b/c+d/e.ts",
  ];

  test("textLinks matches regex oracle on all edge cases", () => {
    for (const s of edgeCases) {
      expect(textLinks(s)).toEqual(refTextLinks(s));
    }
  });

  test("textLinks matches regex oracle across 400 fuzz strings", () => {
    const rng = makeRng(0x20a1);
    const pieces = [
      " ",
      "(",
      ")",
      "=",
      ",",
      ".",
      ":",
      ";",
      "!",
      "?",
      "/",
      "~",
      "./",
      "../",
      "src/",
      "a.b/",
      "app.ts",
      "file.tar.gz",
      "file.verylongext1234",
      ":12",
      ":12:4",
      ":12abc",
      ":12:abc",
      "https://",
      "http://",
      "file:///",
      "file://localhost/",
      "example.com",
      "foo",
      "bar+",
      "...",
      "\n",
      "`",
      '"',
      "'",
      "localhost",
      ".hidden",
      "notext",
    ];
    for (let t = 0; t < 400; t += 1) {
      const n = 2 + Math.floor(rng() * 14);
      let s = "";
      for (let i = 0; i < n; i += 1) s += pieces[Math.floor(rng() * pieces.length)]!;
      expect(textLinks(s)).toEqual(refTextLinks(s));
    }
  });

  test("codePath, relativeCodePath, linkPath, lineOf, isImagePath, isTemplatePath, isDeniedPath, foreignFileIds", () => {
    const spans = [
      "/Users/dev/a.ts:10:2",
      "~/a/b.md",
      "./x.ts",
      "../x/y/",
      "src/app.ts:42",
      "src/app.ts:42:7",
      ".github/workflows/ci.yml",
      "example.com/a.js",
      "file:///tmp/hello%20world.pdf:3",
      "file://remote/tmp/a.pdf",
      "https://example.com/a.png",
      "/src/${var}.png",
      "/src/{{name}}.md",
      "/src/*.png",
      "/src/<x>.png",
      "mailto:a@b.com",
      "//cdn.example.com/a.js",
      "/Users/u/.ssh/id_rsa",
      "/Users/u/.sshfoo/ok.txt",
      "/Users/u/.sshfoo/.ssh",
      "/Users/u/Library/Keychains/login.keychain",
      "/Users/u/project/.ENV.local",
      "/Users/u/cert.PEM",
      "/Users/u/priv.Key",
      "a.PNG",
      "a.JPEG",
      "a.webp",
      "a.gif",
      "a.txt",
      "a:0",
      "a:10000000",
      "a:10000001",
      "a:12:34",
      "libfile_AbCd1234",
      "xlibfile_AbCd1234",
      "sediment://abc.def. libfile_12345678 file-service://id-1",
      "foo://bar sediment://ok-1 file-service://.",
    ];
    for (const s of spans) {
      expect(codePath(s)).toEqual(refCodePath(s));
      expect(relativeCodePath(s)).toEqual(REF_REL_CODE.test(s.trim()) ? s.trim() : undefined);
      expect(linkPath(s)).toEqual(refLinkPath(s));
      expect(lineOf(s)).toEqual(refLineOf(s));
      expect(isTemplatePath(s)).toEqual(REF_TEMPLATE.test(s));
      expect(isImagePath(s)).toEqual(REF_IMAGE.test(s) && !REF_TEMPLATE.test(s));
      const trimmedLast = s.replace(/\/+$/, "").split("/").pop()?.toLowerCase() ?? "";
      const expectedDenied =
        REF_DENIED_FOLDER.test(s) ||
        trimmedLast.endsWith(".pem") ||
        trimmedLast.endsWith(".key") ||
        trimmedLast.startsWith(".env");
      expect(isDeniedPath(s)).toEqual(expectedDenied);
      expect(foreignFileIds(s)).toEqual(refForeignFileIds(s));
      expect(foreignFileIds(s, 1)).toEqual(refForeignFileIds(s, 1));
    }
    expect(foreignFileId("  libfile_12345678  ")).toBe("libfile_12345678");
    expect(foreignFileId("libfile_12345678 libfile_87654321")).toBeUndefined();
  });
});

describe("chips/replyFolders.ts zero-regex equivalence + edge cases", () => {
  test("bareFileNames and isBareFileName match regex oracle across edge cases + fuzz", () => {
    const cases = [
      "notes_v2.md chromium-fixed-opaque.png a.xcstrings b.strings c.YAML d.HTML e.htm f.JPG g.jpeg",
      "foo.png.tar.gz foo.png. foo.png:12 foo.png/bar foo.ts_x ..foo.png /a/foo.png ~foo.png :foo.png",
      "e.g. v1.2.3 example.com console.log a.mp42 a.mp4 a.m4a a.mp3 a.jsonl a.json",
      "a.ts, b.tsx; (c.rs) [d.py] a.cc+b.cpp",
    ];
    for (const s of cases) {
      expect(bareFileNames(s)).toEqual(refBareFileNames(s));
    }
    const singles = ["a.ts", "notes_v2.md", ".hidden.ts", "a/b.ts", "a.unknown", "a.XCSTRINGS", "x.mp4", "a.ts:1"];
    for (const s of singles) {
      expect(isBareFileName(s)).toEqual(REF_WHOLE_NAME.test(s));
    }
    const rng = makeRng(0x20a2);
    const parts = [
      " ",
      ",",
      ".",
      "/",
      ":",
      "~",
      "(",
      ")",
      "foo",
      "bar",
      "v2",
      "ts",
      "tsx",
      "md",
      "png",
      "gz",
      "tar",
      "json",
      "jsonl",
      "mp4",
      "xcstrings",
      "com",
      "12",
      "_",
      "-",
      "+",
      "@",
    ];
    for (let t = 0; t < 300; t += 1) {
      let s = "";
      const n = 3 + Math.floor(rng() * 14);
      for (let i = 0; i < n; i += 1) s += parts[Math.floor(rng() * parts.length)]!;
      expect(bareFileNames(s)).toEqual(refBareFileNames(s));
    }
  });

  test("replyFolders extracts folders in reading order", () => {
    const reply =
      "See [a](/tmp/one/a.md) and `~/two/b.pdf` and `not-a-path` and ./three/c.ts and /tmp/four/d.log and /tmp/five/e.log";
    expect(replyFolders(reply)).toEqual(["/tmp/one/", "~/two/", "./three/", "/tmp/four/"]);
  });
});

describe("githubReferences.ts zero-regex equivalence + edge cases", () => {
  test("githubReferences, commitReferences, runReferences, mentionedRepository match regex oracles", () => {
    forgetRepositories();
    const cases = [
      "see owner/repo#123 and #456 and PR #789 and dev-notes #12 and e.g. #13",
      "foo/bar/baz#12 foo/bar/baz #12 a./b.#12 a./b #12 a/b. #12 .foo #12 123 #45 #12 #34",
      "dev-notes #12 #34 and/or #12 owner-1/repo_2 #99 &#123; https://x.com/#12 #0 #012 #12345678901 #12a",
      "at abc1234, owner/repo@deadb33f, deadbeef, 1234567, 0x1a2b3c4, ABC1a2b3c4, a1b2c3d-1, 1a2b3c4d5e6f789012345678901234567890123456",
      "build 4270949510401 nightly 4270949510402 nightly-next build #4270949510403 run 42709495104 rerun id: 42709495105",
      "build 4270949510400 run 1234567890123 build 2026 prebuild 4270949510401 run 42709495104.5 run 42709495104-1 build : 4270949510401",
    ];
    for (const s of cases) {
      expect(githubReferences(s, "manaflow-ai/cmux", "issues", false)).toEqual(
        refGithubRefs(s, "manaflow-ai/cmux", "issues"),
      );
      expect(githubReferences(s, undefined, "pull", false)).toEqual(refGithubRefs(s, undefined, "pull"));
      expect(commitReferences(s, "manaflow-ai/cmux", false)).toEqual(refCommitRefs(s, "manaflow-ai/cmux", false));
      expect(commitReferences(s, undefined, true)).toEqual(refCommitRefs(s, undefined, true));
      expect(commitReferences(s, undefined, false)).toEqual(refCommitRefs(s, undefined, false));
      expect(runReferences(s, "manaflow-ai/cmux")).toEqual(refRunRefs(s, "manaflow-ai/cmux"));
    }

    const repoCases = [
      "no repo here",
      "mentioned manaflow-ai/cmux#12 then https://github.com/acme/widgets.git",
      "```ts\nhttps://github.com/ignored/code/pull/1\n```\nsee `other/inline#2` and real/repo#3",
      "~~~\nhttps://github.com/tilde/ignored/pull/1\n~~~\nhttps://www.github.com/org/app...",
      "github.com/login/device and github.com/acme/core/issues/5",
      "``double `backtick` a/b#1`` and org/real#9",
      "```unclosed fence\nfoo/bar#1",
      "prefix-github.com/a/b vs https://github.com/good/repo",
    ];
    for (const s of repoCases) {
      expect(mentionedRepository(s)).toEqual(refMentionedRepo(s));
    }
  });

  test("githubReferences + commitReferences + runReferences fuzz equivalence (300 inputs)", () => {
    forgetRepositories();
    const rng = makeRng(0x20a3);
    const parts = [
      " ",
      "\n",
      "#",
      "/",
      ".",
      "-",
      "_",
      "@",
      ":",
      "(",
      ")",
      ",",
      "!",
      "12",
      "0",
      "012",
      "42709495104",
      "4270949510401",
      "4270949510400",
      "1234567890123",
      "owner",
      "repo",
      "dev-notes",
      "PR",
      "abc1234",
      "deadbeef",
      "a1b2c3d4",
      "build",
      "nightly",
      "nightly-next",
      "run",
      "rerun",
      "id",
      "github.com/",
      "https://",
      "`",
      "```",
    ];
    for (let t = 0; t < 300; t += 1) {
      let s = "";
      const n = 3 + Math.floor(rng() * 14);
      for (let i = 0; i < n; i += 1) s += parts[Math.floor(rng() * parts.length)]!;
      expect(githubReferences(s, "o/r", "issues", false)).toEqual(refGithubRefs(s, "o/r", "issues"));
      expect(commitReferences(s, "o/r", true)).toEqual(refCommitRefs(s, "o/r", true));
      expect(runReferences(s, "o/r")).toEqual(refRunRefs(s, "o/r"));
      expect(mentionedRepository(s)).toEqual(refMentionedRepo(s));
    }
  });

  test("machineRepositories respected for unshaped owner/repo #N", () => {
    forgetRepositories();
    rememberRepositories(["foo/bar"]);
    expect(githubReferences("see foo/bar #12", "o/r", "issues", false)).toEqual([
      { start: 4, end: 15, text: "foo/bar #12", href: "https://github.com/foo/bar/issues/12" },
    ]);
    forgetRepositories();
  });
});

describe("helperLinks.ts + proseIds.ts zero-regex equivalence", () => {
  const targets: HelperLinkTarget[] = [
    {
      id: "11112222-3333-4444-5555-666677778888",
      kind: "subsession",
      label: "Alpha",
      ids: ["11112222-3333-4444-5555-666677778888", "aabbcc01", "lane-worker-01"],
      open: () => {},
    },
    {
      id: "99887766-5544-3322-1100-aabbccddeeff",
      kind: "subagent",
      label: "Beta",
      ids: ["99887766-5544-3322-1100-aabbccddeeff", "1234567_task", "lane-worker-01-extra"],
      open: () => {},
    },
  ];
  const index = createHelperLinkIndex(targets);

  test("helperReferences matches regex oracle across boundaries, UUIDs, prefixes, and non-hex IDs", () => {
    const cases = [
      "plain English with defaced acceded 12345678 and no helpers",
      "11112222-3333-4444-5555-666677778888 and AABBCC01 and LANE-WORKER-01",
      "aabbcc01,11112222-3333-4444-5555-666677778888 aabbcc01.11112222-3333-4444-5555-666677778888",
      "(1111222) [99887766] !lane-worker-01-extra! lane-worker-01-extra-nope 1234567 1234567_task",
      "foo/aabbcc01 #aabbcc01 @aabbcc01 :aabbcc01 -aabbcc01 aabbcc01-x",
    ];
    for (const s of cases) {
      expect(helperReferences(s, index)).toEqual(refHelperReferences(s, index));
    }
    expect(conversationHrefId("CONVERSATION://abc-123/")).toBe("abc-123");
    expect(conversationHrefId("conversation://bad id")).toBeUndefined();
    expect(helperCodeTarget("aabbcc01", index)?.id).toBe(targets[0]!.id);
    expect(isHelperIdText("`conversation://aabbcc01`", targets[0]!)).toBe(true);
    expect(helperLinksKey([], [])).toBe("");
    const k1 = helperLinksKey([{ id: "a", name: "n" } as never], [], "claude");
    const k2 = helperLinksKey([{ id: "a", name: "m" } as never], [], "claude");
    expect(k1).not.toBe(k2);
  });

  test("proseIds with preScannedFlags matches proseIds without flags", () => {
    const samples = [
      "Plain sentence without links or refs.",
      "Merged cmux#39931; it ships in build 4270949510401 at a1b2c3d4 by aabbcc01.",
      "See https://github.com/manaflow-ai/cmux/commit/a1b2c3d4 and /tmp/aabbcc01/log.txt and run 42709495104.",
      "Helper 11112222-3333-4444-5555-666677778888 and lane-worker-01 finished #123.",
    ];
    for (const s of samples) {
      const flags = scanProseFlags(s);
      expect(proseIds(s, { repository: "manaflow-ai/cmux", quietCommits: true, helpers: index }, flags)).toEqual(
        proseIds(s, { repository: "manaflow-ai/cmux", quietCommits: true, helpers: index }),
      );
      expect(proseIds(s, { repository: "manaflow-ai/cmux", quietCommits: false, bare: false }, flags)).toEqual(
        proseIds(s, { repository: "manaflow-ai/cmux", quietCommits: false, bare: false }),
      );
    }
  });
});

describe("cmuxLinks.ts zero-regex equivalence + edge cases", () => {
  const urls = [
    "cmux://workspace/ws_0123456789abcdef0123456789abcdef",
    "cmux://workspace/ws_0123456789abcdef0123456789abcdef?machine=machine_fedcba9876543210fedcba9876543210",
    "cmux://workspace/ws_0123456789abcdef0123456789abcdef?machine=machine_fedcba9876543210fedcba9876543210&machine=machine_fedcba9876543210fedcba9876543210",
    "cmux-nightly://pane/pane_0123456789abcdef0123456789abcdef#badfrag",
    "cmux://tab/tab_abcdef0123456789abcdef0123456789",
    "cmux://session/sess_123#turn-42",
    "cmux://session/sess_123#bad-42",
    "cmux://chief/deadbeef/session/s1",
    "cmux://chief/DEADBEEF/session/s1",
    "cmux-dev-1://agent/claude/sess-1?host=mac-1&name=wave",
    "cmux://agent/claude/...?host=..&name=ok",
    "cmux://group/grp_0123456789abcdefghij",
    "cmux://group/grp_0123456789abcdefghij/workspace/ws_0123456789abcdef0123456789abcdef",
    "https://cmux.com/deeplink/agent?harness=codex&session=s1&host=h1&name=n1",
    "https://www.cmux.com/en-US/deeplink/agent/?id=aid-0123456789abcdef0123",
    "https://cmux.com/en/deeplink/agent?session=s1&amp;host=h1&amp;name=n1",
    "https://cmux.com/deeplink/agent?harness=&session=s1",
    "https://cmux.com/deeplink/agent?session=s%2D1&host=h+1",
    "https://github.com/manaflow-ai/cmux/pull/1",
    "cmux://session/has space",
  ];

  test("cmuxLinkTarget parses all valid and invalid forms accurately", () => {
    const parsed: (CmuxLinkTarget | undefined)[] = urls.map((u) => cmuxLinkTarget(u));
    expect(parsed[0]).toEqual({ kind: "workspace", id: "ws_0123456789abcdef0123456789abcdef" });
    expect(parsed[1]).toEqual({
      kind: "workspace",
      id: "ws_0123456789abcdef0123456789abcdef",
      machine: "machine_fedcba9876543210fedcba9876543210",
    });
    expect(parsed[2]).toEqual({ kind: "workspace", id: "ws_0123456789abcdef0123456789abcdef" });
    expect(parsed[3]).toBeUndefined();
    expect(parsed[4]).toEqual({ kind: "tab", id: "tab_abcdef0123456789abcdef0123456789" });
    expect(parsed[5]).toEqual({ kind: "session", session: "sess_123", turn: "42" });
    expect(parsed[6]).toBeUndefined();
    expect(parsed[7]).toEqual({ kind: "chief", home: "deadbeef", session: "s1" });
    expect(parsed[8]).toBeUndefined();
    expect(parsed[9]).toEqual({
      kind: "agent",
      harness: "claude",
      session: "sess-1",
      host: "mac-1",
      name: "wave",
      web: false,
    });
    expect(parsed[10]).toBeUndefined();
    expect(parsed[11]).toEqual({ kind: "group", id: "grp_0123456789abcdefghij" });
    expect(parsed[12]).toEqual({
      kind: "group",
      id: "grp_0123456789abcdefghij",
      workspace: "ws_0123456789abcdef0123456789abcdef",
    });
    expect(parsed[13]).toEqual({ kind: "agent", harness: "codex", session: "s1", host: "h1", name: "n1", web: true });
    expect(parsed[14]).toEqual({ kind: "agent", opaque: "aid-0123456789abcdef0123", web: true });
    expect(parsed[15]).toEqual({ kind: "agent", session: "s1", host: "h1", name: "n1", web: true });
    expect(parsed[16]).toBeUndefined();
    expect(parsed[17]).toEqual({ kind: "agent", session: "s-1", web: true });
    expect(parsed[18]).toBeUndefined();
    expect(parsed[19]).toBeUndefined();
  });
});
