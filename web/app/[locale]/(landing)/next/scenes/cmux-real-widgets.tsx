"use client";

import { Plus } from "../live-demo/icons";
import { TerminalGlyph } from "../live-demo/brand-marks";
import { SidebarToggleGlyph } from "../live-demo/interactive-sidebar";

/* ---------- Real cmux NEXT Tab Groups (matched to groups-dark.webp) ---------- */

export type TabGroupColor = "emerald" | "blue" | "amber" | "purple";

export type GroupedTabItem = {
  id: string;
  title: string;
  active?: boolean;
  unreadDot?: boolean;
};

export type TabGroupSpec = {
  id: string;
  label: string;
  color: TabGroupColor;
  tabs: readonly GroupedTabItem[];
};

/**
 * Pixel-matched cmux NEXT horizontal tab bar with colored tab group badges,
 * continuous bottom group underline, subtle active group tint, and standalone tabs.
 */
export function CmuxTabGroupBar({
  groups,
  standaloneTabs = [],
}: {
  groups: readonly TabGroupSpec[];
  standaloneTabs?: readonly GroupedTabItem[];
}) {
  return (
    <div className="cm-tg-bar" aria-hidden="true">
      {groups.map((group) => (
        <div key={group.id} className={`cm-tg-cluster is-${group.color}`}>
          <span className={`cm-tg-badge is-${group.color}`}>{group.label}</span>
          {group.tabs.map((tab) => (
            <div
              key={tab.id}
              className={`cm-tg-tab${tab.active ? " is-active" : ""}`}
            >
              <TerminalGlyph size={11.5} className="cm-tg-tab-ic" />
              <span>{tab.title}</span>
              {tab.unreadDot && <span className="cm-tg-dot" />}
            </div>
          ))}
        </div>
      ))}

      {standaloneTabs.map((tab) => (
        <div
          key={tab.id}
          className={`cm-tg-tab is-standalone${tab.active ? " is-active" : ""}`}
        >
          <TerminalGlyph size={11.5} className="cm-tg-tab-ic" />
          <span>{tab.title}</span>
          {tab.unreadDot && <span className="cm-tg-dot" />}
        </div>
      ))}

      <span className="cm-tg-plus">
        <Plus size={13} strokeWidth={1.6} />
      </span>
    </div>
  );
}

/* ---------- Real cmux NEXT Workspace Groups + Spaces Footer (groups-dark.webp + spaces-dark.webp) ---------- */

export type WorkspaceGroupRow = {
  id: string;
  title: string;
  active?: boolean;
  dot?: boolean;
  spinner?: boolean;
};

export type WorkspaceGroupSpec = {
  id: string;
  label: string;
  color: "amber" | "purple" | "blue";
  unreadDot?: boolean;
  rows: readonly WorkspaceGroupRow[];
};

function ChevronDownTiny() {
  return (
    <svg width="10" height="10" viewBox="0 0 12 12" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round">
      <path d="M2.6 4.4 6 7.8l3.4-3.4" />
    </svg>
  );
}

function HouseSmall() {
  return (
    <svg width="12.5" height="12.5" viewBox="0 0 16 16" fill="none">
      <path d="M1.8 7.5 8 2.2l6.2 5.3" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" />
      <path d="M3.6 6.3v6.5a1.1 1.1 0 0 0 1.1 1.1h1.9v-3.5a.55.55 0 0 1 .55-.55h1.7a.55.55 0 0 1 .55.55v3.5h1.9a1.1 1.1 0 0 0 1.1-1.1V6.3" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}

/**
 * Pixel-matched cmux NEXT sidebar with colored collapsible workspace groups,
 * vertical group rail accents, unread blue dots, and bottom Spaces switcher.
 */
export function CmuxGroupedSidebar({
  groups,
  activeSpaceIndex = 0,
}: {
  groups: readonly WorkspaceGroupSpec[];
  activeSpaceIndex?: number;
}) {
  return (
    <aside className="cm-gsb" aria-hidden="true">
      <div className="cm-gsb-top">
        <span className="cm-gsb-lights">
          <i className="r" />
          <i className="y" />
          <i className="g" />
        </span>
        <span className="cm-gsb-ctrl">
          <SidebarToggleGlyph />
        </span>
        <span className="cm-gsb-plus">
          <Plus size={12} strokeWidth={1.6} />
        </span>
      </div>

      <div className="cm-gsb-chief">
        <HouseSmall />
        <span>Chief</span>
      </div>

      <div className="cm-gsb-groups">
        {groups.map((group) => (
          <div key={group.id} className={`cm-gsb-group is-${group.color}`}>
            <div className={`cm-gsb-group-head is-${group.color}`}>
              <span>{group.label}</span>
              {group.unreadDot ? (
                <span className="cm-gsb-dot" />
              ) : (
                <ChevronDownTiny />
              )}
            </div>
            <div className={`cm-gsb-group-body is-${group.color}`}>
              {group.rows.map((row) => (
                <div
                  key={row.id}
                  className={`cm-gsb-row${row.active ? " is-active" : ""}`}
                >
                  <span className="cm-gsb-row-title">{row.title}</span>
                  {row.dot && <span className="cm-gsb-dot" />}
                  {row.spinner && <span className="cm-gsb-spin" />}
                </div>
              ))}
            </div>
          </div>
        ))}
      </div>

      <div className="cm-gsb-foot">
        <span className="cm-gsb-av">L</span>
        <div className="cm-gsb-spaces">
          <span className={`cm-space-dot is-blue${activeSpaceIndex === 0 ? " is-on" : ""}`} />
          <span className={`cm-space-dot is-green${activeSpaceIndex === 1 ? " is-on" : ""}`} />
          <span className="cm-space-plus">
            <Plus size={10} strokeWidth={1.7} />
          </span>
        </div>
        <svg width="13" height="13" viewBox="0 0 14 14" fill="none" className="cm-gsb-mag">
          <circle cx="5.8" cy="5.8" r="4.4" stroke="currentColor" strokeWidth="1.35" />
          <path d="M9.4 9.4 12.4 12.4" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
        </svg>
      </div>
    </aside>
  );
}

/* ---------- Real cmux NEXT Horizontal Screen Switcher (screens-dark.webp) ---------- */

export function CmuxScreenBar({
  screens,
  activeId,
}: {
  screens: readonly { id: string; label: string }[];
  activeId: string;
}) {
  return (
    <div className="cm-screen-bar" aria-hidden="true">
      {screens.map((screen, index) => (
        <div key={screen.id} className="cm-screen-item-wrap">
          {index > 0 && <span className="cm-screen-sep" />}
          <span className={`cm-screen-tab${screen.id === activeId ? " is-active" : ""}`}>
            {screen.label}
          </span>
        </div>
      ))}
      <span className="cm-screen-sep" />
      <span className="cm-screen-plus">
        <Plus size={12} strokeWidth={1.6} />
      </span>
    </div>
  );
}

/* ---------- Real cmux NEXT Built-in Diff Viewer & Edited Card (diff-dark.webp) ---------- */

export type DiffRowSpec =
  | { kind: "fold"; label: string }
  | {
      kind: "ctx" | "add" | "del";
      lineNum: number;
      code: string;
    };

/** Exact inline Edited file card from diff-dark.webp inside an agent chat turn. */
export function CmuxEditedFileCard({
  fileName,
  additions,
  deletions,
  highlighted = false,
}: {
  fileName: string;
  additions: number;
  deletions: number;
  highlighted?: boolean;
}) {
  return (
    <div className={`cm-edited-card${highlighted ? " is-lit" : ""}`} aria-hidden="true">
      <span className="cm-edited-ic">
        <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.35">
          <rect x="2.2" y="2.2" width="11.6" height="11.6" rx="2.4" />
          <path d="M8 5.2v5.6M5.2 8h5.6" strokeLinecap="round" />
        </svg>
      </span>
      <div className="cm-edited-info">
        <span className="cm-edited-name">Edited {fileName}</span>
        <span className="cm-edited-counts">
          <span className="is-add">+{additions}</span>{" "}
          <span className="is-del">-{deletions}</span>
        </span>
      </div>
      <span className="cm-edited-undo">Undo</span>
      <span className="cm-edited-preview">Open preview</span>
    </div>
  );
}

/**
 * Pixel-matched cmux NEXT Diff Viewer (measured from diff-dark.webp):
 * scope dropdown (`Last Turn +38 -3`), file bar with counts, collapsible
 * unmodified line dividers, lime-green/coral gutter change bars, and tabular line numbers.
 */
export function CmuxDiffViewer({
  scopeLabel,
  totalAdd,
  totalDel,
  filePath,
  fileAdd,
  fileDel,
  rows,
}: {
  scopeLabel: string;
  totalAdd: number;
  totalDel: number;
  filePath: string;
  fileAdd: number;
  fileDel: number;
  rows: readonly DiffRowSpec[];
}) {
  return (
    <div className="cm-diffv" aria-hidden="true">
      <div className="cm-diffv-toolbar">
        <span className="cm-diffv-scope">
          <span>{scopeLabel}</span>
          <span className="is-add">+{totalAdd}</span>
          <span className="is-del">-{totalDel}</span>
        </span>
        <span className="cm-diffv-split-ic">
          <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.35">
            <rect x="2" y="2.5" width="12" height="11" rx="2" />
            <path d="M8 2.5v11" />
          </svg>
        </span>
      </div>

      <div className="cm-diffv-filebar">
        <span className={`cm-diffv-lang${filePath.endsWith(".swift") ? " is-swift" : ""}`}>
          {filePath.endsWith(".swift") ? "SWIFT" : "TS"}
        </span>
        <span className="cm-diffv-path">{filePath}</span>
        <span className="cm-diffv-fcounts">
          <span className="is-add">+{fileAdd}</span>
          <span className="is-del">-{fileDel}</span>
        </span>
      </div>

      <div className="cm-diffv-body">
        {rows.map((row, idx) => {
          if (row.kind === "fold") {
            return (
              <div key={`fold-${idx}`} className="cm-diffv-fold">
                {row.label}
              </div>
            );
          }
          return (
            <div key={`${row.kind}-${row.lineNum}-${idx}`} className={`cm-diffv-row is-${row.kind}`}>
              <span className="cm-diffv-bar" />
              <span className="cm-diffv-num">{row.lineNum}</span>
              <code className="cm-diffv-code">{row.code}</code>
            </div>
          );
        })}
      </div>
    </div>
  );
}
