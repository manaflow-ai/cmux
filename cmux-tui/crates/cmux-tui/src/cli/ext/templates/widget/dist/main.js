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
    renderWidget: () => renderWidget
  });
  var TYPE_ROLES = {
    numeral: { size: 34, weight: "semibold" },
    heading: { size: 20, weight: "semibold" },
    title: { size: 15, weight: "semibold" },
    label: { size: 13, weight: "semibold" },
    body: { size: 13, weight: "regular" },
    caption: { size: 12, weight: "regular" },
    footnote: { size: 11, weight: "regular" }
  };
  var WIDGET_TYPE = {
    bigNumber: TYPE_ROLES.numeral.size,
    title: TYPE_ROLES.title.size,
    label: TYPE_ROLES.label.size,
    body: TYPE_ROLES.body.size,
    caption: TYPE_ROLES.caption.size,
    footnote: TYPE_ROLES.footnote.size
  };
  var SPACE = { none: 0, hairline: 2, xxs: 4, xs: 6, s: 8, m: 12, l: 16, xl: 20, xxl: 24, xxxl: 32, huge: 48 };
  function widget(render) {
    return render;
  }
  function bySize(context, views) {
    if (context.size === "large")
      return (views.large ?? views.medium ?? views.small)();
    if (context.size === "medium")
      return (views.medium ?? views.small)();
    return views.small();
  }
  function TextIn(role, text, options = {}) {
    const { size, weight } = TYPE_ROLES[role];
    return Text(text).font(size).weight(weight).lineLimit(options.lines ?? 1);
  }
  var WIDGET_INSET = { newtab: 16, sidebar: 12 };
  function WidgetFrame(children, options = {}) {
    const inset = options.place === "sidebar" ? WIDGET_INSET.sidebar : WIDGET_INSET.newtab;
    const frame = VStack({ spacing: options.spacing ?? SPACE.xxs, alignment: "leading" }, children).padding(inset).frame({ maxWidth: "infinity", maxHeight: "infinity" });
    return options.background ? frame.background(options.background) : frame;
  }
  function WidgetTitle(text, options = {}) {
    const tint = options.tint ?? "accent";
    const label = TextIn("label", text).color(tint);
    if (!options.symbol)
      return label;
    return HStack({ spacing: SPACE.xxs }, [Icon(options.symbol).size(WIDGET_TYPE.label).color(tint), label]);
  }
  function BigNumber(text, options = {}) {
    const role = TextIn(options.role ?? "numeral", text);
    const view = (options.size === undefined ? role : role.font(options.size)).contentTransition("numericText");
    return options.tint ? view.color(options.tint) : view;
  }
  function Caption(text, options = {}) {
    return TextIn("caption", text, options).color("secondary");
  }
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
  var two = (n) => String(n).padStart(2, "0");
  var time = (ms) => {
    const at = new Date(ms);
    return `${at.getHours()}:${two(at.getMinutes())}`;
  };
  var DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
  var renderWidget = widget((ctx) => WidgetFrame([
    WidgetTitle("Hello from {{TITLE}}", { symbol: "clock" }),
    Spacer(),
    BigNumber(() => time(ctx.now())),
    bySize(ctx, {
      small: () => Caption(() => DAYS[new Date(ctx.now()).getDay()] ?? ""),
      medium: () => Caption(() => `${DAYS[new Date(ctx.now()).getDay()] ?? ""}, ${ctx.place === "sidebar" ? "in the sidebar" : "on the New Tab page"}`)
    })
  ], { place: ctx.place }));
  globalThis.__cmuxAppExports = { ...exports_main };
})();
