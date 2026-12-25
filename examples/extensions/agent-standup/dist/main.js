// Built by cmux app pack from src/main.ts. Do not edit.
(() => {
  var __defProp = Object.defineProperty;
  var __returnValue = (v) => v;
  function __exportSetter(name, newValue) {
    this[name] = __returnValue.bind(null, newValue);
  }
  var __export = (target, all) => {
    for (var name in all)
      __defProp(target, name, {
        get: all[name],
        enumerable: true,
        configurable: true,
        set: __exportSetter.bind(all, name)
      });
  };
  var exports_main = {};
  __export(exports_main, {
    ago: () => ago,
    renderStandup: () => renderStandup,
    standup: () => standup,
    summary: () => summary
  });
  var g = globalThis;
  var cmux = g.cmux;
  var { signal, computed, effect, onCleanup, untrack } = g;
  var {
    VStack,
    HStack,
    ZStack,
    LazyVStack,
    Group,
    ForEach,
    Reorderable,
    Text,
    Icon,
    Image,
    Button,
    Menu,
    Spacer,
    Divider,
    Row,
    Badge,
    EmptyState,
    Panel,
    Toggle,
    Slider,
    TextField,
    ProgressView,
    Circle,
    Capsule,
    Rectangle,
    RoundedRectangle,
    Line,
    Particles
  } = g;
  function chats() {
    const l = cmux.live("agent_chat.list", {}, {
      events: ["agent_chat.changed"],
      select: (v) => v?.chats ?? []
    });
    const live = () => l();
    live.loading = () => l.loading();
    live.error = () => l.error() ?? undefined;
    live.refresh = () => l.refresh();
    return live;
  }
  var HOUR = 3600000;
  var changedAt = (c) => Number(c.updated_ms) || 0;
  var plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;
  function standup(list, now, hours) {
    const since = now - hours * HOUR;
    const byProject = new Map;
    for (const c of list) {
      if (changedAt(c) < since)
        continue;
      const name = c.project || c.cwd?.split("/").filter(Boolean).at(-1) || "No project";
      byProject.set(name, [...byProject.get(name) ?? [], c]);
    }
    return [...byProject.entries()].map(([name, cs]) => {
      const sorted = cs.sort((a, b) => changedAt(b) - changedAt(a));
      return { name, chats: sorted, latest: changedAt(sorted[0]) };
    }).sort((a, b) => b.latest - a.latest);
  }
  function summary(projects) {
    const all = projects.flatMap((p) => p.chats);
    const count = (pred) => all.filter(pred).length;
    const parts = [
      `${plural(count((c) => c.state === "idle"), "chat")} finished`,
      `${count((c) => c.state === "working")} working`,
      `${count((c) => c.state === "input")} waiting for you`
    ];
    const stopped = count((c) => c.state === "failed" || c.state === "lost");
    if (stopped)
      parts.push(`${stopped} stopped`);
    return parts.join(" · ");
  }
  function ago(ms, now) {
    const minutes = Math.max(0, Math.round((now - ms) / 60000));
    if (minutes < 1)
      return "just now";
    if (minutes < 60)
      return `${minutes} min ago`;
    return `${Math.round(minutes / 60)} h ago`;
  }
  var STATE = {
    idle: { label: "Finished", symbol: "checkmark.circle", tone: null },
    working: { label: "Working", symbol: "bolt.horizontal", tone: "success" },
    input: { label: "Waiting for you", symbol: "questionmark.bubble", tone: "warning" },
    failed: { label: "Failed", symbol: "exclamationmark.triangle", tone: "danger" },
    lost: { label: "Lost", symbol: "exclamationmark.triangle", tone: "danger" }
  };
  var stateOf = (c) => STATE[c.state] ?? { label: c.state, symbol: "circle", tone: null };
  function openChat(chat) {
    cmux.actions.run("agent.openSessionTab", { session: chat.id, ...chat.machine ? { host: chat.machine } : {} }).catch((e) => cmux.toast({ title: "Couldn't open the chat", message: e instanceof Error ? e.message : String(e), tone: "warning" }));
  }
  function renderStandup() {
    const list = chats();
    const [now, setNow] = signal(Date.now());
    const timer = cmux.timer.every(5 * 60000, () => setNow(Date.now()));
    onCleanup(() => cmux.timer.clear(timer));
    const hours = computed(() => {
      const h = Number(cmux.app.settings().hours);
      return Number.isFinite(h) && h > 0 ? h : 24;
    });
    const projects = computed(() => standup(list() ?? [], now(), hours()));
    return VStack({ spacing: 2 }, [
      () => projects().length ? Text(() => summary(projects())).font("caption").color(cmux.theme.text.secondary) : null,
      ForEach({ items: projects, key: (p) => p.name }, (p) => VStack({ spacing: 0 }, [
        Text(() => p().name).font("headline").lineLimit(1),
        ForEach({ items: () => p().chats, key: (c) => c.id }, (c) => Row({
          title: () => c().title || "Untitled chat",
          subtitle: () => `${stateOf(c()).label} · ${ago(changedAt(c()), now())}`,
          symbol: () => stateOf(c()).symbol,
          tint: () => stateOf(c()).tone
        }).onTap(() => openChat(c())))
      ])),
      () => list.error() ? EmptyState({ title: "Can't read your chats", message: list.error().message, symbol: "exclamationmark.triangle" }) : null,
      () => !list.error() && list() !== undefined && projects().length === 0 ? EmptyState({ title: "A quiet day", message: `No agent chat changed in the last ${hours()} hours.`, symbol: "sun.max" }) : null
    ]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
