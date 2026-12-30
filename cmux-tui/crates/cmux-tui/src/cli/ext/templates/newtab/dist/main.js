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
  var start = (what) => () => cmux.toast({ title: what, message: "Make this row do it in src/main.ts.", tone: "success" });
  var renderNewTab = newTab(({ cwd }) => {
    const folder = cwd ? cwd.split("/").filter(Boolean).pop() : undefined;
    return VStack({ spacing: 12 }, [
      Panel([
        Text("{{TITLE}}").font("largeTitle").weight("semibold"),
        Text(folder ? `Starting in ${folder}` : "A new tab").font("callout").color("secondary")
      ]),
      Panel({ title: "Start" }, [
        VStack([
          Row({ title: "New agent chat", subtitle: "Ask Claude or Codex about this folder", symbol: "sparkles" }).onTap(start("New agent chat")),
          Row({ title: "New terminal", subtitle: cwd ?? "Your home folder", symbol: "terminal" }).onTap(start("New terminal")),
          Row({ title: "Open a file", subtitle: "Markdown, code or a picture", symbol: "doc.text" }).onTap(start("Open a file"))
        ])
      ])
    ]);
  });
  globalThis.__cmuxAppExports = { ...exports_main };
})();
