// The packer's build of src/main.ts, so this folder loads before bun is installed. `cmux ext dev`
// rebuilds it on every save. Do not edit; edit src/main.ts.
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
    renderPane: () => renderPane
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
  function pane(render) {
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
  var renderPane = pane(() => {
    const spaces = workspaces();
    const list = () => spaces() ?? [];
    return VStack([
      Panel([
        HStack([Text("{{TITLE}}").font("title2").weight("semibold"), Spacer(), Badge(() => list().length, "secondary")]),
        VStack([
          ForEach({ items: list, key: (w) => w.id }, (w) => Row({
            title: () => w().name,
            subtitle: () => w().focused ? "Focused" : `Workspace ${w().index + 1}`,
            symbol: () => w().focused ? "rectangle.inset.filled" : "rectangle",
            selected: () => w().focused
          }))
        ]),
        () => {
          const error = spaces.error();
          if (error)
            return EmptyState({ title: "Can't read workspaces", message: error.message, symbol: "exclamationmark.triangle" });
          if (spaces.loading())
            return ProgressView();
          return list().length === 0 ? EmptyState({ title: "No workspaces", symbol: "rectangle" }) : null;
        }
      ])
    ]);
  });
  globalThis.__cmuxAppExports = { ...exports_main };
})();
