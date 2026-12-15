// Settings > Agents, first card: Use cmux in your terminal agents. Coding agents people run in a plain
// terminal (Claude Code, Codex, OpenCode, Gemini CLI, Cursor, Qwen Code) get the cmux MCP server
// (`cmux mcp serve`) in their own config in one click. The host runs the bundled
// `cmux --json mcp status|install|uninstall|verify` (`cmux.settings.terminalMcp.state|run`,
// SettingsTerminalAgentsMcp.swift); the CLI owns every write and never touches a `cmux` entry it did
// not write.
//
// Nothing is written without a click, and never before the person has seen the change: Connect… (and
// Connect All) first runs a dry-run install (`preview`) and opens a confirm panel with the unified diff
// of each file, Claude Code's `claude mcp add-json` line, and where the backup goes; only its Connect
// writes. After a write the card says when it takes effect and tests the entry (`verify`): the server
// as the agent's config runs it, its tools, and whether it reaches the running cmux.
//
// Two layouts (a new design gets two variants): `list` ships; `steps` (Detect, Review and connect,
// Test) is drawn in the gallery only (terminalMcp.gallery.ts).
import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { useCardMemory, useStore } from "../context";
import type { McpAgentRow, McpCheck, TerminalMcpRun, TerminalMcpState } from "../ops";
import { t } from "../strings";

export type TerminalMcpLayout = "list" | "steps";

/** The confirm panel open: one agent's (Connect…, Update…) or Connect All's. */
export type TerminalMcpConfirm = { kind: "one"; id: string } | { kind: "all"; ids: string[] } | null;

/** The card's own state around the host's: what is open and what the last click did. */
export type TerminalMcpUi = {
  confirm: TerminalMcpConfirm;
  /** The agent id (or "all") whose preview is being prepared. */
  preparing: string | null;
  /** A gesture runs. */
  working: boolean;
  /** The agents the last install connected: each shows the success line. */
  installed: string[];
  /** The command whose Copy was just clicked. */
  copied: string | null;
};

const IDLE_UI: TerminalMcpUi = { confirm: null, preparing: null, working: false, installed: [], copied: null };

export type TerminalMcpHandlers = {
  onConnect: (id: string) => void;
  onConnectAll: () => void;
  onConfirm: () => void;
  onCancel: () => void;
  onTest: (id: string) => void;
  onDisconnect: (id: string) => void;
  onCopy: (text: string) => void;
  onRefresh: () => void;
};

/** Each agent's mark (agent-session/shared/agentBrand); an unknown id draws AgentMark's fallback. */
const MARK: Record<string, string> = {
  "claude-code": "claude",
  codex: "codex",
  opencode: "opencode",
  gemini: "gemini",
  cursor: "cursor",
  qwen: "qwen",
};

const FOCUS = "agents.terminalMcp";

const connectable = (row: McpAgentRow) => row.state === "absent" || row.state === "outdated";
const blocked = (row: McpAgentRow) => row.state === "foreign" || row.state === "unreadable";

function Mark({ id, size = 16 }: { id: string; size?: number }) {
  return (
    <span className="accounts-mark" aria-hidden="true">
      <AgentMark agent={MARK[id] ?? id} size={size} />
    </span>
  );
}

/** A sentence with one value set in mono (a file path), wherever the translation puts `%@`. */
function WithCode({ text, value }: { text: string; value: string }) {
  const marker = "\u0000";
  const [before, after = ""] = text.split(marker);
  return (
    <>
      {before}
      <code className="font-mono selectable">{value}</code>
      {after}
    </>
  );
}

const sentence = (key: string) => t(key, "\u0000");

function CheckIcon() {
  return (
    <svg
      className="terminal-mcp-check-icon"
      width="12"
      height="12"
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

/** A unified diff, one line per span, added lines green and removed ones red. */
function DiffBlock({ diff }: { diff: string }) {
  const lines = diff.split("\n");
  return (
    <pre className="terminal-mcp-diff font-mono selectable" data-terminal-mcp-diff="">
      {/* visible-only-ok: one config entry's diff (a few lines, max-height scrolls), not a growing list. */}
      {lines.map((line, index) => {
        const kind =
          line.startsWith("+++") || line.startsWith("---")
            ? "meta"
            : line.startsWith("@@")
              ? "hunk"
              : line.startsWith("+")
                ? "add"
                : line.startsWith("-")
                  ? "del"
                  : "ctx";
        return (
          <span key={index} className="terminal-mcp-diff-line" data-diff={kind}>
            {line || " "}
            {"\n"}
          </span>
        );
      })}
    </pre>
  );
}

/** One agent's change: the file, its diff, Claude Code's CLI line when there is one, the backup. */
function PreviewBody({ state, id }: { state: TerminalMcpState; id: string }) {
  const preview = state.previews[id];
  if (!preview) return null;
  return (
    <>
      <div className="row-help terminal-mcp-wrap">
        <WithCode text={sentence("settingsWindow.terminalMcp.preview.file")} value={preview.file} />
      </div>
      <DiffBlock diff={preview.diff} />
      {preview.command && (
        <>
          <div className="row-help terminal-mcp-wrap">{t("settingsWindow.terminalMcp.preview.command")}</div>
          <code className="terminal-mcp-code font-mono selectable" data-terminal-mcp-command="">
            {preview.command}
          </code>
        </>
      )}
      <div className="row-help terminal-mcp-wrap" data-terminal-mcp-backup="">
        <WithCode text={sentence("settingsWindow.terminalMcp.preview.backup")} value={`${preview.file}.cmux-backup`} />
      </div>
    </>
  );
}

function ConfirmActions({
  ready,
  ui,
  on,
  label,
}: {
  ready: boolean;
  ui: TerminalMcpUi;
  on: TerminalMcpHandlers;
  label: string;
}) {
  return (
    <div className="terminal-mcp-actions">
      <Button
        type="button"
        variant="solid"
        size="sm"
        className="button accounts-primary-btn"
        data-terminal-mcp-action="confirm"
        disabled={!ready || ui.working}
        onClick={on.onConfirm}
      >
        {label}
      </Button>
      <Button
        type="button"
        size="sm"
        className="button"
        data-terminal-mcp-action="cancel"
        disabled={ui.working}
        onClick={on.onCancel}
      >
        {t("settingsWindow.terminalMcp.cancel")}
      </Button>
    </div>
  );
}

/** Connect…'s panel under its row. */
function ConfirmOne({
  state,
  ui,
  on,
  id,
}: {
  state: TerminalMcpState;
  ui: TerminalMcpUi;
  on: TerminalMcpHandlers;
  id: string;
}) {
  const preparing = ui.preparing === id && !state.previews[id];
  return (
    <div className="terminal-mcp-confirm" data-terminal-mcp-confirm={id}>
      {preparing ? (
        <div className="row-help">{t("settingsWindow.terminalMcp.preview.loading")}</div>
      ) : (
        <PreviewBody state={state} id={id} />
      )}
      <ConfirmActions
        ready={Boolean(state.previews[id])}
        ui={ui}
        on={on}
        label={t("settingsWindow.terminalMcp.confirm")}
      />
    </div>
  );
}

/** Connect All's panel: every file it changes, each diff behind its own disclosure. */
function ConfirmAll({
  state,
  ui,
  on,
  ids,
}: {
  state: TerminalMcpState;
  ui: TerminalMcpUi;
  on: TerminalMcpHandlers;
  ids: string[];
}) {
  const rows = state.agents.filter((row) => ids.includes(row.id));
  // An agent whose change was refused (its error shows in its section) is left out; the others
  // still connect.
  const ready = ui.preparing !== "all" && rows.some((row) => state.previews[row.id]);
  const writable = rows.filter((row) => state.previews[row.id]);
  return (
    <div className="terminal-mcp-confirm" data-terminal-mcp-confirm="all">
      <div className="row-help terminal-mcp-wrap">{t("settingsWindow.terminalMcp.all.title")}</div>
      {ui.preparing === "all" && <div className="row-help">{t("settingsWindow.terminalMcp.preview.loading")}</div>}
      {/* visible-only-ok: at most the six terminal agents cmux knows. */}
      {rows.map((row, index) => (
        <details key={row.id} className="terminal-mcp-all-item" open={index === 0} data-terminal-mcp-all-item={row.id}>
          <summary className="terminal-mcp-all-summary">
            <Mark id={row.id} />
            <span className="row-title">{row.name}</span>
            <code className="row-help font-mono">{state.previews[row.id]?.file ?? row.config}</code>
          </summary>
          <div className="terminal-mcp-all-body">
            <PreviewBody state={state} id={row.id} />
            {state.errors[row.id] && <div className="row-error selectable">{state.errors[row.id]}</div>}
          </div>
        </details>
      ))}
      <ConfirmActions
        ready={ready}
        ui={ui}
        on={on}
        label={t("settingsWindow.terminalMcp.connectAll", writable.length)}
      />
    </div>
  );
}

/** A verify's answer: connected with its tools and time, or the error with the fix. */
function CheckLine({ check }: { check: McpCheck | "running" }) {
  if (check === "running") {
    return (
      <div className="row-help" data-terminal-mcp-check="running">
        {t("settingsWindow.terminalMcp.check.running")}
      </div>
    );
  }
  if (check.ok && check.app) {
    return (
      <div className="terminal-mcp-ok" data-terminal-mcp-check="ok">
        <CheckIcon />
        {t("settingsWindow.terminalMcp.check.ok", check.tools, check.ms)}
      </div>
    );
  }
  const why = check.error ?? (check.app ? "" : t("settingsWindow.terminalMcp.check.noApp"));
  return (
    <div className="row-error selectable terminal-mcp-wrap" data-terminal-mcp-check={check.app ? "failed" : "noApp"}>
      <span>{t("settingsWindow.terminalMcp.check.failed", why)}</span>
      {!check.app && <span className="terminal-mcp-fix">{t("settingsWindow.terminalMcp.fix.app")}</span>}
    </div>
  );
}

function badge(row: McpAgentRow): { label: string; tone: "ok" | "quiet" | "warn" } {
  const label = t(`settingsWindow.terminalMcp.state.${row.state}`);
  if (row.state === "connected") return { label, tone: "ok" };
  if (row.state === "absent") return { label, tone: "quiet" };
  return { label, tone: "warn" };
}

function CopyButton({ text, ui, on }: { text: string; ui: TerminalMcpUi; on: TerminalMcpHandlers }) {
  return (
    <Button type="button" size="sm" className="button" data-terminal-mcp-action="copy" onClick={() => on.onCopy(text)}>
      {ui.copied === text ? t("settingsWindow.terminalMcp.copied") : t("settingsWindow.terminalMcp.copy")}
    </Button>
  );
}

function AgentRow({
  row,
  state,
  ui,
  on,
  showCheck,
}: {
  row: McpAgentRow;
  state: TerminalMcpState;
  ui: TerminalMcpUi;
  on: TerminalMcpHandlers;
  showCheck: boolean;
}) {
  const pill = badge(row);
  const busy = ui.working || ui.preparing !== null || state.busy !== null;
  const open = ui.confirm?.kind === "one" && ui.confirm.id === row.id;
  const check = state.checks[row.id];
  const installed = ui.installed.includes(row.id) && row.state === "connected";
  return (
    <div className="row accounts-row terminal-mcp-row" data-terminal-mcp={row.id} data-terminal-mcp-state={row.state}>
      <div className="row-main">
        <Mark id={row.id} />
        <div className="row-label">
          <div className="row-title">{row.name}</div>
          {row.cli && <div className="row-help font-mono selectable terminal-mcp-path">{row.cli}</div>}
          <div className="row-help font-mono selectable terminal-mcp-path">{row.config}</div>
        </div>
        <div className="row-control">
          <span
            className={pill.tone === "warn" ? "badge badge-warning terminal-mcp-badge" : "badge terminal-mcp-badge"}
            data-tone={pill.tone}
            data-terminal-mcp-badge=""
          >
            {pill.tone === "ok" && <CheckIcon />}
            {pill.label}
          </span>
          {connectable(row) && !open && (
            <Button
              type="button"
              size="sm"
              className="button"
              data-terminal-mcp-action={row.state === "outdated" ? "update" : "connect"}
              disabled={busy}
              onClick={() => on.onConnect(row.id)}
            >
              {t(`settingsWindow.terminalMcp.${row.state === "outdated" ? "update" : "connect"}`)}
            </Button>
          )}
          {row.state === "connected" && (
            <>
              <Button
                type="button"
                size="sm"
                className="button"
                data-terminal-mcp-action="test"
                disabled={busy || check === "running"}
                onClick={() => on.onTest(row.id)}
              >
                {t("settingsWindow.terminalMcp.test")}
              </Button>
              <Button
                type="button"
                size="sm"
                variant="ghost"
                className="button"
                data-terminal-mcp-action="disconnect"
                disabled={busy}
                onClick={() => on.onDisconnect(row.id)}
              >
                {t("settingsWindow.terminalMcp.disconnect")}
              </Button>
            </>
          )}
        </div>
      </div>
      {blocked(row) && (
        <div className="terminal-mcp-under">
          <div className="row-help terminal-mcp-wrap" data-terminal-mcp-why={row.state}>
            {t(`settingsWindow.terminalMcp.${row.state}.help`)}
          </div>
          {row.detail && <div className="row-help terminal-mcp-wrap selectable font-mono">{row.detail}</div>}
          <div className="row-help terminal-mcp-wrap" data-terminal-mcp-fix={row.state}>
            {t(`settingsWindow.terminalMcp.${row.state}.fix`)}
          </div>
        </div>
      )}
      {state.errors[row.id] && !(ui.confirm?.kind === "all") && (
        <div className="row-error selectable terminal-mcp-wrap" data-terminal-mcp-error={row.id}>
          {state.errors[row.id]}
        </div>
      )}
      {open && <ConfirmOne state={state} ui={ui} on={on} id={row.id} />}
      {installed && (
        <div className="terminal-mcp-ok terminal-mcp-wrap" data-terminal-mcp-installed={row.id}>
          <CheckIcon />
          <span>
            <WithCode text={sentence("settingsWindow.terminalMcp.installed")} value={row.config} />
            {row.detail ? ` ${row.detail.charAt(0).toUpperCase()}${row.detail.slice(1)}.` : ""}
          </span>
        </div>
      )}
      {showCheck && row.state === "connected" && check && <CheckLine check={check} />}
    </div>
  );
}

function UnlockIcon({ children }: { children: ReactNode }) {
  return (
    <svg
      width="14"
      height="14"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.4"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      {children}
    </svg>
  );
}

function UnlockItem({ id, children }: { id: string; children: ReactNode }) {
  return (
    <li className="terminal-mcp-unlock" data-terminal-mcp-unlock={id}>
      <span className="terminal-mcp-unlock-icon" aria-hidden="true">
        <UnlockIcon>{children}</UnlockIcon>
      </span>
      <span>{t(`settingsWindow.terminalMcp.unlocks.${id}`)}</span>
    </li>
  );
}

function Unlocks() {
  return (
    <div className="terminal-mcp-unlocks" data-terminal-mcp-unlocks="">
      <div className="row-title">{t("settingsWindow.terminalMcp.unlocks.title")}</div>
      <ul>
        <UnlockItem id="workspaces">
          <rect x="1.5" y="2.5" width="13" height="11" rx="2" />
          <path d="M8 2.5v11M4 6l1.5 1.5L4 9" />
        </UnlockItem>
        <UnlockItem id="browser">
          <circle cx="8" cy="8" r="6.5" />
          <path d="M1.5 8h13M8 1.5c2 2 2 11 0 13M8 1.5c-2 2-2 11 0 13" />
        </UnlockItem>
        <UnlockItem id="agents">
          <path d="M2 4.5A2 2 0 0 1 4 2.5h5a2 2 0 0 1 2 2v2.5a2 2 0 0 1-2 2H6l-2.5 2v-2H4a2 2 0 0 1-2-2Z" />
          <path d="M11 6.5h1a2 2 0 0 1 2 2V11a2 2 0 0 1-2 2v1.5L10 13H8.5" />
        </UnlockItem>
      </ul>
      <div className="row-help terminal-mcp-wrap">{t("settingsWindow.terminalMcp.inside")}</div>
    </div>
  );
}

function Footer({ state, ui, on }: { state: TerminalMcpState | null; ui: TerminalMcpUi; on: TerminalMcpHandlers }) {
  const manual = state?.manual || "cmux mcp install";
  // The check example names an agent this Mac has; a generic placeholder when none is found.
  const example = state?.agents.find((row) => row.state === "connected" || connectable(row))?.id ?? "AGENT";
  return (
    <div className="terminal-mcp-footer" data-terminal-mcp-footer="">
      <div className="row-title">{t("settingsWindow.terminalMcp.footer.title")}</div>
      <div className="row-help terminal-mcp-wrap">{t("settingsWindow.terminalMcp.footer.help")}</div>
      <div className="terminal-mcp-copy-line">
        <code className="terminal-mcp-code font-mono selectable" data-terminal-mcp-footer-command="">
          {manual}
        </code>
        <CopyButton text={manual} ui={ui} on={on} />
      </div>
      <div className="row-help terminal-mcp-wrap">
        {t("settingsWindow.terminalMcp.footer.check")} <code className="font-mono selectable">cmux mcp status</code>
        {" · "}
        <code className="font-mono selectable" data-terminal-mcp-verify-example="">
          cmux mcp verify {example}
        </code>
      </div>
    </div>
  );
}

function Summary({ state, ui, on }: { state: TerminalMcpState; ui: TerminalMcpUi; on: TerminalMcpHandlers }) {
  const detected = state.agents.filter((row) => row.state !== "notInstalled");
  const connected = detected.filter((row) => row.state === "connected").length;
  const toConnect = detected.filter(connectable);
  const busy = ui.working || ui.preparing !== null || state.busy !== null;
  return (
    <div className="terminal-mcp-summary" data-terminal-mcp-summary="">
      <span className="row-help" data-terminal-mcp-count={`${connected}/${detected.length}`}>
        {t("settingsWindow.terminalMcp.summary", connected, detected.length)}
      </span>
      {toConnect.length > 0 && ui.confirm?.kind !== "all" && (
        <Button
          type="button"
          variant="solid"
          size="sm"
          className="button accounts-primary-btn"
          data-terminal-mcp-action="connectAll"
          disabled={busy}
          onClick={on.onConnectAll}
        >
          {t("settingsWindow.terminalMcp.connectAll", toConnect.length)}
        </Button>
      )}
    </div>
  );
}

function NotFound({ state }: { state: TerminalMcpState }) {
  const names = state.agents.filter((row) => row.state === "notInstalled").map((row) => row.name);
  if (names.length === 0) return null;
  return (
    <div className="row-help terminal-mcp-wrap terminal-mcp-not-found" data-terminal-mcp-not-found="">
      {t("settingsWindow.terminalMcp.notFound", names.join(", "))}
    </div>
  );
}

function Empty({ on, loading }: { on: TerminalMcpHandlers; loading: boolean }) {
  return (
    <div className="terminal-mcp-empty" data-terminal-mcp-empty="">
      <div className="row-title">{t("settingsWindow.terminalMcp.empty.title")}</div>
      <div className="row-help terminal-mcp-wrap">{t("settingsWindow.terminalMcp.empty.help")}</div>
      <Button
        type="button"
        size="sm"
        className="button"
        data-terminal-mcp-action="refresh"
        disabled={loading}
        onClick={on.onRefresh}
      >
        {t("settingsWindow.terminalMcp.refresh")}
      </Button>
    </div>
  );
}

function Rows({
  rows,
  state,
  ui,
  on,
  showCheck,
}: {
  rows: McpAgentRow[];
  state: TerminalMcpState;
  ui: TerminalMcpUi;
  on: TerminalMcpHandlers;
  showCheck: boolean;
}) {
  return (
    <div className="rows" data-terminal-mcp-rows="">
      {/* visible-only-ok: at most the six terminal agents cmux knows. */}
      {rows.map((row) => (
        <AgentRow key={row.id} row={row} state={state} ui={ui} on={on} showCheck={showCheck} />
      ))}
    </div>
  );
}

function Step({
  n,
  id,
  title,
  done,
  children,
}: {
  n: number;
  id: string;
  title: string;
  done: boolean;
  children: ReactNode;
}) {
  return (
    <li className="terminal-mcp-step" data-terminal-mcp-step={id} data-done={done ? "true" : "false"}>
      <span className="terminal-mcp-step-num" aria-hidden="true">
        {done ? <CheckIcon /> : n}
      </span>
      <div className="terminal-mcp-step-body">
        <div className="row-title">{title}</div>
        {children}
      </div>
    </li>
  );
}

function StepsBody({ state, ui, on }: { state: TerminalMcpState; ui: TerminalMcpUi; on: TerminalMcpHandlers }) {
  const detected = state.agents.filter((row) => row.state !== "notInstalled");
  const connected = detected.filter((row) => row.state === "connected");
  const tested =
    connected.length > 0 &&
    connected.every((row) => {
      const check = state.checks[row.id];
      return check && check !== "running" && check.ok && check.app;
    });
  return (
    <ol className="terminal-mcp-steps">
      <Step n={1} id="detect" title={t("settingsWindow.terminalMcp.steps.detect")} done={detected.length > 0}>
        <div className="terminal-mcp-found">
          {detected.map((row) => (
            <span key={row.id} className="terminal-mcp-found-agent">
              <Mark id={row.id} size={14} />
              <span className="row-help">{row.name}</span>
            </span>
          ))}
        </div>
        <NotFound state={state} />
      </Step>
      <Step
        n={2}
        id="review"
        title={t("settingsWindow.terminalMcp.steps.review")}
        done={detected.length > 0 && connected.length === detected.length}
      >
        <Summary state={state} ui={ui} on={on} />
        {ui.confirm?.kind === "all" && <ConfirmAll state={state} ui={ui} on={on} ids={ui.confirm.ids} />}
        <Rows rows={detected} state={state} ui={ui} on={on} showCheck={false} />
      </Step>
      <Step n={3} id="test" title={t("settingsWindow.terminalMcp.steps.test")} done={tested}>
        {connected.length === 0 ? (
          <div className="row-help terminal-mcp-wrap">{t("settingsWindow.terminalMcp.steps.testNone")}</div>
        ) : (
          <div className="rows">
            {connected.map((row) => {
              const check = state.checks[row.id];
              return (
                <div key={row.id} className="row terminal-mcp-row" data-terminal-mcp-test={row.id}>
                  <div className="row-main">
                    <Mark id={row.id} />
                    <div className="row-label">
                      <div className="row-title">{row.name}</div>
                      {check ? (
                        <CheckLine check={check} />
                      ) : (
                        <div className="row-help">{t("settingsWindow.terminalMcp.steps.testIdle")}</div>
                      )}
                    </div>
                    <div className="row-control">
                      <Button
                        type="button"
                        size="sm"
                        className="button"
                        data-terminal-mcp-action="test"
                        disabled={ui.working || check === "running"}
                        onClick={() => on.onTest(row.id)}
                      >
                        {t("settingsWindow.terminalMcp.test")}
                      </Button>
                    </div>
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </Step>
    </ol>
  );
}

/** The card drawn from the host's state and the card's own; no store (the gallery draws it alone). */
export function TerminalAgentsMcpView({
  state,
  ui,
  on,
  layout = "list",
}: {
  state: TerminalMcpState | null;
  ui: TerminalMcpUi;
  on: TerminalMcpHandlers;
  layout?: TerminalMcpLayout;
}) {
  const detected = state?.agents.filter((row) => row.state !== "notInstalled") ?? [];
  let body: ReactNode;
  if (state === null) {
    body = (
      <div className="row-help" data-terminal-mcp-checking="">
        {t("settingsWindow.terminalMcp.checking")}
      </div>
    );
  } else if (state.problem) {
    body = null;
  } else if (detected.length === 0) {
    body = <Empty on={on} loading={state.loading} />;
  } else if (layout === "steps") {
    body = <StepsBody state={state} ui={ui} on={on} />;
  } else {
    body = (
      <>
        <Summary state={state} ui={ui} on={on} />
        {ui.confirm?.kind === "all" && <ConfirmAll state={state} ui={ui} on={on} ids={ui.confirm.ids} />}
        <Rows rows={detected} state={state} ui={ui} on={on} showCheck />
        <NotFound state={state} />
      </>
    );
  }
  return (
    <section className="group terminal-mcp" data-card="terminalMcp" data-terminal-mcp-layout={layout}>
      <h3 className="group-title">{t("settingsWindow.terminalMcp.title")}</h3>
      <div className="row-help terminal-mcp-wrap terminal-mcp-lede">{t("settingsWindow.terminalMcp.help")}</div>
      <Unlocks />
      {state?.problem && (
        <div className="row-error terminal-mcp-wrap" data-terminal-mcp-problem={state.problem}>
          {t(`settingsWindow.terminalMcp.problem.${state.problem}`)}
        </div>
      )}
      {body}
      <Footer state={state} ui={ui} on={on} />
    </section>
  );
}

/** Settings > Agents > Use cmux in your terminal agents, on the host's `cmux.settings.terminalMcp.*`. */
export function TerminalAgentsMcpCard({
  focus = null,
  layout = "list",
}: {
  focus?: string | null;
  layout?: TerminalMcpLayout;
}) {
  const store = useStore();
  const [state, setState] = useCardMemory<TerminalMcpState>("terminalMcp");
  const [ui, setUi] = useState<TerminalMcpUi>(IDLE_UI);
  const copyTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const read = useRef(false);

  const run = useCallback(
    async (gesture: TerminalMcpRun): Promise<TerminalMcpState | null> => {
      const next = await store.runTerminalMcp(gesture);
      if (next) setState(next);
      return next;
    },
    [store, setState],
  );

  // One read when the card first draws (a refresh writes nothing).
  const mounted = useCallback(
    (node: HTMLElement | null) => {
      if (!node || read.current) return;
      read.current = true;
      void run({ action: "refresh" });
    },
    [run],
  );

  // Read again on return from a terminal, where the person may have run `cmux mcp install` by hand.
  useEffect(() => {
    const onReturn = () => {
      if (document.visibilityState === "visible" && read.current) void run({ action: "refresh" });
    };
    window.addEventListener("focus", onReturn);
    document.addEventListener("visibilitychange", onReturn);
    return () => {
      window.removeEventListener("focus", onReturn);
      document.removeEventListener("visibilitychange", onReturn);
      if (copyTimer.current) clearTimeout(copyTimer.current);
    };
  }, [run]);

  const test = useCallback(
    async (id: string) => {
      setState((prev) => (prev ? { ...prev, checks: { ...prev.checks, [id]: "running" } } : prev));
      await run({ action: "verify", id });
    },
    [run, setState],
  );

  const on: TerminalMcpHandlers = {
    onConnect: (id) => {
      setUi((prev) => ({ ...prev, confirm: { kind: "one", id }, preparing: id, installed: [] }));
      void run({ action: "preview", id }).finally(() => setUi((prev) => ({ ...prev, preparing: null })));
    },
    onConnectAll: () => {
      const ids = (state?.agents ?? []).filter(connectable).map((row) => row.id);
      if (ids.length === 0) return;
      setUi((prev) => ({ ...prev, confirm: { kind: "all", ids }, preparing: "all", installed: [] }));
      void (async () => {
        for (const id of ids) await run({ action: "preview", id });
      })().finally(() => setUi((prev) => ({ ...prev, preparing: null })));
    },
    onConfirm: () => {
      const confirm = ui.confirm;
      if (!confirm) return;
      // Only the agents whose change the person is looking at.
      const ids = (confirm.kind === "one" ? [confirm.id] : confirm.ids).filter((id) => state?.previews[id]);
      if (ids.length === 0) return;
      setUi((prev) => ({ ...prev, working: true }));
      void (async () => {
        const next = await run({ action: "install", ids });
        const done = ids.filter((id) => next?.agents.find((row) => row.id === id)?.state === "connected");
        // An agent whose file changed since its preview comes back with the new one: it stays open
        // for the person to review again.
        const again = ids.filter((id) => !done.includes(id) && next?.previews[id]);
        const [first] = again;
        const reopen: TerminalMcpUi["confirm"] =
          first === undefined ? null : again.length === 1 ? { kind: "one", id: first } : { kind: "all", ids: again };
        setUi((prev) => ({ ...prev, working: false, confirm: reopen, installed: done }));
        for (const id of done) await test(id);
      })().catch(() => setUi((prev) => ({ ...prev, working: false })));
    },
    onCancel: () => setUi((prev) => ({ ...prev, confirm: null, preparing: null })),
    onTest: (id) => void test(id),
    onDisconnect: (id) => {
      setUi((prev) => ({ ...prev, working: true, installed: prev.installed.filter((other) => other !== id) }));
      void run({ action: "uninstall", id }).finally(() => setUi((prev) => ({ ...prev, working: false })));
    },
    onCopy: (text) => {
      void store.copy(text);
      setUi((prev) => ({ ...prev, copied: text }));
      if (copyTimer.current) clearTimeout(copyTimer.current);
      copyTimer.current = setTimeout(() => {
        setUi((prev) => (prev.copied === text ? { ...prev, copied: null } : prev));
      }, 1800);
    },
    onRefresh: () => void run({ action: "refresh" }),
  };

  return (
    <div ref={mounted} className="terminal-mcp-wrap-card" data-terminal-mcp-focused={focus === FOCUS ? "" : undefined}>
      <TerminalAgentsMcpView state={state} ui={ui} on={on} layout={layout} />
    </div>
  );
}
