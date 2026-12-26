import React, { useState } from "react";
import { Input } from "../../ui/Input";
import { Surface } from "../../ui/surface/Surface";
import { Lock } from "./conversation/icons";
import { useT } from "./i18n";
import type { AcpmuxSecretAsk } from "./model";

/// An agent's ask for a secret (cx-ncc.42, acpmux `hub/secrets.rs`, `request_secret`), among the chat's
/// asks above the composer. It is an ask card like the sudo card (ElevationCard.tsx: the `ask` Surface
/// role, its header, body, inset well and actions row): who asks for which secret, the agent's reason,
/// where the person finds it (hint, and "Open the page" when the agent named an https page), the file on
/// the agent's machine the value is written to when it named one (`saveTo`, in the mono well), one muted
/// line on where the value goes, then the masked field, Decline and the one primary Provide (off until a
/// value is pasted). The value goes to acpmux only (`onAnswer`, `secret_submit`), which writes it to the
/// file or keeps it in memory and gives the agent a ref and a fingerprint; the chat never shows it, and
/// the field empties as it is sent. "Keep as key NAME" also stores it in the key store (cmux keys).
export function SecretCard({
  ask,
  agent,
  onAnswer,
}: {
  ask: AcpmuxSecretAsk;
  agent: string;
  /// `value` provides the secret; none declines. `keep` stores it as key `ask.name` too. A rejection
  /// means the secret did not go.
  onAnswer(value?: string, keep?: boolean): void | Promise<unknown>;
}) {
  const t = useT();
  const [value, setValue] = useState("");
  const [refused, setRefused] = useState(false);
  const [sending, setSending] = useState(false);
  const [keep, setKeep] = useState(false);
  const title = t("secret.ask", { agent, name: ask.name });
  const note = ask.saveTo ? t("secret.savedPrivate", { host: ask.host || "" }) : t("secret.private");
  const provide = (event: React.FormEvent) => {
    event.preventDefault();
    if (!value || sending) return;
    const sent = value;
    setValue("");
    setRefused(false);
    setSending(true);
    // The field empties as it is sent; only a send that failed puts the typed secret back, so the
    // person does not have to retype it.
    void Promise.resolve(onAnswer(sent, keep)).then(
      () => setSending(false),
      () => {
        setSending(false);
        setRefused(true);
        setValue((current) => current || sent);
      },
    );
  };
  return (
    <Surface
      as="form"
      // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
      role="ask"
      className="acpmux-secret-card"
      aria-label={title}
      aria-live="polite"
      onSubmit={provide}
    >
      <Surface.Header icon={<Lock />}>{title}</Surface.Header>
      {ask.reason && <Surface.Body>{ask.reason}</Surface.Body>}
      {(ask.hint || ask.url) && (
        <p className="acpmux-secret-card-hint">
          {ask.hint && <span>{ask.hint}</span>}
          {ask.url && (
            <a className="acpmux-secret-card-link" href={ask.url} target="_blank" rel="noreferrer noopener">
              {t("secret.openPage")}
            </a>
          )}
        </p>
      )}
      {ask.saveTo && (
        <Surface.Inset as="pre" mono scroll className="acpmux-secret-card-file">
          <code>{ask.saveTo}</code>
        </Surface.Inset>
      )}
      <p className="acpmux-secret-card-note">{note}</p>
      <Surface.Actions className="acpmux-secret-card-actions">
        <Input
          className="acpmux-secret-card-field"
          type="password"
          autoComplete="off"
          spellCheck={false}
          aria-label={t("secret.field", { name: ask.name })}
          placeholder={ask.name}
          value={value}
          aria-invalid={refused}
          onChange={(event) => {
            setRefused(false);
            setValue(event.target.value);
          }}
        />
        <Surface.Trailing>
          <Surface.Action kind="secondary" disabled={sending} onClick={() => onAnswer()}>
            {t("secret.decline")}
          </Surface.Action>
          <Surface.Action kind="primary" type="submit" disabled={!value || sending}>
            {t("secret.provide")}
          </Surface.Action>
        </Surface.Trailing>
      </Surface.Actions>
      <label className="acpmux-secret-card-keep">
        <input
          type="checkbox"
          aria-label={t("secret.keep", { name: ask.name })}
          checked={keep}
          onChange={(event) => setKeep(event.target.checked)}
        />
        <span>{t("secret.keep", { name: ask.name })}</span>
      </label>
    </Surface>
  );
}
