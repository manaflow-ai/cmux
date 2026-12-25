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
    SHAKE_EVERY: () => SHAKE_EVERY,
    STREAK_GAP_MS: () => STREAK_GAP_MS,
    intensity: () => intensity,
    step: () => step
  });
  var events_default = {
    $comment: "The event streams an extension can subscribe to (cmux.events.on, cmux.live). An event named <family>.changed is an invalidation with no payload: the app reads again (a stream fed from outside this machine, github.changed, may say {\"live\": bool} about its push channel). The daemon delivers a stream only to an app that may call its `reads` op with its optional `readsParams` (apps/subscriptions.rs stream_readable), so that op's scope is the stream's scope; a `reads` op whose catalog scope has a <placeholder> (integration.request) names the narrowed scope in `scope`. A stream with a `body` (terminal.input) carries that payload and names its own `scope`, the one scope an app needs to hear it. tools/gen-cmux-global.ts checks each `reads` against the catalog and writes the SDKs' table (cmux-extension-sdk/api.json); cmux-tui-core's routing tests check that every stream the daemon publishes is listed here.",
    version: 1,
    events: {
      "workspace.changed": {
        docs: "A workspace was created, closed, renamed, reordered, selected or restyled.",
        reads: "workspace.list"
      },
      "screen.changed": {
        docs: "A screen (a workspace's layout) changed.",
        reads: "screen.list"
      },
      "pane.changed": {
        docs: "A pane was split, closed, resized or focused.",
        reads: "pane.list"
      },
      "system_calendar.changed": {
        docs: "An event in a calendar on this Mac was added, changed or removed, or calendar access changed (EventKit's EKEventStoreChanged, sent by the cmux Mac app). Read system_calendar.events again.",
        reads: "system_calendar.events"
      },
      "tab.changed": {
        docs: "A tab was opened, closed, moved or selected.",
        reads: "tab.list"
      },
      "terminal.changed": {
        docs: "A terminal started, ended or changed its title or folder.",
        reads: "terminal.list"
      },
      "window_record.changed": {
        docs: "An app window's record changed: the workspace and screen it shows, its selected tab per pane (selected_tabs, pane id -> tab id), its focused pane (focused_pane), its order (lower is further front) or whether it is open. The window's own selection, not the daemon's shared default: the focused tab is the front open record's selected_tabs[focused_pane]. Read window_record.list again.",
        reads: "window_record.list"
      },
      "terminal.input": {
        docs: `The person typed, pasted or sent keys into a terminal: input from a client attached to it (cmux's own window, the phone, a TUI) or from a connection that speaks for the person. Never the keys or the text: the body is {"terminal": "term_…", "count": n}, n being the inputs to that terminal since its last event. At most one event per terminal every 50 ms while the person types, none while they do not, and none for input an extension sends or an agent or script sends without attaching to the terminal (the activity stream's rule for the person's input). Needs only terminal_typing:read, its own scope, shown on the consent sheet. Read the terminal with terminal.get or terminal.list (terminal:read).`,
        reads: "terminal.list",
        scope: "terminal_typing:read",
        body: { terminal: "string", count: "integer" }
      },
      "agent.changed": {
        docs: "An agent's state changed (working, blocked, idle, done).",
        reads: "agent.list"
      },
      "media.changed": {
        docs: "What plays changed: another track, play or pause, a seek, or new artwork.",
        reads: "media.get"
      },
      "agent_chat.changed": {
        docs: "An agent chat was added, closed, renamed, read or changed state.",
        reads: "agent_chat.list"
      },
      "chat.changed": {
        docs: "A listed field of an agent chat changed (state, title, unread, pin, step, pull requests); not fired for updated_ms alone.",
        reads: "chat.list"
      },
      "settings.changed": {
        docs: "A cmux setting changed (cmux-next.json, a managed layer, Settings, the CLI or an agent). Read the keys you use again with settings.get; the event names none and carries no values.",
        reads: "settings.get"
      },
      "github.changed": {
        docs: `GitHub data the person can read changed: a pull request, a review, a check run or suite, or a commit status, on a repository a GitHub connection covers. The Cloud turns the GitHub App's verified webhook into this invalidation within seconds; read GitHub again through integration.request. The body is {} for a change, or {"live": bool} when the push channel goes up or down (signed out, offline, no GitHub connection): a new subscriber hears {"live": ...} first. While it is not live, keep a slow re-read.`,
        reads: "integration.request",
        readsParams: { provider: "github", method: "GET" },
        scope: "integration:github:read"
      },
      "app.storage.changed": {
        docs: `Another of the person's devices changed this app's synced storage (an app granted storage:synced). The body is {"keys": [...]}, the keys that changed here; read them again with cmux.storage.get or cmux.storage.keys. An app with only storage:local never hears it.`,
        reads: "app.storage.get"
      },
      "theme.changed": {
        docs: "The theme changed: the theme, app theme, theme file, theme edits, accent, hue, saturation or highlight color. Theme tones (cmux.theme) repaint on their own; read settings.get again for anything you derive from them.",
        reads: "settings.get"
      }
    }
  };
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
  var EVENT_STREAMS = /* @__PURE__ */ (() => Object.keys(events_default.events))();
  function on(stream, fn) {
    if (!Object.hasOwn(events_default.events, stream)) {
      throw new Error(`cmux-extension-sdk: unknown event stream ${JSON.stringify(stream)}; known: ${EVENT_STREAMS.join(", ")}`);
    }
    const off = cmux.events.on(stream, (body) => fn(body));
    onCleanup(off);
    return off;
  }
  function onTerminalInput(fn) {
    return on("terminal.input", (body) => {
      const input = body;
      if (typeof input?.terminal === "string" && typeof input.count === "number")
        fn({ terminal: input.terminal, count: input.count });
    });
  }
  var STREAK_GAP_MS = 1500;
  var SHAKE_EVERY = 50;
  function step(streak, count, now) {
    const fresh = now - streak.last > STREAK_GAP_MS;
    const keys = (fresh ? 0 : streak.keys) + count;
    let nextShake = fresh ? SHAKE_EVERY : streak.nextShake;
    const shake = keys >= nextShake;
    if (shake)
      nextShake = (Math.floor(keys / SHAKE_EVERY) + 1) * SHAKE_EVERY;
    return { streak: { keys, last: now, nextShake }, shake };
  }
  function intensity(keys) {
    return Math.min(1, 0.3 + keys / 200);
  }
  var ignore = () => {};
  var streak = { keys: 0, last: 0, nextShake: SHAKE_EVERY };
  onTerminalInput(({ terminal, count }) => {
    const next = step(streak, count, Date.now());
    streak = next.streak;
    const level = intensity(streak.keys);
    cmux.effect.sparks({ terminal, intensity: level }).catch(ignore);
    if (next.shake)
      cmux.effect.shake({ intensity: level }).catch(ignore);
  });
  globalThis.__cmuxAppExports = { ...exports_main };
})();
