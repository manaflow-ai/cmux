import React, { useEffect, useLayoutEffect, useRef } from "react";
import { useT } from "./i18n";
import type { AcpmuxSecretAsk } from "./model";
import { useSessionScopedState } from "./useSessionScopedState";

/// An agent's ask for a secret (cx-ncc.42), among the chat's asks above the composer: what it asks
/// for and why, a private field, Provide and Decline. The value goes to acpmux only (`onAnswer`),
/// which keeps it in memory and gives the agent a one-use ref; the chat never shows it, and the
/// field empties as it is sent. "Keep as key NAME" also has acpmux store it in the key store (cmux
/// keys), so later commands enter it by name without another card.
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
  const [value, setValue] = useSessionScopedState(ask.secretId, "");
  const [refused, setRefused] = useSessionScopedState(ask.secretId, false);
  const [sending, setSending] = useSessionScopedState(ask.secretId, false);
  const [keep, setKeep] = useSessionScopedState(ask.secretId, false);
  const mounted = useRef(true);
  const request = useRef(0);
  const inFlight = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  useLayoutEffect(() => {
    request.current += 1;
    inFlight.current = false;
  }, [ask.secretId]);
  const submitAnswer = (sent?: string) => {
    if (inFlight.current) return;
    inFlight.current = true;
    const id = ++request.current;
    if (sent !== undefined) {
      setValue("");
      setRefused(false);
    }
    setSending(true);
    // The field empties as it is sent; only a send that failed puts the typed secret back, so the
    // person does not have to retype it.
    const send = sent !== undefined ? () => onAnswer(sent, keep) : () => onAnswer();
    let reply: Promise<unknown>;
    try {
      reply = Promise.resolve(send());
    } catch (error) {
      reply = Promise.reject(error);
    }
    void reply.then(
      () => {
        if (request.current === id) inFlight.current = false;
        if (!mounted.current || request.current !== id) return;
        setSending(false);
      },
      () => {
        if (request.current === id) inFlight.current = false;
        if (!mounted.current || request.current !== id) return;
        setSending(false);
        if (sent !== undefined) {
          setRefused(true);
          setValue((current) => current || sent);
        }
      },
    );
  };
  const provide = (event: React.FormEvent) => {
    event.preventDefault();
    if (!value || sending) return;
    submitAnswer(value);
  };
  return (
    <form className="acpmux-secret-card" aria-live="polite" onSubmit={provide}>
      <div className="acpmux-secret-card-text">
        <span className="acpmux-secret-card-ask">{t("secret.ask", { agent, name: ask.name })}</span>
        {ask.reason && <span className="acpmux-secret-card-reason">{ask.reason}</span>}
        <span className="acpmux-secret-card-private">{t("secret.private")}</span>
      </div>
      <div className="acpmux-secret-card-row">
        <input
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
        <button type="submit" className="acpmux-secret-card-action" disabled={!value || sending}>
          {t("secret.provide")}
        </button>
        <button type="button" className="acpmux-secret-card-action" disabled={sending} onClick={() => submitAnswer()}>
          {t("secret.decline")}
        </button>
      </div>
      <label className="acpmux-secret-card-keep">
        <input
          type="checkbox"
          aria-label={t("secret.keep", { name: ask.name })}
          checked={keep}
          disabled={sending}
          onChange={(event) => setKeep(event.target.checked)}
        />
        <span>{t("secret.keep", { name: ask.name })}</span>
      </label>
    </form>
  );
}
