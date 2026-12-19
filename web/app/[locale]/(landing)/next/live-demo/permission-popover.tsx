"use client";

import { useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { useDemoWindowPortal, useWindowPopoverPosition } from "./demo-popover-portal";
import type { ModelOption, PermissionMode } from "./interactive-data";

type PermRow = {
  id: PermissionMode;
  label: string;
  description: string;
  badge?: string;
  shortcut?: string;
  iconKind?: "check" | "outline" | "warn";
};

const CLAUDE_PERM_ROWS: PermRow[] = [
  {
    id: "auto",
    label: "Auto",
    badge: "Recommended",
    description: "Claude handles permission decisions",
    shortcut: "1",
  },
  {
    id: "default",
    label: "Manual",
    description: "Always ask before making changes",
    shortcut: "2",
  },
  {
    id: "accept-edits",
    label: "Accept edits",
    description: "Automatically accept all file edits",
    shortcut: "3",
  },
  {
    id: "bypass",
    label: "Bypass permissions",
    description: "Accepts all permissions",
    shortcut: "4",
  },
];

const AGENT_PERM_ROWS: PermRow[] = [
  {
    id: "default",
    label: "Default",
    description: "Ask before edits and commands, per your permission settings.",
    shortcut: "1",
    iconKind: "check",
  },
  {
    id: "accept-edits",
    label: "Accept edits",
    description: "Approve file edits in the workspace without asking.",
    shortcut: "2",
    iconKind: "outline",
  },
  {
    id: "auto",
    label: "Auto",
    description: "Approve edits and safe commands; ask before irreversible actions.",
    shortcut: "3",
    iconKind: "outline",
  },
  {
    id: "bypass",
    label: "Full access",
    description: "Run actions without asking.",
    shortcut: "4",
    iconKind: "warn",
  },
];

/** The agent pane's access shield (acpmux-icon, 16-unit grid, 1.25 stroke; data-shield alert for full access). */
function ShieldGlyph({ kind, size = 16 }: { kind: "check" | "outline" | "warn"; size?: number }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.25"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M8 1.9 13 3.7v4.1c0 3.1-2.3 5.3-5 6.3-2.7-1-5-3.2-5-6.3V3.7Z" />
      {kind === "check" && <path d="M5.9 8 7.4 9.5 10.2 6.6" />}
      {kind === "warn" && (
        <>
          <path d="M8 5.2v3.3" />
          <circle cx="8" cy="10.9" r=".35" fill="currentColor" />
        </>
      )}
    </svg>
  );
}

function CheckMark() {
  return (
    <svg
      width="12"
      height="12"
      viewBox="0 0 12 12"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
      className="cm-perm-check"
      aria-hidden="true"
    >
      <path d="M2.4 6.3 4.9 8.7 9.6 3.3" />
    </svg>
  );
}

type PermissionButtonProps = {
  mode: PermissionMode;
  provider: ModelOption["provider"];
  placement: "above" | "below";
  triggerClassName: string;
  onSelect: (mode: PermissionMode) => void;
};

/**
 * Interactive cmux NEXT permission mode menu matched pixel-for-pixel to:
 * - Claude New Tab / chat menu (7.37.50 PM): Auto [Recommended], Manual, Accept edits, Bypass permissions
 * - Agent chat menu (7.37.31 PM): Default (1), Accept edits (2), Auto (3), Full access (amber shield, check)
 */
export function PermissionMenuButton({
  mode,
  provider,
  placement,
  triggerClassName,
  onSelect,
}: PermissionButtonProps) {
  const [open, setOpen] = useState(false);
  const anchorRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const popoverRef = useRef<HTMLDivElement>(null);
  const portalHost = useDemoWindowPortal();
  const usePortal = Boolean(portalHost);

  useWindowPopoverPosition({
    open: open && usePortal,
    portalHost,
    triggerRef,
    popoverRef,
    placement,
    align: "start",
  });

  const isClaude = provider === "claude";
  const rows = isClaude ? CLAUDE_PERM_ROWS : AGENT_PERM_ROWS;
  const activeRow = rows.find((r) => r.id === mode) ?? rows[rows.length - 1];
  const triggerShield: "check" | "outline" | "warn" =
    mode === "bypass" ? "warn" : mode === "default" ? "check" : "outline";

  useEffect(() => {
    if (!open) return;
    popoverRef.current
      ?.querySelector<HTMLButtonElement>(".cm-perm-row.on, .cm-perm-row")
      ?.focus({ preventScroll: true });

    const isOutside = (target: Node | null) =>
      Boolean(
        anchorRef.current &&
          (!target ||
            (!anchorRef.current.contains(target) && !popoverRef.current?.contains(target))),
      );
    const onPointerDown = (e: PointerEvent) => {
      if (isOutside(e.target as Node | null)) setOpen(false);
    };
    const onFocusIn = (e: FocusEvent) => {
      if (isOutside(e.target as Node | null)) setOpen(false);
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setOpen(false);
        triggerRef.current?.focus({ preventScroll: true });
      }
    };
    document.addEventListener("pointerdown", onPointerDown);
    document.addEventListener("focusin", onFocusIn);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      document.removeEventListener("pointerdown", onPointerDown);
      document.removeEventListener("focusin", onFocusIn);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [open]);

  const menu = open ? (
    <div
      ref={popoverRef}
      className={`cm-perm-pop is-${placement}${isClaude ? " is-claude" : " is-agent"}${
        usePortal ? " is-portaled" : ""
      }`}
      data-placement={placement}
      role="menu"
      aria-label="Permission mode"
      data-tour="perm-menu"
      onPointerDown={(e) => e.stopPropagation()}
      onClick={(e) => e.stopPropagation()}
    >
      {rows.map((row) => {
        const selected = row.id === mode;
        return (
          <button
            key={row.id}
            type="button"
            role="menuitemradio"
            aria-checked={selected}
            className={`cm-perm-row${selected ? " on" : ""}`}
            onClick={() => {
              onSelect(row.id);
              setOpen(false);
              triggerRef.current?.focus({ preventScroll: true });
            }}
          >
            {row.iconKind && (
              <span
                className={`cm-perm-row-ic${row.iconKind === "warn" ? " is-warn" : ""}`}
                aria-hidden="true"
              >
                <ShieldGlyph kind={row.iconKind} />
              </span>
            )}
            <span className="cm-perm-row-body">
              <span className="cm-perm-row-head">
                <span className="cm-perm-row-title">{row.label}</span>
                {row.badge && <span className="cm-perm-badge">{row.badge}</span>}
              </span>
              <span className="cm-perm-row-desc">{row.description}</span>
            </span>
            <span className="cm-perm-row-trail">
              {selected ? (
                <CheckMark />
              ) : row.shortcut ? (
                <span className="cm-perm-key">{row.shortcut}</span>
              ) : null}
            </span>
          </button>
        );
      })}
    </div>
  ) : null;

  return (
    <div ref={anchorRef} className="cm-perm-anchor" onClick={(e) => e.stopPropagation()}>
      <button
        ref={triggerRef}
        type="button"
        className={`${triggerClassName}${open ? " active" : ""}`}
        aria-haspopup="menu"
        aria-expanded={open}
        data-tour="perm-trigger"
        onClick={() => setOpen((v) => !v)}
      >
        <ShieldGlyph kind={triggerShield} />
        <span>{activeRow.label}</span>
        <svg
          width="12"
          height="12"
          viewBox="0 0 16 16"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.25"
          strokeLinecap="round"
          strokeLinejoin="round"
          className="cm-foot-chev"
          aria-hidden="true"
        >
          <path d="M4.6 6.3 8 9.6l3.4-3.3" />
        </svg>
      </button>

      {menu && (usePortal && portalHost ? createPortal(menu, portalHost) : menu)}
    </div>
  );
}

/**
 * Pixel-matched cmux NEXT Context window ring + hover popover card (7.38.10 PM):
 * Context window (⌃⌥⌘U) | 20% used · 213.1K / 1M | progress track | Compact conversation | Details >
 */
export function ContextRingHover() {
  return (
    <div className="cm-ctx-anchor" data-tour="ctx-ring">
      <button type="button" className="cm-ctx-ring" aria-label="Context window: 20% used">
        <svg width="14" height="14" viewBox="0 0 14 14" aria-hidden="true">
          <circle cx="7" cy="7" r="6" fill="none" stroke="currentColor" strokeOpacity="0.5" strokeWidth="1.75" />
          <circle
            cx="7"
            cy="7"
            r="6"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.75"
            pathLength={1}
            strokeDasharray="0.2131 1"
            transform="rotate(-90 7 7)"
          />
        </svg>
      </button>

      <div className="cm-ctx-card" role="tooltip" data-tour="ctx-card">
        <div className="cm-ctx-top">
          <div className="cm-ctx-head">
            <span>Context window</span>
            <span className="cm-ctx-keys">⌃⌥⌘U</span>
          </div>
          <div className="cm-ctx-stat">20% used · 213.1K / 1M</div>
          <div className="cm-ctx-bar" aria-hidden="true">
            <span className="cm-ctx-bar-fill" style={{ width: "20%" }} />
          </div>
        </div>
        <div className="cm-ctx-sep" aria-hidden="true" />
        <div className="cm-ctx-row is-dim">Compact conversation</div>
        <div className="cm-ctx-sep" aria-hidden="true" />
        <div className="cm-ctx-row is-link">
          <span>Details</span>
          <svg
            width="10"
            height="10"
            viewBox="0 0 10 10"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.4"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden="true"
          >
            <path d="M3.5 2 6.5 5 3.5 8" />
          </svg>
        </div>
      </div>
    </div>
  );
}
