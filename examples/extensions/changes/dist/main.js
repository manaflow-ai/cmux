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
    checkLine: () => checkLine,
    checkoutScript: () => checkoutScript,
    grouped: () => grouped,
    params: () => params,
    renderChanges: () => renderChanges,
    reviewLine: () => reviewLine,
    symbolOf: () => symbolOf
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
  var FIRST = 5;
  function grouped(n) {
    const s = String(Math.max(0, Math.round(n)));
    return s.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  }
  function checkLine(c) {
    if (c.state === "merged")
      return { text: "Merged", tone: cmux.theme.accent };
    if (c.checks.state === "failing")
      return { text: `${c.checks.failing} failing`, tone: cmux.theme.danger };
    if (c.checks.state === "pending")
      return { text: `${c.checks.pending} running`, tone: cmux.theme.warning };
    if (c.checks.state === "passing")
      return { text: "Checks passed", tone: cmux.theme.success };
    return { text: "No checks", tone: cmux.theme.text.tertiary };
  }
  function reviewLine(c) {
    if (c.state !== "open")
      return null;
    if (c.review === "approved")
      return { text: "Approved", tone: cmux.theme.success };
    if (c.review === "changes-requested")
      return { text: "Changes requested", tone: cmux.theme.danger };
    if (c.review === "review-required")
      return { text: "Review requested", tone: cmux.theme.text.secondary };
    return null;
  }
  function symbolOf(c) {
    if (c.state === "merged")
      return { symbol: "arrow.triangle.merge", tone: cmux.theme.accent };
    if (c.draft)
      return { symbol: "circle.dashed", tone: cmux.theme.text.secondary };
    if (c.checks.state === "failing")
      return { symbol: "arrow.triangle.pull", tone: cmux.theme.danger };
    return { symbol: "arrow.triangle.pull", tone: cmux.theme.success };
  }
  var shortRepo = (repo) => repo.split("/")[1] ?? repo;
  function checkoutScript(c, root) {
    if (!/^[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9._][A-Za-z0-9._-]*$/.test(c.repo) || !Number.isInteger(c.number) || c.number <= 0)
      return null;
    const name = `${shortRepo(c.repo)}-pr-${c.number}`;
    const q = (s) => `'${s.replace(/'/g, `'\\''`)}'`;
    const shell = 'exec "${SHELL:-/bin/zsh}" -l';
    if (root) {
      const dir = `${root.replace(/\/+$/, "")}-pr-${c.number}`;
      return `cd ${q(root)} && git fetch ${q(`https://github.com/${c.repo}.git`)} pull/${c.number}/head:pr-${c.number} && git worktree add ${q(dir)} pr-${c.number} && cd ${q(dir)}; ${shell}`;
    }
    return `mkdir -p "$HOME/cmux-prs" && cd "$HOME/cmux-prs" && gh repo clone ${c.repo} ${name} -- --filter=blob:none && cd ${name} && gh pr checkout ${c.number}; ${shell}`;
  }
  var [here, setHere] = signal(null);
  var hereFor = "";
  var asked = 0;
  function follow(spaces) {
    const focused = (spaces() ?? []).find((w) => w.focused);
    const key = focused ? JSON.stringify(focused) : "";
    if (!focused || key === hereFor)
      return;
    hereFor = key;
    const mine = ++asked;
    const keepIf = (v) => {
      if (mine === asked)
        setHere(v);
    };
    cmux.git.status({ workspace: focused.id, github: true }).then((s) => keepIf({ workspace: focused.id, root: s.root, repo: s.github_repo ?? null, branch: s.branch ?? null })).catch(() => keepIf({ workspace: focused.id, root: "", repo: null, branch: null }));
  }
  function params(settings, at) {
    const show = ["branch", "mine", "mentions", "review-requested", "search"].includes(String(settings.show)) ? settings.show : "mine";
    const limit = Number(settings.limit);
    const login = String(settings.login ?? "").trim();
    const base = { limit: Number.isInteger(limit) && limit > 0 ? limit : 10, include: "open-and-merged", ...login ? { login } : {} };
    if (show === "branch")
      return at?.repo && at.branch ? { ...base, show, repo: at.repo, branch: at.branch } : null;
    if (show === "search") {
      const query = String(settings.query ?? "").trim();
      return query ? { ...base, show, query } : null;
    }
    return { ...base, show };
  }
  function problem(e) {
    if (e?.details?.sandboxed)
      return e.message;
    if (e?.code === "integration.unavailable" || e?.code === "integration.not_connected" || e?.code === "scope.missing") {
      return "Sign in to GitHub (gh auth login), or set a GitHub login in this extension's settings for public repositories.";
    }
    return e?.message ?? "Unknown error";
  }
  function open(c) {
    cmux.actions.run("openBrowser", { url: c.url }).catch((e) => cmux.toast({ title: "Couldn't open the pull request", message: e instanceof Error ? e.message : String(e), tone: "warning" }));
  }
  function openOnGitHub(c) {
    cmux.actions.run("openLinkInDefaultBrowser", { url: c.url }).catch(() => open(c));
  }
  function copyLink(c) {
    cmux.call("clipboard.write", { text: c.url }).then(() => cmux.toast({ title: "Link copied", message: `${c.repo} #${c.number}`, tone: "success" })).catch((e) => cmux.toast({ title: "Couldn't copy the link", message: e instanceof Error ? e.message : String(e), tone: "warning" }));
  }
  function checkOut(c) {
    const at = here();
    const root = at && at.repo === c.repo && at.root ? at.root : null;
    const script = checkoutScript(c, root);
    if (!script)
      return;
    cmux.workspace.create({ name: `${shortRepo(c.repo)} #${c.number}`, initial_content: "terminal", focus: true, placement: "after_current", argv: ["/bin/sh", "-c", script] }).catch((e) => cmux.toast({ title: "Couldn't check out the pull request", message: e instanceof Error ? e.message : String(e), tone: "warning" }));
  }
  var menu = (c) => [
    Button("Open on GitHub", () => openOnGitHub(c())),
    Button("Copy link", () => copyLink(c())),
    Divider(),
    Button("Check out in a new workspace", () => checkOut(c()))
  ];
  function railRow(c) {
    return HStack({ spacing: 8 }, [
      Icon(() => symbolOf(c()).symbol).color(() => symbolOf(c()).tone),
      VStack({ spacing: 2, alignment: "leading" }, [
        Text(() => c().title).lineLimit(1).truncation("tail"),
        HStack({ spacing: 6 }, [
          Text(() => `${shortRepo(c().repo)} #${c().number}`).font("caption").color(cmux.theme.text.secondary).lineLimit(1),
          Text(() => `+${grouped(c().additions)}`).font("caption").monospaced().color(cmux.theme.success),
          Text(() => `−${grouped(c().deletions)}`).font("caption").monospaced().color(cmux.theme.danger),
          Text(() => checkLine(c()).text).font("caption").color(() => checkLine(c()).tone).lineLimit(1),
          () => reviewLine(c()) ? Text(() => reviewLine(c())?.text ?? "").font("caption").color(() => reviewLine(c())?.tone ?? cmux.theme.text.secondary).lineLimit(1) : null
        ])
      ]).layoutPriority(1),
      Spacer(),
      Menu("⋯", menu(c)).help("More")
    ]);
  }
  function compactRow(c) {
    return Row({
      title: () => c().title,
      subtitle: () => `${shortRepo(c().repo)} #${c().number} · +${grouped(c().additions)} −${grouped(c().deletions)} · ${checkLine(c()).text}`,
      symbol: () => symbolOf(c()).symbol,
      tint: () => symbolOf(c()).tone
    });
  }
  function panelRow(c) {
    return Panel({ style: "glass", spacing: 4 }, [
      HStack({ spacing: 6 }, [
        Icon(() => symbolOf(c()).symbol).color(() => symbolOf(c()).tone),
        Text(() => c().title).font("headline").lineLimit(2),
        Spacer(),
        Menu("⋯", menu(c)).help("More")
      ]),
      HStack({ spacing: 8 }, [
        Text(() => `${c().repo} #${c().number}`).font("caption").color(cmux.theme.text.secondary).lineLimit(1),
        Spacer(),
        Text(() => `+${grouped(c().additions)}`).font("caption").monospaced().color(cmux.theme.success),
        Text(() => `−${grouped(c().deletions)}`).font("caption").monospaced().color(cmux.theme.danger)
      ]),
      HStack({ spacing: 8 }, [
        Text(() => checkLine(c()).text).font("caption").color(() => checkLine(c()).tone),
        () => reviewLine(c()) ? Text(() => reviewLine(c())?.text ?? "").font("caption").color(() => reviewLine(c())?.tone ?? cmux.theme.text.secondary) : null
      ])
    ]);
  }
  var ROWS = { rail: railRow, compact: compactRow, panel: panelRow };
  function list(wanted, look) {
    const changes = cmux.watch("github.changes", wanted);
    const [more, setMore] = signal(false);
    const all = computed(() => changes.value() ?? []);
    const shown = computed(() => more() ? all() : all().slice(0, FIRST));
    const stale = () => changes.status() === "stale" && changes.error() !== undefined;
    return VStack({ spacing: 2 }, [
      () => stale() ? Row({ title: "Couldn't refresh", subtitle: problem(changes.error()), symbol: "exclamationmark.triangle", tint: cmux.theme.warning }).onTap(() => changes.refresh()) : null,
      ForEach({ items: () => [look()], key: (l) => l }, (l) => ForEach({ items: shown, key: (c) => c.id }, (c) => ROWS[l()](c).opacity(() => stale() ? 0.6 : 1).help(() => `${c().title}
${c().url}`).onTap(() => open(c())).contextMenu(menu(c)))),
      () => all().length > FIRST ? Button(() => more() ? "Show less" : "Show more", () => setMore(!more())).font("caption").color(cmux.theme.text.secondary) : null,
      () => changes.status() === "loading" ? EmptyState({ title: "Reading pull requests…", symbol: "arrow.triangle.pull" }) : null,
      () => changes.status() === "error" ? EmptyState({ title: "Can't read pull requests", message: problem(changes.error()), symbol: "exclamationmark.triangle" }) : null,
      () => changes.status() === "fresh" && all().length === 0 ? EmptyState({ title: "No pull requests", message: "Nothing matches right now.", symbol: "checkmark.circle" }) : null
    ]);
  }
  function renderChanges() {
    const settings = () => cmux.app.settings();
    const look = computed(() => ["rail", "compact", "panel"].includes(String(settings().look)) ? settings().look : "rail");
    const spaces = workspaces();
    effect(() => {
      if (settings().show === "branch")
        follow(spaces);
    });
    const wanted = computed(() => params(settings(), here()));
    const on = computed(() => wanted() ? "on" : "off");
    return VStack({ spacing: 2 }, [
      ForEach({ items: () => on() === "on" ? ["on"] : [], key: (k) => k }, () => list(() => wanted() ?? { show: "mine", limit: 1, include: "open-and-merged" }, look)),
      () => !wanted() && settings().show === "branch" ? EmptyState({ title: "No GitHub branch here", message: "Select a workspace whose folder is a GitHub checkout on a branch.", symbol: "arrow.triangle.branch" }) : null,
      () => !wanted() && settings().show === "search" ? EmptyState({ title: "No saved search", message: "Set one in Settings > Apps > Changes, for example repo:manaflow-ai/cmux label:bug.", symbol: "magnifyingglass" }) : null
    ]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
