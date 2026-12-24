// The alert before a mid-session account switch (accountSwitch.ts): what stays, then what the switch
// costs. An alert dialog, so a press outside never answers it. Return switches, Escape cancels, as the
// chat's Delete confirmation does.
import { useRef } from "react";
import { Dialog, DialogDescription, DialogTitle } from "../../ui/Dialog";
import { DialogButton } from "../../ui/DialogButton";
import type { AccountSwitchAsk } from "./accountSwitch";
import { useT } from "./i18n";
import "./accountSwitch.css";

export function AccountSwitchDialog({
  ask,
  turn,
  tasks,
}: {
  ask: AccountSwitchAsk;
  /** A turn runs now: the switch stops it. */
  turn: boolean;
  /** Subagents and background commands running now. */
  tasks: number;
}) {
  const t = useT();
  const confirm = useRef<HTMLButtonElement | null>(null);
  return (
    <Dialog
      open
      alert
      onOpenChange={(open) => {
        if (!open) ask.answer(false);
      }}
      initialFocus={confirm}
      className="ui-glass ui-glass-floats acpmux-account-switch"
      onKeyDown={(event) => {
        // The Return that picked the account, still held down, never confirms the alert it opened.
        if (event.key === "Enter" && event.repeat) event.preventDefault();
      }}
    >
      <DialogTitle>{t("accountSwitch.title", { account: ask.to })}</DialogTitle>
      <DialogDescription>{t("accountSwitch.keeps")}</DialogDescription>
      <ul data-testid="account-switch-points">
        {turn && <li data-point="turn">{t("accountSwitch.turn")}</li>}
        <li data-point="work">
          {tasks > 0
            ? t("accountSwitch.workRunning", {
                tasks: t(tasks === 1 ? "backgroundTasks.tasks.one" : "backgroundTasks.tasks.other", { n: tasks }),
              })
            : t("accountSwitch.work")}
        </li>
        <li data-point="cache">{t("accountSwitch.cache")}</li>
        <li data-point="limits">{t("accountSwitch.limits")}</li>
      </ul>
      <div className="acpmux-account-switch-actions">
        <DialogButton
          dialogKey="escape"
          className="ui-button ui-btn"
          data-variant="subtle"
          data-size="md"
          data-testid="account-switch-cancel"
          onClick={() => ask.answer(false)}
        >
          {t("accountSwitch.cancel")}
        </DialogButton>
        <DialogButton
          ref={confirm}
          dialogKey="return"
          className="ui-button ui-btn"
          data-variant="solid"
          data-size="md"
          data-testid="account-switch-confirm"
          onClick={() => ask.answer(true)}
        >
          {t("accountSwitch.confirm")}
        </DialogButton>
      </div>
    </Dialog>
  );
}
