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
    renderProjects: () => renderProjects
  });
  var WIDGET_INSET = { newtab: 16, sidebar: 12 };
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
  var COUNT = { small: 4, medium: 8, large: 8 };
  var READ = { limit: 16 };
  var TILE_COLORS = ["#ff3b30", "#ff9500", "#34c759", "#00c7be", "#30b0c7", "#007aff", "#5856d6", "#af52de", "#ff2d55", "#a2845e"];
  function hash(text) {
    let h = 2166136261;
    for (let i = 0;i < text.length; i++) {
      h ^= text.charCodeAt(i);
      h = Math.imul(h, 16777619) >>> 0;
    }
    return h;
  }
  function colorOf(key) {
    return TILE_COLORS[hash(key) % TILE_COLORS.length];
  }
  function displayName(p) {
    const rename = p.overlay?.rename?.trim();
    return rename || p.name || p.path.split("/").filter(Boolean).pop() || p.path;
  }
  function symbolOf(project) {
    const value = `${displayName(project)} ${project.name} ${project.path}`.toLocaleLowerCase();
    const has = (words) => words.some((word) => new RegExp(`(?:^|[\\/._\\s-])${word}(?:$|[\\/._\\s-])`, "u").test(value));
    if (has(["web", "website", "site", "frontend", "landing"]))
      return "globe";
    if (has(["api", "backend", "server", "service", "daemon", "worker", "gateway"]))
      return "server.rack";
    if (has(["ios", "iphone", "ipad", "mobile", "android", "app"]))
      return "iphone";
    if (has(["note", "notes", "docs", "doc", "documentation", "blog", "journal", "readme"]))
      return "doc.text";
    if (has(["dotfile", "dotfiles", "config", "settings", "design", "theme", "system"]))
      return "gearshape";
    return "folder";
  }
  var lastUsed = (p) => Number(p.last_used_ms) || 0;
  function recent(projects, count) {
    return projects.filter((p) => p.state !== "missing" && !p.overlay?.hidden).slice().sort((a, b) => {
      const pa = a.overlay?.pinned ? 1 : 0;
      const pb = b.overlay?.pinned ? 1 : 0;
      if (pa !== pb)
        return pb - pa;
      if (pa && pb) {
        const oa = a.overlay?.order ?? Number.MAX_SAFE_INTEGER;
        const ob = b.overlay?.order ?? Number.MAX_SAFE_INTEGER;
        if (oa !== ob)
          return oa - ob;
      }
      return lastUsed(b) - lastUsed(a) || displayName(a).localeCompare(displayName(b));
    }).slice(0, count);
  }
  function shortPath(path) {
    const home = /^(\/Users\/[^/]+|\/home\/[^/]+|\/root)(?=\/|$)/.exec(path);
    return home ? `~${path.slice(home[0].length)}` : path;
  }
  function age(lastUsedMs, now) {
    const minutes = Math.floor(Math.max(0, now - lastUsedMs) / 60000);
    if (minutes < 1)
      return "now";
    if (minutes < 60)
      return `${minutes}m`;
    const hours = Math.floor(minutes / 60);
    if (hours < 24)
      return `${hours}h`;
    const days = Math.floor(hours / 24);
    if (days < 7)
      return `${days}d`;
    return `${Math.floor(days / 7)}w`;
  }
  function machineColor(id, name) {
    return colorOf(`machine:${id || name}`);
  }
  var MINUTE = 60000;
  var p = (name, path, minutesAgo, now, overlay = {}) => ({
    path,
    name,
    last_used_ms: String(now - minutesAgo * MINUTE),
    overlay,
    state: "present"
  });
  var SAMPLE_MACHINE = { id: "machine_sample", name: "MacBook Pro" };
  function SAMPLE_PROJECTS(now) {
    return [
      p("cmux", "/Users/me/code/cmux", 2, now, { pinned: true, order: 0 }),
      p("website", "/Users/me/code/website", 25, now),
      p("api", "/Users/me/code/api", 3 * 60, now),
      p("dotfiles", "/Users/me/dotfiles", 26 * 60, now),
      p("notes", "/Users/me/Documents/notes", 3 * 24 * 60, now),
      p("ios-app", "/Users/me/code/ios-app", 5 * 24 * 60, now),
      p("design-system", "/Users/me/code/design-system", 9 * 24 * 60, now),
      p("blog", "/Users/me/code/blog", 20 * 24 * 60, now)
    ];
  }
  var TYPE = { heading: 11, name: 11, row: 13, detail: 11 };
  var TILE = { small: 40, medium: 40, large: 28 };
  var t = (key, fallback, params) => cmux.t(key, fallback, params);
  function renderProjects(ctx) {
    const size = ctx.size ?? "small";
    const preview = Boolean(ctx.preview);
    const list = preview ? null : cmux.live("project.list", { ...READ });
    const machine = preview ? null : cmux.live("machine.get", {});
    if (list) {
      let first = true;
      effect(() => {
        ctx.now();
        if (first)
          first = false;
        else
          list.refresh();
      });
    }
    const load = () => {
      if (!list)
        return { state: "ready", projects: SAMPLE_PROJECTS(ctx.now()) };
      const answer = list();
      const error = list.error();
      if (!answer && error)
        return { state: "error", code: error.code ?? "operation.failed" };
      if (!answer)
        return { state: "loading" };
      return { state: "ready", projects: answer.projects ?? [] };
    };
    const machineNow = () => machine ? machine() ?? null : SAMPLE_MACHINE;
    const open = (p) => {
      if (preview)
        return;
      cmux.workspace.create({ initial_content: "terminal", cwd: p.path, name: displayName(p), focus: true }).catch(() => cmux.toast({ title: t("openFailed", "Could not open {name}", { name: displayName(p) }), tone: "warning" }));
    };
    const inset = ctx.place === "sidebar" ? WIDGET_INSET.sidebar : WIDGET_INSET.newtab;
    const body = () => {
      const current = load();
      const head = header(machineNow(), size === "small");
      if (current.state === "loading")
        return VStack({ spacing: 8, alignment: "leading" }, [head, Spacer()]);
      if (current.state === "error")
        return VStack({ spacing: 8, alignment: "leading" }, [head, notice(errorText(current.code)), Spacer()]);
      const shown = recent(current.projects, COUNT[size]);
      if (shown.length === 0)
        return VStack({ spacing: 8, alignment: "leading" }, [head, notice(t("empty", "Open a folder in cmux and it shows here.")), Spacer()]);
      if (size === "large")
        return VStack({ spacing: 8, alignment: "leading" }, [head, ...shown.map((p) => row(p, ctx.now(), open)), Spacer()]);
      return VStack({ spacing: 10, alignment: "leading" }, [head, grid(shown, size === "small" ? 2 : 4, open), Spacer()]);
    };
    return VStack({ alignment: "leading", spacing: 0 }, [body]).padding(inset).frame({ maxWidth: "infinity", maxHeight: "infinity", alignment: "topLeading" });
  }
  function header(machine, compact) {
    const title = Text(t("title", "PROJECTS")).font(TYPE.heading).weight("semibold").color("secondary").lineLimit(1);
    return HStack({ spacing: 6, alignment: "center" }, [
      compact && machine?.name ? null : title,
      compact && machine?.name ? null : Spacer(),
      machine?.name ? HStack({ spacing: 4, alignment: "center" }, [
        VStack([]).frame({ width: 7, height: 7 }).background(machineColor(machine.id, machine.name)).cornerRadius(3.5),
        Text(machine.name).font(TYPE.heading).weight("semibold").lineLimit(1)
      ]) : null
    ]).frame({ maxWidth: "infinity" });
  }
  function tile(p, side) {
    return ZStack([
      VStack([]).frame({ width: side, height: side }).background(colorOf(p.path)).cornerRadius(side * 0.225),
      Icon(symbolOf(p)).size(Math.round(side * 0.5)).font(Math.round(side * 0.5)).color("#ffffff")
    ]).frame({ width: side, height: side });
  }
  function grid(projects, columns, open) {
    const rows = [];
    for (let i = 0;i < projects.length; i += columns) {
      const cells = projects.slice(i, i + columns).map((p) => VStack({ spacing: 4, alignment: "center" }, [tile(p, TILE.small), Text(displayName(p)).font(TYPE.name).lineLimit(1)]).frame({ maxWidth: "infinity" }).cursor("pointer").help(`${displayName(p)} — ${shortPath(p.path)}`).onTap(() => open(p)));
      while (cells.length < columns)
        cells.push(VStack([]).frame({ maxWidth: "infinity" }));
      rows.push(HStack({ spacing: 8, alignment: "top" }, cells).frame({ maxWidth: "infinity" }));
    }
    return VStack({ spacing: 8, alignment: "leading" }, rows).frame({ maxWidth: "infinity" });
  }
  function row(p, now, open) {
    return HStack({ spacing: 8, alignment: "center" }, [
      tile(p, TILE.large),
      VStack({ spacing: 0, alignment: "leading" }, [
        Text(displayName(p)).font(TYPE.row).weight("medium").lineLimit(1),
        Text(shortPath(p.path)).font(TYPE.detail).color("secondary").lineLimit(1)
      ]),
      Spacer(),
      Text(age(Number(p.last_used_ms) || 0, now)).font(TYPE.detail).color("secondary").lineLimit(1)
    ]).frame({ maxWidth: "infinity" }).cursor("pointer").help(`${displayName(p)} — ${shortPath(p.path)}`).onTap(() => open(p));
  }
  function notice(text) {
    return Text(text).font(TYPE.detail).color("secondary").lineLimit(4);
  }
  function errorText(code) {
    if (code === "scope.missing")
      return t("scope", "Turn on project access for Projects in Settings > Apps.");
    return t("failed", "Your projects could not be read just now.");
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
