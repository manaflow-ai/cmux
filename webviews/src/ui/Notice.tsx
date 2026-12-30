// The one system for transient and attention UI in shared web (leo-workspace design/notifications.md):
// four kinds, one card, one queue.
//
// - `toast`: transient information or success, optional Undo; it leaves on its own (NoticeStack).
// - `warning`: stays until what it is about is resolved; inline or a banner.
// - `ask`: needs an answer; buttons, and an optional checkmark ("Ask me first") wired to a setting,
//   so an agent's permission-type card can default to doing the thing and still let the person ask.
// - `error`: something failed; Retry leads, always first and the one filled button. Never red slabs:
//   the kind shows in a small mark and the title, the card stays quiet glass (Leo 2026-10-29 on
//   recovery cards). retry-prompt-ok: `retry` is only for a retry with a cost or side effect the person
//   chooses (a session start, a re-sent message); a read that asking again clears gets no Retry, it asks
//   again on its own (agent-session/acpmux/autoRetry.ts; Leo 2026-11-22: "vacuous decisions like that
//   should be just done").
//
// A notice opens in one frame and may fade out (menus and popovers have no fade-in; rulings.md). It
// never moves the caret: it takes focus only when the person tabs into it. Escape inside it dismisses
// it when it can be dismissed. Native calls forward into the same card through the host's cards
// (toolCards) rather than drawing their own.
import { Checkbox } from "@base-ui/react/checkbox";
import { useId, useRef, type KeyboardEvent, type ReactNode } from "react";
import { Spinner } from "../agent-session/acpmux/conversation/Spinner";
import { Button } from "./Button";
import { cx } from "./cx";
import { DismissButton } from "./DismissButton";
import { useNoticeMorph } from "./noticeMorph";
import type { ToastLook } from "./toastsV2.experiment";
import "./controls.css";
import "./notice.css";

export type NoticeKind = "toast" | "warning" | "ask" | "error";
/** inline: in the flow of its surface (above a composer, in a form); banner: across the top of a
 * page; stack: one of NoticeStack's toasts, over the surface. */
export type NoticePlacement = "inline" | "banner" | "stack";
/** A toast that tracks work (NoticeQueue.promise): a spinner while it runs, then its result, in the
 * same card. */
export type NoticeState = "working" | "success" | "error";

export interface NoticeAction {
  id: string;
  label: string;
  onSelect?(): void;
  /** A link the host opens outside the page on the person's click (PageNavigation), drawn as a button. */
  href?: string;
  /** The one filled button. Without one, an ask fills its first action; other kinds fill none. */
  primary?: boolean;
  /** The button's tooltip: its scope, said nowhere else. */
  hint?: string;
  disabled?: boolean;
  /** A form's submit button (an ask with a field). */
  submit?: boolean;
}

/** The checkmark under an ask ("Ask me first", "Don't ask again"): a setting, so it is controlled. */
export interface NoticeCheck {
  label: string;
  checked: boolean;
  onCheckedChange(checked: boolean): void;
  hint?: string;
}

export interface NoticeProps {
  kind: NoticeKind;
  placement?: NoticePlacement;
  /** One short line. */
  title?: ReactNode;
  /** The sentence under the title, or the only line. */
  message?: ReactNode;
  /** Before the text: the kind's mark by default; a spinner while working. */
  leading?: ReactNode;
  /** An error's Retry: always the first button and the filled one. retry-prompt-ok: only for a costly retry. */
  retry?: { label: string; onRetry(): void; disabled?: boolean; hint?: string };
  actions?: readonly NoticeAction[];
  check?: NoticeCheck;
  /** The ×, and Escape while focus is inside. The × has no text, so `dismissLabel` names it. */
  onDismiss?(): void;
  dismissLabel?: string;
  /** Extra content between the text and the buttons (a field). */
  children?: ReactNode;
  className?: string;
  /** Forwarded for a host's checks and the stack's hover. */
  id?: string;
  /** A toast shown again while it was up: how many times, drawn as `×2` after its text. */
  count?: number;
  /** Work it tracks: the lead is a spinner while working, then a check or the error's mark. */
  state?: NoticeState;
  /** The toasts-v2 experiment's arm (toastsV2.experiment.ts); `off` draws today's card.
   * @status experimental */
  look?: ToastLook;
  /** A stack toast's glass is the App's own toast glass under the page (glass/hostGlass.ts), as its
   * native toasts are drawn; false (the default) keeps the page's floating material. NoticeStack
   * passes the toast-glass experiment's arm (`experiments.toastGlass`, off by default).
   * @status experimental */
  hostGlass?: boolean;
}

/** The buttons in their order: an error's Retry first, then the actions; which one is filled. */
export function noticeButtons(
  kind: NoticeKind,
  actions: readonly NoticeAction[] = [],
  retry?: NoticeProps["retry"],
): { action: NoticeAction; filled: boolean }[] {
  const all: NoticeAction[] = retry
    ? [
        {
          id: "retry",
          label: retry.label,
          onSelect: retry.onRetry,
          disabled: retry.disabled,
          hint: retry.hint,
          primary: true,
        },
      ]
    : [];
  for (const action of actions) all.push(retry ? { ...action, primary: false } : action);
  let filled = all.findIndex((action) => action.primary);
  if (filled < 0 && kind === "ask" && all.length > 0) filled = 0;
  return all.map((action, index) => ({ action, filled: index === filled }));
}

/** The role a notice of `kind` takes: an error interrupts, an ask is a group to answer, the rest are
 * polite status. */
export function noticeRole(kind: NoticeKind): "alert" | "group" | "status" {
  return kind === "error" ? "alert" : kind === "ask" ? "group" : "status";
}

export function Notice({
  kind,
  placement = "inline",
  title,
  message,
  leading,
  retry,
  actions,
  check,
  onDismiss,
  dismissLabel,
  children,
  className,
  id,
  count = 1,
  state,
  look = "off",
  hostGlass = false,
}: NoticeProps) {
  const titleId = useId();
  const messageId = useId();
  const v2 = look !== "off";
  // v2: a toast's first answer (its Undo) is the one ink-filled button.
  const buttons = noticeButtons(kind, actions, retry).map((button, index) => ({
    ...button,
    ink: v2 && kind === "toast" && index === 0,
  }));
  const role = noticeRole(kind);
  const onKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    if (
      event.key !== "Escape" ||
      !onDismiss ||
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey
    )
      return;
    event.preventDefault();
    event.stopPropagation();
    onDismiss();
  };
  const mark =
    leading ??
    (state === "working" ? (
      <NoticeSpinner />
    ) : state === "success" ? (
      <NoticeMark kind="success" />
    ) : kind === "toast" ? null : (
      <NoticeMark kind={kind} />
    ));
  const floats = hostGlass && placement === "stack";
  const card = useRef<HTMLElement>(null);
  // v2: a change of state or text moves the card's box from the old size to the new (noticeMorph.ts).
  const plainTitle = typeof title === "string" ? title : "";
  const plainMsg = typeof message === "string" ? message : "";
  const morphKey = v2
    ? `${kind.length}:${kind}|${(state ?? "").length}:${state ?? ""}|${plainTitle.length}:${plainTitle}|${plainMsg}`
    : undefined;
  useNoticeMorph(card, morphKey);
  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape closes the notice from its buttons, checkmark or field.
    <section
      ref={card}
      id={id}
      className={cx("ui-notice ui-glass", className)}
      data-surface-role={kind === "toast" ? "toast" : "card"}
      // A toast over its surface is a `floating` surface (design-system-decisions B1): the App's toast glass
      // under the page where the App draws it (glass-raycast-parity.md "Web popups"), else the page's
      // floating material. Inline and banner notices sit on their surface and take no host glass.
      data-host-glass={floats ? "popover" : undefined}
      data-host-glass-role={floats ? "toast" : undefined}
      data-host-glass-cover={floats ? "" : undefined}
      data-kind={kind}
      data-placement={placement}
      data-state={state}
      data-look={v2 ? look : undefined}
      // One material per surface: a notice without the App's toast glass keeps the page's material,
      // and says which (ui/glass/hostGlass.ts).
      data-page-glass={
        floats
          ? undefined
          : placement === "stack"
            ? "a stack toast on the page's floating material (experiments.toastGlass off)"
            : "an inline or banner notice in its page's flow, not floating"
      }
      role={role}
      aria-live={role === "group" ? "polite" : undefined}
      aria-labelledby={title ? titleId : message ? messageId : undefined}
      aria-describedby={title && message ? messageId : undefined}
      onKeyDown={onKeyDown}
    >
      <div className="ui-notice-main">
        {mark && <span className="ui-notice-lead">{mark}</span>}
        <div className="ui-notice-text">
          {title && (
            <span className="ui-notice-title selectable" id={titleId}>
              {title}
            </span>
          )}
          {message && (
            <span className="ui-notice-message selectable" id={messageId}>
              {message}
            </span>
          )}
        </div>
        {count > 1 && (
          <span className="ui-notice-count" data-count={count}>
            ×{count}
          </span>
        )}
      </div>
      {children && <div className="ui-notice-extra">{children}</div>}
      {(buttons.length > 0 || check) && (
        <div className="ui-notice-foot">
          {check && <NoticeCheckmark {...check} />}
          {buttons.length > 0 && (
            <div className="ui-notice-actions">
              {buttons.map(({ action, filled, ink }) =>
                // A disabled link is drawn as its disabled button, so it neither focuses nor opens.
                action.href && !action.disabled ? (
                  // A link the host opens outside the page (PageNavigation), in the button's look.
                  <a
                    key={action.id}
                    className="ui-button ui-btn ui-notice-link"
                    data-variant={filled ? "solid" : "ghost"}
                    data-size="sm"
                    data-notice-action={action.id}
                    data-ink={ink ? "" : undefined}
                    href={action.href}
                    /* tooltip-allow: the link names the action; the tooltip is its scope, shown nowhere else */
                    title={action.hint}
                    onClick={action.onSelect}
                  >
                    {action.label}
                  </a>
                ) : (
                  <Button
                    key={action.id}
                    type={action.submit ? "submit" : "button"}
                    variant={filled ? "solid" : "ghost"}
                    size="sm"
                    data-notice-action={action.id}
                    data-ink={ink ? "" : undefined}
                    disabled={action.disabled}
                    /* tooltip-allow: the button names the action; the tooltip is its scope, shown nowhere else */
                    title={action.hint}
                    onClick={action.submit ? undefined : action.onSelect}
                  >
                    {action.label}
                  </Button>
                ),
              )}
            </div>
          )}
        </div>
      )}
      {/* Last in the tab order: an answer or Retry comes before closing. */}
      {onDismiss && <DismissButton className="ui-notice-dismiss" label={dismissLabel} onDismiss={onDismiss} />}
    </section>
  );
}

/** The checkmark: a small box and its label, the whole row a click target. */
function NoticeCheckmark({ label, checked, onCheckedChange, hint }: NoticeCheck) {
  return (
    // tooltip-allow: the label names the setting; the tooltip says what it changes
    <label className="ui-notice-check" title={hint}>
      <Checkbox.Root
        className="ui-notice-check-box"
        checked={checked}
        onCheckedChange={(next) => onCheckedChange(next)}
      >
        <Checkbox.Indicator className="ui-notice-check-mark">
          <svg viewBox="0 0 12 12" width="12" height="12" aria-hidden="true">
            <path
              d="M2.5 6.2 4.9 8.6 9.5 3.6"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.5"
              strokeLinecap="round"
              strokeLinejoin="round"
            />
          </svg>
        </Checkbox.Indicator>
      </Checkbox.Root>
      <span>{label}</span>
    </label>
  );
}

/** The working mark: the one shared spinner (conversation/icons.tsx `Spinner`), turned by its own sheet
 * on the shared keyframes and clock (spinnerClock.ts). */
export function NoticeSpinner() {
  return <Spinner loading size={14} className="ui-notice-mark ui-notice-spinner" />;
}

/** The kind's small mark: a ring for an error, a triangle for a warning, a dot for an ask, a check
 * for work that succeeded. */
export function NoticeMark({ kind }: { kind: NoticeKind | "success" }) {
  return (
    <svg className="ui-notice-mark" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" data-kind={kind}>
      {kind === "success" ? (
        <>
          <circle cx="8" cy="8" r="6" fill="none" stroke="currentColor" strokeWidth="1.25" />
          <path
            d="M5.4 8.2 7.2 10l3.4-3.8"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.5"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        </>
      ) : kind === "error" ? (
        <>
          <circle cx="8" cy="8" r="6" fill="none" stroke="currentColor" strokeWidth="1.25" />
          <path d="M8 4.75v3.75M8 10.9v.35" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
        </>
      ) : kind === "warning" ? (
        <>
          <path d="M8 2.6 14 13H2Z" fill="none" stroke="currentColor" strokeWidth="1.25" strokeLinejoin="round" />
          <path d="M8 6.5v3M8 11.2v.3" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
        </>
      ) : (
        <circle cx="8" cy="8" r="3" fill="currentColor" />
      )}
    </svg>
  );
}
