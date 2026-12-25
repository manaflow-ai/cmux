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
    renderSection: () => renderSection,
    renderSidebar: () => renderSidebar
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
  function section(render) {
    return render;
  }
  function sidebar(render) {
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
  var waiting = (c) => c.state === "input" || c.unread;
  function list() {
    const spaces = workspaces();
    const chatList = chats();
    const waitingBy = computed(() => {
      const counts = new Map;
      for (const c of chatList() ?? [])
        if (c.workspace && waiting(c))
          counts.set(c.workspace, (counts.get(c.workspace) ?? 0) + 1);
      return counts;
    });
    return VStack({ spacing: 0 }, [
      ForEach({ items: () => spaces() ?? [], key: (w) => w.id }, (w) => Row({
        title: () => w().name,
        symbol: () => w().focused ? "rectangle.inset.filled" : "rectangle",
        badge: () => waitingBy().get(w().id) || null,
        selected: () => w().focused
      }).onTap(() => cmux.workspace.focus({ workspace: w().id }))),
      () => spaces.error() ? EmptyState({ title: "Can't read workspaces", message: spaces.error().message, symbol: "exclamationmark.triangle" }) : null
    ]);
  }
  var renderSidebar = sidebar(list);
  var renderSection = section(list);
  globalThis.__cmuxAppExports = { ...exports_main };
})();
