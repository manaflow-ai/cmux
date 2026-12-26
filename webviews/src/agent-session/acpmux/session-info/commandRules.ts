// What the tray above the composer (subagents/SubagentTray.tsx) calls a background command, in words
// rather than the shell line (Leo, 2026-11-03, on tray lines reading `glaeda-gh wait run
// manaflow-ai/cmux/41762593154 --until done --timeout 3000 2>...`: "we should be able to parse these
// more... like instead of raw things, we should be able to deterministically/heuristically have
// stuff"; then: "tho isn't glaeda-gh mostly me? we can prob genearlize more stuff").
//
// A command is named, in this order, by:
// 1. what its call says it does: Claude's Bash `description`, which acpmux keeps on the process
//    (`BackgroundCommand.description`); Codex sends no such words;
// 2. the first configured rule that matches: the rules and presets a person lists under
//    `agentPane.display.commandLabels` in cmux-next.json (commandLabelSettings.ts), in their order;
// 3. the first rule of `COMMAND_RULES` that matches the program it runs. These know only command
//    shapes anyone runs (waits, test runners, builds and installs, git, `gh pr`, curl, docker,
//    `ssh HOST CMD`), never one team's own tools: those live in presets (commandRulePresets.ts);
// 4. its program and main argument (`cargo test`, `npm run lint`, `script.py`).
// The whole command stays the line's tooltip, and its expanded tail says it in full. A rule may also
// give the line an icon and a link (a pull request, a run), which a description does not remove.
//
// Before matching, the command is cut to the one program that does its work (`programWords`):
// leading comments, `cd X &&`, `export X=1;` and assignment-only steps go, then the `env`, `timeout
// 600`, `nohup` or `nice` wrapped around it, its redirections (`2>&1`, `> log`) and whatever its
// output is piped into (`| tail -5`), and every step after it. One pass over the text, quotes kept
// whole: nothing in here can backtrack.
import type { StringKey, StringValues, Translate } from "../i18n";
import { formatDuration } from "../conversation/turns";
import { commandWorkLabel } from "./commandWorkLabel";

/// A place a command is about: a pull request or a workflow run.
export type CommandLink = { url: string };

/// What one rule makes of a command: a pane string and its values (a built-in or preset rule), or
/// the words a person wrote (a rule from cmux-next.json).
export type RuleRead = (
  | {
      key: StringKey;
      values?: StringValues;
      /// A command run inside this one (`ssh HOST CMD`): its own label goes in `values.label`.
      inner?: string;
    }
  | { text: string }
) & { link?: CommandLink };

/// One rule: the program it is about, how it reads the program's words, and the icon its lines take.
export type CommandRule = {
  /// A stable name, for tests and the gallery.
  id: string;
  /// The program (the first word, a path's basename): only words whose program this is are read.
  /// None reads every command (a configured rule with only a pattern).
  program?: string | readonly string[];
  icon: string;
  /// The rule's reading of the program's words (the program first), or undefined when it does not
  /// apply.
  read: (words: readonly string[]) => RuleRead | undefined;
};

/// What the tray shows for a command.
export type CommandRead = {
  label: string;
  icon: string;
  link?: CommandLink;
  /// The rule that matched, if one did.
  rule?: string;
};

// ---- Reading words -------------------------------------------------------------------------------

const WS_SEMI_PIPE_RE = /[\s;|]/;

function isWordBreakCode(code: number, text: string, index: number): boolean {
  if (code < 128) {
    return (
      code === 32 ||
      code === 9 ||
      code === 10 ||
      code === 13 ||
      code === 11 ||
      code === 12 ||
      code === 59 ||
      code === 124
    );
  }
  return WS_SEMI_PIPE_RE.test(text[index]!);
}

/// Reads one word from `start`, pushes it into `words`, and returns where it ended.
function readWordInto(text: string, start: number, words: string[]): number {
  let word = "";
  let index = start;
  let segStart = start;
  let depth = 0;
  const length = text.length;
  while (index < length) {
    const code = text.charCodeAt(index);
    if (depth === 0 && isWordBreakCode(code, text, index)) break;
    // `&` ends a word unless it is part of a redirection (`2>&1`, `&>`).
    if (depth === 0 && code === 38 /* & */ && !(index === start || text.charCodeAt(index - 1) === 62 /* > */)) break;
    if (code === 39 /* ' */) {
      if (index > segStart) word += text.slice(segStart, index);
      const close = text.indexOf("'", index + 1);
      const stop = close < 0 ? length : close;
      if (stop > index + 1) word += text.slice(index + 1, stop);
      index = stop + 1;
      segStart = index;
      continue;
    }
    if (code === 34 /* " */) {
      if (index > segStart) word += text.slice(segStart, index);
      index += 1;
      let qStart = index;
      while (index < length) {
        const qCode = text.charCodeAt(index);
        if (qCode === 34 /* " */) break;
        if (qCode === 92 /* \ */ && index + 1 < length) {
          if (index > qStart) word += text.slice(qStart, index);
          word += text[index + 1]!;
          index += 2;
          qStart = index;
          continue;
        }
        index += 1;
      }
      if (index > qStart) word += text.slice(qStart, index);
      index += 1;
      segStart = index;
      continue;
    }
    if (code === 92 /* \ */ && index + 1 < length) {
      if (index > segStart) word += text.slice(segStart, index);
      word += text[index + 1]!;
      index += 2;
      segStart = index;
      continue;
    }
    if (code === 36 /* $ */ && text.charCodeAt(index + 1) === 40 /* ( */) {
      depth += 1;
      index += 2;
      continue;
    }
    if (code === 41 /* ) */ && depth > 0) depth -= 1;
    index += 1;
  }
  if (index > segStart) word = word ? word + text.slice(segStart, index) : text.slice(segStart, index);
  words.push(word);
  return Math.max(index, start + 1);
}

type LazyStep = { words: string[]; joiner?: string; start: number; nextStart: number };

/// Reads the next non-empty step starting at `from` without tokenizing later steps or heredoc bodies.
function readNextStep(text: string, from: number): LazyStep | undefined {
  const length = text.length;
  let index = from;
  let stepStart = from;
  let words: string[] = [];
  while (index < length) {
    const code = text.charCodeAt(index);
    if (
      code === 32 ||
      code === 9 ||
      code === 13 ||
      (code === 92 /* \ */ && text.charCodeAt(index + 1) === 10) /* \n */
    ) {
      index += code === 92 ? 2 : 1;
      continue;
    }
    if (code === 10 /* \n */ || code === 59 /* ; */) {
      index += 1;
      if (words.length > 0) return { words, joiner: ";", start: stepStart, nextStart: index };
      stepStart = index;
      continue;
    }
    if (code === 35 /* # */) {
      const end = text.indexOf("\n", index);
      index = end < 0 ? length : end;
      continue;
    }
    if (code === 38 /* & */ || code === 124 /* | */) {
      const nextCode = text.charCodeAt(index + 1);
      // `&>` and `|&` are redirections and pipes of both streams.
      if (code === 38 && nextCode === 62 /* > */) {
        index = readWordInto(text, index, words);
        continue;
      }
      const double = nextCode === code;
      const op = double ? (code === 38 ? "&&" : "||") : code === 38 ? "&" : "|";
      index += double ? 2 : code === 124 && nextCode === 38 ? 2 : 1;
      if (words.length > 0) return { words, joiner: op, start: stepStart, nextStart: index };
      stepStart = index;
      continue;
    }
    index = readWordInto(text, index, words);
  }
  return words.length > 0 ? { words, start: stepStart, nextStart: length } : undefined;
}

const ASSIGNMENT = /^[A-Za-z_]\w*=/;
/// A redirection, alone (`>`, `2>`) or with its target (`2>&1`, `>/dev/null`, `&>log`).
const REDIRECT = /^(?:\d*|&)(?:>>?|<|>&|<&)(.*)$/;

const EMPTY_VALUED: ReadonlySet<string> = new Set();
const ENV_VALUED = new Set(["-u", "-C", "-S"]);
const CAFFEINATE_VALUED = new Set(["-t", "-w"]);
const NICE_VALUED = new Set(["-n"]);
const TIMEOUT_VALUED = new Set(["-k", "-s", "--kill-after", "--signal"]);
const LEADING_DIGIT_RE = /^\d/;

/// A step that only sets the stage for the next: `cd X`, `export X=1`, `set -e`, assignments.
function isStaging(words: readonly string[]): boolean {
  const first = words[0];
  if (first === "cd" && words.length <= 2) return true;
  if (first === "export") {
    for (let i = 1; i < words.length; i += 1) {
      if (!ASSIGNMENT.test(words[i]!)) return false;
    }
    return true;
  }
  if (first === "set") {
    for (let i = 1; i < words.length; i += 1) {
      const w = words[i]!;
      const c = w.charCodeAt(0);
      if (c !== 45 && c !== 43 && w !== "pipefail") return false;
    }
    return true;
  }
  if ((first === "source" || first === ".") && words.length === 2) return true;
  for (let i = 0; i < words.length; i += 1) {
    if (!ASSIGNMENT.test(words[i]!)) return false;
  }
  return true;
}

/// Words in front of a program that only run it another way, and how many arguments each takes.
const WRAPPERS: Record<string, (words: readonly string[], at: number) => number> = {
  env: (words, at) => skipFlags(words, at + 1, ENV_VALUED),
  nohup: (_, at) => at + 1,
  time: (words, at) => skipFlags(words, at + 1),
  exec: (_, at) => at + 1,
  command: (_, at) => at + 1,
  caffeinate: (words, at) => skipFlags(words, at + 1, CAFFEINATE_VALUED),
  nice: (words, at) => skipFlags(words, at + 1, NICE_VALUED),
  timeout: (words, at) => {
    const next = skipFlags(words, at + 1, TIMEOUT_VALUED);
    // Its duration.
    return LEADING_DIGIT_RE.test(words[next] ?? "") ? next + 1 : next;
  },
};

/// The first word at or after `at` that is not a flag (or a flag's value, for those in `valued`).
function skipFlags(words: readonly string[], at: number, valued: ReadonlySet<string> = EMPTY_VALUED): number {
  let index = at;
  while (index < words.length && words[index]!.startsWith("-")) {
    index += valued.has(words[index]!) ? 2 : 1;
  }
  return index;
}

/// The words of the one program a command runs to do its work, its program first (see the top of
/// this file), or empty when it runs none.
export function programWords(command: string): string[] {
  return mainProgram(command).words.slice();
}

const MAIN_PROGRAM_KEPT = 64;
const mainProgramCache = new Map<string, { words: string[]; setup: string }>();

/// The program's words and the text of the setup steps before it (`SHA=$(git rev-parse HEAD); `),
/// whose substitutions are work the label still names (`commandRead`).
function mainProgram(command: string): { words: string[]; setup: string } {
  const cached = mainProgramCache.get(command);
  if (cached !== undefined) {
    mainProgramCache.delete(command);
    mainProgramCache.set(command, cached);
    return cached;
  }
  let cur = readNextStep(command, 0);
  let stepIndex = 0;
  // A staging step joined by `&&` or `;` sets the stage for the next one.
  while (cur && (cur.joiner === "&&" || cur.joiner === ";") && isStaging(cur.words)) {
    const next = readNextStep(command, cur.nextStart);
    if (!next) break;
    cur = next;
    stepIndex += 1;
  }
  const words = cur?.words ?? [];
  const setup = stepIndex > 0 && cur ? command.slice(0, cur.start) : "";
  // Its redirections, alone or with their target.
  let kept: string[] | undefined;
  for (let index = 0; index < words.length; index += 1) {
    const word = words[index]!;
    const match = word.indexOf(">") >= 0 || word.indexOf("<") >= 0 ? REDIRECT.exec(word) : null;
    if (!match) {
      if (kept !== undefined) kept.push(word);
    } else {
      if (kept === undefined) kept = words.slice(0, index);
      if (!match[1]) index += 1;
    }
  }
  const cleanWords = kept ?? words;
  let at = 0;
  for (;;) {
    while (at < cleanWords.length - 1 && cleanWords[at]!.indexOf("=") > 0 && ASSIGNMENT.test(cleanWords[at]!)) at += 1;
    const word = cleanWords[at] ?? "";
    const wrap = Object.hasOwn(WRAPPERS, word) ? WRAPPERS[word] : undefined;
    if (!wrap || at >= cleanWords.length - 1) break;
    const next = wrap(cleanWords, at);
    if (next <= at || next >= cleanWords.length) break;
    at = next;
  }
  const result = { words: at === 0 ? cleanWords : cleanWords.slice(at), setup };
  mainProgramCache.set(command, result);
  if (mainProgramCache.size > MAIN_PROGRAM_KEPT) {
    mainProgramCache.delete(mainProgramCache.keys().next().value as string);
  }
  return result;
}

// ---- Helpers rules share (commandRulePresets.ts reads with them too) ------------------------------

/// A flag's value: `--key v` or `--key=v` (any of `names`).
export function flag(words: readonly string[], ...names: string[]): string | undefined {
  for (let index = 0; index < words.length; index += 1) {
    const word = words[index]!;
    for (const name of names) {
      if (word === name) return words[index + 1];
      if (name.startsWith("--") && word.startsWith(`${name}=`)) return word.slice(name.length + 1);
    }
  }
  return undefined;
}

/// The arguments that are not flags, after the program and `skip` subcommand words. A flag in
/// `valued` takes the next word as its value.
export function positionals(
  words: readonly string[],
  skip: number,
  valued: ReadonlySet<string> = EMPTY_VALUED,
): string[] {
  const out: string[] = [];
  for (let index = 1 + skip; index < words.length; index += 1) {
    const word = words[index]!;
    if (word === "--") break;
    if (word.startsWith("-")) {
      if (valued.has(word)) index += 1;
      continue;
    }
    out.push(word);
  }
  return out;
}

export const OWNER_REPO = /^([\w.-]+)\/([\w.-]+)$/;
export const github = (owner: string, repo: string, path: string): CommandLink => ({
  url: `https://github.com/${owner}/${repo}/${path}`,
});

const PR_URL_RE = /^https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/pull\/(\d+)/;
const PR_FULL_RE = /^([\w.-]+)\/([\w.-]+)#(\d+)$/;
const PR_NUM_RE = /^#?(\d+)$/;
const SLEEP_SECONDS_RE = /^(\d+(?:\.\d+)?)([smhd]?)$/;
const SLEEP_SCALE: Readonly<Record<"" | "s" | "m" | "h" | "d", number>> = {
  "": 1,
  s: 1,
  m: 60,
  h: 3600,
  d: 86400,
};
const SHORT_COLON_RE = /::.*$/;
const SHORT_TEST_EXT_RE = /\.(?:test|spec)\.[cm]?[jt]sx?$/;
const SHORT_SRC_EXT_RE = /\.(?:[cm]?[jt]sx?|py)$/;
const HOST_OF_RE = /^(?:[a-z][\w+.-]*:\/\/)?(?:[^@/]*@)?([^/:?#]+)/i;
const PY_SLEEP_TIME_RE = /\btime\.sleep\(\s*(\d+(?:\.\d+)?)\s*\)/;
const PY_SLEEP_ONLY_RE = /^\s*(?:import time\s*[;\n]\s*)?time\.sleep\([^)]*\)\s*;?\s*$/;
const DIGITS_RE = /^\d+$/;
const REFS_HEADS_RE = /^refs\/heads\//;
const GIT_SUFFIX_RE = /\.git$/;
const FILE_TEST_FLAG_RE = /^-[efsd]$/;
const HTTP_URL_RE = /^https?:\/\//i;
const USER_AT_RE = /^[^@]*@/;
const WHITESPACE_RE = /\s+/;

const GH_VALUED = new Set(["-R", "--repo", "--match-head-commit", "-t", "--title", "-b", "--body", "-B", "--base"]);
const GIT_PUSH_VALUED = new Set(["-o", "--push-option", "--repo"]);
const GIT_CLONE_VALUED = new Set(["-b", "--branch", "--depth", "--filter", "-o", "--origin"]);
const JS_TEST_VALUED = new Set(["--timeout", "-t", "--test-name-pattern"]);
const PYTEST_VALUED = new Set(["-k", "-m", "-n", "--maxfail", "-p"]);
const PIP_VALUED = new Set(["-r"]);
const INSTALL_VALUED = new Set(["-r", "--requirement", "-c"]);
const GO_VALUED = new Set(["-run", "-o", "-tags", "-timeout", "-count", "-p"]);
const MAKE_VALUED = new Set(["-C", "-f", "-j"]);
const XCODEBUILD_VALUED = new Set([
  "-scheme",
  "-project",
  "-workspace",
  "-destination",
  "-configuration",
  "-derivedDataPath",
  "-only-testing",
  "-skip-testing",
  "-sdk",
  "-resultBundlePath",
  "-testPlan",
]);
const XCODEBUILD_KNOWN = new Set(["build", "test", "test-without-building", "build-for-testing"]);
const DOCKER_VALUED = new Set([
  "-t",
  "--tag",
  "-f",
  "--file",
  "-e",
  "--env",
  "-v",
  "--volume",
  "-p",
  "--publish",
  "--name",
  "-w",
  "--workdir",
  "--network",
  "--platform",
  "--entrypoint",
  "-u",
  "--user",
  "--build-arg",
]);
const SSH_VALUED = new Set([
  "-p",
  "-i",
  "-o",
  "-l",
  "-F",
  "-J",
  "-L",
  "-R",
  "-D",
  "-W",
  "-E",
  "-b",
  "-c",
  "-m",
  "-S",
  "-O",
  "-Q",
  "-w",
  "-e",
  "-I",
  "-B",
]);

/// A pull request named as `N`, `#N`, `owner/repo#N` or its URL, with the repo `-R` names.
export function pullRequest(
  target: string | undefined,
  repoFlag: string | undefined,
): { number: string; owner?: string; repo?: string } | undefined {
  if (!target) return undefined;
  const url = PR_URL_RE.exec(target);
  if (url) return { owner: url[1], repo: url[2], number: url[3]! };
  const full = PR_FULL_RE.exec(target);
  if (full) return { owner: full[1], repo: full[2], number: full[3]! };
  const number = PR_NUM_RE.exec(target)?.[1];
  if (!number) return undefined;
  const repo = repoFlag ? OWNER_REPO.exec(repoFlag) : null;
  return repo ? { owner: repo[1], repo: repo[2], number } : { number };
}

export const prName = (pr: { number: string; repo?: string }) =>
  pr.repo ? `${pr.repo}#${pr.number}` : `#${pr.number}`;
export const prLink = (pr: { number: string; owner?: string; repo?: string }) =>
  pr.owner && pr.repo ? github(pr.owner, pr.repo, `pull/${pr.number}`) : undefined;

/// Seconds in a `sleep` duration: `90`, `1.5`, `5m`, `2h`, `1d`.
function sleepSeconds(text: string | undefined): number | undefined {
  const match = SLEEP_SECONDS_RE.exec(text ?? "");
  if (!match) return undefined;
  const scale = SLEEP_SCALE[match[2] as "" | "s" | "m" | "h" | "d"];
  return Number(match[1]) * scale;
}

const waiting = (seconds: number | undefined): RuleRead | undefined =>
  seconds === undefined || !(seconds > 0)
    ? undefined
    : { key: "commandRules.waiting", values: { time: formatDuration(seconds * 1000) } };

/// A file or path as its short name: `test/composer-quiet.test.tsx` is `composer-quiet`,
/// `tests/test_api.py` is `test_api`.
const shortName = (path: string) =>
  lastPathSegment(path).replace(SHORT_COLON_RE, "").replace(SHORT_TEST_EXT_RE, "").replace(SHORT_SRC_EXT_RE, "");

export const titleCase = (word: string) => word.charAt(0).toUpperCase() + word.slice(1);

/// The program `words` run (a path's basename).
export function programOf(words: readonly string[]): string {
  const first = words[0];
  if (!first) return "";
  const slash = first.lastIndexOf("/");
  return slash >= 0 ? first.slice(slash + 1) : first;
}

const testOrBuild = (testing: boolean, target: string | undefined): RuleRead =>
  target
    ? { key: testing ? "commandRules.testing" : "commandRules.building", values: { target } }
    : { key: testing ? "commandRules.testingAll" : "commandRules.buildingAll" };

const installing = (target: string | undefined): RuleRead =>
  target ? { key: "commandRules.installing", values: { target } } : { key: "commandRules.installingDeps" };

/// A URL's host: `https://api.example.com/x` is `api.example.com`.
const hostOf = (url: string | undefined) => (url ? HOST_OF_RE.exec(url)?.[1] : undefined);

function cloneRepoName(source: string): string {
  let end = source.length;
  while (end > 0 && source.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return "";
  const slash = source.lastIndexOf("/", end - 1);
  const colon = source.lastIndexOf(":", end - 1);
  const cut = slash > colon ? slash : colon;
  const tail = cut >= 0 ? source.slice(cut + 1, end) : end === source.length ? source : source.slice(0, end);
  return tail.endsWith(".git") ? tail.replace(GIT_SUFFIX_RE, "") : tail;
}

// ---- The rules -----------------------------------------------------------------------------------

/// The built-in rules, first match wins. Each reads only the words of the one program a command
/// runs, and each knows a command shape anyone runs; a team's own tools are a preset
/// (commandRulePresets.ts) a person turns on in cmux-next.json.
export const COMMAND_RULES: readonly CommandRule[] = [
  {
    // `sleep 560`, `sleep 5m`.
    id: "sleep",
    program: "sleep",
    icon: "history",
    read: (words) => {
      let sum = 0;
      for (let i = 1; i < words.length; i += 1) {
        const seconds = sleepSeconds(words[i]);
        if (seconds === undefined) return undefined;
        sum += seconds;
      }
      return waiting(sum);
    },
  },
  {
    // `python3 -c "import time; time.sleep(560)"`, as agents wait without a shell `sleep`.
    id: "python-sleep",
    program: ["python", "python3"],
    icon: "history",
    read: (words) => {
      const code = flag(words, "-c");
      const seconds = code ? PY_SLEEP_TIME_RE.exec(code)?.[1] : undefined;
      return seconds && PY_SLEEP_ONLY_RE.test(code!) ? waiting(Number(seconds)) : undefined;
    },
  },
  {
    // `gh pr merge N`, `gh pr checks N --watch`, `gh pr create`, `gh run watch ID`.
    id: "gh",
    program: "gh",
    icon: "git.pullrequest",
    read: (words) => {
      const w1 = words[1];
      const w2 = words[2];
      if (w1 === "pr" && (w2 === "merge" || w2 === "checks")) {
        const repo = flag(words, "-R", "--repo");
        const pr = pullRequest(positionals(words, 2, GH_VALUED)[0], repo);
        if (!pr) return undefined;
        return w2 === "merge"
          ? { key: "commandRules.merging", values: { target: prName(pr) }, link: prLink(pr) }
          : words.includes("--watch")
            ? { key: "commandRules.waitChecks", values: { target: prName(pr) }, link: prLink(pr) }
            : undefined;
      }
      if (w1 === "pr" && w2 === "create") return { key: "commandRules.openingPr" };
      if (w1 === "run" && w2 === "watch") {
        const repo = flag(words, "-R", "--repo");
        const id = positionals(words, 2, GH_VALUED)[0];
        const owner = repo ? OWNER_REPO.exec(repo) : null;
        return {
          key: "commandRules.waitChecks",
          values: { target: owner ? owner[2]! : "CI" },
          link: owner && id && DIGITS_RE.test(id) ? github(owner[1]!, owner[2]!, `actions/runs/${id}`) : undefined,
        };
      }
      return undefined;
    },
  },
  {
    // `git push [-u] origin HEAD:refs/heads/x`, `git pull`, `git fetch`, `git commit -m x`,
    // `git clone URL`.
    id: "git",
    program: "git",
    icon: "git.branch",
    read: (words): RuleRead | undefined => {
      // `git -C DIR push`.
      const at = words[1] === "-C" ? 3 : 1;
      const sub = words[at];
      if (sub === "push") {
        const args = positionals(words, at, GIT_PUSH_VALUED);
        const rawRef = args[1];
        const colon = rawRef ? rawRef.lastIndexOf(":") : -1;
        const tail = rawRef ? (colon >= 0 ? rawRef.slice(colon + 1) : rawRef) : undefined;
        const ref = tail ? tail.replace(REFS_HEADS_RE, "") : undefined;
        return ref && ref !== "HEAD" && !ref.startsWith("+")
          ? { key: "commandRules.pushingBranch", values: { branch: ref } }
          : { key: "commandRules.pushing" };
      }
      if (sub === "pull") return { key: "commandRules.pulling" };
      if (sub === "fetch") return { key: "commandRules.fetching" };
      if (sub === "commit") return { key: "commandRules.committing" };
      if (sub === "clone") {
        const source = positionals(words, at, GIT_CLONE_VALUED)[0];
        const name = source ? cloneRepoName(source) : "";
        return name ? { key: "commandRules.cloning", values: { target: name } } : undefined;
      }
      return undefined;
    },
  },
  {
    // `until [ -s /tmp/x/review.out ]; do sleep 5; done; cat ...`, `while ! test -f done.txt; ...`:
    // a loop that waits for a file. Claude's Monitor calls wait this way.
    id: "wait-for-file",
    program: ["until", "while"],
    icon: "history",
    read: (words) => {
      let test = -1;
      for (let i = 0; i < words.length; i += 1) {
        const w = words[i];
        if (w === "[" || w === "[[" || w === "test") {
          test = i;
          break;
        }
      }
      if (test < 0) return undefined;
      let at = -1;
      for (let i = test + 1; i < words.length; i += 1) {
        if (FILE_TEST_FLAG_RE.test(words[i]!)) {
          at = i;
          break;
        }
      }
      const file = at < 0 ? undefined : words[at + 1];
      if (!file || file === "]" || file === "]]") return undefined;
      return { key: "commandRules.waitingForFile", values: { file: lastPathSegment(file) } };
    },
  },
  {
    // `cargo test -p acpmux`, `cargo build -p cmux-tui`, `cargo nextest run -p x`, `cargo install x`.
    id: "cargo",
    program: "cargo",
    icon: "mode.build",
    read: (words) => {
      let sub: string | undefined;
      for (let i = 1; i < words.length; i += 1) {
        const word = words[i]!;
        const c = word.charCodeAt(0);
        if (c !== 45 && c !== 43) {
          sub = word;
          break;
        }
      }
      if (sub === "install") return installing(positionals(words, 1).find((word) => word !== "install"));
      const testing = sub === "test" || sub === "nextest";
      if (!testing && sub !== "build" && sub !== "check" && sub !== "clippy") return undefined;
      return testOrBuild(testing, flag(words, "-p", "--package"));
    },
  },
  {
    // `bun test test/foo.test.tsx`, `npm test`, `pnpm run test`, `yarn build`, `npm ci`,
    // `bun add x`.
    id: "js",
    program: ["bun", "npm", "pnpm", "yarn"],
    icon: "mode.build",
    read: (words) => {
      const sub = words[1];
      const script = words[2];
      if (sub === "test" || ((sub === "run" || sub === "run-script") && script === "test")) {
        const file = sub === "test" ? positionals(words, 1, JS_TEST_VALUED)[0] : undefined;
        return testOrBuild(true, file ? shortName(file) : undefined);
      }
      if (sub === "build" || (sub === "run" && script === "build")) return testOrBuild(false, undefined);
      if (sub === "install" || sub === "i" || sub === "ci" || sub === "add") {
        return installing(sub === "ci" ? undefined : positionals(words, 1)[0]);
      }
      // `yarn` alone installs.
      if (words.length === 1 && programOf(words) === "yarn") return installing(undefined);
      return undefined;
    },
  },
  {
    // `pytest tests/test_api.py`, `python3 -m pytest -q`, `python3 -m pip install x`.
    id: "python",
    program: ["pytest", "python", "python3"],
    icon: "mode.build",
    read: (words) => {
      const isPytest = programOf(words) === "pytest";
      const module = isPytest ? "pytest" : flag(words, "-m");
      if (module !== "pytest" && module !== "pip") return undefined;
      const from = isPytest ? 0 : words.indexOf("-m") + 1;
      const rest = from === 0 ? words : words.slice(from);
      if (module === "pytest") {
        const file = positionals(rest, 0, PYTEST_VALUED)[0];
        return testOrBuild(true, file ? shortName(file) : undefined);
      }
      if (rest[1] === "install") return installing(positionals(rest, 1, PIP_VALUED)[0]);
      return undefined;
    },
  },
  {
    // `pip install -r requirements.txt`, `brew install x`, `apt-get install -y x`.
    id: "install",
    program: ["pip", "pip3", "brew", "apt", "apt-get", "uv"],
    icon: "package",
    read: (words) => {
      const isUv = programOf(words) === "uv";
      const at = isUv && words[1] === "pip" ? 2 : 1;
      if (words[at] !== "install" && !(isUv && words[1] === "sync")) return undefined;
      return installing(positionals(words, at, INSTALL_VALUED)[0]);
    },
  },
  {
    // `go test ./...`, `go test ./pkg/x`, `go build ./cmd/x`.
    id: "go",
    program: "go",
    icon: "mode.build",
    read: (words) => {
      if (words[1] !== "test" && words[1] !== "build") return undefined;
      const target = positionals(words, 1, GO_VALUED)[0];
      const named = target && !target.startsWith("./...") && target !== "." ? shortName(target) : undefined;
      return testOrBuild(words[1] === "test", named);
    },
  },
  {
    // `swift test --filter X`, `swift build -c release`.
    id: "swift",
    program: "swift",
    icon: "mode.build",
    read: (words) =>
      words[1] === "test" || words[1] === "build"
        ? testOrBuild(words[1] === "test", flag(words, "--filter", "--product", "--target"))
        : undefined,
  },
  {
    // `make`, `make -j8 all`, `make test`.
    id: "make",
    program: ["make", "gmake"],
    icon: "mode.build",
    read: (words) => {
      const pos = positionals(words, 0, MAKE_VALUED);
      let target: string | undefined;
      for (let i = 0; i < pos.length; i += 1) {
        if (!pos[i]!.includes("=")) {
          target = pos[i];
          break;
        }
      }
      if (target === "test" || target === "check") return testOrBuild(true, undefined);
      return testOrBuild(false, target && target !== "all" ? target : undefined);
    },
  },
  {
    // `xcodebuild -scheme cmux-unit test`, `xcodebuild -scheme X build`.
    id: "xcodebuild",
    program: "xcodebuild",
    icon: "mode.build",
    read: (words) => {
      for (let i = 0; i < words.length; i += 1) {
        const w = words[i]!;
        if (w === "-version" || w === "-showsdks" || w === "-list" || w.startsWith("-export")) return undefined;
      }
      const actions = positionals(words, 0, XCODEBUILD_VALUED);
      // Only a build or test reads as one; `clean`, `archive` or `-exportArchive` fall back.
      let testing = false;
      for (let i = 0; i < actions.length; i += 1) {
        const action = actions[i]!;
        if (!XCODEBUILD_KNOWN.has(action)) return undefined;
        if (action === "test" || action === "test-without-building") testing = true;
      }
      return testOrBuild(testing, flag(words, "-scheme"));
    },
  },
  {
    // `curl -fsSL https://api.example.com/x`, `wget URL`.
    id: "http",
    program: ["curl", "wget"],
    icon: "link.web",
    read: (words) => {
      let url: string | undefined;
      for (let i = 1; i < words.length; i += 1) {
        if (HTTP_URL_RE.test(words[i]!)) {
          url = words[i];
          break;
        }
      }
      const host = hostOf(url);
      return host ? { key: "commandRules.fetchingFrom", values: { host } } : undefined;
    },
  },
  {
    // `docker build -t app .`, `docker run --rm img`, `docker compose up -d`, `docker pull img`.
    id: "docker",
    program: ["docker", "podman", "docker-compose"],
    icon: "package",
    read: (words) => {
      const w1 = words[1];
      if (w1 === "build" || (w1 === "buildx" && words[2] === "build")) {
        const tag = flag(words, "-t", "--tag");
        const colon = tag ? tag.indexOf(":") : -1;
        return testOrBuild(false, tag ? (colon >= 0 ? tag.slice(0, colon) : tag) : undefined);
      }
      if (w1 === "run") {
        const image = positionals(words, 1, DOCKER_VALUED)[0];
        if (!image) return undefined;
        const at = image.indexOf("@");
        return { key: "commandRules.runningImage", values: { image: at >= 0 ? image.slice(0, at) : image } };
      }
      if (w1 === "pull") return positionals(words, 1)[0] ? { key: "commandRules.pulling" } : undefined;
      if ((w1 === "compose" && words[2] === "up") || (w1 === "up" && programOf(words) === "docker-compose"))
        return { key: "commandRules.startingContainers" };
      return undefined;
    },
  },
  {
    // `ssh mini-3 'cd x && make test'`: the inner command's label on its host.
    id: "ssh",
    program: ["ssh", "mosh"],
    icon: "machine.remote",
    read: (words) => {
      let index = 1;
      while (index < words.length && words[index]!.startsWith("-")) index += SSH_VALUED.has(words[index]!) ? 2 : 1;
      const target = words[index];
      if (!target) return undefined;
      const host = target.includes("@") ? target.replace(USER_AT_RE, "") : target;
      const inner =
        index + 1 < words.length
          ? words
              .slice(index + 1)
              .join(" ")
              .trim()
          : "";
      return inner
        ? { key: "commandRules.onHost", values: { host }, inner }
        : { key: "commandRules.ssh", values: { host } };
    },
  },
];

/// The rules by program, and those that read every program, in order.
type RuleIndex = { byProgram: Map<string, CommandRule[]>; any: CommandRule[] };

function addProgramRule(byProgram: Map<string, CommandRule[]>, program: string, rule: CommandRule): void {
  const list = byProgram.get(program);
  if (list) list.push(rule);
  else byProgram.set(program, [rule]);
}

function indexRules(rules: readonly CommandRule[]): RuleIndex {
  const index: RuleIndex = { byProgram: new Map(), any: [] };
  for (let i = 0; i < rules.length; i += 1) {
    const rule = rules[i]!;
    if (rule.program === undefined) {
      index.any.push(rule);
      continue;
    }
    if (typeof rule.program === "string") {
      addProgramRule(index.byProgram, rule.program, rule);
    } else {
      for (let j = 0; j < rule.program.length; j += 1) addProgramRule(index.byProgram, rule.program[j]!, rule);
    }
  }
  return index;
}

const BUILT_IN = indexRules(COMMAND_RULES);
const INDEXES = new WeakMap<readonly CommandRule[], RuleIndex>();
const indexOf = (rules: readonly CommandRule[]) => {
  let index = INDEXES.get(rules);
  if (!index) INDEXES.set(rules, (index = indexRules(rules)));
  return index;
};

/// The first rule of `index` that reads `words`. Rules for this program and rules for every program
/// keep their listed order between them.
function firstRead(index: RuleIndex, words: readonly string[]): { rule: CommandRule; read: RuleRead } | undefined {
  const byProgram = index.byProgram.get(programOf(words));
  if (byProgram) {
    for (let i = 0; i < byProgram.length; i += 1) {
      const rule = byProgram[i]!;
      const read = rule.read(words);
      if (read) return { rule, read };
    }
  }
  const any = index.any;
  for (let i = 0; i < any.length; i += 1) {
    const rule = any[i]!;
    const read = rule.read(words);
    if (read) return { rule, read };
  }
  return undefined;
}

/// The longest fallback word; a longer one ends in an ellipsis.
const WORD_MAX = 32;
const clip = (word: string) => (word.length > WORD_MAX ? `${word.slice(0, WORD_MAX - 1)}…` : word);

function lastPathSegment(word: string): string {
  let end = word.length;
  while (end > 0 && word.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return word;
  const slash = word.lastIndexOf("/", end - 1);
  return slash >= 0 ? word.slice(slash + 1, end) : end === word.length ? word : word.slice(0, end);
}

/// A command no rule knows: its program and its main argument (`npm run lint`, `python3 script.py`,
/// `make`), a path shortened to its last part.
export function fallbackLabel(words: readonly string[]): string | undefined {
  const program = programOf(words);
  if (!program) return undefined;
  let out = clip(program);
  let count = 1;
  for (let i = 1; i < words.length; i += 1) {
    const word = words[i]!;
    if (count >= 3 || word.charCodeAt(0) === 45 || ASSIGNMENT.test(word)) break;
    const part = word.indexOf("/") >= 0 ? lastPathSegment(word) : word;
    out += " " + clip(part);
    count += 1;
    // A subcommand runner names what it runs next (`npm run lint`, `bun run dev`); anything else
    // stops at its main argument.
    if (word !== "run" && word !== "exec" && word !== "x") break;
  }
  return out;
}

function matchProgram(
  words: readonly string[],
  configured: readonly CommandRule[],
): { rule: CommandRule; read: RuleRead } | undefined {
  return (configured.length ? firstRead(indexOf(configured), words) : undefined) ?? firstRead(BUILT_IN, words);
}

const EMPTY_RULES: readonly CommandRule[] = [];
const COMMAND_READ_KEPT = 512;
let commandReadFor:
  | {
      t: Translate;
      rules: readonly CommandRule[];
      plain: Map<string, CommandRead>;
      reads: Map<string, CommandRead>;
    }
  | undefined;

/// What a rule makes of a command's program, if one knows it: the configured rules (`configured`,
/// commandLabelSettings.ts) first, then the built-in ones.
export function ruleOf(
  command: string,
  configured: readonly CommandRule[] = EMPTY_RULES,
): { rule: CommandRule; read: RuleRead; setup: string } | undefined {
  const { words, setup } = mainProgram(command);
  const match = matchProgram(words, configured);
  return match ? { ...match, setup } : undefined;
}

/// The most words a description may have and still be only a nickname for the command ("hold",
/// "review result"): such a one is not enough on its own.
const TERSE_WORDS = 2;

/// A description, or, when it is only a word or two (Claude's Monitor calls, which an agent names
/// "hold" or "review result"), what the command does first and the agent's name for it after:
/// "Waiting 14m · hold" (Leo, 2026-11-04, on a tray of lines reading "Command hold": "what are these
/// holds"). A long description stays as it is; so does a short one when the command says no more
/// (Claude named the task only by its description, which then stands for the command too).
function describedLabel(description: string, command: string, reading: string | undefined): string {
  if (description.split(WHITESPACE_RE).length > TERSE_WORDS) return description;
  if (!reading || command.trim() === description) return description;
  if (reading.toLowerCase() === description.toLowerCase()) return reading;
  return `${reading} · ${description}`;
}

/// How deep `ssh a ssh b ...` reads before the inner command is named as it is.
const INNER_DEPTH = 3;

/// What the tray shows for a command: its call's description, else a configured or built-in rule's
/// words, else its program and main argument; the rule's icon and link either way.
export function commandRead(
  t: Translate,
  command: { command: string; description?: string },
  fallbackIcon = "terminal",
  configured: readonly CommandRule[] = EMPTY_RULES,
  depth = 0,
): CommandRead {
  const rulesKey = configured.length === 0 ? EMPTY_RULES : configured;
  const isPlainCache = depth === 0 && fallbackIcon === "terminal" && !command.description;
  let cacheKey: string | undefined;
  if (depth === 0) {
    if (commandReadFor?.t !== t || commandReadFor.rules !== rulesKey) {
      commandReadFor = { t, rules: rulesKey, plain: new Map(), reads: new Map() };
    }
    const map = isPlainCache ? commandReadFor.plain : commandReadFor.reads;
    cacheKey = isPlainCache
      ? command.command
      : `${fallbackIcon}\u0000${command.description ?? ""}\u0000${command.command}`;
    const kept = map.get(cacheKey);
    if (kept !== undefined) {
      if (map.size > COMMAND_READ_KEPT >> 1) {
        map.delete(cacheKey);
        map.set(cacheKey, kept);
      }
      return kept;
    }
  }
  const { words, setup } = mainProgram(command.command);
  const match = matchProgram(words, configured);
  const description = command.description?.trim();
  // A command run inside this one (`ssh HOST CMD`) is named by the same rules.
  const inner: CommandRead | undefined =
    match && "key" in match.read && match.read.inner !== undefined
      ? depth < INNER_DEPTH
        ? commandRead(t, { command: match.read.inner }, fallbackIcon, configured, depth + 1)
        : { label: match.read.inner, icon: fallbackIcon }
      : undefined;
  // A setup step's substitution runs work (`SHA=$(git rev-parse HEAD); cmux-ci run …`): it stays
  // named before the rule's words, as commandWorkLabel.ts names it (#34679). One in the program's
  // own arguments (`--key x-$(date +%s)`) is part of what the rule reads.
  const setupWork = match && setup ? commandWorkLabel(setup) : undefined;
  const ruled = !match
    ? undefined
    : "text" in match.read
      ? match.read.text
      : t(match.read.key, inner ? { ...match.read.values, label: inner.label } : match.read.values);
  const reading =
    (ruled && setupWork ? `${setupWork} · ${ruled}` : ruled) ||
    commandWorkLabel(command.command.trim()) ||
    fallbackLabel(words);
  const label = description ? describedLabel(description, command.command, reading) : reading || command.command;
  const link = match?.read.link ?? inner?.link;
  const result: CommandRead = {
    label,
    icon: (inner && inner.icon !== fallbackIcon ? inner.icon : match?.rule.icon) ?? fallbackIcon,
    ...(link ? { link } : {}),
    ...(match ? { rule: match.rule.id } : {}),
  };
  if (cacheKey !== undefined && commandReadFor !== undefined) {
    const map = isPlainCache ? commandReadFor.plain : commandReadFor.reads;
    map.set(cacheKey, result);
    if (map.size > COMMAND_READ_KEPT) {
      map.delete(map.keys().next().value as string);
    }
  }
  return result;
}
