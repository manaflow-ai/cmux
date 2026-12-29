import React, { useEffect, useMemo, useRef } from "react";
import { Input } from "../../ui/Input";
import { Surface } from "../../ui/surface/Surface";
import { toolIcon } from "./conversation/toolRowModel";
import { usePaneLanguage, useT } from "./i18n";
import type { AcpmuxSecretAsk } from "./model";
import { commandWords, limitText } from "./elevationCommand";
import { useSessionScopedState } from "./useSessionScopedState";

/// An agent's ask to run one command as root (acpmux `hub/elevation.rs`, `request_elevation`),
/// among the chat's asks above the composer. It is an ask card like the permission card (the `ask`
/// Surface role: its header, body, inset well and actions row): who asks to run it as root on which
/// machine, the agent's reason, the exact argv sudo runs in the mono well, one muted line with the
/// time limit and where the password goes, then the password field, Deny and the one primary Approve
/// (off until a password is typed). The password goes to acpmux only (`onAnswer`, the secret card's
/// `secret_submit`), which hands it to sudo for this one command; the chat never shows it, and the
/// field empties as it is sent. Deny is final for the request.
function splitCommandTokens(argv: readonly string[]): string[] {
  const words = commandWords(argv);
  const out: string[] = [];
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i]!;
    let start = 0;
    while (true) {
      const space = word.indexOf(" ", start);
      if (space < 0) {
        out.push(start === 0 ? word : word.slice(start));
        break;
      }
      out.push(word.slice(start, space));
      start = space + 1;
    }
  }
  return out;
}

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
  const [value, setValue] = useSessionScopedState(ask.secretId, "");
  const [refused, setRefused] = useSessionScopedState(ask.secretId, false);
  const [sending, setSending] = useSessionScopedState(ask.secretId, false);
  const mounted = useRef(true);
  const request = useRef(0);
  const inFlight = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  useEffect(() => {
    request.current += 1;
    inFlight.current = false;
  }, [ask.secretId]);
  const elevation = ask.elevation;
  const elevationArgv = elevation?.argv;
  const tokens = useMemo(() => (elevationArgv ? splitCommandTokens(elevationArgv) : null), [elevationArgv]);
  if (!elevation || !tokens) return null;
  const title = t("elevation.ask", { agent, host: elevation.host });
  const limitNote = elevation.timeoutSecs
    ? t("elevation.limit", { duration: limitText(elevation.timeoutSecs, language) })
    : "";
  const privateNote = t("elevation.private");
  const note = limitNote ? (privateNote ? `${limitNote} · ${privateNote}` : limitNote) : privateNote;
  const submitAnswer = (sent?: string) => {
    if (inFlight.current) return;
    inFlight.current = true;
    const id = ++request.current;
    if (sent !== undefined) {
      setValue("");
      setRefused(false);
    }
    setSending(true);
    let reply: Promise<unknown>;
    try {
      reply = Promise.resolve(onAnswer(sent));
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
  const approve = (event: React.FormEvent) => {
    event.preventDefault();
    if (!value || sending) return;
    submitAnswer(value);
  };
  return (
    <Surface
      as="form"
      // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
      role="ask"
      className="acpmux-elevation-card"
      aria-label={title}
      aria-live="polite"
      onSubmit={approve}
    >
      <Surface.Header icon={toolIcon("execute")}>{title}</Surface.Header>
      {ask.reason && <Surface.Body>{ask.reason}</Surface.Body>}
      <Surface.Inset as="pre" mono scroll className="acpmux-elevation-card-command">
        {/* Lines break only at spaces, never inside a word that fits (not after a flag's `-`). */}
        <code>
          {tokens.map((word, index) => (
            <React.Fragment key={index}>
              {index > 0 && " "}
              <span className="acpmux-elevation-card-word">{word}</span>
            </React.Fragment>
          ))}
        </code>
      </Surface.Inset>
      <p className="acpmux-elevation-card-note">{note}</p>
      <Surface.Actions className="acpmux-elevation-card-actions">
        <Input
          className="acpmux-elevation-card-field"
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
        <Surface.Trailing>
          <Surface.Action kind="secondary" disabled={sending} onClick={() => submitAnswer()}>
            {t("elevation.deny")}
          </Surface.Action>
          <Surface.Action kind="primary" type="submit" disabled={!value || sending}>
            {t("elevation.approve")}
          </Surface.Action>
        </Surface.Trailing>
      </Surface.Actions>
    </Surface>
  );
}
