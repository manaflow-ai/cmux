import React, { useEffect, useState } from "react";
import { focusRoute } from "../../ui/focusRoute";
import { Input } from "../../ui/Input";
import { motionToken } from "../../ui/motion/motionTokens";
import { cssTimeMs } from "../../ui/spinnerClock";
import { Surface } from "../../ui/surface/Surface";
import { toolIcon } from "./conversation/toolRowModel";
import { usePaneLanguage, useT } from "./i18n";
import type { AcpmuxSecretAsk } from "./model";
import { commandWords, limitText } from "./elevationCommand";

/// An agent's ask to run one command as root (acpmux `hub/elevation.rs`, `request_elevation`),
/// among the chat's asks above the composer. It is an ask card like the permission card (the `ask`
/// Surface role: its header, body, inset well and actions row): who asks to run it as root on which
/// machine, the agent's reason, the exact argv sudo runs in the mono well, one muted line with the
/// time limit and where the password goes, then the password field, Deny and the one primary Approve
/// (always on; with an empty field it only moves focus there). The password goes to acpmux only
/// (`onAnswer`, the secret card's `secret_submit`), which hands it to sudo for this one command; the
/// chat never shows it, and the field empties as it is sent. Deny is final for the request.
///
/// An answer closes the card at once (Leo, 2026-12-07: "after i did it it was kinda slow to fade
/// away"): it fades out as it is sent and is gone after `--cmux-motion-quick` (no motion: at once),
/// without waiting for the daemon's `elevation_decision` (acpmux writes that as the answer lands, `hub/secrets.rs`). A send
/// that fails brings it back with the password still in the field.

/// An argument drawn on its own indented line: a long whole word (a path) when the command has
/// two or more, so `sudo du -xgd 1 /a/long/path /another/path` reads as the program then its list.
const LINE_WORD = 24;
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
  /// Answered: fading out, then gone (`hidden`) until a failed send brings it back.
  const [closing, setClosing] = useState(false);
  const [hidden, setHidden] = useState(false);
  useEffect(() => {
    if (!closing) return;
    const root = document.documentElement;
    const ms = cssTimeMs(motionToken(root, "--cmux-motion-quick")) ?? 0;
    const timer = setTimeout(() => setHidden(true), ms);
    return () => clearTimeout(timer);
  }, [closing]);
  const elevation = ask.elevation;
  if (!elevation || hidden) return null;
  const words = commandWords(elevation.argv);
  const listed = words.filter((word, index) => index > 1 && isLineWord(word)).length >= 2;
  const title = t("elevation.ask", { agent, host: elevation.host });
  const note = [
    elevation.timeoutSecs ? t("elevation.limit", { duration: limitText(elevation.timeoutSecs, language) }) : "",
    t("elevation.private"),
  ]
    .filter(Boolean)
    .join(" · ");
  const send = (sent?: string) => {
    setRefused(false);
    setSending(true);
    setClosing(true);
    void Promise.resolve(onAnswer(sent)).then(
      () => setSending(false),
      () => {
        setSending(false);
        setClosing(false);
        setHidden(false);
        if (sent) {
          setRefused(true);
          setValue((current) => current || sent);
        }
      },
    );
  };
  const approve = (event: React.FormEvent<HTMLElement>) => {
    event.preventDefault();
    if (sending) return;
    if (!value) {
      const field = event.currentTarget.querySelector<HTMLInputElement>(".acpmux-elevation-card-field");
      if (field) focusRoute(field, "person", "Approve with no password: the password field");
      return;
    }
    const sent = value;
    setValue("");
    send(sent);
  };
  return (
    <Surface
      as="form"
      // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
      role="ask"
      className="acpmux-elevation-card"
      aria-label={title}
      aria-live="polite"
      data-closing={closing || undefined}
      onSubmit={approve}
    >
      <Surface.Header icon={toolIcon("execute")}>{title}</Surface.Header>
      {ask.reason && <Surface.Body>{ask.reason}</Surface.Body>}
      <Surface.Inset as="pre" mono scroll className="acpmux-elevation-card-command">
        {/* Lines break only at spaces, never inside a word that fits (not after a flag's `-`). */}
        <code>
          {words
            .flatMap((word, at) =>
              word.split(" ").map((part) => ({ part, line: listed && at > 1 && isLineWord(word) })),
            )
            .map(({ part, line }, index) => (
              <React.Fragment key={index}>
                {index > 0 && " "}
                <span className="acpmux-elevation-card-word" data-line={line || undefined}>
                  {part}
                </span>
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
          <Surface.Action kind="secondary" disabled={sending} onClick={() => send()}>
            {t("elevation.deny")}
          </Surface.Action>
          <Surface.Action kind="primary" type="submit" disabled={sending}>
            {t("elevation.approve")}
          </Surface.Action>
        </Surface.Trailing>
      </Surface.Actions>
    </Surface>
  );
}

function isLineWord(word: string): boolean {
  return word.length >= LINE_WORD && !word.includes(" ");
}
