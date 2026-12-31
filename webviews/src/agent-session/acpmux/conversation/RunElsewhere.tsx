// "Run on a bigger machine" (runElsewhereModel.ts): a chip at the edge of a shell row that has run
// for 20 s, and under the row either the panel that shows exactly what would go (the commit, each
// changed file, the secret-looking files left out, the untracked files that stay) and where, or
// the run itself, its output streaming from the other machine. The chip sits in the row's trailing
// column, where a running row has no mark, so its arrival moves nothing; the panel and the run open
// below the row as a disclosure does.
import type { KeyboardEvent, MouseEvent } from "react";
import { useContext, useEffect, useLayoutEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import {
  RunElsewhereContext,
  appendOutput,
  chipDueAt,
  decodeChunk,
  nextReadDelay,
  useHostRelays,
  useRun,
  type RunElsewhere as Runs,
  type RunState,
} from "./runElsewhereModel";
import { WithFacts } from "../chips/FactsHoverCard";
import { afterPlan, afterPlanError } from "./runElsewherePlan";

const CHIP_ICON = rowIconSize(12);
/** The untracked paths the panel names; the rest are counted. */
const UNTRACKED_SHOWN = 6;
/** Failed output reads in a row before the run reads as ended. */
const READ_FAILURES = 5;
let lastMachine: string | undefined;

/** Whether `due` has passed, re-rendering once when it does (one timer, paused while hidden, gone on unmount). */
function usePast(due: number | undefined, now: () => number = Date.now): boolean {
  const initialPast = due !== undefined && now() >= due;
  const [past, setPast] = useState(initialPast);
  const [prevDue, setPrevDue] = useState(due);
  if (prevDue !== due) {
    setPrevDue(due);
    if (past !== initialPast) setPast(initialPast);
  }
  useEffect(() => {
    if (due === undefined) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let stopVis = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      done = true;
      clear();
      stopVis();
      setPast(true);
    };
    const arm = () => {
      if (done || timer !== undefined || isPageHidden()) return;
      const left = due - now();
      if (left <= 0) {
        fire();
        return;
      }
      timer = setTimeout(() => {
        timer = undefined;
        fire();
      }, left);
    };
    stopVis = onPageVisibilityChange((hidden) => {
      if (done) return;
      if (hidden) clear();
      else arm();
    });
    arm();
    return () => {
      done = true;
      clear();
      stopVis();
    };
  }, [due, now]);
  return due !== undefined && (past || now() >= due);
}

/** acpmux's answer to whether row `toolCallId` gets the chip at once (`offerNow`), asked once per
 * row while it may show; false until it answers, and when the ask fails (the usual delay holds). */
function useOfferNow(runs: Runs | undefined, toolCallId: string, command: string | undefined, may: boolean) {
  const [offer, setOffer] = useState(() => runs?.store.offerNow(toolCallId) ?? false);
  useEffect(() => {
    if (!runs?.client.offerNow || !may || !command?.trim()) return;
    const known = runs.store.offerNow(toolCallId);
    if (known !== undefined) {
      setOffer(known);
      return;
    }
    let live = true;
    runs.client.offerNow(command).then(
      (answer) => {
        runs.store.setOfferNow(toolCallId, answer);
        if (live) setOffer(answer);
      },
      () => runs.store.setOfferNow(toolCallId, false),
    );
    return () => {
      live = false;
    };
  }, [runs, toolCallId, command, may]);
  return offer;
}

/** Opens the panel: reads what would go, then shows it. */
function openPanel(runs: Runs, toolCallId: string, command: string) {
  if (runs.store.get(toolCallId)?.phase === "loading") return;
  const loadingState: RunState = { phase: "loading" };
  runs.store.set(toolCallId, loadingState);
  runs.client.plan(command).then(
    (plan) => {
      if (runs.store.get(toolCallId) !== loadingState) return;
      runs.store.set(toolCallId, afterPlan(plan, lastMachine));
    },
    (error: unknown) => {
      if (runs.store.get(toolCallId) !== loadingState) return;
      runs.store.set(toolCallId, afterPlanError(runs, error));
    },
  );
}

/** The chip, on a foreground shell row running from 20 s on, while no run of it is open and the
 * pane's host relays the run's requests. */
export function RunElsewhereChip({
  toolCallId,
  kind,
  command,
  startedAt,
  running,
  background,
  now,
}: {
  toolCallId: string;
  kind?: string;
  command?: string;
  startedAt?: number;
  running: boolean;
  /** The command went to the background (`inBackground`): it never gets the chip. */
  background?: boolean;
  now?: () => number;
}) {
  const t = useT();
  const runs = useContext(RunElsewhereContext);
  const run = useRun(runs, toolCallId);
  const relays = useHostRelays(runs);
  const may = relays && running && !background && kind === "execute";
  const offerNow = useOfferNow(runs, toolCallId, command, may);
  const due = runs && relays ? chipDueAt({ kind, command, startedAt, running, background, offerNow }) : undefined;
  const past = usePast(due, now);
  // A note that may pass (no machine yet, a lost connection) keeps the chip to ask again.
  const shown = run && !(run.phase === "note" && run.retry);
  if (!runs || !relays || !past || !command || shown) return null;
  const open = (event: MouseEvent | KeyboardEvent) => {
    // The chip sits in the row's toggle: it never opens or closes the row (as PreviewChip.tsx).
    event.preventDefault();
    event.stopPropagation();
    openPanel(runs, toolCallId, command);
  };
  return (
    // retry-prompt-ok: runs the command again on another machine, a command with side effects.
    <WithFacts facts={[{ value: t("runElsewhere.chipHint") }]}>
      {(facts) => (
        <span
          {...facts}
          className="cv-run-elsewhere-chip"
          // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a <button> may not sit in the row's <button>
          role="button"
          tabIndex={0}
          data-find-skip
          onClick={open}
          onKeyDown={(event) => {
            if (
              event.defaultPrevented ||
              event.nativeEvent.isComposing ||
              event.keyCode === 229 ||
              event.metaKey ||
              event.ctrlKey ||
              event.altKey ||
              event.shiftKey
            ) {
              return;
            }
            if (event.key === "Enter" || event.key === " ") open(event);
          }}
        >
          <Icon name="machine.remote" size={CHIP_ICON} row fit />
          <span className="cv-run-elsewhere-chip__label">{t("runElsewhere.chip")}</span>
        </span>
      )}
    </WithFacts>
  );
}

/** Under the row: a quiet line while the plan loads or when the command stays here, the panel
 * while choosing, else the run. Nothing while no run is open. */
export function RunElsewhereBelow({ toolCallId, command }: { toolCallId: string; command?: string }) {
  const t = useT();
  const runs = useContext(RunElsewhereContext);
  const run = useRun(runs, toolCallId);
  if (!runs || !run || !command) return null;
  if (run.phase === "loading") return <RunElsewhereLine text={t("runElsewhere.checking")} busy />;
  if (run.phase === "note") return <RunElsewhereLine text={run.text} />;
  if (run.phase === "choosing")
    return <RunElsewherePanel runs={runs} toolCallId={toolCallId} command={command} run={run} />;
  return <RunElsewhereStream runs={runs} toolCallId={toolCallId} run={run} />;
}

/** One quiet line under the row, starting under its words, cut to the width (as a failed call's
 * cause, ToolFailureCause.tsx): the plan loading, or why the command stays on this machine. It has
 * no control: the line is the answer, and the row goes on as it was. */
function RunElsewhereLine({ text, busy }: { text: string; busy?: boolean }) {
  return (
    <output className="cv-run-elsewhere-line" aria-busy={busy || undefined} data-find-skip>
      {text}
    </output>
  );
}

function RunElsewherePanel({
  runs,
  toolCallId,
  command,
  run,
}: {
  runs: Runs;
  toolCallId: string;
  command: string;
  run: Extract<RunState, { phase: "choosing" }>;
}) {
  const t = useT();
  const { plan, machine, send } = run;
  const tree = plan.tree;
  const startingRef = useRef(false);
  const update = (patch: Partial<typeof run>) => {
    if (run.starting || startingRef.current) return;
    runs.store.set(toolCallId, { ...run, ...patch });
  };
  const close = () => {
    startingRef.current = false;
    runs.store.set(toolCallId, undefined);
  };
  const start = () => {
    const live = runs.store.get(toolCallId);
    if (!machine || !tree || run.starting || startingRef.current || (live?.phase === "choosing" && live.starting)) {
      return;
    }
    startingRef.current = true;
    const nextChoosing: Extract<RunState, { phase: "choosing" }> = { ...run, starting: true, error: undefined };
    runs.store.set(toolCallId, nextChoosing);
    lastMachine = machine;
    runs.client.start(command, machine, tree.digest, send).then(
      (task) => {
        startingRef.current = false;
        if (runs.store.get(toolCallId) !== nextChoosing) return;
        runs.store.set(toolCallId, { phase: "running", machine, taskId: task.id, output: "" });
      },
      (error: unknown) => {
        startingRef.current = false;
        if (runs.store.get(toolCallId) !== nextChoosing) return;
        runs.store.set(toolCallId, {
          ...nextChoosing,
          starting: false,
          error: String((error as Error)?.message ?? error),
        });
      },
    );
  };
  const sendSet = send.length > 0 ? new Set(send) : undefined;
  const going = tree?.files.filter((f) => !f.secret || sendSet?.has(f.path)) ?? [];
  const secrets = tree?.files.filter((f) => f.secret) ?? [];
  const ready = plan.eligible && Boolean(machine) && Boolean(tree) && !run.starting;
  // The chip that opened the panel is gone, so the focus moves in: Return and Escape work at once.
  const formRef = useRef<HTMLFormElement>(null);
  useEffect(() => {
    const pick = (s: string) => formRef.current?.querySelector<HTMLElement>(s);
    const el = pick("input:checked:not(:disabled)") ?? pick(".cv-run-elsewhere__run:not(:disabled)");
    (el ?? pick("button:not(:disabled)"))?.focus({ preventScroll: true });
  }, []);
  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape closes the panel from any of its controls.
    <form
      ref={formRef}
      className="cv-run-elsewhere"
      aria-label={t("runElsewhere.title")}
      onSubmit={(event) => {
        event.preventDefault();
        if (ready) start();
      }}
      onKeyDown={(event) => {
        if (
          event.defaultPrevented ||
          event.nativeEvent.isComposing ||
          event.keyCode === 229 ||
          event.metaKey ||
          event.ctrlKey ||
          event.altKey ||
          event.shiftKey
        ) {
          return;
        }
        if (event.key === "Escape") {
          event.preventDefault();
          event.stopPropagation();
          close();
        }
      }}
    >
      <div className="cv-run-elsewhere__head">
        <span className="cv-run-elsewhere__title">{t("runElsewhere.title")}</span>
        {tree && (
          <WithFacts facts={[{ value: tree.origin, code: true }]}>
            {(facts) => (
              <span {...facts} className="cv-run-elsewhere__base">
                {t("runElsewhere.base", { commit: tree.base.slice(0, 9) })}
              </span>
            )}
          </WithFacts>
        )}
      </div>
      {plan.machines.length > 0 && (
        <div className="cv-run-elsewhere__machines" role="radiogroup" aria-label={t("runElsewhere.machine")}>
          {plan.machines.map((m) => (
            <label key={m.name} className="cv-run-elsewhere__machine" data-checked={m.name === machine || undefined}>
              <input
                type="radio"
                aria-label={m.name}
                name={`run-elsewhere-${toolCallId}`}
                value={m.name}
                checked={m.name === machine}
                disabled={!m.ok || Boolean(run.starting)}
                onChange={() => update({ machine: m.name })}
              />
              <Icon name="machine.remote" size={CHIP_ICON} row fit />
              <span>{m.name}</span>
              {/* Why it cannot run here, as text: a disabled choice gets no hover (Chief, 2026-11-21). */}
              {!m.ok && m.why && <span className="cv-run-elsewhere__why">{m.why}</span>}
            </label>
          ))}
        </div>
      )}
      {plan.eligible && tree && (
        <div className="cv-run-elsewhere__tree">
          <div className="cv-run-elsewhere__group">
            <span className="cv-run-elsewhere__label">{t("runElsewhere.sends")}</span>
            {going.length === 0 ? (
              <span className="cv-run-elsewhere__file is-quiet">{t("runElsewhere.noChanges")}</span>
            ) : (
              going.map((f) => (
                <span key={f.path} className="cv-run-elsewhere__file" data-status={f.status}>
                  <span className="cv-run-elsewhere__status">{f.status}</span>
                  {f.path}
                </span>
              ))
            )}
          </div>
          {secrets.length > 0 && (
            <div className="cv-run-elsewhere__group is-warn">
              <span className="cv-run-elsewhere__label">{t("runElsewhere.secrets")}</span>
              {secrets.map((f) => (
                <label key={f.path} className="cv-run-elsewhere__file">
                  <input
                    type="checkbox"
                    aria-label={f.path}
                    checked={sendSet?.has(f.path) ?? false}
                    disabled={Boolean(run.starting)}
                    onChange={(event) =>
                      update({
                        send: event.target.checked ? [...send, f.path] : send.filter((p) => p !== f.path),
                      })
                    }
                  />
                  {f.path}
                  <span className="cv-run-elsewhere__aside">{t("runElsewhere.sendAnyway")}</span>
                </label>
              ))}
            </div>
          )}
          {tree.untrackedTotal > 0 && (
            <div className="cv-run-elsewhere__group is-quiet">
              <span className="cv-run-elsewhere__label">{t("runElsewhere.untracked")}</span>
              {tree.untracked.slice(0, UNTRACKED_SHOWN).map((p) => (
                <span key={p} className="cv-run-elsewhere__file">
                  {p}
                </span>
              ))}
              {tree.untrackedTotal > UNTRACKED_SHOWN && (
                <span className="cv-run-elsewhere__file is-quiet">
                  {t("runElsewhere.more", { count: tree.untrackedTotal - UNTRACKED_SHOWN })}
                </span>
              )}
            </div>
          )}
        </div>
      )}
      {run.error && <p className="cv-run-elsewhere__error">{run.error}</p>}
      <div className="cv-run-elsewhere__actions">
        {/* The design system's buttons, as the chat's other cards (ui/Button.tsx): a ghost Cancel
            and the one solid action. Escape and Return work from anywhere in the panel (the form),
            so neither draws a keycap. */}
        <Button variant="ghost" size="sm" className="cv-run-elsewhere__cancel" onClick={close}>
          {t("runElsewhere.cancel")}
        </Button>
        {/* Shown only when it can act; a second press while it starts does nothing (`ready`). */}
        {plan.eligible && machine && tree && (
          <Button variant="solid" size="sm" type="submit" className="cv-run-elsewhere__run">
            {t("runElsewhere.run", { machine })}
          </Button>
        )}
      </div>
    </form>
  );
}

/** The run's row: where it runs, how it stands, and its output as it arrives. Reads the task's
 * output while it runs and stops reading when it ends or the row goes. */
function RunElsewhereStream({
  runs,
  toolCallId,
  run,
}: {
  runs: Runs;
  toolCallId: string;
  run: Extract<RunState, { phase: "running" | "ended" }>;
}) {
  const t = useT();
  const { taskId, machine } = run;
  const live = run.phase === "running";
  const outputRef = useRef<HTMLPreElement>(null);
  useEffect(() => {
    if (!live) return;
    let stopped = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    // A row shown again (the transcript is virtual) goes on where its reads stopped.
    const at = runs.store.get(toolCallId);
    let from = at?.phase === "running" ? (at.read ?? 0) : 0;
    let delay = 250;
    let failures = 0;
    const decoder = (at?.phase === "running" && at.decoder) || new TextDecoder();
    const read = () => {
      runs.client.output(taskId, from).then(
        (out) => {
          if (stopped) return;
          failures = 0;
          const text = decodeChunk(decoder, out.data);
          from = out.nextByte;
          const current = runs.store.get(toolCallId);
          if (current?.phase !== "running" || current.taskId !== taskId) return;
          // An ended task is read to its last byte first: one read returns at most 64 KiB.
          const ended = out.state !== "running" && (out.totalBytes === undefined ? !out.data : from >= out.totalBytes);
          runs.store.set(toolCallId, {
            ...current,
            phase: ended ? "ended" : "running",
            output: appendOutput(current.output, text + (ended ? decoder.decode() : "")),
            read: from,
            decoder,
            exitCode: out.exitCode,
            state: out.state,
          });
          if (ended) return;
          delay = nextReadDelay(delay, text.length > 0);
          timer = setTimeout(read, delay);
        },
        () => {
          if (stopped) return;
          // A task acpmux no longer has (a daemon restart, a purged chat) ends the reads.
          failures += 1;
          const current = runs.store.get(toolCallId);
          if (failures >= READ_FAILURES && current?.phase === "running" && current.taskId === taskId) {
            runs.store.set(toolCallId, { ...current, phase: "ended", state: "lost" });
            return;
          }
          delay = nextReadDelay(delay, false);
          timer = setTimeout(read, delay);
        },
      );
    };
    read();
    return () => {
      stopped = true;
      clearTimeout(timer);
    };
  }, [live, runs, taskId, toolCallId]);
  const followingRef = useRef(true);
  const pendingFollowRef = useRef(false);
  const hasOutput = Boolean(run.output);
  useEffect(() => {
    const node = outputRef.current;
    if (!hasOutput || !node) return;
    const doc = node.ownerDocument;
    const onScroll = () => {
      if (isPageHidden(doc)) return;
      followingRef.current = node.scrollHeight - node.scrollTop - node.clientHeight < 48;
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pendingFollowRef.current) return;
      pendingFollowRef.current = false;
      if (followingRef.current) node.scrollTop = node.scrollHeight;
    }, doc);
    node.addEventListener("scroll", onScroll, { passive: true });
    return () => {
      stopVisibility();
      node.removeEventListener("scroll", onScroll);
    };
  }, [hasOutput]);
  // Follow the end before paint while the reader is at it, deferring layout reads while hidden.
  useLayoutEffect(() => {
    const node = outputRef.current;
    if (!node) return;
    if (isPageHidden(node.ownerDocument)) {
      if (followingRef.current) pendingFollowRef.current = true;
      return;
    }
    pendingFollowRef.current = false;
    const nearEnd = node.scrollHeight - node.scrollTop - node.clientHeight < 48;
    followingRef.current = nearEnd;
    if (nearEnd) node.scrollTop = node.scrollHeight;
  }, [run.output]);
  const status = live
    ? t("runElsewhere.running", { machine })
    : run.state === "exited" && run.exitCode === 0
      ? t("runElsewhere.finished", { machine })
      : t("runElsewhere.ended", { machine, code: String(run.exitCode ?? run.state ?? "") });
  return (
    <div
      className="cv-run-elsewhere cv-run-elsewhere--run"
      data-state={live ? "running" : run.exitCode === 0 ? "ok" : "failed"}
    >
      <div className="cv-run-elsewhere__head">
        <Icon name="machine.remote" size={CHIP_ICON} row fit />
        <output className={`cv-run-elsewhere__title${live ? " is-live" : ""}`}>{status}</output>
        {live ? (
          <button
            type="button"
            className="cv-run-elsewhere__link"
            onClick={() => void runs.client.stop(taskId).catch(() => undefined)}
          >
            {t("runElsewhere.stop")}
          </button>
        ) : (
          <button
            type="button"
            className="cv-run-elsewhere__link"
            onClick={() => runs.store.set(toolCallId, undefined)}
          >
            {t("runElsewhere.dismiss")}
          </button>
        )}
      </div>
      {run.output && (
        // oxlint-disable-next-line jsx-a11y/no-noninteractive-tabindex -- focus the output's scroller to read it with the keys.
        <pre ref={outputRef} className="cv-run-elsewhere__output" tabIndex={0}>
          {run.output}
        </pre>
      )}
    </div>
  );
}
