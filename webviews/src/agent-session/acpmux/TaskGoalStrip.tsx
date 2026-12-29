import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { experimentArm } from "../../experiments/experiment";
import { Tooltip } from "../../ui/Tooltip";
import { Clock as ClockText } from "../../ui/Typography";
import type { TaskGoal } from "./goal";
import { usePaneLanguage, useT } from "./i18n";
import { Close, PauseCircle, Pencil, PlayTriangle } from "./conversation/icons";
import { HatChevron } from "./subagents/HatChevron";
import { formatDuration } from "./conversation/turns";
import { goalHatPlace } from "./goalHat.experiment";
import { cssTimeMs } from "./conversation/fold";
import { useNow } from "./subagents/subagentGroupModel";
import { motionAllowed } from "./subagents/trayMotionModel";
import "./TaskGoalStrip.css";
import { goalUpdatedText } from "./taskGoalStripModel";
/** The harness's goal stays visible between turns and after reopening the chat. */
export function TaskGoalStrip({
  goal,
  harness,
  command,
  now = Date.now,
}: {
  goal: TaskGoal;
  /** The session harness fills in provider metadata for legacy persisted goals. */
  harness?: string;
  command(action: GoalCommand, objective?: string): Promise<unknown>;
  /** The clock a loop's countdown and a goal's "Updated" read (tests pass a fixed one). */
  now?: () => number;
}) {
  // A Claude Code /loop's next wake-up (ScheduleWakeup, CronCreate) draws nothing here (Leo,
  // 2026-11-14, of its "Checking back in 19 min." chip: "what even is this? idk if we shuold have
  // this"). The goal still carries `nextRunAt` for a surface that wants it.
  if (goal.kind === "loop") return null;
  return <GoalStrip goal={goal} harness={harness} command={command} now={now} />;
}

/** What the goal row asks the chat for: Codex's own `/goal` subcommands, and `edit` (a new
 *  objective, which `/goal <text>` sets in place of the old one). */
export type GoalCommand = "pause" | "resume" | "delete" | "edit";

/** The chat's goal as a row of the composer hat (Leo, 2026-11-09, on a reference goal pill: "i
 *  wonder hwo we wanna have it with the composer hat"). Folded, it is one line: the state, the
 *  objective cut to the row, the elapsed time in tabular figures and its buttons. A pointer resting
 *  on a cut objective shows the whole goal in a hover card that covers nothing of the row's layout.
 *  A click on the line opens it in place: the objective's first line stays where it was while the
 *  rest of the text and the "Updated" line unfold under it, the card growing upward on one height
 *  transition that the next click turns around from wherever it is (no queue, no dropped click).
 *  Edit swaps the objective for a field of the same type, in the same place. */
async function runGoalCommand(
  command: (action: GoalCommand, objective?: string) => Promise<unknown>,
  action: GoalCommand,
  objective?: string,
): Promise<{ ok: true } | { ok: false; error: unknown }> {
  try {
    await command(action, objective);
    return { ok: true };
  } catch (error) {
    return { ok: false, error };
  }
}

function GoalStrip({
  goal,
  harness,
  command,
  now,
}: {
  goal: TaskGoal;
  harness?: string;
  command(action: GoalCommand, objective?: string): Promise<unknown>;
  now: () => number;
}) {
  const t = useT();
  const lang = usePaneLanguage();
  const [place] = useState(() => experimentArm(goalHatPlace));
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();
  const [open, setOpen] = useState(false);
  // The objective clamps back to one cut line only once the fold has closed over it: clamping at
  // the click would drop its lower lines before the height that hides them moved.
  const [clamped, setClamped] = useState(true);
  const [draft, setDraft] = useState<string>();
  const [cut, setCut] = useState(false);
  const bodyId = useId();
  const clip = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const text = useRef<HTMLSpanElement>(null);
  const field = useRef<HTMLTextAreaElement>(null);
  const trail = useRef<HTMLSpanElement>(null);
  const editing = draft !== undefined;
  const shown = open || editing;
  const harnessProvider = harness?.toLowerCase().startsWith("codex")
    ? "codex"
    : harness?.toLowerCase().startsWith("claude")
      ? "claude"
      : undefined;
  // Goals without provider metadata are legacy Codex payloads. A named Claude or
  // other harness stays read-only until it exposes a real lifecycle action.
  const provider = goal.provider ?? harnessProvider ?? (!harness ? "codex" : undefined);
  const canControl = provider === "codex";
  const live = goal.status === "running" || goal.status === "active";
  const done = goal.status === "done" || goal.status === "complete";
  // A live goal is just "Goal": its mark says it runs; only met, paused and stalled are worded
  // (Leo, 2026-11-23: ""running" doesn't need text. it can usually just be.").
  const status = live
    ? t("goal.label")
    : done
      ? t("goal.headMet")
      : goal.status === "paused"
        ? t("goal.headPaused")
        : t("goal.headStalled");
  const updated = goal.updatedAt !== undefined ? goalUpdatedText(now(), goal.updatedAt, lang) : undefined;
  const mounted = useRef(true);
  const pendingRef = useRef(false);
  const runAttempt = useRef(0);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      runAttempt.current += 1;
      pendingRef.current = false;
    };
  }, []);
  const run = async (action: GoalCommand, objective?: string) => {
    if (pendingRef.current || pending) return false;
    pendingRef.current = true;
    const id = ++runAttempt.current;
    setPending(true);
    setError(undefined);
    const result = await runGoalCommand(command, action, objective);
    if (runAttempt.current === id) pendingRef.current = false;
    if (!mounted.current || runAttempt.current !== id) return false;
    setPending(false);
    if (result.ok) return true;
    const { error } = result;
    setError(error instanceof Error ? error.message : String(error));
    return false;
  };
  // perf-hot: 16ms goal-hat-toggle
  // The fold's one height transition, set in the frame the click commits. From whatever height it
  // has now (a fold in flight included) to the new one: CSS turns a running transition around from
  // its current value, so a click mid-way reverses at once and nothing queues. Open, it ends on
  // `auto`, so the text rewraps with the pane and no observer is needed.
  useLayoutEffect(() => {
    const box = clip.current;
    const inner = content.current;
    if (!box || !inner) return;
    const doc = box.ownerDocument;
    if (isPageHidden(doc)) {
      box.style.height = shown ? "auto" : "";
      if (!shown) setClamped(true);
      return;
    }
    // Folded, the box is one line of the objective's type (its CSS height, which `""` restores).
    const view = doc.defaultView;
    const line = Number.parseFloat(view?.getComputedStyle(text.current ?? box).lineHeight ?? "") || 0;
    const target = shown ? inner.scrollHeight : line;
    const from = box.getBoundingClientRect().height;
    // No motion (the gate, Reduce Motion, a page away, or a 0 ms token): the end state at once.
    const still = !motionAllowed(box) || (cssTimeMs(view?.getComputedStyle(box).transitionDuration ?? "0s") ?? 0) === 0;
    if (still || Math.abs(from - target) < 0.5) {
      box.style.height = shown ? "auto" : "";
      if (!shown) setClamped(true);
      return;
    }
    // A box at `auto` (opened and settled) has no length to move from: pin it first.
    if (box.style.height === "auto" || box.style.height === "") {
      box.style.height = `${from}px`;
      void box.offsetHeight;
    }
    box.style.height = `${target}px`;
    let stopVisibility = () => {};
    const finish = () => {
      stopVisibility();
      stopVisibility = () => {};
      box.removeEventListener("transitionend", settle);
      box.removeEventListener("transitioncancel", settle);
      box.style.height = shown ? "auto" : "";
      if (!shown) setClamped(true);
    };
    // Ends this fold. A click mid-way cancels the transition it replaces, and that cancel reaches
    // the new fold's listener after the old one is gone: a cancel settles only when no transition
    // runs any more (the host turned motion off), never on a reversal (review of cmux#39151, F1).
    const settle = (event: TransitionEvent) => {
      if (event.target !== box || event.propertyName !== "height") return;
      if (event.type === "transitioncancel" && box.getAnimations().length > 0) return;
      finish();
    };
    box.addEventListener("transitionend", settle);
    box.addEventListener("transitioncancel", settle);
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) finish();
    }, doc);
    return () => {
      stopVisibility();
      box.removeEventListener("transitionend", settle);
      box.removeEventListener("transitioncancel", settle);
    };
  }, [shown]);
  // The time and chevron's width, which the objective's first line leaves free; GoalTime keeps it
  // as its own text changes.
  useLayoutEffect(() => keepTrailWidth(trail.current));
  // Open, the text takes the pointer so the wheel scrolls a long goal (review of cmux#39151, F1). A
  // click on it (not a selection, not on a button or the field) still folds it, as the line's button
  // does; keyboard users fold with that button or Escape. Removed with the open state.
  useEffect(() => {
    const box = clip.current;
    if (!shown || editing || !box) return;
    const fold = (event: MouseEvent) => {
      if ((event.target as Element).closest("button, textarea")) return;
      if (box.ownerDocument.getSelection()?.isCollapsed === false) return;
      setOpen(false);
      setClamped(false);
    };
    box.addEventListener("click", fold);
    return () => box.removeEventListener("click", fold);
  }, [shown, editing]);
  // The field takes focus in the commit that draws it, the caret after the text.
  useLayoutEffect(() => {
    const node = field.current;
    if (!editing || !node) return;
    node.focus();
    node.setSelectionRange(node.value.length, node.value.length);
  }, [editing]);
  // Typing in the field grows the open card with it, on the same transition.
  useLayoutEffect(() => {
    const box = clip.current;
    const inner = content.current;
    if (!editing || !box || !inner || box.style.height === "auto") return;
    box.style.height = `${inner.scrollHeight}px`;
  }, [draft, editing]);
  // A cut objective is what the hover card is for: measured after layout, when the text changes, and
  // while folded whenever the line's width does (a pane narrowed or widened; review of cmux#39151, F2).
  // The observer goes with the folded state or the row.
  useLayoutEffect(() => {
    const node = text.current;
    if (!node) return;
    if (!clamped || shown) {
      setCut(false);
      return;
    }
    const doc = node.ownerDocument;
    const readCut = () => node.scrollWidth > node.clientWidth + 0.5;
    let lastCut: boolean | undefined;
    let dirtyWhileHidden = false;
    if (isPageHidden(doc)) {
      dirtyWhileHidden = true;
    } else {
      lastCut = readCut();
      setCut(lastCut);
    }
    const stopResize = observeElementResize(node, () => {
      if (isPageHidden(doc)) {
        dirtyWhileHidden = true;
        return;
      }
      if (node.clientWidth <= 0) return;
      const next = readCut();
      if (next === lastCut) return;
      lastCut = next;
      return () => {
        flushSync(() => setCut(next));
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !dirtyWhileHidden) return;
      dirtyWhileHidden = false;
      if (node.clientWidth <= 0) return;
      const next = readCut();
      if (next === lastCut) return;
      lastCut = next;
      setCut(next);
    }, doc);
    return () => {
      stopVisibility();
      stopResize();
    };
  }, [goal.objective, clamped, shown]);
  const toggle = () => {
    if (editing) return;
    setOpen((value) => !value);
    setClamped(false);
  };
  const edit = () => {
    setDraft(goal.objective);
    setClamped(false);
  };
  const cancel = () => setDraft(undefined);
  const save = async () => {
    const objective = draft?.trim();
    if (!objective || objective === goal.objective.trim()) return cancel();
    if (await run("edit", objective)) setDraft(undefined);
  };
  const objective = editing ? (
    <textarea
      ref={field}
      className="acpmux-goal-field"
      value={draft}
      rows={1}
      maxLength={4000}
      aria-label={t("goal.editLabel")}
      disabled={pending}
      onChange={(event) => setDraft(event.target.value)}
      onKeyDown={(event) => {
        if (event.nativeEvent.isComposing || event.keyCode === 229 || event.metaKey || event.ctrlKey || event.altKey) {
          return;
        }
        if (event.key === "Escape" && !event.shiftKey) {
          event.preventDefault();
          event.stopPropagation();
          cancel();
        } else if (event.key === "Enter" && !event.shiftKey) {
          event.preventDefault();
          event.stopPropagation();
          void save();
        }
      }}
    />
  ) : (
    <span ref={text} className="acpmux-goal-objective">
      {goal.objective}
    </span>
  );
  return (
    <section
      className="ui-glass ui-glass-floats acpmux-stack-material acpmux-goal"
      data-look={place}
      data-state={goal.status}
      data-provider={provider}
      data-open={shown || undefined}
      data-clamped={(clamped && !shown) || undefined}
      data-editing={editing || undefined}
      aria-label={t("goal.label")}
      aria-busy={pending}
    >
      <span className="acpmux-goal-mark" aria-hidden="true">
        <span />
      </span>
      <span className="acpmux-goal-state">{status}</span>
      <div className="acpmux-goal-clip" ref={clip}>
        <div className="acpmux-goal-content" ref={content} id={bodyId}>
          {/* Holds the first line's end for the time and buttons; the lines under it run full width. */}
          <span className="acpmux-goal-spacer" aria-hidden="true" />
          {objective}
          <div className="acpmux-goal-meta" aria-hidden={!shown}>
            {updated && <span>{t("goal.updated", { when: updated })}</span>}
            {goal.tokenBudget !== undefined && (
              <span className="acpmux-goal-budget">
                {goal.tokensUsed ?? 0} / {goal.tokenBudget}
              </span>
            )}
            {editing && (
              <span className="acpmux-goal-edit-actions">
                <button type="button" className="acpmux-goal-text-action" onClick={cancel} disabled={pending}>
                  {t("goal.editCancel")}
                </button>
                <button
                  type="button"
                  className="acpmux-goal-text-action"
                  data-primary
                  onClick={() => void save()}
                  disabled={pending || !draft?.trim()}
                >
                  {t("goal.editSave")}
                </button>
              </span>
            )}
          </div>
          {goal.detail && <p className="acpmux-goal-detail">{goal.detail}</p>}
          {goal.steps?.map((step, index) => (
            <div className="acpmux-goal-step" key={`${step.label}-${index}`} data-status={step.status}>
              <span aria-hidden="true">{step.status === "done" || step.status === "completed" ? "✓" : "·"}</span>
              <span>{step.label}</span>
            </div>
          ))}
        </div>
      </div>
      {/* The whole line is the fold's control, under the text and over nothing else: the buttons
          and the field sit above it. */}
      {/* A pointer resting on a cut line shows the whole goal over the stack (the tooltip layer, so
          nothing in the hat moves); open, the text is there and the card stays away. */}
      <Tooltip
        disabled={!cut}
        className="ui-card acpmux-goal-preview"
        label={<span className="acpmux-goal-preview-text">{goal.objective}</span>}
        detail={updated ? t("goal.updated", { when: updated }) : undefined}
      >
        <button
          type="button"
          className="acpmux-goal-toggle"
          aria-expanded={shown}
          aria-controls={bodyId}
          aria-label={goal.objective}
          disabled={editing}
          onClick={toggle}
          onKeyDown={(event) => {
            if (
              event.key !== "Escape" ||
              !open ||
              event.nativeEvent.isComposing ||
              event.keyCode === 229 ||
              event.metaKey ||
              event.ctrlKey ||
              event.altKey ||
              event.shiftKey
            ) {
              return;
            }
            event.stopPropagation();
            toggle();
          }}
        />
      </Tooltip>
      {/* The buttons stand over the cut objective's end (it fades under them) while the pointer is on
          the row or focus is in it, and always while it is open: showing them moves nothing. */}
      <span className="acpmux-goal-trail" ref={trail}>
        <span className="acpmux-goal-actions">
          {canControl && !done && (
            <button
              type="button"
              className="acpmux-goal-action"
              disabled={pending}
              aria-label={live ? t("replay.pause") : t("composer.queueResume")}
              title={live ? t("replay.pause") : t("composer.queueResume")}
              onClick={() => void run(live ? "pause" : "resume")}
            >
              {live ? <PauseCircle size={16} /> : <PlayTriangle size={16} style={{ color: "inherit" }} />}
            </button>
          )}
          {canControl && (
            <button
              type="button"
              className="acpmux-goal-action"
              disabled={pending}
              aria-pressed={editing}
              aria-label={t("goal.edit")}
              title={t("goal.edit")}
              onClick={() => (editing ? cancel() : edit())}
            >
              <Pencil size={14} />
            </button>
          )}
          {canControl && (
            <button
              type="button"
              className="acpmux-goal-action"
              disabled={pending}
              aria-label={t("inspector.clear")}
              title={t("inspector.clear")}
              onClick={() => void run("delete")}
            >
              <Close size={14} />
            </button>
          )}
        </span>
        <GoalTime goal={goal} live={live} />
        <span className="acpmux-goal-chevron" aria-hidden="true">
          <HatChevron />
        </span>
      </span>
      {error && (
        <span className="acpmux-goal-error" role="alert">
          {error}
        </span>
      )}
    </section>
  );
}

/** Writes the trail's width (the time and chevron) on its row as `--acpmux-goal-trail`, only when it
 *  changed: the objective's first line stops short of it. */
function keepTrailWidth(trail: HTMLElement | null | undefined) {
  const row = trail?.parentElement;
  if (!trail || !row) return;
  const width = `${trail.offsetWidth}px`;
  if (row.style.getPropertyValue("--acpmux-goal-trail") !== width) row.style.setProperty("--acpmux-goal-trail", width);
}

/** The goal's elapsed time, a leaf of its own: the page clock's tick re-renders only this text, never
 *  the row, the hat or the composer around it. A `Clock` like the running lines' times, so its width
 *  changes only when a unit is added. */
function GoalTime({ goal, live }: { goal: TaskGoal; live: boolean }) {
  const node = useRef<HTMLTimeElement>(null);
  const current = useNow(live);
  const start = goal.startedAt;
  const elapsed =
    goal.elapsedMs !== undefined
      ? goal.elapsedMs + (live && goal.updatedAt !== undefined ? Math.max(0, current - goal.updatedAt) : 0)
      : start !== undefined
        ? Math.max(0, (goal.endedAt ?? (live ? current : (goal.updatedAt ?? current))) - start)
        : undefined;
  const text = elapsed === undefined ? undefined : formatDuration(elapsed);
  useLayoutEffect(() => keepTrailWidth(node.current?.parentElement), [text]);
  return text === undefined ? null : (
    <time ref={node} className="acpmux-goal-time">
      <ClockText text={text} />
    </time>
  );
}
