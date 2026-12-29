// The send button's menu: a right-click, or a long press, on Send lists the ways this draft can go
// (Send, Queue for later / Steer now, Send in side chat), each with the key that sends it that way
// from the prompt (sendMenuModel.ts), plus a checked toggle for `agentPane.followUpMode` while a
// turn runs on a steering-capable agent with queueing on. It is the house context menu
// (ui/ContextMenu), so in the app the host draws it natively with the same rows and shortcut text,
// and Shift-F10 or the context-menu key on a focused Send opens it too. Only Send has the menu:
// Stop has none.
import {
  useState,
  useLayoutEffect,
  cloneElement,
  useEffect,
  useRef,
  type MouseEvent as ReactMouseEvent,
  type PointerEvent,
  type ReactElement,
} from "react";
import { ContextMenu, type ContextMenuItem } from "../../../ui/ContextMenu";
import { watchPress } from "../../../ui/pressRelease";
import { KeyHint } from "../../../ui/KeyHint";
import { contextDescription, type ContextDescriptorInput } from "../../../ui/popupDescriptors";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { experimentArm } from "../../../experiments/experiment";
import { COMPOSER_LABELS } from "../composerModel";
import { Icon } from "../icons/Icon";
import { useT } from "../i18n";
import { SEND_ICONS, SEND_KEYS, SEND_LABELS, type SendChoice } from "./sendMenuModel";
import { sendMenuLook } from "./sendMenuLook.experiment";
import "./sendMenu.css";

/** How long a press on Send is held before the menu opens instead of a send. */
export const LONG_PRESS_MS = 500;

export type SendFollowUpToggle = {
  checked: boolean;
  onToggle(): void;
};

export function SendMenu({
  choices,
  onChoose,
  followUpToggle,
  children,
}: {
  /** The rows, in order (sendMenuChoices); the toggle can also appear alone. */
  choices: readonly SendChoice[];
  onChoose(choice: SendChoice): void;
  /** Checked toggle for `agentPane.followUpMode` shown after a separator while a turn runs. */
  followUpToggle?: SendFollowUpToggle;
  /** Send itself. It takes the menu's handlers and stays where it was, no wrapper around it. */
  children: ReactElement<SendPress>;
}) {
  const t = useT();
  const look = experimentArm(sendMenuLook);
  const timerCleanup = useRef<(() => void) | undefined>(undefined);
  // A long press opened the menu: the click that ends that press is not a send.
  const pressed = useRef(false);
  // The press's watch (pressRelease.ts): its release, the window's blur or a release the page
  // never heard ends the long press.
  const stopPress = useRef<() => void>(undefined);
  const stopTimer = () => {
    timerCleanup.current?.();
    timerCleanup.current = undefined;
    stopPress.current?.();
    stopPress.current = undefined;
  };
  useEffect(() => stopTimer, []);
  const toggleLabel = t(COMPOSER_LABELS.queueFollowUpsOnReturn);
  const showToggle = followUpToggle !== undefined;
  const items: ContextMenuItem[] = [];
  const modelItems: ContextDescriptorInput[] = [];
  const showIcons = look === "icons";
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    const label = t(SEND_LABELS[choice]);
    const glyphs = SEND_KEYS[choice]?.glyphs;
    const shortcut = glyphs ? glyphs.join("") : undefined;
    const item: ContextMenuItem = {
      id: choice,
      ariaLabel: label,
      label: (
        <>
          <span className="ui-menu-label">{label}</span>
          {shortcut !== undefined &&
            (look === "caps" ? (
              <KeyHint keys={shortcut} className="ui-menu-shortcut acpmux-send-menu-caps" aria-hidden="true" />
            ) : (
              <span className="ui-menu-shortcut" aria-hidden="true">
                <KeyHint keys={shortcut} />
              </span>
            ))}
        </>
      ),
      onSelect: () => onChoose(choice),
    };
    const modelItem: ContextDescriptorInput = {
      id: choice,
      label,
      shortcut,
    };
    if (showIcons) {
      item.icon = <Icon name={SEND_ICONS[choice]} size={14} />;
      modelItem.icon = SEND_ICONS[choice];
    }
    items.push(item);
    modelItems.push(modelItem);
  }
  if (showToggle) {
    items.push({
      id: "queueFollowUpsOnReturn",
      label: toggleLabel,
      checked: followUpToggle.checked,
      separatorBefore: choices.length > 0,
      onSelect: followUpToggle.onToggle,
    });
    modelItems.push({
      id: "queueFollowUpsOnReturn",
      label: toggleLabel,
      checked: followUpToggle.checked,
      separatorBefore: choices.length > 0,
    });
  }
  const model = contextDescription(modelItems);
  const onPointerDown = (event: PointerEvent<Element>) => {
    pressed.current = false;
    stopTimer();
    if (event.button !== 0 || items.length === 0) return;
    const target = event.target as Element;
    const doc = target.ownerDocument;
    if (isPageHidden(doc)) return;
    const at = { clientX: event.clientX, clientY: event.clientY };
    stopPress.current = watchPress(doc, { pointerId: event.pointerId, end: stopTimer });
    const start = Date.now();
    const dueAt = start + LONG_PRESS_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const cleanup = () => {
      done = true;
      clear();
      unsubscribe();
    };
    const finish = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      if (timerCleanup.current === cleanup) timerCleanup.current = undefined;
      if (!target.isConnected || isPageHidden(doc)) return;
      pressed.current = true;
      // The same path as a right-click at the pointer, so the menu opens where it is held.
      target.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, ...at }));
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        finish();
        return;
      }
      // timeout: long-press threshold to open Send menu; cancels if tab hides.
      timer = setTimeout(() => {
        timer = undefined;
        if (done) return;
        const nowAt = Date.now();
        if (dueAt - nowAt > 0) {
          arm(nowAt);
          return;
        }
        finish();
      }, left);
    };
    timerCleanup.current = cleanup;
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (done) return;
      // Hiding the tab mid-press ends the gesture immediately so no parked contextmenu fires.
      if (hidden) stopTimer();
    }, doc);
    arm(start);
  };
  const onClickCapture = (event: ReactMouseEvent<Element>) => {
    const longPress = pressed.current;
    pressed.current = false;
    // A click from the keys (detail 0) never ends a press: Return or Space on Send sends.
    if (!longPress || event.detail === 0) return;
    event.preventDefault();
    event.stopPropagation();
  };
  const [pressHandlers] = useState(createSendPressHandlers);
  useLayoutEffect(() => {
    pressHandlers.publish({ onPointerDown, onPointerLeave: stopTimer, onClickCapture });
  });
  return (
    // Send keeps its own place in the composer's action slot (Send right before the mic), as
    // before the menu: the menu and the press add handlers to it, no element around it.
    <ContextMenu asChild popupClassName="acpmux-send-menu-popup" items={items} selection="menu" native={{ model }}>
      {cloneElement(children, pressHandlers.props)}
    </ContextMenu>
  );
}

function createSendPressHandlers() {
  let latest: SendPress = {};
  return {
    publish(next: SendPress) {
      latest = next;
    },
    props: {
      onPointerDown: (event: PointerEvent<Element>) => latest.onPointerDown?.(event),
      onPointerLeave: () => latest.onPointerLeave?.(),
      onClickCapture: (event: ReactMouseEvent<Element>) => latest.onClickCapture?.(event),
    },
  };
}

/** The press handlers SendMenu puts on Send. */
type SendPress = {
  onPointerDown?(event: PointerEvent<Element>): void;
  onPointerLeave?(): void;
  onClickCapture?(event: ReactMouseEvent<Element>): void;
};
