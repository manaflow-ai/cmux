// What a subagent leaves in the transcript once it ends (runningTray.ts `withSubagentLines`): one
// quiet line where it ended, "Subagent finished: Explore the daemon · 1m 20s". It is drawn as a
// tool row, in their font, height and rhythm, as a background shell's end is
// (conversation/BackgroundTaskNote.tsx). A failure says so in the danger color; a subagent the
// person stopped, or acpmux lost, says that, and a stopped one says why when the pane knows
// ("stopped by you", "interrupted by Send now"; subagentFold.ts `stopReasonOf`), nothing when it
// does not. Its name is a link chip, the line's one control: a click on it opens the subagent's view,
// its whole run, and pointing at it lights the chip alone, never the whole line (Leo, 2026-11-05:
// "subagents need to have their clickable bit be highlighted instead of the whole line click sending
// me to the subagent righ split"). On hover, a subagent that did not
// finish offers Restart, which asks the chat to run it again with its prompt (restart.ts), in the
// hover row's buttons (conversation/MessageActions.tsx). The line keeps the transcript's one row
// grammar (design/chat-transcript.md "One row grammar"): the icon and the sentence, then the
// trailing column and its duration. Completed status lines have no chevron; their name opens
// the agent and its full report.
//
// While acpmux waits to retry it (retryState.ts), the line reads "Retrying (2/4) after a capacity
// error" with the turning ring. A failed one acpmux can retry offers Retry on hover, once: on the
// line, or only in its ⋯ menu for the `menu` affordance, never both (subagentDoneLineModel.ts
// `doneLineControls`), and no Restart beside it. One acpmux cannot retry offers none, as the chat's
// agent already read the error (Leo, 2026-11-14: "we maybe want to remove the "ask parent to retry"
// if we haven't already"). A refusal leaves a short note after the line until the row changes.
//
// A subagent the harness refused to start (the concurrent subagent limit, any spawn error;
// `spawnRefused`) is the parent's own failed tool call: its line is its name and the harness's one
// short reason, nothing else, at rest or under the pointer (Leo, 2026-11-11: "this is kind of weird
// tbh").
//
// The saved report-disclosure look keeps its inline Markdown report. Its row toggles the report;
// the agent name opens the agent's view (doneReport.experiment.ts).
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useContext, useId, useLayoutEffect, useRef, useState, type ReactNode, useEffect } from "react";
import { flushSync } from "react-dom";
import { experimentArm } from "../../../experiments/experiment";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../../ui/Menu";
import { AgentTag } from "../conversation/AgentTag";
import { TranscriptActivityRowShell } from "../conversation/TranscriptActivityRow";
import { spanDuration } from "../conversation/turns";
import { ChevronRight, Retry } from "../conversation/icons";
import { TurnActionsContext } from "../conversation/turnActions";
import { headerToggleClick } from "../conversation/headerToggle";
import { ReactionMark } from "../conversation/ReactionMark";
import { useT, type StringKey } from "../i18n";
import { Icon } from "../icons/Icon";
import { AgentIdentity } from "./AgentIdentity";
import { foreignHarness, SUBAGENT_FALLBACK } from "./agentIdentityModel";
import { useSenderIconLook } from "./senderIconLook";
import { agentTone } from "./agentTones";
import type { AcpmuxRow } from "../model";
import { canRestart, STOP_REASON_LABEL } from "./restart";
import { useResume } from "./useResume";
import {
  subagentRetry,
  type RetryNote,
  type SessionRetryFields,
  retryWords,
  subagentRetryKey,
  untilNotBusy,
} from "./retryState";
import { useConnectionQuietKeys } from "../../../ui/lasting";
import { elapsed, SubagentHarnessContext, SubagentNavContext, SubagentPaneContext } from "./subagentGroupModel";
import {
  subagentDisplayName,
  subagentTaskLabel,
  subsessionName,
  useSubsessionInfo,
  type SubsessionInfo,
} from "./subsessions";
import { failedLineLook } from "./failedLine.experiment";
import { Markdown } from "../conversation/Markdown";
import { revealControls } from "../../../ui/revealCover";
import { AgentMessageRow } from "../conversation/AgentMessageRow";
import { messagePreview } from "../conversation/agentMessageRowModel";
import { doneReportLook } from "./doneReport.experiment";
import {
  RetryAffordanceContext,
  DoneReportLookContext,
  doneLineControls,
  doneReport,
  shortReason,
  spawnRefused,
} from "./subagentDoneLineModel";
import { useWholeReport, type WholeReport } from "./wholeReport";
import { WholeReportBody } from "./WholeReportBody";
import { SubagentChipPreview } from "./SubagentPreview";
import "./SubagentDoneLine.css";
import { Described } from "../chips/FactsHoverCard";

const DONE_LABEL: Record<string, StringKey> = {
  completed: "subagents.ended.completed",
  failed: "subagents.ended.failed",
  cancelled: "subagents.ended.cancelled",
  disconnected: "subagents.ended.disconnected",
};

/// What acpmux names an Agent or Workflow call that gave no description (claude_stdio
/// `spawn_subagent`): never a better name than the one a run reports.
const PLACEHOLDER_TASKS = new Set(["Workflow", "Agent"]);

export function SubagentDoneLine({ row }: { row: AcpmuxRow }) {
  // Only a sub-session's line reads the session list (its retry is on its own session row): the
  // other lines never subscribe to it, so a session update wakes no line but its own.
  const child = row.subagents?.[0]?.child;
  return child ? <SubsessionDoneLine row={row} child={child} /> : <DoneLine row={row} />;
}

function SubsessionDoneLine({ row, child }: { row: AcpmuxRow; child: string }) {
  return <DoneLine row={row} child={useSubsessionInfo(child)} />;
}

/// `child`: a sub-session's own session row, where acpmux keeps its retry and its chat's title.
function DoneLine({
  row,
  child,
}: {
  row: AcpmuxRow;
  child?: SessionRetryFields & Partial<Pick<SubsessionInfo, "name" | "sessionId" | "title">>;
}) {
  const t = useT();
  const nav = useContext(SubagentNavContext);
  const pane = useContext(SubagentPaneContext);
  const affordance = useContext(RetryAffordanceContext);
  // The chat's harness: a subagent of another family draws its mark, one of the chat's own draws the
  // subagent mark in its tone, as the tray does (AgentIdentity.tsx `foreignHarness`).
  const chatHarness = useContext(SubagentHarnessContext);
  // The badge look picks which subagents show their family mark (foreignHarness): read here, so a
  // change of the setting draws them again.
  const senderBadge = useSenderIconLook().badge;
  const actions = useContext(TurnActionsContext);
  const { restartSubagent, retryAgent, retryCapabilities } = actions;
  const agent = row.subagents?.[0];
  // acpmux starts a stopped one again from where it stopped (resumeState.ts): Resume, the control
  // every surface of a stopped helper shares (ResumeControl.tsx), its note kept until the row changes.
  const resumed = useResume(agent, actions, row.version);
  // A refusal's note lasts until the row changes. A Retry that went keeps the row's Retry disabled
  // until the row changes (acpmux's next word on it), so it can't go twice. One acpmux refuses
  // `retry.busy` (a turn runs) stays busy and is asked again on its own (``untilNotBusy``), never a
  // "try again shortly" for the person to click; the row going away stops it.
  const [note, setNote] = useState<{ version: number; key?: RetryNote; busy?: boolean }>();
  const stopAsking = useRef<() => void>(undefined);
  useEffect(() => () => stopAsking.current?.(), []);
  // How a failed line reads (failedLine.experiment.ts): the quiet grid by default.
  const [failedLook] = useState(() => experimentArm(failedLineLook));
  // Completed lines are compact by default; explicit report looks keep their existing behavior.
  const [reportArm] = useState(() => experimentArm(doneReportLook));
  const reportLook = useContext(DoneReportLookContext) ?? reportArm;
  const [reportOpen, setReportOpen] = useState(false);
  const reportId = useId();
  // A retry waits out the shared bound before the line says so (retryState.ts ``retryWords``).
  const connectionQuiet = useConnectionQuietKeys();
  const open = pane ?? nav;
  // The report whole while it shows (wholeReport.ts): `lastMessage` is only acpmux's preview.
  const shownReport = useWholeReport(
    agent?.state === "completed" ? agent : undefined,
    reportOpen || (reportLook === "preview" && agent?.state === "completed"),
  );
  if (!agent) return null;
  // The row's retry, as every surface reads it (retryState.ts ``subagentRetry``).
  const phase = subagentRetry(agent, retryCapabilities, child);
  const waiting = phase.kind === "retrying" ? phase.retry : undefined;
  // A lost helper that can resume already has its one recovery control.
  const action = !resumed.offered && retryAgent && phase.kind === "failed" ? phase.action : undefined;
  // What it was asked to do (Claude's Agent `description`) first, as the running tray names it;
  // then its name, its prompt's first line, its kind; "Subagent" only when nothing names it. A
  // task that is only acpmux's placeholder ("Workflow", "Agent") keeps the name a run gave it. A
  // retrying line keeps its short name, so its "Retrying (2/4) …" is never cut behind a long task.
  // A sub-session's own chat names it (its title, else its name) before the bare "Subagent": its
  // fold record often names nothing once it ends (Leo, 2026-11-03, on a finished line that read
  // "Subagent").
  const childName =
    child?.sessionId !== undefined && child.name !== undefined
      ? subsessionName({ sessionId: child.sessionId, name: child.name, title: child.title })
      : child?.title?.trim() || undefined;
  const name =
    waiting || PLACEHOLDER_TASKS.has(agent.task ?? "")
      ? subagentDisplayName(t, agent, childName)
      : subagentTaskLabel(t, agent, childName);
  const compact = reportLook === "compact" && agent.state === "completed" && !waiting;
  const labelKey = compact ? "subagents.finishedLine" : (DONE_LABEL[agent.state] ?? DONE_LABEL.completed!);
  const label = t(labelKey, { name });
  const reasonKey = agent.state === "cancelled" && agent.stopReason ? STOP_REASON_LABEL[agent.stopReason] : undefined;
  // Its own time once ended; none when its start and end were stamped at one moment.
  // None when its start is unknown (subagent.ts `startUnknown`).
  const time = agent.startUnknown ? undefined : spanDuration(t, elapsed(agent, agent.endedAt ?? row.at));
  // A sub-session's failure is on its own session row.
  const error = agent.state === "failed" ? (agent.error ?? child?.error) : undefined;
  // While acpmux retries it, or settles whether it will, Restart would run it a second time.
  // acpmux starts a stopped one again from where it stopped (resumeState.ts): Resume, not Restart.
  const restart =
    !resumed.offered && restartSubagent && canRestart(agent) && phase.kind !== "retrying" && phase.kind !== "settling"
      ? restartSubagent
      : undefined;
  const refused = spawnRefused(agent);
  const controls = doneLineControls({
    retry: action !== undefined,
    restart: restart !== undefined,
    affordance,
    refused,
  });
  const waitingText = retryWords(t, waiting, subagentRetryKey(agent), connectionQuiet);
  const head = waitingText
    ? [name, waitingText]
    : [
        label,
        ...(reasonKey ? [t(reasonKey)] : []),
        ...(phase.kind === "failed" && phase.gaveUp ? [t("retry.retriedOut", { of: phase.gaveUp.of })] : []),
      ];
  // Why it failed, as acpmux recorded it, last: the line cuts it first.
  const parts = [...head, ...(error && !waiting ? [error] : [])];
  const [before, after = ""] = t(labelKey, { name: "\u0000" }).split("\u0000");
  // The duration is the trailing column's, never part of the sentence; the tooltip and the
  // button's name still read the whole line with it.
  const whole = (waiting ? parts : [...head, ...(time ? [time] : []), ...(error ? [error] : [])]).join(" · ");
  const shown = note?.version === row.version ? note : undefined;
  const openLabel = t("subagents.open", { name });
  // A failed line in the quiet looks (Leo, 2026-11-03: "this ui is pretty awkward looking"): its
  // title in plain text, its reason after it in red and a red dot on its mark (cmux#54927); the
  // grid arm also lines its columns up from row to row: mark | title, reason | Retry | time.
  const failed = agent.state === "failed" && !waiting;
  const report = waiting ? undefined : doneReport(agent);
  const localReport = !open && compact && report !== undefined;
  const disclose = report !== undefined && reportLook === "disclosure";
  const preview = report !== undefined && reportLook === "preview";
  const look = failed ? failedLook : undefined;
  const quiet = look === "grid" || look === "quiet";
  const reasonParts: string[] = [];
  if (phase.kind === "failed" && phase.gaveUp) reasonParts.push(t("retry.retriedOut", { of: phase.gaveUp.of }));
  if (error) reasonParts.push(shortReason(error));
  const reason = reasonParts.join(" · ") || t("subagents.state.failed");
  // The quiet line opens the subagent's view from anywhere on it, as a tool row opens.
  const quietOpen = quiet ? open : undefined;
  const run = () => {
    if (!retryAgent || shown?.busy) return;
    setNote({ version: row.version, busy: true });
    stopAsking.current?.();
    const asked = untilNotBusy(() => retryAgent(agent));
    stopAsking.current = asked.stop;
    void asked.answer.then(
      (key) => setNote(key ? { version: row.version, key } : { version: row.version, busy: true }),
      () => setNote({ version: row.version, key: "retry.failed" }),
    );
  };
  const restartButton = restart && controls.line.includes("restart") && (
    <Described text={t("subagents.restartDetail")}>
      {(described) => (
        <button
          {...described}
          type="button"
          className="cv-iconbtn cv-iconbtn--compact cv-subagent-restart"
          aria-label={t("subagents.restart")}
          title={t("subagents.restart")}
          onClick={() => restart(agent)}
        >
          <Retry size={14} />
        </button>
      )}
    </Described>
  );
  // Resume where acpmux can start it again, else Restart: one control on the line.
  const lineButton = resumed.button || restartButton;
  // A finished line with its report is the one message row (conversation/AgentMessageRow.tsx), as a
  // send and a received message are: "Subagent finished: <name>", the subagent's mark, the report's
  // first line, and the same card that opens to the whole report as Markdown (Leo, 2026-11-07: "with
  // the sub-agent conclusions ... They should look basically the same as the other ones"). The name
  // opens the agent's view, as the line did; the line opens the report.
  if (refused)
    return (
      <div className="cv-tools">
        <TranscriptActivityRowShell
          className="cv-tool cv-subagent-done-row"
          attributes={{ "data-state": "failed", "data-look": "quiet", "data-refused": "" }}
        >
          <div
            className="cv-tool cv-bgtask cv-subagent-done"
            data-state="failed"
            aria-label={error ? `${name} · ${error}` : `${name} · ${reason}`}
          >
            <span className="cv-tool__icon">
              <AgentIdentity
                harness={foreignHarness(agent.harness, chatHarness, senderBadge)}
                tone={agentTone(agent.id)}
                size={16}
                fallback={SUBAGENT_FALLBACK}
              />
              <FailedMark />
            </span>
            {/* No tooltip: it drew over the next row (cmux#52916); the whole reason is in the name. */}
            <span className="cv-tool__text cv-subagent-failed__text">
              <span className="cv-subagent-failed__title">{name}</span>
              <span className="cv-subagent-failed__reason">{reason}</span>
            </span>
          </div>
        </TranscriptActivityRowShell>
      </div>
    );
  if (disclose)
    return (
      <div className="cv-tools">
        <AgentMessageRow
          direction="report"
          className="cv-subagent-done-row cv-subagent-report-row"
          attributes={{ "data-state": agent.state }}
          lineClassName="cv-subagent-done"
          lineAttributes={{ "data-state": agent.state }}
          icon={
            <AgentIdentity
              harness={foreignHarness(agent.harness, chatHarness, senderBadge)}
              tone={agentTone(agent.id)}
              size={16}
              fallback={SUBAGENT_FALLBACK}
            />
          }
          sentence={`${before}\u0000${after}`}
          name={name}
          nameTitle={whole}
          {...(open && { onOpenName: () => open(agent.id), openNameLabel: t("subagents.open", { name }) })}
          // The row's own chip, with the subagent's preview on it (SubagentPreview.tsx).
          nameSlot={
            <SubagentChipPreview agent={agent} name={name}>
              <AgentTag
                name={name}
                className="cv-agentmsg__name cv-recipient"
                ariaLabel={open ? t("subagents.open", { name }) : undefined}
                onClick={open && (() => open(agent.id))}
              />
            </SubagentChipPreview>
          }
          preview={messagePreview(report ?? "")}
          label={t(reportOpen ? "subagents.report.hide" : "subagents.report.show")}
          open={reportOpen}
          onToggle={() => setReportOpen((value) => !value)}
          meta={agent.reaction ? <ReactionMark reaction={agent.reaction} /> : undefined}
          time={time}
          actions={lineButton ? <span className="cv-subagent-done__actions">{lineButton}</span> : undefined}
          body={
            <div className="cv-subagent-done__report">
              {shownReport && (
                <WholeReportBody
                  report={shownReport}
                  className="cv-subagent-done__markdown selectable"
                  onOpenView={open && (() => open(agent.id))}
                />
              )}
            </div>
          }
        />
      </div>
    );
  const inline = action && controls.line.includes("retry") && (
    <button
      type="button"
      className={affordance === "link" ? "cv-subagent-retry-link" : "cv-subagent-retry"}
      disabled={shown?.busy}
      onClick={run}
    >
      {affordance === "button" && <Retry size={12} />}
      {/* retry-prompt-ok: runs the failed subagent again, a paid model run with side effects. */}
      {t("retry.action")}
    </button>
  );
  return (
    <div className="cv-tools">
      <TranscriptActivityRowShell
        className="cv-tool cv-subagent-done-row ui-reveal-host"
        // The pointer's wider target: its trailing time and chevron open the view too.
        onClick={quietOpen ? headerToggleClick(() => quietOpen(agent.id)) : undefined}
        attributes={{
          "data-reveal-overlap": "",
          "data-state": waiting ? "retrying" : agent.state,
          ...(look && { "data-look": look }),
          ...(compact && { "data-report-look": "compact" }),
          // Its sentence ends on the name chip: the clip box keeps the chip's end pad (SubagentDoneLine.css).
          ...(!quiet && !after && parts.length < 2 && { "data-name-ends": "" }),
        }}
      >
        {/* A quiet failed line that opens the view is that control, edge to edge, and lifts as
            every tool row does (cmux#52916); any other line is no control itself: only its name
            opens the view (the chip below). */}
        <LineControl
          className="cv-tool cv-bgtask cv-subagent-done cv-agent-activity__control"
          data-state={waiting ? "retrying" : agent.state}
          {...(agent.stopReason && { "data-reason": agent.stopReason })}
          aria-label={whole}
          onOpen={quietOpen ? () => quietOpen(agent.id) : undefined}
        >
          <span className="cv-tool__icon">
            <AgentIdentity
              harness={foreignHarness(agent.harness, chatHarness, senderBadge)}
              tone={agentTone(agent.id)}
              size={16}
              fallback={SUBAGENT_FALLBACK}
            />
            {failed && quiet && <FailedMark />}
          </span>
          {quiet ? (
            // What it was asked to do and why it failed, in the line itself: no chip, no ring and
            // no hover card over the row above (cmux#52916, on "Subagent  Failed" with a ringed
            // chip and a "Failed · 0s" card). No tooltip either, not even for a cut failure: it drew
            // over the next row. The whole failure is in the button's name and in the view it opens.
            <span className="cv-tool__text cv-subagent-failed__text ui-reveal-text">
              <span className="cv-subagent-failed__title">{name}</span>
              {reason && <span className="cv-subagent-failed__reason">{reason}</span>}
            </span>
          ) : (
            /* tooltip-allow: the line is cut at the pane's width; its whole text, the failure included */
            <span className="cv-tool__text cv-agent-activity__sentence ui-reveal-text" title={whole}>
              {!waiting && before}
              <SubagentChipPreview agent={agent} name={name}>
                <AgentTag
                  name={name}
                  ariaLabel={localReport ? name : openLabel}
                  onClick={localReport ? () => setReportOpen((value) => !value) : open && (() => open(agent.id))}
                  attributes={
                    localReport
                      ? { "aria-expanded": String(reportOpen), "aria-controls": reportOpen ? reportId : undefined }
                      : undefined
                  }
                />
              </SubagentChipPreview>
              {!waiting && after}
              {/* Its own box, cut before the chip (subagents.css): the reason and failure go first. */}
              {parts.length > 1 && (
                <span className="cv-subagent-done__suffix">{` · ${parts.slice(1).join(" · ")}`}</span>
              )}
            </span>
          )}
        </LineControl>
        <span className="cv-tool__trail cv-subagent-done__trail cv-agent-activity__trail">
          {/* The hover-only controls (Retry, Resume or Restart, ⋯) sit just before the time and lie
              over the words' end when the words reach them, never in a column of their own: at rest
              the words run to the time, and on hover they fade out under the controls as the controls
              come in (ui/motion .ui-reveal-text; Leo, 2026-11-24: "you're early ellipsis-ing because
              of a button that doesnt even always show"). */}
          {(inline || lineButton || controls.menu.length > 0) && (
            <span className="cv-subagent-done__controls ui-reveal" ref={revealControls}>
              {inline}
              {(lineButton || controls.menu.length > 0) && (
                <span className="cv-subagent-done__actions">
                  {lineButton}
                  {action && controls.menu.includes("retry") && (
                    <Menu>
                      <MenuButton
                        className="cv-iconbtn cv-iconbtn--compact"
                        data-menu="subagent-done"
                        label={t("retry.menu")}
                        title={t("retry.menu")}
                        aria-haspopup="menu"
                      >
                        <Icon name="action.more" size={14} />
                      </MenuButton>
                      <MenuPopup side="bottom" align="end" className="acpmux-quick-menu" label={t("retry.menu")}>
                        {/* The row's one Retry, here only when the line has none (`doneLineControls`).
                            retry-prompt-ok: runs the failed subagent again, a paid model run with side effects. */}
                        <MenuItem className="acpmux-quick-item" onSelect={run}>
                          {t("retry.action")}
                        </MenuItem>
                      </MenuPopup>
                    </Menu>
                  )}
                </span>
              )}
            </span>
          )}
          {/* A refusal's note is the row's state, not a hover control: it takes room only while it
              shows, before the time, so the controls before the trail never lie over it. */}
          {shown?.key && <output className="cv-subagent-done__note">{t(shown.key)}</output>}
          {resumed.note}
          <ReactionMark reaction={agent.reaction} />
          {!waiting && time && <span className="cv-command__meta cv-subagent-done__time">{time}</span>}
        </span>
        {agent.state !== "completed" && (
          <span
            className={`cv-tool__chevron cv-subagent-done__chevron cv-agent-activity__chevron ui-reveal-under${open ? "" : " is-idle"}`}
            aria-hidden
          >
            <ChevronRight size={14} />
          </span>
        )}
      </TranscriptActivityRowShell>
      {localReport && reportOpen && shownReport && (
        <div id={reportId} className="cv-subagent-done__report">
          <WholeReportBody report={shownReport} className="cv-subagent-done__markdown selectable" />
        </div>
      )}
      {preview && shownReport && <ReportPreview report={shownReport} onOpenView={open && (() => open(agent.id))} />}
    </div>
  );
}

/// The preview arm: the report's first two lines always under the line, Show more opening the rest
/// (capped as an opened report is). Show more appears only when the cut hides lines.
function ReportPreview({ report, onOpenView }: { report: WholeReport; onOpenView?: () => void }) {
  const text = report.text;
  const t = useT();
  const [open, setOpen] = useState(false);
  const [long, setLong] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  const id = useId();
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node || open) return;
    const doc = node.ownerDocument;
    let active = true;
    let pending = false;
    let lastLong: boolean | undefined;
    const readLong = () => {
      if (node.clientHeight <= 0) return undefined;
      return node.scrollHeight - node.clientHeight > 1;
    };
    if (isPageHidden(doc)) {
      pending = true;
    } else {
      const initial = readLong();
      if (initial !== undefined) {
        lastLong = initial;
        setLong(initial);
      }
    }
    // Stops with the effect: the cleanup unsubscribes when the text changes, it opens or unmounts.
    let observing = false;
    const stopResize = observeElementResize(node, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const next = readLong();
      if (next === undefined || next === lastLong) return;
      lastLong = next;
      const apply = () => {
        if (active) setLong(next);
      };
      return observing ? () => flushSync(apply) : apply;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pending || !active) return;
      pending = false;
      const next = readLong();
      if (next !== undefined && next !== lastLong) {
        lastLong = next;
        flushSync(() => setLong(next));
      }
    }, doc);
    return () => {
      active = false;
      stopResize();
      stopVisibility();
    };
  }, [text, open]);
  return (
    <div className="cv-subagent-done__report">
      <div
        ref={ref}
        id={id}
        className="cv-subagent-done__markdown selectable"
        data-cut={open ? undefined : true}
        data-more={long && !open ? true : undefined}
      >
        <Markdown commits="quiet">{text}</Markdown>
      </div>
      {(long || open || report.cut) && (
        <button
          type="button"
          className="cv-subagent-done__more"
          aria-expanded={open}
          aria-controls={id}
          onClick={() => {
            // Opening a preview that is only part of the report reads the rest too (wholeReport.ts).
            // Only the subagent's view holds the rest: Show more opens it.
            if (!open && report.cut && report.away && onOpenView) return onOpenView();
            if (!open && report.cut && !report.away) report.more();
            setOpen((value) => !value);
          }}
        >
          {t(open ? "message.less" : "message.more")}
        </button>
      )}
    </div>
  );
}

/// A done line's words: a button that opens the subagent's view when `onOpen` is given, else a
/// plain box (its name chip is then the control).
function LineControl({
  onOpen,
  children,
  ...attributes
}: {
  onOpen?: () => void;
  children: ReactNode;
  className: string;
  "aria-label": string;
  "data-state": string;
  "data-reason"?: string;
}) {
  return onOpen ? (
    <button type="button" {...attributes} onClick={onOpen}>
      {children}
    </button>
  ) : (
    <div {...attributes}>{children}</div>
  );
}

/// The failure's own glyph on the corner of a failed subagent's mark, as a status badge: the mark is
/// its harness's glyph, which takes no text color. A bare red dot stood there before (cmux#55191) and
/// read as a stray dot left of the line (Leo, 2026-11-25: "dot on left weird").
function FailedMark() {
  return (
    <span className="cv-subagent-done__failed-mark" aria-hidden="true">
      <Icon name="status.error" size={12} />
    </span>
  );
}
