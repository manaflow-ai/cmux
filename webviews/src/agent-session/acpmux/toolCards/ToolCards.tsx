import { useState } from "react";
import { Notice, type NoticeAction } from "../../../ui/Notice";
import { utf8ExceedsBytes } from "../../../ui/utf8";
import { Spinner } from "../conversation/icons";
import type { ToolCard } from "./toolCardStore";
import { toolCardKind } from "./toolCardsModel";

/// The chat's tool cards among the chat's permission asks, above the composer: what a cmux tool asks
/// or is doing, in the host's words, and its buttons, drawn as the shared notice (ui/Notice.tsx,
/// leo-workspace design/notifications.md). A click goes to the host (`onAnswer`); the card changes
/// when the host pushes its next state. An action the host marks `check` is the card's checkmark
/// ("Ask me first"): a click toggles it through the host, which pushes the new state.
export function ToolCards({
  cards,
  onAnswer,
}: {
  cards: ToolCard[];
  onAnswer(card: string, action: string, value?: string): void;
}) {
  return (
    <>
      {cards.map((card) => (
        <ToolCardRow key={card.id} card={card} onAnswer={onAnswer} />
      ))}
    </>
  );
}

/// One card. A card with a field (a secret the person types) keeps what was typed only in this
/// row's state, sends it only with a button that submits the field, and clears it on that click.
function ToolCardRow({
  card,
  onAnswer,
}: {
  card: ToolCard;
  onAnswer(card: string, action: string, value?: string): void;
}) {
  const [value, setValue] = useState("");
  const input = card.state === "ask" ? card.input : undefined;
  // The host takes at most `maxBytes` UTF-8 bytes; `maxLength` counts UTF-16 units, so check bytes here.
  const fits = !input || !utf8ExceedsBytes(value, input.maxBytes);
  const send = (action: string, submitsInput: boolean | undefined) => {
    if (submitsInput && (!value || !fits)) return;
    const typed = submitsInput ? value : undefined;
    if (input) setValue("");
    onAnswer(card.id, action, typed);
  };
  const kind = toolCardKind(card.state);
  let submit: (typeof card.actions)[number] | undefined;
  let check: (typeof card.actions)[number] | undefined;
  // A stopped run's Retry leads (the error kind's rule); the rest keep the host's order.
  let retry: (typeof card.actions)[number] | undefined;
  for (let i = 0; i < card.actions.length; i += 1) {
    const action = card.actions[i]!;
    if (input && submit === undefined && action.submitsInput) submit = action;
    if (check === undefined && action.check !== undefined) {
      check = action;
      continue;
    }
    if (kind === "error" && retry === undefined && action.id === "retry") retry = action;
  }
  const actions: NoticeAction[] = [];
  for (let i = 0; i < card.actions.length; i += 1) {
    const action = card.actions[i]!;
    if (action === check || action === retry) continue;
    actions.push({
      id: action.id,
      label: action.title,
      hint: action.hint,
      submit: action.submitsInput === true && input !== undefined,
      disabled: action.submitsInput === true && (!input || !value || !fits),
      onSelect: () => send(action.id, action.submitsInput),
    });
  }
  return (
    <form
      className="acpmux-tool-card"
      data-state={card.state}
      onSubmit={(event) => {
        event.preventDefault();
        if (submit) send(submit.id, true);
      }}
    >
      <Notice
        kind={kind}
        message={card.text}
        leading={card.state === "working" ? <Spinner size={14} /> : undefined}
        // retry-prompt-ok: the tool's own retry action, which runs the tool again with its side effects.
        retry={retry && { label: retry.title, hint: retry.hint, onRetry: () => send(retry.id, false) }}
        actions={actions}
        check={
          check && {
            label: check.title,
            hint: check.hint,
            checked: check.check === true,
            onCheckedChange: () => send(check.id, false),
          }
        }
      >
        {input && (
          <input
            className="acpmux-tool-card-input"
            type={input.secure ? "password" : "text"}
            value={value}
            placeholder={input.placeholder}
            aria-label={input.placeholder}
            maxLength={input.maxBytes}
            autoComplete="off"
            autoCorrect="off"
            autoCapitalize="off"
            spellCheck={false}
            onChange={(event) => setValue(event.target.value)}
          />
        )}
      </Notice>
    </form>
  );
}
