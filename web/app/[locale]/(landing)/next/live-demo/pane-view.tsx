import type { CSSProperties } from "react";
import { Globe, Plus, SquarePlus } from "./icons";
import { BrowserView } from "./browser-view";
import { AgentMark, ChatFrame } from "./chat-frame";
import { NewTabView } from "./new-tab-view";
import type { Pane, Tab, TabGroup, TabGroupColor } from "./model";
import { TerminalView } from "./terminal-view";

/** Glass chip fill, specular rim, ink, member wash and underline per group color (feat-cmux-next GroupChipGlass + TabGroupBandCell). */
const TAB_GROUP_PALETTE: Record<
  TabGroupColor,
  { fill: string; rimTop: string; rimBot: string; ink: string; wash: string; line: string }
> = {
  green: {
    fill: "#096832",
    rimTop: "#46886b",
    rimBot: "#176640",
    ink: "#ddffed",
    wash: "#0e211d",
    line: "#3bb96e",
  },
  blue: {
    fill: "#2a567b",
    rimTop: "#607e98",
    rimBot: "#395975",
    ink: "#e6fcff",
    wash: "#151e2d",
    line: "#6ea5e7",
  },
  orange: {
    fill: "#78411a",
    rimTop: "#a47656",
    rimBot: "#854f29",
    ink: "#fbe8dc",
    wash: "#231a15",
    line: "#d48758",
  },
  purple: {
    fill: "#58447d",
    rimTop: "#8979a8",
    rimBot: "#66528a",
    ink: "#f3e8ff",
    wash: "#1c1826",
    line: "#a891d4",
  },
  red: {
    fill: "#7c2d2d",
    rimTop: "#a86767",
    rimBot: "#893b3b",
    ink: "#ffe5e5",
    wash: "#241618",
    line: "#e06c75",
  },
  yellow: {
    fill: "#6e5a1e",
    rimTop: "#9c8b57",
    rimBot: "#7d682a",
    ink: "#fff5d6",
    wash: "#221e14",
    line: "#e5c07b",
  },
  cyan: {
    fill: "#1b5f6b",
    rimTop: "#558c96",
    rimBot: "#296d79",
    ink: "#dffbff",
    wash: "#122126",
    line: "#56b6c2",
  },
  pink: {
    fill: "#75355a",
    rimTop: "#a26d8c",
    rimBot: "#834368",
    ink: "#ffe5f4",
    wash: "#231620",
    line: "#e07bb5",
  },
  grey: {
    fill: "#363b42",
    rimTop: "#666b72",
    rimBot: "#444950",
    ink: "#e7ebf0",
    wash: "#171b21",
    line: "#8b949e",
  },
};

type TabRun =
  | { kind: "tab"; tab: Tab; index: number }
  | { kind: "group"; group: TabGroup; members: { tab: Tab; index: number }[] };

function buildTabRuns(tabs: Tab[], groups?: TabGroup[]): TabRun[] {
  if (!groups?.length) return tabs.map((tab, index) => ({ kind: "tab", tab, index }));
  const byId = new Map(groups.map((g) => [g.id, g]));
  const runs: TabRun[] = [];
  for (let i = 0; i < tabs.length; i++) {
    const tab = tabs[i];
    const group = tab.group ? byId.get(tab.group) : undefined;
    if (!group) {
      runs.push({ kind: "tab", tab, index: i });
      continue;
    }
    const prev = runs[runs.length - 1];
    if (prev && prev.kind === "group" && prev.group.id === group.id) {
      prev.members.push({ tab, index: i });
    } else {
      runs.push({ kind: "group", group, members: [{ tab, index: i }] });
    }
  }
  return runs;
}

/** The `>_` glyph cmux draws on terminal tabs. */
function TermGlyph() {
  return (
    <svg className="tab-ic" width="12" height="10" viewBox="0 0 12 10" fill="none">
      <path
        d="M1.3 1.7L5.5 5.4L1.3 9.1"
        stroke="currentColor"
        strokeWidth="1.35"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <path d="M7.5 9.1h3.7" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
    </svg>
  );
}

/** A small Chromium-style favicon for the dev server page. */
function Favicon({ page }: { page: string }) {
  if (page === "app") return <span className="tab-fav app" />;
  return <Globe className="tab-ic" size={14} strokeWidth={1.8} />;
}

/** One column: a row of pill tabs, then the active tab's surface. */
export function PaneView({
  pane,
  focused,
  current,
}: {
  pane: Pane;
  /** The window has focus and this pane holds it (terminal cursor fills in). */
  focused: boolean;
  /** This pane is the workspace's focused pane, window focused or not. */
  current: boolean;
}) {
  const tab = pane.tabs[pane.active];
  const hasGroups = Boolean(pane.groups?.length);
  const runs = buildTabRuns(pane.tabs, pane.groups);

  const renderTab = (t: Tab, i: number, showSep: boolean) => (
    <div
      key={t.id}
      className={`tab tab-in${i === pane.active ? " on" : ""}${showSep ? " sep" : ""}`}
      data-t={`tab-${t.id}`}
    >
      {t.kind === "terminal" ? (
        <TermGlyph />
      ) : t.kind === "newtab" ? (
        <SquarePlus className="tab-ic" size={15} strokeWidth={1.7} />
      ) : t.kind === "agent" ? (
        <AgentMark />
      ) : (
        <Favicon page={t.page} />
      )}
      <span className="tab-title">{t.title}</span>
      {t.kind === "terminal" && t.unread && <span className="tab-unread" />}
    </div>
  );

  // TabSeparatorVisibility: a separator shows after tab i when neither i nor i+1 is active
  // (a group chip acts as a neutral neighbor, so the tab before it still shows its separator).
  const hasSepAfter = (i: number) => {
    if (!hasGroups) return false;
    if (i === pane.active) return false;
    if (i + 1 < pane.tabs.length && i + 1 === pane.active) {
      // If a group chip separates tab i and active tab i+1, tab i still gets a separator.
      const nextGroup = pane.tabs[i + 1].group;
      if (!nextGroup || nextGroup === pane.tabs[i].group) return false;
    }
    return true;
  };

  return (
    <section
      className={`pane${focused ? " focused" : ""}${current ? " current" : ""}`}
      style={{ width: pane.width }}
    >
      <div className={`tabbar${hasGroups ? " has-groups" : ""}`}>
        {runs.map((run) => {
          if (run.kind === "tab") {
            return renderTab(run.tab, run.index, hasSepAfter(run.index));
          }
          const c = TAB_GROUP_PALETTE[run.group.color];
          const style = {
            "--tg-fill": c.fill,
            "--tg-rim-top": c.rimTop,
            "--tg-rim-bot": c.rimBot,
            "--tg-ink": c.ink,
            "--tg-wash": c.wash,
            "--tg-line": c.line,
            "--tg-count": run.members.length,
          } as CSSProperties;
          return (
            <div
              key={`g-${run.group.id}`}
              className={`tab-group${run.group.collapsed ? " collapsed" : ""}`}
              style={style}
              data-t={`group-${run.group.id}`}
            >
              <div className="tab-group-chip">
                <span className="tab-group-name">{run.group.name}</span>
                {run.group.collapsed && <span className="tab-group-count">{run.members.length}</span>}
              </div>
              {!run.group.collapsed && (
                <div className="tab-group-members">
                  {run.members.map((m) => renderTab(m.tab, m.index, hasSepAfter(m.index)))}
                </div>
              )}
              {!run.group.collapsed && <span className="tab-group-line" />}
            </div>
          );
        })}
        <span className="tab-plus" data-t={`plus-${pane.id}`}>
          <Plus size={18} strokeWidth={1.6} />
        </span>
        <span className="tab-actions">
          <span className="tab-act" data-t={`newterm-${pane.id}`}>
            <TermGlyph />
          </span>
          <span className="tab-act" data-t={`newweb-${pane.id}`}>
            <Globe size={15} strokeWidth={1.7} />
          </span>
        </span>
      </div>
      <div className="surface" key={tab.id}>
        {tab.kind === "terminal" ? (
          <TerminalView tab={tab} focused={focused} />
        ) : tab.kind === "newtab" ? (
          <NewTabView tab={tab} />
        ) : tab.kind === "browser" ? (
          <BrowserView tab={tab} />
        ) : null}
        {/* One frame from the New Tab a question is typed into to the chat it starts, so the chat is
            loaded by the time Enter is pressed. */}
        {(tab.kind === "agent" || (tab.kind === "newtab" && tab.chat)) && (
          <ChatFrame shown={tab.kind === "agent"} />
        )}
        {pane.ring && <div className="pane-ring" aria-hidden="true" />}
      </div>
    </section>
  );
}
