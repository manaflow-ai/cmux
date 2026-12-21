// Settings > Agents > Agents on This Mac & Use Outside cmux, under the `agents.cmuxMcp` row:
// shows each coding agent found on this Mac and whether it receives cmux's MCP tools when started
// inside cmux, plus clean per-agent commands with copy confirmation for running agents outside cmux.
import { useCallback, useEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { useCardMemory, useSettingsRouter, useStore } from "../context";
import { sectionHref } from "../router";
import type { AgentToolsCardRow, AgentToolsCardRun, AgentToolsCardState } from "../ops";
import { t } from "../strings";

function parseManualAgent(line: string): { id: string | null; label: string } {
  const trimmed = line.trim();
  if (/^claude\b/i.test(trimmed)) return { id: "claude", label: "Claude Code" };
  if (/^codex\b/i.test(trimmed)) return { id: "codex", label: "Codex" };
  if (/^cursor\b/i.test(trimmed)) return { id: "cursor", label: "Cursor" };
  if (/^gemini\b/i.test(trimmed)) return { id: "gemini", label: "Gemini CLI" };
  const cmd = trimmed.split(/\s+/)[0] ?? "Terminal";
  return { id: null, label: cmd };
}

function statusPillFor(state: AgentToolsCardRow["state"]): { status: string; label: string; warn: boolean } {
  if (state === "terminals") return { status: "success", label: "Active in cmux", warn: false };
  if (state === "failed") return { status: "warning", label: t("settingsWindow.agentTools.state.failed"), warn: true };
  return { status: "quiet", label: t("settingsWindow.agentTools.state.ready"), warn: false };
}

export function AgentToolsCard() {
  const store = useStore();
  const router = useSettingsRouter();
  const [state, setState] = useCardMemory<AgentToolsCardState>("agentTools");
  const [busy, setBusy] = useState(false);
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
    [store, setState],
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
  }, [store, setState]);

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

  const rows = state?.rows ?? [];
  const manual = state?.manual ?? [];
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
        ) : rows.length === 0 ? (
          <div className="rows">
            <div className="row">
              <div className="empty" data-agent-tools-none="">
                {t("settingsWindow.agentTools.none")}
              </div>
            </div>
          </div>
        ) : (
          <div className="rows">
            {rows.map((row) => {
              const pill = statusPillFor(row.state);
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
                        className={pill.warn ? "agent-tools-status badge-warning" : "agent-tools-status"}
                        data-status={pill.status}
                      >
                        {pill.status === "success" && (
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
                        )}
                        {pill.label}
                      </span>
                    </div>
                  </div>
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
          </div>
        )}

        {state?.failed && <div className="row-error">{t("settingsWindow.agentTools.failed")}</div>}
        {state?.note && (
          <div className="row-error" data-agent-tools-note="">
            {state.note}
          </div>
        )}
      </section>

      <section className="group" data-agent-tools-pointer="">
        <div className="row-help agent-tools-pointer">
          <span>{t("settingsWindow.terminalMcp.pointer.text")}</span>
          <Button
            type="button"
            variant="subtle"
            size="sm"
            className="button"
            data-agent-tools-action="terminalAgents"
            onClick={() => void router.history.push(sectionHref("agents", "agents.terminalMcp"))}
          >
            {t("settingsWindow.terminalMcp.pointer.button")}
          </Button>
        </div>
      </section>

      {/* The manual lines stay, secondary: the terminal-agents card connects them in one click. */}
      {manual.length > 0 && (
        <details className="group" data-agent-tools-manual="">
          <summary className="group-title cursor-default select-none">Use cmux Tools Outside cmux</summary>
          <p className="accounts-sec-desc">Run a command in your terminal to connect agents started outside cmux.</p>
          <div className="rows">
            {manual.map((line) => {
              const agent = parseManualAgent(line);
              const isCopied = copiedLine === line;
              return (
                <div key={line} className="row agent-tools-manual-row">
                  <div className="agent-tools-manual-head">
                    <div className="agent-tools-manual-agent">
                      {agent.id && (
                        <span className="agent-tools-mini-icon" aria-hidden="true">
                          <AgentMark agent={agent.id} size={16} />
                        </span>
                      )}
                      <span className="row-title">{agent.label}</span>
                    </div>
                    <Button
                      type="button"
                      variant="subtle"
                      size="sm"
                      className={isCopied ? "button agent-tools-copied" : "button"}
                      data-agent-tools-action="copy"
                      onClick={() => copyCommand(line)}
                    >
                      {isCopied ? "Copied" : t("settingsWindow.agentTools.manual.copy")}
                    </Button>
                  </div>
                  <code className="agent-tools-code font-mono selectable" data-agent-tools-manual-line="">
                    {line}
                  </code>
                </div>
              );
            })}
          </div>
        </details>
      )}
    </div>
  );
}
