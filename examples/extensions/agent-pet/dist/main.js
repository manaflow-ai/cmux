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
    feel: () => feel,
    renderPet: () => renderPet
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
  function fromWatch(w) {
    const live = () => w.value();
    live.loading = () => w.status() === "loading";
    live.error = () => w.error();
    live.refresh = () => void w.refresh();
    return live;
  }
  function agents() {
    return fromWatch(cmux.watch("agent.list"));
  }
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
  var plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;
  function feel(agentList, chatList) {
    const waiting = chatList.filter((c) => c.state === "input");
    const failed = chatList.filter((c) => c.state === "failed" || c.state === "lost");
    const working = agentList.filter((a) => a.state === "working").length + chatList.filter((c) => c.state === "working").length;
    if (waiting.length > 0) {
      const first = waiting[0];
      const line = waiting.length === 1 ? `${first.title} is waiting for you` : `${plural(waiting.length, "chat")} are waiting for you`;
      return { mood: "waiting", line, symbol: "bell.fill", tone: cmux.theme.warning, chat: first };
    }
    if (failed.length > 0) {
      const first = failed[0];
      return { mood: "worried", line: `${first.title} stopped`, symbol: "exclamationmark.triangle.fill", tone: cmux.theme.danger, chat: first };
    }
    if (working > 0)
      return { mood: "busy", line: `Watching ${plural(working, "agent")} work`, symbol: "pawprint.fill", tone: cmux.theme.success, chat: null };
    if (agentList.length + chatList.length > 0)
      return { mood: "napping", line: "Napping: every agent is idle", symbol: "moon.zzz.fill", tone: cmux.theme.text.secondary, chat: null };
    return { mood: "lonely", line: "No agents yet. Start one and I'll keep an eye on it.", symbol: "sparkles", tone: cmux.theme.text.secondary, chat: null };
  }
  function openChat(chat) {
    cmux.actions.run("agent.openSessionTab", { session: chat.id, ...chat.machine ? { host: chat.machine } : {} }).catch((e) => cmux.toast({ title: "Couldn't open the chat", message: e instanceof Error ? e.message : String(e), tone: "warning" }));
  }
  function renderPet() {
    const agentList = agents();
    const chatList = chats();
    const feeling = computed(() => feel(agentList() ?? [], chatList() ?? []));
    const name = computed(() => String(cmux.app.settings().name ?? "").trim() || "Byte");
    return Panel({ style: "glass" }, [
      HStack({ spacing: 8 }, [
        Icon("cat.fill").font("largeTitle").color(() => feeling().tone),
        VStack({ spacing: 2 }, [
          HStack({ spacing: 4 }, [Text(name).font("headline"), Icon(() => feeling().symbol).font("caption").color(() => feeling().tone)]),
          Text(() => feeling().line).font("caption").color(cmux.theme.text.secondary).lineLimit(2)
        ]),
        Spacer()
      ])
    ]).help(() => feeling().chat ? "Click to open the chat" : name()).onTap(() => {
      const chat = feeling().chat;
      if (chat)
        openChat(chat);
    });
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
