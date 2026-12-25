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
    COLORS: () => COLORS,
    listColor: () => listColor,
    renderTodo: () => renderTodo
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
  function Caption(text, options = {}) {
    return TextIn("caption", text, options).color("secondary");
  }
  function checkbox(item) {
    const side = WIDGET_TYPE.body + 6;
    return () => item().done ? Circle().fill(item().tint ?? "accent").size(side) : Circle().stroke("tertiary").strokeWidth(1.5).size(side);
  }
  function RowList(items, options = {}) {
    const max = options.max ?? 4;
    return VStack({ spacing: options.spacing ?? SPACE.xs, alignment: "leading" }, [
      ForEach({ items: () => (items() ?? []).slice(0, max), key: (item) => item.id }, (item) => {
        const leading = item().check ? checkbox(item) : item().symbol ? Icon(() => item().symbol ?? "").size(WIDGET_TYPE.label).color(() => item().tint ?? "accent") : VStack([]).frame({ width: 3, minHeight: 28 }).background(() => item().tint ?? "accent").cornerRadius(1.5);
        const row = HStack({ spacing: SPACE.s }, [
          leading,
          VStack({ spacing: SPACE.hairline, alignment: "leading" }, [
            TextIn(item().check ? "body" : "label", () => item().title).strikethrough(() => item().done === true).color(() => item().done ? "secondary" : "primary").animation("smooth"),
            () => item().detail ? Caption(() => item().detail ?? "") : null
          ]),
          Spacer(),
          () => item().trailing ? Caption(() => item().trailing ?? "") : null
        ]);
        row.transition("slide");
        const { onTap, menu, help } = item();
        if (help)
          row.help(help);
        if (menu)
          row.contextMenu(menu);
        return onTap ? row.cursor("pointer").onTap(onTap) : row;
      })
    ]);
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
  var en_default = {
    clear: "Clear",
    completed: "{count} Completed",
    empty: "Nothing to do",
    more: "{count} more",
    "new.placeholder": "New item",
    problem: "Couldn't save: {message}",
    "row.check": "Mark as done",
    "row.delete": "Delete",
    "row.uncheck": "Mark as not done",
    "sample.1": "Buy milk",
    "sample.2": "Call the dentist",
    "sample.3": "Water the plants",
    "sample.4": "Book flights",
    title: "To Do"
  };
  var ja_default = {
    clear: "消去",
    completed: "完了 {count} 件",
    empty: "やることはありません",
    more: "ほか {count} 件",
    "new.placeholder": "新規項目",
    problem: "保存できませんでした: {message}",
    "row.check": "完了にする",
    "row.delete": "削除",
    "row.uncheck": "未完了に戻す",
    "sample.1": "牛乳を買う",
    "sample.2": "歯医者に電話",
    "sample.3": "植物に水やり",
    "sample.4": "航空券を予約",
    title: "やること"
  };
  var tables = { en: en_default, ja: ja_default };
  var MISSING = "\x00";
  function language() {
    let tag = "en";
    try {
      tag = String(cmux.app.locale || "en");
    } catch {}
    const base = tag.toLowerCase().split(/[-_]/)[0] ?? "en";
    return tables[base] ? base : "en";
  }
  var fill = (template, vars) => template.replace(/\{(\w+)\}/g, (whole, name) => (name in vars) ? String(vars[name]) : whole);
  function t(key, english, vars = {}) {
    let hosted = null;
    try {
      const v = cmux.t(key, MISSING);
      if (v !== MISSING)
        hosted = v;
    } catch {}
    return fill(hosted ?? tables[language()]?.[key] ?? english, vars);
  }
  var ITEM_PREFIX = "item:";
  var MAX_TEXT = 500;
  var TOMBSTONE_MS = 30 * 24 * 3600 * 1000;
  var itemKey = (id) => `${ITEM_PREFIX}${id}`;
  function isItem(value) {
    const v = value;
    return !!v && typeof v === "object" && typeof v.id === "string" && typeof v.text === "string" && typeof v.done === "boolean" && typeof v.created === "number" && typeof v.updated === "number";
  }
  function newer(a, b) {
    if (a.updated !== b.updated)
      return a.updated > b.updated ? a : b;
    return String(a.by ?? "") >= String(b.by ?? "") ? a : b;
  }
  function merge(a, b) {
    const out = new Map;
    for (const item of [...a, ...b]) {
      const have = out.get(item.id);
      out.set(item.id, have ? newer(have, item) : item);
    }
    return out;
  }
  var byCreated = (a, b) => a.created - b.created || a.id.localeCompare(b.id);
  function split(items) {
    const live = [...items].filter((i) => !i.deleted);
    const open = live.filter((i) => !i.done).sort(byCreated);
    const done = live.filter((i) => i.done).sort((a, b) => (b.doneAt ?? b.updated) - (a.doneAt ?? a.updated));
    const remaining = live.filter((i) => !i.done).length;
    return { open, done, remaining };
  }
  var ROWS = { small: 3, medium: 3, large: 7 };
  function normalizeSize(value) {
    return value === "medium" || value === "large" ? value : "small";
  }
  function cleanText(text) {
    const value = text.replace(/\s+/g, " ").trim();
    return value ? value.slice(0, MAX_TEXT) : null;
  }
  var [items, setItems] = signal(new Map);
  var [loaded, setLoaded] = signal(false);
  var [problem, setProblem] = signal(null);
  var device = "";
  var nextId = 0;
  var reading = null;
  var readAgain = false;
  var failed = new Set;
  var message = (error) => error instanceof Error ? error.message : String(error);
  function deviceId() {
    if (!device)
      device = Math.random().toString(36).slice(2, 10);
    return device;
  }
  function newId(now) {
    nextId += 1;
    return `${now.toString(36)}-${deviceId()}-${nextId}`;
  }
  async function readAll() {
    const keys = (await cmux.storage.keys()).filter((k) => k.startsWith(ITEM_PREFIX));
    const values = await Promise.all(keys.map((k) => cmux.storage.get(k)));
    const now = Date.now();
    const out = [];
    values.forEach((value, i) => {
      if (!isItem(value))
        return;
      if (value.deleted && now - value.updated > TOMBSTONE_MS) {
        cmux.storage.delete(keys[i]).catch(() => {});
        return;
      }
      out.push(value);
    });
    return out;
  }
  function reload() {
    if (reading) {
      readAgain = true;
      return reading;
    }
    reading = readAll().then((stored) => {
      const now = Date.now();
      const kept = new Map(stored.map((i) => [i.id, i]));
      const merged = merge(items().values(), stored);
      for (const [id, item] of merged)
        if (item.deleted && now - item.updated > TOMBSTONE_MS)
          merged.delete(id);
      setItems(merged);
      setLoaded(true);
      for (const item of merged.values()) {
        const was = kept.get(item.id);
        if (!was || was.updated !== item.updated || was.by !== item.by)
          save(item);
      }
      if (failed.size === 0)
        setProblem(null);
    }, (error) => {
      setLoaded(true);
      setProblem(message(error));
    }).finally(() => {
      reading = null;
      if (readAgain) {
        readAgain = false;
        reload();
      }
    });
    return reading;
  }
  var started = false;
  function start() {
    if (started)
      return;
    started = true;
    reload();
    try {
      cmux.events.on("app.storage.changed", () => void reload());
    } catch {}
  }
  var pending = new Map;
  var writing = new Set;
  function save(item) {
    pending.set(item.id, item);
    if (!writing.has(item.id))
      flush(item.id);
  }
  function flush(id) {
    const item = pending.get(id);
    if (!item)
      return;
    pending.delete(id);
    writing.add(id);
    cmux.storage.set(itemKey(id), item).then(() => {
      if (!pending.has(id))
        failed.delete(id);
      if (failed.size === 0)
        setProblem(null);
    }, (error) => {
      failed.add(id);
      setProblem(message(error));
    }).finally(() => {
      writing.delete(id);
      flush(id);
    });
  }
  function put(next) {
    setItems((all) => new Map(all).set(next.id, next));
    save(next);
  }
  function stamp(item, change) {
    return { ...item, ...change, updated: Math.max(Date.now(), item.updated + 1), by: deviceId() };
  }
  function add(text) {
    const now = Date.now();
    const item = { id: newId(now), text, done: false, created: now, updated: now, by: deviceId() };
    put(item);
    return item;
  }
  function toggle(id) {
    const item = items().get(id);
    if (!item || item.deleted)
      return;
    const done = !item.done;
    put(stamp(item, done ? { done, doneAt: Date.now() } : { done, doneAt: undefined }));
  }
  function remove(id) {
    const item = items().get(id);
    if (!item || item.deleted)
      return;
    put(stamp(item, { deleted: true }));
  }
  function clearCompleted() {
    for (const item of items().values())
      if (item.done && !item.deleted)
        remove(item.id);
  }
  var COLORS = {
    red: "#FF3B30",
    orange: "#FF9500",
    yellow: "#FFCC00",
    green: "#34C759",
    blue: "#007AFF",
    purple: "#AF52DE",
    brown: "#A2845E"
  };
  var stored = {
    items,
    loaded,
    problem,
    add: (text) => void add(text),
    toggle,
    remove,
    clearCompleted
  };
  function sample() {
    const at = 0;
    const entry = (id, text, done = false) => [id, { id, text, done, created: at + id.charCodeAt(0), updated: at, by: "" }];
    const items = new Map([entry("a", t("sample.1", "Buy milk")), entry("b", t("sample.2", "Call the dentist")), entry("c", t("sample.3", "Water the plants")), entry("d", t("sample.4", "Book flights"), true)]);
    const none = () => {};
    return { items: () => items, loaded: () => true, problem: () => null, add: none, toggle: none, remove: none, clearCompleted: none };
  }
  function setting(ctx, key) {
    const own = ctx.settings?.[key];
    if (typeof own === "string" && own.trim())
      return own.trim();
    const app = cmux.app.settings()[key];
    return typeof app === "string" ? app.trim() : "";
  }
  var listName = (ctx) => setting(ctx, "title") || t("title", "To Do");
  function listColor(ctx) {
    const value = setting(ctx, "color");
    if (/^#[0-9a-f]{6}$/i.test(value))
      return value.toUpperCase();
    return COLORS[value.toLowerCase()] ?? COLORS.blue;
  }
  function rows(source, list, tint, max) {
    const items = () => list().map((item) => {
      const label = item.done ? t("row.uncheck", "Mark as not done") : t("row.check", "Mark as done");
      return {
        id: item.id,
        title: item.text,
        done: item.done,
        check: true,
        tint,
        help: label,
        onTap: () => source.toggle(item.id),
        menu: () => [Button(label, () => source.toggle(item.id)), Button(t("row.delete", "Delete"), () => source.remove(item.id)).destructive()]
      };
    });
    return RowList(items, { max, spacing: 8 });
  }
  function newItemField(source, tint) {
    const [draft, setDraft] = signal("");
    const submit = (text) => {
      const value = cleanText(text);
      setDraft("");
      if (value)
        source.add(value);
    };
    return HStack({ spacing: 8 }, [
      Icon("action.add").size(WIDGET_TYPE.body + 6).color(tint),
      TextField(draft, { placeholder: t("new.placeholder", "New item"), onEdit: setDraft, onSubmit: submit }).font(WIDGET_TYPE.body)
    ]);
  }
  function header(ctx, size, tint, remaining) {
    const count = Text(remaining).font(size === "small" ? 28 : WIDGET_TYPE.bigNumber).weight("semibold").lineLimit(1).contentTransition("numericText");
    const name = Text(() => listName(ctx)).font(size === "small" ? WIDGET_TYPE.label : WIDGET_TYPE.title).weight("semibold").color(tint).lineLimit(1);
    return VStack({ alignment: "leading", spacing: 0 }, [count, name]);
  }
  var more = (count) => Text(() => t("more", "{count} more", { count: count() })).font(WIDGET_TYPE.caption).color("secondary");
  function renderTodo(context = {}) {
    const source = context.preview ? sample() : stored;
    if (!context.preview)
      start();
    const size = normalizeSize(context.size);
    const place = context.place === "sidebar" ? "sidebar" : "newtab";
    const tint = listColor(context);
    const lists = computed(() => split(source.items().values()));
    const [showDone, setShowDone] = signal(false);
    const doneRows = computed(() => size === "large" && showDone() ? Math.min(2, lists().done.length) : 0);
    const openRows = () => {
      const rows = ROWS[size] - doneRows();
      return size === "large" && lists().open.length > rows ? rows - 1 : rows;
    };
    const open = computed(() => lists().open.slice(0, openRows()));
    const hidden = computed(() => Math.max(0, lists().open.length - openRows()));
    const remaining = () => lists().remaining;
    const empty = () => source.loaded() && lists().open.length === 0;
    const problem = () => source.problem() ? Text(() => t("problem", "Couldn't save: {message}", { message: source.problem() ?? "" })).font(WIDGET_TYPE.footnote).color(cmux.theme.warning).lineLimit(2) : null;
    const nothing = () => empty() ? Text(t("empty", "Nothing to do")).font(WIDGET_TYPE.body).color("secondary") : null;
    if (size === "small") {
      return WidgetFrame([
        header(context, size, tint, remaining),
        rows(source, open, tint, ROWS.small),
        () => hidden() > 0 ? more(hidden) : null,
        nothing,
        () => empty() ? newItemField(source, tint) : null,
        problem
      ], { place, spacing: 6 });
    }
    if (size === "medium") {
      return HStack({ spacing: 14, alignment: "top" }, [
        VStack({ alignment: "leading", spacing: 4 }, [header(context, size, tint, remaining), () => hidden() > 0 ? more(hidden) : null]).frame({ width: 104, maxHeight: "infinity" }),
        VStack({ alignment: "leading", spacing: 8 }, [nothing, rows(source, open, tint, ROWS.medium), newItemField(source, tint), problem]).frame({ maxWidth: "infinity", maxHeight: "infinity" })
      ]).padding(WIDGET_INSET[place]).frame({ maxWidth: "infinity", maxHeight: "infinity" });
    }
    const done = computed(() => lists().done);
    const shownDone = computed(() => done().slice(0, doneRows()));
    return WidgetFrame([
      header(context, size, tint, remaining),
      VStack({ alignment: "leading", spacing: 8 }, [nothing, rows(source, open, tint, ROWS.large), () => hidden() > 0 ? more(hidden) : null, newItemField(source, tint)]),
      () => done().length > 0 ? VStack({ alignment: "leading", spacing: 8 }, [
        HStack({ spacing: 6 }, [
          Icon(() => showDone() ? "disclosure.expanded" : "disclosure.collapsed").size(WIDGET_TYPE.caption).color("secondary"),
          Text(() => t("completed", "{count} Completed", { count: done().length })).font(WIDGET_TYPE.caption).color("secondary"),
          Spacer(),
          () => showDone() ? Button(t("clear", "Clear"), () => {
            source.clearCompleted();
            setShowDone(false);
          }).font(WIDGET_TYPE.caption) : null
        ]).cursor("pointer").onTap(() => setShowDone((v) => !v)),
        rows(source, shownDone, tint, 2)
      ]) : null,
      problem
    ], { place, spacing: 10 });
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
