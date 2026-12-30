// What a finished turn did and how it came out, for its closed "Worked for" line
// (workedLine.experiment.ts): counts of commands and changed files, the calls that failed, the
// tests' result and a pull request it opened or merged. Read from the calls the fold already holds
// (`workedRuns`): no model call, one pass over the turn's calls.
import type { Translate } from "../i18n";
import { pathKey, toolCanonical, type AcpmuxActivity } from "../model";
import { toolKind } from "../toolNames";
import { countsFailed } from "./toolGroups";
import { toolRunCategory, toolRunSummary } from "./toolRunSummary";
import { mcpCall } from "./mcpCalls";
import { editedPaths } from "../toolPaths";

export type WorkedOutcome = {
  commands: number;
  /// Distinct files the turn's edits changed.
  files: number;
  /// Calls that failed, the test runs among them left out (`tests` names those).
  failed: number;
  /// The last test run's result.
  tests?: "passed" | "failed";
  /// The last pull request a `gh pr create` or `gh pr merge` named in its output.
  pr?: { n: number; merged: boolean };
};

/// A command that runs a test suite.
const TEST_COMMAND =
  /\b(?:(?:bun|npm|pnpm|yarn|deno|cargo|go|swift|make|mix|dotnet)\s+(?:run\s+)?test\b|pytest\b|vitest\b|jest\b|rspec\b|xcodebuild\b[^\n]*\btest\b)/;
const PR_COMMAND = /\bgh\s+pr\s+(create|merge)\b/;
const PR_URL = /github\.com\/[\w.-]+\/[\w.-]+\/pull\/(\d+)/;
/// Outputs past this are not searched for a pull request's address: the label stays cheap.
const PR_OUTPUT_MAX = 16_000;

let lastScanHadTool = false;

/// The outcome of a turn's calls.
export function workedOutcome(items: readonly AcpmuxActivity[]): WorkedOutcome {
  const len = items.length;
  if (len === 0) {
    lastScanHadTool = false;
    return { commands: 0, files: 0, failed: 0 };
  }
  let hasTool = false;
  let commands = 0;
  let failed = 0;
  let tests: WorkedOutcome["tests"];
  let pr: WorkedOutcome["pr"];
  let firstFile: string | undefined;
  let files: Set<string> | undefined;
  let unnamedEdits = 0;

  for (let i = 0; i < len; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    hasTool = true;
    const isMcp = mcpCall(tool);
    const kind = isMcp ? undefined : toolKind(tool);
    const category = isMcp ? "used" : toolRunCategory(kind!);
    let isTest = false;
    let command = "";
    if (category === "ran") {
      commands += 1;
      command = tool.command ?? (kind === "execute" ? tool.title : "");
      if (
        command.length > 0 &&
        (command.includes("test") || command.includes("jest") || command.includes("rspec")) &&
        TEST_COMMAND.test(command)
      ) {
        isTest = true;
      }
    } else if (category === "edited") {
      const diffs = tool.diffs;
      if (diffs && diffs.length > 0) {
        for (let j = 0; j < diffs.length; j += 1) {
          const key = pathKey(diffs[j]!);
          if (files !== undefined) files.add(key);
          else if (firstFile === undefined) firstFile = key;
          else if (firstFile !== key) {
            files = new Set<string>();
            files.add(firstFile);
            files.add(key);
          }
        }
        const locs = tool.locations;
        if (locs) {
          for (let j = 0; j < locs.length; j += 1) {
            const key = pathKey(locs[j]!);
            if (files !== undefined) files.add(key);
            else if (firstFile === undefined) firstFile = key;
            else if (firstFile !== key) {
              files = new Set<string>();
              files.add(firstFile);
              files.add(key);
            }
          }
        }
      } else {
        const edited = editedPaths(tool);
        if (edited.length === 0) unnamedEdits += 1;
        else {
          for (let j = 0; j < edited.length; j += 1) {
            const path = edited[j]!;
            const key = toolCanonical(tool, path) ?? path;
            if (files !== undefined) files.add(key);
            else if (firstFile === undefined) firstFile = key;
            else if (firstFile !== key) {
              files = new Set<string>();
              files.add(firstFile);
              files.add(key);
            }
          }
        }
      }
    }
    const isFailed = countsFailed(tool);
    if (isTest && tool.status !== "pending" && tool.status !== "in_progress") {
      tests = isFailed ? "failed" : "passed";
    } else if (isFailed) {
      failed += 1;
    }
    if (
      category === "ran" &&
      !isFailed &&
      tool.output &&
      tool.output.length <= PR_OUTPUT_MAX &&
      command.includes("gh")
    ) {
      const prCommand = PR_COMMAND.exec(command);
      if (prCommand) {
        const url = PR_URL.exec(tool.output) ?? PR_URL.exec(command);
        if (url) pr = { n: Number(url[1]), merged: prCommand[1] === "merge" };
      }
    }
  }

  lastScanHadTool = hasTool;
  const fileCount = (files !== undefined ? files.size : firstFile !== undefined ? 1 : 0) + unnamedEdits;
  const outcome: WorkedOutcome = { commands, files: fileCount, failed };
  if (tests !== undefined) outcome.tests = tests;
  if (pr !== undefined) outcome.pr = pr;
  return outcome;
}

/// One part of the line: its words, and whether it is a failure (drawn in the failure red).
export type WorkedPart = { text: string; failed?: boolean };

/// The `counts` arm: "4 commands · 2 files", or nothing when the turn ran and changed nothing.
export function workedCountParts(t: Translate, outcome: WorkedOutcome): WorkedPart[] {
  const parts: WorkedPart[] = [];
  if (outcome.commands)
    parts.push({
      text:
        outcome.commands === 1 ? t("workedLine.commands.one") : t("workedLine.commands.other", { n: outcome.commands }),
    });
  if (outcome.files)
    parts.push({
      text: outcome.files === 1 ? t("workedLine.files.one") : t("workedLine.files.other", { n: outcome.files }),
    });
  return parts;
}

function appendResultParts(parts: WorkedPart[], t: Translate, outcome: WorkedOutcome): void {
  if (outcome.failed) parts.push({ text: t("tools.failedCount", { n: outcome.failed }), failed: true });
  if (outcome.tests === "failed") parts.push({ text: t("workedLine.testsFailed"), failed: true });
  if (outcome.tests === "passed") parts.push({ text: t("workedLine.testsPassed") });
  if (outcome.pr)
    parts.push({
      text: outcome.pr.merged
        ? t("workedLine.prMerged", { n: outcome.pr.n })
        : t("workedLine.prOpened", { n: outcome.pr.n }),
    });
}

/// How the turn came out: "2 failed", "tests failed", "opened PR #482", in that order.
export function workedResultParts(t: Translate, outcome: WorkedOutcome): WorkedPart[] {
  const parts: WorkedPart[] = [];
  appendResultParts(parts, t, outcome);
  return parts;
}

/// What the turn did, as a sentence of its edits and commands ("Edited 2 files and ran 4 commands"):
/// reads and searches are steps, not outcomes. A turn that edited and ran nothing reads as its run's
/// own sentence ("Read 6 files").
function workedWork(t: Translate, items: readonly AcpmuxActivity[], outcome: WorkedOutcome): string {
  const hasFiles = outcome.files > 0;
  const hasCommands = outcome.commands > 0;
  if (!hasFiles && !hasCommands) return toolRunSummary(t, items);
  let text: string;
  if (hasFiles && hasCommands) {
    const edited = outcome.files === 1 ? t("toolRun.edited.one") : t("toolRun.edited.other", { n: outcome.files });
    const ran = outcome.commands === 1 ? t("toolRun.ran.one") : t("toolRun.ran.other", { n: outcome.commands });
    text = `${edited}${t("toolRun.and")}${ran}`;
  } else if (hasFiles) {
    text = outcome.files === 1 ? t("toolRun.edited.one") : t("toolRun.edited.other", { n: outcome.files });
  } else {
    text = outcome.commands === 1 ? t("toolRun.ran.one") : t("toolRun.ran.other", { n: outcome.commands });
  }
  return text.charAt(0).toUpperCase() + text.slice(1);
}

/// The `outcome` arm: what the turn did ("Edited 2 files and ran 4 commands"), then how it came out.
export function workedOutcomeParts(t: Translate, items: readonly AcpmuxActivity[]): WorkedPart[] {
  if (items.length === 0) return [];
  const outcome = workedOutcome(items);
  if (!lastScanHadTool) return [];
  const parts: WorkedPart[] = [{ text: workedWork(t, items, outcome) }];
  appendResultParts(parts, t, outcome);
  return parts;
}

/// The `sentence` arm's words before the time: "Edited 2 files and ran 4 commands: tests failed",
/// or undefined when the turn made no call.
export function workedSentence(
  t: Translate,
  items: readonly AcpmuxActivity[],
): { work: string; results: WorkedPart[] } | undefined {
  if (items.length === 0) return undefined;
  const outcome = workedOutcome(items);
  if (!lastScanHadTool) return undefined;
  return { work: workedWork(t, items, outcome), results: workedResultParts(t, outcome) };
}
