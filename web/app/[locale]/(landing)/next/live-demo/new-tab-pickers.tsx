"use client";

import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { ChevronDown } from "./icons";

/* The real app's New Tab menus (project and machine), drawn as it draws them. */

const svg = (size: number, children: ReactNode) => (
  <svg
    width={size}
    height={size}
    viewBox="0 0 24 24"
    fill="none"
    stroke="currentColor"
    strokeWidth={1.7}
    strokeLinecap="round"
    strokeLinejoin="round"
    aria-hidden="true"
  >
    {children}
  </svg>
);

export const FolderGlyph = ({ size = 15 }: { size?: number }) =>
  svg(size, <path d="M3 7.5A1.5 1.5 0 0 1 4.5 6h4l2 2h9A1.5 1.5 0 0 1 21 9.5v8a1.5 1.5 0 0 1-1.5 1.5h-15A1.5 1.5 0 0 1 3 17.5z" />);
const BranchGlyph = () =>
  svg(
    13,
    <>
      <circle cx="6" cy="5" r="2" />
      <circle cx="6" cy="19" r="2" />
      <circle cx="18" cy="7" r="2" />
      <path d="M6 7v10M18 9c0 5-7 4-11 8" />
    </>,
  );
const ChevronRightGlyph = () => svg(12, <path d="m9 6 6 6-6 6" />);
const CheckGlyph = () => svg(13, <path d="m5 12.5 4.5 4.5L19 7.5" />);
const PlusGlyph = () => svg(15, <path d="M12 5v14M5 12h14" />);
const LaptopGlyph = () =>
  svg(
    16,
    <>
      <rect x="4" y="5" width="16" height="11" rx="1.5" />
      <path d="M2 19h20" />
    </>,
  );
const CloudGlyph = () =>
  svg(16, <path d="M7 18a4.5 4.5 0 0 1-.6-8.96A6 6 0 0 1 18 10a4 4 0 0 1 0 8z" />);
const DevicesGlyph = () =>
  svg(
    16,
    <>
      <rect x="2.5" y="5" width="13" height="10" rx="1.5" />
      <path d="M6 19h6" />
      <rect x="17" y="9" width="4.5" height="10" rx="1" />
    </>,
  );

/** Open state, outside-click and Escape closing, and up/down placement for a menu. */
function useMenu() {
  const [open, setOpen] = useState(false);
  const [above, setAbove] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  const popRef = useRef<HTMLDivElement>(null);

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

  return { open, setOpen, above, ref, popRef };
}

function MenuChip({
  icon,
  label,
  open,
  onClick,
}: {
  icon: ReactNode;
  label: string;
  open: boolean;
  onClick: () => void;
}) {
  return (
    <button
      type="button"
      className={`cm-nt-pick${open ? " is-open" : ""}`}
      aria-haspopup="menu"
      aria-expanded={open}
      onClick={onClick}
    >
      {icon}
      <span>{label}</span>
      <ChevronDown size={10} strokeWidth={1.9} className="cm-nt-chev" />
    </button>
  );
}

export type ProjectFolder = {
  name: string;
  /** Where it lives, shown after the name. */
  where?: string;
  /** Worktrees on the repo; folders that are not repos have none. */
  branches?: number;
  /** A cmux repo shows the cmux icon instead of a folder. */
  app?: boolean;
};

/**
 * The project menu: a search field for folders or a path, recent folders
 * (repos with their worktree count and a chevron, the current one checked),
 * then Add project… and No folder.
 */
export function ProjectMenu({
  label,
  folders,
  selected,
  onSelect,
  onAction,
}: {
  label: string;
  folders: readonly ProjectFolder[];
  selected: number;
  onSelect: (index: number) => void;
  onAction: () => void;
}) {
  const { open, setOpen, above, ref, popRef } = useMenu();
  const [query, setQuery] = useState("");
  const q = query.trim().toLowerCase();
  const shown = folders
    .map((folder, index) => ({ folder, index }))
    .filter(({ folder }) => !q || folder.name.toLowerCase().includes(q));
  const close = () => {
    setOpen(false);
    setQuery("");
  };
  return (
    <div ref={ref} className="cm-nt-pick-anchor">
      <MenuChip
        icon={<FolderGlyph size={13} />}
        label={label}
        open={open}
        onClick={() => setOpen((v) => !v)}
      />
      {open && (
        <div
          ref={popRef}
          className={`cm-nt-pop cm-nt-menu is-project${above ? " is-above" : ""}`}
          role="menu"
          aria-label={label}
        >
          <input
            autoFocus
            className="cm-nt-menu-search"
            value={query}
            placeholder="Search folders or type a path"
            aria-label="Search folders or type a path"
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && shown[0]) {
                onSelect(shown[0].index);
                close();
              }
            }}
          />
          <div className="cm-nt-pop-sep is-full" />
          {shown.map(({ folder, index }) => (
            <button
              key={folder.name + (folder.where ?? "")}
              type="button"
              role="menuitemradio"
              aria-checked={index === selected}
              className="cm-nt-menu-row"
              onClick={() => {
                onSelect(index);
                close();
              }}
            >
              <span className="cm-nt-menu-ic">
                {folder.app ? <img src="/logo.png" alt="" width={15} height={15} /> : <FolderGlyph />}
              </span>
              <span className="cm-nt-menu-label">
                {folder.name}
                {folder.where && <span className="cm-nt-menu-where"> · {folder.where}</span>}
              </span>
              {folder.branches !== undefined && (
                <span className="cm-nt-menu-meta">
                  <BranchGlyph />
                  {folder.branches > 1 ? folder.branches : null}
                  <ChevronRightGlyph />
                </span>
              )}
              <span className="cm-nt-menu-check">{index === selected && <CheckGlyph />}</span>
            </button>
          ))}
          {shown.length === 0 && <span className="cm-nt-pop-empty">No matches</span>}
          <div className="cm-nt-pop-sep is-full" />
          <button type="button" role="menuitem" className="cm-nt-menu-row" onClick={() => (close(), onAction())}>
            <span className="cm-nt-menu-ic">
              <PlusGlyph />
            </span>
            <span className="cm-nt-menu-label">Add project…</span>
          </button>
          <button type="button" role="menuitem" className="cm-nt-menu-row" onClick={() => (close(), onAction())}>
            <span className="cm-nt-menu-ic">
              <FolderGlyph />
            </span>
            <span className="cm-nt-menu-label">No folder</span>
          </button>
        </div>
      )}
    </div>
  );
}

/**
 * The machine menu: This Mac (⌥⌘1), Cloud, and Other devices with their count
 * and a chevron; the current one is checked.
 */
export function MachineMenu({
  label,
  selected,
  otherDevices,
  onSelect,
  onAction,
}: {
  label: string;
  /** 0 is This Mac, 1 is Cloud. */
  selected: number;
  otherDevices: number;
  onSelect: (index: number) => void;
  onAction: () => void;
}) {
  const { open, setOpen, above, ref, popRef } = useMenu();
  const rows = [
    { label: "This Mac", icon: <LaptopGlyph />, shortcut: "⌥⌘1" },
    { label: "Cloud", icon: <CloudGlyph />, cloud: true },
  ];
  return (
    <div ref={ref} className="cm-nt-pick-anchor">
      <MenuChip
        icon={selected === 1 ? <CloudGlyph /> : <LaptopGlyph />}
        label={label}
        open={open}
        onClick={() => setOpen((v) => !v)}
      />
      {open && (
        <div
          ref={popRef}
          className={`cm-nt-pop cm-nt-menu is-machine${above ? " is-above" : ""}`}
          role="menu"
          aria-label={label}
        >
          {rows.map((row, index) => (
            <button
              key={row.label}
              type="button"
              role="menuitemradio"
              aria-checked={index === selected}
              className="cm-nt-menu-row"
              onClick={() => {
                onSelect(index);
                setOpen(false);
              }}
            >
              <span className={`cm-nt-menu-ic${row.cloud ? " is-cloud" : ""}`}>{row.icon}</span>
              <span className="cm-nt-menu-label">{row.label}</span>
              {row.shortcut && <span className="cm-nt-menu-meta">{row.shortcut}</span>}
              <span className="cm-nt-menu-check">{index === selected && <CheckGlyph />}</span>
            </button>
          ))}
          <button
            type="button"
            role="menuitem"
            className="cm-nt-menu-row"
            onClick={() => {
              setOpen(false);
              onAction();
            }}
          >
            <span className="cm-nt-menu-ic">
              <DevicesGlyph />
            </span>
            <span className="cm-nt-menu-label">Other devices</span>
            <span className="cm-nt-menu-meta">
              {otherDevices}
              <ChevronRightGlyph />
            </span>
            <span className="cm-nt-menu-check" />
          </button>
        </div>
      )}
    </div>
  );
}
