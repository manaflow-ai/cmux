"use client";

import { useEffect, useRef, useState, type ReactNode } from "react";

/** Close on a click elsewhere or Escape, like the app's popovers. */
function useDismiss(open: boolean, onClose: () => void) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!open) return;
    const onDown = (e: PointerEvent) => {
      if (ref.current && !ref.current.contains(e.target as Node)) onClose();
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    document.addEventListener("pointerdown", onDown);
    window.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      window.removeEventListener("keydown", onKey);
    };
  }, [open, onClose]);
  return ref;
}

/**
 * A chat pane header button with a popover under it: `children` renders the
 * popover's content and gets `close`.
 */
export function HeaderPopoverButton({
  label,
  icon,
  className = "",
  children,
}: {
  label: string;
  icon: ReactNode;
  className?: string;
  children: (close: () => void) => ReactNode;
}) {
  const [open, setOpen] = useState(false);
  const close = () => setOpen(false);
  const ref = useDismiss(open, close);
  return (
    <div ref={ref} className="cm-hdr-pop-anchor">
      <button
        type="button"
        className={`cm-subbar-btn${open ? " lit" : ""} ${className}`}
        title={label}
        aria-label={label}
        aria-expanded={open}
        onClick={() => setOpen((v) => !v)}
      >
        {icon}
      </button>
      {open && (
        <div className="cm-hdr-pop" role="menu" aria-label={label}>
          {children(close)}
        </div>
      )}
    </div>
  );
}

export type MenuItem = {
  id: string;
  label: string;
  shortcut?: string;
  disabled?: boolean;
  onSelect: () => void;
};

export function MenuItems({ items, close }: { items: MenuItem[]; close: () => void }) {
  return (
    <>
      {items.map((item) => (
        <button
          key={item.id}
          type="button"
          role="menuitem"
          className="cm-hdr-pop-item"
          disabled={item.disabled}
          onClick={() => {
            close();
            item.onSelect();
          }}
        >
          <span>{item.label}</span>
          {item.shortcut && <span className="cm-hdr-pop-kbd">{item.shortcut}</span>}
        </button>
      ))}
    </>
  );
}

export type SessionTask = { id: string; label: string; state: "done" | "active" | "todo" };

/** The agent's plan for this chat, as the app's Session tasks popover lists it. */
export function SessionTaskList({ tasks }: { tasks: SessionTask[] }) {
  return (
    <>
      <div className="cm-hdr-pop-head">Session tasks</div>
      {tasks.map((task) => (
        <div key={task.id} className={`cm-hdr-task is-${task.state}`}>
          <span className="cm-hdr-task-mark" aria-hidden="true" />
          <span>{task.label}</span>
        </div>
      ))}
    </>
  );
}
