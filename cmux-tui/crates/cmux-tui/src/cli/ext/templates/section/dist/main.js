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
    renderSection: () => renderSection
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
  var [tasks, setTasks] = signal([
    { id: 1, title: "Review pull requests", note: "3 waiting on you", done: true },
    { id: 2, title: "Answer the design thread", note: "Since this morning", done: false },
    { id: 3, title: "Write the release notes", note: "Due Friday", done: false }
  ]);
  var done = computed(() => tasks().filter((t) => t.done).length);
  var left = computed(() => tasks().length - done());
  var flip = (id) => setTasks((list) => list.map((t) => t.id === id ? { ...t, done: !t.done } : t));
  var renderSection = section(() => VStack([
    Panel({ title: "{{TITLE}}" }, [
      HStack([
        VStack({ alignment: "leading" }, [
          Text(() => left() === 0 ? "All done" : `${left()} left today`).font("headline"),
          Text(() => `${done()} of ${tasks().length} done`).font("caption").color("secondary")
        ]),
        Spacer(),
        Menu("More", [
          Button("Clear done", () => setTasks((list) => list.filter((t) => !t.done))),
          Divider(),
          Button("Say hi", () => cmux.toast({ title: "Hi from {{TITLE}}", tone: "success" }))
        ])
      ]),
      ProgressView(() => done() / Math.max(1, tasks().length)),
      VStack([
        ForEach({ items: tasks, key: (t) => t.id }, (t) => Row({
          title: () => t().title,
          subtitle: () => t().note,
          symbol: () => t().done ? "checkmark.circle.fill" : "circle",
          tint: () => t().done ? cmux.theme.success : cmux.theme.text.tertiary
        }).onTap(() => flip(t().id))),
        () => tasks().length === 0 ? EmptyState({ title: "Nothing left", symbol: "checkmark.circle" }) : null
      ])
    ])
  ]));
  globalThis.__cmuxAppExports = { ...exports_main };
})();
