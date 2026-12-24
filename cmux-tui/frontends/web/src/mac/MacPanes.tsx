import { useEffect, useRef, useSyncExternalStore } from "react";
import { Icon, type IconName } from "./icons";
import { CloudChat, type CloudChatActions } from "./CloudChat";
import { MacAgentPane } from "./MacAgentPane";
import { MarkView } from "./MacSidebar";
import { MacTerminal } from "./MacTerminal";
import type { MacLayout, MacPane, MacScreen, MacSession, MacTab } from "./session";
import { m } from "./strings";
import { pickPane, pickTab, type Picks } from "./view";

const KIND_ICON: Record<MacTab["kind"], IconName> = {
  terminal: "terminal",
  chat: "chat",
  conversation: "chat",
  page: "home",
  browser: "browser",
};

export function tabTitle(tab: MacTab): string {
  if (tab.title) return tab.title;
  if (tab.kind === "terminal") return m("untitled");
  if (tab.kind === "chat") return tab.session ? tab.harness || m("chat") : m("newChat");
  if (tab.kind === "page") return tab.route?.split("/").at(-1) || tab.page || m("page");
  return tab.kind === "browser" ? m("browser") : m("chat");
}

function Placeholder({ tab, text, url }: { tab: MacTab; text: string; url?: string }) {
  const web = url && /^https?:\/\//.test(url) ? url : null;
  const local = Boolean(url) && (!web || /^https?:\/\/(localhost|127\.|\[::1\]|0\.0\.0\.0)/.test(web));
  return (
    <div className="placeholder">
      <Icon name={KIND_ICON[tab.kind]} size={28} />
      <strong>{tabTitle(tab)}</strong>
      <p>{text}</p>
      {url && <code>{url}</code>}
      {local && <p>{m("localBody")}</p>}
      {web && !local && (
        <a href={web} target="_blank" rel="noreferrer noopener">
          {m("openLink")}
        </a>
      )}
    </div>
  );
}

interface BodyProps {
  session: MacSession;
  tab: MacTab;
  focused: boolean;
  chat: CloudChatActions;
}

function TabBody({ session, tab, focused, chat }: BodyProps) {
  const { theme } = useSyncExternalStore(session.subscribe, session.snapshot);
  if (tab.kind === "terminal")
    return (
      <MacTerminal key={tab.surface} session={session} surface={tab.surface} focused={focused} cloud={tab.cloud} />
    );
  if (tab.kind === "chat" && tab.cloud)
    return (
      <CloudChat
        key={tab.surface}
        session={session}
        surface={tab.surface}
        title={tabTitle(tab)}
        theme={theme}
        {...chat}
      />
    );
  if (tab.kind === "chat" && tab.here) return <MacAgentPane key={tab.surface} session={session} tab={tab} />;
  if (tab.cloud) return <Placeholder tab={tab} text={m("cloudBrowser")} />;
  if (tab.kind === "browser") return <Placeholder tab={tab} text={m("browserBody")} url={tab.url} />;
  return <Placeholder tab={tab} text={tab.kind === "chat" ? m("chatElsewhere") : m("pageBody")} url={tab.route} />;
}

export interface PaneActions {
  onPane(screen: number, pane: number): void;
  onTab(screen: number, pane: number, tab: MacTab): void;
  onNewTab(pane: number): void;
  onSplit(pane: number, dir: "right" | "down"): void;
  onTabMenu(tab: MacTab): void;
  onConnect(): void;
  onNote(text: string): void;
}

interface PaneProps extends PaneActions {
  session: MacSession;
  screen: MacScreen;
  pane: MacPane;
  picks: Picks;
  narrow: boolean;
}

function Pane({ session, screen, pane, picks, narrow, ...actions }: PaneProps) {
  const tab = pickTab(pane, picks);
  const active = pickPane(screen, picks)?.id === pane.id;
  const strip = useRef<HTMLDivElement>(null);
  const place = screen.panes.indexOf(pane);
  useEffect(() => {
    strip.current?.querySelector('[aria-selected="true"]')?.scrollIntoView({ block: "nearest", inline: "nearest" });
  }, [tab?.surface]);
  return (
    <section
      className={`pane${active && screen.panes.length > 1 && !narrow ? " active" : ""}`}
      onPointerDownCapture={() => {
        if (!active) actions.onPane(screen.id, pane.id);
      }}
    >
      <div className="strip">
        <div className="tabs" role="tablist" ref={strip}>
          {pane.tabs.map((candidate) => (
            <button
              type="button"
              role="tab"
              key={candidate.surface}
              aria-selected={candidate === tab}
              title={tabTitle(candidate)}
              onClick={() => actions.onTab(screen.id, pane.id, candidate)}
              onContextMenu={(event) => {
                event.preventDefault();
                actions.onTabMenu(candidate);
              }}
            >
              <Icon name={KIND_ICON[candidate.kind]} size={15} />
              <span>{tabTitle(candidate)}</span>
              <MarkView mark={candidate.mark} />
            </button>
          ))}
          <button type="button" className="tool" aria-label={m("newTab")} onClick={() => actions.onNewTab(pane.id)}>
            <Icon name="add" size={16} />
          </button>
        </div>
        {narrow && screen.panes.length > 1 && (
          <button
            type="button"
            className="tool pane-count"
            aria-label={m("pane", { number: place + 1, count: screen.panes.length })}
            onClick={() => actions.onPane(screen.id, screen.panes[(place + 1) % screen.panes.length].id)}
          >
            {place + 1}/{screen.panes.length}
          </button>
        )}
        {!narrow && (
          <>
            <button
              type="button"
              className="tool"
              aria-label={m("splitRight")}
              onClick={() => actions.onSplit(pane.id, "right")}
            >
              <Icon name="splitRight" size={16} />
            </button>
            <button
              type="button"
              className="tool"
              aria-label={m("splitDown")}
              onClick={() => actions.onSplit(pane.id, "down")}
            >
              <Icon name="splitDown" size={16} />
            </button>
          </>
        )}
        {tab && (
          <button type="button" className="tool" aria-label={m("more")} onClick={() => actions.onTabMenu(tab)}>
            <Icon name="more" size={16} />
          </button>
        )}
      </div>
      <div className="pane-body">
        {tab ? (
          <TabBody
            session={session}
            tab={tab}
            focused={active}
            chat={{
              onTerminal: () => actions.onSplit(pane.id, "right"),
              onOptions: () => actions.onTabMenu(tab),
              onConnect: actions.onConnect,
              onNote: actions.onNote,
            }}
          />
        ) : (
          <p className="note">{m("empty")}</p>
        )}
      </div>
    </section>
  );
}

type PanesProps = Omit<PaneProps, "pane">;

function Layout({ node, ...props }: PanesProps & { node: MacLayout }) {
  if (node.type === "split")
    return (
      <div className={`split ${node.dir}`}>
        <div style={{ flexGrow: node.ratio }}>
          <Layout node={node.a} {...props} />
        </div>
        <div style={{ flexGrow: 1 - node.ratio }}>
          <Layout node={node.b} {...props} />
        </div>
      </div>
    );
  const id = node.type === "stack" ? node.expanded : node.pane;
  const pane = props.screen.panes.find((candidate) => candidate.id === id);
  return pane ? <Pane key={pane.id} {...props} pane={pane} /> : null;
}

/** The screen as the Mac splits it; a narrow window shows one pane and a button to the next. */
export function MacPanes(props: PanesProps) {
  const pane = pickPane(props.screen, props.picks);
  if (!pane) return <p className="note">{m("empty")}</p>;
  const known = ["leaf", "split", "stack"].includes(props.screen.layout?.type);
  if (props.narrow || !known) return <Pane key={pane.id} {...props} pane={pane} />;
  return <Layout node={props.screen.layout} {...props} />;
}
