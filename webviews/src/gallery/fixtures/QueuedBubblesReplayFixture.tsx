// l10n-allow-file: gallery replay fixture for queued UserBubbles, annotations, and Stop & send.
// 1:1 interactive replay comparing queued transcript rendering across PR #82619 (normal right-aligned
// UserBubble + inline screenshot + AnnotationChip + single Stop & send), PR #82709 (Antigravity
// mid-turn steer handoff), and Before (#82219 legacy left-aligned Queued strip).
import { useEffect, useMemo, useState } from "react";
import { withAnnotations } from "../../agent-session/acpmux/annotations/annotationModel";
import { setAttachmentView } from "../../agent-session/acpmux/composerSettings";
import { ROW_ICON } from "../../agent-session/acpmux/conversation/messageActionsModel";
import { PendingActionsRow } from "../../agent-session/acpmux/conversation/PendingSteer";
import { PresentationContext } from "../../agent-session/acpmux/conversation/presentationContextModel";
import { TurnActionsContext, type TurnActions } from "../../agent-session/acpmux/conversation/turnActions";
import { UserBubble } from "../../agent-session/acpmux/conversation/UserBubble";
import { Icon } from "../../agent-session/acpmux/icons/Icon";
import type { AcpmuxRow } from "../../agent-session/acpmux/model";
import { Button } from "../../ui/Button";
import { KeyHint } from "../../ui/KeyHint";
import { Tooltip } from "../../ui/Tooltip";
import { installPaneStrings } from "../frame/paneStrings";

export type ReplayMode = "pr-82619" | "pr-82709" | "before-82219";
type ItemState = "queued" | "sending" | "sent" | "steered" | "deleted";

export type QueuedBubblesReplayProps = {
  initialMode: ReplayMode;
};

// Realistic miniature macOS screenshot SVG so the inline thumbnail renders crisply with no placeholder box.
const SAMPLE_SCREENSHOT_SVG =
  "data:image/svg+xml," +
  encodeURIComponent(
    `<svg xmlns="http://www.w3.org/2000/svg" width="380" height="104" viewBox="0 0 380 104">
      <defs>
        <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stop-color="#222536"/>
          <stop offset="100%" stop-color="#191b28"/>
        </linearGradient>
      </defs>
      <rect width="380" height="104" rx="10" fill="url(#bg)"/>
      <rect x="0.75" y="0.75" width="378.5" height="102.5" rx="9.25" fill="none" stroke="#ffffff" stroke-opacity="0.14"/>
      <text x="16" y="28" fill="#8b92a8" font-family="-apple-system,BlinkMacSystemFont,sans-serif" font-size="11.5">Queued</text>
      <text x="272" y="28" fill="#9aa2bc" font-family="-apple-system,BlinkMacSystemFont,sans-serif" font-size="11">↳ Stop &amp; send ⌘↩</text>
      <text x="16" y="54" fill="#e6eaf5" font-family="-apple-system,BlinkMacSystemFont,sans-serif" font-size="13" font-weight="500">but ok do you think we can ACTUALLY get the working</text>
      <text x="16" y="74" fill="#e6eaf5" font-family="-apple-system,BlinkMacSystemFont,sans-serif" font-size="13" font-weight="500">features/dictations from those other providers?</text>
      <rect x="16" y="84" width="128" height="6" rx="3" fill="#ffffff" fill-opacity="0.14"/>
    </svg>`,
  );

const ANNOTATION_PROMPT = withAnnotations("", [
  {
    id: "ann-q-1",
    text: "All 42 tests pass.",
    annotation: "Double check the timeout branch too",
    source: { messageId: "assistant-1", startOffset: 0, endOffset: 18 },
  },
]);

const BASE_TIME = 1_760_000_000_000;

const USER_1_ROW: AcpmuxRow = {
  id: "qbr-user-1",
  version: 1,
  at: BASE_TIME,
  kind: "user",
  text: "Check the cache and run the suite",
};

const QUEUED_IMAGE_ROW: AcpmuxRow = {
  id: "queued-prompt-q1",
  version: 1,
  at: BASE_TIME + 4_000,
  kind: "user",
  text: "it should just look like this",
  promptId: "q1",
  queued: "q1",
  untyped: true,
  images: [
    {
      id: "qbr-img-1",
      mimeType: "image/svg+xml",
      name: "screenshot.png",
      width: 380,
      height: 104,
      src: SAMPLE_SCREENSHOT_SVG,
    },
  ],
  inlineParts: [
    {
      kind: "image",
      id: "qbr-img-1",
      mimeType: "image/svg+xml",
      name: "screenshot.png",
      width: 380,
      height: 104,
      src: SAMPLE_SCREENSHOT_SVG,
      placed: true,
    },
    { kind: "text", text: " it should just look like this" },
  ],
};

const QUEUED_ANN_ROW: AcpmuxRow = {
  id: "queued-prompt-q2",
  version: 1,
  at: BASE_TIME + 6_000,
  kind: "user",
  text: ANNOTATION_PROMPT,
  promptId: "q2",
  queued: "q2",
  untyped: true,
};

function modeNote(mode: ReplayMode): string {
  if (mode === "pr-82709") {
    return "Antigravity running sleep 6 && echo OK; mid-turn prompts steer without cancelling.";
  }
  if (mode === "before-82219") {
    return "Legacy #82219 look: left-aligned Queued header, detached thumbnail, and blank annotation row.";
  }
  return "Hover a bubble for Copy / Edit / Delete, click the annotation chip, or click Stop & send.";
}

export function QueuedBubblesReplay({ initialMode }: QueuedBubblesReplayProps) {
  return <QueuedBubblesReplayStage key={initialMode} initialMode={initialMode} />;
}

function QueuedBubblesReplayStage({ initialMode }: QueuedBubblesReplayProps) {
  const [ready, setReady] = useState(false);
  const [mode, setMode] = useState<ReplayMode>(initialMode);
  const [elapsed, setElapsed] = useState(4);
  const [phase, setPhase] = useState<"working" | "stopping" | "done">("working");
  const [toolStatus, setToolStatus] = useState<"running" | "cancelled" | "completed">("running");
  const [q1, setQ1] = useState<ItemState>("queued");
  const [q2, setQ2] = useState<ItemState>("queued");
  const [reply, setReply] = useState("");
  const [note, setNote] = useState(() => modeNote(initialMode));
  const [runSeq, setRunSeq] = useState(0);

  useEffect(() => {
    document.documentElement.dataset.cmuxWebviewKind = "acpmux-agent-session";
    setAttachmentView("inline");
    void installPaneStrings().finally(() => setReady(true));
  }, []);

  const replay = (nextMode: ReplayMode) => {
    setMode(nextMode);
    setElapsed(4);
    setPhase("working");
    setToolStatus("running");
    setQ1("queued");
    setQ2("queued");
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

  const stopAndSend = (which: "q1" | "q2") => {
    const cur = which === "q1" ? q1 : q2;
    if (cur !== "queued") return;
    const setItem = which === "q1" ? setQ1 : setQ2;
    setItem("sending");
    setPhase("stopping");
    setNote("Stop & send disabled immediately + optimistic Stopping.");
    window.setTimeout(() => {
      setItem("sent");
      setNote("Queue edit accepted; Stop & send cleared via shared pending state.");
    }, 520);
    window.setTimeout(() => {
      setPhase("done");
      setToolStatus("cancelled");
      setReply(
        which === "q1"
          ? "Stopped the previous turn and picked up your inline screenshot + message right away."
          : "Stopped the previous turn and checked the timeout branch from your annotation.",
      );
      setNote("Next turn running with the UserBubble intact (zero layout jump).");
    }, 1050);
  };

  const turnActions = useMemo<TurnActions>(
    () => ({
      promptImage: (id: string) => Promise.resolve(id === "qbr-img-1" ? SAMPLE_SCREENSHOT_SVG : undefined),
    }),
    [],
  );

  // Only the newest queued bubble shows Stop & send (matching PendingSteer so Stop & send never repeats twice).
  const activeStopSendTarget: "q1" | "q2" | null =
    q2 === "queued" || q2 === "sending" ? "q2" : q1 === "queued" || q1 === "sending" ? "q1" : null;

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
    const busy = itemState === "sending";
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
                onClick={() => setNote(`Edit clicked on ${which} (restores into composer).`)}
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

  if (!ready) return null;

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

            <div className="qbr-worked">
              <div className="qbr-worked-head">
                <span className={`qbr-worked-label${phase !== "done" ? " is-live" : ""}`}>
                  {phase === "done"
                    ? mode === "pr-82709"
                      ? `Worked for ${elapsed}s`
                      : `Turn switched at ${elapsed}s`
                    : phase === "stopping"
                      ? `Stopping at ${elapsed}s…`
                      : `Working for ${elapsed}s`}
                </span>
                <span className="qbr-worked-rule" />
              </div>
              <div className="qbr-tool-row">
                <Icon name="tool.terminal" size={14} />
                <span className="qbr-tool-cmd">sleep 6 &amp;&amp; echo OK</span>
                <span className={`qbr-tool-state is-${toolStatus}`}>
                  {toolStatus === "running" ? "Running" : toolStatus === "cancelled" ? "Stopped" : "Done"}
                </span>
              </div>
            </div>

            {mode === "before-82219" ? (
              <div className="qbr-before-list">
                <div className="qbr-before-item">
                  <div className="qbr-before-head">Queued</div>
                  <div className="qbr-before-text">it should just look like this</div>
                  <img className="qbr-before-thumb" src={SAMPLE_SCREENSHOT_SVG} alt="screenshot" />
                </div>
                <div className="qbr-before-item">
                  <div className="qbr-before-head">Queued</div>
                  <div className="qbr-before-empty">(blank row — annotation-only prompt text was hidden)</div>
                </div>
              </div>
            ) : (
              <ol className="acpmux-transcript-queue qbr-queue">
                {q1 !== "deleted" && (
                  <li className="acpmux-queued" data-prompt-id="q1">
                    <div className="cv-user" data-queued-prompt-id="q1">
                      <UserBubble
                        row={QUEUED_IMAGE_ROW}
                        text={QUEUED_IMAGE_ROW.text ?? ""}
                        pending={() => renderQueuedFooter("q1", q1, "it should just look like this")}
                      />
                    </div>
                  </li>
                )}
                {q2 !== "deleted" && (
                  <li className="acpmux-queued" data-prompt-id="q2">
                    <div className="cv-user" data-queued-prompt-id="q2">
                      <UserBubble
                        row={QUEUED_ANN_ROW}
                        text={QUEUED_ANN_ROW.text ?? ""}
                        pending={() => renderQueuedFooter("q2", q2)}
                      />
                    </div>
                  </li>
                )}
              </ol>
            )}

            {reply && <div className="qbr-reply">{reply}</div>}
          </div>

          <div className="qbr-status">
            {elapsed}s · {note}
          </div>
        </div>
      </TurnActionsContext.Provider>
    </PresentationContext.Provider>
  );
}
