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
    clockText: () => clockText,
    greetingText: () => greetingText,
    renderNewTab: () => renderNewTab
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
  function newTab(render) {
    return render;
  }
  function fromWatch(w) {
    const live = () => w.value();
    live.loading = () => w.status() === "loading";
    live.error = () => w.error();
    live.refresh = () => void w.refresh();
    return live;
  }
  function workspaces() {
    return fromWatch(cmux.watch("workspace.list"));
  }
  function recentChatsFields(query) {
    const fields = { limit: query.limit };
    if (query.state)
      fields.state = query.state;
    const after = query.after;
    if (after) {
      fields.before_ms = after.updated_ms ?? after.created_ms ?? 0;
      fields.before_id = after.id;
      if (after.machine)
        fields.before_machine = after.machine;
    }
    return fields;
  }
  function recentChats(query) {
    const l = cmux.live("agent_chat.list", recentChatsFields(query), {
      events: ["agent_chat.changed"],
      select: (v) => v?.chats ?? []
    });
    const live = () => l();
    live.loading = () => l.loading();
    live.error = () => l.error() ?? undefined;
    live.refresh = () => l.refresh();
    return live;
  }
  var MINUTE = 60000;
  var plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;
  function clockText(at) {
    const date = new Date(at);
    const hour = date.getHours();
    const minute = String(date.getMinutes()).padStart(2, "0");
    return `${hour % 12 || 12}:${minute} ${hour < 12 ? "AM" : "PM"}`;
  }
  function greetingText(at) {
    const hour = new Date(at).getHours();
    if (hour < 5)
      return "A quiet night for a fresh start";
    if (hour < 12)
      return "Good morning";
    if (hour < 18)
      return "Good afternoon";
    return "Good evening";
  }
  function run(id, args = {}) {
    cmux.actions.run(id, args).catch((error) => {
      cmux.toast({ title: "Couldn't run that action", message: error instanceof Error ? error.message : String(error), tone: "warning" });
    });
  }
  function openChat(chat) {
    run("agent.openSessionTab", { session: chat.id, ...chat.machine ? { host: chat.machine } : {} });
  }
  function actionButton(symbol, title, subtitle, action) {
    return Button(HStack({ spacing: 8 }, [
      Icon(symbol).color(cmux.theme.accent),
      VStack({ spacing: 1, alignment: "leading" }, [
        Text(title).font("callout").weight("semibold"),
        Text(subtitle).font("caption").color(cmux.theme.text.secondary)
      ]),
      Spacer()
    ]).paddingVertical(8).paddingHorizontal(10), action).frame({ maxWidth: "infinity" });
  }
  function actions() {
    return Panel({ style: "glass", spacing: 4 }, [
      Text("Start something").font("headline"),
      HStack({ spacing: 8 }, [
        actionButton("bubble.left.and.bubble.right", "New chat", "Ask an agent", () => run("palette.newAgentChat")),
        actionButton("terminal", "Terminal", "Open a shell", () => run("newSurface")),
        actionButton("globe", "Browser", "Open a page", () => run("openBrowser"))
      ])
    ]);
  }
  function recentPanel(recent) {
    return Panel({ style: "glass", spacing: 4 }, [
      HStack({ spacing: 8 }, [
        Icon("clock.arrow.circlepath").color(cmux.theme.accent),
        Text("Recent chats").font("headline"),
        Spacer(),
        Text(() => plural((recent() ?? []).length, "chat")).font("caption").color(cmux.theme.text.secondary)
      ]),
      Divider(),
      ForEach({ items: () => recent() ?? [], key: (chat) => chat.id }, (chat) => Row({
        title: () => chat().title || "Untitled chat",
        subtitle: () => chat().preview || (chat().project ?? "No project"),
        symbol: () => chat().state === "input" ? "questionmark.bubble" : chat().state === "working" ? "bolt.horizontal" : "bubble.left",
        tint: () => chat().state === "input" ? cmux.theme.warning : chat().state === "working" ? cmux.theme.accent : null
      }).onTap(() => openChat(chat()))),
      () => recent() === undefined ? EmptyState({ title: "Loading recent chats…", symbol: "clock" }) : recent().length === 0 ? EmptyState({ title: "No chats yet", message: "Start a new chat above.", symbol: "bubble.left" }) : null
    ]);
  }
  function workspacePanel(spaces) {
    return Panel({ style: "glass", spacing: 4 }, [
      HStack({ spacing: 8 }, [
        Icon("square.grid.2x2").color(cmux.theme.accent),
        Text("Workspaces").font("headline"),
        Spacer(),
        Text(() => plural((spaces() ?? []).length, "workspace")).font("caption").color(cmux.theme.text.secondary)
      ]),
      Divider(),
      ForEach({ items: () => spaces() ?? [], key: (space) => space.id }, (space) => Row({
        title: () => space().name,
        subtitle: () => space().focused ? "Current workspace" : "Switch here",
        symbol: () => space().focused ? "checkmark.circle.fill" : "square.grid.2x2",
        selected: () => space().focused,
        tint: () => space().focused ? cmux.theme.success : null
      }).onTap(() => cmux.workspace.focus({ workspace: space().id }).catch((error) => cmux.toast({ title: "Couldn't switch workspace", message: error instanceof Error ? error.message : String(error), tone: "warning" })))),
      () => spaces() === undefined ? EmptyState({ title: "Loading workspaces…", symbol: "square.grid.2x2" }) : spaces().length === 0 ? EmptyState({ title: "No workspaces", symbol: "square.grid.2x2" }) : null
    ]);
  }
  function header(cwd, now, showGreeting) {
    const folder = cwd?.split("/").filter(Boolean).at(-1);
    return HStack({ spacing: 16, alignment: "bottom" }, [
      VStack({ spacing: 3, alignment: "leading" }, [
        () => showGreeting() ? Text(() => greetingText(now())).font("largeTitle").weight("bold") : Text("Ready when you are").font("largeTitle").weight("bold"),
        Text(() => folder ? `A fresh tab in ${folder}` : "A fresh tab for your next move").font("title3").color(cmux.theme.text.secondary)
      ]),
      Spacer(),
      VStack({ spacing: 2, alignment: "trailing" }, [
        Text(() => clockText(now())).font("largeTitle").weight("light").monospaced(),
        Text("local time").font("caption").color(cmux.theme.text.secondary)
      ]).fixedSize("horizontal")
    ]);
  }
  function compactList(recent, spaces) {
    return VStack({ spacing: 2 }, [
      Text("Recent work").font("headline"),
      ForEach({ items: () => recent() ?? [], key: (chat) => chat.id }, (chat) => Row({ title: () => chat().title || "Untitled chat", subtitle: () => chat().preview || chat().project || "No project", symbol: "bubble.left" }).onTap(() => openChat(chat()))),
      Divider(),
      Text(() => `${plural((spaces() ?? []).length, "workspace")} ready`).font("caption").color(cmux.theme.text.secondary)
    ]);
  }
  var renderNewTab = newTab((context) => {
    const settings = () => cmux.app.settings();
    const layout = computed(() => ["focus", "split", "compact"].includes(String(settings().layout)) ? settings().layout : "focus");
    const showGreeting = computed(() => settings().showGreeting !== false);
    const limit = computed(() => {
      const value = Number(settings().recentLimit);
      return Number.isInteger(value) && value > 0 ? Math.min(value, 8) : 5;
    });
    const recent = recentChats({ limit: 8 });
    const shownRecent = computed(() => (recent() ?? []).slice(0, limit()));
    const spaces = workspaces();
    const [now, setNow] = signal(Date.now());
    const timer = cmux.timer.every(MINUTE, () => setNow(Date.now()));
    onCleanup(() => cmux.timer.clear(timer));
    return VStack({ spacing: 16 }, [
      header(context.cwd, now, showGreeting),
      ForEach({ items: () => [layout()], key: (value) => value }, (value) => {
        if (value() === "compact")
          return VStack({ spacing: 10 }, [actions(), compactList(shownRecent, spaces)]);
        if (value() === "split")
          return VStack({ spacing: 10 }, [actions(), HStack({ spacing: 12, alignment: "top" }, [recentPanel(shownRecent), workspacePanel(spaces)])]);
        return VStack({ spacing: 10 }, [actions(), recentPanel(shownRecent), workspacePanel(spaces)]);
      }),
      Spacer()
    ]).padding();
  });
  globalThis.__cmuxAppExports = { ...exports_main };
})();
