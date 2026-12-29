import { userScrollIntent } from "./conversation/userScroll";
// `debug.agent_pane load_seed` and `load_run`: the chat under load, through the real client.
// load_seed records a session of thousands of heavy turns (loadFixture.ts) in the mock daemon
// and opens it, so the whole transcript comes in through attach, the reducer and the snapshot
// path as a real agent's does. load_run then streams a turn at full speed while it scrolls the
// transcript up into the history and back, and reports every frame.
//
// A frame's work is the time from its start (the rAF timestamp) until the page has rendered it
// (a message posted from the frame runs after the rendering update), so a frame that misses a
// 120 Hz display needs more than 8.33 ms however fast the display under the run is.
import { MockAcpmuxSocket } from "./mock";
import { subscribePageSecond } from "../../ui/pageClock";
import { acpmuxPerf, frameStats, isBlank, median, percentile, round2 } from "./perf";

export type LoadRunOptions = {
  seconds?: number;
  /// Characters in each text delta, milliseconds between deltas, and deltas between large tool calls.
  chunk_chars?: number;
  chunk_ms?: number;
  tool_every?: number;
  /// What each delta is (mock.ts `LoadStreamOptions.kind`): reply text (the default), thought text,
  /// or a status change alone.
  stream_kind?: "text" | "thought" | "status";
  /// Scroll speed in points per second; 0 streams without scrolling.
  scroll_speed?: number;
  /// How far up the scroll goes before it turns back, in viewports.
  scroll_depth?: number;
  /// A reply this many words long arrives at once and reveals (for `reply_settle_ms`, default
  /// 1500) before the timed stream appends to it: per-frame cost against the reply's length.
  reply_words?: number;
  reply_settle_ms?: number;
};

const frame = () => new Promise<number>((resolve) => requestAnimationFrame(resolve));
const BUDGET_120 = 1000 / 120;

/** The model receipt is independent of the virtual transcript's mounted window. */
export function modelReady(log: { rows: number; last_prompt_seq: number | null }, turns: number): boolean {
  return Number.isInteger(turns) && turns > 0 && log.rows >= turns * 3 && log.last_prompt_seq !== null;
}

/// When the page has rendered the current frame: a posted message runs after the rendering update.
function afterRender(): Promise<number> {
  return new Promise((resolve) => {
    const channel = new MessageChannel();
    channel.port1.onmessage = () => {
      channel.port1.close();
      resolve(performance.now());
    };
    channel.port2.postMessage(0);
  });
}

export async function loadSeed(
  host: { selectSession(sessionId: string): void; rowCount(): number; rowIds?(): string[] },
  turns: number,
  options: { light?: boolean; queued?: number } = {},
): Promise<Record<string, unknown>> {
  const mock = MockAcpmuxSocket.live;
  if (!mock) return { error: "the pane is not on the mock daemon (run the app with --showcase)" };
  acpmuxPerf.enable();
  const started = performance.now();
  const session = mock.seedLoadSession(Math.max(1, Math.floor(turns)), options.light === true);
  const seeded = performance.now();
  host.selectSession(session);
  // The transcript is in once its row count stops growing. Each frame also reads what is on
  // screen: the first frame with transcript text in view (time to first content), whether that
  // frame was at the latest message, and every later frame whose rows in view moved (a shift).
  let last = -1;
  let still = 0;
  let firstContent: number | undefined;
  let firstAtLatest: boolean | undefined;
  let shifts = 0;
  let shown: string | undefined;
  // Large typing fixtures need time for the reducer and virtual transcript to mount their rows. A
  // fixed 25 s deadline returned zero rows on Chromium before the 100k-row L3 fixture had rendered,
  // which made the load result an invalid setup diagnostic rather than a typing measurement. Keep
  // ordinary load benches bounded at 25 s; only the explicitly large fixture gets the longer window.
  const deadlineMs = turns >= 10_000 ? 120_000 : 25_000;
  const deadline = performance.now() + deadlineMs;
  while (still < 20 && performance.now() < deadline) {
    await frame();
    const now = await afterRender();
    const count = host.rowCount();
    still = count === last && count > 0 ? still + 1 : 0;
    last = count;
    const view = inView();
    if (!view) continue;
    if (firstContent === undefined) {
      firstContent = now - seeded;
      firstAtLatest = view.atLatest;
    } else if (view.key !== shown) shifts += 1;
    shown = view.key;
  }
  const rows = host.rowCount();
  // The full chat, counted in the daemon's log the transcript pages from: `rows` is only the client's held window
  // (a large fixture's attach is paged), so it can never say all of a 100k-row chat is there. `window_at_latest`:
  // the held window holds the log's newest prompt row, so the client is on this whole log, at its end.
  const log = mock.loadSessionLog(session);
  const windowAtLatest =
    log.last_prompt_seq !== null && (host.rowIds?.() ?? []).includes(`user-${log.last_prompt_seq}`);
  // Prompts waiting in its queue once it is open, as sent while a turn ran.
  if (options.queued) mock.seedQueue(session, Math.max(0, Math.floor(options.queued)));
  return {
    session,
    turns,
    logical_rows: turns * 3,
    model_rows: log.rows,
    model_records: log.records,
    // This readiness bit is about the model log, never about the mounted row window.
    model_ready: modelReady(log, turns),
    window_at_latest: windowAtLatest,
    rows,
    seed_ms: round2(seeded - started),
    first_content_ms: firstContent === undefined ? null : round2(firstContent),
    first_content_at_latest: firstAtLatest ?? null,
    shifts_after_first_content: shifts,
    open_ms: round2(performance.now() - seeded),
    seed_deadline_ms: deadlineMs,
    seed_ready: still >= 20 && rows > 0,
    seed_timed_out: still < 20 && performance.now() >= deadline,
  };
}

/// The transcript rows in view, by id and place (a key that changes when any of them moves), and
/// whether the view is at its latest message; undefined while no row with text is in view.
function inView(): { key: string; atLatest: boolean } | undefined {
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
  if (!scroller) return undefined;
  if (Number(getComputedStyle(scroller).opacity) === 0) return undefined;
  const box = scroller.getBoundingClientRect();
  const rowNodes = scroller.querySelectorAll<HTMLElement>(".acpmux-row");
  let key = "";
  for (let i = 0; i < rowNodes.length; i += 1) {
    const row = rowNodes[i]!;
    const rect = row.getBoundingClientRect();
    if (rect.bottom <= box.top || rect.top >= box.bottom || rect.width <= 0) continue;
    if ((row.textContent ?? "").trim() === "") continue;
    const token = `${row.dataset.rowId ?? row.id}@${Math.round(rect.top - box.top)}`;
    key = key ? `${key},${token}` : token;
  }
  if (!key) return undefined;
  return { key, atLatest: scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop <= 2 };
}

function countAbove(sorted: readonly number[], threshold: number): number {
  let count = 0;
  for (let i = sorted.length - 1; i >= 0; i -= 1) {
    if (sorted[i]! > threshold) count += 1;
    else break;
  }
  return count;
}

function frameDeltas(timestamps: readonly number[]): number[] {
  const deltas: number[] = [];
  for (let i = 1; i < timestamps.length; i += 1) {
    deltas.push(timestamps[i]! - timestamps[i - 1]!);
  }
  return deltas;
}

export async function loadRun(
  host: { sessionId(): string | undefined; rowCount(): number },
  options: LoadRunOptions = {},
): Promise<Record<string, unknown>> {
  const mock = MockAcpmuxSocket.live;
  const session = host.sessionId();
  if (!mock || !session) return { error: "no load session (run load_seed first)" };
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
  if (!scroller) return { error: "no transcript" };
  acpmuxPerf.enable();
  const seconds = Math.max(1, options.seconds ?? 8);
  const speed = Math.max(0, options.scroll_speed ?? 3000);
  const depth = Math.max(0.5, options.scroll_depth ?? 40);
  const requested = userScrollIntent(scroller).request();
  scroller.scrollTop = scroller.scrollHeight;
  const warmup: number[] = [];
  for (let index = 0; index < 30; index += 1) warmup.push(await frame());
  // A page still busy from the seed stretches the warmup frames; no display here is slower than 60 Hz.
  const nominal = Math.min(1000 / 60, Math.max(1, median(frameDeltas(warmup))));
  acpmuxPerf.resetFrames();
  acpmuxPerf.resetRenders();
  const streamStarted = performance.timeOrigin + performance.now();
  const streaming = mock.streamLoadTurn(session, {
    seconds,
    chunkChars: Math.max(1, Math.floor(options.chunk_chars ?? 32)),
    chunkMs: Math.max(1, options.chunk_ms ?? 4),
    toolEvery: Math.max(0, Math.floor(options.tool_every ?? 60)),
    prefixWords: options.reply_words,
    prefixSettleMs: options.reply_settle_ms,
    kind: options.stream_kind,
  });
  let streamDone = false;
  let streamFinished: number | undefined;
  void streaming.then(() => {
    streamFinished = performance.timeOrigin + performance.now();
    streamDone = true;
    // A trace's mark for where the stream ended (test/chat-render-pipeline-budgets.test.ts splits stream from settle).
    performance.mark("acpmux-load-stream-end");
  });
  const timestamps: number[] = [];
  const work: number[] = [];
  const late: number[] = [];
  let blank = 0;
  let liveLineHidden = 0;
  // The scroll: up from the bottom at `speed` until `depth` viewports above it, then back down to
  // the bottom, again and again, while the reply streams in below.
  const span = depth * scroller.clientHeight;
  let offset = 0;
  let direction = speed > 0 ? 1 : 0;
  let previous: number | undefined;
  let tail = 0;
  while (tail < 30) {
    const now = await frame();
    const begin = performance.now();
    timestamps.push(now);
    if (previous !== undefined && direction !== 0) {
      offset += (direction * speed * (now - previous)) / 1000;
      if (offset >= span) {
        offset = span;
        direction = -1;
      } else if (offset <= 0) {
        offset = 0;
        direction = 1;
      }
    }
    previous = now;
    if (!streamDone && requested()) scroller.scrollTop = scroller.scrollHeight - scroller.clientHeight - offset;
    // The live line under a reply whose text streams stays shown, reading "Writing" (Thinking.tsx
    // `quietKey`): it never leaves and comes back mid-turn.
    if (!streamDone && document.querySelector(".cv-worked--live.is-quiet")) liveLineHidden += 1;
    const blankNow = isBlank(acpmuxPerf.mounted, scroller.scrollTop, scroller.clientHeight, scroller.scrollHeight);
    if (blankNow) blank += 1;
    acpmuxPerf.markFrame(now, blankNow);
    late.push(begin - now);
    work.push((await afterRender()) - now);
    if (streamDone) tail += 1;
  }
  const streamed = await streaming;
  // Renders per component over the run (`acpmuxPerf.render`): the pane root, the composer and
  // each row by id (`row:<id>`), so a caller can tell what a streamed chunk re-rendered.
  const renders = Object.fromEntries(acpmuxPerf.renders);
  const sorted = [...work].sort((a, b) => a - b);
  const stats = acpmuxPerf.stats(false) as Record<string, unknown>;
  // The longest frames, in order, with what they spent where.
  const samples = acpmuxPerf.stats(true).samples as Record<string, unknown>[];
  const longest = work
    .map((ms, index) => ({ index, work_ms: round2(ms), ...samples[index - 1] }))
    .sort((a, b) => b.work_ms - a.work_ms)
    .slice(0, 12);
  return {
    rows: host.rowCount(),
    ...streamed,
    stream_started_epoch_ms: streamStarted,
    stream_finished_epoch_ms: streamFinished,
    seconds,
    scroll_speed: speed,
    display: frameStats(timestamps, nominal),
    work_ms: {
      p50: round2(percentile(sorted, 0.5)),
      p95: round2(percentile(sorted, 0.95)),
      p99: round2(percentile(sorted, 0.99)),
      max: round2(sorted.at(-1) ?? 0),
    },
    late_start_ms: {
      p95: round2(
        percentile(
          [...late].sort((a, b) => a - b),
          0.95,
        ),
      ),
    },
    over_120hz_budget: countAbove(sorted, BUDGET_120),
    over_60hz_budget: countAbove(sorted, 1000 / 60),
    frames: work.length,
    blank_frames: blank,
    live_line_hidden_frames: liveLineHidden,
    layout_ms: stats.layout,
    react_ms: stats.react,
    other_ms: stats.other,
    spans: stats.spans,
    renders,
    longest,
  };
}

export type LoadStreamStartOptions = { seconds?: number; chunk_chars?: number; chunk_ms?: number; tool_every?: number };

let loadStreaming: Promise<Record<string, unknown>> | undefined;

/// Starts a reply streaming into the open load session and returns at once: the caller scrolls (the round-trip
/// bench's STREAM=1 wheels up and back down while it runs), unlike `loadRun`, which pins and drives the scroll.
export function startLoadStream(
  session: string | undefined,
  options: LoadStreamStartOptions = {},
): Record<string, unknown> {
  const mock = MockAcpmuxSocket.live;
  if (!mock || !session) return { error: "no load session (run load_seed first)" };
  let deltas = 0;
  // The bench reads deltas sent so far to divide a still window's renders by (renders per streamed token).
  (window as unknown as { __cmuxStreamDeltas?: () => number }).__cmuxStreamDeltas = () => deltas;
  loadStreaming = mock
    .streamLoadTurn(session, {
      seconds: Math.max(0.5, options.seconds ?? 20),
      chunkChars: Math.max(1, Math.floor(options.chunk_chars ?? 24)),
      chunkMs: Math.max(1, options.chunk_ms ?? 16),
      toolEvery: Math.max(0, Math.floor(options.tool_every ?? 0)),
      progress: (counts) => {
        deltas = counts.deltas;
      },
    })
    .then((counts) => ({ ...counts }));
  return { started: true };
}

export function loadStreamDone(): Promise<Record<string, unknown>> {
  return loadStreaming ?? Promise.resolve({ error: "no stream started" });
}

export type LoadToolsOptions = {
  /// Tool calls to add, and milliseconds between a call and its result (and its result and the next call).
  count?: number;
  gap_ms?: number;
  /// Leave the turn running after them (the next `loadTools` adds to it); false ends it.
  keep_open?: boolean;
  /// The turn's closing answer, marked the final one, so the rows only a concluded turn draws take
  /// part (a tagged ask card, a walkthrough). Empty: the turn ends on its calls, as before.
  reply?: string;
};

/// `debug.agent_pane load_tools`: short tool calls arrive in the open chat's running turn, each its
/// call and then its result, with no text between them, as a busy coordinator's do. Each call adds one
/// row; whatever else renders is waste (render-counts.bench.ts `tool`).
export async function loadTools(
  host: { sessionId(): string | undefined; rowCount(): number },
  options: LoadToolsOptions = {},
): Promise<Record<string, unknown>> {
  const mock = MockAcpmuxSocket.live;
  const session = host.sessionId();
  if (!mock || !session) return { error: "no load session (run load_seed first)" };
  const before = host.rowCount();
  const added = await mock.addLoadTools(session, {
    count: Math.max(0, Math.floor(options.count ?? 10)),
    gapMs: Math.max(0, options.gap_ms ?? 60),
    keepOpen: options.keep_open ?? false,
    ...(options.reply ? { reply: options.reply } : {}),
  });
  return { ...added, rows_before: before };
}

export type LoadTickOptions = {
  seconds?: number;
  /// Milliseconds between the running command's output updates.
  tick_ms?: number;
  /// Milliseconds between changes to another chat in the list (0: none).
  sidebar_ms?: number;
  /// Scroll speed in points per second, and how far up it goes before it turns back, in viewports.
  scroll_speed?: number;
  scroll_depth?: number;
  /// What scrolls: the transcript (`chat`, the default) or Session Info's own body (`session-info`).
  scroll_target?: "chat" | "session-info";
  /// Text each output line ends with (` see #12`: a `#N` the pane reads out of the output, so each
  /// update draws through the pane, liveToolOutput.ts).
  line_suffix?: string;
  /// Shells the turn sends to the background at its start (mock.ts `tickLoadTurn`), so the composer's
  /// hat shows them with their time ticking each second for the whole run.
  background_commands?: number;
  /// Parts that must hold still while it runs, by name: a selector each (the composer's form, the
  /// hat). Each frame of the still window reads every part's box and node: how far its box moved or
  /// resized, and how many different nodes it was (a remount draws a new one). The window opens
  /// `still_settle_ms` after every part first shows (the turn's start, which may move them, is over) and
  /// closes a quarter second before the turn ends; the renders and page-clock ticks inside it are
  /// reported on their own (`still`).
  still?: Record<string, string>;
  still_settle_ms?: number;
};

/// The Session Info parts counted while `loadTick` runs (SessionInfo.tsx `useCountedRender`): its
/// presence (placement and lists), its panel frame and its memoized sections.
const SESSION_INFO_PARTS = ["presence", "panel", "sections"] as const;

/// `debug.agent_pane load_tick`: the reader scrolls up into the history and back while one tool call
/// runs (its output and the live line tick) and another chat in the list changes, with no reply text.
/// A history row's content never changes over the run, so each of its renders past its mount is
/// waste, and a remount (unmounted and mounted in one commit) redraws it from nothing: what the
/// reader sees as a flicker. Reports both per second, with the busiest history rows.
///
/// With Session Info shown it counts the panel's committed renders and its DOM mutations over the
/// run too: a scroll changes nothing the panel shows, so a frame that draws it again is waste.
/// `tick_ms: 0` runs no tool call and changes no chat (the scroll alone, for `seconds`), and
/// `scroll_target: "session-info"` scrolls the panel's body instead of the transcript.
export async function loadTick(
  host: { sessionId(): string | undefined; rowIds(): string[] },
  options: LoadTickOptions = {},
): Promise<Record<string, unknown>> {
  const mock = MockAcpmuxSocket.live;
  const session = host.sessionId();
  if (!mock || !session) return { error: "no load session (run load_seed first)" };
  const transcript = document.querySelector<HTMLElement>(".acpmux-scroll");
  if (!transcript) return { error: "no transcript" };
  const panel = document.querySelector<HTMLElement>("aside.acpmux-session-info");
  const panelTarget = options.scroll_target === "session-info";
  const scroller = panelTarget ? panel?.querySelector<HTMLElement>(".acpmux-session-info__body") : transcript;
  if (!scroller) return { error: "no Session Info body to scroll" };
  if (panelTarget && scroller.scrollHeight <= scroller.clientHeight)
    return { error: "Session Info's body does not scroll (open more sections)" };
  acpmuxPerf.enable();
  const seconds = Math.max(1, options.seconds ?? 6);
  const speed = Math.max(0, options.scroll_speed ?? 2400);
  const depth = Math.max(0.5, options.scroll_depth ?? 12);
  const initial = new Set(host.rowIds());
  const requested = panelTarget ? () => true : userScrollIntent(scroller).request();
  scroller.scrollTop = scroller.scrollHeight;
  for (let index = 0; index < 30; index += 1) await frame();
  acpmuxPerf.resetRenders();
  // DOM changes in the panel over the run, and how many of them were the scroll mark (scrollers.ts
  // `data-cmux-scrolling`), which a scroll of the panel's own body sets.
  let mutations = 0;
  let scrollMarks = 0;
  const watch = new MutationObserver((records) => {
    mutations += records.length;
    for (const record of records) if (record.attributeName === "data-cmux-scrolling") scrollMarks += 1;
  });
  if (panel) watch.observe(panel, { subtree: true, childList: true, attributes: true, characterData: true });
  const started = performance.now();
  const tickMs = options.tick_ms ?? 100;
  const ticking =
    tickMs > 0
      ? mock.tickLoadTurn(session, {
          seconds,
          tickMs: Math.max(16, tickMs),
          sidebarMs: Math.max(0, options.sidebar_ms ?? 250),
          lineSuffix: options.line_suffix ?? "",
          backgroundCommands: Math.max(0, Math.floor(options.background_commands ?? 0)),
        })
      : new Promise<{ ticks: number; sidebar: number }>((resolve) =>
          setTimeout(() => resolve({ ticks: 0, sidebar: 0 }), seconds * 1000),
        );
  let done = false;
  void ticking.then(() => (done = true));
  // The panel's body scrolls its whole height and back; the transcript `depth` viewports.
  const span = panelTarget ? scroller.scrollHeight - scroller.clientHeight : depth * scroller.clientHeight;
  let offset = 0;
  let direction = speed > 0 ? 1 : 0;
  let previous: number | undefined;
  let frames = 0;
  const still = options.still
    ? stillWatch(options.still, started, seconds, options.still_settle_ms ?? 1500)
    : undefined;
  while (!done) {
    const now = await frame();
    frames += 1;
    still?.frame();
    if (previous !== undefined && direction !== 0) {
      offset += (direction * speed * (now - previous)) / 1000;
      if (offset >= span) {
        offset = span;
        direction = -1;
      } else if (offset <= 0) {
        offset = 0;
        direction = 1;
      }
    }
    previous = now;
    if (requested()) scroller.scrollTop = scroller.scrollHeight - scroller.clientHeight - offset;
  }
  const elapsed = (performance.now() - started) / 1000;
  const ticked = await ticking;
  const stillReport = still?.report();
  for (const record of watch.takeRecords()) {
    mutations += 1;
    if (record.attributeName === "data-cmux-scrolling") scrollMarks += 1;
  }
  watch.disconnect();
  const sessionInfo = panel
    ? {
        ...Object.fromEntries(
          SESSION_INFO_PARTS.map((part) => [part, acpmuxPerf.renders.get(`session-info:${part}`) ?? 0]),
        ),
        mutations,
        scroll_marks: scrollMarks,
      }
    : undefined;
  const count = (prefix: string, only?: Set<string>) => {
    let total = 0;
    const byRow = new Map<string, number>();
    for (const [name, value] of acpmuxPerf.renders) {
      if (!name.startsWith(prefix)) continue;
      const id = name.slice(prefix.length);
      if (only && !only.has(id)) continue;
      total += value;
      byRow.set(id, value);
    }
    return { total, byRow };
  };
  // The history is every row up to the last one shown before the run, in the order at its end: the
  // rows it started with and any older page the scroll loaded; the rest is the running turn.
  const ids = host.rowIds();
  let last = -1;
  for (let i = ids.length - 1; i >= 0; i -= 1) {
    if (initial.has(ids[i]!)) {
      last = i;
      break;
    }
  }
  const history = new Set<string>();
  for (let i = 0; i <= last; i += 1) history.add(ids[i]!);
  const frameRenders = count("frame:", history);
  const contents = count("content:", history);
  const mounts = count("mount:", history);
  const remounts = count("remount:");
  const past = (renders: { byRow: Map<string, number> }) => {
    const out: [string, number][] = [];
    let total = 0;
    for (const [id, value] of renders.byRow) {
      const diff = Math.max(0, value - (mounts.byRow.get(id) ?? 0));
      out.push([id, diff]);
      total += diff;
    }
    return { rows: out, total };
  };
  const frameRedraws = past(frameRenders);
  const contentRedraws = past(contents);
  const perSecond = (value: number) => round2(value / elapsed);
  return {
    ...ticked,
    // Renders per component over the run (`acpmuxPerf.render`), as `loadRun` reports them.
    renders: Object.fromEntries(acpmuxPerf.renders),
    seconds: round2(elapsed),
    frames,
    scroll_target: panelTarget ? "session-info" : "chat",
    still: stillReport,
    scrolled_px: Math.round(span),
    session_info: sessionInfo,
    history_rows: history.size,
    history_mounts: mounts.total,
    history_mounts_per_s: perSecond(mounts.total),
    // A frame drawn again (its place, focus or flags) past its mount, and its content drawn again.
    frame_rerenders: frameRedraws.total,
    frame_rerenders_per_s: perSecond(frameRedraws.total),
    content_rerenders: contentRedraws.total,
    content_rerenders_per_s: perSecond(contentRedraws.total),
    remounts: remounts.total,
    remounted: [...remounts.byRow.keys()],
    busiest: contentRedraws.rows
      .filter(([, value]) => value > 0)
      .sort((a, b) => b[1] - a[1])
      .slice(0, 8),
  };
}

/// The still window of `loadTick` (`still`): each frame, every named part's box against its box when
/// the window opened, and the nodes it was drawn as; the renders (`acpmuxPerf.render`) and page-clock
/// seconds (pageClock.ts `subscribePageSecond`, what a ticking time draws on) inside the window.
export function stillWatch(parts: Record<string, string>, started: number, seconds: number, settleMs: number) {
  const closeAt = started + seconds * 1000 - 250;
  // `text`: a text node's characters changed (the ticking time itself); `structure`: nodes added,
  // removed or re-attributed, which a time that ticks in its own text node never does.
  type Part = {
    first?: DOMRect;
    nodes: Set<Element>;
    moved: number;
    missing: number;
    text: number;
    structure: number;
    /// What changed most, by element and attribute (or `children`): where a change came from.
    where: Map<string, number>;
    watch?: MutationObserver;
  };
  const entries: { name: string; selector: string; part: Part }[] = [];
  for (const name in parts) {
    entries.push({
      name,
      selector: parts[name]!,
      part: { nodes: new Set(), moved: 0, missing: 0, text: 0, structure: 0, where: new Map() },
    });
  }
  const currentNodes: (Element | null)[] = [];
  const tally = (part: Part, records: MutationRecord[]) => {
    for (let i = 0; i < records.length; i += 1) {
      const record = records[i]!;
      if (record.type === "characterData") part.text += 1;
      else part.structure += 1;
      const element = record.target instanceof Element ? record.target : record.target.parentElement;
      const name = `${element?.tagName.toLowerCase() ?? "?"}.${element?.classList[0] ?? ""} ${record.attributeName ?? record.type}`;
      part.where.set(name, (part.where.get(name) ?? 0) + 1);
    }
  };
  let shownAt: number | undefined;
  let openedAt: number | undefined;
  let closedAt: number | undefined;
  let rendersAtOpen = new Map<string, number>();
  let rendersAtClose = new Map<string, number>();
  let clockTicks = 0;
  let stopClock: (() => void) | undefined;
  let frames = 0;
  const close = (at: number) => {
    if (openedAt === undefined || closedAt !== undefined) return;
    closedAt = at;
    rendersAtClose = new Map(acpmuxPerf.renders);
    stopClock?.();
    for (let i = 0; i < entries.length; i += 1) {
      const part = entries[i]!.part;
      if (part.watch) tally(part, part.watch.takeRecords());
      part.watch?.disconnect();
    }
  };
  return {
    frame() {
      const at = performance.now();
      if (closedAt !== undefined) return;
      if (at >= closeAt) return close(at);
      let allPresent = true;
      for (let i = 0; i < entries.length; i += 1) {
        const node = document.querySelector(entries[i]!.selector);
        currentNodes[i] = node;
        if (!node) allPresent = false;
      }
      if (openedAt === undefined) {
        if (!allPresent) return;
        shownAt ??= at;
        if (at - shownAt < settleMs) return;
        openedAt = at;
        rendersAtOpen = new Map(acpmuxPerf.renders);
        let armed = false;
        // A subscriber is called at once with the clock's last sample: that is not a tick.
        stopClock = subscribePageSecond(() => {
          if (armed) clockTicks += 1;
        });
        armed = true;
      }
      frames += 1;
      for (let i = 0; i < entries.length; i += 1) {
        const part = entries[i]!.part;
        const node = currentNodes[i];
        if (!node) {
          part.missing += 1;
          continue;
        }
        if (!part.watch) {
          const watch = new MutationObserver((records) => tally(part, records));
          watch.observe(node, {
            subtree: true,
            childList: true,
            attributes: true,
            characterData: true,
          });
          part.watch = watch;
        }
        part.nodes.add(node);
        const box = node.getBoundingClientRect();
        part.first ??= box;
        part.moved = Math.max(
          part.moved,
          Math.abs(box.x - part.first.x),
          Math.abs(box.y - part.first.y),
          Math.abs(box.width - part.first.width),
          Math.abs(box.height - part.first.height),
        );
      }
    },
    report() {
      close(performance.now());
      if (openedAt === undefined || closedAt === undefined) return { error: "the parts never all showed" };
      const renders: Record<string, number> = {};
      for (const [name, value] of rendersAtClose) {
        const count = value - (rendersAtOpen.get(name) ?? 0);
        if (count > 0) renders[name] = count;
      }
      const partReport: Record<string, unknown> = {};
      for (let i = 0; i < entries.length; i += 1) {
        const { name, part } = entries[i]!;
        const busiest = [...part.where].sort((a, b) => b[1] - a[1]);
        if (busiest.length > 6) busiest.length = 6;
        partReport[name] = {
          moved_px: round2(part.moved),
          nodes: part.nodes.size,
          missing_frames: part.missing,
          text_mutations: part.text,
          structure_mutations: part.structure,
          busiest,
        };
      }
      return {
        window_s: round2((closedAt - openedAt) / 1000),
        frames,
        clock_ticks: clockTicks,
        renders,
        parts: partReport,
      };
    },
  };
}

export type SessionChurnOptions = {
  seconds?: number;
  /// Sessions changed per second, spread over the listed sessions (the app's `sessions_changed_per_min` / 60).
  changes_per_second?: number;
};

/// Changes one field of one listed session at a steady rate, each told as the daemon tells it (one
/// `session_changed` with that session's summary), for `seconds`; resolves with how many it sent. The
/// fields rotate through a status flip, unread, a rename and a cost, as the daemon's changes do.
export async function sessionChurn(options: SessionChurnOptions = {}): Promise<Record<string, unknown>> {
  const mock = MockAcpmuxSocket.live;
  if (!mock) return { error: "the pane is not on the mock daemon (run the app with --showcase)" };
  const rate = Math.max(0, options.changes_per_second ?? 1);
  if (rate === 0) return { changes: 0 };
  const size = Math.max(1, Number((globalThis as { cmuxAcpmuxMockListSize?: number }).cmuxAcpmuxMockListSize ?? 1));
  const until = performance.now() + (options.seconds ?? 10) * 1000;
  const started = performance.now();
  let sent = 0;
  while (performance.now() < until) {
    const index = ((sent * 7919) % 10007) % size;
    const round = sent;
    mock.changeSession(`listed-${index}`, (current) => {
      switch (round % 4) {
        case 0:
          return { status: current.status === "running" ? "idle" : "running" };
        case 1:
          return { unread: !current.unread };
        case 2:
          // l10n-allow: load-test chat titles, a developer harness
          return { title: `Renamed chat ${index} (${round})` };
        default:
          return { usageStats: { costUsd24h: 1 + round / 100, tokens24h: 1000 + round, updatedAt: Date.now() } };
      }
    });
    sent += 1;
    const next = started + (sent / rate) * 1000;
    await new Promise((resolve) => setTimeout(resolve, Math.max(0, next - performance.now())));
  }
  return { changes: sent, seconds: round2((performance.now() - started) / 1000) };
}
