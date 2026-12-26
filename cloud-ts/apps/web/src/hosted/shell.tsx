import { type ComponentType, lazy, type LazyExoticComponent, Suspense, useEffect, useMemo, useState } from "react";
import { startRefusal, useCapabilities } from "../api/capabilities.ts";
import { Link, match, navigate, usePath } from "../router.tsx";
import { searchThreads } from "../search.ts";
import { store, useLists } from "../store.ts";
import { TerminalTabs } from "../terminals.tsx";
import { ago, Dot, RefusalNote, type Slots, SlotsContext } from "../ui.tsx";
import { Icon, type IconName } from "./icons.tsx";
import { NewChatPage } from "./new-chat.tsx";
import { ownOn, useOwnMachines } from "./own/machines.ts";
import { ShareButton } from "./share-button.tsx";
import { signInUrl } from "./account.ts";
import { SIGN_IN_AGAIN, useMembers, useSharedWithMe, useSharing } from "./shares.ts";
import { useLink, useSession } from "./state.ts";
import { View } from "./terminal-view.tsx";

// The hosted app's shell, close to cmux on the Mac: a sidebar of chats and one page beside it. On
// a narrow screen the sidebar is a page of its own. Only pages the hosted backend serves are here:
// no accounts, API tokens, team members, environments or integrations.

const Files = lazy(() => import("../files.tsx").then((m) => ({ default: m.Files })));

const SLOTS: Slots = {
  Terminal: (p) => <TerminalTabs machineId={p.machineId} cwd={p.cwd ?? undefined} onClose={p.onClose} View={View} />,
  Files: (p) => (
    <Suspense fallback={<div className="skeleton" aria-busy="true" />}>
      <Files machineId={p.machineId} path={p.cwd ?? undefined} />
    </Suspense>
  ),
  Share: ShareButton,
  Person: ({ id }) => <>{useMembers(true).nameOf(id)}</>,
};

type PageProps = { params: Record<string, string> };
const loaders = {
  thread: () => import("../pages/thread.tsx"),
  threads: () => import("../pages/threads.tsx"),
  machines: () => import("../pages/machines.tsx"),
  machine: () => import("../pages/machine.tsx"),
  projects: () => import("../pages/projects.tsx"),
  activity: () => import("../pages/activity.tsx"),
  knowledge: () => import("../pages/knowledge.tsx"),
  usage: () => import("../pages/usage.tsx"),
  settings: () => import("./settings.tsx"),
  shared: () => import("./shared-page.tsx"),
  own: () => import("./own/page.tsx"),
} satisfies Record<string, () => Promise<{ default: ComponentType<PageProps> }>>;
type PageName = keyof typeof loaders;
const pages = Object.fromEntries(Object.entries(loaders).map(([k, l]) => [k, lazy(l as () => Promise<{ default: ComponentType<PageProps> }>)])) as Record<PageName, LazyExoticComponent<ComponentType<PageProps>>>;

const ROUTES: [string, PageName, Record<string, string>?][] = [
  ["/t/:id", "thread"],
  ["/s/:id", "shared"],
  ["/app/threads", "threads"],
  ["/app/machines", "machines"],
  ["/app/machines/:id", "machine"],
  ["/app/projects", "projects"],
  ["/app/projects/:id", "projects"],
  ["/app/activity", "activity"],
  ["/app/knowledge", "knowledge", { kind: "doc" }],
  ["/app/knowledge/:id", "knowledge", { kind: "doc" }],
  ["/app/skills", "knowledge", { kind: "skill" }],
  ["/app/skills/:id", "knowledge", { kind: "skill" }],
  ["/app/usage", "usage"],
  ["/app/own", "own"],
  ["/app/own/:id", "own"],
  ["/app/own/:id/:workspace", "own"],
  ["/app/settings", "settings"],
];
const MORE: { to: string; label: string; page: PageName }[] = [
  { to: "/app/threads", label: "All chats", page: "threads" },
  { to: "/app/machines", label: "Machines", page: "machines" },
  { to: "/app/projects", label: "Projects", page: "projects" },
  { to: "/app/activity", label: "Activity", page: "activity" },
  { to: "/app/knowledge", label: "Knowledge", page: "knowledge" },
  { to: "/app/skills", label: "Skills", page: "knowledge" },
  { to: "/app/usage", label: "Usage", page: "usage" },
  { to: "/app/settings", label: "Settings", page: "settings" },
];

function route(path: string): { page: PageName | "new"; params: Record<string, string> } {
  for (const [pattern, page, extra] of ROUTES) {
    const params = match(pattern, path);
    if (params) return { page, params: { ...params, ...extra } };
  }
  return { page: "new", params: {} };
}

function Tool(p: { icon: IconName; label: string; pressed?: boolean; onClick: () => void }) {
  return (
    <button type="button" className="tool" aria-label={p.label} title={p.label} aria-pressed={p.pressed} onClick={p.onClick}>
      <Icon name={p.icon} size={18} />
    </button>
  );
}

function SharedWithMe({ path }: { path: string }) {
  const on = useSharing();
  const shared = useSharedWithMe(on);
  const members = useMembers(on);
  const { reload } = shared;
  // Someone may have shared a chat while this page was in the background.
  useEffect(() => {
    if (!on) return;
    const shown = () => !document.hidden && reload();
    document.addEventListener("visibilitychange", shown);
    return () => document.removeEventListener("visibilitychange", shown);
  }, [on]);
  if (!on) return null;
  const threads = shared.data?.threads ?? [];
  return (
    <>
      <div className="side-label">Shared with me</div>
      {threads.map((t) => (
        <Link key={t.id} to={`/s/${t.id}`} className="row" aria-current={path === `/s/${t.id}` ? "page" : undefined} title={`${t.title} (${members.nameOf(t.share.owner)})`}>
          <Dot status={t.status} />
          <span className="title">{t.title}</span>
          <span className="muted small side-owner">{members.nameOf(t.share.owner)}</span>
        </Link>
      ))}
      {shared.data && !threads.length && <div className="side-empty muted">Nothing yet.</div>}
      {shared.code === SIGN_IN_AGAIN && (
        <div className="side-empty muted">
          Your team asks you to sign in again. <a href={signInUrl(location)}>Sign in</a>
        </div>
      )}
      {(shared.data?.incomplete || (shared.error && shared.code !== SIGN_IN_AGAIN)) && <div className="side-empty muted">Some shared chats could not be loaded.</div>}
    </>
  );
}

/** The person's own Macs, when the platform has them on. */
function OwnMacs({ path }: { path: string }) {
  const own = useOwnMachines();
  if (!ownOn(own)) return null;
  const machines = own.data?.machines ?? [];
  return (
    <>
      <div className="side-label">Own Macs</div>
      {machines.map((m) => (
        <Link key={m.machine} to={`/app/own/${m.machine}`} className="row" aria-current={path.startsWith(`/app/own/${m.machine}`) ? "page" : undefined} title={m.name}>
          <Dot status="ready" />
          <span className="title">{m.name || m.host || "Mac"}</span>
        </Link>
      ))}
      {!own.data && <div className="side-empty muted">Your Macs could not be read.</div>}
      {own.data && (
        <Link to="/app/own" className="row" aria-current={path === "/app/own" ? "page" : undefined}>
          <span className="title muted">{machines.length ? "Manage" : "No Mac can be reached"}</span>
        </Link>
      )}
    </>
  );
}

function Sidebar({ path, onLeave }: { path: string; onLeave: () => void }) {
  const lists = useLists();
  const link = useLink();
  const { account, team, switchTeam } = useSession();
  const [searching, setSearching] = useState(false);
  const [q, setQ] = useState("");
  const threads = useMemo(() => Object.values(lists.threads).sort((a, b) => b.createdAt - a.createdAt), [lists.threads]);
  const shown = useMemo(() => searchThreads(threads, q).slice(0, 100), [threads, q]);
  const openId = match("/t/:id", path)?.id;
  const current = openId ? store().resolve(openId) : null;
  return (
    <aside className="sidebar" aria-label="Chats" onClick={(e) => (e.target as HTMLElement).closest("a") && onLeave()}>
      <div className="side-bar">
        <select className="team" aria-label="Team" value={team} onChange={(e) => switchTeam(e.target.value)}>
          {account.teams.map((t) => (
            <option key={t.id} value={t.id}>
              {t.personal ? `${t.name} (personal)` : t.name}
            </option>
          ))}
        </select>
        <Tool
          icon={searching ? "close" : "search"}
          label={searching ? "Close the search" : "Search chats"}
          pressed={searching}
          onClick={() => {
            setSearching(!searching);
            setQ("");
          }}
        />
        <Tool
          icon="add"
          label="New chat"
          onClick={() => {
            navigate("/");
            onLeave();
          }}
        />
      </div>
      {searching && <input className="input side-find" type="search" autoFocus placeholder="Search chats" aria-label="Search chats" value={q} onChange={(e) => setQ(e.target.value)} onKeyDown={(e) => e.key === "Escape" && setSearching(false)} />}
      <nav className="rows">
        <div className="side-label">
          Chats <span className="muted">Private to you</span>
        </div>
        {shown.map((t) => (
          <Link key={t.id} to={`/t/${t.id}`} className="row" aria-current={t.id === current || t.id === openId ? "page" : undefined} title={t.title}>
            <Dot status={t.status} />
            <span className="title">{t.title}</span>
            <span className="muted small">{ago(t.createdAt)}</span>
          </Link>
        ))}
        {!shown.length && (q || lists.loaded) && (
          <div className="side-empty">
            <span className="muted">{q ? "No chat matches." : "No chats yet."}</span>
            {!q && (
              <Link to="/" className="btn sm">
                New chat
              </Link>
            )}
          </div>
        )}
        {!shown.length && !q && !lists.loaded && <div className="side-empty muted">{link.refused ? "The chats could not be loaded." : "Loading chats…"}</div>}
        <SharedWithMe path={path} />
        <OwnMacs path={path} />
        <div className="side-label">Cloud</div>
        {MORE.map((i) => (
          <Link key={i.to} to={i.to} className="row" aria-current={path === i.to || path.startsWith(`${i.to}/`) ? "page" : undefined} onPointerEnter={() => void loaders[i.page]()}>
            <span className="title">{i.label}</span>
          </Link>
        ))}
      </nav>
    </aside>
  );
}

const NARROW = "(max-width: 760px)";

export function Shell() {
  const path = usePath();
  const link = useLink();
  // A phone starts at the list, as cmux does; an address of a chat or page opens that.
  const [menu, setMenu] = useState(() => path === "/" && !location.search && matchMedia(NARROW).matches);
  const caps = useCapabilities();
  const { page, params } = route(path);
  const [late, setLate] = useState(false);

  useEffect(() => {
    // A drop that mends itself at once is not worth a word.
    if (link.state !== "closed") return setLate(false);
    const t = setTimeout(() => setLate(true), 1500);
    return () => clearTimeout(t);
  }, [link.state]);
  useEffect(() => {
    const idle = (window as { requestIdleCallback?: (f: () => void) => void }).requestIdleCallback ?? ((f: () => void) => setTimeout(f, 300));
    idle(() => void loaders.thread());
  }, []);

  const Lazy = page === "new" ? null : pages[page];
  const refused = link.refused ?? (caps.error ? { code: caps.code, error: caps.error } : undefined);
  const blocked = startRefusal(caps.data);
  return (
    <SlotsContext value={SLOTS}>
      <div className={`shell hosted${menu ? " menu-open" : ""}`}>
        <Sidebar path={path} onLeave={() => setMenu(false)} />
        <main className="main">
          <button type="button" className="tool menu-btn" onClick={() => setMenu(true)} aria-label="Chats">
            <Icon name="sidebar" size={18} />
          </button>
          {refused && !blocked && (
            <div className="main-note">
              <RefusalNote code={refused.code} message={refused.error} />
            </div>
          )}
          {Lazy ? (
            <Suspense fallback={<div className="page" aria-busy="true" />}>
              <Lazy key={page} params={params} />
            </Suspense>
          ) : (
            <NewChatPage key={location.search} caps={caps.data} blocked={blocked} />
          )}
        </main>
        {late && (
          <div className="link-state" role="status">
            Disconnected. Trying again…
          </div>
        )}
      </div>
    </SlotsContext>
  );
}
