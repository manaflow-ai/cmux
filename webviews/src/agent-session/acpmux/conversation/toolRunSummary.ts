// A run of tool calls between two pieces of text, summarized once it settles:
// "Edited a file and read 6 files", opened to list the calls.
import type { Translate } from "../i18n";
import { pathKey, toolCanonical, type AcpmuxActivity } from "../model";
import { toolKind } from "../toolNames";
import { editedPaths } from "../toolPaths";
import { mcpCall } from "./mcpCalls";

/// What a call did.
export type ToolRunCategory = "used" | "edited" | "read" | "searched" | "web" | "ran";

/// ACP tool kinds (`ToolKind`) to the summary's categories.
export function toolRunCategory(kind?: string): ToolRunCategory {
  switch (kind) {
    case "edit":
    case "delete":
    case "move":
    case "fileChange":
      return "edited";
    case "read":
      return "read";
    case "search":
      return "searched";
    case "fetch":
      return "web";
    case "execute":
      return "ran";
    default:
      return "used";
  }
}

/// What one call did, by its canonical tool (toolNames.ts `toolKind`). An MCP call used a tool
/// whatever kind its harness gives it (Codex says "execute" for every one).
function callCategory(tool: NonNullable<AcpmuxActivity["tool"]>): ToolRunCategory {
  return mcpCall(tool) ? "used" : toolRunCategory(toolKind(tool));
}

/// A run the Codex-style runs (Debug toggle) settle folds under one summary line once it holds two
/// or more calls, or one call with the thinking around it: a lone call kept its thought on a row of
/// its own, so a collapsed turn still showed its thinking (Lawrence, 2026-11-24: "we also still show
/// too much thinking when a turn is fully collapsed"). Otherwise every run lists its calls
/// (TurnRows.tsx `shouldFoldToolRun`).
export function isFoldedRun(items: readonly AcpmuxActivity[]): boolean {
  let calls = 0;
  for (let i = 0; i < items.length; i += 1) {
    if (!items[i]!.tool) continue;
    calls += 1;
    if (calls >= 2) return true;
  }
  return calls === 1 && items.length > 1;
}

/// The categories a run's calls fall in, in the order the run first did each, as the Codex app
/// names a collapsed run ("Edited files, read files, ran commands"; Leo 2026-10-22: "this is
/// pretty good ui: … the collapsing i mean").
export function toolRunCategories(items: readonly AcpmuxActivity[]): ToolRunCategory[] {
  const out: ToolRunCategory[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    const category = callCategory(tool);
    if (!out.includes(category)) out.push(category);
  }
  return out;
}

/// The run's main kind of work, for its glyph: edits when it made any (what the run changed), else
/// the category with the most calls, the earlier one on a tie.
export function mainToolRunCategory(items: readonly AcpmuxActivity[]): ToolRunCategory | undefined {
  const counts = new Map<ToolRunCategory, number>();
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    const category = callCategory(tool);
    if (category === "edited") return "edited";
    counts.set(category, (counts.get(category) ?? 0) + 1);
  }
  let main: ToolRunCategory | undefined;
  let maxCount = 0;
  for (const [category, n] of counts) {
    if (main === undefined || n > maxCount) {
      main = category;
      maxCount = n;
    }
  }
  return main;
}

/// Whether the run did more than one kind of work, so its glyph is the several-tools one, not one
/// kind's. Reads and searches count as one kind: both draw the magnifier (ToolRun.tsx `runIcon`).
export function isMixedToolRun(items: readonly AcpmuxActivity[]): boolean {
  let firstKind: ToolRunCategory | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    const raw = callCategory(tool);
    const kind = raw === "read" ? "searched" : raw;
    if (firstKind === undefined) firstKind = kind;
    else if (kind !== firstKind) return true;
  }
  return false;
}

function collectRunStats(items: readonly AcpmuxActivity[]) {
  const tools: AcpmuxActivity[] = [];
  const categories: ToolRunCategory[] = [];
  const counts: Partial<Record<ToolRunCategory, number>> = {};
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (!item.tool) continue;
    tools.push(item);
    const category = callCategory(item.tool);
    const prev = counts[category];
    if (prev === undefined) {
      categories.push(category);
      counts[category] = 1;
    } else {
      counts[category] = prev + 1;
    }
  }
  return { tools, categories, counts };
}

/// The run's sentence (Lucas, 2026-11-06: Codex parity): the two most telling
/// kinds of work by name, commands and edits first, then the calls those two leave out as "performed
/// N other actions", joined as a sentence: "Read 3 files and ran 2 commands", "Ran 2 commands,
/// edited a file, and performed 2 other actions". Reads count the distinct files they opened, edits the files they changed,
/// every other category its calls; a finished-background lead stays first.
export function toolRunSummary(t: Translate, items: readonly AcpmuxActivity[]): string {
  const { tools, categories, counts } = collectRunStats(items);
  // Pick up to 2 highest-priority categories (tie-breaking by first-seen order), then preserve first-seen order.
  let firstIdx = -1;
  let firstPri = Number.POSITIVE_INFINITY;
  let secondIdx = -1;
  let secondPri = Number.POSITIVE_INFINITY;
  for (let i = 0; i < categories.length; i += 1) {
    const pri = summaryPriority(categories[i]!);
    if (pri < firstPri) {
      secondIdx = firstIdx;
      secondPri = firstPri;
      firstIdx = i;
      firstPri = pri;
    } else if (pri < secondPri) {
      secondIdx = i;
      secondPri = pri;
    }
  }
  const phrases: string[] = [];
  let pickedCalls = 0;
  const addPicked = (idx: number) => {
    const category = categories[idx]!;
    const count = counts[category] ?? 0;
    phrases.push(categoryPhrase(t, tools, category, count));
    pickedCalls += count;
  };
  if (firstIdx >= 0 && secondIdx >= 0) {
    if (firstIdx < secondIdx) {
      addPicked(firstIdx);
      addPicked(secondIdx);
    } else {
      addPicked(secondIdx);
      addPicked(firstIdx);
    }
  } else if (firstIdx >= 0) {
    addPicked(firstIdx);
  }
  const rest = tools.length - pickedCalls;
  if (rest > 0) phrases.push(t("toolRun.otherActions", { n: rest }));
  const finished = finishedBackgroundPhrase(t, items);
  if (finished) phrases.unshift(finished);
  // Catalog joiners, not Intl.ListFormat: its unit lists join zh-Hans with nothing and add
  // conjunctions some languages do not use here.
  let text = "";
  if (phrases.length === 1) {
    text = phrases[0]!;
  } else if (phrases.length === 2) {
    text = `${phrases[0]!}${t("toolRun.and")}${phrases[1]!}`;
  } else if (phrases.length >= 3) {
    const sep = t("toolRun.separator");
    text = phrases[0]!;
    for (let i = 1; i < phrases.length - 1; i += 1) text += `${sep}${phrases[i]!}`;
    text += `${t("toolRun.serialAnd")}${phrases[phrases.length - 1]!}`;
  }
  return text.charAt(0).toUpperCase() + text.slice(1);
}

/// The order for naming a run's work: commands and edits say most, other tools least.
function summaryPriority(category: ToolRunCategory): number {
  switch (category) {
    case "ran":
    case "edited":
      return 0;
    case "used":
      return 2;
    default:
      return 1;
  }
}

/// The summary's phrases, one per category in the order the run first did each ("read 6 files",
/// "ran 4 commands"), lower case as they read inside a line; a message run's line
/// (messageRuns.ts) puts them between its own.
export function toolRunPhrases(t: Translate, items: readonly AcpmuxActivity[]): string[] {
  const { tools, categories, counts } = collectRunStats(items);
  const finished = finishedBackgroundPhrase(t, items);
  const out: string[] = [];
  if (finished) out.push(finished);
  for (let i = 0; i < categories.length; i += 1) {
    const category = categories[i]!;
    out.push(categoryPhrase(t, tools, category, counts[category] ?? 0));
  }
  return out;
}

/// One category's phrase, lower case as it reads inside a line: "read 6 files", "ran 4 commands".
function categoryPhrase(
  t: Translate,
  tools: readonly AcpmuxActivity[],
  category: ToolRunCategory,
  count: number,
): string {
  const n = category === "edited" ? editedFiles(tools) : category === "read" ? readFiles(tools) : count;
  const one = n === 1;
  switch (category) {
    case "used":
      return one ? t("toolRun.used.one") : t("toolRun.used.other", { n });
    case "edited":
      return one ? t("toolRun.edited.one") : t("toolRun.edited.other", { n });
    case "read":
      return one ? t("toolRun.read.one") : t("toolRun.read.other", { n });
    case "searched":
      return one ? t("toolRun.searched.one") : t("toolRun.searched.other", { n });
    case "web":
      return t("toolRun.web");
    case "ran":
      return one ? t("toolRun.ran.one") : t("toolRun.ran.other", { n });
  }
}

/// The background tasks a run's calls started that have ended (finished, failed or stopped), as the
/// lead of its summary: "finished 6 background tasks", the way Claude Code desktop opens a run's
/// header ("Finished 6 background tasks, ran 5 commands (4 failed)"; Leo, 2026-11-03: "claude code
/// desktop's summarization of tool calls/parsing of them seem kinda good?"). Undefined with none.
/// The calls still count where they belong ("ran 5 commands"): a background shell is a command too.
export function finishedBackgroundPhrase(t: Translate, items: readonly AcpmuxActivity[]): string | undefined {
  let n = 0;
  for (const item of items) if (item.tool?.background && item.tool.background.state !== "running") n += 1;
  if (n === 0) return undefined;
  return n === 1 ? t("toolRun.finishedBackground.one") : t("toolRun.finishedBackground.other", { n });
}

/// The distinct files a run's reads opened, by their locations, or one per read without any.
function readFiles(tools: readonly AcpmuxActivity[]): number {
  const paths = new Set<string>();
  let unnamed = 0;
  for (const { tool } of tools) {
    if (callCategory(tool!) !== "read") continue;
    const locations = tool!.locations ?? [];
    if (!locations.length) unnamed += 1;
    for (const location of locations) paths.add(pathKey(location));
  }
  return paths.size + unnamed;
}

/// The files a run's edits changed: one Codex change can edit several, so a call counts each
/// file its diffs and locations name; one with no diff, each file its input names (a
/// multi-file patch, toolPaths.ts); or one when it names none. One file is one `pathKey`.
function editedFiles(tools: readonly AcpmuxActivity[]): number {
  const paths = new Set<string>();
  let unnamed = 0;
  for (let i = 0; i < tools.length; i += 1) {
    const tool = tools[i]!.tool!;
    if (toolRunCategory(toolKind(tool)) !== "edited") continue;
    let count = 0;
    if (tool.diffs && tool.diffs.length > 0) {
      for (let d = 0; d < tool.diffs.length; d += 1) {
        paths.add(pathKey(tool.diffs[d]!));
        count += 1;
      }
      if (tool.locations) {
        for (let l = 0; l < tool.locations.length; l += 1) {
          paths.add(pathKey(tool.locations[l]!));
          count += 1;
        }
      }
    } else {
      const edited = editedPaths(tool);
      for (let e = 0; e < edited.length; e += 1) {
        const path = edited[e]!;
        paths.add(toolCanonical(tool, path) ?? path);
        count += 1;
      }
    }
    if (count === 0) unnamed += 1;
  }
  return paths.size + unnamed;
}
