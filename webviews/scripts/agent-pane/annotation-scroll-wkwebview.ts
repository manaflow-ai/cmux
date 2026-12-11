// Leo, 2026-12-09: "this annotation thing is it possible to make it follow hte scroll a little more without
// regressing perf? would it be doable with swift?"
// Leo, 2026-12-10: "the post-highlight Add to chat thing it needs to also follow": ANNOTATION_SCROLL_TARGET=toolbar.
//
// A reply annotation's marker while the chat scrolls, in a real WKWebView (macOS only, no Playwright): the
// papercut chat (TURNS finished turns, a stand-in acpmux), driven by
// scripts/measure/annotation-scroll-wkwebview.swift with real trackpad gestures. Each run is idle and then
// with a turn's thinking streaming (the page busy as in a live chat).
//
//   swiftc -O scripts/measure/annotation-scroll-wkwebview.swift -o /tmp/annotation-scroll-wk && \
//   (cd webviews && bun scripts/agent-pane/annotation-scroll-wkwebview.ts /tmp/annotation-scroll-wk [FRAMES_DIR])
//
// Prints one `ANNOTATION_SCROLL_ROW` line per run: frames sampled, frame interval p50/p95/max and frames over
// 25 ms, the marker's drift from its words (px, |marker - reference dot| less its resting offset) p50/p95/max,
// and the marker's restyles (each a place set by script while scrolling).
import { papercutPane } from "../../test/support/papercutChat";

const driver = process.argv[2] ?? "/tmp/annotation-scroll-wk";
const framesRoot = process.argv[3] ?? "";
const runs = Number(process.env.ANNOTATION_SCROLL_RUNS ?? 3);
const turns = Number(process.env.ANNOTATION_SCROLL_TURNS ?? 120);
const label = process.env.ANNOTATION_SCROLL_LABEL ?? "run";
let failed = false;

const pct = (values: number[], p: number) => {
  if (!values.length) return Number.NaN;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))];
};
const r1 = (value: number) => Math.round(value * 10) / 10;

for (const stream of ["off", "on"])
  for (let run = 0; run < runs; run++) {
    const pane = await papercutPane(
      () => {
        throw new Error("no Playwright browser here");
      },
      { turns, running: false },
    );
    const thought = (text: string) => ({
      method: "session/update",
      params: {
        sessionId: "agent-1",
        update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text } },
      },
    });
    let thinking: ReturnType<typeof setInterval> | undefined;
    const argv = [driver, "--url", pane.address(), "--stream", stream, "--turns", String(turns)];
    // ANNOTATION_SCROLL_TARGET=toolbar: the selection's Add to chat toolbar in place of the marker.
    if (process.env.ANNOTATION_SCROLL_TARGET) argv.push("--target", process.env.ANNOTATION_SCROLL_TARGET);
    if (framesRoot && run === 0) argv.push("--frames", `${framesRoot}/${label}-stream-${stream}`);
    const child = Bun.spawn(argv, { stdout: "pipe", stderr: "inherit" });
    const decoder = new TextDecoder();
    let buffered = "";
    for await (const chunk of child.stdout) {
      buffered += decoder.decode(chunk);
      let newline: number;
      while ((newline = buffered.indexOf("\n")) >= 0) {
        const line = buffered.slice(0, newline);
        buffered = buffered.slice(newline + 1);
        if (line === "ANNOTATED" && stream === "on") {
          pane.record("turn_started", {});
          let thoughts = 0;
          thinking = setInterval(
            () =>
              pane.record("agent_thought_chunk", thought(`Reading the relay, step ${++thoughts}. `.repeat(4)), "in"),
            40,
          );
        }
        if (!line.startsWith("ANNOTATION_SCROLL ")) continue;
        const result = JSON.parse(line.slice("ANNOTATION_SCROLL ".length)) as {
          frames: [number, number, number | null, number | null, number | null, number | null][];
          restyles: number;
          snapshots: number;
        };
        const frames = result.frames.slice(1);
        const intervals = frames.map((frame) => frame[0]);
        const both = frames.filter((frame) => frame[2] !== null && frame[3] !== null);
        const offsets = both.map((frame) => (frame[2] as number) - (frame[3] as number));
        // At rest (after the gestures settle) the marker sits at its resting offset from the dot.
        const rest = offsets.length ? offsets[offsets.length - 1] : 0;
        const drift = offsets.map((offset) => Math.abs(offset - rest));
        const scrolled = frames.reduce(
          (sum, frame, index) => sum + (index ? Math.abs(frame[1] - frames[index - 1][1]) : 0),
          0,
        );
        if (process.env.ANNOTATION_SCROLL_RAW)
          await Bun.write(
            `${process.env.ANNOTATION_SCROLL_RAW}/${label}-${stream}-${run + 1}.json`,
            JSON.stringify(result),
          );
        console.log(
          `ANNOTATION_SCROLL_ROW label=${label} stream=${stream} run=${run + 1} frames=${frames.length} scrolledPx=${Math.round(scrolled)} ` +
            `frameMs.p50=${r1(pct(intervals, 50))} frameMs.p95=${r1(pct(intervals, 95))} frameMs.max=${r1(Math.max(...intervals))} ` +
            `over25ms=${intervals.filter((ms) => ms > 25).length} markerFrames=${both.length} ` +
            `driftPx.p50=${r1(pct(drift, 50))} driftPx.p95=${r1(pct(drift, 95))} driftPx.max=${r1(Math.max(0, ...drift))} ` +
            `restyles=${result.restyles} snapshots=${result.snapshots}`,
        );
      }
    }
    const code = await child.exited;
    clearInterval(thinking);
    await pane.close();
    if (code !== 0) {
      console.error(`annotation-scroll-wkwebview: driver exited ${code}`);
      failed = true;
    }
  }
process.exit(failed ? 1 : 0);
