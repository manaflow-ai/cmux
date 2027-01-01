// Pure state of the web client's Cloud section: which Cloud workspaces show, as the same small
// workspaces macState.mjs makes of the Mac's own. No I/O (cloudState.test.mjs).
//
// The Cloud host keeps workspaces, chats and shells, each named by a 32-digit hex key that the
// client makes; panes and tab order belong to each client. The Mac app keeps its own layout in a file,
// which this only reads; `web` holds what was made, closed or named on the web.

const KEY = /^[0-9a-f]{32}$/;
const isKey = (value) => typeof value === "string" && KEY.test(value);
export const newKey = () => crypto.randomUUID().replaceAll("-", "");

/** The page names surfaces, panes and workspaces by number. A Cloud key's first 48 bits, over the
 * daemon's own range, are the same number after every restart. */
export const CLOUD_BASE = 2 ** 50;
export const handle = (key) => CLOUD_BASE + Number.parseInt(key.slice(0, 12), 16);
export const isCloud = (value) => Number.isSafeInteger(value) && value >= CLOUD_BASE;

export const AGENTS = ["codex", "claude", "opencode", "pi", "agy"];
const agentOf = (value) => (AGENTS.includes(value) ? value : AGENTS[0]);
const BUSY = new Set(["starting", "running", "stopping"]);

export const emptyWeb = () => ({ version: 1, works: [], tabs: [], closed: [], titles: {}, labels: {}, chats: {} });
const record = (value) => (value && typeof value === "object" && !Array.isArray(value) ? value : {});

/** The web's saved layout; anything unreadable in it is left out. */
export function readWeb(text) {
  try {
    const saved = JSON.parse(text);
    if (saved.version !== 1) return emptyWeb();
    return {
      version: 1,
      works: saved.works.filter(isKey),
      tabs: saved.tabs.filter((tab) => isKey(tab.id) && isKey(tab.work) && isKey(tab.pane)),
      closed: saved.closed.filter((ids) => Array.isArray(ids) && ids.length && ids.every(isKey)),
      titles: record(saved.titles),
      labels: record(saved.labels),
      // What cloudChat.mjs keeps; it reads each one with care itself.
      chats: Object.fromEntries(Object.entries(record(saved.chats)).filter(([id]) => isKey(id))),
    };
  } catch {
    return emptyWeb();
  }
}

/** The Mac app's saved Cloud layout, or an empty one. */
export function readMac(text) {
  try {
    const { works, closed } = JSON.parse(text);
    return {
      works: works.filter((work) => isKey(work.id) && Array.isArray(work.panes)),
      closed: (closed ?? []).flatMap(({ tabs }) => tabs ?? []),
    };
  } catch {
    return { works: [], closed: [] };
  }
}

/** Every Cloud workspace to show, each with its panes: the Mac's, then the web's, then chats the host
 * knows that no layout holds. */
export function mergeWorks(mac, web, host) {
  const works = new Map();
  const seen = new Set([...mac.closed, ...web.closed.flat()]);
  const open = (id) => {
    if (!works.has(id)) works.set(id, { id, panes: [] });
    return works.get(id);
  };
  const place = (work, pane, tab, shape = {}) => {
    if (seen.has(tab.id)) return;
    seen.add(tab.id);
    let found = work.panes.find(({ id }) => id === pane);
    if (!found) work.panes.push((found = { id: pane, down: false, fraction: 0.5, tabs: [], ...shape }));
    found.tabs.push(tab);
  };
  for (const work of mac.works) {
    // The Mac's file can be of a pool this pairing no longer reaches.
    if (!host.works.has(work.id)) continue;
    for (const { id, tabs, down, fraction } of work.panes)
      for (const tab of tabs ?? [])
        if (isKey(id) && isKey(tab.id))
          place(
            open(work.id),
            id,
            {
              id: tab.id,
              kind: tab.kind,
              agent: tab.agent,
              label: tab.label,
              model: tab.model,
              effort: tab.effort,
              mode: tab.mode,
            },
            { down, fraction },
          );
  }
  for (const { work: id, pane, down, ...tab } of web.tabs) {
    if (seen.has(tab.id)) continue;
    const work = open(id);
    // `down` is how a pane is split from the next one.
    if (work.panes.length && !work.panes.some((held) => held.id === pane)) work.panes.at(-1).down = down === true;
    place(work, pane, tab);
  }
  for (const thread of host.threads.values())
    if (!seen.has(thread.tab)) {
      const work = open(thread.work);
      place(work, work.panes[0]?.id ?? thread.work, { id: thread.tab, kind: "chat", agent: thread.agent });
    }
  // Newest on the web first: a workspace just made is the one wanted.
  const recent = web.works.filter((id) => works.has(id)).reverse();
  return [...recent.map((id) => works.get(id)), ...[...works.values()].filter(({ id }) => !recent.includes(id))].filter(
    ({ panes }) => panes.length,
  );
}

const PAGE_KIND = { terminal: "terminal", chat: "chat", browser: "browser" };

function projectTab(tab, host, web) {
  const thread = host.threads.get(tab.id);
  const label = web.labels[tab.id] || tab.label;
  const mark = thread?.state === "waiting" ? "attention" : BUSY.has(thread?.state) ? "working" : null;
  return {
    surface: handle(tab.id),
    kind: PAGE_KIND[tab.kind] ?? "browser",
    cloud: true,
    title: label || (tab.kind === "terminal" ? host.shells.get(tab.id) || "bash" : (thread?.title ?? "")),
    ...(tab.kind === "chat"
      ? { harness: agentOf(thread?.agent ?? tab.agent), here: true, session: thread ? tab.id : null }
      : {}),
    ...(mark ? { mark } : {}),
  };
}

/** The panes in a row, each split from the rest, as the Mac app lays a Cloud workspace out. */
function layoutOf(panes) {
  const [first, ...rest] = panes;
  const leaf = { type: "leaf", pane: handle(first.id) };
  if (!rest.length) return leaf;
  const ratio = Math.min(0.95, Math.max(0.05, Number(first.fraction) || 0.5));
  return { type: "split", dir: first.down ? "down" : "right", ratio, a: leaf, b: layoutOf(rest) };
}

const MARKS = ["attention", "working"];

export function projectCloud(works, host, web) {
  return works.map((work) => {
    const panes = work.panes.map((pane) => ({
      id: handle(pane.id),
      active: 0,
      tabs: pane.tabs.map((tab) => projectTab(tab, host, web)),
    }));
    const marks = panes.flatMap(({ tabs }) => tabs.map(({ mark }) => mark));
    const known = host.works.get(work.id);
    return {
      id: handle(work.id),
      key: `cloud:${work.id}`,
      cloud: true,
      name: web.titles[work.id] || known?.title || known?.name || "",
      color: null,
      pinned: false,
      mark: MARKS.find((mark) => marks.includes(mark)) ?? null,
      screens: [{ id: handle(work.id), name: "", layout: layoutOf(work.panes), activePane: null, panes }],
    };
  });
}

/** The Mac's sidebar with the Cloud section before the Mac's own list, which can be long. */
export function withCloud(sidebar, workspaces, link) {
  const rows = [...sidebar.rows];
  const at = rows.findIndex(({ type }) => type === "header");
  rows.splice(
    at < 0 ? rows.length : at,
    0,
    { type: "header", id: "cloud", title: "Cloud", cloud: true },
    ...workspaces.map(({ key }) => ({
      type: "workspace",
      id: key,
      key,
      depth: 0,
      pinned: false,
      archived: false,
    })),
  );
  return { ...sidebar, rows, cloud: link };
}

const text = (value, max) => typeof value === "string" && value.length <= max;
const MODES = { terminal: ["terminal"], chat: ["chat"], both: ["chat", "terminal"] };

/** One command on the Cloud section: the next `web`, what the host must do, and the surface to show.
 * Null for anything not allowed. Opening the tab, not this, is what makes a workspace on the host. */
export function cloudCommand(cmd, args, { works, web, host }) {
  const next = structuredClone(web);
  const tabs = works.flatMap((work) => work.panes.flatMap((pane) => pane.tabs.map((tab) => ({ work, pane, tab }))));
  const bySurface = tabs.find(({ tab }) => handle(tab.id) === args?.surface);
  const byPane = tabs.find(({ pane }) => handle(pane.id) === args?.pane);
  const byWork = works.find((work) => handle(work.id) === args?.workspace);
  const add = (work, pane, kind, extra = {}) => {
    const id = newKey();
    next.tabs.push({ id, work, pane, kind, agent: agentOf(args?.agent), ...extra });
    return handle(id);
  };
  const close = (found) => {
    if (!found.length) return null;
    next.closed.push(found.map(({ tab }) => tab.id));
    return { web: next };
  };
  switch (cmd) {
    case "cloud-workspace": {
      const kinds = Object.hasOwn(MODES, args?.mode) ? MODES[args.mode] : null;
      if (!kinds) return null;
      const work = newKey();
      next.works.push(work);
      const [surface] = kinds.map((kind) => add(work, newKey(), kind));
      return { web: next, surface };
    }
    case "new-tab":
    case "new-chat":
      return byPane
        ? { surface: add(byPane.work.id, byPane.pane.id, cmd === "new-tab" ? "terminal" : "chat"), web: next }
        : null;
    case "split":
      return byPane && ["right", "down"].includes(args.dir) && byPane.work.panes.length < 64
        ? { surface: add(byPane.work.id, newKey(), "terminal", { down: args.dir === "down" }), web: next }
        : null;
    case "close-surface":
      return close(bySurface ? [bySurface] : []);
    case "close-workspace":
      return close(tabs.filter(({ work }) => work === byWork));
    case "cloud-reopen": {
      const ids = next.closed.pop();
      return ids ? { web: next, surface: handle(ids[0]) } : null;
    }
    case "rename-workspace": {
      if (!byWork || !text(args.name, 60) || !args.name.trim()) return null;
      next.titles[byWork.id] = args.name.trim();
      const known = host.works.has(byWork.id);
      return { web: next, ...(known ? { send: { op: "renameWork", work: byWork.id, text: args.name.trim() } } : {}) };
    }
    case "rename-surface": {
      if (!bySurface || !text(args.name, 60)) return null;
      next.labels[bySurface.tab.id] = args.name.trim();
      return { web: next };
    }
    default:
      return null;
  }
}

/** Text for a shell's input. A program that asked for it gets a paste marked as one; the marks
 * cannot come from the pasted text itself. */
export function inputBytes(data, { paste, bracketed } = {}) {
  if (!paste) return Buffer.from(data);
  const clean = data
    .replaceAll("\r\n", "\r")
    .replaceAll("\n", "\r")
    // Every control character but tab and return, as they are keys to a program. Taking out only the
    // end mark is not enough: what is left around it can join to a new one.
    // oxlint-disable-next-line no-control-regex
    .replaceAll(/[\x00-\x08\x0b-\x0c\x0e-\x1f\x7f-\x9f]/g, " ");
  return Buffer.from(bracketed ? `\x1b[200~${clean}\x1b[201~` : clean);
}

/** The sign-in address the helper prints, only when it is really cmux's own. */
export function signInUrl(output) {
  const found = /https:\/\/\S+/.exec(output)?.[0];
  if (!found) return null;
  const url = new URL(found);
  const own = url.origin === "https://cmux.com" && url.pathname === "/handler/cli-auth-confirm" && !url.username;
  return own && url.searchParams.get("login_code") ? url.href : null;
}
