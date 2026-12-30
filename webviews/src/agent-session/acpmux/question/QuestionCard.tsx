import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import React, { memo, useCallback, useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { Icon } from "../icons/Icon";
import { NeedsYouLabel } from "../needsYou/NeedsYouMark";
import { experimentArm } from "../../../experiments/experiment";
import { COMPOSER_READY_EVENT } from "../composerFocus";
import { Check, ChevronRight } from "../conversation/icons";
import { CardDismiss } from "./CardDismiss";
import { usePaneLanguage, useT, type Translate } from "../i18n";
import { ANSWER_HOLD_MS, useAnswerHold } from "../answerHold";
import { KeyHint } from "../../../ui/KeyHint";
import { NativeError } from "../nativeError";
import { knownRefusalText } from "../transportErrors";
import {
  activeItem,
  canSubmit,
  cardAnswer,
  cardState,
  highlightedRow,
  isChosen,
  isOtherRow,
  primaryAction,
  sendCard,
  unansweredItems,
  updateCard,
  type CardEffect,
  type CardInput,
  type CardState,
} from "./cardState";
import { composerHasDraft, promptHoldsDraft } from "../composerTyped";
import "../needsYou/needsYou.css";
import { HtmlPreview } from "./HtmlPreview";
import { inlineText, plainText } from "./inlineText";
import {
  declineReply,
  hasPreviews,
  itemAnswerText,
  QuestionProblemError,
  consentChoice,
  reply,
  type AgentQuestion,
  type Answer,
  type Option,
  type QuestionReply,
} from "./model";
import { questionPreviewLayout, type QuestionPreviewLayout } from "./previewLayout.experiment";
import { QUESTION_KEY_REQUEST_EVENT, type QuestionKeyRequestEvent } from "./keyReply";
import { shownPreview, previewText } from "./questionCardModel";
import { focusRoute } from "../../../ui/focusRoute";
import { intl } from "../../../ui/intl";
import { WithFacts } from "../chips/FactsHoverCard";

/// Keys a pending card answers while focus is inside it (AgentQuestionCardState inputs). Arrows may repeat; a held digit, Enter or Space answers once.
function inputForKey(key: string): CardInput | undefined {
  if (/^[1-9]$/.test(key)) return { type: "number", value: Number(key) };
  switch (key) {
    case "ArrowUp":
      return { type: "up" };
    case "ArrowDown":
      return { type: "down" };
    case "ArrowLeft":
      return { type: "previousItem" };
    case "ArrowRight":
      return { type: "nextItem" };
    case "Enter":
      return { type: "confirm" };
    case " ":
      return { type: "toggle" };
    default:
      return undefined;
  }
}

const REPEATS = new Set(["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"]);

/// Every pending ask is one card (Lucas, 2026-11-24, one look for every harness and previews): a "Needs your input" line with pager and close, the question as title, numbered rows (checkboxes for several answers), the preview beside them, and a last row with custom answer, Skip and Send.
/// Close folds it to a pill without answering. A multi-question ask says Next while another item is open and names answers still needed.
/// Bare keys work while focus is in the card; it takes the keyboard on arrival only if nothing else has it or the composer is empty.
/// A click chooses and never sends (Leo, 2026-10-24: "just clicking it directly just automatically sends the input. So it makes the skip and submit buttons redundant"): Submit or ⌘↩ sends, Enter sends the highlighted row, double-click on a single-choice option chooses and sends.
/// A yes-or-no ask (model.ts `consentChoice`, folder trust card) is ChatGPT's consent card: question, one muted line on what Allow does, Deny (esc) and Allow (↩) (Leo's 2026-10-29 reference).
/// Escape skips the ask, including from Other, and claims the key so it cannot also stop the turn or hide the floating chat. Other: Enter submits, Shift-Enter newline.
/// A reply acpmux refuses shows its error on the card, which takes input again. Only a person's click or key sends.
/// Memoized on its immutable question and reply handler, so a decided ask never redraws while tokens stream elsewhere.
export const QuestionCard = memo(function QuestionCard({
  question,
  onReply,
}: {
  question: AgentQuestion;
  onReply: ReplyHandler;
}) {
  if (question.state.kind === "answered")
    return <AnsweredQuestion question={question} answer={question.state.answer} />;
  if (question.state.kind === "cancelled") return <CancelledQuestion question={question} />;
  // Keyed by ask: a new ask starts unfolded with fresh choices.
  return <PendingAsk key={question.id} question={question} onReply={onReply} />;
});

/// Hands the host a reply; a rejected promise means refused and the ask stays.
type ReplyHandler = (reply: QuestionReply) => void | Promise<unknown>;

/// Folding keeps the card mounted, so choices and custom text survive. A question closes from its header and reopens from the pill; a consent has no close (Deny is its no).
function PendingAsk({ question, onReply }: { question: AgentQuestion; onReply: ReplyHandler }) {
  const cardId = useId();
  const [open, setOpen] = useState(true);
  const ask = useRef<HTMLDivElement>(null);
  const wasOpen = useRef(true);
  const consent = consentChoice(question) !== undefined;
  useLayoutEffect(() => {
    const reopened = open && !wasOpen.current;
    const closed = !open && wasOpen.current;
    wasOpen.current = open;
    // Closing removes the focused close button: the reopening pill takes the keyboard.
    if (closed) {
      // A click does not focus a WebKit button, so the keyboard may still sit on a hidden row.
      const pill = ask.current?.querySelector<HTMLElement>(".acpmux-question-status");
      const active = ask.current?.ownerDocument.activeElement;
      if (pill && (!active || active === ask.current?.ownerDocument.body || ask.current?.contains(active)))
        focusRoute(pill, "person", "closed an agent's question");
      return;
    }
    if (!reopened) return;
    focusRoute(
      ask.current?.querySelector<HTMLElement>(".acpmux-question-other textarea, [data-row][data-highlighted]"),
      "system",
      "an agent's question",
    );
  }, [open]);
  return (
    <div ref={ask} className="acpmux-question-ask" data-consent={consent || undefined} data-folded={!open || undefined}>
      {!open && (
        <button
          type="button"
          className="acpmux-question-status"
          data-dock-clear=""
          aria-expanded={open}
          aria-controls={cardId}
          onClick={() => setOpen(true)}
        >
          <span className="acpmux-question-status-pill">
            <NeedsYouLabel />
            <ChevronRight size={12} className="acpmux-question-status-chevron" />
          </span>
        </button>
      )}
      <PendingQuestion
        id={cardId}
        hidden={!open}
        question={question}
        onReply={onReply}
        onDismiss={() => setOpen(false)}
      />
    </div>
  );
}

/// A refused reply's message when already in the person's language: the app's (NativeError userMessage) or the pane's own for lost or timed-out requests (`native.*`, direct.ts). Other messages are acpmux's English, for its CLI.
function localizedMessage(error: unknown): string | undefined {
  if (!(error instanceof Error) || !error.message) return undefined;
  const { code } = error as { code?: unknown };
  const local = error instanceof NativeError || (typeof code === "string" && code.startsWith("native."));
  return local ? error.message : undefined;
}

/// Whether a new card may take the keyboard: nothing has it, or the composer has it, and the composer holds no draft. A half-written or restored prompt keeps it, so a digit or Enter never answers by surprise.
function keyboardIsIdle(document: Document): boolean {
  const active = document.activeElement;
  if (!active || active === document.body) return !composerHasDraft(document);
  const composer = active.closest(".acpmux-composer-prompt");
  return composer !== null && !promptHoldsDraft(composer);
}

function enterReply(question: AgentQuestion, state: CardState): string | undefined {
  if (!canSubmit(state)) return undefined;
  try {
    const sent = reply(question, cardAnswer(state));
    const { optionId, answers, annotations } = sent;
    return JSON.stringify({
      optionId,
      answers,
      ...(annotations === undefined ? {} : { annotations }),
    });
  } catch {
    return undefined;
  }
}

// Rows are buttons with radio or checkbox roles, not native inputs: one roving tab stop and the reducer's keys drive them, and Other becomes a text field in place. aria-checked carries the choice.
function PendingQuestion({
  id,
  hidden,
  question,
  onReply,
  onDismiss,
}: {
  id: string;
  hidden: boolean;
  onDismiss(): void;
  question: AgentQuestion;
  onReply: ReplyHandler;
}) {
  const t = useT();
  const legendId = useId();
  const previewId = useId();
  const hintId = useId();
  const language = usePaneLanguage();
  const listFormat = intl.ListFormat(language, { type: "conjunction" });
  const group = useRef<HTMLFieldSetElement>(null);
  const bar = useRef<HTMLDivElement>(null);
  const [stored, setStored] = useState(() => cardState(question));
  // The ask being answered, read at once so a second click before re-render (a consent's double click) cannot answer twice.
  const sending = useRef<string | undefined>(undefined);
  // The ask already answered: the owner clears it shortly, and until then a second click or key must not answer again. A refused reply clears it. Held at most ANSWER_HOLD_MS (answerHold.ts), so an owner that never clears it (agent exited, link dropped) never leaves the card dimmed for good.
  const [sentFor, setSentFor] = useAnswerHold<string>(ANSWER_HOLD_MS, (askId) => {
    if (sending.current === askId) sending.current = undefined;
  });
  const [keyPendingFor, setKeyPendingFor] = useAnswerHold<string>(ANSWER_HOLD_MS, (askId) => {
    if (sending.current === askId) sending.current = undefined;
  });
  // The last reply's refusal, scoped to its ask id so switching questions or a late rejection from a prior ask never leaks onto a new card.
  const [refused, setRefused] = useState<{ askId: string; reason?: string } | undefined>();
  // The row under the pointer, scoped to its ask id so sequential item ids never carry a stale hover preview across questions.
  const [hovered, setHovered] = useState<{ askId: string; item: string; row: number } | undefined>();
  const currentAskId = useRef(question.id);
  useLayoutEffect(() => {
    currentAskId.current = question.id;
  }, [question.id]);
  // Where the preview draws (previewLayout.experiment.ts); read once per card.
  const [layout] = useState<QuestionPreviewLayout>(() => experimentArm(questionPreviewLayout));
  // A new snapshot of the same ask keeps choices; another ask starts fresh.
  let state = stored;
  if (stored.question !== question) {
    state = stored.question.id === question.id ? updateCard(stored, question) : cardState(question);
    setStored(state);
  }
  const sent = sentFor === question.id;
  const activeRefused = refused?.askId === question.id ? refused : undefined;
  const item = activeItem(state);
  const highlighted = highlightedRow(state, item);

  const refuseReply = useCallback(
    (askId: string, error: unknown) => {
      // The ask stays pending: say why and take input again.
      if (sending.current === askId) sending.current = undefined;
      setSentFor((current) => (current === askId ? undefined : current));
      // A late rejection from an earlier question must not overwrite the current question's refusal state.
      if (currentAskId.current !== askId) return;
      const known = knownRefusalText(error);
      if (known) {
        setRefused({ askId, reason: known });
        return;
      }
      const reason = localizedMessage(error);
      if (reason) setRefused({ askId, reason });
      else {
        console.warn("agent pane: an answer was refused", error);
        setRefused({ askId });
      }
    },
    [setSentFor],
  );
  const send = (sentReply: QuestionReply | undefined) => {
    if (!sentReply || sent || sending.current === question.id) return;
    sending.current = question.id;
    setSentFor(question.id);
    setRefused(undefined);
    const askId = question.id;
    Promise.resolve(onReply(sentReply)).catch((error: unknown) => refuseReply(askId, error));
  };
  useEffect(() => {
    const view = group.current?.ownerDocument.defaultView;
    if (!view) return;
    let currentRequest: string | undefined;
    const receive = (event: Event) => {
      const request = (event as QuestionKeyRequestEvent).detail;
      if (
        !request ||
        request.sessionId !== question.source.session ||
        request.permissionId !== (question.source.permission ?? question.id)
      )
        return;
      currentRequest = request.id;
      sending.current = question.id;
      // Mark only the card busy: disabling Other or changing its editing state before the native host redeems its snapshot would revoke the DOM evidence it checks.
      setKeyPendingFor(question.id);
      setRefused(undefined);
      void request.result.then(
        () => {
          if (currentRequest !== request.id) return;
          setKeyPendingFor(undefined);
          setSentFor(question.id);
        },
        (error: unknown) => {
          if (currentRequest !== request.id) return;
          setKeyPendingFor(undefined);
          refuseReply(question.id, error);
        },
      );
    };
    view.addEventListener(QUESTION_KEY_REQUEST_EVENT, receive);
    return () => {
      currentRequest = undefined;
      view.removeEventListener(QUESTION_KEY_REQUEST_EVENT, receive);
    };
  }, [question.id, question.source.session, question.source.permission, refuseReply, setKeyPendingFor, setSentFor]);
  /// Gives the keyboard back: the composer claims an idle keyboard on this event (composerFocus.ts).
  const resign = () => {
    const card = group.current;
    const focused = card?.ownerDocument.activeElement;
    if (focused instanceof HTMLElement && (card?.contains(focused) || bar.current?.contains(focused))) focused.blur();
    const view = card?.ownerDocument.defaultView ?? window;
    view.dispatchEvent(new view.Event(COMPOSER_READY_EVENT));
  };
  // A yes-or-no ask (consentChoice) draws as two buttons, no list, Skip or Submit.
  const consent = consentChoice(question);
  const skip = () => {
    if (sent) return;
    send(declineReply(question));
    resign();
  };
  const apply = (effect: CardEffect, next: CardState, input: CardInput, keyboardInList: boolean) => {
    const card = group.current;
    if (effect.type === "submit") {
      try {
        send(reply(question, effect.answer));
      } catch (error) {
        if (!(error instanceof QuestionProblemError)) throw error;
      }
      return;
    }
    if (effect.type === "resign") {
      resign();
      return;
    }
    if (!card) return;
    // Focus follows the highlight (roving tab stop) while the keyboard is in the list; a clicked row takes it; Other's field takes it while editing.
    if (next.editingOther) card.querySelector<HTMLTextAreaElement>(".acpmux-question-other textarea")?.focus();
    else if (
      keyboardInList ||
      input.type === "click" ||
      input.type === "next" ||
      input.type === "up" ||
      input.type === "down"
    )
      card.querySelector<HTMLElement>(`[data-row="${highlightedRow(next)}"]`)?.focus();
  };
  const dispatch = (input: CardInput) => {
    if (sent) return;
    const step = sendCard(state, input);
    const card = group.current;
    const focused = card?.ownerDocument.activeElement;
    // Whether the keyboard is in the list or Other field (it may unmount during the update).
    const inList =
      focused instanceof HTMLElement &&
      focused.closest(".acpmux-question-rows, .acpmux-question-other, .acpmux-question-other-choice") !== null;
    flushSync(() => setStored(step.state));
    apply(step.effect, step.state, input, inList || focused === card);
  };
  const onKeyDown = (event: KeyboardEvent) => {
    // WebKit sends the Enter committing an IME candidate after compositionend, as keyCode 229.
    if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
    // A consent's Return (or ⌘↩) is Allow, except on a focused Not now, which presses that.
    if (consent && event.key === "Enter" && !event.ctrlKey && !event.altKey && !event.shiftKey) {
      if (!event.metaKey && (event.target as HTMLElement).closest(".acpmux-question-skip")) return;
      event.preventDefault();
      if (!event.repeat) dispatch({ type: "number", value: consent.accept + 1 });
      return;
    }
    // ⌘↩ submits from anywhere in the card, Other included. With nothing chosen it acts like Enter: the highlighted row, then Submit once every item is answered.
    if (event.key === "Enter" && event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
      event.preventDefault();
      if (!event.repeat) dispatch(canSubmit(state) ? { type: "submit" } : { type: "confirm" });
      return;
    }
    const target = event.target as HTMLElement;
    const inOther = target.closest(".acpmux-question-other") !== null;
    // Ctrl-N/P navigate the list, never edit text in Other.
    if (event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey && !inOther) {
      const key = event.key.toLowerCase();
      if (key === "n" || key === "p") {
        event.preventDefault();
        dispatch({ type: key === "n" ? "down" : "up" });
        return;
      }
    }
    if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
    if (event.key === "Escape") {
      event.preventDefault();
      if (!event.repeat) skip();
      return;
    }
    // A consent has no list, so number and arrow keys pick nothing, but are consumed so a digit never reaches the composer as text.
    if (consent) {
      if (/^[1-9]$|^Arrow(?:Up|Down)$/.test(event.key)) event.preventDefault();
      return;
    }
    // In Other, plain Enter submits; Shift-Enter and other editing keys stay native.
    if (inOther) {
      if (event.key !== "Enter") return;
    } else if (
      target.closest(".acpmux-question-actions, .acpmux-question-bar") &&
      !/^[1-9]$|^Arrow(?:Up|Down)$/.test(event.key)
    ) {
      return; // Enter and Space press the focused Submit, Skip or tab button.
    }
    const input = inputForKey(event.key);
    if (!input) return;
    event.preventDefault();
    if (event.repeat && !REPEATS.has(event.key)) return;
    dispatch(input);
  };
  // Keys reach the card from focused rows, field and buttons, so it listens natively (the fieldset is a group, not a control). It runs before the composer's document listener, which skips prevented keys.
  useEffect(() => {
    const element = group.current;
    if (!element) return;
    // ui-allow: keys are the shared AgentQuestionCardState inputs (number keys, roving highlight, items), which no src/ui widget offers; the Mac card answers the same keys.
    const header = bar.current;
    element.addEventListener("keydown", onKeyDown);
    header?.addEventListener("keydown", onKeyDown);
    return () => {
      element.removeEventListener("keydown", onKeyDown);
      header?.removeEventListener("keydown", onKeyDown);
    };
  });
  // A new ask takes an idle keyboard so keys work without a click. Only on arrival: later snapshots leave focus where the person put it.
  const arrived = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    const card = group.current;
    if (!card || arrived.current === question.id) return;
    const doc = card.ownerDocument;
    if (hidden) {
      arrived.current = question.id;
      return;
    }
    const focusArrival = () => {
      if (isPageHidden(doc)) return false;
      if (arrived.current === question.id) return true;
      arrived.current = question.id;
      if (!keyboardIsIdle(doc)) return true;
      const target = consent ? ".acpmux-question-submit" : `[data-row="${highlightedRow(state)}"]`;
      focusRoute(card.querySelector<HTMLElement>(target), "system", "an agent's question");
      return true;
    };
    if (focusArrival()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((pageHidden) => {
      if (!active || pageHidden) return;
      stop();
      stop = () => {};
      focusArrival();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  });
  const goToItem = (index: number) => {
    if (sent || keyPendingFor === question.id) return;
    let next = state;
    while (next.activeItem !== index) {
      const step = sendCard(next, { type: index > next.activeItem ? "nextItem" : "previousItem" });
      if (step.state.activeItem === next.activeItem) break;
      next = step.state;
    }
    flushSync(() => setStored(next));
    // Focus that question's rows so arrows and Return answer it (the card leaves both keys to a focused tab button).
    group.current?.querySelector<HTMLElement>(`[data-row="${highlightedRow(next)}"]`)?.focus();
  };

  if (!item) return null;
  if (consent) {
    const accept = item.options[consent.accept]!;
    const reject = item.options[consent.reject]!;
    return (
      <fieldset
        ref={group}
        id={id}
        hidden={hidden}
        className="acpmux-question"
        data-consent=""
        aria-labelledby={legendId}
        aria-busy={sent || keyPendingFor === question.id || undefined}
        data-cmux-question-session={question.source.session}
        data-cmux-question-id={question.source.permission ?? question.id}
        data-cmux-question-enter-reply={enterReply(question, state)}
      >
        <legend id={legendId} className="acpmux-question-head">
          <span className="acpmux-hidden-label">
            {t("question.asking", { agent: question.source.agentName ?? t("question.agent") })}
          </span>
          <span className="acpmux-question-prompt">
            {inlineText(item.prompt)}
            {accept.detail && <span className="acpmux-question-scope">{inlineText(accept.detail)}</span>}
          </span>
        </legend>
        {activeRefused && (
          <p className="acpmux-question-error" role="alert">
            {/* retry-prompt-ok: answering again re-sends the answer to the agent, the person chooses to */}
            {t("question.replyFailed")}
            {activeRefused.reason && " "}
            {activeRefused.reason && <span className="acpmux-question-error-reason">{activeRefused.reason}</span>}
          </p>
        )}
        <div className="acpmux-question-actions">
          <WithFacts facts={[{ value: reject.detail ?? "" }]}>
            {(facts) => (
              <button
                {...facts}
                type="button"
                className="acpmux-question-skip"
                aria-keyshortcuts="Escape"
                disabled={sent}
                onClick={skip}
              >
                {inlineText(reject.label)}
                <KeyHint keys="esc" aria-hidden="true" />
              </button>
            )}
          </WithFacts>
          <button
            type="button"
            className="acpmux-question-submit"
            aria-keyshortcuts="Enter"
            disabled={sent}
            onClick={() => dispatch({ type: "number", value: consent.accept + 1 })}
          >
            {inlineText(accept.label)}
            <KeyHint keys="↩" aria-hidden="true" />
          </button>
        </div>
      </fieldset>
    );
  }
  const hoveredRow = hovered?.askId === question.id && hovered.item === item.id ? hovered.row : undefined;
  const previewOption = shownPreview(item.options, [hoveredRow, highlighted]);
  const showPreview = hasPreviews(item);
  const preview = showPreview && previewOption && (
    <OptionPreview id={previewId} t={t} option={previewOption} inline={layout === "inline"} />
  );
  const multi = item.multiSelect;
  const draft = state.otherDrafts[item.id] ?? "";
  const ready = canSubmit(state) && !sent;
  // The primary button says Next while another question is open, else Submit. A Submit that cannot send yet names the questions it waits for, never a silent pill.
  const action = primaryAction(state);
  const waitingFor =
    action === "submit" && !ready && !sent && state.question.items.length > 1
      ? unansweredItems(state).map((index) => {
          const each = state.question.items[index]!;
          return each.header ?? t("question.step", { n: index + 1, count: state.question.items.length });
        })
      : [];
  const agent = question.source.agentName ?? t("question.agent");
  // A multi-question ask keeps one size while paging (#56534): the other questions sit in the shown one's grid cells, hidden and inert, so title and rows take the tallest question's room and the buttons stay put.
  const many = state.question.items.length > 1;
  const others = many ? state.question.items.filter((each) => each.id !== item.id) : [];
  const other = item.allowsOther && (
    <OtherRow
      t={t}
      row={item.options.length}
      editing={state.editingOther}
      draft={draft}
      multi={multi}
      highlighted={isOtherRow(highlighted, item)}
      chosen={draft.trim() !== ""}
      disabled={sent}
      onChoose={() => dispatch({ type: "click", row: item.options.length })}
      onHover={() => setHovered({ askId: question.id, item: item.id, row: item.options.length })}
      onText={(text) => dispatch({ type: "otherText", text })}
    />
  );
  return (
    <>
      {!hidden && (
        <div className="acpmux-question-bar" ref={bar}>
          <span>
            <NeedsYouLabel />
          </span>
          <div className="acpmux-question-bar-actions">
            {/* The questions Send still waits for: one line beside the pager that steps to them, so
                it never adds a line under the rows when the last question shows (#56534). */}
            {waitingFor.length > 0 && (
              <span id={hintId} className="acpmux-question-hint">
                {t("question.answerToSubmit", { questions: listFormat.format(waitingFor) })}
              </span>
            )}
            {many && (
              <div className="acpmux-question-navigation">
                {/* Both steps draw the one chevron (the previous one mirrored), and their tooltips
                    open above the bar, never over the question under it (#56534). */}
                <button
                  type="button"
                  className="acpmux-question-nav-button"
                  data-step="previous"
                  aria-label={t("hat.questions.previous")}
                  title={t("hat.questions.previous")}
                  data-tooltip-side="top"
                  disabled={sent || keyPendingFor === question.id || state.activeItem === 0}
                  onClick={() => goToItem(state.activeItem - 1)}
                >
                  <ChevronRight size={12} />
                </button>
                <span
                  className="acpmux-question-position"
                  aria-live="polite"
                  aria-label={t("question.step", { n: state.activeItem + 1, count: state.question.items.length })}
                >
                  {t("hat.questions.position", { n: state.activeItem + 1, total: state.question.items.length })}
                </span>
                <button
                  type="button"
                  className="acpmux-question-nav-button"
                  aria-label={t("hat.questions.next")}
                  title={t("hat.questions.next")}
                  data-tooltip-side="top"
                  disabled={
                    sent || keyPendingFor === question.id || state.activeItem === state.question.items.length - 1
                  }
                  onClick={() => goToItem(state.activeItem + 1)}
                >
                  <ChevronRight size={12} />
                </button>
              </div>
            )}
            <CardDismiss label={t("message.dismiss")} onDismiss={onDismiss} />
          </div>
        </div>
      )}
      <fieldset
        ref={group}
        id={id}
        hidden={hidden}
        className="acpmux-question"
        role={multi ? "group" : "radiogroup"}
        aria-labelledby={legendId}
        aria-busy={sent || keyPendingFor === question.id || undefined}
        data-cmux-question-session={question.source.session}
        data-cmux-question-id={question.source.permission ?? question.id}
        data-cmux-question-enter-reply={enterReply(question, state)}
        data-preview={showPreview || undefined}
        data-preview-layout={showPreview ? layout : undefined}
      >
        <legend id={legendId} className="acpmux-question-head">
          <span className="acpmux-hidden-label">{t("question.asking", { agent })}</span>
          <span className="acpmux-question-pages">
            <span className="acpmux-question-prompt">{inlineText(item.prompt)}</span>
            {others.map((each) => (
              <span key={each.id} className="acpmux-question-prompt-sizer" aria-hidden="true" inert>
                {inlineText(each.prompt)}
              </span>
            ))}
          </span>
        </legend>
        <div className="acpmux-question-pages">
          <div
            className="acpmux-question-body"
            data-preview={showPreview || undefined}
            data-preview-layout={showPreview ? layout : undefined}
          >
            <div className="acpmux-question-rows" onMouseLeave={() => setHovered(undefined)}>
              {item.options.map((option, row) => {
                const chosen = isChosen(state, option, item);
                const key = row < 9 ? String(row + 1) : undefined;
                return (
                  <React.Fragment key={option.id}>
                    <button
                      type="button"
                      className="acpmux-question-row"
                      data-focus-ring="row"
                      role={multi ? "checkbox" : "radio"}
                      aria-checked={chosen}
                      aria-keyshortcuts={key}
                      aria-disabled={sent || undefined}
                      data-row={row}
                      data-highlighted={row === highlighted || undefined}
                      // ui-allow: roving tab stop follows the reducer's highlighted row (radio and checkbox rows).
                      tabIndex={row === highlighted ? 0 : -1}
                      onClick={() => dispatch({ type: "click", row })}
                      onDoubleClick={() => dispatch({ type: "doubleClick", row })}
                      onMouseEnter={() => setHovered({ askId: question.id, item: item.id, row })}
                    >
                      {multi ? (
                        <ChoiceMark multi chosen={chosen} />
                      ) : (
                        <span className="acpmux-question-number" data-chosen={chosen || undefined} aria-hidden="true">
                          {row + 1}
                        </span>
                      )}
                      <span className="acpmux-question-text">
                        <span className="acpmux-question-label">{inlineText(option.label)}</span>
                        {option.detail && <span className="acpmux-question-detail">{inlineText(option.detail)}</span>}
                      </span>
                    </button>
                    {layout === "inline" && option === previewOption && preview}
                  </React.Fragment>
                );
              })}
            </div>
            {layout !== "inline" && preview}
          </div>
          {others.map((each) => (
            <RowsSizer key={each.id} item={each} t={t} layout={layout} />
          ))}
        </div>
        {activeRefused && (
          <p className="acpmux-question-error" role="alert">
            {/* retry-prompt-ok: answering again re-sends the answer to the agent, the person chooses to */}
            {t("question.replyFailed")}
            {activeRefused.reason && " "}
            {activeRefused.reason && <span className="acpmux-question-error-reason">{activeRefused.reason}</span>}
          </p>
        )}
        {/* Bare (no gap or hairline over it) only when no question of the ask has options, so a free-text
            page of a longer ask keeps the footer where the others put it. */}
        <div
          className="acpmux-question-footer"
          data-bare={state.question.items.every((each) => each.options.length === 0) || undefined}
        >
          {other ||
            // A page with no typed answer keeps its room when another question of the ask has one, so
            // a narrow card wraps Skip and Send under it on every page or on none. The room is the
            // answer row's own words, unseen: an empty box shrank under the row's least width and kept
            // Skip and Send beside it where the row wrapped them (28 px of shift at 340 px).
            (others.some((each) => each.allowsOther) && (
              <span className="acpmux-question-row acpmux-question-other-room" aria-hidden="true" inert>
                <EditMark />
                <span className="acpmux-question-text">
                  <span className="acpmux-question-label">{t("question.otherPlaceholder")}</span>
                </span>
              </span>
            ))}
          <div className="acpmux-question-actions">
            <button
              type="button"
              className="acpmux-question-skip"
              aria-keyshortcuts="Escape"
              disabled={sent}
              onClick={skip}
            >
              {t("question.skip")}
              <KeyHint keys="esc" aria-hidden="true" />
            </button>
            {/* In an ask of several questions the button is as wide as Next and Send both, so Skip
                stays put when it turns from one to the other. */}
            {action === "next" ? (
              <button
                type="button"
                className="acpmux-question-submit"
                data-action="next"
                disabled={sent}
                onClick={() => dispatch({ type: "next" })}
              >
                <SwapLabel shown={t("question.next")} other={many ? t("composer.send") : undefined} />
              </button>
            ) : (
              <button
                type="button"
                className="acpmux-question-submit"
                aria-keyshortcuts="Meta+Enter"
                aria-describedby={waitingFor.length > 0 ? hintId : undefined}
                disabled={!ready}
                onClick={() => dispatch({ type: "submit" })}
              >
                <SwapLabel shown={t("composer.send")} other={many ? t("question.next") : undefined} />
                <span className="acpmux-question-keys">
                  <KeyHint keys="⌘↩" aria-hidden="true" />
                </span>
              </button>
            )}
          </div>
        </div>
      </fieldset>
    </>
  );
}

/// A question not shown, drawn only for its room (#56534): its rows' marks, labels and details on the shown rows' metrics, plus its opening preview (first option's), in the shown rows' grid cell, hidden and inert.
function RowsSizer({
  item,
  t,
  layout,
}: {
  item: AgentQuestion["items"][number];
  t: Translate;
  layout: QuestionPreviewLayout;
}) {
  const sizerId = useId();
  const previews = hasPreviews(item);
  const previewOption = previews ? shownPreview(item.options, [0]) : undefined;
  const preview = previewOption && (
    <OptionPreview id={sizerId} t={t} option={previewOption} inline={layout === "inline"} />
  );
  return (
    <div
      className="acpmux-question-body acpmux-question-rows-sizer"
      data-preview={previews || undefined}
      data-preview-layout={previews ? layout : undefined}
      aria-hidden="true"
      inert
    >
      <div className="acpmux-question-rows">
        {item.options.map((option) => (
          <React.Fragment key={option.id}>
            <div className="acpmux-question-row-sizer">
              <span className="acpmux-question-number" />
              <span className="acpmux-question-text">
                <span className="acpmux-question-label">{inlineText(option.label)}</span>
                {option.detail && <span className="acpmux-question-detail">{inlineText(option.detail)}</span>}
              </span>
            </div>
            {layout === "inline" && option === previewOption && preview}
          </React.Fragment>
        ))}
      </div>
      {layout !== "inline" && preview}
    </div>
  );
}

/// A button label holding the room of another it turns into (Next and Send), so neighbors never move. The other is hidden from sight and assistive tech.
function SwapLabel({ shown, other }: { shown: string; other: string | undefined }) {
  if (other === undefined) return <>{shown}</>;
  return (
    <span className="acpmux-question-swap">
      <span>{shown}</span>
      <span aria-hidden="true">{other}</span>
    </span>
  );
}

/// The highlighted (or hovered) option's preview, labelled with its option. In `inline` layout it opens under that row.
function OptionPreview({ id, t, option, inline }: { id: string; t: Translate; option: Option; inline: boolean }) {
  return (
    <section
      className="acpmux-question-preview"
      data-inline={inline || undefined}
      data-format={option.preview?.format}
      aria-labelledby={id}
    >
      <span id={id} className="acpmux-question-preview-label">
        {t("question.preview", { option: plainText(option.label) })}
      </span>
      {option.preview?.format === "html" ? (
        <HtmlPreview html={option.preview.text} title={t("question.preview", { option: plainText(option.label) })} />
      ) : (
        <pre>{previewText(option.preview?.text ?? "")}</pre>
      )}
    </section>
  );
}

/// The "Other" row: like the options until chosen, then an inline text field.
function OtherRow({
  t,
  row,
  editing,
  draft,
  multi,
  highlighted,
  chosen,
  disabled,
  onChoose,
  onHover,
  onText,
}: {
  t: Translate;
  row: number;
  editing: boolean;
  draft: string;
  multi: boolean;
  highlighted: boolean;
  chosen: boolean;
  disabled: boolean;
  onChoose(): void;
  /// Pointer entered the row: it has no preview, so the highlighted option's shows.
  onHover(): void;
  onText(text: string): void;
}) {
  const field = useRef<HTMLTextAreaElement>(null);
  useLayoutEffect(() => {
    const node = field.current;
    const view = node?.ownerDocument.defaultView;
    if (!node || view?.CSS?.supports?.("field-sizing", "content")) return;
    const doc = node.ownerDocument;
    let active = true;
    let pending = false;
    // macOS 14 WebKit keeps rows=1 fixed; resize before painting each edit.
    const resize = () => {
      node.style.height = "auto";
      node.style.height = `${node.scrollHeight}px`;
    };
    let width = 0;
    if (isPageHidden(doc)) {
      pending = true;
    } else {
      resize();
      width = node.clientWidth;
    }
    const stopResize = observeElementResize(node, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const nextWidth = node.clientWidth;
      if (nextWidth <= 0 || nextWidth === width) return;
      width = nextWidth;
      return () => {
        if (active && node.isConnected && node.clientWidth > 0) resize();
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pending || !active) return;
      pending = false;
      const nextWidth = node.clientWidth;
      if (nextWidth <= 0) return;
      width = nextWidth;
      if (node.isConnected) resize();
    }, doc);
    return () => {
      active = false;
      stopResize();
      stopVisibility();
    };
  }, [draft, editing]);

  const key = row < 9 ? String(row + 1) : undefined;
  if (editing)
    return (
      <div
        className="acpmux-question-row acpmux-question-other"
        data-row-editing="true"
        data-highlighted={highlighted || undefined}
        onMouseEnter={onHover}
      >
        <EditMark chosen={chosen} />
        <textarea
          ref={field}
          rows={1}
          aria-label={t("question.other")}
          placeholder={t("question.otherPlaceholder")}
          value={draft}
          disabled={disabled}
          onChange={(event) => onText(event.currentTarget.value)}
        />
      </div>
    );
  return (
    <button
      type="button"
      className="acpmux-question-row acpmux-question-other-choice"
      data-focus-ring="row"
      role={multi ? "checkbox" : "radio"}
      aria-checked={chosen}
      aria-keyshortcuts={key}
      aria-disabled={disabled || undefined}
      data-row={row}
      data-highlighted={highlighted || undefined}
      // ui-allow: roving tab stop follows the reducer's highlighted row.
      tabIndex={highlighted ? 0 : -1}
      onClick={onChoose}
      onMouseEnter={onHover}
    >
      <EditMark chosen={chosen} />
      <span className="acpmux-question-text">
        <span className="acpmux-question-label">{t("question.otherPlaceholder")}</span>
        {chosen && <span className="acpmux-question-detail">{draft.trim()}</span>}
      </span>
    </button>
  );
}

/// The custom answer's mark: a pencil in the number square, aligned with the rows above.
function EditMark({ chosen }: { chosen?: boolean }) {
  return (
    <span className="acpmux-question-number" data-edit="" data-chosen={chosen || undefined} aria-hidden="true">
      <Icon name="action.edit" size={12} />
    </span>
  );
}

/// A row's radio, or checkbox when the item takes several answers. Decoration: the row carries role and aria-checked (Other has neither, yet shows its mark).
function ChoiceMark({ multi, chosen }: { multi: boolean; chosen: boolean }) {
  return (
    <span
      className="acpmux-question-mark"
      data-multi={multi || undefined}
      data-chosen={chosen || undefined}
      aria-hidden="true"
    >
      {multi && chosen && <Check size={12} />}
    </span>
  );
}

/// Who answered and where, when the owner says: "Answered by Lawrence on Lawrence's iPhone".
function respondentLine(t: Translate, answer: Answer): string | undefined {
  const name = answer.respondent?.displayName;
  const device = answer.respondent?.device;
  if (name && answer.respondent?.isSession) return t("question.answeredBySession", { name });
  if (name && device) return t("question.answeredBy", { name, device });
  if (name) return t("question.answeredByName", { name });
  if (device) return t("question.answeredOn", { device });
  // The person's app answered for another of their devices, named only by install id.
  if (answer.respondent?.isRemote) return t("question.answeredElsewhere");
  return undefined;
}

/// An answered ask collapses to a compact card in the transcript (Claude desktop's, Leo 2026-10-29): each question, chosen answers (with Other text) in grey, then who answered on which device.
function AnsweredQuestion({ question, answer }: { question: AgentQuestion; answer: Answer }) {
  const t = useT();
  const by = respondentLine(t, answer);
  return (
    <div
      className="acpmux-question-answered ui-glass cv-user__bubble"
      data-remote={answer.respondent?.isRemote || undefined}
    >
      <span className="acpmux-hidden-label">{t("question.answered")}</span>
      {question.items.map((item) => {
        const chosen = itemAnswerText(item, answer);
        return (
          <div key={item.id} className="acpmux-question-answered-item">
            <span className="acpmux-question-answered-prompt">{inlineText(item.prompt)}</span>
            <span className="acpmux-question-answered-answer">
              {chosen === "" ? t("question.outcome.none") : inlineText(chosen)}
            </span>
          </div>
        );
      })}
      {by && <span className="acpmux-question-answered-by">{by}</span>}
    </div>
  );
}

/// An ask that ended unanswered: the same card with how it ended in the answer's place when recorded (Skipped, turn stopped, or Answered in chat), else Not answered.
function CancelledQuestion({ question }: { question: AgentQuestion }) {
  const t = useT();
  const reason = question.state.kind === "cancelled" ? question.state.reason : undefined;
  const outcome =
    reason === "skipped"
      ? "question.outcome.skipped"
      : reason === "stopped"
        ? "question.outcome.stopped"
        : reason === "answeredInChat"
          ? "question.outcome.answeredInChat"
          : "question.outcome.none";
  return (
    <div className="acpmux-question-cancelled" data-reason={reason}>
      {question.items.map((item) => (
        <span key={item.id} className="acpmux-question-answered-prompt">
          {inlineText(item.prompt)}
        </span>
      ))}
      <span className="acpmux-question-answered-answer">{t(outcome)}</span>
    </div>
  );
}
