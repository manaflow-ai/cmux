import { useEffect, useId, useRef, useState } from "react";
import {
  CLAUDE_SETUP_TOKEN_COMMAND,
  isClaudeToken,
  normalizeClaudeToken,
} from "../../../agent-session/shared/claudeSetupToken";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useStore } from "../context";
import type { ClaudeTokenPhase, ClaudeTokenState } from "../ops";
import { t } from "../strings";
import { ConnectionError } from "./ModelConnectionFields";
import type { Run } from "./modelConnections";

const CLAUDE_IDLE: ClaudeTokenState = { attempt: null, phase: null, error: null };
const TOKEN_PLACEHOLDER = "sk-ant-oat01-…";

/** Connect Claude's progress line per phase (the one-click run, ops.ts `claudeToken`). */
const CLAUDE_PHASES: Record<ClaudeTokenPhase, string> = {
  starting: "connect.claude.starting",
  signing_in: "connect.claude.signingIn",
  saving: "connect.saving",
};

/** Maps raw daemon `claude_token.*` codes into localized copy while preserving host-worded sentences. */
function claudeTokenErrorText(error: string): string {
  const code = error.startsWith("claude_token.") ? error.slice("claude_token.".length) : error;
  switch (code) {
    case "no_claude":
      return t("settingsWindow.models.catalog.needsClaudeCode");
    case "timeout":
    case "timed_out":
      return t("settingsWindow.models.cloud.timedOut");
    case "bad_code":
      return t("settingsWindow.models.cloud.codeInvalid");
    case "no_url":
    case "no_token":
    case "cut_short":
    case "bad_reply":
    case "spawn":
    case "pty":
    case "store":
    case "add":
    case "unreachable":
    case "failed":
      return t("settingsWindow.models.claude.failed");
    default:
      return error;
  }
}

/** Browser code fallback while one-click `claude setup-token` waits in the browser: if Claude's
 * page displays a copyable code instead of redirecting to localhost, this sends it to the hidden PTY. */
function ClaudeTokenCodeForm({ busy, run }: { busy: boolean; run: Run }) {
  const codeId = useId();
  const [code, setCode] = useState("");
  const trimmed = code.trim();
  const valid = /^[!-~]{1,4096}$/.test(trimmed);
  return (
    <details className="models-claude-code" data-models-claude-code="">
      <summary className="row-help">{t("settingsWindow.models.cloud.code")}</summary>
      <form
        className="accounts-form models-claude-code-form"
        data-models-claude-code-form=""
        onSubmit={(event) => {
          event.preventDefault();
          if (!valid || busy) return;
          setCode("");
          void run({ action: "claudeTokenCode", code: trimmed });
        }}
      >
        <Input
          id={codeId}
          className="field"
          type="password"
          aria-label={t("settingsWindow.models.cloud.code")}
          autoComplete="off"
          spellCheck={false}
          maxLength={4096}
          value={code}
          disabled={busy}
          onChange={(event) => setCode(event.target.value)}
        />
        {trimmed !== "" && !valid && (
          <p className="row-error" role="alert">
            {t("settingsWindow.models.cloud.codeInvalid")}
          </p>
        )}
        <div className="accounts-buttons">
          <Button type="submit" className="button" data-models-action="claudeTokenCode" disabled={busy || !valid}>
            {t("settingsWindow.models.connect")}
          </Button>
        </div>
      </form>
    </details>
  );
}

/** Connect Claude's run, under its button: the phase's line with Cancel, or the last run's error with
 * Try Again. Nothing once it is saved: the new connection's row says so. */
function ClaudeTokenStatus({ claude, busy, run }: { claude: ClaudeTokenState; busy: boolean; run: Run }) {
  if (claude.attempt || claude.phase) {
    const phase = claude.phase ?? "starting";
    return (
      <div className="models-claude-status">
        <output className="models-chatgpt" data-claude-token={phase} aria-busy="true">
          <span className="row-help">{t(CLAUDE_PHASES[phase])}</span>
          <Button
            type="button"
            className="button"
            data-models-action="cancelClaudeToken"
            disabled={busy}
            onClick={() => void run({ action: "cancelClaudeToken" })}
          >
            {t("settingsWindow.cancel")}
          </Button>
        </output>
        {phase === "signing_in" && <ClaudeTokenCodeForm busy={busy} run={run} />}
      </div>
    );
  }
  if (claude.error) {
    return (
      <div className="models-chatgpt" data-claude-token="error">
        <span className="row-error" role="alert">
          {claudeTokenErrorText(claude.error)}
        </span>
        <Button
          type="button"
          className="button"
          data-models-action="retryClaudeToken"
          disabled={busy}
          onClick={() => void run({ action: "connectClaudeToken" })}
        >
          {t("settingsWindow.models.tryAgain")}
        </Button>
      </div>
    );
  }
  return null;
}

export function ClaudeSetupTokenForm({
  state,
  cloud,
  unavailable,
  busy,
  run,
  error,
  onDone,
  onCancel,
}: {
  state: ClaudeTokenState | undefined;
  cloud?: boolean;
  unavailable?: string;
  busy: boolean;
  run: Run;
  error: string | null;
  onDone(): void;
  onCancel(): void;
}) {
  const claude = state ?? CLAUDE_IDLE;
  const running = !!(claude.attempt || claude.phase);
  // Done: a run this form saw ended with its token saved (the host's `saved`; a Cancel is not).
  const [seen, setSeen] = useState(false);
  if (running && !seen) setSeen(true);
  const saved = seen && !running && claude.error === null && claude.saved === true;
  useEffect(() => {
    if (saved) onDone();
  }, [saved, onDone]);
  // Keep manual onboarding collapsed when one-click is ready, and open it automatically when
  // Claude Code is missing on this Mac or a one-click attempt fails.
  const needsManual = !!unavailable || !!claude.error;
  const [pasteOpen, setPasteOpen] = useState(needsManual);
  const prevNeedsManual = useRef(needsManual);
  useEffect(() => {
    if (needsManual && !prevNeedsManual.current) setPasteOpen(true);
    prevNeedsManual.current = needsManual;
  }, [needsManual]);
  return (
    <div className="accounts-form models-claude-token-section" data-models-claude-token="">
      {cloud && <div className="models-claude-token-heading">{t("connect.claude.line")}</div>}
      <p className="row-help">{t("settingsWindow.models.claude.help")}</p>
      {cloud && unavailable && !running && !claude.error && (
        <p className="row-help" data-claude-token-unavailable="">
          {unavailable}
        </p>
      )}
      {running || claude.error ? (
        <ClaudeTokenStatus claude={claude} busy={busy || !!unavailable} run={run} />
      ) : (
        <div className="accounts-buttons">
          <Button
            type="button"
            className="button"
            variant="solid"
            data-models-action="connectClaudeToken"
            disabled={busy || !!unavailable}
            onClick={() => void run({ action: "connectClaudeToken" })}
          >
            {t("connect.claude.button")}
          </Button>
        </div>
      )}
      {error && !claude.error && (
        <p className="row-error" role="alert">
          {error}
        </p>
      )}
      <details
        className="models-claude-paste"
        data-models-claude-paste=""
        open={pasteOpen}
        onToggle={(event) => setPasteOpen(event.currentTarget.open)}
      >
        <summary
          className="row-help"
          onClick={(event) => {
            event.preventDefault();
            setPasteOpen((open) => !open);
          }}
        >
          {t("connect.pasteToken")}
        </summary>
        <ClaudeTokenForm busy={busy || running} run={run} onDone={onDone} onCancel={onCancel} />
      </details>
    </div>
  );
}

/** Paste a token instead: guides the user through `claude setup-token` and saves the printed token
 * with an optional label. The token leaves the page's state before it is sent. */
export function ClaudeTokenForm({
  busy,
  run,
  replacement,
  error,
  onDone,
  onCancel,
}: {
  busy: boolean;
  run: Run;
  replacement?: { id: string; instance: string; label: string };
  error?: string | null;
  onDone(): void;
  onCancel(): void;
}) {
  const store = useStore();
  const tokenId = useId();
  const labelId = useId();
  const [token, setToken] = useState("");
  const [label, setLabel] = useState(replacement?.label ?? "");
  const pasted = normalizeClaudeToken(token);
  const valid = isClaudeToken(pasted);
  const send = () => {
    if (!valid || busy) return;
    const named = label.trim();
    setToken("");
    void run({
      action: "addClaudeToken",
      token: pasted,
      ...(named ? { label: named } : {}),
      ...(replacement ? { replacement: { id: replacement.id, instance: replacement.instance } } : {}),
    }).then((ok) => ok && onDone());
  };
  return (
    <form
      className="accounts-form"
      data-models-claude-paste-form=""
      onSubmit={(event) => {
        event.preventDefault();
        send();
      }}
    >
      <div className="models-claude-step" data-models-claude-step="1">
        <span className="row-help">{t("settingsWindow.models.claude.step1")}</span>
        <div className="models-claude-command-row">
          <code className="models-claude-command selectable" dir="ltr">
            {CLAUDE_SETUP_TOKEN_COMMAND}
          </code>
          <Button
            type="button"
            size="sm"
            data-models-action="copyClaudeCommand"
            onClick={() => void store.copy(CLAUDE_SETUP_TOKEN_COMMAND)}
          >
            {t("settingsWindow.agentTools.manual.copy")}
          </Button>
        </div>
      </div>
      <label className="row-help" htmlFor={tokenId} data-models-claude-step="2">
        {t("settingsWindow.models.claude.step2")}
      </label>
      <Input
        id={tokenId}
        className="field"
        type="password"
        aria-label={t("connect.pasteToken")}
        placeholder={TOKEN_PLACEHOLDER}
        autoComplete="off"
        spellCheck={false}
        maxLength={4096}
        value={token}
        disabled={busy}
        onChange={(event) => setToken(normalizeClaudeToken(event.target.value))}
      />
      {pasted !== "" && !valid && (
        <p className="row-error" role="alert" data-claude-token-invalid="">
          {t("settingsWindow.models.claude.invalid")}
        </p>
      )}
      <label className="row-help" id={labelId}>
        {t("settingsWindow.models.key.label")}
      </label>
      <Input
        className="field"
        aria-labelledby={labelId}
        autoComplete="off"
        maxLength={128}
        placeholder="Claude Code"
        value={label}
        disabled={busy}
        onChange={(event) => setLabel(event.target.value)}
      />
      {error && <ConnectionError>{error}</ConnectionError>}
      <div className="accounts-buttons">
        <Button type="submit" className="button" data-models-action="addClaudeToken" disabled={busy || !valid}>
          {t(replacement ? "settingsWindow.models.org.replace" : "settingsWindow.models.claude.add")}
        </Button>
        <Button
          type="button"
          className="button"
          onClick={() => {
            setToken("");
            onCancel();
          }}
        >
          {t("settingsWindow.cancel")}
        </Button>
      </div>
    </form>
  );
}
