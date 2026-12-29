// Rule presets: sets of command rules for one team's or one tool's own programs, which the built-in
// table (commandRules.ts) leaves out because nobody else runs them (Leo, 2026-11-03: "tho isn't
// glaeda-gh mostly me? we can prob genearlize more stuff"). A person turns one on by its name in
// cmux-next.json, before or between their own rules:
//
//   "agentPane": { "display": { "commandLabels": ["cmux-fleet", { "program": "deploy", ... }] } }
//
// A preset is code, not data, so its words are pane strings in every locale and it can read a
// command as closely as a built-in rule does. A new one is a new entry below with its own tests in
// test/command-rules.test.ts.
import {
  github,
  OWNER_REPO,
  prLink,
  prName,
  programOf,
  programWords,
  pullRequest,
  titleCase,
  type CommandRule,
  type RuleRead,
} from "./commandRules";

const RUN_SLUG_RE = /^([\w.-]+)\/([\w.-]+)\/(\d+)$/;
const RUN_URL_RE = /^https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/actions\/runs\/(\d+)/;
const RUN_PR_RE = /(?:^|[-_/#])(\d{4,6})(?=$|[-_/])/;

function isWaitValuedFlag(word: string): boolean {
  switch (word) {
    case "--until":
    case "--timeout":
    case "--sha":
    case "--rescue-grace":
    case "--author":
    case "--match":
    case "--since":
    case "--contains":
      return true;
    default:
      return false;
  }
}

function readSingleLongFlag(words: readonly string[], name: string, prefix: string): string | undefined {
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i]!;
    if (word === name) return words[i + 1];
    if (word.startsWith(prefix)) return word.slice(prefix.length);
  }
  return undefined;
}

function readTwoFlag(
  words: readonly string[],
  start: number,
  shortFlag: string,
  longFlag: string,
  longPrefix: string,
): string | undefined {
  for (let i = start; i < words.length; i += 1) {
    const word = words[i]!;
    if (word === shortFlag || word === longFlag) return words[i + 1];
    if (word.startsWith(longPrefix)) return word.slice(longPrefix.length);
  }
  return undefined;
}

/// manaflow's fleet tools: `glaeda-gh` (CI waits), `cmux-ci` (fleet tests and runs) and `sessions` /
/// `lane-place` (agent sessions).
const CMUX_FLEET: readonly CommandRule[] = [
  {
    // `glaeda-gh wait run OWNER/REPO/RUN_ID ...`, `glaeda-gh wait pr OWNER/REPO N` (or `OWNER/REPO#N`).
    id: "glaeda-wait",
    program: "glaeda-gh",
    icon: "status.inprogress",
    read: (words) => {
      if (words[1] !== "wait") return undefined;
      const sub = words[2];
      if (sub !== "run" && sub !== "pr") return undefined;
      let target: string | undefined;
      let extra: string | undefined;
      for (let index = 3; index < words.length; index += 1) {
        const word = words[index]!;
        if (word === "--") break;
        if (word.charCodeAt(0) === 45) {
          if (isWaitValuedFlag(word)) index += 1;
          continue;
        }
        if (target === undefined) target = word;
        else {
          extra = word;
          break;
        }
      }
      if (sub === "run") {
        const text = target ?? "";
        const run = text.startsWith("https://") ? RUN_URL_RE.exec(text) : RUN_SLUG_RE.exec(text);
        if (!run) return { key: "commandRules.waitChecks", values: { target: "CI" } };
        return {
          key: "commandRules.waitChecks",
          values: { target: run[2]! },
          link: github(run[1]!, run[2]!, `actions/runs/${run[3]}`),
        };
      }
      const repo = target !== undefined ? OWNER_REPO.exec(target) : null;
      const pr = pullRequest(repo ? extra : target, repo ? target : undefined);
      if (!pr) return { key: "commandRules.waitChecks", values: { target: "CI" } };
      return { key: "commandRules.waitChecks", values: { target: prName(pr) }, link: prLink(pr) };
    },
  },
  {
    // `cmux-ci test --setup playwright ... -- CMD`, `cmux-ci run --key ...-34769-...`,
    // `cmux-ci compile-check`.
    id: "cmux-ci",
    program: "cmux-ci",
    icon: "cloud",
    read: (words): RuleRead | undefined => {
      const sub = words[1];
      if (sub === "test") {
        const setup = readSingleLongFlag(words, "--setup", "--setup=");
        if (setup) return { key: "commandRules.fleetTestsOf", values: { what: titleCase(setup) } };
        const dash = words.indexOf("--");
        let innerCmd = "";
        if (dash >= 0 && dash + 1 < words.length) {
          innerCmd = words[dash + 1]!;
          for (let i = dash + 2; i < words.length; i += 1) innerCmd += ` ${words[i]!}`;
        }
        const inner = innerCmd ? programWords(innerCmd) : [];
        const program = programOf(inner);
        // A script run through a shell names nothing worth the line.
        if (!program || program === "bash" || program === "sh" || program === "zsh")
          return { key: "commandRules.fleetTests" };
        const detail = inner[1] && inner[1].charCodeAt(0) !== 45 ? `${program} ${inner[1]}` : program;
        const crate = program === "cargo" ? readTwoFlag(inner, 0, "-p", "--package", "--package=") : undefined;
        return { key: "commandRules.fleetTestsOf", values: { what: crate ? `${detail} ${crate}` : detail } };
      }
      if (sub === "run") {
        // A PR number inside the run's key: `sr2c-ctx-34769-$(date +%s)`.
        const key = readSingleLongFlag(words, "--key", "--key=");
        const pr = key ? RUN_PR_RE.exec(key)?.[1] : undefined;
        return pr
          ? { key: "commandRules.fleetRunFor", values: { target: `#${pr}` } }
          : { key: "commandRules.fleetRun" };
      }
      if (sub === "compile-check") return { key: "commandRules.fleetCompile" };
      return undefined;
    },
  },
  {
    // `sessions new -n "Session Info drag handles" --brief b.md`, `lane-place ...` (its old name).
    id: "sessions-new",
    program: ["sessions", "lane-place"],
    icon: "agent.session",
    read: (words) => {
      const at = programOf(words) === "lane-place" ? 0 : 1;
      if (at === 1 && words[1] !== "new") return undefined;
      const name = readTwoFlag(words, at, "-n", "--name", "--name=");
      return name
        ? { key: "commandRules.startingSessionNamed", values: { name } }
        : { key: "commandRules.startingSession" };
    },
  },
];

/// Every preset by the name cmux-next.json lists it under.
export const COMMAND_RULE_PRESETS: Readonly<Record<string, readonly CommandRule[]>> = {
  "cmux-fleet": CMUX_FLEET,
};
