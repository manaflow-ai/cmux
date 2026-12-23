// A run of calls and thoughts as the lines ToolRows (conversation/TurnRows.tsx) draws, by the same model
// functions: the groups, the folded runs, which are open, and each line's words. An entry with a card
// of its own (a sent message, an MCP call, a dispatch) is read from its component instead.
import { createElement } from "react";
import { toolFiles } from "../diff";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { stripsEnvelopeImages, toolImages } from "../toolImages";
import { toolKind } from "../toolNames";
import { toolLabel } from "../toolPaths";
import { experimentArm } from "../../../experiments/experiment";
import { backgroundReactionLook, marksNew } from "../conversation/backgroundReaction.experiment";
import { commandLine, commandLook, commandSaid } from "../conversation/commandActions";
import { commandFolder } from "../conversation/commandFolder";
import { useEditTotals as editTotalsOf } from "../conversation/editCountsModel";
import { cleanText, mcpCall } from "../conversation/mcpCalls";
import { copyTextResult } from "../conversation/clipboard";
import { wholeBlocksAfter } from "../conversation/markdownCut";
import { visibleToolItems } from "../conversation/mcpPresentation";
import { previewAddress } from "../conversation/previewChipModel";
import { readFullPath, readPath } from "../conversation/readPath";
import { RUNNING_TIME_FROM_MS } from "../conversation/RunningTime";
import { runScroll } from "../conversation/runScroll.experiment";
import { tagWord } from "../conversation/tagWord";
import { isQuietThought, isThought } from "../conversation/thoughts";
import { thoughtChoices } from "../conversation/thoughtChoices";
import { thoughtHead, thoughtTime } from "../conversation/thoughtRowModel";
import { callOutput, rowFailed, toolFailure, type ToolFailure } from "../conversation/toolFailure";
import { failureWord } from "../conversation/toolFailureCauseModel";
import {
  countsFailed,
  fileName,
  groupCalls,
  isRunning,
  runStretches,
  stretchStart,
  toolDuration,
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
import { stripAnsi, outputTail } from "../conversation/toolOutputModel";
import { fetchedPage, webSources, withoutLinks } from "../conversation/webSourceList";
import { WebSources } from "../conversation/WebSources";
import { writeCall } from "../conversation/writeLabelModel";
import { detailRows, resultId, type CallDetail, outputFold, renderedOutput } from "./callDetail";
import {
  isCapture,
  lineDisclosure,
  TOGGLE,
  type Capture,
  type Drawn,
  type MetalEnv,
  type Tool,
  disclosure,
} from "./drawn";
import { commandWords } from "./cmdInk";
import { counts, fileRow } from "./fileChange";
import { foundCard, foundRow, type Found } from "./foundCard";
import { shotsUnder } from "./md/pictures";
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

/** The action that shows all of a cut output that is Markdown, or its end again. */
const ALL = "all";
/** The action of a press on the page a call serves (schema.ts `MetalMarks`). */
const PAGE = "page";

type Around = readonly string[];

/** What a line opens to, worked out only while it is open: on the line itself, or as rows under it. */
type Card = () => Partial<MetalRow> | Under | { found: Found };
type Under = { under: CallDetail; copies?: string };

/** A call's line but for its words: `find` is what Find reads of them, `closed` only while the line is. */
type LineLook = {
  images?: readonly string[];
  /** It opens to nothing: its picture is only the small one at its end. */
  shut?: boolean;
  changed?: string[];
  hasDiff?: boolean;
  find?: MetalRow["find"];
  facts?: MetalRow["facts"];
  closed?: boolean;
};

/** Where `words` stand in `label`. */
const place = (label: string, words: string): MetalRow["find"] => {
  const at = words ? label.indexOf(words) : -1;
  return at < 0 ? undefined : [at, at + words.length];
};

/** The sources of a call are one capture for as long as the call is as it is: they are read once. */
const drawnSources = new WeakMap<Tool, Capture>();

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

  /** The rows drawn since `from` are in the scroll box the line over them opened (RunScroll.tsx `running`). */
  private box(from: number, items: readonly AcpmuxActivity[]): void {
    const { parts } = this.drawn;
    const line = parts[from - 1];
    if (experimentArm(runScroll) !== "box" || !line || isCapture(line)) return;
    if (items.some((item) => item.tool && isRunning(item.tool))) line.follows = true;
    for (const part of parts.slice(from)) part.run = [line.id, ...(part.run ?? [])];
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
    const from = this.drawn.parts.length;
    let thought = 0;
    items.forEach((item, at) => {
      if (item.tool) this.step(item, `${this.row.id}:step:${at}`, [key]);
      else if (item.kind === "note") this.note(item, `${this.row.id}:note:${at}`);
      else this.stepThought(item, thoughts[thought++]!, at === 0);
    });
    this.box(from, items);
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
    const from = this.drawn.parts.length;
    if (kind === "edits") {
      for (const file of files) this.drawn.parts.push(fileRow(this.env, key, file));
    }
    let thought = 0;
    for (const item of items) {
      if (!item.tool) this.stepThought(item, thoughtId(thought), thought++ === 0 && item === items[0]);
      else if (kind === "commands") this.command(item, inside, true);
      else if (kind !== "edits" || !item.tool.diffs?.length) this.call(item, inside, kind !== "edits");
    }
    if (kind !== "edits") this.box(from, items);
    else for (const part of this.drawn.parts.slice(from)) if (!isCapture(part)) part.inset = true;
  }

  private command(item: AcpmuxActivity, around: Around, step: boolean): void {
    const { t } = this.env;
    const tool = item.tool!;
    const foreground = isRunning(tool);
    const running = foreground || tool.background?.state === "running";
    const failure = rowFailed(tool) ? toolFailure(tool) : undefined;
    const read = tool.description?.trim() || tool.background ? undefined : readPath(tool);
    const short = commandLine(tool.command ?? "", commandLook(), !foreground);
    const said = read ? undefined : commandSaid(t, tool);
    const label = read
      ? readWords(this.env, read)
      : (said ?? (running ? short : t("tools.ranCommand", { command: short })));
    const word = tool.background
      ? tool.background.state === "failed"
        ? t("tools.failed")
        : undefined
      : failure && failureWord(t, failure, step);
    const icon = read ? "tool.read" : "tool.shell";
    const card = shellCard(this.env, tool, failure);
    // Find counts the line without its leading `cd`, so not one shortened past that, nor words that say what it did; open,
    // its card has it (CommandRow.tsx).
    const whole = short === commandFolder(tool.command ?? "").rest.trim();
    const find = !read && !said && whole ? place(label, short) : undefined;
    const facts = read ? fileFacts(this.env, tool, read, label) : undefined;
    this.callLine(tool, `${label}${this.backgroundWord(tool)}`, icon, word, around, card, {
      find,
      facts,
      closed: true,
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
    const shown: { command?: string } = {};
    const label =
      words?.label ??
      (read
        ? readWords(this.env, read)
        : toolLabel(
            tool,
            item.text,
            (command) => {
              shown.command = command;
              return running ? command : t("tools.ranCommand", { command });
            },
            cwd,
            running ? undefined : t("tools.ranUnnamed"),
          ));
    const shell = Boolean(tool.command) && (tool.kind === "execute" || tool.kind === "read");
    // A shell is read as a command line is, any other call by its words (ToolRow.tsx).
    const drawn = !shell || shown.command === tool.command?.trim();
    const images = toolImages(tool);
    const card = shell ? shellCard(this.env, tool, failure) : read ? undefined : callDetails(this.env, tool, failure);
    const icon = CALL_ICONS[(read ? "read" : toolKind(tool)) ?? ""] ?? "tool.group";
    this.callLine(
      tool,
      `${label}${this.backgroundWord(tool)}`,
      icon,
      failure && failureWord(t, failure, step),
      around,
      card,
      {
        images,
        shut: read !== undefined && !shell,
        changed: words?.counts,
        hasDiff: !shell && !read && Boolean(tool.diffs?.length),
        find: drawn ? [0, label.length] : undefined,
        facts: read ? fileFacts(this.env, tool, read, label) : undefined,
        closed: shell,
      },
    );
  }

  /** What stands at the end of a call's line (PreviewChip.tsx, ReactionMark.tsx, ApprovedMark.tsx). */
  private marks(tool: Tool): MetalRow["marks"] {
    const { t, previews } = this.env;
    const page = tool.background?.state === "running" ? previews?.byTool.get(tool.id) : undefined;
    const fresh = tool.reaction?.fresh && marksNew(experimentArm(backgroundReactionLook));
    if (!page && !fresh && !tool.approved) return undefined;
    return {
      ...(page && {
        page: { label: t("sessionInfo.servers.open", { url: page.url }), words: previewAddress(page.url) },
      }),
      ...(fresh && { fresh: t("backgroundReaction.new") }),
      ...(tool.approved && { approved: t("tools.approved") }),
    };
  }

  /** One call's line, open to its pictures and to its shell card, its files' changes or its output. */
  private callLine(
    tool: Tool,
    label: string,
    icon: string,
    word: string | undefined,
    around: Around,
    card: Card | undefined,
    { images = [], shut = false, changed, hasDiff = false, find, facts, closed = false }: LineLook = {},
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
      ...(running &&
        tool.startedAt !== undefined && {
          clock: {
            before: "",
            after: "",
            base: tool.startedAt + this.env.clockOffset,
            ...(foreground && { from: RUNNING_TIME_FROM_MS }),
          },
        }),
      ...(find && { find }),
      ...(facts && { facts }),
    };
    const marks = this.marks(tool);
    if (marks) row.marks = marks;
    const opens = !shut && Boolean(card || images.length || hasDiff);
    const open = opens && this.line(row, row.id, false, {}, around);
    if (images.length && this.env.markdown) this.say(shotsUnder(row.id, images, label, open));
    if (!opens) this.drawn.parts.push(row);
    if (marks?.page) this.serves(row.id, tool.id);
    this.sources(tool);
    if (!open) return;
    if (closed) delete row.find;
    const files = hasDiff ? toolFiles([tool]) : [];
    if (!files.length && card) this.open(row, card());
    for (const file of files) this.drawn.parts.push(fileRow(this.env, row.id, file));
  }

  /** What a finished search or fetch read, under its line (WebSources.tsx). */
  private sources(tool: Tool): void {
    const sources = webSources(tool);
    if (!sources.length) return;
    let drawn = drawnSources.get(tool);
    if (drawn?.row.id !== this.row.id) {
      const part = createElement(WebSources, { sources, fetched: fetchedPage(tool) });
      drawn = { capture: `${this.row.id}|${tool.id}:sources`, row: this.row, whole: false, part };
      drawnSources.set(tool, drawn);
    }
    delete drawn!.run;
    this.drawn.parts.push(drawn!);
  }

  /** A press on the page a call serves opens that, never the line. */
  private serves(id: string, toolId: string): void {
    const line = this.drawn.press.get(id);
    const { previews } = this.env;
    this.drawn.press.set(id, (action, from) => {
      if (action !== PAGE) return line?.(action, from);
      const page = previews?.byTool.get(toolId);
      if (page) previews!.open(page);
    });
  }

  private open(line: MetalRow, card: ReturnType<Card>): void {
    const { markdown } = this.env;
    if ("found" in card) {
      const id = resultId(line.id);
      const { parts } = card.found;
      this.drawn.parts.push(foundRow(this.env.t, id, card.found));
      return this.say({ id, text: "", streaming: false, plain: true, options: markdown!.reply, content: parts });
    }
    if (!("under" in card)) return this.rendered(Object.assign(line, card));
    const { under, copies } = card;
    const rows = detailRows(line.id, under);
    this.drawn.parts.push(...rows);
    if (copies !== undefined) this.drawn.press.set(resultId(line.id), () => copyTextResult(copies));
    for (const row of rows) this.rendered(row);
  }

  /** The Markdown of an argument or an output drawn as it is: a long output's only from the first whole block of its end. */
  private rendered(row: MetalRow): void {
    const { markdown } = this.env;
    const { id, fold, text = "" } = row;
    if (!markdown || row.look !== "markdown") return;
    const tail = fold && outputTail(text);
    let shown = text;
    if (tail !== undefined) {
      const { open, press } = disclosure(this.env, this.row.id, `${id}:all`, false);
      const others = this.drawn.press.get(id);
      this.drawn.press.set(id, (action) => (action === ALL ? press(action) : others?.(action)));
      row.fold = { ...fold!, press: ALL, ...(open && { open: true as const }) };
      if (!open) shown = wholeBlocksAfter(tail) || tail;
    }
    this.say({ id, text: shown, streaming: false, plain: true, options: markdown.reply });
  }

  private say(words: NonNullable<Drawn["words"]>[number]): void {
    (this.drawn.words ??= []).push(words);
  }

  private backgroundWord(tool: Tool): string {
    const state = tool.background?.state;
    return state && state !== "running" ? ` · ${this.env.t(`bgTask.state.${state}`)}` : "";
  }

  private note(item: AcpmuxActivity, id: string): void {
    this.drawn.parts.push({ id, v: 0, k: "note", label: item.text, find: [0, item.text.length] });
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
    const took = thoughtTime(item);
    const row: MetalRow = {
      id,
      v: 0,
      k: "line",
      icon: "tool.thought",
      label: head.line || this.env.t("tools.thought"),
      ...(head.title && { heading: true as const }),
      ...(head.gap && { gap: true as const }),
      ...(took && { took }),
      ...(head.line && { find: [0, head.line.length] as const }),
    };
    if (head.rest) {
      const key = this.env.view === "normal" ? id : `${this.env.view}:${id}`;
      const open = thoughtChoices.get(key) ?? opens;
      row.toggle = TOGGLE;
      if (open) {
        row.open = true;
        row.text = head.rest;
      }
      this.drawn.press.set(id, () => void thoughtChoices.set(key, !(thoughtChoices.get(key) ?? opens)));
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

/** A shell call's opened card (ShellBlock.tsx): its command, what it printed, and what stands around them. */
function shellCard({ t, wraps }: MetalEnv, tool: Tool, failure: ToolFailure | undefined): Card | undefined {
  const output = (failure?.output ?? tool.output)?.replace(/\n$/, "");
  if (tool.command === undefined && !output) return undefined;
  return () => {
    const text = output && stripAnsi(output);
    const { folder, rest } = commandFolder(tool.command ?? "");
    const live = isRunning(tool) || tool.background?.state === "running";
    const took = live ? undefined : toolDuration(t, tool);
    const code = failure?.exitCode ?? tool.exitCode ?? tool.background?.exitCode;
    return {
      ...(tool.command !== undefined && commandWords(rest)),
      ...(text && { text, fold: outputFold(t) }),
      ...(folder && { folder }),
      ...(took && { took }),
      ...(code && { exit: t("shell.exit", { code }) }),
      wrap: wraps.output(text),
    };
  };
}

const readName = (path: string) => path.replace(/\/+$/, "").split("/").pop() || path;
const readWords = ({ t }: MetalEnv, path: string) => t("command.read", { file: readName(path) });

/** The file's name in `label`, which says that `tool` read `path`: its card has the whole path (ReadLabel.tsx). */
function fileFacts({ cwd }: MetalEnv, tool: Tool, path: string, label: string): MetalRow["facts"] {
  const at = place(label, readName(path));
  return at && [{ at, value: readFullPath(path, tool, cwd), code: true }];
}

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

/** What a call that is no shell and changed no file opens to: its input's fields over its result (ToolRow.tsx). */
function callDetails(
  { t, cwd, wraps, markdown }: MetalEnv,
  tool: Tool,
  failure: ToolFailure | undefined,
): Card | undefined {
  const returned = callOutput(tool, failure);
  // A search's links are among its sources.
  const output = returned && withoutLinks(tool, returned);
  const result = output
    ? toolResult(output, cleanText, stripsEnvelopeImages(tool), {
        kind: tool.kind,
        title: tool.title,
        description: tool.description,
      })
    : undefined;
  const found = result?.text.trim() ? result : undefined;
  const fields = opensToFields(tool, failure) ? inputFields(tool.inputSummary) : undefined;
  if (!found && !fields) return undefined;
  return () => {
    const text = found && stripAnsi(found.text);
    // What a read or a search found stands alone, with no input over it.
    const card = failure ? undefined : foundCard(tool, result?.text, cwd);
    if (card) return markdown ? { found: card } : { text };
    const output = {
      text,
      fold: outputFold(t),
      wrap: wraps.output(text),
      ...(found?.lang === "markdown" && renderedOutput(t)),
    };
    // Under its sources, it is no longer the line's own.
    if (!fields) return webSources(tool).length ? { under: { output } } : output;
    const copy = { id: "copy", label: t("tools.detail.copyOutput"), icon: "action.copy" };
    return {
      under: {
        input: { head: t("tools.detail.input"), fields },
        ...(text && { output: { head: t("tools.detail.output"), ...output, copy } }),
      },
      ...(found && { copies: found.text }),
    };
  };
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
