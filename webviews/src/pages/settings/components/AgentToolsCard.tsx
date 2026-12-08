// Settings > Agents > Agents on This Mac, under the `agents.cmuxMcp` row: one list of every coding
// agent cmux knows (`cmux setup mcp`, from cmux's harness registry, so a new harness shows here on
// its own), whether each gets cmux's MCP tools when cmux starts it, and, behind its own disclosure,
// the line that gives it cmux's tools when it starts outside cmux (Copy), or why it has none.
// Agents not on this Mac stay behind Show All Agents.
import { useCallback, useEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { useCardMemory, useStore } from "../context";
import type { AgentToolsCardRow, AgentToolsCardRun, AgentToolsCardState } from "../ops";
import { t } from "../strings";

type Pill = { status: "success" | "warning" | "quiet"; label: string };

function statusPillFor(row: AgentToolsCardRow): Pill {
  switch (row.state) {
    case "terminals":
      return {
        status: "success",
        label: row.chatsOnly
          ? t("settingsWindow.agentTools.state.activeChats")
          : t("settingsWindow.agentTools.state.active"),
      };
    case "failed":
      return { status: "warning", label: t("settingsWindow.agentTools.state.failed") };
    case "notInstalled":
      return { status: "quiet", label: t("settingsWindow.agentTools.state.notInstalled") };
    case "noTools":
      return { status: "quiet", label: t("settingsWindow.agentTools.state.noTools") };
    default:
      return { status: "quiet", label: t("settingsWindow.agentTools.state.ready") };
  }
}

/** A host from before each row carried its line sent them in one list: give each row its own. */
function withLines(rows: AgentToolsCardRow[], manual: string[] | undefined): AgentToolsCardRow[] {
  if (!manual?.length || rows.some((row) => row.manual !== undefined)) return rows;
  return rows.map((row) => ({
    ...row,
    manual: manual.find((line) => line.trim().split(/\s+/)[0] === row.id) ?? null,
  }));
}

function CheckIcon() {
  return (
    <svg
      className="agent-tools-check"
      width="14"
      height="14"
      viewBox="0 0 14 14"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.75"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M2.8 7.4 5.7 10.3 11.2 4.2" />
    </svg>
  );
}

function Chevron() {
  return (
    <svg
      className="bg-shelf-chevron"
      width="12"
      height="12"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.65"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="m4.2 6.2 3.8 3.8 3.8-3.8" />
    </svg>
  );
}

export function AgentToolsCard() {
  const store = useStore();
  const [state, setState] = useCardMemory<AgentToolsCardState>("agentTools");
  const [busy, setBusy] = useState(false);
  const [showAll, setShowAll] = useState(false);
  const [open, setOpen] = useState<ReadonlySet<string>>(() => new Set());
  const [copiedLine, setCopiedLine] = useState<string | null>(null);
  const copyTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  // One read when the card first mounts (it writes nothing).
  const read = useRef(false);
  const mounted = useCallback(
    (node: HTMLElement | null) => {
      if (!node || read.current) return;
      read.current = true;
      void store.runAgentTools({ action: "refresh" }).then(setState);
    },
    [store],
  );
  // Re-check when returning from an external terminal after running a manual command.
  useEffect(() => {
    const onReturn = () => {
      if (document.visibilityState === "visible" && read.current) {
        void store.runAgentTools({ action: "refresh" }).then((next) => {
          if (next) setState(next);
        });
      }
    };
    window.addEventListener("focus", onReturn);
    document.addEventListener("visibilitychange", onReturn);
    return () => {
      window.removeEventListener("focus", onReturn);
      document.removeEventListener("visibilitychange", onReturn);
      if (copyTimer.current) clearTimeout(copyTimer.current);
    };
  }, [store]);

  const run = (gesture: AgentToolsCardRun) => {
    setBusy(true);
    void store
      .runAgentTools(gesture)
      .then((next) => {
        if (next) setState(next);
      })
      .finally(() => setBusy(false));
  };

  const copyCommand = (line: string) => {
    void store.copy(line);
    setCopiedLine(line);
    if (copyTimer.current) clearTimeout(copyTimer.current);
    copyTimer.current = setTimeout(() => {
      setCopiedLine((current) => (current === line ? null : current));
    }, 1800);
  };

  const toggle = (id: string) =>
    setOpen((current) => {
      const next = new Set(current);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });

  const rows = withLines(state?.rows ?? [], state?.manual);
  const installed = rows.filter((row) => row.installed !== false);
  const hidden = rows.length - installed.length;
  const shown = showAll ? rows : installed;
  const on = state?.choice !== "off";
  const working = busy || (state?.applying ?? false);

  return (
    <div className="agent-tools-wrap" data-card="agentTools" ref={mounted}>
      <section className="group">
        <div className="accounts-sec-head">
          <h3 className="group-title">{t("settingsWindow.agentTools.title")}</h3>
          {state?.loaded && !on && (
            <div className="accounts-buttons">
              <Button
                type="button"
                variant="solid"
                size="sm"
                className="button accounts-primary-btn"
                data-agent-tools-action="turnOn"
                disabled={working}
                onClick={() => run({ action: "turnOn" })}
              >
                {t("settingsWindow.agentTools.add")}
              </Button>
            </div>
          )}
        </div>
        <p className="accounts-sec-desc">Agents started inside cmux receive cmux tools automatically.</p>

        {state === null || !state.loaded ? (
          <div className="rows">
            <div className="row">
              <div className="row-help" data-agent-tools-checking="">
                {t("settingsWindow.agentTools.checking")}
              </div>
            </div>
          </div>
        ) : (
          <div className="rows">
            {installed.length === 0 && !showAll && (
              <div className="row">
                <div className="empty" data-agent-tools-none="">
                  {t("settingsWindow.agentTools.none")}
                </div>
              </div>
            )}
            {shown.map((row) => {
              const pill = statusPillFor(row);
              const hasOutside = Boolean(row.manual || row.manualNote);
              const expanded = open.has(row.id);
              const isCopied = row.manual != null && copiedLine === row.manual;
              return (
                <div
                  key={row.id}
                  className="row accounts-row"
                  data-agent-tools={row.id}
                  data-agent-tools-state={row.state}
                >
                  <div className="row-main">
                    <span className="accounts-service-icon" aria-hidden="true">
                      <AgentMark agent={row.id} size={20} />
                    </span>
                    <div className="row-label">
                      <div className="row-title">{row.name}</div>
                    </div>
                    <div className="row-control accounts-buttons">
                      <span
                        className={
                          pill.status === "warning" ? "agent-tools-status badge-warning" : "agent-tools-status"
                        }
                        data-status={pill.status}
                      >
                        {pill.status === "success" && <CheckIcon />}
                        {pill.label}
                      </span>
                    </div>
                  </div>
                  {hasOutside && (
                    <div className="agent-tools-outside">
                      <Button
                        bare
                        type="button"
                        className="devices-advanced-toggle"
                        aria-expanded={expanded}
                        data-agent-tools-action="outside"
                        onClick={() => toggle(row.id)}
                      >
                        <span>{t("settingsWindow.agentTools.outside")}</span>
                        <Chevron />
                      </Button>
                      {expanded &&
                        (row.manual ? (
                          <div className="agent-tools-manual-row" data-agent-tools-manual="">
                            <code className="agent-tools-code font-mono selectable" data-agent-tools-manual-line="">
                              {row.manual}
                            </code>
                            <Button
                              type="button"
                              variant="subtle"
                              size="sm"
                              className={isCopied ? "button agent-tools-copied" : "button"}
                              data-agent-tools-action="copy"
                              onClick={() => copyCommand(row.manual!)}
                            >
                              {isCopied
                                ? t("settingsWindow.agentTools.manual.copied")
                                : t("settingsWindow.agentTools.manual.copy")}
                            </Button>
                          </div>
                        ) : (
                          <div className="row-help" data-agent-tools-manual-note="">
                            {row.manualNote}
                          </div>
                        ))}
                    </div>
                  )}
                  {row.leftover && (
                    <div className="accounts-body accounts-body-flush agent-tools-leftover">
                      <div className="agent-tools-leftover-head">
                        <span className="row-help" data-agent-tools-leftover="">
                          {t("settingsWindow.agentTools.leftover")}
                        </span>
                        <Button
                          type="button"
                          danger
                          variant="ghost"
                          size="sm"
                          className="button accounts-ghost-danger"
                          data-agent-tools-action="removeLeftover"
                          disabled={working}
                          onClick={() => run({ action: "removeLeftover", id: row.id })}
                        >
                          {t("settingsWindow.agentTools.leftover.remove")}
                        </Button>
                      </div>
                      <code className="agent-tools-code font-mono selectable" data-agent-tools-leftover-line="">
                        {row.leftover}
                      </code>
                    </div>
                  )}
                </div>
              );
            })}
            {hidden > 0 && (
              <div className="row agent-tools-more-row">
                <Button
                  bare
                  type="button"
                  className="devices-advanced-toggle"
                  aria-expanded={showAll}
                  data-agent-tools-action="showAll"
                  onClick={() => setShowAll((value) => !value)}
                >
                  <span>
                    {showAll ? t("settingsWindow.agentTools.showInstalled") : t("settingsWindow.agentTools.showAll")}
                  </span>
                  <Chevron />
                </Button>
              </div>
            )}
          </div>
        )}

        {state?.failed && <div className="row-error">{t("settingsWindow.agentTools.failed")}</div>}
        {state?.note && (
          <div className="row-error" data-agent-tools-note="">
            {state.note}
          </div>
        )}
      </section>
    </div>
  );
}
