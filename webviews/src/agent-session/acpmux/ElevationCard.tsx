import React, { useState } from "react";
import { Button } from "../../ui/Button";
import "../../ui/controls.css";
import { CopyButton } from "./conversation/CopyButton";
import { Clock, Lock } from "./conversation/icons";
import { usePaneLanguage, useT } from "./i18n";
import type { AcpmuxSecretAsk } from "./model";
import { commandLine, commandWords, limitText } from "./elevationCommand";

/// An agent's ask to run one command as root (acpmux `hub/elevation.rs`, `request_elevation`),
/// among the chat's asks above the composer. A header says what it is (Run as root), who asks and on
/// which machine, and the command's time limit; then the exact argv sudo runs in a monospace block
/// with a Copy button, the agent's reason, a password field, Deny and the one primary Approve (off
/// until a password is typed), and a line on where the password goes. The password goes to acpmux
/// only (`onAnswer`, the secret card's `secret_submit`), which hands it to sudo for this one command;
/// the chat never shows it, and the field empties as it is sent. Deny is final for the request.
export function ElevationCard({
  ask,
  agent,
  onAnswer,
}: {
  ask: AcpmuxSecretAsk;
  agent: string;
  /// `value` approves with the password; none denies. A rejection means the password did not go.
  onAnswer(value?: string): void | Promise<unknown>;
}) {
  const t = useT();
  const language = usePaneLanguage();
  const [value, setValue] = useState("");
  const [refused, setRefused] = useState(false);
  const [sending, setSending] = useState(false);
  const elevation = ask.elevation;
  if (!elevation) return null;
  const command = commandLine(elevation.argv);
  const approve = (event: React.FormEvent) => {
    event.preventDefault();
    if (!value || sending) return;
    const sent = value;
    setValue("");
    setRefused(false);
    setSending(true);
    void Promise.resolve(onAnswer(sent)).then(
      () => setSending(false),
      () => {
        setSending(false);
        setRefused(true);
        setValue((current) => current || sent);
      },
    );
  };
  return (
    <form
      className="acpmux-secret-card acpmux-elevation-card"
      aria-live="polite"
      aria-label={t("elevation.ask", { agent, host: elevation.host })}
      onSubmit={approve}
    >
      <div className="acpmux-elevation-card-head">
        <span className="acpmux-elevation-card-badge" aria-hidden="true">
          <Lock size={14} />
        </span>
        <span className="acpmux-elevation-card-titles">
          <span className="acpmux-elevation-card-title">{t("elevation.title")}</span>
          <span className="acpmux-elevation-card-who">
            <span>{agent}</span>
            <span aria-hidden="true">·</span>
            <span className="acpmux-elevation-card-host">{elevation.host}</span>
          </span>
        </span>
        {elevation.timeoutSecs ? (
          <span className="acpmux-elevation-card-limit">
            <Clock size={12} />
            {t("elevation.limit", { duration: limitText(elevation.timeoutSecs, language) })}
          </span>
        ) : null}
      </div>
      <div className="acpmux-elevation-card-command">
        {/* Lines break between arguments, never inside one that fits (an argument's own `-` is no break),
            so `--device-udid` stays whole; one longer than the block wraps inside itself. */}
        <code>
          {commandWords(command).map((word, index) => (
            <React.Fragment key={index}>
              {index > 0 && " "}
              <span className="acpmux-elevation-card-word">{word}</span>
            </React.Fragment>
          ))}
        </code>
        <CopyButton
          text={command}
          label={t("elevation.copy")}
          className="ui-button ui-btn acpmux-elevation-card-copy"
          size={14}
        />
      </div>
      {ask.reason && <p className="acpmux-elevation-card-reason">{ask.reason}</p>}
      <div className="acpmux-secret-card-row">
        <input
          className="acpmux-secret-card-field"
          type="password"
          autoComplete="off"
          spellCheck={false}
          aria-label={t("elevation.field")}
          placeholder={t("elevation.field")}
          value={value}
          aria-invalid={refused}
          onChange={(event) => {
            setRefused(false);
            setValue(event.target.value);
          }}
        />
        <Button variant="subtle" disabled={sending} onClick={() => onAnswer()}>
          {t("elevation.deny")}
        </Button>
        <Button type="submit" variant="solid" disabled={!value || sending}>
          {t("elevation.approve")}
        </Button>
      </div>
      <p className="acpmux-elevation-card-private">
        <Lock size={12} />
        {t("elevation.private")}
      </p>
    </form>
  );
}
