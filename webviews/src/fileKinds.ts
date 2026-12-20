// One file-kind classifier for every surface that counts changed lines (Leo 2026-10-20): the pull
// request card's "+1,234 −177" breakdown and the diff viewer's grouped file list ("delineated
// diff") must agree on what a file is, so both read it from here and nowhere else.
//
// The kinds are the ones Leo named: Code, Tests, Mocks, Docs, Evals, Generated. A path falls in
// exactly one, by the first rule that matches, so a mock under `Tests/` counts as a mock and a
// generated file under `docs/` counts as generated. The host can also declare a path generated
// (gitattributes `linguist-generated`, the diff sidecar's `generatedPaths`); a declaration always
// wins over the path's own shape.

/** A changed file's kind. */
export type FileKind = "code" | "tests" | "mocks" | "docs" | "evals" | "generated";

/** The kinds in the order every surface lists them: what a person reads first comes first. */
export const FILE_KINDS: readonly FileKind[] = ["code", "tests", "mocks", "docs", "evals", "generated"];

/** A changed file: its path and the lines it added and removed. */
export type ChangedFile = {
  readonly path: string;
  readonly additions?: number;
  readonly deletions?: number;
};

/** What one kind adds up to across the change. */
export type KindTotal = {
  readonly kind: FileKind;
  readonly files: number;
  readonly additions: number;
  readonly deletions: number;
};

/** Lockfiles no one writes by hand; a change in one is noise next to the code beside it. */
const LOCKFILES = new Set([
  "bun.lock",
  "bun.lockb",
  "cargo.lock",
  "composer.lock",
  "flake.lock",
  "gemfile.lock",
  "go.sum",
  "package-lock.json",
  "package.resolved",
  "pnpm-lock.yaml",
  "poetry.lock",
  "uv.lock",
  "yarn.lock",
]);

/** Whole-name documents: a file named only this, whatever its extension. */
const DOC_NAMES = new Set([
  "authors",
  "changelog",
  "changes",
  "code_of_conduct",
  "contributing",
  "license",
  "licence",
  "notice",
  "readme",
  "security",
]);

/** Prose: documentation whatever folder it sits in. */
const PROSE_EXTENSIONS = new Set(["md", "mdx", "markdown", "rst", "adoc"]);
/** Prose, plus the extensions that are documentation only outside a test or fixture folder. */
const DOC_EXTENSIONS = new Set([...PROSE_EXTENSIONS, "txt"]);

/**
 * A folder that makes everything under it generated. Not `vendor`: this repo keeps 203
 * hand-written Swift files under `Vendor/appkit-native/`, and calling them generated would
 * collapse them behind "Load diff" in the viewer and book their lines as Generated on the card.
 * A vendored tree that really is unread is declared in `.gitattributes` instead.
 */
const GENERATED_FOLDERS = new Set(["__generated__", "__snapshots__", "generated", "node_modules"]);

/** A folder that makes everything under it a mock or a fixture. */
const MOCK_FOLDERS = new Set([
  "__fixtures__",
  "__mocks__",
  "fake",
  "fakes",
  "fixture",
  "fixtures",
  "mock",
  "mocks",
  "stub",
  "stubs",
  "testdata",
]);

/**
 * A folder that makes everything under it a test. Not `spec`: a `spec/` folder holds a protocol's
 * source of truth as often as it holds tests (`cmux-tui/spec/api-compat.json`,
 * `crates/acpmux/spec/acpmux-protocol.json`), and a spec file that is a test says so in its name.
 */
const TEST_FOLDERS = new Set(["__tests__", "bench", "benches", "benchmarks", "test", "tests"]);

/** A folder that makes everything under it an eval. */
const EVAL_FOLDERS = new Set(["eval", "evals", "evaluation", "evaluations"]);

/** A folder that makes everything under it documentation. */
const DOC_FOLDERS = new Set(["doc", "docs"]);

const FOLDER_GENERATED = 1;
const FOLDER_EVAL = 2;
const FOLDER_MOCK = 4;
const FOLDER_TEST = 8;
const FOLDER_DOC = 16;

const FOLDER_BITS = new Map<string, number>();
for (const name of GENERATED_FOLDERS) FOLDER_BITS.set(name, (FOLDER_BITS.get(name) ?? 0) | FOLDER_GENERATED);
for (const name of EVAL_FOLDERS) FOLDER_BITS.set(name, (FOLDER_BITS.get(name) ?? 0) | FOLDER_EVAL);
for (const name of MOCK_FOLDERS) FOLDER_BITS.set(name, (FOLDER_BITS.get(name) ?? 0) | FOLDER_MOCK);
for (const name of TEST_FOLDERS) FOLDER_BITS.set(name, (FOLDER_BITS.get(name) ?? 0) | FOLDER_TEST);
for (const name of DOC_FOLDERS) FOLDER_BITS.set(name, (FOLDER_BITS.get(name) ?? 0) | FOLDER_DOC);

// Translation catalogs (`.xcstrings`, `.strings`, `.stringsdict`) are included so 21 locales of
// one string never swamp the code beside it.
const GENERATED_SUFFIX_RE =
  /(?:\.pb\.(?:go|cc|h)|\.pbxproj|_pb2(?:_grpc)?\.py|\.(?:g|freezed)\.dart|\.g\.cs|\.min\.(?:js|css)|\.(?:js|css)\.map|\.snap|\.xcstrings|\.strings(?:dict)?)$/;

const KIND_RANK: Readonly<Record<FileKind, number>> = {
  code: 0,
  tests: 1,
  mocks: 2,
  docs: 3,
  evals: 4,
  generated: 5,
};

// A name matches a kind two ways: around a delimiter (`foo.test.ts`, `test_foo.py`, `foo-mock.ts`)
// and at a camel-case boundary (`AgentPaneTests.swift`, `MockHomeSource.swift`). Neither matches a
// word that merely contains the letters, so `latest.ts` and `evaluate.ts` stay code.

// `gen` and `generated` only at the end: `gen-strings.mjs` writes generated files, it is not one.
/** `name.generated.ts`, `name.gen.rs`, `name-generated.json`, `SettingsGenerated.swift`. */
const GENERATED_DELIMITED = /(?:^|[.\-_])(?:gen|generated)$/i;
const GENERATED_CAMEL = /[a-z0-9]Generated$/;
/** A document titled for its subject: `GENERATED.md`, not `api.generated.md`. */
const GENERATED_TITLE = /^(?:gen|generated)$/i;

/** `name.test.ts`, `name.spec.tsx`, `name_test.go`, `test_name.py`, `name.bench.ts`. */
const TEST_DELIMITED = /(?:^|[.\-_])(?:test|tests|spec|specs|bench|benchmark|benchmarks)(?:$|[.\-_])/i;
/** `AgentPaneTests.swift`, `ParserTest.java`, `routerSpec.ts`. */
const TEST_CAMEL = /[a-z0-9](?:Tests?|Specs?)$/;

/** `name.fixture.ts`, `fake_clock.rs`, `stub-server.py`, `testdata.json`. */
const MOCK_DELIMITED = /(?:^|[.\-_])(?:mock|mocks|fixture|fixtures|stub|stubs|fake|fakes|testdata)(?:$|[.\-_])/i;
/** `MockHomeSource.swift`, `mockFixture.ts`, `FakeClock.swift`. */
const MOCK_CAMEL = /^(?:Mock|Fixture|Stub|Fake)[A-Z0-9]|[a-z0-9](?:Mocks?|Fixtures?|Stubs?|Fakes?)$/;

/** `answers.eval.ts`, `tone-eval.json`, `ToneEvals.ts`. */
const EVAL_DELIMITED = /(?:^|[.\-_])(?:eval|evals)(?:$|[.\-_])/i;
const EVAL_CAMEL = /[a-z0-9]Evals?$/;

function scanFolderBits(path: string, limit: number): number {
  let bits = 0;
  let pos = 0;
  while (pos < limit) {
    const slash = path.indexOf("/", pos);
    const end = slash < 0 || slash > limit ? limit : slash;
    const len = end - pos;
    if (len > 0 && !(len === 1 && path.charCodeAt(pos) === 46)) {
      const bit = FOLDER_BITS.get(path.slice(pos, end).toLowerCase());
      if (bit !== undefined) bits |= bit;
    }
    if (slash < 0 || slash >= limit) break;
    pos = slash + 1;
  }
  return bits;
}

/**
 * A changed file's kind from its path alone. `declaredGenerated` is what the host says is
 * generated (gitattributes, the diff sidecar's list); it wins over every path rule.
 */
export function fileKind(path: string, declaredGenerated?: ReadonlySet<string>): FileKind {
  if (declaredGenerated?.has(path)) return "generated";

  let nameStart = 0;
  let nameEnd = 0;
  let folderLimit = 0;
  let pos = path.length;
  while (pos > 0) {
    while (pos > 0 && path.charCodeAt(pos - 1) === 47) pos -= 1;
    if (pos === 0) break;
    const slash = path.lastIndexOf("/", pos - 1);
    const start = slash + 1;
    if (pos - start === 1 && path.charCodeAt(start) === 46) {
      pos = slash;
      continue;
    }
    nameStart = start;
    nameEnd = pos;
    folderLimit = slash > 0 ? slash : 0;
    break;
  }

  const name = nameEnd > nameStart ? path.slice(nameStart, nameEnd) : "";
  const lower = name.toLowerCase();
  const dot = name.lastIndexOf(".");
  const stem = dot > 0 ? name.slice(0, dot) : name;
  const extension = dot > 0 ? name.slice(dot + 1).toLowerCase() : "";
  const prose = extension.length > 0 && PROSE_EXTENSIONS.has(extension);

  if (LOCKFILES.has(lower)) return "generated";
  if (dot >= 0 && GENERATED_SUFFIX_RE.test(lower)) return "generated";
  // A document titled for its subject is still a document: the four hand-written
  // `Resources/**/GENERATED.md` in this repo explain which script writes that directory, and a
  // person reads them. `api.generated.md` keeps its delimited suffix and stays generated, as does
  // any prose in a generated tree.
  if (!(prose && GENERATED_TITLE.test(stem)) && (GENERATED_DELIMITED.test(stem) || GENERATED_CAMEL.test(stem)))
    return "generated";

  const folderBits = folderLimit > 0 ? scanFolderBits(path, folderLimit) : 0;
  if ((folderBits & FOLDER_GENERATED) !== 0) return "generated";

  // Prose is documentation wherever it sits: `plans/mermaid-EVAL.md` is a plan, not an eval.
  if (prose) return "docs";

  // The file's own name is the more specific signal, so it is read before its folders. Among
  // names, "test" wins: `agent-fixtures.test.ts` and `test_browser_eval.py` are tests.
  if (TEST_DELIMITED.test(stem) || TEST_CAMEL.test(stem)) return "tests";
  if (EVAL_DELIMITED.test(stem) || EVAL_CAMEL.test(stem)) return "evals";
  if (MOCK_DELIMITED.test(stem) || MOCK_CAMEL.test(stem)) return "mocks";

  // Among folders the narrower one wins: everything under `Tests/Fixtures/` is a fixture.
  if ((folderBits & FOLDER_EVAL) !== 0) return "evals";
  if ((folderBits & FOLDER_MOCK) !== 0) return "mocks";
  if ((folderBits & FOLDER_TEST) !== 0) return "tests";

  if (extension.length > 0 && DOC_EXTENSIONS.has(extension)) return "docs";
  // The whole name, never the stem: `LICENSE` and `CHANGELOG` are documents, but `changelog.ts`,
  // `security.ts` and `changes.css` are the code that serves them. A document with an extension
  // is already caught above, because its extension is prose or `.txt`.
  if (DOC_NAMES.has(lower)) return "docs";
  if ((folderBits & FOLDER_DOC) !== 0) return "docs";

  return "code";
}

/**
 * `items` in ``FILE_KINDS`` order, each read by `pathOf`: the "delineated diff" every changes list
 * shares. The sort is stable, so items of one kind keep the order they came in, and a list of one
 * kind comes back as the same array, so a view re-renders nothing.
 */
export function orderByKind<T>(
  items: readonly T[],
  pathOf: (item: T) => string,
  declaredGenerated?: ReadonlySet<string>,
): readonly T[] {
  const count = items.length;
  if (count < 2) return items;
  const firstRank = KIND_RANK[fileKind(pathOf(items[0]!), declaredGenerated)];
  let buckets: [T[], T[], T[], T[], T[], T[]] | null = null;
  for (let i = 1; i < count; i += 1) {
    const item = items[i]!;
    const rank = KIND_RANK[fileKind(pathOf(item), declaredGenerated)];
    if (buckets === null) {
      if (rank === firstRank) continue;
      buckets = [[], [], [], [], [], []];
      const firstBucket = buckets[firstRank]!;
      for (let j = 0; j < i; j += 1) firstBucket.push(items[j]!);
    }
    buckets[rank]!.push(item);
  }
  if (buckets === null) return items;
  const out: T[] = [];
  for (let rank = 0; rank < 6; rank += 1) {
    const bucket = buckets[rank]!;
    for (let i = 0; i < bucket.length; i += 1) out.push(bucket[i]!);
  }
  return out;
}

/**
 * The change's lines by kind, in ``FILE_KINDS`` order, leaving out a kind nothing touched.
 * `declaredGenerated` is the host's generated list, as in ``fileKind``.
 */
export function kindTotals(files: readonly ChangedFile[], declaredGenerated?: ReadonlySet<string>): KindTotal[] {
  const counts = [0, 0, 0, 0, 0, 0];
  const additions = [0, 0, 0, 0, 0, 0];
  const deletions = [0, 0, 0, 0, 0, 0];
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    const rank = KIND_RANK[fileKind(file.path, declaredGenerated)];
    counts[rank] = counts[rank]! + 1;
    additions[rank] = additions[rank]! + (file.additions ?? 0);
    deletions[rank] = deletions[rank]! + (file.deletions ?? 0);
  }
  const out: KindTotal[] = [];
  for (let rank = 0; rank < 6; rank += 1) {
    const count = counts[rank]!;
    if (count > 0) {
      out.push({
        kind: FILE_KINDS[rank]!,
        files: count,
        additions: additions[rank]!,
        deletions: deletions[rank]!,
      });
    }
  }
  return out;
}

/**
 * True when the change writes code and no test: the pull request card's "no tests" warning.
 * A change that is only docs, or only generated files, is not missing anything.
 */
export function missingTests(files: readonly ChangedFile[], declaredGenerated?: ReadonlySet<string>): boolean {
  let code = false;
  for (const file of files) {
    const kind = fileKind(file.path, declaredGenerated);
    if (kind === "tests") return false;
    if (kind === "code") code = true;
  }
  return code;
}
