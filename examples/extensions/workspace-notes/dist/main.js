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
    change: () => change,
    renderNotes: () => renderNotes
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
  function workspaces() {
    return fromWatch(cmux.watch("workspace.list"));
  }
  var key = (workspace) => `notes:${workspace}`;
  var [lists, setLists] = signal({});
  var [problem, setProblem] = signal(null);
  var loading = new Set;
  var nextId = 0;
  function newId() {
    nextId += 1;
    return `${Date.now().toString(36)}-${nextId}`;
  }
  function ensure(workspace) {
    if (workspace in lists() || loading.has(workspace))
      return;
    loading.add(workspace);
    cmux.storage.get(key(workspace)).then((saved) => {
      loading.delete(workspace);
      if (!(workspace in lists()))
        setLists((all) => ({ ...all, [workspace]: Array.isArray(saved) ? saved : [] }));
    }, (error) => {
      loading.delete(workspace);
      setProblem(error instanceof Error ? error.message : String(error));
    });
  }
  function change(workspace, edit) {
    const next = edit(lists()[workspace] ?? []);
    setLists((all) => ({ ...all, [workspace]: next }));
    const saved = next.length ? cmux.storage.set(key(workspace), next) : cmux.storage.delete(key(workspace));
    saved.then(() => setProblem(null), (error) => setProblem(error instanceof Error ? error.message : String(error)));
  }
  function renderNotes() {
    const spaces = workspaces();
    const current = computed(() => (spaces() ?? []).find((w) => w.focused));
    const notes = computed(() => {
      const w = current();
      if (!w)
        return [];
      ensure(w.id);
      return lists()[w.id] ?? [];
    });
    const [draft, setDraft] = signal("");
    const add = (text) => {
      const w = current();
      const value = text.trim();
      if (!w || !value)
        return;
      setDraft("");
      change(w.id, (list) => [...list, { id: newId(), text: value, done: false }]);
    };
    const toggle = (note) => {
      const w = current();
      if (w)
        change(w.id, (list) => list.map((n) => n.id === note.id ? { ...n, done: !n.done } : n));
    };
    const remove = (note) => {
      const w = current();
      if (w)
        change(w.id, (list) => list.filter((n) => n.id !== note.id));
    };
    const clearDone = () => {
      const w = current();
      if (w)
        change(w.id, (list) => list.filter((n) => !n.done));
    };
    return VStack({ spacing: 2 }, [
      () => current() ? Text(() => `For ${current().name}`).font("caption").color(cmux.theme.text.secondary).lineLimit(1) : null,
      ForEach({ items: notes, key: (n) => n.id }, (n) => Row({
        title: () => n().text,
        symbol: () => n().done ? "checkmark.circle.fill" : "circle",
        tint: () => n().done ? cmux.theme.success : cmux.theme.text.secondary
      }).opacity(() => n().done ? 0.6 : 1).onTap(() => toggle(n())).contextMenu([Button("Remove", () => remove(n())), Button("Clear ticked notes", clearDone)])),
      () => current() ? TextField(draft, { placeholder: "Add a note for this workspace", onEdit: setDraft, onSubmit: add }) : null,
      () => spaces.error() ? EmptyState({ title: "Can't read workspaces", message: spaces.error().message, symbol: "exclamationmark.triangle" }) : null,
      () => problem() ? Text(() => `Couldn't save: ${problem()}`).font("caption").color(cmux.theme.warning) : null
    ]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
