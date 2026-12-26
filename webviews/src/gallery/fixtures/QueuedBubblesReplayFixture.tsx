// l10n-allow-file: gallery replay fixture for queued UserBubbles, annotations, and Stop & send.
// 1:1 interactive replay comparing queued transcript rendering across PR #82619 (normal right-aligned
// UserBubble + inline screenshot + AnnotationChip + single Stop & send), PR #82709 (Antigravity
// mid-turn steer handoff), and Before (#82219 legacy left-aligned Queued strip).
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { withAnnotations } from "../../agent-session/acpmux/annotations/annotationModel";
import { DisclosureChevron } from "../../agent-session/acpmux/conversation/DisclosureChevron";
import { ROW_ICON } from "../../agent-session/acpmux/conversation/messageActionsModel";
import { PendingActionsRow } from "../../agent-session/acpmux/conversation/PendingSteer";
import { PresentationContext } from "../../agent-session/acpmux/conversation/presentationContextModel";
import { ToolRow } from "../../agent-session/acpmux/conversation/ToolRow";
import { TurnActionsContext, type TurnActions } from "../../agent-session/acpmux/conversation/turnActions";
import { TimedLabel } from "../../agent-session/acpmux/conversation/TurnTokens";
import { UserBubble } from "../../agent-session/acpmux/conversation/UserBubble";
import { WorkingFor } from "../../agent-session/acpmux/conversation/WorkingFor";
import { Icon } from "../../agent-session/acpmux/icons/Icon";
import type { AcpmuxActivity, AcpmuxRow } from "../../agent-session/acpmux/model";
import { Button } from "../../ui/Button";
import { KeyHint } from "../../ui/KeyHint";
import { Tooltip } from "../../ui/Tooltip";
import { installPaneStrings } from "../frame/paneStrings";
import { paintShot, useAttachmentView } from "./sentMedia";

export type ReplayMode = "pr-82619" | "pr-82709" | "before-82219";
type ItemState = "queued" | "editing" | "sending" | "sent" | "steered" | "deleted";

export type QueuedBubblesReplayProps = {
  initialMode: ReplayMode;
};

const SCREENSHOT_SHOT = { width: 760, height: 208, hue: 230 } as const;
const DEFAULT_Q1_TEXT = "it should just look like this";

const ANNOTATION_ITEM = {
  id: "ann-q-1",
  text: "All 42 tests pass.",
  annotation: "Double check the timeout branch too",
  source: { messageId: "assistant-1", startOffset: 0, endOffset: 18 },
};

const BASE_TIME = 1_760_000_000_000;

const USER_1_ROW: AcpmuxRow = {
  id: "qbr-user-1",
  version: 1,
  at: BASE_TIME,
  kind: "user",
  text: "Check the cache and run the suite",
};

function modeNote(mode: ReplayMode): string {
  if (mode === "pr-82709") {
    return "Antigravity running sleep 6 && echo OK; mid-turn prompts steer without cancelling.";
  }
  if (mode === "before-82219") {
    return "Legacy #82219 look: left-aligned Queued rows with thumbnail underneath and blank annotation row.";
  }
  return "Hover a bubble for Copy / Edit / Delete, click the annotation chip, or click Stop & send.";
}

export function QueuedBubblesReplay({ initialMode }: QueuedBubblesReplayProps) {
  return <QueuedBubblesReplayStage key={initialMode} initialMode={initialMode} />;
}

function QueuedBubblesReplayStage({ initialMode }: QueuedBubblesReplayProps) {
  const attachmentReady = useAttachmentView("inline");
  const [stringsReady, setStringsReady] = useState(false);
  const [mode, setMode] = useState<ReplayMode>(initialMode);
  const [elapsed, setElapsed] = useState(4);
  const [phase, setPhase] = useState<"working" | "stopping" | "done">("working");
  const [toolStatus, setToolStatus] = useState<"running" | "cancelled" | "completed">("running");
  const [workExpanded, setWorkExpanded] = useState(true);
  const [q1, setQ1] = useState<ItemState>("queued");
  const [q2, setQ2] = useState<ItemState>("queued");
  const [q1Text, setQ1Text] = useState(DEFAULT_Q1_TEXT);
  const [q2Request, setQ2Request] = useState("");
  const [editing, setEditing] = useState<"q1" | "q2" | null>(null);
  const [draft, setDraft] = useState("");
  const [reply, setReply] = useState("");
  const [note, setNote] = useState(() => modeNote(initialMode));
  const [runSeq, setRunSeq] = useState(0);
  const stopTimersRef = useRef<number[]>([]);

  const screenshotUrl = useMemo(() => paintShot(SCREENSHOT_SHOT), []);

  const clearStopTimers = useCallback(() => {
    for (const id of stopTimersRef.current) window.clearTimeout(id);
    stopTimersRef.current = [];
  }, []);

  useEffect(() => {
    document.documentElement.dataset.cmuxWebviewKind = "acpmux-agent-session";
    void installPaneStrings().finally(() => setStringsReady(true));
    return clearStopTimers;
  }, [clearStopTimers]);

  const replay = (nextMode: ReplayMode) => {
    clearStopTimers();
    setMode(nextMode);
    setElapsed(4);
    setPhase("working");
    setToolStatus("running");
    setWorkExpanded(true);
    setQ1("queued");
    setQ2("queued");
    setQ1Text(DEFAULT_Q1_TEXT);
    setQ2Request("");
    setEditing(null);
    setDraft("");
    setReply("");
    setNote(modeNote(nextMode));
    setRunSeq((n) => n + 1);
  };

  useEffect(() => {
    if (phase === "done") return;
    const id = window.setInterval(() => setElapsed((s) => s + 1), 1000);
    return () => window.clearInterval(id);
  }, [phase, runSeq]);

  useEffect(() => {
    if (mode !== "pr-82709") return;
    const t1 = window.setTimeout(() => {
      setQ1("steered");
      setNote("Prompt 1 steered mid-turn (20ms handoff; sleep 6 stays running).");
    }, 900);
    const t2 = window.setTimeout(() => {
      setQ2("steered");
      setNote("Annotation steered mid-turn (10ms handoff).");
    }, 2100);
    const t3 = window.setTimeout(() => {
      setToolStatus("completed");
      setPhase("done");
      setReply(
        "Handled both your inline screenshot message and annotation in the same turn without cancelling the running command.",
      );
      setNote("sleep 6 finished uncancelled; single turn answered all prompts.");
    }, 3400);
    return () => {
      window.clearTimeout(t1);
      window.clearTimeout(t2);
      window.clearTimeout(t3);
    };
  }, [mode, runSeq]);

  const stopAndSend = useCallback(
    (which: "q1" | "q2") => {
      if (phase !== "working") return;
      const cur = which === "q1" ? q1 : q2;
      if (cur !== "queued") return;
      clearStopTimers();
      const setItem = which === "q1" ? setQ1 : setQ2;
      setItem("sending");
      setPhase("stopping");
      setNote("Stop & send disabled immediately + optimistic Stopping.");
      const t1 = window.setTimeout(() => {
        setItem("sent");
        setNote("Queue edit accepted; Stop & send cleared via shared pending state.");
      }, 520);
      const t2 = window.setTimeout(() => {
        setPhase("done");
        setToolStatus("cancelled");
        setReply(
          which === "q1"
            ? "Stopped the previous turn and picked up your inline screenshot + message right away."
            : "Stopped the previous turn and checked the timeout branch from your annotation.",
        );
        setNote("Next turn running with the UserBubble intact (zero layout jump).");
      }, 1050);
      stopTimersRef.current = [t1, t2];
    },
    [clearStopTimers, phase, q1, q2],
  );

  const startEdit = (which: "q1" | "q2") => {
    if (editing === "q1") setQ1("queued");
    if (editing === "q2") setQ2("queued");
    if (which === "q1") {
      setQ1("editing");
      setDraft(q1Text);
    } else {
      setQ2("editing");
      setDraft(q2Request);
    }
    setEditing(which);
    setNote(`Restored ${which} into composer for editing.`);
  };

  const commitEdit = () => {
    if (!editing) return;
    if (editing === "q1") {
      setQ1Text(draft.trim() || DEFAULT_Q1_TEXT);
      setQ1("queued");
    } else {
      setQ2Request(draft.trim());
      setQ2("queued");
    }
    setNote(`Re-queued updated ${editing} prompt.`);
    setEditing(null);
    setDraft("");
  };

  const cancelEdit = () => {
    if (!editing) return;
    if (editing === "q1") setQ1("queued");
    if (editing === "q2") setQ2("queued");
    setNote(`Kept ${editing} in the queue unchanged.`);
    setEditing(null);
    setDraft("");
  };

  const workingRow = useMemo<AcpmuxRow>(
    () => ({
      id: "qbr-working",
      version: 1,
      at: BASE_TIME,
      kind: "working",
      durationMs: elapsed * 1000,
    }),
    [elapsed],
  );

  const toolItem = useMemo<AcpmuxActivity>(
    () => ({
      kind: "tool",
      at: BASE_TIME + 1_000,
      text: "sleep 6 && echo OK",
      tool: {
        id: `qbr-tool-${runSeq}`,
        title: "sleep 6 && echo OK",
        kind: "execute",
        status: toolStatus === "running" ? "in_progress" : toolStatus === "cancelled" ? "failed" : "completed",
        command: "sleep 6 && echo OK",
        output:
          toolStatus === "completed" ? "OK\n" : toolStatus === "cancelled" ? "Cancelled by Stop & send\n" : undefined,
      },
    }),
    [runSeq, toolStatus],
  );

  const queuedImageRow = useMemo<AcpmuxRow>(
    () => ({
      id: "queued-prompt-q1",
      version: 1,
      at: BASE_TIME + 4_000,
      kind: "user",
      text: q1Text,
      promptId: "q1",
      queued: "q1",
      untyped: true,
      images: [
        {
          id: "qbr-img-1",
          mimeType: "image/png",
          name: "screenshot.png",
          width: SCREENSHOT_SHOT.width,
          height: SCREENSHOT_SHOT.height,
          src: screenshotUrl,
        },
      ],
      inlineParts: [
        {
          kind: "image",
          id: "qbr-img-1",
          mimeType: "image/png",
          name: "screenshot.png",
          width: SCREENSHOT_SHOT.width,
          height: SCREENSHOT_SHOT.height,
          src: screenshotUrl,
          placed: true,
        },
        { kind: "text", text: ` ${q1Text}` },
      ],
    }),
    [q1Text, screenshotUrl],
  );

  const queuedAnnRow = useMemo<AcpmuxRow>(
    () => ({
      id: "queued-prompt-q2",
      version: 1,
      at: BASE_TIME + 6_000,
      kind: "user",
      text: withAnnotations(q2Request, [ANNOTATION_ITEM]),
      promptId: "q2",
      queued: "q2",
      untyped: true,
    }),
    [q2Request],
  );

  const turnActions = useMemo<TurnActions>(
    () => ({
      promptImage: (id: string) => Promise.resolve(id === "qbr-img-1" ? screenshotUrl : undefined),
    }),
    [screenshotUrl],
  );

  const currentNow = useCallback(() => BASE_TIME + elapsed * 1000, [elapsed]);

  // Only the newest visible queued bubble shows Stop & send (matching PendingSteer so Stop & send never repeats twice).
  // While a stop is already in flight, never activate Stop & send on an older queued bubble before the first stop settles.
  const activeStopSendTarget: "q1" | "q2" | null =
    phase === "done"
      ? null
      : phase === "stopping"
        ? q2 === "sending"
          ? "q2"
          : q1 === "sending"
            ? "q1"
            : null
        : q2 === "queued"
          ? "q2"
          : q1 === "queued"
            ? "q1"
            : null;

  useEffect(() => {
    if (mode !== "pr-82619" || phase !== "working" || editing !== null || !activeStopSendTarget) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (!(event.metaKey || event.ctrlKey) || event.key !== "Enter") return;
      const target = event.target as HTMLElement | null;
      if (target && (target.tagName === "TEXTAREA" || target.tagName === "INPUT" || target.isContentEditable)) return;
      event.preventDefault();
      stopAndSend(activeStopSendTarget);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [activeStopSendTarget, editing, mode, phase, stopAndSend]);

  const renderQueuedFooter = (which: "q1" | "q2", itemState: ItemState, copyText?: string) => {
    if (itemState === "sent") return null;
    if (mode === "pr-82709") {
      return itemState === "steered" ? (
        <div className="cv-user__pending">
          <div className="cv-message-footer-row">
            <span className="qbr-pill">Steered mid-turn</span>
          </div>
        </div>
      ) : null;
    }
    const busy = itemState === "sending" || phase === "stopping";
    const showStopAndSend = activeStopSendTarget === which;
    return (
      <PendingActionsRow
        copyText={copyText}
        hoverActions={
          <>
            <Tooltip label="Edit">
              <Button
                bare
                className="cv-user__take-back cv-iconbtn cv-iconbtn--compact"
                disabled={busy}
                aria-label="Edit"
                onClick={() => startEdit(which)}
              >
                <Icon name="action.edit" size={ROW_ICON} />
              </Button>
            </Tooltip>
            <Tooltip label="Delete">
              <Button
                bare
                className="cv-user__take-back cv-iconbtn cv-iconbtn--compact"
                disabled={busy}
                aria-label="Delete"
                onClick={() => {
                  (which === "q1" ? setQ1 : setQ2)("deleted");
                  setNote(`Removed queued prompt ${which}.`);
                }}
              >
                <Icon name="action.delete" size={ROW_ICON} />
              </Button>
            </Tooltip>
          </>
        }
        action={
          showStopAndSend ? (
            <Button
              bare
              className="cv-user__send-now cv-user__stop-send"
              data-action="steer"
              data-interrupt="true"
              data-pending-state={busy ? "sending" : "queued"}
              disabled={busy}
              aria-busy={busy || undefined}
              aria-label="Stop & send"
              onClick={() => stopAndSend(which)}
            >
              <Icon name="composer.steer" size={14} />
              <span>Stop &amp; send</span>
              <KeyHint keys="⌘↩" symbols aria-hidden="true" />
            </Button>
          ) : undefined
        }
      />
    );
  };

  if (!attachmentReady || !stringsReady) return null;

  return (
    <PresentationContext.Provider value="transcript">
      <TurnActionsContext.Provider value={turnActions}>
        <div className="acpmux-shell qbr-shell">
          <div className="qbr-toolbar">
            <div className="qbr-tabs" role="tablist">
              <button
                type="button"
                role="tab"
                aria-selected={mode === "pr-82619"}
                className={`qbr-tab${mode === "pr-82619" ? " is-active" : ""}`}
                onClick={() => replay("pr-82619")}
              >
                PR #82619 (UserBubble + Stop &amp; send)
              </button>
              <button
                type="button"
                role="tab"
                aria-selected={mode === "pr-82709"}
                className={`qbr-tab${mode === "pr-82709" ? " is-active" : ""}`}
                onClick={() => replay("pr-82709")}
              >
                PR #82709 (Antigravity native steer)
              </button>
              <button
                type="button"
                role="tab"
                aria-selected={mode === "before-82219"}
                className={`qbr-tab${mode === "before-82219" ? " is-active" : ""}`}
                onClick={() => replay("before-82219")}
              >
                Before (#82219)
              </button>
            </div>
            <button type="button" className="qbr-reset" onClick={() => replay(mode)}>
              Replay
            </button>
          </div>

          <div className="qbr-transcript">
            <article className="acpmux-user qbr-row">
              <div className="cv-user">
                <UserBubble row={USER_1_ROW} text={USER_1_ROW.text ?? ""} />
              </div>
            </article>

            <div className="qbr-turn-work">
              {phase === "done" ? (
                <Button
                  bare
                  type="button"
                  className="cv-worked has-divider is-toggle"
                  aria-expanded={workExpanded}
                  onClick={() => setWorkExpanded((v) => !v)}
                >
                  <span className="cv-worked__label">
                    <TimedLabel
                      text={(time) => (toolStatus === "cancelled" ? `Stopped after ${time}` : `Worked for ${time}`)}
                      time={elapsed * 1000}
                    />
                  </span>
                  <DisclosureChevron open={workExpanded} look="worked" />
                </Button>
              ) : (
                <WorkingFor
                  row={workingRow}
                  now={currentNow}
                  expanded={workExpanded}
                  onToggle={() => setWorkExpanded((v) => !v)}
                />
              )}
              {workExpanded && (
                <div className="cv-turn-tools">
                  <ToolRow item={toolItem} />
                </div>
              )}
            </div>

            {mode === "before-82219" ? (
              <div className="qbr-before-list">
                <div className="qbr-before-item">
                  <div className="qbr-before-head">Queued</div>
                  <div className="qbr-before-text">{q1Text}</div>
                  <img className="qbr-before-thumb" src={screenshotUrl} alt="screenshot.png" />
                </div>
                <div className="qbr-before-item" data-legacy-blank-annotation="true">
                  <div className="qbr-before-head">Queued</div>
                </div>
              </div>
            ) : (
              <ol className="acpmux-transcript-queue qbr-queue">
                {q1 !== "deleted" && q1 !== "editing" && (
                  <li className="acpmux-queued" data-prompt-id="q1">
                    <div className="cv-user" data-queued-prompt-id="q1">
                      <UserBubble
                        row={queuedImageRow}
                        text={queuedImageRow.text ?? ""}
                        pending={() => renderQueuedFooter("q1", q1, q1Text)}
                      />
                    </div>
                  </li>
                )}
                {q2 !== "deleted" && q2 !== "editing" && (
                  <li className="acpmux-queued" data-prompt-id="q2">
                    <div className="cv-user" data-queued-prompt-id="q2">
                      <UserBubble
                        row={queuedAnnRow}
                        text={queuedAnnRow.text ?? ""}
                        pending={() => renderQueuedFooter("q2", q2)}
                      />
                    </div>
                  </li>
                )}
              </ol>
            )}

            {reply && <div className="qbr-reply">{reply}</div>}
          </div>

          {editing && (
            <div className="qbr-composer" data-editing-prompt={editing}>
              <div className="qbr-composer-meta">
                <span>
                  {editing === "q1"
                    ? "Restored to composer (with screenshot.png attached)"
                    : "Restored to composer (with 1 annotation attached)"}
                </span>
              </div>
              <textarea
                className="qbr-composer-input"
                rows={2}
                value={draft}
                placeholder={editing === "q2" ? "Optional note with your annotation…" : "Edit queued prompt…"}
                onChange={(event) => setDraft(event.target.value)}
              />
              <div className="qbr-composer-actions">
                <button type="button" className="qbr-reset" onClick={cancelEdit}>
                  Cancel
                </button>
                <button type="button" className="qbr-tab is-active" onClick={commitEdit}>
                  Queue edited prompt
                </button>
              </div>
            </div>
          )}

          <div className="qbr-status">
            {elapsed}s · {note}
          </div>
        </div>
      </TurnActionsContext.Provider>
    </PresentationContext.Provider>
  );
}
