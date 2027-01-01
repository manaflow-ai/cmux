import { type ComponentType, lazy, type LazyExoticComponent, Suspense, useEffect, useMemo, useState } from "react";
import { NewThreadPage } from "./pages/new-thread.tsx";
import { Link, match, navigate, usePath } from "./router.tsx";
import { searchThreads } from "./search.ts";
import { store, useLists } from "./store.ts";
import { ago, Dot, type Slots, SlotsContext } from "./ui.tsx";

// The page shell: sidebar (navigation, thread search, recent threads) and the routed page.
// The shell and the new-thread page are in the first bundle; every other page is its own
// chunk, fetched when first opened and warmed up while the browser is idle.

// ─── MOUNT POINT for the terminals/files workstream ─────────────────────────────────────────
// The thread view and the machine page render whatever is here (props: ui.tsx `TerminalProps`
// and `FilesProps`). The terminal lists and creates the machine's PTYs itself, over its own
// socket of binary frames (namespace "term"); no page opens one with the core `term.open`.
// Both are their own chunks: the terminal emulator is several times the size of the rest of
// the app, and the first paint must not carry it.
const Terminals = lazy(() => import("./terminal.tsx").then((m) => ({ default: m.Terminals })));
const Files = lazy(() => import("./files.tsx").then((m) => ({ default: m.Files })));
const SLOTS: Slots = {
  Terminal: (p) => (
    <Suspense fallback={<div className="skeleton" aria-busy="true" />}>
      <Terminals machineId={p.machineId} cwd={p.cwd ?? undefined} onClose={p.onClose} />
    </Suspense>
  ),
  Files: (p) => (
    <Suspense fallback={<div className="skeleton" aria-busy="true" />}>
      <Files machineId={p.machineId} path={p.cwd ?? undefined} />
    </Suspense>
  ),
};
// ────────────────────────────────────────────────────────────────────────────────────────────

type PageProps = { params: Record<string, string> };
type Loader = () => Promise<{ default: ComponentType<PageProps> }>;

const loaders = {
  thread: () => import("./pages/thread.tsx"),
  threads: () => import("./pages/threads.tsx"),
  machines: () => import("./pages/machines.tsx"),
  machine: () => import("./pages/machine.tsx"),
  projects: () => import("./pages/projects.tsx"),
  activity: () => import("./pages/activity.tsx"),
  knowledge: () => import("./pages/knowledge.tsx"),
  environments: () => import("./pages/environments.tsx"),
  usage: () => import("./pages/usage.tsx"),
  integrations: () => import("./pages/integrations.tsx"),
  settings: () => import("./pages/settings.tsx"),
  signIn: () => import("./pages/sign-in.tsx"),
} satisfies Record<string, Loader>;

const pages = Object.fromEntries(Object.entries(loaders).map(([k, l]) => [k, lazy(l as Loader)])) as Record<keyof typeof loaders, LazyExoticComponent<ComponentType<PageProps>>>;

const ROUTES: [string, keyof typeof loaders, Record<string, string>?][] = [
  ["/t/:id", "thread"],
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
  ["/app/environments", "environments"],
  ["/app/usage", "usage"],
  ["/app/integrations", "integrations"],
  ["/app/settings", "settings"],
  ["/app/settings/:tab", "settings"],
  ["/app/sign-in", "signIn"],
];

const NAV: { label: string; items: { to: string; label: string; page: keyof typeof loaders }[] }[] = [
  {
    label: "Work",
    items: [
      { to: "/app/threads", label: "Threads", page: "threads" },
      { to: "/app/projects", label: "Projects", page: "projects" },
      { to: "/app/machines", label: "Machines", page: "machines" },
      { to: "/app/environments", label: "Environments", page: "environments" },
      { to: "/app/activity", label: "Activity", page: "activity" },
    ],
  },
  {
    label: "Team",
    items: [
      { to: "/app/knowledge", label: "Knowledge", page: "knowledge" },
      { to: "/app/skills", label: "Skills", page: "knowledge" },
      { to: "/app/usage", label: "Usage", page: "usage" },
      { to: "/app/integrations", label: "Integrations", page: "integrations" },
      { to: "/app/settings", label: "Settings", page: "settings" },
    ],
  },
];

export function resolveRoute(path: string): { page: keyof typeof loaders | "new"; key: string; params: Record<string, string> } {
  for (const [pattern, page, extra] of ROUTES) {
    const params = match(pattern, path);
    if (params) {
      // A fork or restore goes straight to another machine. Its terminal, files and forms
      // need a fresh mount. Moving between threads still keeps the chat view mounted.
      const key = page === "machine" ? `machine:${params.id}` : page;
      return { page, key, params: { ...params, ...extra } };
    }
  }
  return { page: "new", key: "new", params: {} };
}

function Sidebar({ path, onNavigate }: { path: string; onNavigate: () => void }) {
  const lists = useLists();
  const [q, setQ] = useState("");
  const threads = useMemo(() => Object.values(lists.threads).sort((a, b) => b.createdAt - a.createdAt), [lists.threads]);
  const shown = useMemo(() => searchThreads(threads, q).slice(0, 60), [threads, q]);
  const openId = match("/t/:id", path)?.id;
  const current = openId ? store().resolve(openId) : null;
  return (
    <aside className="side" onClick={(e) => (e.target as HTMLElement).closest("a") && onNavigate()}>
      <div className="brand">
        <Link to="/">cmux cloud</Link>
      </div>
      <div className="side-top">
        <Link to="/" className={`btn primary block${path === "/" ? " on" : ""}`}>
          New thread
        </Link>
      </div>
      <nav>
        {NAV.map((g) => (
          <div key={g.label} className="nav-group">
            <div className="nav-label">{g.label}</div>
            {g.items.map((i) => (
              <Link key={i.to} to={i.to} className={`nav-item${path === i.to || path.startsWith(`${i.to}/`) ? " on" : ""}`} onPointerEnter={() => void loaders[i.page]()}>
                {i.label}
              </Link>
            ))}
          </div>
        ))}
      </nav>
      <div className="nav-label">Recent threads</div>
      <input className="input side-search" type="search" placeholder="Search threads" value={q} onChange={(e) => setQ(e.target.value)} aria-label="Search threads" />
      <div className="side-threads">
        {shown.map((t) => (
          <Link key={t.id} to={`/t/${t.id}`} className={`thread-row${t.id === current || t.id === openId ? " on" : ""}`} title={t.title}>
            <Dot status={t.status} />
            <span className="thread-title">{t.title}</span>
            <span className="muted small">{ago(t.createdAt)}</span>
          </Link>
        ))}
        {!shown.length && <div className="muted small pad">{q ? "No thread matches." : lists.loaded ? "No threads yet." : ""}</div>}
      </div>
    </aside>
  );
}

export function App() {
  const path = usePath();
  const lists = useLists();
  const [menu, setMenu] = useState(false);
  const route = resolveRoute(path);

  useEffect(() => {
    if (lists.unauthorized && route.page !== "signIn") navigate("/app/sign-in", { replace: true });
  }, [lists.unauthorized, route.page]);

  // Warm the chat view's chunk once the first paint is done, so opening a thread never waits on it.
  useEffect(() => {
    const idle = (window as { requestIdleCallback?: (f: () => void) => void }).requestIdleCallback ?? ((f: () => void) => setTimeout(f, 300));
    idle(() => void loaders.thread());
  }, []);

  const Lazy = route.page === "new" ? null : pages[route.page];
  if (route.page === "signIn") {
    return (
      <Suspense fallback={null}>
        <pages.signIn params={route.params} />
      </Suspense>
    );
  }
  return (
    <SlotsContext value={SLOTS}>
      <div className={`shell${menu ? " menu-open" : ""}`}>
        <Sidebar path={path} onNavigate={() => setMenu(false)} />
        <main className="main">
          <button type="button" className="btn ghost menu-btn" onClick={() => setMenu((m) => !m)} aria-label="Menu">
            ☰
          </button>
          {Lazy ? (
            <Suspense fallback={<div className="page" aria-busy="true" />}>
              <Lazy key={route.key} params={route.params} />
            </Suspense>
          ) : (
            <NewThreadPage />
          )}
        </main>
      </div>
    </SlotsContext>
  );
}
