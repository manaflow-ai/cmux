// l10n-allow-file: bench output labels, not shipped UI.
// Scrolling up a long agent chat, as Leo did on 2026-11-11 ("scrolling up is slow and it layout shift and
// everythng lag"; "likewise the scrollign up thing, the thumb turns from a tiny thing that would imply a big
// chat to just a medium sized thumb at the top"). The real pane (its dev entry, test/support/papercutChat.ts)
// joins a stand-in acpmux holding the generated ordinary chat (bench/godFixture.ts `small` shape: tool runs,
// heavy edit and shell turns, a subagent chain, screenshots, code and lists) at TURNS turns. The chat opens on
// its tail and pages older history in as the reader wheels up, as acpmux serves a long chat. A precise wheel
// (support/upwardAnchorTrace.ts: a real WheelEvent through the pane's handlers, its default applied) moves the
// view up by uneven trackpad steps, one a frame, from the latest message to the first prompt. Every painted
// frame is read:
//   blank        frames whose view shows no row, or a band the rows leave uncovered (a missing row, a gap no
//                spacing token explains), or an edge gap past 8 px
//   drift        how far a row on screen moved beyond what the wheel asked (px; 0 means the row under the
//                pointer moved exactly with the wheel)
//   frame        intervals between painted frames while the wheel moves (ms, p50/p95/max)
//   long tasks   main-thread tasks over 50 ms (Chromium only: WebKit has no longtask entries)
//   thumb        the scrollbar thumb's size (viewport / content height) over the run: the largest change from
//                the first frame's, in percent, and frames whose thumb moved down while the reader went up
//                (the thumb must only go up while the wheel goes up)
// The pane is a production build (DEV=1: the dev server).
//   older pages  each older page the transcript asked for: ask to the first painted frame after it settled
//                whose content height changed, or after the ask whose rows moved down in the list
//                (askToDrawn p50/p95/max), asks never drawn, and frames the
//                reader asked to go up while the view could not move (loadingFrames); each page on the wire
//                (ask to reply, its size). The stand-in serves the page size the pane asks for (SMALL_PAGES=1:
//                the attach's 160 records, as before)
//   TURNS=600 ENGINES=webkit,chromium STEP=1 bun bench/transcript-scroll-up.bench.ts
//   FIXTURE=flat ROWS=100000 MODE=wheel|fling|drag PAGES=24 ENGINES=chromium bun bench/transcript-scroll-up.bench.ts
//   FIXTURE=gemini TURNS=300 ENGINES=webkit,chromium bun bench/transcript-scroll-up.bench.ts (Gemini/agy tool-call turns;
//                reversal frames: the row under the pointer moved against the wheel by more than 1 px, target 0)
//                (the 100k-row chat of chat-100k-flat.bench.ts, stopped after 24 older pages)
// STEP scales the wheel's steps (1: about 80 px a frame, a trackpad flick; 0.4 a reading scroll). Prints one
// summary line per engine and PERF_ROW lines; exits 1 when a goal is missed (0 blank frames, drift under 1 px,
// p95 frame under 16.7 ms, thumb size change under 5 %, thumb never moving down). Run it yourself; it is not a CI
// gate (written under the 2026-10-23 no-new-CI rule, since lifted):
// `cmux-ci test -- 'cd webviews && bun bench/transcript-scroll-up.bench.ts'`.
/// <reference types="bun" />
import { chromium, webkit } from "./browsers";
import type { Browser, BrowserType } from "playwright";
import { godLog } from "./godFixture";
import { papercutPane, type PapercutStep } from "../test/support/papercutChat";
import { traceUpwardAnchors } from "../test/support/upwardAnchorTrace";
import { perfRow } from "./perfRow";
import { reportOlderSplit, type CpuProfile } from "./olderPageSplit";

const TURNS = Number(process.env.TURNS ?? 600);
const STEP = Number(process.env.STEP ?? 1);
const ENGINES = (process.env.ENGINES ?? "webkit,chromium").split(",").filter(Boolean);
const MAX_ROUNDS = Number(process.env.ROUNDS ?? 400);
const FRAMES_PER_ROUND = 120;
const FRAME_BUDGET_MS = 1000 / 60;
/// MODE: wheel (a trackpad scroll, STEP-scaled), fling (each frame's wheel 1,500 to 3,000 px; FLING=1 too) or
/// drag (the scrollbar thumb dragged up: the offset moves 2,400 to 4,800 px a frame with no wheel event).
const MODE = process.env.MODE ?? (process.env.FLING === "1" ? "fling" : "wheel");
const FLING = MODE === "fling";
const DRAG = MODE === "drag";
/// LATENCY=ms: each older page lands that late, as from a remote or busy acpmux.
const LATENCY = Number(process.env.LATENCY ?? 0);
/// FIXTURE=flat ROWS=100000: the 100k-row chat of bench/chat-100k-flat.bench.ts (ROWS/2 turns of a question
/// and its answer) instead of the generated ordinary log at TURNS turns.
const FLAT = process.env.FIXTURE === "flat";
/// FIXTURE=gemini: the generated ordinary log with Gemini CLI / agy-style turns (godFixture.ts pushGeminiTurn): 8 to
/// 40 tool calls a turn with long description titles and mixed body heights. Leo, 2026-12-10, of Lucas's screen:
/// "the situation where there are a lot of tool calls in the transcript e.g. from gemini and scrolling up will cause
/// hitches up and down a little bit".
const GEMINI = process.env.FIXTURE === "gemini";
const ROWS = Number(process.env.ROWS ?? 100_000);
/// PAGES=N: stop once N older pages have been drawn (a 100k-row chat's top is thousands of screens up; the
/// per-page time is what has to stay flat). 0 runs to the first prompt.
const PAGES = Number(process.env.PAGES ?? 0);
/// SMALL_PAGES=1: the stand-in serves pages of the attach's size (160 records) whatever the pane asks, as the
/// bench did before it served the asked `limit` and `maxBytes`.
const ASKED_PAGE_SIZE = process.env.SMALL_PAGES !== "1";
/// SPLIT=1 (Chromium, implies PROFILE=1): a trace and CPU profile of the run, and each older page's ask to drawn cut
/// into the wait for its records, its fold, React's render and commit, and style and layout, plus the frames over
/// 16.7 ms and long tasks by what filled them (olderPageSplit.ts `OLDER-SPLIT` lines).
const SPLIT = process.env.SPLIT === "1";
/// RESTYLE=1 (Chromium): a timeline trace of the run, and the elements each frame restyled (UpdateLayoutTree's
/// elementCount, summed per painted frame), unminified so each forced pass names its forcer. Its own runs: the trace slows the page, so read no frame times there.
const RESTYLE = process.env.RESTYLE === "1";
/// WIDTH=N: the window's width in px (default 1100), so the transcript pane is as narrow as a split pane's.
const WIDTH = Number(process.env.WIDTH ?? 1100);
/// RULE=anchor: a re-measured row wholly above the offset moves the offset in every direction (useChatVirtualizer
/// `__cmuxResizeRule`), against virtual-core's own rule (the default), in the same build.
const RULE = process.env.RULE === "anchor" ? "anchor" : undefined;
/// DETAIL=verbose: the chat at the Verbose detail level (every tool group open) instead of the default Normal.
const DETAIL = process.env.DETAIL ?? "normal";
/// Rows mounted per 1,000 px the view moved, over frames that moved with no older page landing, and the px a
/// moving frame scrolled (p50): a window that mounts what scrolls into it keeps the first flat at any chat length.
function mountsPerScroll(
  frames: readonly { scrollTop: number; mounted: number; shifted: number; again: number; live: number }[],
) {
  let moved = 0;
  let mounted = 0;
  let again = 0;
  const live = frames.map((frame) => frame.live).sort((a, b) => a - b);
  const steps: number[] = [];
  for (let index = 1; index < frames.length; index += 1) {
    const step = Math.abs(frames[index]!.scrollTop - frames[index - 1]!.scrollTop);
    if (step < 1 || frames[index]!.shifted > 0) continue;
    moved += step;
    mounted += frames[index]!.mounted;
    again += frames[index]!.again;
    steps.push(step);
  }
  steps.sort((a, b) => a - b);
  return {
    mountedRowsPerKpx: moved ? Math.round((mounted / moved) * 100_000) / 100 : 0,
    movingFrames: steps.length,
    remountedRowsPerKpx: moved ? Math.round((again / moved) * 100_000) / 100 : 0,
    remountedRowsAll: frames.reduce((sum, frame) => sum + frame.again, 0),
    liveRowsP50: live[Math.floor(live.length / 2)] ?? 0,
    liveRowsP95: live[Math.floor(live.length * 0.95)] ?? 0,
    scrolledPxPerMovingFrameP50: steps.length ? Math.round(steps[Math.floor(steps.length / 2)]!) : 0,
  };
}
type SelectorTiming = {
  selector?: string;
  elapsed?: number;
  "elapsed (us)"?: number;
  match_attempts?: number;
  match_count?: number;
  fast_reject_count?: number;
};
/// SELECTORS=1 with RESTYLE=1: the selectors that cost the run's style passes most, by match time, attempts and
/// matches (Chromium's selector stats), so a restyle's cost per element names the rules it goes to.
const SELECTORS = process.env.SELECTORS === "1";
const PROFILE = process.env.PROFILE === "1" || SPLIT;

// The chat: the generated ordinary log at TURNS turns, its records as the stand-in daemon's lead steps; the
// papercut chat adds one finished turn after it ("Answer 1:"), which the page waits for. FIXTURE=flat: the
// papercut chat's own ROWS/2 turns.
const log = FLAT
  ? { events: [] as ReturnType<typeof godLog>["events"] }
  : godLog("small", { turns: TURNS, imageEvery: 25, chainEvery: 150, shape: GEMINI ? "gemini" : "ordinary" });
const lead: PapercutStep[] = log.events.map((event) => [
  event.dir,
  event.kind,
  event.msg as Record<string, unknown>,
  event.at,
]);
const chatTurns = FLAT ? Math.max(1, Math.floor(ROWS / 2)) : 1;
const prompts = FLAT ? chatTurns : log.events.filter((event) => event.kind === "user_message").length + 1;
/// The chat's first prompt's row (direct.ts names a prompt's row by its record's seq): the run is at the
/// top of the whole chat once that row is drawn at the view's top, not only at the loaded rows' top.
const FIRST_PROMPT = FLAT ? "user-1" : `user-${log.events.find((event) => event.kind === "user_message")!.seq}`;

/// `mounted`: rows (`.acpmux-row`) that came into the DOM since the frame before (a full mount each).
/// `shifted`: mounted rows whose `aria-posinset` changed since the frame before: rows came in above them, an
/// older page drawn. A full held window sheds as many rows below as a page brings above, and in the flat
/// fixture every turn is as tall as the next, so the content height alone does not say a page landed.
type Frame = {
  scrollTop: number;
  scrollHeight: number;
  clientHeight: number;
  paint: number;
  mounted: number;
  /// Of `mounted`, rows whose id had been mounted before in the run, and the rows in the DOM after the frame.
  again: number;
  live: number;
  /// MOUNT_RUNS=1 only: the mounted rows' positions as runs, `first-last:px`.
  runs?: string;
  shifted: number;
};

const percentile = (values: number[], p: number) => {
  if (!values.length) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))]!;
};
const round2 = (value: number) => Math.round(value * 100) / 100;

async function run(name: string, engine: BrowserType) {
  let browser: Browser | undefined;
  browser = await engine.launch({ headless: true });
  const pane = await papercutPane(() => browser!, {
    turns: chatTurns,
    running: false,
    lead,
    ready: FLAT ? ".acpmux-row" : undefined,
    attachPage: 160,
    session: { turnCount: prompts },
    eventsLatencyMs: LATENCY,
    daemonIndexes: true,
    askedPageSize: ASKED_PAGE_SIZE,
    // DEV=1 measures the dev server (React's development build); timing is of the production build.
    ...(process.env.DEV === "1" ? {} : { production: { minify: PROFILE || RESTYLE ? false : undefined } }),
  });
  try {
    // Each older page on the wire (its `_acpmux/events` ask with `beforeSeq`, the reply's arrival and size)
    // and each ask the transcript makes and its settling (`__cmuxOlderTrace`), on the page's clock.
    // SPLIT=1: direct.ts's reply, fold and published phases kept by time, every phase stamped into the trace
    // (the page's clock there), and each React commit through the DevTools hook React calls in production too.
    // One init script, so the split's phases and the asks go through one `__cmuxOlderTrace` whatever order
    // init scripts run in.
    const page = await pane.open({ width: WIDTH, height: 800 }, async (page) => {
      // The resize probe (useChatVirtualizer `__cmuxResizeTrace`), the offset's writers (scrollController
      // `__cmuxScrollTrace`) and the rough-estimate refine (TanStackTranscript `__cmuxRefineTrace`), on the page's clock.
      await page.addInitScript(
        ([rule, depth]: [string | undefined, number]) => {
          const holder = globalThis as Record<string, unknown>;
          holder.__cmuxResizeTrace = [];
          holder.__cmuxScrollTrace = [];
          holder.__cmuxRefineTrace = [];
          if (rule) holder.__cmuxResizeRule = rule;
          holder.__dumpDepth = depth;
        },
        [RULE, Number(process.env.DUMP_DEPTH ?? 4)] as [string | undefined, number],
      );
      await page.addInitScript((splitting: boolean) => {
        const wire = {
          sent: new Map<number, { before: number; limit: number; sentAt: number }>(),
          pages: [] as { before: number; limit: number; sentAt: number; recvAt: number; bytes: number }[],
          asks: new Map<number, { askAt: number; settledAt?: number }>(),
        };
        const split = splitting
          ? { reply: [] as number[], fold: [] as number[], published: [] as number[], commits: [] as number[] }
          : undefined;
        const holder = window as unknown as {
          __olderWire: typeof wire;
          __olderSplit?: NonNullable<typeof split>;
          __cmuxOlderTrace: (
            phase: "ask" | "settled" | "reply" | "fold" | "published",
            at: number,
            ask: number,
          ) => void;
          __REACT_DEVTOOLS_GLOBAL_HOOK__?: unknown;
        };
        holder.__olderWire = wire;
        holder.__cmuxOlderTrace = (phase, at, ask) => {
          if (split) {
            console.timeStamp(`cmux-older ${phase} ${ask} ${at}`);
            if (phase === "reply" || phase === "fold" || phase === "published") {
              split[phase].push(at);
              return;
            }
          }
          if (phase === "ask") wire.asks.set(ask, { askAt: at });
          else {
            const entry = wire.asks.get(ask);
            if (entry && entry.settledAt === undefined) entry.settledAt = at;
          }
        };
        const Native = window.WebSocket;
        window.WebSocket = class extends Native {
          constructor(...args: ConstructorParameters<typeof WebSocket>) {
            super(...args);
            this.addEventListener("message", (event: MessageEvent) => {
              if (wire.sent.size === 0 || typeof event.data !== "string") return;
              const id = /^\{"jsonrpc":"2\.0","id":(\d+)/.exec(event.data)?.[1];
              const asked = id === undefined ? undefined : wire.sent.get(Number(id));
              if (!asked) return;
              wire.sent.delete(Number(id));
              wire.pages.push({ ...asked, recvAt: performance.now(), bytes: event.data.length });
            });
          }
          override send(data: Parameters<WebSocket["send"]>[0]) {
            if (typeof data === "string" && data.includes('"_acpmux/events"') && data.includes('"beforeSeq"'))
              try {
                const sent = JSON.parse(data) as {
                  id: number;
                  params: { beforeSeq: number; limit: number; promptIndex?: boolean };
                };
                if (sent.params.promptIndex !== true)
                  wire.sent.set(sent.id, {
                    before: sent.params.beforeSeq,
                    limit: sent.params.limit,
                    sentAt: performance.now(),
                  });
              } catch {}
            super.send(data);
          }
        };
        if (!split) return;
        holder.__olderSplit = split;
        let renderers = 0;
        holder.__REACT_DEVTOOLS_GLOBAL_HOOK__ = {
          supportsFiber: true,
          renderers: new Map(),
          inject: () => ++renderers,
          checkDCE: () => {},
          onCommitFiberRoot: () => void split.commits.push(performance.now()),
          onCommitFiberUnmount: () => {},
          onPostCommitFiberRoot: () => {},
        };
      }, SPLIT);
    });
    await page.emulateMedia({ reducedMotion: "no-preference" });
    // DETAIL=verbose: the chat at Verbose (every tool group opened, chatDetail.ts), toggled as the chat menu's command does.
    if (DETAIL === "verbose") {
      await page.evaluate(() => window.dispatchEvent(new Event("cmux-acpmux-toggleVerboseTranscript")));
      await page.waitForTimeout(1500);
    }
    // SHOT=path: a picture of the pane as the wheel starts.
    if (process.env.SHOT) await page.screenshot({ path: process.env.SHOT });
    // PLAIN=1: no shadows, filters or blends, to tell an engine's raster cost from the page's work.
    if (process.env.PLAIN === "1")
      await page.addStyleTag({
        content:
          "*,*::before,*::after{box-shadow:none!important;filter:none!important;backdrop-filter:none!important;-webkit-backdrop-filter:none!important;mix-blend-mode:normal!important;text-shadow:none!important;mask:none!important;-webkit-mask:none!important}",
      });
    // CSS_STRIP=universal: delete each style rule whose rightmost compound has no class, id, tag or attribute
    // (Chromium tries those rules on every element it styles); CSS_STRIP=TEXT deletes the rules whose selector
    // holds TEXT. A diagnosis run: the page may look wrong, its style cost per element is what it reads.
    if (process.env.CSS_STRIP || process.env.CSS_PROPS) {
      const stripped = await page.evaluate(
        ({ how, props }) => {
          const universal = (selector: string) => {
            let depth = 0;
            let start = 0;
            for (let index = selector.length - 1; index >= 0; index -= 1) {
              const char = selector[index]!;
              if (char === ")" || char === "]") depth += 1;
              else if (char === "(" || char === "[") depth -= 1;
              else if (depth === 0 && (char === " " || char === ">" || char === "+" || char === "~")) {
                start = index + 1;
                break;
              }
            }
            const compound = selector.slice(start).replace(/::[\w-]+(\([^)]*\))?/g, "");
            let flat = "";
            depth = 0;
            for (const char of compound) {
              if (char === "(") depth += 1;
              else if (char === ")") depth -= 1;
              else if (depth === 0) flat += char;
            }
            return !/^[a-zA-Z]|[.#[]/.test(flat);
          };
          const split = (text: string) => {
            const out: string[] = [];
            let depth = 0;
            let from = 0;
            for (let index = 0; index < text.length; index += 1) {
              const char = text[index]!;
              if (char === "(" || char === "[") depth += 1;
              else if (char === ")" || char === "]") depth -= 1;
              else if (char === "," && depth === 0) {
                out.push(text.slice(from, index).trim());
                from = index + 1;
              }
            }
            out.push(text.slice(from).trim());
            return out;
          };
          let deleted = 0;
          let kept = 0;
          let removed = 0;
          const walk = (list: CSSRuleList) => {
            for (let index = list.length - 1; index >= 0; index -= 1) {
              const rule = list[index]!;
              if (rule instanceof CSSStyleRule) {
                const hit =
                  how === "all"
                    ? true
                    : how === "universal"
                      ? split(rule.selectorText).some(universal)
                      : how
                        ? rule.selectorText.includes(how)
                        : false;
                if (hit) {
                  (rule.parentRule as CSSGroupingRule | null)?.deleteRule?.(index) ??
                    rule.parentStyleSheet!.deleteRule(index);
                  deleted += 1;
                } else {
                  kept += 1;
                  if (props) {
                    const root = /^(:root|html)\b/.test(rule.selectorText.trim());
                    if (props === "all" || (props === "root") === root)
                      for (const property of [...rule.style])
                        if (property.startsWith("--")) {
                          rule.style.removeProperty(property);
                          removed += 1;
                        }
                  }
                  if (rule.cssRules?.length) walk(rule.cssRules);
                }
              } else if ("cssRules" in rule) walk((rule as CSSGroupingRule).cssRules);
            }
          };
          for (const sheet of [...document.styleSheets, ...document.adoptedStyleSheets]) {
            try {
              walk(sheet.cssRules);
            } catch {}
          }
          return { deleted, kept, removed };
        },
        { how: process.env.CSS_STRIP ?? "", props: process.env.CSS_PROPS ?? "" },
      );
      console.log(
        `transcript-scroll-up ${name} cssStrip ${process.env.CSS_STRIP ?? ""} props ${process.env.CSS_PROPS ?? ""}: deleted ${stripped.deleted} kept ${stripped.kept} custom properties removed ${stripped.removed}`,
      );
    }
    // STYLE_PROBE=1: what styling the drawn rows' elements costs, then the same with each stylesheet turned off in
    // turn (the sheet whose removal drops it most holds the cost), then with every sheet off; the run ends there.
    if (process.env.STYLE_PROBE === "1") {
      if (process.env.STYLE_SHEET)
        await page.evaluate(
          ({ sheet, dump, drop }) => {
            (window as unknown as { __styleSheet?: string }).__styleSheet = sheet;
            (window as unknown as { __styleDump?: string }).__styleDump = dump;
            (window as unknown as { __styleDrop?: string }).__styleDrop = drop;
          },
          { sheet: process.env.STYLE_SHEET, dump: process.env.STYLE_DUMP ?? "", drop: process.env.STYLE_DROP ?? "" },
        );
      const probe = await page.evaluate(() => {
        const thread = document.querySelector<HTMLElement>(".acpmux-thread")!;
        const rows = [...thread.querySelectorAll<HTMLElement>(":scope > .acpmux-row")];
        const time = () => {
          const runs: number[] = [];
          const laid: number[] = [];
          let elements = 0;
          for (let run = 0; run < 9; run += 1) {
            const clones = rows.map((row) => row.cloneNode(true) as HTMLElement);
            void getComputedStyle(thread).color;
            const started = performance.now();
            for (const clone of clones) thread.append(clone);
            void getComputedStyle(clones.at(-1)!.querySelector("*") ?? clones.at(-1)!).color;
            for (const clone of clones) void getComputedStyle(clone).color;
            const styled = performance.now();
            void clones.at(-1)!.getBoundingClientRect().height;
            laid.push(performance.now() - styled);
            runs.push(styled - started);
            elements = clones.reduce((sum, clone) => sum + 1 + clone.querySelectorAll("*").length, 0);
            for (const clone of clones) clone.remove();
          }
          runs.sort((a, b) => a - b);
          const ms = runs[4]!;
          laid.sort((a, b) => a - b);
          return {
            ms: Math.round(ms * 100) / 100,
            elements,
            usPerElement: Math.round((ms * 1000 * 10) / elements) / 10,
            layoutMs: Math.round(laid[4]! * 100) / 100,
          };
        };
        const sheets = [...document.styleSheets];
        const label = (sheet: CSSStyleSheet, index: number) => {
          let rules = 0;
          try {
            rules = sheet.cssRules.length;
          } catch {}
          return `${index} ${(sheet.href ?? (sheet.ownerNode as HTMLElement | null)?.dataset?.viteDevId ?? "inline").split("/").pop()} ${rules} rules`;
        };
        // STYLE_SHEET=TEXT: bisect that sheet's rules, 16 chunks a level, into the chunk whose removal drops the
        // cost most (each try runs the sheet's other rules as a constructed sheet in its place).
        const wanted = (window as unknown as { __styleSheet?: string }).__styleSheet;
        if (wanted) {
          const target = sheets.find((sheet) => (sheet.href ?? "").includes(wanted))!;
          const texts = [...target.cssRules].map((rule) => rule.cssText);
          const dump = (window as unknown as { __styleDump?: string }).__styleDump;
          if (dump) {
            const [a, b] = dump.split("-").map(Number);
            return { levels: [], rules: texts.slice(a, b).map((text, index) => `#${a! + index} ${text}`) };
          }
          const adopted = [...document.adoptedStyleSheets];
          const without = (from: number, to: number) => {
            const copy = new CSSStyleSheet();
            copy.replaceSync(texts.filter((_, index) => index < from || index >= to).join("\n"));
            target.disabled = true;
            document.adoptedStyleSheets = [...adopted, copy];
            const read = time();
            document.adoptedStyleSheets = adopted;
            target.disabled = false;
            return read.usPerElement;
          };
          const drops = (window as unknown as { __styleDrop?: string }).__styleDrop;
          if (drops) {
            // STYLE_DROP=a-b,c-d+e-f: each group's rules dropped together, against the whole sheet, five rounds apiece.
            const without2 = (ranges: [number, number][]) => {
              const copy = new CSSStyleSheet();
              copy.replaceSync(
                texts.filter((_, index) => !ranges.some(([a, b]) => index >= a && index < b)).join("\n"),
              );
              target.disabled = true;
              document.adoptedStyleSheets = [...adopted, copy];
              const read = time();
              document.adoptedStyleSheets = adopted;
              target.disabled = false;
              return read.usPerElement;
            };
            const median = (values: number[]) => values.sort((a, b) => a - b)[Math.floor(values.length / 2)]!;
            const lines = drops.split(",").map((group) => {
              const ranges = group.split("+").map((range) => {
                const [a, b] = range.split("-").map(Number);
                return [a!, b ?? a! + 1] as [number, number];
              });
              const control: number[] = [];
              const dropped: number[] = [];
              for (let round = 0; round < 5; round += 1) {
                control.push(without2([]));
                dropped.push(without2(ranges));
              }
              return `${group}: control ${median(control)} dropped ${median(dropped)}`;
            });
            return { levels: lines, rules: [] };
          }
          const levels: string[] = [`control ${without(0, 0)} none ${without(0, texts.length)}`];
          let from = 0;
          let to = texts.length;
          while (to - from > 12) {
            const size = Math.ceil((to - from) / 16);
            const tries: [number, number, number][] = [];
            for (let at = from; at < to; at += size)
              tries.push([at, Math.min(to, at + size), without(at, Math.min(to, at + size))]);
            tries.sort((a, b) => a[2] - b[2]);
            levels.push(
              tries
                .slice(0, 5)
                .map(([a, b, us]) => `${a}-${b}:${us}`)
                .join(" "),
            );
            [from, to] = tries[0]!;
          }
          return { levels, rules: texts.slice(from, to).map((text) => text.slice(0, 300)) };
        }
        const all = time();
        const each = sheets.map((sheet, index) => {
          sheet.disabled = true;
          const off = time();
          sheet.disabled = false;
          return { sheet: label(sheet, index), ...off };
        });
        for (const sheet of sheets) sheet.disabled = true;
        const none = time();
        for (const sheet of sheets) sheet.disabled = false;
        return { all, none, each: each.sort((a, b) => a.usPerElement - b.usPerElement).slice(0, 12) };
      });
      if ("levels" in probe) {
        for (const level of probe.levels) console.log(`transcript-scroll-up ${name} styleProbe level ${level}`);
        for (const rule of probe.rules) console.log(`transcript-scroll-up ${name} styleProbe rule ${rule}`);
      } else {
        console.log(
          `transcript-scroll-up ${name} styleProbe all ${JSON.stringify(probe.all)} none ${JSON.stringify(probe.none)}`,
        );
        for (const each of probe.each)
          console.log(`transcript-scroll-up ${name} styleProbe off ${JSON.stringify(each)}`);
      }
      await pane.close();
      await browser.close();
      process.exit(0);
    }
    const view = (await page.locator(".acpmux-scroll").boundingBox())!;
    await page.mouse.move(view.x + view.width / 2, view.y + view.height / 2);
    // The engine's own frame interval with nothing moving: headless engines on a CI host do not all
    // paint at 60 Hz, so the wheel's p95 reads against this floor.
    const idleP95 = await page.evaluate(
      () =>
        new Promise<number>((done) => {
          const at: number[] = [];
          const step = (now: number) => {
            at.push(now);
            if (at.length < 61) requestAnimationFrame(step);
            else {
              const gaps = at
                .slice(1)
                .map((each, index) => each - at[index]!)
                .sort((a, b) => a - b);
              done(gaps[Math.floor(gaps.length * 0.95)]!);
            }
          };
          requestAnimationFrame(step);
        }),
    );
    console.log(`transcript-scroll-up ${name} idleFrameP95: ${idleP95.toFixed(1)}`);
    if (process.env.MOUNT_RUNS === "1")
      await page.evaluate(() => {
        (window as { __mountRuns?: boolean }).__mountRuns = true;
      });
    // The thumb and long tasks, read after every painted frame for the whole run.
    await page.evaluate(() => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const holder = window as unknown as {
        __upWatch: { frames: Frame[]; long: number[]; spans: [number, number][]; origin: number; stop(): void };
      };
      const frames: Frame[] = [];
      const long: number[] = [];
      const spans: [number, number][] = [];
      let observer: PerformanceObserver | undefined;
      try {
        observer = new PerformanceObserver((list) => {
          for (const entry of list.getEntries()) {
            long.push(entry.duration);
            spans.push([entry.startTime, entry.startTime + entry.duration]);
          }
        });
        observer.observe({ type: "longtask", buffered: false });
      } catch {
        observer = undefined;
      }
      // MOUNT_RUNS=1: each painted frame's mounted rows as runs of positions, with their summed height.
      const mountRuns = (root: HTMLElement) => {
        const at = [...root.querySelectorAll<HTMLElement>(".acpmux-row")]
          .map((row) => [Number(row.getAttribute("aria-posinset")), row.getBoundingClientRect().height] as const)
          .sort((a, b) => a[0] - b[0]);
        const out: string[] = [];
        let start = -1;
        let prev = -2;
        let px = 0;
        for (const [pos, h] of at) {
          if (pos !== prev + 1) {
            if (start >= 0) out.push(`${start}-${prev}:${Math.round(px)}`);
            start = pos;
            px = 0;
          }
          px += h;
          prev = pos;
        }
        if (start >= 0) out.push(`${start}-${prev}:${Math.round(px)}`);
        const edge = root.getBoundingClientRect();
        const shown = [...root.querySelectorAll<HTMLElement>(".acpmux-row")]
          .filter((row) => {
            const box = row.getBoundingClientRect();
            return box.bottom > edge.top && box.top < edge.bottom;
          })
          .map((row) => Number(row.getAttribute("aria-posinset")));
        return `${out.join(" ")} view=${Math.min(...shown)}-${Math.max(...shown)}`;
      };
      // MOUNT_RUNS=1: each scroll event's offset in the frame, so a correction's step shows beside the fling's.
      let events: number[] = [];
      if ((window as { __mountRuns?: boolean }).__mountRuns)
        scroller.addEventListener("scroll", () => events.push(Math.round(scroller.scrollTop)), { passive: true });
      // Rows mounted since the last painted frame: each `.acpmux-row` added under the scroller.
      let mounted = 0;
      let shifted = 0;
      // A row id mounted a second time (the window let it go and took it back, or a key changed), and the rows
      // the DOM holds after each frame: an overshooting window holds more, a churning one mounts ids again.
      const seen = new Set<string>(
        [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")].map((row) => row.dataset.rowId ?? ""),
      );
      let again = 0;
      let live = seen.size;
      const rowsIn = new MutationObserver((records) => {
        for (const record of records) {
          if (record.type === "attributes") {
            const node = record.target as HTMLElement;
            if (
              node.classList.contains("acpmux-row") &&
              Number(node.getAttribute("aria-posinset")) > Number(record.oldValue ?? Infinity)
            )
              shifted += 1;
            continue;
          }
          for (const node of record.addedNodes)
            if (node instanceof HTMLElement && node.classList.contains("acpmux-row")) {
              mounted += 1;
              const id = node.dataset.rowId ?? "";
              if (seen.has(id)) again += 1;
              seen.add(id);
              live += 1;
            }
          for (const node of record.removedNodes)
            if (node instanceof HTMLElement && node.classList.contains("acpmux-row")) live -= 1;
        }
      });
      rowsIn.observe(scroller, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ["aria-posinset"],
        attributeOldValue: true,
      });
      const stopPaint = window.cmuxAfterPaint((paint) => {
        frames.push({
          paint,
          scrollTop: scroller.scrollTop,
          scrollHeight: scroller.scrollHeight,
          clientHeight: scroller.clientHeight,
          mounted,
          shifted,
          again,
          live,
          runs: (window as { __mountRuns?: boolean }).__mountRuns
            ? `${mountRuns(scroller)} events=${events.join(",")}`
            : undefined,
        });
        events = [];
        again = 0;
        mounted = 0;
        shifted = 0;
      });
      const stop = () => {
        stopPaint();
        rowsIn.disconnect();
      };
      holder.__upWatch = {
        frames,
        long,
        spans,
        origin: performance.timeOrigin,
        stop: () => {
          stop();
          observer?.disconnect();
        },
      };
      (holder as unknown as { __longtasks: boolean }).__longtasks = observer !== undefined;
    });
    // PROFILE=1 (Chromium): a CPU profile of the wheel, its busiest functions by self time printed at the end.
    let profiledAt = 0;
    const cdp = PROFILE && name === "chromium" ? await page.context().newCDPSession(page) : undefined;
    const splitting = SPLIT && name === "chromium";
    // The trace through CDP, as much as the browser keeps: Playwright's `startTracing` records until its buffer is
    // full, which a fling at 100k rows filled within its first two pages.
    const tracer = splitting ? await page.context().newCDPSession(page) : undefined;
    const restyler = RESTYLE && !tracer && name === "chromium" ? await page.context().newCDPSession(page) : undefined;
    if (restyler)
      await restyler.send("Tracing.start", {
        transferMode: "ReturnAsStream",
        traceConfig: {
          recordMode: "recordAsMuchAsPossible",
          includedCategories: [
            "devtools.timeline",
            "disabled-by-default-devtools.timeline.stack",
            // SELECTORS=1: each style pass's per-selector match time (DevTools' "selector stats").
            ...(SELECTORS ? ["disabled-by-default-blink.debug"] : []),
          ],
        },
      });
    if (tracer)
      await tracer.send("Tracing.start", {
        transferMode: "ReturnAsStream",
        traceConfig: {
          recordMode: "recordAsMuchAsPossible",
          includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline.stack"],
        },
      });
    if (cdp) {
      await cdp.send("Profiler.enable");
      // SPLIT=1 samples each 1 ms: at 250 us the profiler's own cost slowed every frame of a 100k-row fling.
      await cdp.send("Profiler.setSamplingInterval", { interval: SPLIT ? 1000 : 250 });
      await cdp.send("Profiler.start");
      profiledAt = (await page.evaluate(() => performance.now())) as number;
    }
    const traces: Awaited<ReturnType<typeof traceUpwardAnchors>>[] = [];
    // The resize probe, by what each size change was: `first|re` measure, where the row sat against the offset
    // (`above` wholly, `edge` spanning the top, `view`, `below`), the direction (`up` backward), and whether the
    // offset moved with it (`held`) or the rows in view moved (`moved`). Each reversal frame names the changes
    // and offset writes stamped since the frame before it.
    type ResizeEntry = {
      at: number;
      index: number;
      first: boolean;
      start: number;
      size: number;
      delta: number;
      offset: number;
      view: number;
      backward: boolean;
      adjusted: boolean;
      kind?: string;
    };
    const resizeBuckets = new Map<string, { count: number; px: number }>();
    const firstErrorsByKind = new Map<string, number[]>();
    const reversalWhy: string[] = [];
    const reversalCauses = new Map<string, { frames: number; px: number }>();
    let refines: number[] = [];
    const driftLog: string[] = [];
    const blankLog: string[] = [];
    const roundLog: string[] = [];
    const started = performance.now();
    let rounds = 0;
    for (; rounds < MAX_ROUNDS; rounds++) {
      const trace = await page.evaluate(traceUpwardAnchors, {
        steps: Array.from(
          { length: FRAMES_PER_ROUND },
          (_, frame) =>
            -STEP *
            (DRAG
              ? [2400, 4800, 3600, 3000][frame % 4]!
              : FLING
                ? [1500, 2400, 1900, 3000, 2100][frame % 5]!
                : [40.25, 95.5, 61.75, 128.125, 72.5, 101.25][frame % 6]!),
        ),
        restFrames: 0,
        drag: DRAG,
      });
      // Only what each frame showed is kept, not the row ids: a long run's samples are large.
      for (const sample of trace.samples) {
        if (sample.drift !== null && Math.abs(sample.drift) > 1 && driftLog.length < 10)
          driftLog.push(
            `round ${rounds} frame ${sample.frame}: ${sample.anchorId} moved ${sample.drift.toFixed(1)} px (wheel ${sample.wheelPixels.toFixed(1)}, top ${Math.round(sample.scrollTop)})`,
          );
        const blank =
          sample.topRowId === null ||
          sample.missingRow ||
          sample.unexpectedRowBoxGap > 1 / 64 ||
          Math.max(sample.topEdgeGap, sample.bottomEdgeGap) > 8;
        if (blank && blankLog.length < 10)
          blankLog.push(
            `round ${rounds} frame ${sample.frame}: top ${Math.round(sample.scrollTop)} row ${sample.topRowId} edge ${Math.round(sample.topEdgeGap)}/${Math.round(sample.bottomEdgeGap)} gap ${round2(sample.unexpectedRowBoxGap)} missing ${sample.missingRow} pair ${sample.unexpectedPair}`,
          );
      }
      traces.push({ ...trace, samples: trace.samples.map((sample) => ({ ...sample, rowBoxIds: [] })) });
      const probe = await page.evaluate(() => {
        const holder = globalThis as unknown as {
          __cmuxResizeTrace: ResizeEntry[];
          __cmuxScrollTrace: { writer: string; from: number; to: number; at: number }[];
          __cmuxRefineTrace: { at: number; following: boolean }[];
        };
        const resizes = holder.__cmuxResizeTrace.splice(0);
        // A first measure's row is still mounted right after its frame: its kind, from its class.
        for (const entry of resizes)
          if (entry.first && Math.abs(entry.delta) > 1) {
            const row = document.querySelector<HTMLElement>(`.acpmux-row[aria-posinset="${entry.index + 1}"]`);
            entry.kind = row
              ? [...row.classList].find((name) => name.startsWith("acpmux-") && !name.startsWith("acpmux-row"))
              : undefined;
            // The row's boxes, three deep, with their heights: what the estimate missed.
            if (row && entry.kind && !(holder as unknown as { __dumped?: Set<string> }).__dumped?.has(entry.kind)) {
              const dumped = ((holder as unknown as { __dumped?: Set<string> }).__dumped ??= new Set());
              dumped.add(entry.kind);
              const walk = (node: Element, depth: number): string =>
                `${node.className.toString().split(/\s+/).slice(0, 2).join(".")}:${Math.round(node.getBoundingClientRect().height)}` +
                (depth < Number((globalThis as { __dumpDepth?: number }).__dumpDepth ?? 4) && node.children.length
                  ? `[${[...node.children]
                      .slice(0, 12)
                      .map((child) => walk(child, depth + 1))
                      .join(" ")}]`
                  : "");
              entry.kind += ` ${row.dataset.rowId} est ${entry.size} drawn ${entry.size + entry.delta} ${walk(row, 0)}`;
            }
          }
        return {
          resizes,
          writes: holder.__cmuxScrollTrace.splice(0),
          refines: holder.__cmuxRefineTrace.splice(0),
        };
      });
      refines = refines.concat(probe.refines.map((each) => (each.following ? 1 : 0)));
      const where = (entry: ResizeEntry) =>
        entry.start + entry.size <= entry.offset
          ? "above"
          : entry.start < entry.offset
            ? "edge"
            : entry.start < entry.offset + entry.view
              ? "view"
              : "below";
      const bucketOf = (entry: ResizeEntry) =>
        `${entry.first ? "first" : "re"} ${where(entry)} ${entry.backward ? "up" : "still"} ${entry.adjusted ? "held" : "moved"}`;
      for (const entry of probe.resizes) {
        const bucket = resizeBuckets.get(bucketOf(entry)) ?? { count: 0, px: 0 };
        bucket.count += 1;
        bucket.px += Math.abs(entry.delta);
        resizeBuckets.set(bucketOf(entry), bucket);
        if (entry.kind?.includes(" est ")) console.log(`transcript-scroll-up ${name} dump ${entry.kind}`);
        if (entry.first) {
          const kind = entry.kind?.split(" ")[0] ?? (Math.abs(entry.delta) > 1 ? "unmounted" : "exact");
          firstErrorsByKind.set(kind, [...(firstErrorsByKind.get(kind) ?? []), entry.delta]);
        }
      }
      for (let index = 1; index < trace.samples.length; index++) {
        const sample = trace.samples[index]!;
        if (sample.drift === null || sample.wheelPixels === 0) continue;
        const moved = sample.drift - sample.wheelPixels;
        // Every frame whose row under the pointer moved off the wheel: a reversal (against it) or a drift.
        if (Math.abs(sample.drift) <= 1) continue;
        const reversed = sample.wheelPixels < 0 ? moved < -1 : moved > 1;
        const from = trace.samples[index - 1]!.readAt;
        const inFrame = <T extends { at: number }>(list: T[]) =>
          list.filter((each) => each.at > from && each.at <= sample.readAt);
        const resizes = inFrame(probe.resizes);
        const writes = inFrame(probe.writes);
        // The size changes that moved the rows in view: rows above or across the top edge the offset did not follow.
        const unheld = resizes.filter((each) => !each.adjusted && where(each) !== "view" && where(each) !== "below");
        const cause = writes.some((each) => each.writer === "older")
          ? "older page"
          : unheld.length
            ? `${unheld.some((each) => each.first) ? "first" : "re"}-measure above, not held`
            : resizes.some((each) => each.adjusted)
              ? "held resize"
              : writes.length
                ? `write ${[...new Set(writes.map((each) => each.writer))].join("+")}`
                : "none traced";
        const label = `${reversed ? "reversal" : "drift"} ${cause}`;
        const tally = reversalCauses.get(label) ?? { frames: 0, px: 0 };
        tally.frames += 1;
        tally.px += Math.abs(reversed ? moved : sample.drift);
        reversalCauses.set(label, tally);
        if (reversalWhy.length < 40 && (reversed || reversalWhy.length < 20))
          reversalWhy.push(
            `round ${rounds} frame ${sample.frame}: ${reversed ? "reversal" : "drift"} ${sample.drift.toFixed(1)} moved ${moved.toFixed(1)} (wheel ${sample.wheelPixels.toFixed(1)}) cause ${cause}; resizes ${resizes
              .map((each) => `${each.index}:${bucketOf(each)}:${each.delta.toFixed(1)}`)
              .join(
                ", ",
              )}; writes ${writes.map((each) => `${each.writer}:${(each.to - each.from).toFixed(1)}`).join(", ")}`,
          );
      }
      // Where each round left the view: the room held above the loaded rows, the offset and the height.
      if (roundLog.length < 40)
        roundLog.push(
          await page.evaluate(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const room = document.querySelector("[data-older-room]")?.getAttribute("data-older-room") ?? "0";
            return `room ${room} top ${Math.round(scroller.scrollTop)} height ${scroller.scrollHeight}`;
          }),
        );
      const atTop = await page.evaluate((first) => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        return !!document.querySelector(`[data-row-id="${first}"]`) && scroller.scrollTop <= 1;
      }, FIRST_PROMPT);
      if (atTop) break;
      if (PAGES > 0) {
        const drawn = await page.evaluate(
          () =>
            (window as unknown as { __olderWire: { asks: Map<number, { settledAt?: number }> } }).__olderWire.asks.size,
        );
        if (drawn >= PAGES) break;
      }
    }
    const watched = await page.evaluate(() => {
      const holder = window as unknown as {
        __upWatch: { frames: Frame[]; long: number[]; spans: [number, number][]; origin: number; stop(): void };
        __longtasks: boolean;
      };
      holder.__upWatch.stop();
      return {
        frames: holder.__upWatch.frames,
        long: holder.__upWatch.long,
        spans: holder.__upWatch.spans,
        longtasks: holder.__longtasks,
      };
    });
    if (process.env.MOUNT_RUNS === "1")
      for (const [index, frame] of watched.frames.entries())
        console.log(
          `mount-runs ${index} top=${Math.round(frame.scrollTop)} h=${frame.clientHeight} mounted=${frame.mounted} ${frame.runs ?? ""}`,
        );
    // The DOM after the fling: a style pass's cost follows the elements it may have to match, so a count that
    // grows with the chat (not the mounted rows) names an O(n) restyle. Printed as `census` lines.
    const census = await page.evaluate(() => {
      const all = document.querySelectorAll("*");
      const scroller = document.querySelector(".acpmux-scroll, [data-acpmux-scroller]") ?? undefined;
      const byClass = new Map<string, number>();
      for (const element of all) {
        const name = (element.getAttribute("class") ?? "").split(/\s+/)[0] || element.localName;
        byClass.set(name, (byClass.get(name) ?? 0) + 1);
      }
      // Rules whose subject (the compound after the last combinator) names no class, id or tag: the engine
      // buckets a rule by its subject, so each of these is tried against every element it restyles.
      let rules = 0;
      const universal: string[] = [];
      const walk = (list: CSSRuleList) => {
        for (const rule of list) {
          if (rule instanceof CSSStyleRule) {
            rules += 1;
            for (const selector of rule.selectorText.split(/,(?![^(]*\))/)) {
              const subject =
                selector
                  .trim()
                  .split(/\s*[\s>+~]\s*(?![^(]*\))/)
                  .pop() ?? "";
              const bare = subject.replace(/\([^)]*\)/g, "()");
              if (!/[.#]|^[a-z]/i.test(bare)) universal.push(selector.trim());
            }
          }
          const inner = (rule as CSSGroupingRule).cssRules;
          if (inner) walk(inner);
        }
      };
      for (const sheet of document.styleSheets)
        try {
          walk(sheet.cssRules);
        } catch {
          // A sheet from another origin has no readable rules.
        }
      return {
        elements: all.length,
        rows: document.querySelectorAll(".acpmux-row").length,
        inScroller: scroller ? scroller.querySelectorAll("*").length : -1,
        styled: document.querySelectorAll("[style]").length,
        sheets: document.styleSheets.length,
        rules,
        universal: universal.length,
        universalSample: universal.slice(0, 40),
        top: [...byClass].sort((a, b) => b[1] - a[1]).slice(0, 12),
      };
    });
    console.log(`transcript-scroll-up ${name} census ${JSON.stringify(census)}`);
    // Older pages: each ask the transcript made, to the first painted frame after it settled whose content
    // height changed (the page's rows drawn); and each page on the wire, ask to reply.
    const wire = await page.evaluate(() => {
      const held = (
        window as unknown as {
          __olderWire: {
            pages: { before: number; limit: number; sentAt: number; recvAt: number; bytes: number }[];
            asks: Map<number, { askAt: number; settledAt?: number }>;
          };
        }
      ).__olderWire;
      return { pages: held.pages, asks: [...held.asks.values()] };
    });
    const askToDrawn: number[] = [];
    const drawnAsks: { askAt: number; settledAt: number; drawnAt: number }[] = [];
    let cpuProfile: CpuProfile | undefined;
    let undrawnAsks = 0;
    for (const ask of wire.asks) {
      if (ask.settledAt === undefined) continue;
      const before = watched.frames.filter((frame) => frame.paint <= ask.settledAt!).at(-1);
      // Its rows drawn: the content height changed, or rows moved down in the list (`shifted`). A long chat
      // holds room above its loaded rows and sheds below what a page adds above (#47373), so its height stays
      // as it was when a page lands: by height alone every page of a 10k-row chat read as undrawn (pool job
      // 62d474a79786b1869028ced7: 10 asks, 10 undrawn, each one's rows shifted within 80 ms of its ask).
      const drawn = watched.frames.find(
        (frame) =>
          (frame.paint > ask.settledAt! && (!before || frame.scrollHeight !== before.scrollHeight)) ||
          (frame.paint > ask.askAt && frame.shifted > 0),
      );
      if (drawn && drawn.paint - ask.settledAt < 1000) {
        askToDrawn.push(drawn.paint - ask.askAt);
        // One line a page: bench/transcript-scroll-up-ab.sh pools them over repeats.
        console.log(
          `transcript-scroll-up ${name} page ${askToDrawn.length} askToDrawn ${round2(drawn.paint - ask.askAt)}`,
        );
        drawnAsks.push({ askAt: ask.askAt, settledAt: ask.settledAt, drawnAt: drawn.paint });
      } else undrawnAsks += 1;
    }
    // Each ask to the first painted frame after it whose rows moved down in the list (`shifted`): an older
    // page drawn above them, whatever the content height did (the window sheds below what a page adds above).
    const askToShifted: number[] = [];
    let unshiftedAsks = 0;
    const askAts = wire.asks.map((ask) => ask.askAt).sort((a, b) => a - b);
    for (const [at, askAt] of askAts.entries()) {
      const next = askAts[at + 1] ?? Infinity;
      const drawn = watched.frames.find((frame) => frame.paint > askAt && frame.shifted > 0);
      // A shift past the next ask may be that ask's page: this one drew nothing of its own before it.
      if (drawn && drawn.paint <= next + 1000) askToShifted.push(drawn.paint - askAt);
      else unshiftedAsks += 1;
    }
    const wireMs = wire.pages.map((each) => each.recvAt - each.sentAt);
    // A frame the reader asked to go up and the view moved less (held at the loaded rows' top, or a wheel
    // the pane cancelled there) while history was left above: the wait for a page, what a person sees as
    // loading.
    const loadingFrames = traces
      .flatMap((trace) => trace.samples)
      .filter(
        (sample) =>
          sample.requestedPixels < 0 && sample.wheelPixels > sample.requestedPixels + 1 && sample.scrollTop > 1,
      ).length;
    if (cdp) {
      type Node = {
        id: number;
        callFrame: { functionName: string; url: string; lineNumber: number };
        children?: number[];
      };
      const { profile } = (await cdp.send("Profiler.stop")) as unknown as {
        profile: { nodes: Node[]; samples: number[]; timeDeltas: number[]; startTime: number };
      };
      cpuProfile = profile;
      // Self time inside the long tasks only (each sample's page time: the profile's start, read on
      // the page, plus the deltas so far), by function.
      const inLong = new Map<string, number>();
      let clock = 0;
      const byId = new Map(profile.nodes.map((node) => [node.id, node]));
      const parents = new Map<number, Node>();
      for (const node of profile.nodes) for (const child of node.children ?? []) parents.set(child, node);
      const self = new Map<string, number>();
      const total = new Map<string, number>();
      const callers = new Map<string, number>();
      const label = (each: Node) =>
        `${each.callFrame.functionName || "(anon)"} ${each.callFrame.url.split("/").pop()?.split("?")[0] ?? ""}:${each.callFrame.lineNumber + 1}`;
      profile.samples.forEach((id, index) => {
        const ms = (profile.timeDeltas[index] ?? 0) / 1000;
        clock += ms;
        const node = byId.get(id)!;
        if (node.callFrame.functionName === "(idle)") return;
        self.set(label(node), (self.get(label(node)) ?? 0) + ms);
        const at = profiledAt + clock;
        if (watched.spans.some(([from, to]) => at >= from && at <= to)) {
          // Charged to the nearest frame of the page's own code, so a forced layout names its caller.
          let owner: Node | undefined = node;
          while (owner && !owner.callFrame.url) owner = parents.get(owner.id);
          const key = owner ? label(owner) : label(node);
          inLong.set(key, (inLong.get(key) ?? 0) + ms);
        }
        // A native frame (a forced layout in getBoundingClientRect, scrollTop) is charged to the
        // script that called it, so the page's own reads and the harness's read apart.
        if (!node.callFrame.url) {
          const caller = parents.get(node.id);
          if (caller) {
            const key = `${node.callFrame.functionName} <- ${label(caller)}`;
            callers.set(key, (callers.get(key) ?? 0) + ms);
          }
        }
        // Inclusive time per function, once per sample however deep it recurses.
        const seen = new Set<string>();
        for (let at: Node | undefined = node; at; at = parents.get(at.id)) {
          const key = label(at);
          if (seen.has(key) || !at.callFrame.url) continue;
          seen.add(key);
          total.set(key, (total.get(key) ?? 0) + ms);
        }
      });
      const top = (map: Map<string, number>, count: number) => [...map].sort((a, b) => b[1] - a[1]).slice(0, count);
      for (const [key, ms] of top(self, 30))
        console.log(`transcript-scroll-up profile self ${Math.round(ms)} ms ${key}`);
      for (const [key, ms] of top(inLong, 20))
        console.log(`transcript-scroll-up profile long ${Math.round(ms)} ms ${key}`);
      for (const [key, ms] of top(callers, 15))
        console.log(`transcript-scroll-up profile native ${Math.round(ms)} ms ${key}`);
      // The source at each of the busiest anonymous or bundled frames, since a bundle's line says little.
      const where = new Map<string, { url: string; line: number; column: number }>();
      for (const node of profile.nodes)
        if (node.callFrame.url)
          where.set(
            `${node.callFrame.functionName || "(anon)"} ${node.callFrame.url.split("/").pop()?.split("?")[0] ?? ""}:${node.callFrame.lineNumber + 1}`,
            {
              url: node.callFrame.url,
              line: node.callFrame.lineNumber,
              column: (node.callFrame as { columnNumber?: number }).columnNumber ?? 0,
            },
          );
      const sources = new Map<string, string[]>();
      const callerKeys = top(callers, 8).map(([key]) => key.split(" <- ")[1]!);
      for (const key of new Set([...top(self, 20).map(([each]) => each), ...callerKeys])) {
        const at = where.get(key);
        if (!at) continue;
        if (!sources.has(at.url))
          sources.set(
            at.url,
            ((await page.evaluate((url) => fetch(url).then((r) => r.text()), at.url)) as string).split("\n"),
          );
        const lines = sources.get(at.url)!;
        const line = lines[at.line] ?? "";
        const after = lines
          .slice(at.line + 1, at.line + 7)
          .map((each) => each.trim())
          .join(" | ");
        console.log(
          `transcript-scroll-up profile at ${key}: ${line.slice(Math.max(0, at.column - 40), at.column + 160).trim()} | ${after.slice(0, 400)}`,
        );
      }
      for (const [key, ms] of top(total, 40))
        console.log(`transcript-scroll-up profile total ${Math.round(ms)} ms ${key}`);
      // The hottest lines of the busiest bundled functions (each node's `positionTicks`, a sample's line): a
      // function's self time with no callee to show is a loop or a builtin (a findIndex, a spread) on a line.
      const ticks = new Map<string, Map<number, number>>();
      for (const node of profile.nodes) {
        const at = (node as { positionTicks?: { line: number; ticks: number }[] }).positionTicks;
        if (!at || !node.callFrame.url) continue;
        const key = label(node);
        const lines = ticks.get(key) ?? new Map<number, number>();
        for (const tick of at) lines.set(tick.line, (lines.get(tick.line) ?? 0) + tick.ticks);
        ticks.set(key, lines);
      }
      for (const [key] of top(self, 6)) {
        const lines = ticks.get(key);
        const at = where.get(key);
        if (!lines || !at) continue;
        const source = sources.get(at.url) ?? [];
        for (const [line, count] of [...lines].sort((a, b) => b[1] - a[1]).slice(0, 8))
          console.log(
            `transcript-scroll-up profile line ${count} ticks ${key} @${line}: ${(source[line - 1] ?? "").trim().slice(0, 200)}`,
          );
      }
    }
    if (tracer) {
      const complete = new Promise<{ stream?: string; dataLossOccurred?: boolean }>((done) =>
        tracer.once("Tracing.tracingComplete", done),
      );
      await tracer.send("Tracing.end");
      const { stream, dataLossOccurred } = await complete;
      const chunks: string[] = [];
      for (;;) {
        const read = await tracer.send("IO.read", { handle: stream! });
        chunks.push(read.base64Encoded ? Buffer.from(read.data, "base64").toString() : read.data);
        if (read.eof) break;
      }
      await tracer.send("IO.close", { handle: stream! });
      const text = chunks.join("");
      const parsed = JSON.parse(text) as { traceEvents?: unknown[] } | unknown[];
      const events = (Array.isArray(parsed) ? parsed : (parsed.traceEvents ?? [])) as Parameters<
        typeof reportOlderSplit
      >[0];
      console.log(
        `OLDER-SPLIT trace ${events.length} events, ${Math.round(text.length / 1048576)} MiB, data lost: ${dataLossOccurred === true}`,
      );
      const split = (await page.evaluate(
        () => (window as unknown as { __olderSplit: Record<string, number[]> }).__olderSplit,
      )) as Record<"reply" | "fold" | "published" | "commits", number[]>;
      reportOlderSplit(events, cpuProfile, {
        asks: drawnAsks,
        ...split,
        frames: traces.map((trace) => trace.samples.map((sample) => sample.paint)),
        longSpans: watched.spans,
      });
    }
    // RESTYLE=1: the elements restyled over the run, per painted frame and per style pass.
    let restyled:
      | ({ perFrame: number; passP95: number; passMax: number; lost: boolean } & Record<string, number | boolean>)
      | undefined;
    if (restyler) {
      const complete = new Promise<{ stream?: string; dataLossOccurred?: boolean }>((done) =>
        restyler.once("Tracing.tracingComplete", done),
      );
      await restyler.send("Tracing.end");
      const { stream, dataLossOccurred } = await complete;
      const chunks: string[] = [];
      for (;;) {
        const read = await restyler.send("IO.read", { handle: stream! });
        chunks.push(read.base64Encoded ? Buffer.from(read.data, "base64").toString() : read.data);
        if (read.eof) break;
      }
      await restyler.send("IO.close", { handle: stream! });
      const parsed = JSON.parse(chunks.join("")) as { traceEvents?: unknown[] } | unknown[];
      const events = (Array.isArray(parsed) ? parsed : (parsed.traceEvents ?? [])) as {
        name?: string;
        ph?: string;
        dur?: number;
        args?: {
          elementCount?: number;
          data?: { elementCount?: number };
          beginData?: {
            dirtyObjects?: number;
            totalObjects?: number;
            stackTrace?: { functionName?: string; url?: string; lineNumber?: number }[];
          };
        };
      }[];
      // Each forced style or layout pass by the script that forced it (the trace's stack on a pass that a read
      // forced; a frame's own pass has none): the top frame and its caller.
      const forcers = new Map<string, number>();
      // What each forcer's passes cost: elements restyled (style) and ms, so a pass count names its weight.
      const forcerCost = new Map<string, { elements: number; ms: number }>();
      let unforced = { passes: 0, elements: 0, ms: 0 };
      for (const event of events) {
        if ((event.name !== "UpdateLayoutTree" && event.name !== "Layout") || event.ph !== "X") continue;
        const stack = event.args?.beginData?.stackTrace;
        const elements = event.args?.elementCount ?? event.args?.data?.elementCount ?? 0;
        if (!stack?.length) {
          if (event.name === "UpdateLayoutTree")
            unforced = {
              passes: unforced.passes + 1,
              elements: unforced.elements + elements,
              ms: unforced.ms + (event.dur ?? 0) / 1000,
            };
          continue;
        }
        const at = (frame?: { functionName?: string; url?: string; lineNumber?: number }) =>
          frame ? `${frame.functionName || "(anon)"}@${(frame.url ?? "").split("/").pop()}:${frame.lineNumber}` : "";
        const key = `${event.name} ${at(stack[0])} <- ${at(stack[1])} <- ${at(stack[2])}`;
        forcers.set(key, (forcers.get(key) ?? 0) + 1);
        const cost = forcerCost.get(key) ?? { elements: 0, ms: 0 };
        forcerCost.set(key, { elements: cost.elements + elements, ms: cost.ms + (event.dur ?? 0) / 1000 });
      }
      for (const [key, count] of [...forcers].sort((a, b) => b[1] - a[1]).slice(0, 20)) {
        const cost = forcerCost.get(key)!;
        console.log(
          `transcript-scroll-up ${name} forced ${count} ${key} (${cost.elements} elements, ${Math.round(cost.ms)} ms)`,
        );
      }
      console.log(
        `transcript-scroll-up ${name} unforced style ${unforced.passes} (${unforced.elements} elements, ${Math.round(unforced.ms)} ms)`,
      );
      const selectors = new Map<string, { us: number; attempts: number; matches: number; rejects: number }>();
      for (const event of events as { args?: { selector_stats?: { selector_timings?: SelectorTiming[] } } }[]) {
        for (const timing of event.args?.selector_stats?.selector_timings ?? []) {
          const key = timing.selector ?? "";
          const sum = selectors.get(key) ?? { us: 0, attempts: 0, matches: 0, rejects: 0 };
          sum.us += timing.elapsed ?? timing["elapsed (us)"] ?? 0;
          sum.attempts += timing.match_attempts ?? 0;
          sum.matches += timing.match_count ?? 0;
          sum.rejects += timing.fast_reject_count ?? 0;
          selectors.set(key, sum);
        }
      }
      const selectorUs = [...selectors.values()].reduce((total, each) => total + each.us, 0);
      if (selectors.size)
        console.log(
          `transcript-scroll-up ${name} selectors ${selectors.size} ${Math.round(selectorUs / 1000)} ms matching`,
        );
      for (const [key, sum] of [...selectors].sort((a, b) => b[1].us - a[1].us).slice(0, 40))
        console.log(
          `transcript-scroll-up ${name} selector ${Math.round(sum.us / 1000)} ms ${sum.attempts} tried ${sum.matches} matched ${sum.rejects} rejected ${key.slice(0, 160)}`,
        );
      const styleEvents = events.filter((event) => event.name === "UpdateLayoutTree" && event.ph === "X");
      const passes = events
        .filter((event) => event.name === "UpdateLayoutTree" && (event.ph === "X" || event.ph === "E"))
        .map((event) => event.args?.elementCount ?? event.args?.data?.elementCount ?? 0);
      const layouts = events.filter((event) => event.name === "Layout" && event.ph === "X");
      const ms = (list: typeof events) => round2(list.reduce((sum, event) => sum + (event.dur ?? 0), 0) / 1000);
      const painted = Math.max(1, watched.frames.length);
      restyled = {
        perFrame: round2(passes.reduce((sum, count) => sum + count, 0) / painted),
        passP95: percentile(passes, 95),
        passMax: Math.max(0, ...passes),
        lost: dataLossOccurred === true,
        // What a frame's style and layout cost, and of what: a pass's time over its elements, and the layout
        // objects each layout walked (`totalObjects`) against those it had to lay out (`dirtyObjects`).
        stylePassesPerFrame: round2(styleEvents.length / painted),
        styleMsPerFrame: round2(ms(styleEvents) / painted),
        styleUsPerElement: round2(
          (ms(styleEvents) * 1000) /
            Math.max(
              1,
              passes.reduce((sum, count) => sum + count, 0),
            ),
        ),
        layoutsPerFrame: round2(layouts.length / painted),
        layoutMsPerFrame: round2(ms(layouts) / painted),
        layoutTotalObjectsP95: percentile(
          layouts.map((event) => event.args?.beginData?.totalObjects ?? 0),
          95,
        ),
        layoutDirtyObjectsP95: percentile(
          layouts.map((event) => event.args?.beginData?.dirtyObjects ?? 0),
          95,
        ),
      };
    }
    const reachedTop = rounds < MAX_ROUNDS;
    const pages = pane.methods.filter((method) => method === "_acpmux/events").length;
    const samples = traces.flatMap((trace) => trace.samples);
    const intervals: number[] = [];
    for (const trace of traces)
      for (let index = 1; index < trace.samples.length; index++)
        intervals.push(trace.samples[index]!.paint - trace.samples[index - 1]!.paint);
    const blankFrames = samples.filter(
      (sample) =>
        sample.topRowId === null ||
        sample.missingRow ||
        sample.unexpectedRowBoxGap > 1 / 64 ||
        Math.max(sample.topEdgeGap, sample.bottomEdgeGap) > 8,
    ).length;
    const emptyFrames = samples.filter((sample) => sample.topRowId === null).length;
    const drifts = samples.filter((sample) => sample.drift !== null).map((sample) => Math.abs(sample.drift!));
    const shifted = drifts.filter((drift) => drift > 1).length;
    // A reversal: the wheel went up (the rows should move down) and the row under the pointer moved up on screen
    // by more than 1 px, or the wheel went down and it moved down. The reader did not make it: the hitch.
    const reversals = samples
      .filter((sample) => sample.drift !== null && sample.wheelPixels !== 0)
      .map((sample) => ({ moved: sample.drift! - sample.wheelPixels, wheel: sample.wheelPixels }))
      .filter(({ moved, wheel }) => (wheel < 0 ? moved < -1 : moved > 1))
      .map(({ moved }) => Math.abs(moved));
    // The thumb: its size is the viewport's share of the content; its top, that share of the offset.
    const frames = watched.frames.filter((frame) => frame.scrollHeight > frame.clientHeight);
    const size = (frame: Frame) => frame.clientHeight / frame.scrollHeight;
    const thumbTop = (frame: Frame) => (frame.scrollTop / frame.scrollHeight) * frame.clientHeight;
    const first = frames[0] ? size(frames[0]) : 0;
    let sizeChange = 0;
    let thumbDown = 0;
    let thumbDownMax = 0;
    for (let index = 0; index < frames.length; index++) {
      sizeChange = Math.max(sizeChange, Math.abs(size(frames[index]!) / first - 1));
      if (index === 0) continue;
      const moved = thumbTop(frames[index]!) - thumbTop(frames[index - 1]!);
      if (moved > 1) {
        thumbDown += 1;
        thumbDownMax = Math.max(thumbDownMax, moved);
      }
    }
    const summary = {
      engine: name,
      turns: TURNS,
      step: STEP,
      fling: FLING,
      latencyMs: LATENCY,
      reachedTop,
      rounds: rounds + 1,
      pages,
      seconds: round2((performance.now() - started) / 1000),
      frames: samples.length,
      wheelPx: Math.round(samples.reduce((sum, sample) => sum + sample.wheelPixels, 0)),
      cancelledWheels: traces.reduce((sum, trace) => sum + trace.cancelledWheels, 0),
      blankFrames,
      emptyFrames,
      maxEdgeGap: Math.round(
        Math.max(0, ...samples.map((sample) => Math.max(sample.topEdgeGap, sample.bottomEdgeGap))),
      ),
      driftMax: round2(Math.max(0, ...drifts)),
      driftFrames: shifted,
      reversalFrames: reversals.length,
      reversalPx: Math.round(reversals.reduce((sum, px) => sum + px, 0)),
      driftSum: Math.round(drifts.reduce((sum, drift) => sum + drift, 0)),
      frameP50: round2(percentile(intervals, 50)),
      frameP95: round2(percentile(intervals, 95)),
      frameMax: round2(Math.max(0, ...intervals)),
      lateFrames: intervals.filter((interval) => interval > 1000 / 120).length,
      longTasks: watched.longtasks ? watched.long.length : null,
      longTaskMs: watched.longtasks ? Math.round(watched.long.reduce((sum, ms) => sum + ms, 0)) : null,
      thumbSizeStartPct: round2(first * 100),
      thumbSizeEndPct: round2(frames.length ? size(frames.at(-1)!) * 100 : 0),
      thumbSizeChangePct: round2(sizeChange * 100),
      thumbDown,
      thumbDownMax: round2(thumbDownMax),
      mode: MODE,
      fixture: FLAT ? `flat ${ROWS} rows` : `${GEMINI ? "gemini" : "ordinary"} ${TURNS} turns`,
      width: WIDTH,
      rule: RULE ?? "virtual-core",
      detail: DETAIL,
      asks: wire.asks.length,
      askToDrawnP50: round2(percentile(askToDrawn, 50)),
      askToDrawnP95: round2(percentile(askToDrawn, 95)),
      askToDrawnMax: round2(Math.max(0, ...askToDrawn)),
      undrawnAsks,
      askToShiftedP50: round2(percentile(askToShifted, 50)),
      askToShiftedP95: round2(percentile(askToShifted, 95)),
      askToShiftedMax: round2(Math.max(0, ...askToShifted)),
      unshiftedAsks,
      shiftedFrames: watched.frames.filter((frame) => frame.shifted > 0).length,
      loadingFrames,
      wirePages: wire.pages.length,
      wireMsP50: round2(percentile(wireMs, 50)),
      wireMsP95: round2(percentile(wireMs, 95)),
      wireKiBP50: round2(
        percentile(
          wire.pages.map((each) => each.bytes / 1024),
          50,
        ),
      ),
      wireKiBMax: round2(Math.max(0, ...wire.pages.map((each) => each.bytes / 1024))),
      // Rows mounted per painted frame while the run scrolled (`Frame.mounted`).
      mountedRowsP95: percentile(
        watched.frames.map((frame) => frame.mounted),
        95,
      ),
      mountedRowsMax: Math.max(0, ...watched.frames.map((frame) => frame.mounted)),
      mountedRowsPerFrame: round2(
        watched.frames.reduce((sum, frame) => sum + frame.mounted, 0) / Math.max(1, watched.frames.length),
      ),
      // The same per pixel scrolled: a painted frame of a slow fling scrolls more, so per frame alone reads a slow
      // frame's extra step as rows the window mounted for nothing. Frames where an older page landed (rows shifted,
      // the offset moved by the page's height) are left out, and so are frames that did not move.
      ...mountsPerScroll(watched.frames),
      ...(restyled
        ? {
            restyledPerFrame: restyled.perFrame,
            restyledPassP95: restyled.passP95,
            restyledPassMax: restyled.passMax,
            restyleTraceLost: restyled.lost,
            stylePassesPerFrame: restyled.stylePassesPerFrame,
            styleMsPerFrame: restyled.styleMsPerFrame,
            styleUsPerElement: restyled.styleUsPerElement,
            layoutsPerFrame: restyled.layoutsPerFrame,
            layoutMsPerFrame: restyled.layoutMsPerFrame,
            layoutTotalObjectsP95: restyled.layoutTotalObjectsP95,
            layoutDirtyObjectsP95: restyled.layoutDirtyObjectsP95,
          }
        : {}),
    };
    for (const [key, value] of Object.entries(summary))
      if (key !== "engine") console.log(`transcript-scroll-up ${name} ${key}: ${JSON.stringify(value)}`);
    for (const line of blankLog) console.log(`transcript-scroll-up ${name} blank ${line}`);
    for (const line of driftLog) console.log(`transcript-scroll-up ${name} drift ${line}`);
    for (const [bucket, { count, px }] of [...resizeBuckets].sort((a, b) => b[1].px - a[1].px))
      console.log(`transcript-scroll-up ${name} resize ${bucket}: ${count} (${Math.round(px)} px)`);
    for (const [kind, deltas] of [...firstErrorsByKind].sort((a, b) => b[1].length - a[1].length)) {
      const abs = deltas.map(Math.abs);
      console.log(
        `transcript-scroll-up ${name} first-measure ${kind}: ${deltas.length} rows, |error| p50 ${round2(percentile(abs, 50))} p95 ${round2(percentile(abs, 95))} max ${round2(Math.max(0, ...abs))} px, mean ${round2(deltas.reduce((sum, each) => sum + each, 0) / Math.max(1, deltas.length))}`,
      );
    }
    console.log(
      `transcript-scroll-up ${name} refines: ${refines.length} (${refines.filter((each) => each === 0).length} skipped, not following)`,
    );
    for (const [cause, { frames, px }] of reversalCauses)
      console.log(`transcript-scroll-up ${name} cause ${cause}: ${frames} frames (${Math.round(px)} px)`);
    for (const line of reversalWhy) console.log(`transcript-scroll-up ${name} why ${line}`);
    for (const [at, line] of roundLog.entries()) console.log(`transcript-scroll-up ${name} round ${at} ${line}`);
    // The first painted frames' heights: whether the room was there when the reader began.
    console.log(
      `transcript-scroll-up ${name} first heights: ${watched.frames
        .slice(0, 6)
        .map((frame) => frame.scrollHeight)
        .join(" ")}`,
    );
    perfRow({ name: `transcript_scroll_up.${name}.interval`, p50: summary.frameP50, p95: summary.frameP95 });
    perfRow({
      name: `transcript_scroll_up.${name}.${GEMINI ? "gemini." : ""}drift_frames`,
      p50: summary.driftFrames,
      p95: summary.driftFrames,
      unit: "frames",
      target: 0,
    });
    perfRow({
      name: `transcript_scroll_up.${name}.${GEMINI ? "gemini." : ""}reversal_frames`,
      p50: summary.reversalFrames,
      p95: summary.reversalFrames,
      unit: "frames",
      target: 0,
    });
    perfRow({
      name: `transcript_scroll_up.${name}.${MODE}.older_page_drawn`,
      p50: summary.askToDrawnP50,
      p95: summary.askToDrawnP95,
    });
    await page.close();
    return summary;
  } finally {
    await pane.close();
    await browser.close();
  }
}

/// The engine's own cost of the same wheel on a static page as tall as the chat (paragraphs, no
/// script): the frame p95 a headless engine on this host reaches with no app work at all. WebKit
/// on a Linux CI host paints in software and does not reach 60 Hz here even so; the app's frames
/// are held to the budget or to this floor, whichever is higher.
async function scrollFloor(engine: BrowserType): Promise<number> {
  const browser = await engine.launch({ headless: true });
  try {
    const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
    await page.setContent(
      `<div id="s" style="height:800px;overflow:auto;font:14px/20px sans-serif">${Array.from(
        { length: 2400 },
        (_, index) =>
          `<p style="margin:0 0 24px;padding:8px 12px;border-radius:8px;background:#f4f4f4">Turn ${index}: ${"some reply text that wraps across the line ".repeat(4)}</p>`,
      ).join("")}</div>`,
    );
    return await page.evaluate(
      ({ steps }) =>
        new Promise<number>((done) => {
          const scroller = document.getElementById("s")!;
          scroller.scrollTop = scroller.scrollHeight;
          const at: number[] = [];
          let frame = 0;
          const tick = (now: number) => {
            at.push(now);
            scroller.scrollTop -= steps[frame % steps.length]!;
            frame += 1;
            if (frame < 600) requestAnimationFrame(tick);
            else {
              const gaps = at
                .slice(1)
                .map((each, index) => each - at[index]!)
                .sort((a, b) => a - b);
              done(gaps[Math.floor(gaps.length * 0.95)]!);
            }
          };
          requestAnimationFrame(tick);
        }),
      { steps: [40.25, 95.5, 61.75, 128.125, 72.5, 101.25].map((step) => step * STEP) },
    );
  } finally {
    await browser.close();
  }
}

/// A vsync interval's jitter: a 60 Hz rAF interval reads 16.6 to 16.8 ms.
const FRAME_JITTER_MS = 0.5;

let failed = false;
for (const name of ENGINES) {
  const engine = name === "webkit" ? webkit : name === "chromium" ? chromium : undefined;
  if (!engine) throw new Error(`unknown engine ${name}`);
  const floor = await scrollFloor(engine);
  console.log(`transcript-scroll-up ${name} staticScrollP95: ${round2(floor)}`);
  const budget = Math.max(FRAME_BUDGET_MS, floor) + FRAME_JITTER_MS;
  const result = await run(name, engine);
  const misses = [
    !result.reachedTop && "did not reach the first prompt",
    result.blankFrames > 0 && `${result.blankFrames} blank frames`,
    result.driftMax >= 1 && `drift ${result.driftMax} px`,
    result.reversalFrames > 0 && `${result.reversalFrames} reversal frames (${result.reversalPx} px)`,
    result.frameP95 > budget && `p95 frame ${result.frameP95} ms over ${round2(budget)}`,
    (result.longTasks ?? 0) > 0 && `${result.longTasks} long tasks (${result.longTaskMs} ms)`,
    result.thumbSizeChangePct > 5 && `thumb size changed ${result.thumbSizeChangePct} %`,
    result.thumbDown > 0 && `thumb moved down on ${result.thumbDown} frames`,
  ].filter(Boolean);
  console.log(`transcript-scroll-up ${name} verdict: ${misses.length ? `MISS (${misses.join(", ")})` : "PASS"}`);
  if (misses.length) failed = true;
}
process.exit(failed ? 1 : 0);
