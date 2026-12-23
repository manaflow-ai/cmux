// The colours of the blocks of code the app asks for (`{ink}`): the page's own, from its highlight workers
// (inkPool.ts), as numbers. The app draws a block plain until they come, so nothing waits for them.
import { highlightsCode } from "../conversation/highlightLimits";
import type { InkAsk } from "./asked";
import type { Coloured } from "./inkPool";
import { blockAt } from "./md/place";
import type { MetalInk, MetalRow } from "./schema";

/** Blocks in work at once: the page's own cards wait in the same two workers. */
const AT_ONCE = 4;
/** Work done in one go before the page gets its turn back. */
const SLICE_MS = 1;
/** Past it a block stays plain: a worker's job has 2 s (highlightWatchdog.ts), and there may be others before it. */
const GIVE_UP_MS = 10_000;

export type InkPorts = {
  find: (id: string) => MetalRow | undefined;
  later: (work: () => void) => void;
  clock: () => number;
  send: (ink: MetalInk) => void;
};

type Code = { text: string; colour: ((signal: AbortSignal) => Promise<Coloured[] | undefined>) | undefined };

const placeOf = ({ id, at }: InkAsk) => `${at} ${id}`;

export class Ink {
  private wanted: InkAsk[] = [];
  private readonly inWork = new Set<string>();
  /** The wait for each block in work. */
  private readonly waits = new Set<AbortController>();
  private queued = false;
  private stopped = false;
  private readonly styles = new Styles();

  constructor(private readonly ports: InkPorts) {}

  /** What the app wants now, the nearest first, in place of what it wanted before. */
  ask(wanted: readonly InkAsk[]): void {
    this.wanted = wanted.filter((one) => !this.inWork.has(placeOf(one)));
    this.start();
  }

  stop(): void {
    this.stopped = true;
    this.wanted = [];
    for (const wait of this.waits) wait.abort();
  }

  private start(): void {
    if (this.queued || !this.wanted.length) return;
    this.queued = true;
    this.ports.later(() => {
      this.queued = false;
      const until = this.ports.clock() + SLICE_MS;
      while (this.wanted.length && this.inWork.size < AT_ONCE) {
        if (this.ports.clock() > until) return this.start();
        void this.answer(this.wanted.shift()!);
      }
    });
  }

  private async answer(ask: InkAsk): Promise<void> {
    const place = placeOf(ask);
    const code = codeOf(this.ports.find(ask.id), ask.at);
    let runs: number[] = [];
    if (code?.colour) {
      const wait = new AbortController();
      const limit = setTimeout(() => wait.abort(), GIVE_UP_MS);
      this.waits.add(wait);
      this.inWork.add(place);
      try {
        runs = await this.read((await code.colour(wait.signal)) ?? []);
      } catch {
        // It stays plain, as its card on the page does.
      }
      clearTimeout(limit);
      this.waits.delete(wait);
      this.inWork.delete(place);
    }
    if (this.stopped) return;
    this.ports.send({ ...ask, n: code?.text.length ?? 0, runs });
    this.start();
  }

  /** Each line's stretches of one style, a slice at a time. */
  private async read(lines: readonly Coloured[]): Promise<number[]> {
    const { later, clock } = this.ports;
    const runs: number[] = [];
    let until = 0;
    for (const [at, line] of lines.entries()) {
      if (at % 16 === 0 && clock() > until) {
        await new Promise<void>(later);
        until = clock() + SLICE_MS;
      }
      this.styles.write(line, runs);
    }
    return runs;
  }
}

/** The code the page draws at `at` of `row`, and how it is coloured there; a plain card has no colours. */
function codeOf(row: MetalRow | undefined, at: string): Code | undefined {
  if (row?.k === "diff" && at === "") {
    const { text = "" } = row;
    return { text, colour: async (signal) => (await import("./inkPool")).colourPatches(text, signal) };
  }
  const block = at === "" ? undefined : blockAt(row?.md, at);
  if (block?.b !== "c") return undefined;
  const { code, lang } = block;
  const plain = block.open || block.as || !highlightsCode(code);
  return {
    text: code,
    colour: plain ? undefined : async (signal) => (await import("./inkPool")).colourCode(code, lang, signal),
  };
}

const ITALIC = 32;
const BOLD = 64;

/** A token's style as a number: its slot of the terminal palette from 1 (0 is the plain text), italic, bold. */
class Styles {
  /** By the token's CSS, of which a theme has a few dozen (syntax-theme.ts). */
  private readonly known = new Map<string, number>();

  /** Puts a line's stretches on `runs`: how many, then each one's length and style. What is plain at its end is left out. */
  write(line: Coloured, runs: number[]): void {
    const count = runs.push(0) - 1;
    if (line) this.walk(line, 0, runs, count);
    if (runs[count]! > 0 && runs.at(-1) === 0) {
      runs.length -= 2;
      runs[count]! -= 1;
    }
  }

  private walk(node: NonNullable<Coloured>, style: number, runs: number[], count: number): void {
    if (node.type === "text") {
      const length = node.value.replace(/\n$/, "").length;
      if (!length) return;
      if (runs[count]! > 0 && runs.at(-1) === style) runs[runs.length - 2]! += length;
      else {
        runs.push(length, style);
        runs[count]! += 1;
      }
    } else if (node.type === "element") {
      const css = node.properties.style;
      const own = typeof css === "string" ? this.styleOf(css) : style;
      for (const child of node.children) this.walk(child, own, runs, count);
    }
  }

  private styleOf(css: string): number {
    let style = this.known.get(css);
    if (style === undefined) {
      const slot = /--diffs-token-dark:\s*var\(--agent-ansi-(\d+)/.exec(css)?.[1];
      style = slot === undefined ? 0 : Number(slot) + 1;
      if (/--diffs-token-dark-font-style:\s*italic/.test(css)) style += ITALIC;
      if (/--diffs-token-dark-font-weight:\s*bold/.test(css)) style += BOLD;
      this.known.set(css, style);
    }
    return style;
  }
}
