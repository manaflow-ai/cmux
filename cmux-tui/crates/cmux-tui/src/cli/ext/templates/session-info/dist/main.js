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
    renderSessionInfo: () => renderSessionInfo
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
  var folderName = (path) => path.split("/").filter(Boolean).pop() ?? path;
  var renderSessionInfo = section((context) => {
    const session = context;
    return VStack([
      Row({
        title: session.cwd ? folderName(session.cwd) : "No folder",
        subtitle: session.cwd ?? "This chat has no folder",
        symbol: "folder"
      }),
      Row({
        title: session.branch ?? "No branch",
        subtitle: "Branch",
        symbol: "arrow.triangle.branch",
        tint: session.branch ? null : cmux.theme.text.tertiary
      }),
      Row({ title: session.harness ?? "Agent", subtitle: "Agent", symbol: "sparkles" })
    ]);
  });
  globalThis.__cmuxAppExports = { ...exports_main };
})();
