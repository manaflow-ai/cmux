// A run of calls and thoughts as the lines ToolRows (conversation/TurnRows.tsx) draws, by the same model
// functions: the groups, the folded runs, which are open, and each line's words. An entry with a card
// of its own (a sent message, an MCP call, a dispatch) is read from its component instead.
import { editPatch, toolFiles } from "../diff";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { stripsEnvelopeImages, toolImages } from "../toolImages";
import { toolKind } from "../toolNames";
import { toolLabel } from "../toolPaths";
import { commandLine, commandLook, commandSaid } from "../conversation/commandActions";
import { useEditTotals as editTotalsOf } from "../conversation/editCountsModel";
import { cleanText, mcpCall } from "../conversation/mcpCalls";
import { visibleToolItems } from "../conversation/mcpPresentation";
import { readPath } from "../conversation/readPath";
import { RUNNING_TIME_FROM_MS } from "../conversation/RunningTime";
import { tagWord } from "../conversation/tagWord";
import { isQuietThought, isThought } from "../conversation/thoughts";
import { thoughtChoices } from "../conversation/thoughtChoices";
import { thoughtHead } from "../conversation/thoughtRowModel";
import { callOutput, rowFailed, toolFailure, type ToolFailure } from "../conversation/toolFailure";
import { failureWord } from "../conversation/toolFailureCauseModel";
import {
  countsFailed,
  fileName,
  groupCalls,
  isRunning,
  runStretches,
  stretchStart,
  toolGroupKind,
  toolGroupLabel,
  toolGroups,
  type RunStretch,
  type ToolGroupKind,
} from "../conversation/toolGroups";
import { inputFields, opensToFields } from "../conversation/toolInputFields";
import { toolResult } from "../conversation/toolResult";
import { isMixedToolRun, mainToolRunCategory, toolRunSummary } from "../conversation/toolRunSummary";
import { callDisclosureKey, callDisclosureKeys, type DisclosureLinks } from "../conversation/transcriptDisclosureModel";
import { groupDisclosureKey, runDisclosureKey, runLinks, thoughtIds } from "../conversation/turnRowsModel";
import { writeCall } from "../conversation/writeLabelModel";
import { lineDisclosure, TOGGLE, type Drawn, type MetalEnv, type Tool } from "./drawn";
import type { MetalRow } from "./schema";

const GROUP_ICONS: Record<ToolGroupKind, string> = {
  commands: "tool.shell",
  reads: "tool.read",
  edits: "action.edit",
  searches: "tool.search",
};
const RUN_ICONS: Record<string, string> = {
  mixed: "tool.multiple",
  edited: "action.edit",
  read: "tool.search",
  searched: "tool.search",
  web: "link.web",
  ran: "tool.shell",
};
const CALL_ICONS: Record<string, string> = {
  read: "tool.read",
  edit: "action.edit",
  delete: "action.edit",
  move: "action.edit",
  fileChange: "action.edit",
  search: "tool.search",
  execute: "tool.shell",
  fetch: "link.web",
};

/** A picture over this many characters stays on the page. */
const IMAGE_CHARS = 1_500_000;

type Around = readonly string[];

class ToolProjection {
  readonly drawn: Drawn = { parts: [], press: new Map() };
  constructor(
    private readonly row: AcpmuxRow,
    private readonly env: MetalEnv,
  ) {}

  /** A line with its disclosure: `lines` are drawn under it while it is open. */
  private line(row: MetalRow, key: string, opens: boolean, links: DisclosureLinks, around: Around): boolean {
    const { open, press } = lineDisclosure(this.env, this.row.id, key, opens, links, around);
    row.toggle = TOGGLE;
    if (open) row.open = true;
    this.drawn.press.set(row.id, press);
    this.drawn.parts.push(row);
    return open;
  }

  run(stretch: RunStretch, opens: boolean, thoughtsBefore: number): void {
    const { t } = this.env;
    const { items } = stretch;
    const key = runDisclosureKey(stretch, this.row.id);
    const failures = items.filter((item) => item.tool && countsFailed(item.tool)).length;
    const totals = editTotalsOf(items);
    const category = isMixedToolRun(items) ? "mixed" : mainToolRunCategory(items);
    const thoughts = items
      .filter((item) => !item.tool && item.kind !== "note")
      .map((_, at) => `${this.row.id}:thought:${thoughtsBefore + at}`);
    const open = this.line(
      {
        id: key,
        v: 0,
        k: "line",
        icon: RUN_ICONS[category ?? ""] ?? "tool.group",
        label: toolRunSummary(t, items),
        ...(failures > 0 && { word: `(${t("tools.failedCount", { n: failures })})` }),
        ...(totals && { counts: counts(totals.additions, totals.deletions, false) }),
      },
      key,
      opens || this.holdsThought(items),
      { ...runLinks(stretch, this.row.id), members: callDisclosureKeys(items), thoughts },
      [],
    );
    if (!open) return;
    let thought = 0;
    items.forEach((item, at) => {
      if (item.tool) this.step(item, `${this.row.id}:step:${at}`, [key]);
      else if (item.kind === "note") this.note(item, `${this.row.id}:note:${at}`);
      else this.stepThought(item, thoughts[thought++]!, at === 0);
    });
  }

  /** A call in an opened run, as ToolRunSteps draws it. */
  private step(item: AcpmuxActivity, stepId: string, around: Around): void {
    const tool = item.tool!;
    if (mcpCall(tool)) this.capture(tool.id || stepId, [item]);
    else if (toolGroupKind(tool) === "edits" && tool.diffs?.length)
      this.group("edits", [item], `group:edits:${tool.id || stepId}`, true, [], around, 0);
    else if (tool.kind === "execute" && tool.command && !toolImages(tool).length) this.command(item, around, true);
    else this.call(item, around, true);
  }

  group(
    kind: ToolGroupKind,
    items: readonly AcpmuxActivity[],
    key: string,
    folded: boolean,
    runLine: Around,
    around: Around,
    thoughtsBefore: number,
  ): void {
    const { t } = this.env;
    const tools = groupCalls(items).map((item) => item.tool!);
    const single = tools.length === 1 ? tools[0] : undefined;
    const files = kind === "edits" ? toolFiles(tools) : [];
    const failures = tools.filter(countsFailed).length;
    const failure = single && toolFailure(single);
    const description = single?.description?.trim() || undefined;
    const write = kind === "edits" && single && !description ? writeCall(single) : undefined;
    const totals = editTotalsOf(items);
    const thoughtId = (n: number) => `${this.row.id}:thought:${thoughtsBefore + n}`;
    const thoughts = items.filter((item) => !item.tool).map((_, n) => thoughtId(n));
    const words = write && single ? writeWords(this.env, single) : undefined;
    const open = this.line(
      {
        id: key,
        v: 0,
        k: "line",
        icon: GROUP_ICONS[kind],
        ...(tools.some(isRunning) && { state: "running" as const }),
        label:
          words?.label ??
          description ??
          toolGroupLabel(
            t,
            kind,
            items,
            files.map((file) => file.path),
          ),
        ...(words?.counts
          ? { counts: words.counts }
          : !words && totals && { counts: counts(totals.additions, totals.deletions, kind === "edits") }),
        ...(failures > 0 && {
          word: failure ? failureWord(t, failure) : `(${t("tools.failedCount", { n: failures })})`,
        }),
      },
      key,
      (kind !== "edits" && !folded) || this.holdsThought(items),
      { inherits: runLine, closedBy: runLine, members: callDisclosureKeys(items), thoughts },
      around,
    );
    if (!open) return;
    const inside = [...around, key];
    if (kind === "edits") {
      for (const file of files)
        this.drawn.parts.push({
          id: `${key}:${file.path}`,
          v: 0,
          k: "diff",
          icon: "diff.file",
          label: file.displayPath,
          counts: counts(file.additions, file.deletions, true),
          open: true,
          text: file.edits.map((edit) => editPatch(file, edit)).join(""),
        });
    }
    let thought = 0;
    for (const item of items) {
      if (!item.tool) this.stepThought(item, thoughtId(thought), thought++ === 0 && item === items[0]);
      else if (kind === "commands") this.command(item, inside, true);
      else if (kind !== "edits" || !item.tool.diffs?.length) this.call(item, inside, kind !== "edits");
    }
  }

  private command(item: AcpmuxActivity, around: Around, step: boolean): void {
    const { t } = this.env;
    const tool = item.tool!;
    const foreground = isRunning(tool);
    const running = foreground || tool.background?.state === "running";
    const failure = rowFailed(tool) ? toolFailure(tool) : undefined;
    const read = tool.description?.trim() || tool.background ? undefined : readPath(tool);
    const short = commandLine(tool.command ?? "", commandLook(), !foreground);
    const label = read
      ? readWords(this.env, read)
      : (commandSaid(t, tool) ?? (running ? short : t("tools.ranCommand", { command: short })));
    const word = tool.background
      ? tool.background.state === "failed"
        ? t("tools.failed")
        : undefined
      : failure && failureWord(t, failure, step);
    this.callLine(tool, `${label}${this.backgroundWord(tool)}`, read ? "tool.read" : "tool.shell", word, around, {
      cmd: tool.command,
      text: (failure?.output ?? tool.output)?.replace(/\n$/, ""),
    });
  }

  private call(item: AcpmuxActivity, around: Around, step: boolean): void {
    const { t, cwd } = this.env;
    const tool = item.tool!;
    const foreground = isRunning(tool);
    const running = foreground || tool.background?.state === "running";
    const failure = rowFailed(tool) ? toolFailure(tool) : undefined;
    const description = tool.description?.trim();
    const write = description ? undefined : writeCall(tool);
    const read = description || write ? undefined : readPath(tool);
    const words = write ? writeWords(this.env, tool) : undefined;
    const label =
      words?.label ??
      (read
        ? readWords(this.env, read)
        : toolLabel(
            tool,
            item.text,
            (command) => (running ? command : t("tools.ranCommand", { command })),
            cwd,
            running ? undefined : t("tools.ranUnnamed"),
          ));
    const shell = Boolean(tool.command) && (tool.kind === "execute" || tool.kind === "read");
    const images = toolImages(tool);
    const details = shell
      ? { cmd: tool.command, text: (failure?.output ?? tool.output)?.replace(/\n$/, "") }
      : read
        ? {}
        : { text: callDetails(tool, failure) };
    const icon = CALL_ICONS[(read ? "read" : toolKind(tool)) ?? ""] ?? "tool.group";
    const image = images.find((source) => source.startsWith("data:") && source.length <= IMAGE_CHARS);
    this.callLine(
      tool,
      `${label}${this.backgroundWord(tool)}`,
      icon,
      failure && failureWord(t, failure, step),
      around,
      { ...details, image },
      words?.counts,
    );
  }

  /** One call's line, open to its shell card, its output or its picture. */
  private callLine(
    tool: Tool,
    label: string,
    icon: string,
    word: string | undefined,
    around: Around,
    details: { cmd?: string; text?: string; image?: string },
    changed?: string[],
  ): void {
    const foreground = isRunning(tool);
    const running = foreground || tool.background?.state === "running";
    const row: MetalRow = {
      id: callDisclosureKey(tool.id),
      v: 0,
      k: "line",
      icon,
      label,
      ...(running && { state: "running" as const }),
      ...(word && { word: tagWord(word) }),
      ...(changed && { counts: changed }),
      ...(details.image && { image: details.image }),
      ...(running &&
        tool.startedAt !== undefined && {
          clock: {
            before: "",
            after: "",
            base: tool.startedAt + this.env.clockOffset,
            ...(foreground && { from: RUNNING_TIME_FROM_MS }),
          },
        }),
    };
    if (details.cmd === undefined && !details.text && !details.image) {
      this.drawn.parts.push(row);
      return;
    }
    if (!this.line(row, callDisclosureKey(tool.id), false, {}, around)) return;
    if (details.cmd !== undefined) row.cmd = details.cmd;
    if (details.text) row.text = details.text;
  }

  private backgroundWord(tool: Tool): string {
    const state = tool.background?.state;
    return state && state !== "running" ? ` · ${this.env.t(`bgTask.state.${state}`)}` : "";
  }

  private note(item: AcpmuxActivity, id: string): void {
    this.drawn.parts.push({ id, v: 0, k: "note", label: item.text });
  }

  /** A thought as its own line, or whole while it streams (ThoughtRow). */
  thought(item: AcpmuxActivity, id: string, streaming: boolean): void {
    const text = item.text.trim();
    if (!text || (!streaming && isQuietThought(item))) return;
    if (!streaming) return this.stepThought(item, id, false, this.env.view !== "normal");
    const label = this.env.t("thinking");
    this.drawn.parts.push({ id, v: 0, k: "line", icon: "tool.thought", label, state: "running", open: true, text });
  }

  private stepThought(item: AcpmuxActivity, id: string, lead: boolean, opens = lead && this.env.view !== "normal") {
    if (isQuietThought(item)) return;
    const head = thoughtHead(item.text.trim());
    const row: MetalRow = {
      id,
      v: 0,
      k: "line",
      icon: "tool.thought",
      label: head.line || this.env.t("tools.thought"),
    };
    if (head.rest) {
      const key = this.env.view === "normal" ? id : `${this.env.view}:${id}`;
      const open = thoughtChoices.get(key) ?? opens;
      row.toggle = TOGGLE;
      if (open) {
        row.open = true;
        row.text = head.rest;
      }
      this.drawn.press.set(id, () => thoughtChoices.set(key, !(thoughtChoices.get(key) ?? opens)));
    }
    this.drawn.parts.push(row);
  }

  capture(id: string, items: AcpmuxActivity[]): void {
    const row = { ...this.row, items, foldRun: undefined, live: undefined };
    this.drawn.parts.push({ capture: `${this.row.id}|${id}`, row, whole: false });
  }

  one(item: AcpmuxActivity, id: string, around: Around, streaming: boolean): void {
    if (item.kind === "note") this.note(item, id);
    else if (item.tool) this.call(item, around, false);
    else this.thought(item, id, streaming);
  }

  private holdsThought(items: readonly AcpmuxActivity[]): boolean {
    return (this.env.view === "thinking" || this.env.keepThoughts) && items.some(isThought);
  }
}

const counts = (additions: number, deletions: number, zero: boolean): string[] =>
  zero || deletions > 0 ? [`+${additions}`, `-${deletions}`] : [`+${additions}`];

const readWords = ({ t }: MetalEnv, path: string) =>
  t("command.read", { file: path.replace(/\/+$/, "").split("/").pop() || path });

/** WriteLabel's words: "Writing notes.md", then "Wrote notes.md" and its counts. */
function writeWords({ t }: MetalEnv, tool: Tool): { label: string; counts?: string[] } | undefined {
  const write = writeCall(tool);
  if (!write) return undefined;
  const done = tool.status === "completed";
  if (!write.path) return { label: t(done ? "tools.wrote.unnamed" : "tools.writing.unnamed") };
  const label = t(done ? "tools.wrote.file" : "tools.writing.file", { file: fileName(write.path) });
  if (!done || !write.counts) return { label };
  const { additions, deletions } = write.counts;
  return { label, counts: deletions === undefined ? [`+${additions}`] : [`+${additions}`, `-${deletions}`] };
}

/** What a call that is not a shell opens to: its diff, or its input's fields over its result. */
function callDetails(tool: Tool, failure: ToolFailure | undefined): string | undefined {
  if (tool.diffs?.length)
    return toolFiles([tool])
      .flatMap((file) => file.edits.map((edit) => editPatch(file, edit)))
      .join("");
  const output = callOutput(tool, failure);
  const result = output
    ? toolResult(output, cleanText, stripsEnvelopeImages(tool), {
        kind: tool.kind,
        title: tool.title,
        description: tool.description,
      })
    : undefined;
  const fields = opensToFields(tool, failure) ? inputFields(tool.inputSummary) : undefined;
  const lines = (fields ?? []).map((field) => `${field.key}: ${field.text}`);
  if (result?.text.trim()) lines.push(result.text);
  return lines.join("\n") || undefined;
}

export function projectTools(row: AcpmuxRow, env: MetalEnv): Drawn {
  const items = visibleToolItems(row.items, false) ?? [];
  const groups = toolGroups(items);
  const thoughts = thoughtIds(groups);
  const out = new ToolProjection(row, env);
  for (const stretch of runStretches({ foldRun: row.foldRun }, groups)) {
    const start = stretchStart(row, stretch);
    const key = runDisclosureKey(stretch, row.id);
    if (stretch.fold) {
      out.run(stretch, start.lineOpen, thoughts[stretch.from] ?? 0);
      continue;
    }
    stretch.groups.forEach((group, offset) => {
      const at = stretch.from + offset;
      if (group.type === "group") {
        const links = group.kind === "edits" ? [] : [key];
        const line = groupDisclosureKey(group, at, row.id)!;
        out.group(group.kind, group.items, line, start.groupsClosed, links, [], thoughts[at] ?? 0);
      } else if (group.type === "item") {
        const id =
          group.item.tool || group.item.kind === "note" ? `${row.id}:${at}` : `${row.id}:thought:${thoughts[at]}`;
        out.one(group.item, id, [], row.live === true && at === groups.length - 1);
      } else {
        const own = "items" in group ? group.items : [group.item];
        // A batch is one call with an entry per message: its first entry's component draws them all.
        const id = own[0]?.tool?.id ?? `${at}`;
        const last = out.drawn.parts.at(-1);
        if (last && "capture" in last && last.capture === `${row.id}|${id}`) return;
        out.capture(id, [...own]);
      }
    });
  }
  return out.drawn;
}
