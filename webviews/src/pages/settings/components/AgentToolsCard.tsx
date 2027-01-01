// Settings > Agents > Agents on This Mac & Use Outside cmux, under the `agents.cmuxMcp` row:
// shows each coding agent found on this Mac and whether it receives cmux's MCP tools when started
// inside cmux, plus clean per-agent commands with copy confirmation for running agents outside cmux.
import { useCallback, useEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { useCardMemory, useStore } from "../context";
import type { AgentToolsCardRow, AgentToolsCardRun, AgentToolsCardState } from "../ops";
import { t } from "../strings";

const MANUAL_CLAUDE_RE = /^claude\b/i;
const MANUAL_CODEX_RE = /^codex\b/i;
const MANUAL_CURSOR_RE = /^cursor\b/i;
const MANUAL_GEMINI_RE = /^gemini\b/i;

function parseManualAgent(line: string): { id: string | null; label: string } {
  const trimmed = line.trim();
  if (MANUAL_CLAUDE_RE.test(trimmed)) return { id: "claude", label: "Claude Code" };
  if (MANUAL_CODEX_RE.test(trimmed)) return { id: "codex", label: "Codex" };
  if (MANUAL_CURSOR_RE.test(trimmed)) return { id: "cursor", label: "Cursor" };
  if (MANUAL_GEMINI_RE.test(trimmed)) return { id: "gemini", label: "Gemini CLI" };
  let end = trimmed.length;
  for (let i = 0; i < trimmed.length; i += 1) {
    const code = trimmed.charCodeAt(i);
    if (code === 32 || code === 9 || code === 10 || code === 13) {
      end = i;
      break;
    }
  }
  return { id: null, label: end > 0 ? (end < trimmed.length ? trimmed.slice(0, end) : trimmed) : "Terminal" };
}

function statusPillFor(state: AgentToolsCardRow["state"]): { status: string; label: string; warn: boolean } {
  if (state === "terminals") return { status: "success", label: "Active in cmux", warn: false };
  if (state === "failed") return { status: "warning", label: t("settingsWindow.agentTools.state.failed"), warn: true };
  return { status: "quiet", label: t("settingsWindow.agentTools.state.ready"), warn: false };
}

export function AgentToolsCard() {
  const store = useStore();
  const [state, setState] = useCardMemory<AgentToolsCardState>("agentTools");
  const [busy, setBusy] = useState(false);
  const [copiedLine, setCopiedLine] = useState<string | null>(null);
  const copyCleanup = useRef<(() => void) | null>(null);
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
      if (!isPageHidden(document) && read.current) {
        void store.runAgentTools({ action: "refresh" }).then((next) => {
          if (next) setState(next);
        });
      }
    };
    window.addEventListener("focus", onReturn);
    const stopVisibility = subscribePageVisibilityWake(onReturn);
    return () => {
      window.removeEventListener("focus", onReturn);
      stopVisibility();
      copyCleanup.current?.();
      copyCleanup.current = null;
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
    copyCleanup.current?.();
    copyCleanup.current = null;
    const start = Date.now();
    const dueAt = start + 1800;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const finish = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      if (copyCleanup.current === cleanup) copyCleanup.current = null;
      setCopiedLine((current) => (current === line ? null : current));
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        finish();
        return;
      }
      // timeout: reset Copied label on manual agent command; hibernates while hidden.
      timer = setTimeout(() => {
        timer = undefined;
        finish();
      }, left);
    };
    const cleanup = () => {
      done = true;
      clear();
      unsubscribe();
    };
    copyCleanup.current = cleanup;
    if (!isPageHidden()) arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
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

      {manual.length > 0 && (
        <section className="group" data-agent-tools-manual="">
          <h3 className="group-title">Use cmux Tools Outside cmux</h3>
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
        </section>
      )}
    </div>
  );
}
