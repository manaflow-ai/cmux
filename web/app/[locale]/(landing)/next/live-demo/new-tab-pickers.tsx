"use client";

import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { ChevronDown } from "./icons";

export type PickerOption = { label: string; hint?: string };

/**
 * A New Tab picker (project or machine) as the app has it: a chip that opens
 * a menu with a filter field, the options with a check on the current one,
 * and an action at the bottom that only the real app can do.
 */
export function NewTabPicker({
  icon,
  label,
  options,
  selected,
  filterPlaceholder,
  action,
  onSelect,
  onAction,
}: {
  icon: ReactNode;
  label: string;
  options: readonly PickerOption[];
  selected: number;
  filterPlaceholder: string;
  action: string;
  onSelect: (index: number) => void;
  onAction: () => void;
}) {
  const [open, setOpen] = useState(false);
  const [filter, setFilter] = useState("");
  const ref = useRef<HTMLDivElement>(null);
  const popRef = useRef<HTMLDivElement>(null);
  // The pane clips what spills out of it: open upward when the menu would
  // run past the pane's bottom and there is more room above.
  const [above, setAbove] = useState(false);

  useLayoutEffect(() => {
    if (!open) return;
    const anchor = ref.current;
    const pop = popRef.current;
    const pane = anchor?.closest(".cm-pane") ?? anchor?.closest(".cmux-demo");
    if (!anchor || !pop || !pane) return;
    const box = anchor.getBoundingClientRect();
    const bounds = pane.getBoundingClientRect();
    const height = pop.getBoundingClientRect().height + 6;
    const below = bounds.bottom - box.bottom;
    setAbove(below < height && box.top - bounds.top > below);
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const onDown = (e: PointerEvent) => {
      if (ref.current && !ref.current.contains(e.target as Node)) setOpen(false);
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") setOpen(false);
    };
    document.addEventListener("pointerdown", onDown);
    window.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      window.removeEventListener("keydown", onKey);
    };
  }, [open]);

  const query = filter.trim().toLowerCase();
  const shown = options
    .map((option, index) => ({ option, index }))
    .filter(({ option }) => !query || option.label.toLowerCase().includes(query));

  const close = () => {
    setOpen(false);
    setFilter("");
  };

  return (
    <div ref={ref} className="cm-nt-pick-anchor">
      <button
        type="button"
        className={`cm-nt-pick${open ? " is-open" : ""}`}
        aria-haspopup="menu"
        aria-expanded={open}
        onClick={() => setOpen((v) => !v)}
      >
        {icon}
        <span>{label}</span>
        <ChevronDown size={10} strokeWidth={1.9} className="cm-nt-chev" />
      </button>
      {open && (
        <div ref={popRef} className={`cm-nt-pop${above ? " is-above" : ""}`} role="menu" aria-label={label}>
          <input
            autoFocus
            className="cm-nt-pop-filter"
            value={filter}
            placeholder={filterPlaceholder}
            aria-label={filterPlaceholder}
            onChange={(e) => setFilter(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && shown[0]) {
                onSelect(shown[0].index);
                close();
              }
            }}
          />
          {shown.map(({ option, index }) => (
            <button
              key={option.label}
              type="button"
              role="menuitemradio"
              aria-checked={index === selected}
              className="cm-nt-pop-item"
              onClick={() => {
                onSelect(index);
                close();
              }}
            >
              <span className="cm-nt-pop-check" aria-hidden="true">
                {index === selected ? "✓" : ""}
              </span>
              <span className="cm-nt-pop-label">{option.label}</span>
              {option.hint && <span className="cm-nt-pop-hint">{option.hint}</span>}
            </button>
          ))}
          {shown.length === 0 && <span className="cm-nt-pop-empty">No matches</span>}
          <div className="cm-nt-pop-sep" />
          <button
            type="button"
            role="menuitem"
            className="cm-nt-pop-item"
            onClick={() => {
              close();
              onAction();
            }}
          >
            <span className="cm-nt-pop-check" aria-hidden="true" />
            <span className="cm-nt-pop-label">{action}</span>
          </button>
        </div>
      )}
    </div>
  );
}
