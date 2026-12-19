import Foundation

/// Widgets the gallery offers before the person writes one, and the examples the agent's
/// authoring guide shows. Each is a full script, the same kind an agent writes.
public enum WidgetStarters {
    public struct Starter: Sendable, Identifiable, Hashable {
        public var id: String
        public var name: String
        public var prompt: String
        public var symbol: String
        public var source: String

        public func spec(id: String = UUID().uuidString, now: Date = Date()) -> AgentWidgetSpec {
            AgentWidgetSpec(id: id, name: name, prompt: prompt, source: source, symbol: symbol, createdAt: now, updatedAt: now, starterID: self.id)
        }
    }

    public static let all: [Starter] = [agents, pullRequests, scoreboard, needsYou, brief]

    public static func starter(id: String) -> Starter? { all.first { $0.id == id } }

    public static let agents = Starter(
        id: "agents",
        name: "Running agents",
        prompt: "Show my running agents",
        symbol: "sparkles",
        source: #"""
// Running agents: what each agent is doing, waiting ones first.
function render(ctx) {
  var order = { waiting: 0, running: 1, failed: 2, idle: 3, done: 4 };
  var agents = cmux.agents().sort(function (a, b) { return (order[a.state] - order[b.state]) || ((b.updatedAt || 0) - (a.updatedAt || 0)); });
  var running = agents.filter(function (a) { return a.state === "running"; }).length;
  var waiting = agents.filter(function (a) { return a.state === "waiting"; }).length;

  var offline = !cmux.connected() && agents.length === 0;
  if (ctx.family === "inline") return ui.text(offline ? "No Mac connected" : running + " running · " + waiting + " waiting");
  if (offline) {
    if (ctx.family === "circular") return ui.symbol("laptopcomputer.slash", { size: 22 });
    return ui.root([ui.empty({ symbol: "laptopcomputer.slash", title: "No Mac connected", message: ctx.accessory ? null : "Open cmux and pair a Mac to see agents." })]);
  }
  if (ctx.family === "circular") return ui.gauge(agents.length ? running / agents.length : 0, { center: String(running), label: "agents", color: waiting ? "orange" : "green" });
  if (ctx.family === "rectangular") {
    return ui.vstack({ spacing: 2 }, [
      ui.hstack([ui.symbol("sparkles", { size: 12 }), ui.text("Agents", { weight: "semibold", size: 13 })]),
      ui.text(running + " running", { size: 12 }),
      ui.text(waiting ? waiting + " need you" : "Nothing waiting", { size: 12, color: "secondary" }),
    ]);
  }
  if (agents.length === 0) {
    return ui.root([ui.empty({ symbol: "moon.zzz", title: "No agents running", message: "Start one from cmux and it shows up here." })]);
  }
  var limit = { small: 3, medium: 3, large: 7 }[ctx.family] || 3;
  var header = ui.hstack({ spacing: 6 }, [
    ui.symbol("sparkles", { color: "accent", size: 13 }),
    ui.text("Agents", { style: "headline" }),
    ui.spacer(),
    waiting ? ui.badge(waiting + " waiting", { color: "orange" }) : ui.badge(running + " running", { color: "green" }),
  ]);
  if (ctx.family === "small") {
    return ui.root({ spacing: 6 }, [
      ui.hstack({ spacing: 5 }, [ui.symbol("sparkles", { color: "accent", size: 13 }), ui.text("Agents", { style: "headline" })]),
      ui.stat("Running", running, { caption: agents.length + " total", color: "green", size: 32 }),
      ui.spacer(),
      agents.slice(0, 2).map(function (a) { return ui.hstack({ spacing: 5 }, [ui.dot(a.state), ui.text(a.name, { size: 11, weight: "medium" })]); }),
    ]);
  }
  return ui.root({ spacing: 7 }, [
    header,
    agents.slice(0, limit).map(function (a) {
      var row = ui.row({ title: a.name, subtitle: a.lastMessage || a.workspace || "", status: a.state, trailing: a.kind }); return a.url ? ui.link(a.url, [row]) : row;
    }),
    ui.spacer(),
    ctx.family === "large" && agents.length > limit ? ui.text("+" + (agents.length - limit) + " more", { style: "caption", color: "secondary" }) : null,
  ]);
}
"""#
    )

    public static let pullRequests = Starter(
        id: "prs",
        name: "PR board",
        prompt: "PR status board for my workspaces",
        symbol: "arrow.triangle.pull",
        source: #"""
// PR board: every workspace's pull request, failing checks first.
function render(ctx) {
  var rank = { failing: 0, pending: 1, passing: 2, none: 3 };
  var prs = cmux.pullRequests();
  var asking = false;
  if (prs.length === 0) {
    // The Mac doesn't share PRs yet: ask an agent with GitHub access, as JSON.
    var branches = cmux.workspaces().filter(function (w) { return w.branch && w.branch !== "main" && w.branch !== "master"; })
      .slice(0, 8).map(function (w) { return w.name + ": " + w.branch; });
    if (branches.length) {
      var answer = cmux.ask("For each git branch below, find its open GitHub pull request. Reply with only a JSON array of {number, title, state, checks, workspace, branch} where checks is passing, failing, pending or none. Branches: " + branches.join("; "), { maxAgeMinutes: 30 });
      try { prs = JSON.parse(String(answer.text || "[]").replace(/```(json)?/g, "")); } catch (e) { prs = []; }
      asking = !answer.text;
    }
  }
  prs = prs.filter(function (p) { return p && p.state !== "closed" && p.state !== "merged"; })
    .sort(function (a, b) { return (rank[a.checks] || 3) - (rank[b.checks] || 3); });
  var failing = prs.filter(function (p) { return p.checks === "failing"; }).length;
  var passing = prs.filter(function (p) { return p.checks === "passing"; }).length;

  if (ctx.family === "inline") return ui.text(prs.length + " PRs · " + failing + " failing");
  if (ctx.family === "circular") return ui.gauge(prs.length ? passing / prs.length : 0, { center: String(prs.length), label: "PRs", color: failing ? "red" : "green" });
  if (ctx.family === "rectangular") {
    return ui.vstack({ spacing: 2 }, [
      ui.text("Pull requests", { weight: "semibold", size: 13 }),
      ui.text(passing + " passing · " + failing + " failing", { size: 12 }),
      prs[0] ? ui.text("#" + prs[0].number + " " + prs[0].title, { size: 12, color: "secondary" }) : ui.text("No open PRs", { size: 12, color: "secondary" }),
    ]);
  }
  if (prs.length === 0) {
    return ui.root([asking
      ? ui.empty({ symbol: "arrow.triangle.pull", title: "Checking PRs…", message: "An agent is looking up your branches' pull requests." })
      : ui.empty({ symbol: "checkmark.seal", title: "No open PRs", message: "Workspaces with a pull request show it here." })]);
  }

  var header = ui.hstack({ spacing: 6 }, [
    ui.symbol("arrow.triangle.pull", { color: "purple", size: 13 }),
    ui.text("Pull requests", { style: "headline" }),
    ui.spacer(),
    failing ? ui.badge(failing + " failing", { color: "red", filled: true }) : ui.badge("all green", { color: "green" }),
  ]);
  if (ctx.family === "small") {
    return ui.root({ spacing: 6 }, [
      ui.hstack({ spacing: 5 }, [ui.symbol("arrow.triangle.pull", { color: "purple", size: 13 }), ui.text("PRs", { style: "headline" })]),
      ui.hstack({ spacing: 12 }, [ui.stat("Open", prs.length), ui.stat("Red", failing, { color: failing ? "red" : "secondary" })]),
      ui.spacer(),
      ui.progress(prs.length ? passing / prs.length : 0, { color: "green", label: "Checks", trailing: passing + "/" + prs.length }),
    ]);
  }
  var limit = ctx.family === "large" ? 6 : 3;
  var label = { passing: "✓ passing", failing: "✗ failing", pending: "… running", none: "no checks" };
  return ui.root({ spacing: 7 }, [
    header,
    prs.slice(0, limit).map(function (p) {
      var row = ui.row({ title: "#" + p.number + " " + p.title, subtitle: p.workspace + (p.branch ? " · " + p.branch : ""), status: p.checks, badge: label[p.checks] || p.checks, badgeColor: p.checks });
      return p.url ? ui.link(p.url, [row]) : row;
    }),
    ui.spacer(),
  ]);
}
"""#
    )

    public static let scoreboard = Starter(
        id: "scoreboard",
        name: "Retro scoreboard",
        prompt: "Make me a retro scoreboard widget to track wins and losses",
        symbol: "trophy",
        source: #"""
// Retro scoreboard: tap + to count a win or a loss. The counts live in `state`.
function render(ctx) {
  var wins = state.wins || 0, losses = state.losses || 0;
  var total = wins + losses;
  if (ctx.family === "inline") return ui.text("W " + wins + " – L " + losses);
  if (ctx.family === "circular") return ui.gauge(total ? wins / total : 0, { center: wins + "-" + losses, label: "W-L", color: "orange" });
  if (ctx.family === "rectangular") {
    return ui.hstack({ spacing: 8 }, [
      ui.vstack({ align: "center" }, [ui.text("WINS", { size: 9, weight: "bold" }), ui.text(String(wins), { size: 24, weight: "heavy", design: "mono" })]),
      ui.text("–", { size: 20 }),
      ui.vstack({ align: "center" }, [ui.text("LOSSES", { size: 9, weight: "bold" }), ui.text(String(losses), { size: 24, weight: "heavy", design: "mono" })]),
    ]);
  }
  var big = ctx.family === "large";
  var side = function (label, value, color, action) {
    return ui.vstack({ align: "center", spacing: big ? 10 : 6 }, [
      ui.text(label, { size: big ? 13 : 10, weight: "heavy", design: "mono", color: color }),
      ui.digits(String(value), { color: color, size: big ? 64 : (ctx.family === "small" ? 30 : 40), pad: 2 }),
      ui.hstack({ spacing: 6 }, [
        ui.button("", action + ".minus", { symbol: "minus", iconOnly: true, color: color, size: big ? 15 : 11 }),
        ui.button("", action + ".plus", { symbol: "plus", iconOnly: true, color: color, size: big ? 15 : 11 }),
      ]),
    ]);
  };
  return ui.root({ background: ["#1b1020", "#3a1d12"], scheme: "dark", align: "center", spacing: big ? 16 : 6 }, [
    ui.text(big ? "★ SCOREBOARD ★" : "SCORE", { size: big ? 15 : 10, weight: "heavy", design: "mono", color: "yellow" }),
    ui.hstack({ spacing: big ? 22 : 10, align: "top" }, [side("WIN", wins, "#39ff88", "wins"), side("LOSS", losses, "#ff5a5a", "losses")]),
    big ? ui.progress(total ? wins / total : 0, { color: "#39ff88", label: "WIN RATE", trailing: total ? Math.round(100 * wins / total) + "%" : "–" }) : null,
    big ? ui.button("Reset", "reset", { symbol: "arrow.counterclockwise", color: "yellow" }) : null,
  ]);
}

function onAction(action, value, ctx) {
  if (action === "reset") return { wins: 0, losses: 0 };
  var parts = action.split(".");
  var key = parts[0], step = parts[1] === "minus" ? -1 : 1;
  state[key] = Math.max(0, (state[key] || 0) + step);
  return state;
}
"""#
    )

    public static let needsYou = Starter(
        id: "needs-you",
        name: "Needs you",
        prompt: "Show agents and notifications waiting on me",
        symbol: "bell.badge",
        source: #"""
// Needs you: questions and permission asks from agents, newest first.
function render(ctx) {
  var waiting = cmux.notifications().filter(function (n) { return n.kind === "question" || n.kind === "permission"; })
    .sort(function (a, b) { return b.at - a.at; });
  var icon = { question: "questionmark.bubble.fill", permission: "hand.raised.fill" };
  if (ctx.family === "inline") return ui.text(waiting.length ? waiting.length + " waiting on you" : "All clear");
  if (ctx.family === "circular") return ui.vstack({ align: "center" }, [ui.symbol(waiting.length ? "bell.badge.fill" : "bell", { size: 18 }), ui.text(String(waiting.length), { size: 14, weight: "bold" })]);
  if (waiting.length === 0) {
    return ui.root([ui.empty({ symbol: "checkmark.circle", color: "green", title: "All clear", message: ctx.family === "rectangular" ? null : "No agent is waiting on you." })]);
  }
  if (ctx.family === "rectangular") {
    return ui.vstack({ spacing: 2 }, [
      ui.text(waiting.length + " waiting on you", { weight: "semibold", size: 13 }),
      ui.text(waiting[0].title, { size: 12 }),
      ui.text(waiting[0].body, { size: 12, color: "secondary" }),
    ]);
  }
  var limit = { small: 2, medium: 2, large: 5 }[ctx.family];
  return ui.root({ spacing: 8 }, [
    ui.hstack({ spacing: 6 }, [ui.symbol("bell.badge.fill", { color: "orange", size: 13 }), ui.text("Needs you", { style: ctx.family === "small" ? "subheadline" : "headline", weight: "semibold", lines: 1, minScale: 0.7 }), ui.spacer(), ui.badge(String(waiting.length), { color: "orange", filled: true })]),
    waiting.slice(0, limit).map(function (n) {
      var body = ui.hstack({ spacing: 8, align: "top" }, [
        ui.symbol(icon[n.kind] || "bell.fill", { color: "orange", size: 14 }),
        ui.vstack({ spacing: 1 }, [ui.text(n.title, { size: 13, weight: "semibold" }), ui.text(n.body, { size: 11, color: "secondary", lines: ctx.family === "small" ? 1 : 2 })]),
      ]);
      return n.url ? ui.link(n.url, [body]) : body;
    }),
    ui.spacer(),
  ]);
}
"""#
    )

    public static let brief = Starter(
        id: "brief",
        name: "Agent brief",
        prompt: "A short daily brief from an agent about what my agents did",
        symbol: "text.quote",
        source: #"""
// Agent brief: an agent summarizes the workspaces in two sentences, refreshed hourly.
function render(ctx) {
  var names = cmux.workspaces().slice(0, 8).map(function (w) { return w.name + (w.branch ? " (" + w.branch + ")" : ""); });
  var answer = names.length
    ? cmux.ask("In two short sentences, summarize what my coding agents are working on across: " + names.join(", ") + ". No preamble.", { maxAgeMinutes: 60 })
    : { text: null, at: null };
  var text = answer.text || (names.length ? "Asking an agent for today's brief…" : "No workspaces yet.");
  if (ctx.family === "inline") return ui.text(text);
  if (ctx.family === "circular") return ui.symbol("text.quote", { size: 22 });
  if (ctx.family === "rectangular") return ui.vstack([ui.text("Brief", { weight: "semibold", size: 13 }), ui.text(text, { size: 12, lines: 2 })]);
  return ui.root({ background: { light: "#fff7ed", dark: "#2a1a10" }, spacing: 6 }, [
    ui.hstack({ spacing: 6 }, [ui.symbol("text.quote", { color: "orange", size: 13 }), ui.text("Brief", { style: "headline" }), ui.spacer(),
      answer.at ? ui.timer(answer.at, { size: 10 }) : (names.length ? ui.badge("asking", { color: "orange" }) : null)]),
    ui.text(text, { size: ctx.family === "large" ? 17 : 13, lines: ctx.family === "large" ? 9 : (ctx.family === "small" ? 6 : 4), design: "serif", minScale: 0.8 }),
    ui.spacer(),
    ctx.family !== "small" ? ui.text(names.length + " workspaces", { style: "caption2", color: "secondary" }) : null,
  ]);
}
"""#
    )
}
