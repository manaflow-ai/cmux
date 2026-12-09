"use client";

import { useEffect, useRef, useState } from "react";
import { ChevronDown } from "./icons";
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
  },
  {
    id: "default",
    label: "Manual",
    description: "Always ask before making changes",
  },
  {
    id: "accept-edits",
    label: "Accept edits",
    description: "Automatically accept all file edits",
  },
  {
    id: "bypass",
    label: "Bypass permissions",
    description: "Accepts all permissions",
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

function ShieldGlyph({ kind, size = 14 }: { kind: "check" | "outline" | "warn"; size?: number }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.35"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M8 1.75 13 3.65v3.9c0 3.3-2.1 5.65-5 6.7-2.9-1.05-5-3.4-5-6.7v-3.9L8 1.75Z" />
      {kind === "check" && <path d="M5.8 8.1 7.3 9.6 10.3 6.5" />}
      {kind === "warn" && (
        <>
          <path d="M8 5.2v3.1" />
          <circle cx="8" cy="10.8" r="0.65" fill="currentColor" stroke="none" />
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
      viewBox="0 0 14 14"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      className="cm-perm-check"
      aria-hidden="true"
    >
      <path d="M2.6 7.4 5.5 10.2 11.4 3.8" />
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

  const isClaude = provider === "claude";
  const rows = isClaude ? CLAUDE_PERM_ROWS : AGENT_PERM_ROWS;
  const activeRow = rows.find((r) => r.id === mode) ?? rows[rows.length - 1];
  const triggerShield: "check" | "outline" | "warn" =
    mode === "bypass" ? "warn" : mode === "default" ? "check" : "outline";

  useEffect(() => {
    if (!open) return;
    const onPointerDown = (e: PointerEvent) => {
      if (anchorRef.current && !anchorRef.current.contains(e.target as Node)) {
        setOpen(false);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") setOpen(false);
    };
    document.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      document.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [open]);

  return (
    <div ref={anchorRef} className="cm-perm-anchor" onClick={(e) => e.stopPropagation()}>
      <button
        type="button"
        className={`${triggerClassName}${open ? " active" : ""}`}
        aria-haspopup="menu"
        aria-expanded={open}
        data-tour="perm-trigger"
        onClick={() => setOpen((v) => !v)}
      >
        <ShieldGlyph kind={triggerShield} size={13} />
        <span>{activeRow.label}</span>
        <ChevronDown size={10} strokeWidth={1.85} className="cm-foot-chev" />
      </button>

      {open && (
        <div
          className={`cm-perm-pop is-${placement}${isClaude ? " is-claude" : " is-agent"}`}
          role="menu"
          aria-label="Permission mode"
          data-tour="perm-menu"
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
                }}
              >
                {row.iconKind && (
                  <span
                    className={`cm-perm-row-ic${row.iconKind === "warn" ? " is-warn" : ""}`}
                    aria-hidden="true"
                  >
                    <ShieldGlyph kind={row.iconKind} size={14.5} />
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
      )}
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
        <svg width="13.5" height="13.5" viewBox="0 0 14 14" aria-hidden="true">
          <circle
            cx="7"
            cy="7"
            r="5"
            fill="none"
            stroke="rgba(255,255,255,0.2)"
            strokeWidth="1.55"
          />
          <circle
            cx="7"
            cy="7"
            r="5"
            fill="none"
            stroke="rgba(255,255,255,0.82)"
            strokeWidth="1.55"
            strokeDasharray="31.4"
            strokeDashoffset="25.1"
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
