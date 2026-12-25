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
    SIZES: () => SIZES,
    change: () => change,
    parse: () => parse,
    renderTodo: () => renderTodo,
    sizeOf: () => sizeOf,
    visible: () => visible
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
  var SIZES = ["small", "medium", "large"];
  var KEY = "items";
  var SHOWN = { small: 3, medium: 4, large: 10 };
  var MAX_TEXT = 200;
  function sizeOf(setting) {
    return SIZES.includes(setting) ? setting : "medium";
  }
  function visible(items, size) {
    const open = items.filter((i) => !i.done);
    const done = items.filter((i) => i.done);
    const shown = open.slice(0, SHOWN[size]);
    const room = size === "large" ? Math.max(0, SHOWN.large - shown.length) : 0;
    return { open: shown, done: done.slice(0, room), left: open.length, more: open.length - shown.length };
  }
  function parse(saved) {
    if (!Array.isArray(saved))
      return [];
    return saved.filter((i) => !!i && typeof i.id === "string" && typeof i.text === "string").map((i) => ({ id: i.id, text: i.text.slice(0, MAX_TEXT), done: i.done === true }));
  }
  var [items, setItems] = signal(null);
  var [problem, setProblem] = signal(null);
  var [editing, setEditing] = signal(null);
  var loading = false;
  var nextId = 0;
  function newId() {
    nextId += 1;
    return `${Date.now().toString(36)}-${nextId}`;
  }
  function ensure() {
    if (items() !== null || loading)
      return;
    loading = true;
    cmux.storage.get(KEY).then((saved) => {
      loading = false;
      if (items() === null)
        setItems(parse(saved));
    }, (error) => {
      loading = false;
      if (items() === null)
        setItems([]);
      setProblem(error instanceof Error ? error.message : String(error));
    });
  }
  function change(edit) {
    const next = edit(items() ?? []);
    setItems(next);
    const saved = next.length ? cmux.storage.set(KEY, next) : cmux.storage.delete(KEY);
    saved.then(() => setProblem(null), (error) => setProblem(error instanceof Error ? error.message : String(error)));
  }
  var add = (text) => {
    const value = text.trim().slice(0, MAX_TEXT);
    if (value)
      change((list) => [...list, { id: newId(), text: value, done: false }]);
  };
  var toggle = (id) => change((list) => list.map((i) => i.id === id ? { ...i, done: !i.done } : i));
  var remove = (id) => change((list) => list.filter((i) => i.id !== id));
  var toTop = (id) => change((list) => {
    const hit = list.find((i) => i.id === id);
    return hit ? [hit, ...list.filter((i) => i.id !== id)] : list;
  });
  var rename = (id, text) => {
    const value = text.trim().slice(0, MAX_TEXT);
    setEditing(null);
    if (value)
      change((list) => list.map((i) => i.id === id ? { ...i, text: value } : i));
  };
  var clearDone = () => change((list) => list.filter((i) => !i.done));
  function sizeMenu(current) {
    const pick = (size, title) => Button(current() === size ? `✓ ${title}` : title, () => void cmux.app.settings.set({ size }).catch(() => {
      return;
    }));
    return Menu("Size", [pick("small", "Small"), pick("medium", "Medium"), pick("large", "Large")]);
  }
  var secondary = cmux.theme.text.secondary;
  function line(item, compact) {
    return HStack({ spacing: 8 }, [
      Icon(() => item().done ? "checkmark.circle.fill" : "circle").font(() => compact() ? "caption" : "body").color(() => item().done ? cmux.theme.accent : cmux.theme.text.tertiary).onTap(() => toggle(item().id)).help(() => item().done ? "Untick" : "Tick"),
      () => editing() === item().id ? TextField(item().text, { placeholder: "To-do", autofocus: true, onSubmit: (text) => rename(item().id, text), onCancel: () => setEditing(null) }) : Text(() => item().text).font(() => compact() ? "caption" : "subheadline").lineLimit(1).color(() => item().done ? secondary : cmux.theme.text.primary),
      Spacer()
    ]).opacity(() => item().done ? 0.6 : 1).contextMenu([
      Button("Edit", () => setEditing(item().id)),
      Button("Move to top", () => toTop(item().id)),
      Button("Remove", () => remove(item().id)).destructive()
    ]);
  }
  function renderTodo() {
    ensure();
    const size = computed(() => sizeOf(cmux.app.settings().size));
    const shown = computed(() => visible(items() ?? [], size()));
    const [draft, setDraft] = signal("");
    const submit = (text) => {
      setDraft("");
      add(text);
    };
    return Panel({ style: "card", spacing: 8 }, [
      HStack({ spacing: 6 }, [
        Icon("checklist").color(cmux.theme.accent),
        Text("To-do").font("headline").color(cmux.theme.accent),
        Spacer(),
        Text(() => String(shown().left)).font(() => size() === "small" ? "title" : "title3").weight("semibold")
      ]),
      ForEach({ items: () => shown().open, key: (i) => i.id }, (i) => line(i, () => size() === "small")),
      () => items() !== null && shown().left === 0 && shown().done.length === 0 ? Text("Nothing to do").font("subheadline").color(secondary) : null,
      () => shown().more > 0 ? Text(() => `${shown().more} more`).font("caption").color(secondary) : null,
      () => size() === "small" ? null : TextField(draft, { placeholder: "New to-do", onEdit: setDraft, onSubmit: submit }),
      () => shown().done.length ? VStack({ spacing: 6 }, [
        HStack({ spacing: 6 }, [Text("Done").font("caption").weight("semibold").color(secondary), Spacer(), Button("Clear", clearDone)]),
        ForEach({ items: () => shown().done, key: (i) => i.id }, (i) => line(i, () => false))
      ]) : null,
      () => problem() ? Text(() => `Couldn't save: ${problem()}`).font("caption").color(cmux.theme.warning) : null
    ]).contextMenu(() => [sizeMenu(size), ...(items() ?? []).some((i) => i.done) ? [Button("Clear ticked", clearDone)] : []]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
