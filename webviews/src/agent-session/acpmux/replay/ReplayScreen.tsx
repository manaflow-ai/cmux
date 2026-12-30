import { type KeyboardEvent, type ReactNode, type RefObject, useEffect, useRef, useState } from "react";
import { KeyboardScope } from "../../../ui/KeyboardScope";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import type { AcpmuxSnapshot } from "../model";
import {
  clockLabel,
  continueSeq,
  REPLAY_SPEEDS,
  replayTimeline,
  seqAt,
  toolMark,
  type ReplayTimeline,
} from "./timeline";
import "./replay.css";
import { rangeDrag } from "../../../ui/rangeRelease";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

function startReplayLoop(step: (deltaMs: number) => boolean): () => void {
  const doc = typeof document === "undefined" ? undefined : document;
  let last = performance.now();
  let frame: number | undefined;
  let stopped = false;
  let stopVisibility: (() => void) | undefined;
  const cancelFrame = () => {
    if (frame !== undefined) {
      cancelAnimationFrame(frame);
      frame = undefined;
    }
  };
  const stop = () => {
    if (stopped) return;
    stopped = true;
    cancelFrame();
    stopVisibility?.();
    stopVisibility = undefined;
  };
  const tick = (now: number) => {
    frame = undefined;
    if (stopped || isPageHidden(doc)) return;
    const delta = Math.max(0, now - last);
    last = now;
    if (!step(delta)) {
      stop();
      return;
    }
    if (!stopped && !isPageHidden(doc)) frame = requestAnimationFrame(tick);
  };
  const arm = () => {
    if (stopped || frame !== undefined || isPageHidden(doc)) return;
    last = performance.now();
    frame = requestAnimationFrame(tick);
  };
  if (doc && typeof doc.addEventListener === "function") {
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancelFrame();
      else arm();
    }, doc);
  }
  arm();
  return stop;
}

type Loaded = { client: AcpmuxDirectClient; timeline: ReplayTimeline };

/// How far the arrow keys move replay time.
const ARROW_STEP_MS = 5_000;

/// Shows replay time `time.current`: the transcript through that point, the scrubber's thumb,
/// (once a second) the clock, and the turn Continue from here would fork through.
function showAt(
  loaded: Loaded,
  time: RefObject<number>,
  scrub: RefObject<HTMLInputElement | null>,
  setSecond: (second: number) => void,
  setForkSeq: (seq: number | undefined) => void,
) {
  loaded.client.seekReplay(seqAt(loaded.timeline, time.current));
  if (scrub.current) scrub.current.value = String(Math.round(time.current));
  setSecond(Math.floor(time.current / 1000));
  setForkSeq(continueSeq(loaded.timeline, time.current));
}

/// A recorded chat played back read-only, as it happened (cx-osmw): its events fold into the
/// transcript on replay time (timeline.ts), with no composer and nothing sent to the agent.
/// Scrub with the bar, change speed, and jump between tool calls (also `[` and `]`). Continue from
/// here forks a live chat holding the conversation through the last turn finished at that point.
export function ReplayScreen({
  sessionId,
  title,
  load,
  onClose,
  onContinue,
  transcript,
}: {
  sessionId: string;
  title?: string;
  /** The session's recorded events (AcpmuxDirectClient.recordedEvents). */
  load: () => Promise<EventRecord[]>;
  onClose: () => void;
  /** Forks a live chat through the turn whose `turn_result` is `throughSeq`; absent when the chat
   * cannot be forked. */
  onContinue?: (throughSeq: number) => void;
  /** Draws the replayed snapshot; the pane shapes its rows into turns as the live chat does and
   * passes its transcript. */
  transcript: (snapshot: AcpmuxSnapshot) => ReactNode;
}) {
  const t = useT();
  const [loaded, setLoaded] = useState<Loaded | "loading" | "failed">("loading");
  const [snapshot, setSnapshot] = useState<AcpmuxSnapshot | undefined>();
  const [playing, setPlaying] = useState(true);
  const [speed, setSpeed] = useState<number>(1);
  // Replay time lives in a ref and the scrubber is uncontrolled: a frame moves both without a
  // render; the clock label re-renders once a second.
  const time = useRef(0);
  const scrub = useRef<HTMLInputElement>(null);
  const [second, setSecond] = useState(0);
  const [forkSeq, setForkSeq] = useState<number | undefined>();
  const [trackedSource, setTrackedSource] = useState(() => ({ sessionId, load }));
  if (trackedSource.sessionId !== sessionId || trackedSource.load !== load) {
    setTrackedSource({ sessionId, load });
    if (loaded !== "loading") setLoaded("loading");
  }

  useEffect(() => {
    let live = true;
    void load().then(
      (events) => {
        if (!live) return;
        const client = AcpmuxDirectClient.replay(sessionId, events, (next) => live && setSnapshot(next));
        time.current = 0;
        setLoaded({ client, timeline: replayTimeline(client.sessionEvents()) });
      },
      () => live && setLoaded("failed"),
    );
    return () => {
      live = false;
    };
  }, [sessionId, load]);

  const ready = typeof loaded === "object" ? loaded : undefined;
  useEffect(() => {
    if (!ready) return;
    showAt(ready, time, scrub, setSecond, setForkSeq);
    if (!playing) return;
    return startReplayLoop((delta) => {
      time.current = Math.min(time.current + delta * speed, ready.timeline.duration);
      showAt(ready, time, scrub, setSecond, setForkSeq);
      if (time.current >= ready.timeline.duration) {
        setPlaying(false);
        return false;
      }
      return true;
    });
  }, [ready, playing, speed]);

  const seek = (to: number) => {
    if (!ready) return;
    time.current = Math.min(Math.max(to, 0), ready.timeline.duration);
    showAt(ready, time, scrub, setSecond, setForkSeq);
  };
  const togglePlaying = () => {
    if (!ready) return;
    // Play at the end starts over.
    if (!playing && time.current >= ready.timeline.duration) seek(0);
    setPlaying(!playing);
  };
  const jump = (direction: "next" | "previous") => {
    const mark = ready && toolMark(ready.timeline, time.current, direction);
    if (mark) seek(mark.time);
  };
  const speeds: readonly number[] = REPLAY_SPEEDS;
  const nextSpeed = () => setSpeed(speeds[(speeds.indexOf(speed) + 1) % speeds.length]!);
  const onKeyDown = (event: KeyboardEvent) => {
    if (
      !ready ||
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey
    )
      return;
    if (event.shiftKey && (event.key === " " || event.key === "ArrowLeft" || event.key === "ArrowRight")) return;
    const target = event.target as HTMLElement;
    // A focused control keeps its own keys: Space and Enter press a button, arrows move the
    // scrubber, and a text field keeps every key.
    if (
      target.closest(
        'textarea, select, [contenteditable], input:not([type="range"]):not([type="button"]):not([type="checkbox"]):not([type="radio"])',
      )
    )
      return;
    if (target.closest("button") && (event.key === " " || event.key === "Enter")) return;
    if (target.closest("input") && event.key.startsWith("Arrow")) return;
    const action: Record<string, () => void> = {
      " ": togglePlaying,
      ArrowLeft: () => seek(time.current - ARROW_STEP_MS),
      ArrowRight: () => seek(time.current + ARROW_STEP_MS),
      "[": () => jump("previous"),
      "]": () => jump("next"),
    };
    const run = action[event.key];
    if (!run) return;
    event.preventDefault();
    run();
  };
  // The keys act anywhere in the replay; each also has a button. Focus starts on Play.
  const play = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    if (ready) play.current?.focus();
  }, [ready]);

  return (
    <KeyboardScope className="acpmux-replay" handleKeyDown={onKeyDown}>
      <header className="acpmux-replay-bar">
        <button type="button" className="acpmux-replay-button" aria-label={t("replay.back")} onClick={onClose}>
          <Icon name="nav.back" />
        </button>
        <span className="acpmux-replay-badge">{t("replay.badge")}</span>
        <span className="acpmux-replay-title">{title}</span>
        {ready && (
          <output className="acpmux-replay-clock">
            {clockLabel(second * 1000)} / {clockLabel(ready.timeline.duration)}
          </output>
        )}
      </header>
      {loaded === "loading" ? (
        <p className="acpmux-replay-note">{t("replay.loading")}</p>
      ) : loaded === "failed" ? (
        <p className="acpmux-replay-note" role="alert">
          {t("replay.failed")}
        </p>
      ) : loaded.timeline.steps.length === 0 ? (
        <p className="acpmux-replay-note">{t("replay.empty")}</p>
      ) : (
        <>
          {snapshot && transcript(snapshot)}
          <div className="acpmux-replay-controls">
            <button
              type="button"
              className="acpmux-replay-button"
              aria-label={t("replay.previousTool")}
              title={t("replay.previousTool")}
              onClick={() => jump("previous")}
            >
              <Icon name="media.previous" />
            </button>
            <button
              ref={play}
              type="button"
              className="acpmux-replay-button"
              aria-label={playing ? t("replay.pause") : t("replay.play")}
              onClick={togglePlaying}
            >
              <Icon name={playing ? "media.pause" : "media.play"} />
            </button>
            <button
              type="button"
              className="acpmux-replay-button"
              aria-label={t("replay.nextTool")}
              title={t("replay.nextTool")}
              onClick={() => jump("next")}
            >
              <Icon name="media.next" />
            </button>
            <div className="acpmux-replay-track">
              <input
                ref={scrub}
                type="range"
                // Ends a drag whose release the page never hears (rangeRelease.ts).
                {...rangeDrag()}
                className="acpmux-replay-scrub"
                min={0}
                max={Math.max(loaded.timeline.duration, 1)}
                step={10}
                defaultValue={0}
                aria-label={t("replay.position")}
                aria-valuetext={clockLabel(second * 1000)}
                onInput={(event) => seek(Number(event.currentTarget.value))}
              />
              {loaded.timeline.tools.map((mark) => (
                <span
                  key={mark.seq}
                  className="acpmux-replay-tick"
                  aria-hidden="true"
                  title={mark.label}
                  style={{ left: `${(mark.time / Math.max(loaded.timeline.duration, 1)) * 100}%` }}
                />
              ))}
            </div>
            <button type="button" className="acpmux-replay-speed" aria-label={t("replay.speed")} onClick={nextSpeed}>
              {speed}×
            </button>
            {onContinue && (
              <button
                type="button"
                className="acpmux-replay-continue"
                disabled={forkSeq === undefined}
                onClick={() => forkSeq !== undefined && onContinue(forkSeq)}
              >
                {t("replay.continue")}
              </button>
            )}
          </div>
        </>
      )}
    </KeyboardScope>
  );
}
