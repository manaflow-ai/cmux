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
    ago: () => ago,
    params: () => params,
    renderRecentPRs: () => renderRecentPRs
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
  function params() {
    const s = cmux.app.settings();
    const hours = Number(s.hours);
    const login = String(s.login ?? "").trim();
    return {
      roles: ["author", "review-requested", "assignee"],
      include: "open-and-merged",
      updatedWithinHours: Number.isFinite(hours) && hours > 0 ? hours : 72,
      limit: 20,
      ...login ? { login } : {}
    };
  }
  function ago(iso, now = Date.now()) {
    const minutes = Math.max(0, Math.round((now - Date.parse(iso)) / 60000));
    if (minutes < 1)
      return "just now";
    if (minutes < 60)
      return `${minutes} min ago`;
    const hours = Math.round(minutes / 60);
    return hours < 48 ? `${hours} h ago` : `${Math.round(hours / 24)} d ago`;
  }
  var state = (p) => p.state === "merged" ? "Merged" : p.draft ? "Draft" : p.roles.includes("review-requested") ? "Review" : "Open";
  var symbolOf = (p) => p.state === "merged" ? "arrow.triangle.merge" : p.draft ? "circle.dashed" : p.roles.includes("review-requested") ? "eye" : "arrow.triangle.pull";
  var toneOf = (p) => p.state === "merged" ? cmux.theme.accent : p.draft ? cmux.theme.text.secondary : p.roles.includes("review-requested") ? cmux.theme.warning : cmux.theme.success;
  function problem(e) {
    if (e?.code === "integration.not_connected" || e?.code === "integration.unavailable" || e?.code === "scope.missing") {
      return "Connect GitHub in Settings > Integrations, or set a GitHub login in this extension's settings.";
    }
    return e?.message ?? "Unknown error";
  }
  function open(p) {
    cmux.actions.run("openBrowser", { url: p.url }).catch((e) => cmux.toast({ title: "Couldn't open the pull request", message: e instanceof Error ? e.message : String(e), tone: "warning" }));
  }
  function renderRecentPRs() {
    const prs = cmux.watch("github.pulls", params);
    const rows = computed(() => {
      const seen = new Map;
      for (const p of prs.value() ?? [])
        if (!seen.has(p.id))
          seen.set(p.id, p);
      return [...seen.values()].sort((a, b) => b.updatedAt.localeCompare(a.updatedAt));
    });
    const failing = () => prs.status() === "stale" && prs.error() !== undefined;
    return VStack({ spacing: 2 }, [
      () => failing() ? Row({ title: "Couldn't refresh", subtitle: problem(prs.error()), symbol: "exclamationmark.triangle", tint: cmux.theme.warning }).onTap(() => prs.refresh()) : null,
      ForEach({ items: rows, key: (p) => p.id }, (p) => Row({
        title: () => p().title,
        subtitle: () => `${p().repo} #${p().number} · ${state(p())} · ${ago(p().updatedAt)}`,
        symbol: () => symbolOf(p()),
        tint: () => toneOf(p())
      }).opacity(() => failing() ? 0.6 : 1).help(() => `${p().title}
${p().url}`).onTap(() => open(p())).contextMenu([Button("Open in Browser", () => open(p())), Button("Refresh", () => prs.refresh())])),
      () => prs.status() === "loading" ? EmptyState({ title: "Reading your pull requests…", symbol: "arrow.triangle.pull" }) : null,
      () => prs.status() === "error" ? EmptyState({ title: "Can't read pull requests", message: problem(prs.error()), symbol: "exclamationmark.triangle" }) : null,
      () => prs.status() === "fresh" && rows().length === 0 ? EmptyState({ title: "No pull requests lately", message: `Nothing changed in the last ${params().updatedWithinHours} hours.`, symbol: "checkmark.circle" }) : null
    ]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
