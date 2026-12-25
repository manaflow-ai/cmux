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
    design: () => design2,
    renderDesign: () => renderDesign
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
  var DESIGN_FORMAT = "cmux.design/1";
  var COLOR_ROLES = ["primary", "secondary", "tertiary", "accent", "success", "warning", "danger", "separator"];
  var WEIGHTS = ["regular", "medium", "semibold", "bold"];
  var MAX_ROLES = 12;
  function system(name, type, space, colors, limits) {
    return {
      name,
      type,
      space,
      colors,
      limits,
      text(role, text, options = {}) {
        const style = type[role];
        if (!style)
          throw new Error(`cmux design: no type role ${JSON.stringify(role)} in ${name}; use one of ${Object.keys(type).join(", ")}, or add it under "type" in cmux-design.json`);
        const view = Text(text).font(style.size).weight(style.weight).lineLimit(options.lines ?? 1);
        return style.monospaced ? view.monospaced() : view;
      },
      color(color) {
        const role = colors[color];
        if (!role)
          throw new Error(`cmux design: no color ${JSON.stringify(color)} in ${name}; use one of ${Object.keys(colors).join(", ")}, or name it under "colors" in cmux-design.json`);
        return role;
      }
    };
  }
  function cmuxSystem() {
    return system("cmux", Object.fromEntries(Object.entries(TYPE_ROLES).map(([role, { size, weight }]) => [role, { size, weight }])), Object.values(SPACE), Object.fromEntries(COLOR_ROLES.map((role) => [role, role])), { typeRoles: 4, accents: 2 });
  }
  var cmuxDesign = /* @__PURE__ */ cmuxSystem();
  var isNumber = (n) => typeof n === "number" && Number.isFinite(n);
  function fail(message) {
    throw new Error(`cmux-design.json: ${message}`);
  }
  function defineDesign(spec) {
    if (!spec || typeof spec !== "object" || Array.isArray(spec))
      fail("the file is not a JSON object");
    if (spec.design !== DESIGN_FORMAT)
      fail(`"design" must be "${DESIGN_FORMAT}"`);
    if (spec.name !== undefined && typeof spec.name !== "string")
      fail(`"name" must be a string`);
    const type = { ...cmuxDesign.type };
    if (spec.type !== undefined) {
      if (!spec.type || typeof spec.type !== "object" || Array.isArray(spec.type))
        fail(`"type" must be an object of roles`);
      for (const [role, entry] of Object.entries(spec.type)) {
        const size = entry?.size;
        if (!isNumber(size) || size < 9 || size > 64)
          fail(`type.${role}.size must be a number of points, 9 to 64`);
        const weight = entry.weight ?? "regular";
        if (!WEIGHTS.includes(weight))
          fail(`type.${role}.weight must be one of ${WEIGHTS.join(", ")}`);
        if (entry.monospaced !== undefined && typeof entry.monospaced !== "boolean")
          fail(`type.${role}.monospaced must be true or false`);
        const style = entry.monospaced ? { size, weight, monospaced: true } : { size, weight };
        Object.defineProperty(type, role, { value: style, enumerable: true, writable: true, configurable: true });
      }
      const count = Object.keys(type).length;
      if (count > MAX_ROLES)
        fail(`${count} type roles in all; a system has ${MAX_ROLES} at most`);
    }
    let space = cmuxDesign.space;
    if (spec.space !== undefined) {
      if (!Array.isArray(spec.space))
        fail(`"space" must be a list of points`);
      if (!spec.space.every((n) => isNumber(n) && n >= 0 && n <= 64))
        fail("space steps must be numbers of points, 0 to 64");
      const ascending = spec.space.every((n, i) => i === 0 || spec.space[i - 1] < n);
      if (spec.space[0] !== 0 || !ascending || spec.space.length < 2 || spec.space.length > 16)
        fail(`"space" must start at 0 and go up, 2 to 16 steps`);
      space = [...spec.space];
    }
    const colors = { ...cmuxDesign.colors };
    if (spec.colors !== undefined) {
      if (!spec.colors || typeof spec.colors !== "object" || Array.isArray(spec.colors))
        fail(`"colors" must be an object of names`);
      for (const [name, role] of Object.entries(spec.colors)) {
        if (!COLOR_ROLES.includes(role))
          fail(`colors.${name} must name a cmux color role: ${COLOR_ROLES.join(", ")}`);
        colors[name] = role;
      }
    }
    const limits = { ...cmuxDesign.limits };
    if (spec.limits !== undefined) {
      const limit = (key, min, max) => {
        const n = spec.limits?.[key];
        if (n === undefined)
          return;
        if (!Number.isInteger(n) || n < min || n > max)
          fail(`limits.${key} must be ${min} to ${max}`);
        limits[key] = n;
      };
      limit("typeRoles", 1, 8);
      limit("accents", 1, 4);
    }
    return system(spec.name ?? cmuxDesign.name, type, space, colors, limits);
  }
  function step(system, points) {
    let best = system.space[0] ?? 0;
    for (const s of system.space)
      if (Math.abs(s - points) <= Math.abs(best - points))
        best = s;
    return best;
  }
  var SPECIMEN = "The quick brown fox";
  function typeMark(role, style) {
    const base = cmuxDesign.type[role];
    if (!base)
      return "adds";
    return base.size === style.size && base.weight === style.weight && !!base.monospaced === !!style.monospaced ? null : "overrides";
  }
  function section(system, title, note, rows) {
    return VStack({ spacing: step(system, 8), alignment: "leading" }, [
      VStack({ spacing: step(system, 2), alignment: "leading" }, [system.text("title", title), system.text("caption", note, { lines: 2 }).color("secondary")]),
      VStack({ spacing: step(system, 12), alignment: "leading" }, rows)
    ]);
  }
  function typeRows(system) {
    return Object.entries(system.type).map(([role, style]) => {
      const mark = typeMark(role, style);
      const facts = `${style.size} pt ${style.weight}${style.monospaced ? ", monospaced" : ""}`;
      return VStack({ spacing: step(system, 2), alignment: "leading" }, [
        HStack({ spacing: step(system, 8) }, [system.text(role, SPECIMEN), system.text(role, "72°"), Spacer()]),
        HStack({ spacing: step(system, 8) }, [
          system.text("label", role),
          system.text("caption", facts).color("secondary"),
          mark ? Badge(mark, mark === "adds" ? "success" : "accent") : null,
          Spacer()
        ])
      ]);
    });
  }
  function spaceRows(system) {
    return system.space.map((points) => HStack({ spacing: step(system, 8) }, [
      system.text("caption", `${points}`).monospaced().frame({ width: 28, alignment: "trailing" }),
      VStack([]).frame({ width: Math.max(points * 4, 1), height: 8 }).background("accent").cornerRadius(2),
      Spacer()
    ]));
  }
  function colorRows(system) {
    return Object.entries(system.colors).map(([name, role]) => HStack({ spacing: step(system, 8) }, [
      VStack([]).frame({ width: 20, height: 20 }).background(role).cornerRadius(5).borderColor("separator").borderWidth(1),
      system.text("label", name),
      name === role ? null : system.text("caption", `→ ${role}`).color("secondary"),
      name === role ? null : Badge("alias", "accent"),
      Spacer()
    ]));
  }
  function componentRows(system) {
    const [on, setOn] = signal(true);
    const rows = [
      { title: "Design review", detail: "Today, 2:00", trailing: "30 min", tint: "accent" },
      { title: "Ship the tokens", detail: "Due Friday", trailing: "3 left", tint: "success" },
      { title: "Read the RFD", detail: "Optional", trailing: "12 min", tint: "warning" }
    ];
    const example = (label, view) => VStack({ spacing: step(system, 4), alignment: "leading" }, [system.text("caption", label).color("tertiary"), view]);
    return [
      example("Stat: BigNumber and Caption", VStack({ spacing: step(system, 2), alignment: "leading" }, [
        system.text("numeral", "72°").contentTransition("numericText"),
        system.text("caption", "Lisbon, clear").color("secondary")
      ])),
      example("RowList of 3", VStack({ spacing: step(system, 6), alignment: "leading" }, rows.map((row) => HStack({ spacing: step(system, 8) }, [
        VStack([]).frame({ width: 3, minHeight: 28 }).background(row.tint).cornerRadius(1.5),
        VStack({ spacing: step(system, 2), alignment: "leading" }, [
          system.text("label", row.title),
          system.text("caption", row.detail).color("secondary")
        ]),
        Spacer(),
        system.text("caption", row.trailing).color("secondary")
      ])))),
      example("Gauge", VStack({ spacing: step(system, 2), alignment: "leading" }, [ProgressView(0.62), system.text("caption", "62% charged").color("secondary")])),
      example("WidgetEmpty", VStack({ spacing: step(system, 4), alignment: "leading" }, [
        Icon("checkmark.circle").size(18).color("secondary"),
        system.text("label", "Nothing due"),
        system.text("caption", "Add a task to see it here").color("secondary")
      ])),
      example("Badge, Button and Toggle", HStack({ spacing: step(system, 12) }, [Badge("3 new", "accent"), Button("Open"), Toggle(on, { label: "Notify", onChange: setOn }), Spacer()]))
    ];
  }
  function DesignSystemView(system = cmuxDesign) {
    const own = system === cmuxDesign;
    const added = Object.entries(system.type).filter(([role, style]) => typeMark(role, style) === "adds").length;
    const changed = Object.entries(system.type).filter(([role, style]) => typeMark(role, style) === "overrides").length;
    const scaleNote = system.space.join(" ") === cmuxDesign.space.join(" ") ? "cmux's scale, in points" : "Replaces cmux's scale, in points";
    return VStack({ spacing: step(system, 24), alignment: "leading" }, [
      VStack({ spacing: step(system, 4), alignment: "leading" }, [
        system.text("heading", system.name),
        system.text("caption", own ? "cmux's own design system" : "Built on cmux").color("secondary")
      ]),
      section(system, "Type", own ? "Each role, at its size and weight" : `${changed} overridden, ${added} added; the rest are cmux's`, typeRows(system)),
      Divider(),
      section(system, "Spacing", scaleNote, spaceRows(system)),
      Divider(),
      section(system, "Color", "Each name and the cmux role it draws as, so light, dark and contrast hold", colorRows(system)),
      Divider(),
      section(system, "Components", "The widget helpers, drawn with this system", componentRows(system)),
      Divider(),
      section(system, "Limits", "What one view may use before the design check warns", [
        HStack({ spacing: step(system, 8) }, [system.text("label", "Type roles"), Spacer(), system.text("body", `${system.limits.typeRoles}`)]),
        HStack({ spacing: step(system, 8) }, [system.text("label", "Accent colors"), Spacer(), system.text("body", `${system.limits.accents}`)])
      ])
    ]).padding(step(system, 16)).frame({ maxWidth: "infinity", alignment: "leading" });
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
  function pane(render) {
    return render;
  }
  var cmux_design_default = {
    design: "cmux.design/1",
    name: "Leo's widgets",
    type: {
      numeral: { size: 40, weight: "bold" },
      heading: { size: 22, weight: "bold" },
      code: { size: 12, weight: "regular", monospaced: true }
    },
    space: [0, 4, 8, 12, 16, 24, 32],
    colors: { brand: "accent", muted: "secondary" },
    limits: { typeRoles: 5, accents: 2 }
  };
  var design2 = defineDesign(cmux_design_default);
  var [shown, setShown] = signal("yours");
  var renderDesign = pane(() => VStack({ spacing: 0, alignment: "leading" }, [
    HStack({ spacing: 8 }, [
      Button("cmux", () => setShown("cmux")).disabled(() => shown() === "cmux"),
      Button("Yours", () => setShown("yours")).disabled(() => shown() === "yours"),
      Spacer()
    ]).padding(16),
    () => DesignSystemView(shown() === "cmux" ? cmuxDesign : design2)
  ]));
  globalThis.__cmuxAppExports = { ...exports_main };
})();
