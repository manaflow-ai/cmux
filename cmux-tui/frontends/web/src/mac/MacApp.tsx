import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { useVisualViewport } from "../hooks/useVisualViewport";
import { Icon, type IconName } from "./icons";
import { MacPanes, tabTitle } from "./MacPanes";
import { ChatFrame } from "./chatFrame";
import { setSimpleChat, simpleChat } from "./MacAgentPane";
import { MacSidebar } from "./MacSidebar";
import { MacSession, type MacTab } from "./session";
import { m } from "./strings";
import { goTo, locate, pickPane, pickScreen, pickTab, type Picks } from "./view";

const NARROW = "(max-width: 699px)";
const PICKS = "cmux.web.picks";

function savedPicks(): Picks {
  const empty: Picks = { workspace: null, screens: {}, panes: {}, tabs: {} };
  try {
    return { ...empty, ...(JSON.parse(localStorage.getItem(PICKS) ?? "{}") as Partial<Picks>) };
  } catch {
    return empty;
  }
}

function useNarrow(): boolean {
  return useSyncExternalStore(
    (notify) => {
      const query = matchMedia(NARROW);
      query.addEventListener("change", notify);
      return () => query.removeEventListener("change", notify);
    },
    () => matchMedia(NARROW).matches,
  );
}

type MenuItem = { label: string; icon?: IconName; detail?: string; danger?: boolean; disabled?: boolean; run(): void };
type Menu = { title: string; items: MenuItem[] };

export function MacApp() {
  useVisualViewport();
  const session = useMemo(() => new MacSession(), []);
  const frame = useMemo(() => new ChatFrame(), []);
  useEffect(() => () => frame.reset(), [frame]);
  useEffect(() => session.start(), [session]);
  const state = useSyncExternalStore(session.subscribe, session.snapshot);
  const narrow = useNarrow();
  const [picks, setPicks] = useState(savedPicks);
  const [sidebar, setSidebar] = useState(true);
  const [menu, setMenu] = useState<Menu | null>(null);
  const [toast, setToast] = useState<string | null>(null);
  const past = useRef<(string | null)[]>([]);
  const future = useRef<(string | null)[]>([]);

  const home = picks.workspace === "home";
  const workspace = home ? null : (state.workspaces.get(picks.workspace ?? "") ?? null);
  const screen = workspace ? pickScreen(workspace, picks) : null;
  const pane = screen ? pickPane(screen, picks) : null;
  const tab = pane ? pickTab(pane, picks) : null;

  useEffect(() => {
    try {
      localStorage.setItem(PICKS, JSON.stringify(picks));
    } catch {
      // Private browsing: the choice lasts until the page closes.
    }
  }, [picks]);
  useEffect(() => {
    const theme = state.theme;
    if (!theme) return;
    frame.setTheme(theme);
    const root = document.documentElement.style;
    if (theme.background) root.setProperty("--ground", theme.background);
    if (theme.foreground) root.setProperty("--ink", theme.foreground);
    document.querySelector('meta[name="theme-color"]')?.setAttribute("content", theme.background ?? "#272822");
  }, [frame, state.theme]);
  useEffect(() => {
    if (workspace) session.post({ t: "look", key: workspace.key });
  }, [session, workspace?.key, state.link]);
  // Looking at a tab marks it read, as it does on the Mac.
  useEffect(() => {
    if (tab?.mark === "unread" && document.visibilityState === "visible")
      session.command("ack-tab-notifications", { surface: tab.surface }).catch(() => undefined);
  }, [session, tab?.surface, tab?.mark]);
  useEffect(() => {
    if (!toast) return;
    const timer = setTimeout(() => setToast(null), 5000);
    return () => clearTimeout(timer);
  }, [toast]);

  const show = useCallback(
    (key: string | null) => {
      if (key !== picks.workspace) {
        past.current.push(picks.workspace);
        future.current = [];
        setPicks((current) => ({ ...current, workspace: key }));
      }
      if (matchMedia(NARROW).matches) setSidebar(false);
    },
    [picks.workspace],
  );
  const step = (from: typeof past, to: typeof past) => {
    const key = from.current.pop();
    if (key === undefined) return;
    to.current.push(picks.workspace);
    setPicks((current) => ({ ...current, workspace: key }));
  };
  const run = (cmd: string, args: object = {}) =>
    session.command(cmd, args).then(
      ({ surface }) => {
        const place = surface === undefined ? null : locate(session.state.workspaces, surface);
        if (!place) return;
        if (place.workspace !== picks.workspace) past.current.push(picks.workspace);
        setPicks((current) => goTo(current, place));
        if (matchMedia(NARROW).matches) setSidebar(false);
      },
      (error: Error) => setToast(error.message),
    );

  const cloudLink = () => {
    if (state.cloud?.state !== "signin") return void run("cloud-retry");
    session.command("cloud-sign-in").then(
      ({ url }) =>
        // The browser opens a page only from a tap, and the address came after the first one.
        url &&
        setMenu({
          title: m("cloudSignInBody"),
          items: [{ label: m("cloudSignInOpen"), icon: "browser", run: () => window.open(url, "_blank", "noopener") }],
        }),
      (error: Error) => setToast(error.message),
    );
  };
  const newMenu = (onMac: boolean) => {
    const { cloud } = state;
    if (!cloud) return void run("new-workspace");
    const up = cloud.state === "up";
    if (up) session.command("cloud-warm").catch(() => undefined);
    const make = (label: string, icon: IconName, mode: string, detail?: string): MenuItem => ({
      label,
      icon,
      detail: up ? detail : m("cloudLost"),
      disabled: !up,
      run: () => void run("cloud-workspace", { mode }),
    });
    setMenu({
      title: m("newWorkspace"),
      items: [
        ...(onMac ? [{ label: m("onThisMac"), icon: "terminal" as const, run: () => void run("new-workspace") }] : []),
        make(m("cloudTerminal"), "cloud", "terminal", m("cloudTerminalBody")),
        make(m("cloudChat"), "chat", "chat", m("cloudChatBody")),
        make(m("cloudBoth"), "splitRight", "both"),
        ...(cloud.closed && up
          ? [{ label: m("cloudReopen"), icon: "back" as const, run: () => void run("cloud-reopen") }]
          : []),
        ...(up ? [] : [{ label: m(cloud.state === "signin" ? "cloudSignIn" : "retry"), run: cloudLink }]),
      ],
    });
  };
  const closeAsk = (name: string, cloud?: boolean) => confirm(m(cloud ? "cloudCloseAsk" : "closeAsk", { name }));
  const workspaceMenu = (key: string) => {
    const target = state.workspaces.get(key);
    if (!target) return;
    setMenu({
      title: target.name || m("untitled"),
      items: [
        {
          label: m("rename"),
          run: () => {
            const name = prompt(m("renameAsk"), target.name)?.trim();
            if (name) void run("rename-workspace", { workspace: target.id, name });
          },
        },
        {
          label: m("closeWorkspace"),
          danger: true,
          run: () => {
            if (closeAsk(target.name || m("untitled"), target.cloud))
              void run("close-workspace", { workspace: target.id });
          },
        },
      ],
    });
  };
  const tabMenu = (target: MacTab, inPane: number) =>
    setMenu({
      title: tabTitle(target),
      items: [
        { label: m("newTab"), run: () => void run("new-tab", { pane: inPane }) },
        { label: m("newChat"), run: () => void run("new-chat", { pane: inPane }) },
        ...(target.kind === "chat" && target.here && !target.cloud
          ? [
              {
                label: m("reloadChat"),
                run: () => {
                  frame.reset();
                  session.askPane(true);
                },
              },
              {
                label: m(simpleChat() ? "fullChat" : "simpleChat"),
                run: () => {
                  setSimpleChat(!simpleChat());
                  setPicks((current) => ({ ...current }));
                },
              },
            ]
          : []),
        { label: m("splitRight"), run: () => void run("split", { pane: inPane, dir: "right" }) },
        { label: m("splitDown"), run: () => void run("split", { pane: inPane, dir: "down" }) },
        {
          label: m("rename"),
          run: () => {
            const name = prompt(m("renameAsk"), tabTitle(target))?.trim();
            if (name) void run("rename-surface", { surface: target.surface, name });
          },
        },
        {
          label: m("closeTab"),
          danger: true,
          run: () => {
            if (closeAsk(tabTitle(target), target.cloud)) void run("close-surface", { surface: target.surface });
          },
        },
      ],
    });

  const loading = state.link === "connecting" && !state.workspaces.size;
  const shown = sidebar || (!workspace && !home);
  return (
    <div className={`app${shown ? "" : " no-sidebar"}${narrow ? " narrow" : ""}`}>
      {shown && (
        <MacSidebar
          state={state}
          selected={picks.workspace}
          canBack={past.current.length > 0}
          canForward={future.current.length > 0}
          onToggle={() => setSidebar(false)}
          onBack={() => step(past, future)}
          onForward={() => step(future, past)}
          onNew={() => newMenu(true)}
          onCloudNew={() => newMenu(false)}
          onCloudLink={cloudLink}
          onHome={() => show("home")}
          onSelect={show}
          onMenu={workspaceMenu}
        />
      )}
      {(!narrow || !shown) && (
        <main>
          {!shown && (
            <div className="titlebar">
              <button type="button" aria-label={m("toggleSidebar")} onClick={() => setSidebar(true)}>
                <Icon name="sidebar" size={18} />
              </button>
              <button
                type="button"
                className="workspace-title"
                disabled={!workspace}
                onClick={() => workspace && workspaceMenu(workspace.key)}
              >
                {home ? m("chief") : workspace && (workspace.name || m("untitled"))}
              </button>
              <button type="button" aria-label={m("newWorkspace")} onClick={() => newMenu(true)}>
                <Icon name="add" size={18} />
              </button>
            </div>
          )}
          {workspace && workspace.screens.length > 1 && (
            <div className="screens" role="tablist">
              {workspace.screens.map((candidate, index) => (
                <button
                  type="button"
                  role="tab"
                  key={candidate.id}
                  aria-selected={candidate === screen}
                  onClick={() =>
                    setPicks((current) => ({
                      ...current,
                      screens: { ...current.screens, [workspace.key]: candidate.id },
                    }))
                  }
                >
                  {candidate.name || index + 1}
                </button>
              ))}
            </div>
          )}
          <div className="stage">
            {screen && (
              <MacPanes
                key={screen.id}
                session={session}
                frame={frame}
                screen={screen}
                picks={picks}
                narrow={narrow}
                onPane={(inScreen, id) =>
                  setPicks((current) => ({ ...current, panes: { ...current.panes, [inScreen]: id } }))
                }
                onTab={(inScreen, inPane, chosen) =>
                  setPicks((current) => ({
                    ...current,
                    panes: { ...current.panes, [inScreen]: inPane },
                    tabs: { ...current.tabs, [inPane]: chosen.surface },
                  }))
                }
                onNewTab={(id) => void run("new-tab", { pane: id })}
                onSplit={(id, dir) => void run("split", { pane: id, dir })}
                onTabMenu={(target) => {
                  const inPane = locate(state.workspaces, target.surface)?.pane;
                  if (inPane !== undefined) tabMenu(target, inPane);
                }}
              />
            )}
            {home && <p className="note">{m("chiefBody")}</p>}
          </div>
        </main>
      )}
      {(loading || state.link === "down") && (
        <div className="link-state" role="status">
          {m(loading ? "connecting" : "lost")}
        </div>
      )}
      {toast && (
        <div className="link-state" role="alert">
          {toast}
        </div>
      )}
      {menu && (
        <div className="menu-back">
          <button
            type="button"
            className="menu-shade"
            aria-label={m("dismiss")}
            tabIndex={-1}
            onClick={() => setMenu(null)}
          />
          <div className="menu" role="menu" aria-label={menu.title}>
            <strong>{menu.title}</strong>
            {menu.items.map((item) => (
              <button
                type="button"
                role="menuitem"
                key={item.label}
                className={item.danger ? "danger" : ""}
                disabled={item.disabled}
                onClick={() => {
                  setMenu(null);
                  item.run();
                }}
              >
                {item.icon && <Icon name={item.icon} size={18} />}
                <span>
                  {item.label}
                  {item.detail && <small>{item.detail}</small>}
                </span>
              </button>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}
