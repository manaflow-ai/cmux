// The equations of the app's rows, as KaTeX lays them out here (mathLayout.ts). The app draws an equation's source until it
// has one: a short one of a change near the chat's end goes with it, a longer one right after, the others when it asks.
import { loadedKaTeX, loadKaTeX } from "../conversation/katex";
import { typesetTeX } from "../conversation/mathModel";
import type { MathAsk } from "./asked";
import { Asks, SLICE_MS, type AskPorts } from "./asks";
import { MathFonts } from "./mathFonts";
import { readEquation, type Read } from "./mathLayout";
import type { MetalBatch, MetalMath, MetalOp } from "./schema";

/** Its chunk and its fonts are read off this disk. */
const GIVE_UP_MS = 10_000;
/** TeX laid out before a change is sent, in characters: about a formula's. What is left is read after it. */
const AT_ONCE = 80;
/** Rows from the chat's end the reader is near, before the app says so. */
const NEAR_END = 40;
const KEPT = 500;
/** A font may name others in the styles it is drawn with then. */
const LOADS = 3;

const keyOf = ({ tex, block }: MathAsk) => `${block ? "D" : "I"}${tex}`;

export class Equations {
  private readonly fonts = new MathFonts();
  /** What was read, the last `KEPT`. */
  private readonly known = new Map<string, MetalMath>();
  private readonly asks: Asks<MathAsk>;
  /** The reading before the next one: their layouts are not mixed. */
  private last: Promise<unknown> = Promise.resolve();
  private ready: MetalMath[] = [];
  /** The list the app has, and the equations and the fonts sent with it. */
  private list: number | undefined;
  private readonly sent = new Set<string>();

  /** `flush`: some are ready to go. */
  constructor(
    private readonly ports: AskPorts,
    private readonly flush: () => void,
  ) {
    this.asks = new Asks(ports, keyOf, (ask, signal) => this.answer(ask, signal), GIVE_UP_MS);
  }

  /** What the app wants now, the nearest first, in place of what it wanted before. */
  ask(wanted: readonly MathAsk[]): void {
    this.asks.ask(wanted);
  }

  stop(): void {
    this.asks.stop();
  }

  /** What goes with `ops`, a change of `list` that leaves it `count` rows long. */
  take(ops: readonly MetalOp[], count: number, list: number): Pick<MetalBatch, "math" | "fonts"> {
    if (this.list !== list) this.sent.clear();
    this.list = list;
    let left = AT_ONCE;
    for (const ask of this.fonts.any ? drawnBy(ops, count - NEAR_END) : []) {
      const key = keyOf(ask);
      if (this.sent.has(key)) continue;
      let math = this.known.get(key);
      if (!math && (left -= ask.tex.length) >= 0) math = this.now(ask);
      if (math) this.ready.push(math);
      else this.asks.add(ask);
    }
    if (!this.ready.length) return {};
    const math = this.ready;
    this.ready = [];
    const fresh = new Set(math.flatMap((one) => one.fonts ?? []).filter((name) => !this.sent.has(name)));
    const fonts = [...fresh].map((name) => ({ name, data: this.fonts.file(name)! }));
    for (const one of math) this.sent.add(keyOf(one));
    for (const name of fresh) this.sent.add(name);
    return { math, ...(fonts.length && { fonts }) };
  }

  private async answer(ask: MathAsk, signal: AbortSignal): Promise<void> {
    await loadKaTeX();
    // Its chunk did not load: the page draws the source too, and the app asks for it again.
    if (!loadedKaTeX()) return;
    const mine = () => (signal.aborted ? undefined : (this.known.get(keyOf(ask)) ?? this.read(ask)));
    const turn = this.last.then(mine, mine);
    this.last = turn;
    const math = await turn;
    if (!math || signal.aborted) return;
    this.ready.push(math);
    this.flush();
  }

  /** Reads one in slices, KaTeX's own work alone in the first, with the fonts it needs. */
  private async read(ask: MathAsk): Promise<MetalMath> {
    const { later, clock } = this.ports;
    for (let load = 0; load < LOADS; load += 1) {
      await new Promise<void>(later);
      const reading = this.start(ask);
      if (!reading) break;
      await new Promise<void>(later);
      let until = clock() + SLICE_MS;
      let step = reading.next();
      while (!step.done) {
        if (clock() > until) {
          await new Promise<void>(later);
          until = clock() + SLICE_MS;
        }
        step = reading.next();
      }
      if (step.value === "too long") break;
      if (!("missing" in step.value)) return this.keep({ ...ask, ...step.value });
      await this.fonts.load(step.value.missing);
    }
    return this.keep(ask);
  }

  /** Reads one in one go; undefined when a font of it has still to be loaded. */
  private now(ask: MathAsk): MetalMath | undefined {
    const reading = this.start(ask);
    let step = reading?.next();
    while (step && !step.done) step = reading!.next();
    const read = step?.value;
    if (read && read !== "too long" && "missing" in read) return undefined;
    return this.keep({ ...ask, ...(read !== "too long" && read) });
  }

  /** Undefined for TeX that KaTeX cannot read. */
  private start({ tex, block }: MathAsk): Generator<undefined, Read> | undefined {
    const html = typesetTeX(loadedKaTeX(), tex, block === true);
    return html === null ? undefined : readEquation(html, this.fonts);
  }

  private keep(math: MetalMath): MetalMath {
    if (this.known.size >= KEPT) this.known.delete(this.known.keys().next().value!);
    this.known.set(keyOf(math), math);
    return math;
  }
}

/** The equations in what `ops` put in the list from row `first` on. */
function* drawnBy(ops: readonly MetalOp[], first: number): Generator<MathAsk> {
  for (const op of ops)
    if (op.op === "splice") for (const row of op.rows.slice(Math.max(0, first - op.at))) yield* equationsOf(row.md);
    else if (op.op === "md" && op.at >= first) yield* equationsOf(op.md);
}

/** The equations of a list of blocks, wherever they are in them. */
function* equationsOf(node: unknown): Generator<MathAsk> {
  if (typeof node !== "object" || node === null) return;
  if (Array.isArray(node)) {
    for (const one of node) yield* equationsOf(one);
    return;
  }
  const { b, tex, block } = node as { b?: unknown; tex?: unknown; block?: unknown };
  if (typeof tex === "string") yield { tex, ...((b === "m" || block === true) && { block: true as const }) };
  else yield* equationsOf(Object.values(node));
}
