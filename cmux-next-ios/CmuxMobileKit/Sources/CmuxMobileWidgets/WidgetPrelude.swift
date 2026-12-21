/// The JavaScript every widget script runs after: the `ui` component builders and the
/// read-only `cmux` data API. It is plain JavaScript over two injected JSON strings
/// (`__cmuxSnapshot`, `__cmuxState`); the context exposes no native function at all, so
/// a script can compute and return a tree and nothing else (no network, files, timers,
/// or app calls). `cmux.ask` reads cached agent answers and records what it asked for;
/// the app answers between refreshes.
enum WidgetPrelude {
    static let source = #"""
"use strict";
var __cmuxLogs = [];
var __cmuxAsks = [];
var console = {
  log: function () { if (__cmuxLogs.length < 50) __cmuxLogs.push(Array.prototype.map.call(arguments, String).join(" ")); },
};
console.warn = console.log; console.error = console.log; console.info = console.log;

function __node(type, props, children) {
  var kids = [];
  (function walk(list) {
    for (var i = 0; i < list.length; i++) {
      var c = list[i];
      if (Array.isArray(c)) walk(c);
      else if (c && typeof c === "object" && typeof c.type === "string") kids.push(c);
      else if (typeof c === "string" || typeof c === "number") kids.push(__node("text", { value: String(c) }, []));
    }
  })(children || []);
  return { type: type, props: props || {}, children: kids };
}

function __container(type) {
  return function (props, children) {
    if (Array.isArray(props) || (props && typeof props.type === "string")) return __node(type, {}, [].concat(props));
    return __node(type, props, [].concat(children || []));
  };
}

function __leaf(type, key) {
  return function (value, props) {
    if (value && typeof value === "object" && !Array.isArray(value)) return __node(type, value, []);
    var p = Object.assign({}, props || {});
    if (key) p[key] = value;
    return __node(type, p, []);
  };
}

var ui = {
  root: __container("root"),
  vstack: __container("vstack"),
  hstack: __container("hstack"),
  zstack: __container("zstack"),
  frame: __container("frame"),
  link: function (url, props, children) {
    if (Array.isArray(props) || (props && typeof props.type === "string")) return __node("link", { url: url }, [].concat(props));
    return __node("link", Object.assign({ url: url }, props || {}), [].concat(children || []));
  },
  spacer: function (props) { return __node("spacer", props || {}, []); },
  divider: function (props) { return __node("divider", props || {}, []); },
  text: __leaf("text", "value"),
  symbol: __leaf("symbol", "name"),
  digits: __leaf("digits", "value"),
  badge: __leaf("badge", "text"),
  dot: function (color, props) { return __node("dot", Object.assign({ color: color || "accent" }, props || {}), []); },
  stat: function (label, value, props) { return __node("stat", Object.assign({ label: String(label), value: String(value) }, props || {}), []); },
  gauge: function (value, props) { return __node("gauge", Object.assign({ value: Number(value) || 0 }, props || {}), []); },
  progress: function (value, props) { return __node("progress", Object.assign({ value: Number(value) || 0 }, props || {}), []); },
  sparkline: function (values, props) { return __node("sparkline", Object.assign({ values: (values || []).map(Number) }, props || {}), []); },
  bars: function (values, props) { return __node("bars", Object.assign({ values: (values || []).map(Number) }, props || {}), []); },
  timer: function (since, props) { return __node("timer", Object.assign({ since: Number(since) || 0 }, props || {}), []); },
  row: function (props) { return __node("row", props || {}, []); },
  empty: function (props) { return __node("empty", props || {}, []); },
  button: function (title, action, props) { return __node("button", Object.assign({ title: String(title), action: String(action) }, props || {}), []); },
  toggle: function (title, action, isOn, props) { return __node("toggle", Object.assign({ title: String(title), action: String(action), isOn: !!isOn }, props || {}), []); },
};

var __snap = JSON.parse(__cmuxSnapshot);
function __when(d) { return d ? Date.parse(d) : null; }
function __copy(list) { return JSON.parse(JSON.stringify(list || [])); }

var cmux = {
  connected: function () { return !!__snap.connected; },
  macs: function () { return __copy(__snap.macs); },
  workspaces: function () { return __copy(__snap.workspaces).map(function (w) { w.updatedAt = __when(w.updatedAt); return w; }); },
  agents: function (filter) {
    var list = __copy(__snap.agents).map(function (a) { a.updatedAt = __when(a.updatedAt); return a; });
    if (filter && filter.state) list = list.filter(function (a) { return [].concat(filter.state).indexOf(a.state) >= 0; });
    if (filter && filter.kind) list = list.filter(function (a) { return [].concat(filter.kind).indexOf(a.kind) >= 0; });
    return list;
  },
  notifications: function () { return __copy(__snap.notifications).map(function (n) { n.at = __when(n.at); return n; }); },
  pullRequests: function () {
    return __copy(__snap.workspaces).filter(function (w) { return w.pullRequest; }).map(function (w) {
      var pr = w.pullRequest; pr.workspace = w.name; pr.branch = w.branch; return pr;
    });
  },
  snapshotAge: function () { return Math.max(0, Date.now() - (__when(__snap.takenAt) || 0)); },
  ask: function (prompt, options) {
    prompt = String(prompt).slice(0, 600);
    var maxAge = Math.max(15, Number((options && options.maxAgeMinutes) || 60));
    var answer = (__snap.answers || {})[prompt];
    var at = answer ? __when(answer.at) : null;
    var stale = !answer || (Date.now() - at) > maxAge * 60000;
    if (stale && __cmuxAsks.length < 4) __cmuxAsks.push({ prompt: prompt, maxAgeMinutes: maxAge });
    return answer ? { text: answer.text, at: at, agent: answer.agent || null, stale: stale } : { text: null, at: null, stale: true, pending: true };
  },
  open: function (kind, id) { return "cmux://" + kind + "/" + encodeURIComponent(id); },
};

var state = JSON.parse(__cmuxState);
if (!state || typeof state !== "object" || Array.isArray(state)) state = {};
"""#

    /// Called after the script, with the family and environment: renders and returns
    /// everything the runtime reads back as one JSON string.
    static let renderCall = #"""
(function (ctx) {
  if (typeof render !== "function") throw new Error("The script defines no render(ctx) function.");
  var tree = render(ctx);
  if (!tree || typeof tree.type !== "string") throw new Error("render(ctx) must return a ui component.");
  return JSON.stringify({ tree: tree, state: state, logs: __cmuxLogs, asks: __cmuxAsks });
})
"""#

    static let actionCall = #"""
(function (action, value, ctx) {
  if (typeof onAction === "function") {
    var next = onAction(action, value, ctx);
    if (next && typeof next === "object" && !Array.isArray(next)) state = next;
  }
  return JSON.stringify({ state: state, logs: __cmuxLogs });
})
"""#
}
