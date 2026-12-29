// A message's actions. A right-click on the row offers them all: three quick reactions, Add Reaction
// (the emoji popover), Reply in Thread, Copy, and Edit and Delete on my own message. The hover card
// at the row's top end shows on hover and on keyboard focus inside the row, and stays while one of
// its popups is open: More alone, with every item (Leo dogfood 2026-10-13: hover buttons
// everywhere); or, in the `hover-actions` experiment's "all" arm, the quick reactions, Add reaction,
// Reply in thread and More (Copy, Reply, Edit, Delete).
import { Fragment, type ReactNode, useLayoutEffect, useRef, useState } from "react";
import type { EmojiTable } from "../../icon-picker/emojiData";
import { ContextMenu, type ContextMenuItem } from "../../ui/ContextMenu";
import { experimentArm } from "../../experiments/experiment";
import { hoverActions } from "../../ui/hoverActions.experiment";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../ui/Menu";
import { Toolbar, ToolbarButton } from "../../ui/Toolbar";
import type { Strings } from "../shared/i18n";
import { EmojiPicker, loadEmoji } from "./EmojiPicker";
import { HomeIcon } from "./icons";
import "../../ui/motion/motion.css";

const QUICK_REACTIONS = ["✅", "👀", "🙌"];

export interface MessageActionsProps {
  /** False while the message is retracted or edited: no card, and a right-click keeps the page's. */
  active: boolean;
  strings: Strings;
  canEdit: boolean;
  canDelete: boolean;
  onReact(value: string): void;
  onReply?(): void;
  onEdit(): void;
  onDelete(): void;
  onCopy(): void;
  /** The row's content: a right-click on it opens the same items as More. */
  children: ReactNode;
  /** Copies the message's link (`cmux://conversation/<id>/message/<id>`). */
  onCopyLink?(): void;
  /** The Reply label: "Reply in Thread" in the timeline, "Reply" inside a thread. */
  replyLabel?: string;
}

export function MessageActions({
  active,
  strings,
  canEdit,
  canDelete,
  onReact,
  onReply,
  onEdit,
  onDelete,
  onCopy,
  children,
  onCopyLink,
  replyLabel,
}: MessageActionsProps) {
  const { t, format } = strings;
  const reply = replyLabel ?? t("action.reply");
  const [pickerOpen, setPickerOpen] = useState(false);
  const [picker, setPicker] = useState<Element | null>(null);
  const [emoji, setEmoji] = useState<EmojiTable | undefined>();
  const [menu, setMenu] = useState(false);
  const box = useRef<HTMLDivElement | null>(null);
  useLayoutEffect(() => {
    setPicker(pickerOpen ? box.current : null);
  }, [pickerOpen]);
  const openPicker = () => {
    setPickerOpen(true);
    loadEmoji().then(setEmoji, () => setPickerOpen(false));
  };
  const items: ContextMenuItem[] = [
    {
      id: `react-${QUICK_REACTIONS[0]}`,
      label: format("action.reactWith", QUICK_REACTIONS[0]!),
      onSelect: () => onReact(QUICK_REACTIONS[0]!),
    },
    {
      id: `react-${QUICK_REACTIONS[1]}`,
      label: format("action.reactWith", QUICK_REACTIONS[1]!),
      onSelect: () => onReact(QUICK_REACTIONS[1]!),
    },
    {
      id: `react-${QUICK_REACTIONS[2]}`,
      label: format("action.reactWith", QUICK_REACTIONS[2]!),
      onSelect: () => onReact(QUICK_REACTIONS[2]!),
    },
    { id: "react", label: `${t("action.react")}…`, onSelect: openPicker },
  ];
  const replyItem: ContextMenuItem | undefined = onReply
    ? { id: "reply", label: reply, onSelect: onReply, separatorBefore: true }
    : undefined;
  const copyItem: ContextMenuItem = {
    id: "copy",
    label: t("action.copy"),
    onSelect: onCopy,
    separatorBefore: !onReply,
  };
  const copyLinkItem: ContextMenuItem | undefined = onCopyLink
    ? { id: "copyLink", label: t("action.copyLink"), onSelect: onCopyLink }
    : undefined;
  const editItem: ContextMenuItem | undefined = canEdit
    ? { id: "edit", label: t("action.edit"), onSelect: onEdit, separatorBefore: true }
    : undefined;
  const deleteItem: ContextMenuItem | undefined = canDelete
    ? { id: "delete", label: t("action.delete"), onSelect: onDelete, destructive: true, separatorBefore: !canEdit }
    : undefined;
  if (replyItem) items.push(replyItem);
  items.push(copyItem);
  if (copyLinkItem) items.push(copyLinkItem);
  if (editItem) items.push(editItem);
  if (deleteItem) items.push(deleteItem);

  const one = experimentArm(hoverActions) === "one";
  // The card's More: every item in the "one" arm, else what the card's own buttons do not show.
  let more: ContextMenuItem[];
  if (one) {
    more = items;
  } else {
    more = [{ id: "copy", label: copyItem.label, onSelect: copyItem.onSelect, separatorBefore: false }];
    if (copyLinkItem) {
      more.push({
        id: "copyLink",
        label: copyLinkItem.label,
        onSelect: copyLinkItem.onSelect,
        separatorBefore: false,
      });
    }
    if (replyItem) {
      more.push({ id: "reply", label: replyItem.label, onSelect: replyItem.onSelect, separatorBefore: false });
    }
    if (editItem) more.push(editItem);
    if (deleteItem) more.push(deleteItem);
  }
  const moreMenu = (
    <Menu open={menu} onOpenChange={setMenu}>
      <MenuButton
        className={
          one ? "hc-tool hc-msg-more ui-glass ui-glass-floats ui-glass-transient" : "hc-tool ui-toolbar-button"
        }
        label={one ? t("message.actions") : t("action.more")}
      >
        <HomeIcon name="more" />
      </MenuButton>
      <MenuPopup side="bottom" align="end">
        {more.map((item, index) => (
          <Fragment key={item.id}>
            {index > 0 && item.separatorBefore && <MenuSeparator />}
            <MenuItem className={item.destructive ? "danger" : undefined} onSelect={item.onSelect}>
              {item.label}
            </MenuItem>
          </Fragment>
        ))}
      </MenuPopup>
    </Menu>
  );
  return (
    <>
      {/* A link keeps the page's own menu (Copy Link, Open Link). */}
      <ContextMenu className="hc-msg-menu-host" items={active ? items : []} targets="own" ignore="a[href]">
        {children}
      </ContextMenu>
      {active && (
        <div ref={box} className={`hc-msg-actions ui-reveal${picker || menu ? " pinned" : ""}`}>
          {one ? (
            moreMenu
          ) : (
            <Toolbar
              label={t("message.actions")}
              className="hc-msg-toolbar ui-glass ui-glass-floats ui-glass-transient"
            >
              {QUICK_REACTIONS.map((value) => (
                <ToolbarButton
                  key={value}
                  label={format("action.reactWith", value)}
                  tooltip={false}
                  className="hc-tool hc-quick"
                  onPress={() => onReact(value)}
                >
                  <span aria-hidden="true">{value}</span>
                </ToolbarButton>
              ))}
              <ToolbarButton label={t("action.react")} className="hc-tool" onPress={openPicker}>
                <HomeIcon name="addReaction" />
              </ToolbarButton>
              {onReply && (
                <ToolbarButton label={reply} className="hc-tool" onPress={onReply}>
                  <HomeIcon name="reply" />
                </ToolbarButton>
              )}
              {moreMenu}
            </Toolbar>
          )}
          {picker && (
            <EmojiPicker
              anchor={picker}
              emoji={emoji}
              strings={strings}
              onPick={(value) => {
                setPickerOpen(false);
                onReact(value);
              }}
              onClose={() => setPickerOpen(false)}
            />
          )}
        </div>
      )}
    </>
  );
}
