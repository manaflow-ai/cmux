import { useContext, useState } from "react";
import type { AcpmuxRow } from "../model";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../../ui/Menu";
import { Tooltip } from "../../../ui/Tooltip";
import { Close } from "./icons";
import { MessageCopy, MessageFooterRow } from "./MessageActions";
import { ROW_ICON } from "./messageActionsModel";
import { markSteerPending } from "./PendingSteer";
import { TurnActionsContext } from "./turnActions";

export function InlineQueueControls({ row, readOnly }: { row: AcpmuxRow; readOnly: boolean }) {
  const t = useT();
  const { queuedMessages, queueRunning, queueNextPromptId } = useContext(TurnActionsContext);
  const [acting, setActing] = useState(false);
  const { inlineQueue, promptId } = row;
  const actions = readOnly || inlineQueue !== "queued" ? undefined : queuedMessages?.();
  const run = async (action: () => Promise<boolean>) => {
    setActing(true);
    try {
      await action().catch(() => false);
    } finally {
      setActing(false);
    }
  };
  const move = (offset: number) => {
    const movePrompt = actions?.move;
    if (!promptId || !movePrompt || acting) return;
    const position = actions?.position?.(promptId);
    if (!position) return;
    const next = position.index + offset;
    if (next >= 0 && next < position.count) void run(() => movePrompt(promptId, next));
  };
  const sideChat = actions?.sideChat;
  const help = queueRunning ? t("composer.queueStopAndSendTooltip") : undefined;
  const status =
    inlineQueue === "starting"
      ? "prompt.delivery.sending"
      : promptId && promptId === queueNextPromptId
        ? "composer.queueUpNext"
        : "message.queued";

  return (
    <div className="cv-user__pending" ref={markSteerPending}>
      <MessageFooterRow>
        <span className="cv-user__queued-hover">
          {row.text?.trim() && <MessageCopy text={row.text} />}
          {promptId && actions && (
            <button
              type="button"
              className="cv-user__take-back cv-iconbtn cv-iconbtn--compact"
              aria-label={t("composer.queueEditMessage")}
              title={t("composer.queueEditMessage")}
              disabled={acting}
              onClick={() => void run(() => actions.edit(promptId, row.text ?? "", row.images ?? []))}
            >
              <Close size={ROW_ICON} />
            </button>
          )}
          {promptId && actions && (
            <Menu>
              <MenuButton
                className="cv-iconbtn cv-iconbtn--compact"
                label={t("composer.queueActions")}
                title={t("composer.queueActions")}
                aria-haspopup="menu"
              >
                <Icon name="action.more" size={ROW_ICON} />
              </MenuButton>
              <MenuPopup
                side="bottom"
                align="end"
                className="acpmux-quick-menu acpmux-queued-more"
                label={t("composer.queueActions")}
              >
                <MenuItem className="acpmux-quick-item" disabled={acting} onSelect={() => move(-1)}>
                  {t("composer.queueMoveUp")}
                </MenuItem>
                <MenuItem className="acpmux-quick-item" disabled={acting} onSelect={() => move(1)}>
                  {t("composer.queueMoveDown")}
                </MenuItem>
                {sideChat && (
                  <MenuItem
                    className="acpmux-quick-item"
                    disabled={acting}
                    onSelect={() => void run(() => sideChat(promptId, row.text ?? ""))}
                  >
                    {t("composer.queueSideChat")}
                  </MenuItem>
                )}
                <MenuItem
                  className="acpmux-quick-item"
                  disabled={acting}
                  onSelect={() => void run(() => actions.remove(promptId))}
                >
                  {t("composer.queueDelete")}
                </MenuItem>
              </MenuPopup>
            </Menu>
          )}
        </span>
        <span className="cv-user__kept">{t(status)}</span>
        {promptId && actions && (
          // tooltip-allow: the action can stop the current turn and its running subagents.
          <Tooltip label={help} disabled={help === undefined}>
            <button
              type="button"
              className="cv-user__send-now"
              disabled={acting}
              onClick={() => void run(() => actions.steer(promptId, queueRunning))}
            >
              {t(queueRunning ? "composer.queueStopAndSend" : "steer.sendNow")}
            </button>
          </Tooltip>
        )}
      </MessageFooterRow>
    </div>
  );
}
