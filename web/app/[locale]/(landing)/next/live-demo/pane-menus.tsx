"use client";

import { useRef, type ReactNode } from "react";
import { Menu } from "@base-ui-components/react/menu";
import { Popover } from "@base-ui-components/react/popover";

/**
 * The chat pane header's popups sit inside the demo window, so they portal into their own anchor
 * (not <body>): the demo's scoped styles and scaling still apply, and Base UI handles focus,
 * arrow keys, Escape and focus return.
 */
function useAnchor() {
  return useRef<HTMLDivElement>(null);
}

/** The header button's classes; `.cm-hdr-trigger[data-popup-open]` lights it while open. */
const triggerClass = (className: string) => `cm-subbar-btn cm-hdr-trigger ${className}`;

export type MenuItem = {
  id: string;
  label: string;
  shortcut?: string;
  disabled?: boolean;
  onSelect: () => void;
};

/** A chat pane header button that opens an action menu. */
export function HeaderMenuButton({
  label,
  icon,
  items,
  className = "",
}: {
  label: string;
  icon: ReactNode;
  items: MenuItem[];
  className?: string;
}) {
  const anchor = useAnchor();
  return (
    <div ref={anchor} className="cm-hdr-pop-anchor">
      <Menu.Root modal={false}>
        <Menu.Trigger className={triggerClass(className)} title={label} aria-label={label}>
          {icon}
        </Menu.Trigger>
        <Menu.Portal container={anchor}>
          <Menu.Positioner side="bottom" align="end" sideOffset={8} className="cm-hdr-pop-positioner">
            <Menu.Popup className="cm-hdr-pop" aria-label={label}>
              {items.map((item) => (
                <Menu.Item
                  key={item.id}
                  className="cm-hdr-pop-item"
                  disabled={item.disabled}
                  onClick={item.onSelect}
                >
                  <span>{item.label}</span>
                  {item.shortcut && <span className="cm-hdr-pop-kbd">{item.shortcut}</span>}
                </Menu.Item>
              ))}
            </Menu.Popup>
          </Menu.Positioner>
        </Menu.Portal>
      </Menu.Root>
    </div>
  );
}

/** A chat pane header button that opens a read-only popover (no menu semantics). */
export function HeaderPopoverButton({
  label,
  icon,
  className = "",
  children,
}: {
  label: string;
  icon: ReactNode;
  className?: string;
  children: ReactNode;
}) {
  const anchor = useAnchor();
  return (
    <div ref={anchor} className="cm-hdr-pop-anchor">
      <Popover.Root>
        <Popover.Trigger className={triggerClass(className)} title={label} aria-label={label}>
          {icon}
        </Popover.Trigger>
        <Popover.Portal container={anchor}>
          <Popover.Positioner side="bottom" align="end" sideOffset={8} className="cm-hdr-pop-positioner">
            <Popover.Popup className="cm-hdr-pop" aria-label={label}>
              {children}
            </Popover.Popup>
          </Popover.Positioner>
        </Popover.Portal>
      </Popover.Root>
    </div>
  );
}

export type SessionTask = { id: string; label: string; state: "done" | "active" | "todo" };

/** The agent's plan for this chat, as the app's Session tasks popover lists it. */
export function SessionTaskList({ tasks }: { tasks: SessionTask[] }) {
  return (
    <>
      <div className="cm-hdr-pop-head">Session tasks</div>
      <ul className="cm-hdr-task-list">
        {tasks.map((task) => (
          <li key={task.id} className={`cm-hdr-task is-${task.state}`}>
            <span className="cm-hdr-task-mark" aria-hidden="true" />
            <span>{task.label}</span>
          </li>
        ))}
      </ul>
    </>
  );
}
