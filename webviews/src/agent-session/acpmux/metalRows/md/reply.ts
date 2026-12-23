// One Markdown text as the app's rows have it. Its blocks are parsed as the page parses them, a streaming one's
// as it grows, and a block is read again only when its text, its options or an answer it was read by changed.
import { replyFolders } from "../../chips/replyFolders";
import { IncrementalMarkdown, type KeyedBlock } from "../../conversation/incrementalMarkdown";
import type { InlineOptions } from "../../conversation/inlineMarkdown";
import { markdownOptions, noteRank } from "../../conversation/markdownOptions";
import type { DrawnMarkdown, WordOptions } from "../../conversation/markdownReads";
import {
  dataUrlsOverBudget,
  footnoteOrder,
  MAX_REPLY_DATA_URLS,
  parseMarkdown,
  type MdBlock,
} from "../../conversation/markdownModel";
import { ReplyScan } from "../../conversation/replyScan";
import type { ReferenceScope } from "../../conversation/bareReferences";
import { readBlock, readCall, type CallPart } from "./blocks";
import { readFound, type FoundPart } from "./found";
import { readShots, type ShotsPart } from "./pictures";
import { readBand, readLine, type PromptContent, type PromptPart } from "./prompt";
import { Reading, type MarkdownEnv } from "./reading";
import type { MetalBand, MetalBlock } from "./schema";
import type { At } from "./spans";

/** Markdown, or the `content` of a prompt, of which `text` is what a copy writes, of what a call found, of its card or its pictures. */
export type Source = DrawnMarkdown & {
  content?: readonly (PromptContent[number] | FoundPart | CallPart | ShotsPart)[];
};
export type ReplySource = Source & { env: MarkdownEnv };

/** A block to read; one of a Markdown part has the part's options and folders. `key`: its place, when that is not its index. */
type Placed = { key?: string; block: MdBlock | Part; opts?: InlineOptions; folders?: string };
type Part = PromptPart | FoundPart | CallPart | ShotsPart;

type Read = { out: MetalBlock[]; reading: Reading; opts: InlineOptions; arriving: boolean; folders: string };

const sameOptions = (a: WordOptions, b: WordOptions) =>
  a === b || (Object.keys({ ...a, ...b }) as (keyof WordOptions)[]).every((key) => a[key] === b[key]);

const same = (a: ReplySource, b: ReplySource) =>
  a.text === b.text &&
  a.content === b.content &&
  a.streaming === b.streaming &&
  a.messageAt === b.messageAt &&
  a.plain === b.plain &&
  a.env === b.env &&
  a.place.scope === b.place.scope &&
  a.place.host === b.place.host &&
  sameOptions(a.options, b.options);

export class Reply {
  /** Its blocks as they stand; undefined until all were read once. */
  md: MetalBlock[] | undefined;
  /** What a prompt has over its bubble. */
  over: MetalBand[] = [];
  /** The app says the reader is near it: what it does without is asked for at once. */
  near = false;
  private source: ReplySource | undefined;
  private parser: IncrementalMarkdown | undefined;
  private scan: ReplyScan | undefined;
  private blocks: readonly Placed[] = [];
  private opts: { key: string; value: InlineOptions } | undefined;
  private folders = "";
  private kept = new Map<Placed["block"], Read>();
  private next: Map<Placed["block"], Read> | undefined;

  /** `row`: the transcript row it is in, `id`: its own. */
  constructor(
    readonly row: string,
    private readonly id: string,
  ) {}

  /** Reads `source`, until `over` at most; false when blocks are left to read, for another call. */
  read(source: ReplySource, over: () => boolean): boolean {
    if (this.md && this.source && same(this.source, source) && this.stands) return true;
    if (!this.next || !this.source || !same(this.source, source)) this.begin(source);
    const { blocks } = this;
    const next = this.next!;
    const last = blocks.length - 1;
    let done = 0;
    for (let index = next.size; index < blocks.length; index += 1) {
      const { key = `${index}`, block, opts = this.opts!.value, folders = this.folders } = blocks[index]!;
      const arriving = source.streaming && index === last;
      const held = this.kept.get(block);
      if (held && held.opts === opts && held.arriving === arriving && held.folders === folders && held.reading.stands) {
        next.set(block, held);
        continue;
      }
      // One block at least is read, whatever it costs.
      if (done > 0 && over()) return false;
      done += 1;
      const reading = new Reading(source.env, source.place);
      const open = arriving && block.type === "code" && block.open === true;
      const at = { reading, folders: folders ? folders.split("\n") : [], f: 0 };
      const stage = open ? "open" : source.plain ? "plain" : "final";
      const place = { row: this.row, path: `${this.id}|${key}` };
      const out = isPart(block)
        ? readPart(block, at, place)
        : readBlock(block, { opts, at, stage, arriving, ...place });
      next.set(block, { out, reading, opts, arriving, folders });
      if (this.near) ask(reading);
    }
    this.kept = next;
    this.next = undefined;
    this.md = this.joined();
    if (!source.streaming) this.rest();
    return true;
  }

  /** What it is written as, and its blocks as they were read of it. */
  get words(): (ReplySource & { md: MetalBlock[] }) | undefined {
    return this.source && this.md && { ...this.source, md: this.md };
  }

  /** Every answer it was read by still stands. */
  get stands(): boolean {
    for (const { reading } of this.kept.values()) if (!reading.stands) return false;
    return true;
  }

  /** Another answer could change it. */
  get waits(): boolean {
    for (const { reading } of this.kept.values()) if (reading.waits) return true;
    return false;
  }

  /** A bare `#N` in it is read by `scope` now. True when that changes nothing: there is none. */
  rescope(scope: ReferenceScope | null): boolean {
    if (!this.source || this.next || this.waits) return false;
    this.source = { ...this.source, place: { ...this.source.place, scope } };
    return true;
  }

  /** It is drawn without an answer nobody asked for. */
  get asks(): boolean {
    if (this.near) return false;
    for (const { reading } of this.kept.values()) if (reading.asks.length) return true;
    return false;
  }

  /** The reader is near it. */
  come(): void {
    this.near = true;
    for (const { reading } of this.kept.values()) ask(reading);
  }

  private begin(source: ReplySource): void {
    const { text, streaming, messageAt, options, env, place } = source;
    const { source: old } = this;
    this.source = source;
    // The reader is at the end of a reply that streams.
    if (streaming) this.near = true;
    // What was read of the text before this one: a block that stands is not read twice.
    for (const [block, read] of this.next ?? []) this.kept.set(block, read);
    if (old && (old.env !== env || old.place.host !== place.host || old.plain !== source.plain)) this.kept.clear();
    else if (old && old.place.scope !== place.scope)
      for (const [block, { reading }] of this.kept) if (reading.waits) this.kept.delete(block);
    // With only an answer or where it is drawn another, its blocks are as they were parsed.
    const parsed =
      this.blocks.length > 0 &&
      old?.text === text &&
      old.content === source.content &&
      (!source.content || sameOptions(old.options, options)) &&
      old.streaming === streaming &&
      old.messageAt === messageAt &&
      old.options.commonmark === options.commonmark;
    const noteIds = parsed ? this.opts!.key : this.parse(source);
    if (this.opts?.key !== noteIds || !old || !sameOptions(old.options, options))
      this.opts = { key: noteIds, value: optionsOf(text, noteIds, options) };
    this.next = new Map();
  }

  /** Parses its text into blocks; the ids of its footnotes, in order. */
  private parse({ text, content, streaming, messageAt, options }: ReplySource): string {
    if (content) {
      this.blocks = content.flatMap((part): Placed[] => {
        if (part.type !== "markdown") return [{ block: part }];
        const opts = optionsOf(part.text, footnoteOrder(part.text).join(" "), { ...options, skills: part.skills });
        const folders = replyFolders(part.text).join("\n");
        return parseMarkdown(part.text, { messageAt, commonmark: true }).map((block) => ({ block, opts, folders }));
      });
      return "";
    }
    if (options.commonmark) this.blocks = keyed(parseMarkdown(text, { messageAt, commonmark: true }));
    else if (streaming || this.parser) {
      this.parser ??= new IncrementalMarkdown();
      this.blocks = this.parser.update(text, { streaming, messageAt });
    } else this.blocks = keyed(parseMarkdown(text, { messageAt }));
    if (this.parser) {
      this.scan ??= new ReplyScan();
      const { noteIds, folderKey } = this.scan.read(text, this.parser.closedState);
      this.folders = folderKey;
      return noteIds;
    }
    this.folders = replyFolders(text).join("\n");
    return footnoteOrder(text).join(" ");
  }

  /** A finished reply keeps its blocks only while an answer could change them, and never its parser. */
  private rest(): void {
    this.parser = undefined;
    this.scan = undefined;
    if (this.waits) return;
    this.kept = new Map();
    this.blocks = [];
  }

  /** The blocks in their drawn order: the footnotes are one, at the end. */
  private joined(): MetalBlock[] {
    const out: MetalBlock[] = [];
    let notes: MdBlock[] = [];
    this.over = [];
    this.blocks.forEach(({ block, opts = this.opts!.value }, at) => {
      const read = this.kept.get(block)!.out;
      if (block.type === "band" && block.over) this.over.push(...bandsOf(read));
      else if (block.type === "footnote") notes.push(block);
      else out.push(...read);
      const next = this.blocks[at + 1];
      // They are under the reply, or a prompt's Markdown part, they are written in.
      if (!notes.length || (next && next.opts === this.blocks[at]!.opts)) return;
      notes.sort((a, b) => noteRank(a, opts) - noteRank(b, opts));
      const items = notes.flatMap((note) =>
        this.kept.get(note)!.out.flatMap((one) => (one.b === "f" ? one.items : [])),
      );
      out.push({ b: "f", items });
      notes = [];
    });
    return out;
  }
}

const PARTS: ReadonlySet<string> = new Set(["line", "band", "ready", "peek", "hits", "card", "shots"]);
const isPart = (block: Placed["block"]): block is Part => PARTS.has(block.type);

function readPart(part: Part, at: At, { row, path }: { row: string; path: string }): MetalBlock[] {
  switch (part.type) {
    case "card":
      return [readCall(part, at, row, path)];
    case "line":
      return [readLine(part, at)];
    case "shots":
      return [{ b: "i", items: readShots(part, at) }];
    case "band":
      return readBand(part, at);
    case "ready":
      return [part.block];
    default:
      return [readFound(part, at)];
  }
}

const keyed = (blocks: readonly MdBlock[]): KeyedBlock[] =>
  blocks.map((block, index) => ({ key: String(index), block }));

const optionsOf = (text: string, noteIds: string, options: WordOptions): InlineOptions =>
  markdownOptions({
    ...options,
    noteIds,
    notePrefix: "",
    overBudget: dataUrlsOverBudget(text.length > MAX_REPLY_DATA_URLS ? text : ""),
  });

const bandsOf = (read: readonly MetalBlock[]): MetalBand[] =>
  read.flatMap((one) => (one.b === "strip" ? [{ look: one.look, pieces: one.pieces }] : []));

function ask(reading: Reading): void {
  for (const one of reading.asks.splice(0)) one();
}
