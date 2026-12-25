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
    accessNote: () => accessNote,
    dayNumber: () => dayNumber,
    dayTitle: () => dayTitle,
    monthGrid: () => monthGrid,
    renderCalendar: () => renderCalendar,
    sizeOf: () => sizeOf,
    timeText: () => timeText,
    upcoming: () => upcoming,
    when: () => when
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
  var MINUTE = 60000;
  var DAY = 86400000;
  var REFRESH_MS = 5 * MINUTE;
  var DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
  var MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
  var SHOWN = { small: 1, medium: 3, large: 5 };
  var two = (n) => String(n).padStart(2, "0");
  function sizeOf(setting) {
    return SIZES.includes(setting) ? setting : "small";
  }
  function wall(at) {
    return new Date(at - new Date(at).getTimezoneOffset() * MINUTE);
  }
  function dayNumber(at) {
    return Math.floor(wall(at).getTime() / DAY);
  }
  function timeText(at, hour12) {
    const d = wall(at);
    const h = d.getUTCHours();
    if (!hour12)
      return `${two(h)}:${two(d.getUTCMinutes())}`;
    return `${h % 12 || 12}:${two(d.getUTCMinutes())} ${h < 12 ? "AM" : "PM"}`;
  }
  function dayTitle(at, now) {
    const delta = dayNumber(at) - dayNumber(now);
    if (delta <= 0)
      return "Today";
    if (delta === 1)
      return "Tomorrow";
    const d = wall(at);
    return `${DAYS[d.getUTCDay()]}, ${MONTHS[d.getUTCMonth()]} ${d.getUTCDate()}`;
  }
  function when(e, now, hour12) {
    if (e.allDay)
      return "All day";
    if (e.start <= now)
      return `Now, until ${timeText(e.end, hour12)}`;
    return `${timeText(e.start, hour12)} to ${timeText(e.end, hour12)}`;
  }
  function upcoming(events, size, now) {
    return events.filter((e) => e.end > now).sort((a, b) => a.start - b.start || a.title.localeCompare(b.title)).slice(0, SHOWN[size]);
  }
  function monthGrid(now) {
    const d = wall(now);
    const first = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), 1));
    const length = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)).getUTCDate();
    const cells = Array(first.getUTCDay()).fill(0);
    for (let day = 1;day <= length; day++)
      cells.push(day);
    while (cells.length % 7)
      cells.push(0);
    const weeks = [];
    for (let i = 0;i < cells.length; i += 7)
      weeks.push(cells.slice(i, i + 7));
    return weeks;
  }
  function accessNote(access) {
    if (access === "granted")
      return null;
    if (access === "notDetermined")
      return "See your next events here.";
    if (access === "unavailable")
      return "Your calendar shows in cmux on a Mac.";
    return "Calendar access is off. Turn it on for cmux in System Settings > Privacy & Security > Calendars.";
  }
  var [now, setNow] = signal(Date.now());
  var [events, setEvents] = signal([]);
  var [access, setAccess] = signal(null);
  var [problem, setProblem] = signal(null);
  var inflight = null;
  function explain(error) {
    const e = error;
    if (e?.code === "scope.missing")
      return "Turn on calendar access for Calendar widget in Settings > Apps.";
    if (e?.code === "provider.unavailable" || e?.code === "operation.unsupported")
      return "This cmux can't read calendars yet: update cmux.";
    return e?.message ?? String(error);
  }
  function load() {
    if (inflight)
      return inflight;
    inflight = (async () => {
      try {
        const answer = await cmux.system_calendar.events({ days: 31, limit: 20 });
        setAccess(answer.access);
        setEvents(answer.events);
        setProblem(null);
      } catch (error) {
        setProblem(explain(error));
      } finally {
        inflight = null;
      }
    })();
    return inflight;
  }
  async function ask() {
    try {
      const answer = await cmux.system_calendar.request_access({});
      setAccess(answer.access);
      if (answer.access === "granted")
        await load();
    } catch (error) {
      setProblem(explain(error));
    }
  }
  function sizeMenu(current) {
    const pick = (size, title) => Button(current() === size ? `✓ ${title}` : title, () => void cmux.app.settings.set({ size }).catch(() => {
      return;
    }));
    return Menu("Size", [pick("small", "Small"), pick("medium", "Medium"), pick("large", "Large")]);
  }
  var secondary = cmux.theme.text.secondary;
  var accent = cmux.theme.accent;
  function renderCalendar() {
    setNow(Date.now());
    let timer = 0;
    let open = true;
    const arm = () => {
      timer = cmux.timer.after(MINUTE - Date.now() % MINUTE + 50, () => {
        setNow(Date.now());
        if (open)
          arm();
      });
    };
    arm();
    cmux.timer.every(REFRESH_MS, () => void load());
    onCleanup(() => {
      open = false;
      cmux.timer.clear(timer);
    });
    load();
    const settings = computed(() => cmux.app.settings());
    const size = computed(() => sizeOf(settings().size));
    const hour12 = computed(() => settings().hour12 === true);
    const next = computed(() => upcoming(events(), size(), now()));
    const today = computed(() => {
      const d = wall(now());
      return { weekday: DAYS[d.getUTCDay()], day: d.getUTCDate(), month: MONTHS[d.getUTCMonth()] };
    });
    const dateBlock = () => VStack({ spacing: 0, alignment: "leading" }, [
      Text(() => today().weekday.toUpperCase()).font("caption").weight("semibold").color(accent),
      Text(() => String(today().day)).font("largeTitle").weight("regular")
    ]);
    const eventLine = (e, showDay) => HStack({ spacing: 8 }, [
      Circle({ fill: accent, size: 8 }),
      VStack({ spacing: 0, alignment: "leading" }, [
        Text(() => e().title).font("subheadline").weight("semibold").lineLimit(1),
        Text(() => showDay && dayNumber(e().start) !== dayNumber(now()) ? `${dayTitle(e().start, now())}, ${when(e(), now(), hour12())}` : when(e(), now(), hour12())).font("caption").color(secondary).lineLimit(1)
      ]),
      Spacer()
    ]).help(() => [e().calendar, e().location].filter(Boolean).join(" · "));
    const nothing = () => Text(() => events().length || access() === "granted" ? "No more events" : "").font("caption").color(secondary);
    const notice = () => {
      const a = access();
      const note = a ? accessNote(a) : null;
      if (!note)
        return null;
      return VStack({ spacing: 6, alignment: "leading" }, [
        Text(note).font("caption").color(secondary),
        a === "notDetermined" ? Button("Show my calendar", ask) : null
      ]);
    };
    const list = (showDay) => VStack({ spacing: 6 }, [ForEach({ items: next, key: (e) => e.id }, (e) => eventLine(e, showDay)), () => next().length ? null : nothing()]);
    const todayNumber = computed(() => dayNumber(now()));
    const cell = (text, today, head) => Text(text).font(head ? "caption2" : "caption").weight(head || today ? "bold" : "regular").color(today ? accent : head ? secondary : cmux.theme.text.primary).frame({ width: 20 });
    const row = (cells) => {
      const out = [];
      cells.forEach((c, i) => {
        if (i > 0)
          out.push(Spacer());
        out.push(c);
      });
      return HStack({ spacing: 0 }, out);
    };
    const grid = () => VStack({ spacing: 2 }, [
      row(["S", "M", "T", "W", "T", "F", "S"].map((l) => cell(l, false, true))),
      () => {
        todayNumber();
        const day = untrack(() => today().day);
        return VStack({ spacing: 2 }, untrack(() => monthGrid(now())).map((week) => row(week.map((d) => cell(d ? String(d) : "", d === day, false)))));
      }
    ]);
    return Panel({ style: "card", spacing: 10 }, [
      () => {
        const s = size();
        const blocked = access() !== null && access() !== "granted";
        if (s === "small")
          return VStack({ spacing: 6, alignment: "leading" }, [dateBlock(), blocked ? notice() : list(false)]);
        if (s === "medium")
          return HStack({ spacing: 12 }, [dateBlock(), blocked ? notice() : list(true)]);
        return VStack({ spacing: 10, alignment: "leading" }, [
          HStack({ spacing: 6 }, [Text(() => today().month).font("headline").color(accent), Spacer(), Text(() => today().weekday).font("caption").color(secondary)]),
          grid(),
          blocked ? notice() : list(true)
        ]);
      },
      () => problem() ? Text(() => problem()).font("caption").color(cmux.theme.warning) : null
    ]).contextMenu(() => [sizeMenu(size), Button("Refresh", () => void load())]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
