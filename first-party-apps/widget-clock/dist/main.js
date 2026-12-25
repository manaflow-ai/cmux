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
    renderClock: () => renderClock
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
  function TextIn(role, text, options = {}) {
    const { size, weight } = TYPE_ROLES[role];
    return Text(text).font(size).weight(weight).lineLimit(options.lines ?? 1);
  }
  var WIDGET_INSET = { newtab: 16, sidebar: 12 };
  function BigNumber(text, options = {}) {
    const role = TextIn(options.role ?? "numeral", text);
    const view = (options.size === undefined ? role : role.font(options.size)).contentTransition("numericText");
    return options.tint ? view.color(options.tint) : view;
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
  var DEFAULT_CITIES = "America/Los_Angeles, America/New_York, Europe/London, Asia/Tokyo, Australia/Sydney";
  var MINUTE = 60000;
  var DAY = 86400000;
  var WEEKDAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
  var MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
  var TWELVE_HOUR_REGIONS = new Set(["US", "CA", "AU", "NZ", "IN", "PH", "PK", "BD", "EG", "SA", "KR", "MY", "CO"]);
  var two = (n) => String(n).padStart(2, "0");
  function localeIsTwelveHour(locale) {
    try {
      const intl = globalThis.Intl;
      if (intl?.DateTimeFormat)
        return new intl.DateTimeFormat(locale || undefined, { hour: "numeric" }).resolvedOptions().hour12 === true;
    } catch {}
    const tag = (locale || "en-US").replace(/_/g, "-");
    const [language, ...rest] = tag.split("-");
    const region = rest.find((part) => /^[A-Za-z]{2}$/.test(part))?.toUpperCase();
    if (region)
      return TWELVE_HOUR_REGIONS.has(region);
    return language?.toLowerCase() === "en";
  }
  function twelveHour(settings, locale) {
    if (settings.hourCycle === "12h")
      return true;
    if (settings.hourCycle === "24h")
      return false;
    return localeIsTwelveHour(locale);
  }
  var wall = (at, offsetMinutes) => new Date(at + offsetMinutes * MINUTE);
  var localOffset = (at) => -new Date(at).getTimezoneOffset();
  function homeOffset(timeZone, at, zoneOf) {
    if (timeZone) {
      try {
        return zoneOf(timeZone, at).offsetMinutes;
      } catch {}
    }
    return localOffset(at);
  }
  function homeName(timeZone, at, zoneOf) {
    if (!timeZone || !timeZone.includes("/"))
      return "Here";
    try {
      zoneOf(timeZone, at);
      return cityName(timeZone);
    } catch {
      return "Here";
    }
  }
  function timeParts(clock, twelve) {
    const h = clock.getUTCHours();
    const m = two(clock.getUTCMinutes());
    if (!twelve)
      return { time: `${two(h)}:${m}`, period: "" };
    return { time: `${h % 12 || 12}:${m}`, period: h < 12 ? "AM" : "PM" };
  }
  var dateLine = (clock) => `${WEEKDAYS[clock.getUTCDay()]}, ${MONTHS[clock.getUTCMonth()]} ${clock.getUTCDate()}`;
  var weekday = (clock) => WEEKDAYS[clock.getUTCDay()].toUpperCase();
  var shortDate = (clock) => `${MONTHS[clock.getUTCMonth()].slice(0, 3)} ${clock.getUTCDate()}`;
  var shortWeekday = (clock) => WEEKDAYS[clock.getUTCDay()].slice(0, 3).toUpperCase();
  var cityName = (zone) => (zone.split("/").at(-1) ?? zone).replace(/_/g, " ");
  function zonesFrom(setting) {
    const text = typeof setting === "string" && setting.trim() ? setting : DEFAULT_CITIES;
    const seen = new Set;
    return text.split(/[,\n]/).map((zone) => zone.trim()).filter((zone) => zone && !seen.has(zone) && (seen.add(zone), true));
  }
  function relative(minutes) {
    if (minutes === 0)
      return "";
    const abs = Math.abs(minutes);
    const rest = abs % 60;
    return `${minutes > 0 ? "+" : "−"}${Math.floor(abs / 60)}${rest ? `:${two(rest)}` : ""}h`;
  }
  function handAngles(clock) {
    const minutes = Math.floor(clock.getTime() / 60000);
    return { hourAngle: minutes * 0.5, minuteAngle: minutes * 6 };
  }
  function city(zone, at, twelve, zoneOf, here = localOffset(at)) {
    const name = cityName(zone);
    try {
      const { offsetMinutes } = zoneOf(zone, at);
      const clock = wall(at, offsetMinutes);
      const mine = wall(at, here);
      const days = Math.round((Date.UTC(clock.getUTCFullYear(), clock.getUTCMonth(), clock.getUTCDate()) - Date.UTC(mine.getUTCFullYear(), mine.getUTCMonth(), mine.getUTCDate())) / DAY);
      const hour = clock.getUTCHours();
      return {
        zone,
        name,
        ...timeParts(clock, twelve),
        offset: relative(offsetMinutes - here),
        day: days === 0 ? "Today" : days > 0 ? "Tomorrow" : "Yesterday",
        ...handAngles(clock),
        night: hour < 6 || hour >= 18,
        problem: false
      };
    } catch {
      return { zone, name, time: "--:--", period: "", offset: "", day: "Unknown zone", hourAngle: 0, minuteAngle: 0, night: false, problem: true };
    }
  }
  function cities(setting, at, twelve, zoneOf, count, here = localOffset(at)) {
    const explicit = typeof setting === "string" && setting.trim() !== "";
    const all = zonesFrom(setting).map((zone) => city(zone, at, twelve, zoneOf, here));
    const shown = explicit ? all : all.filter((c) => c.offset !== "");
    return shown.slice(0, count);
  }
  var untilNextMinute = (at) => MINUTE - at % MINUTE + 25;
  var CITY_COUNT = { small: 0, medium: 2, large: 4 };
  function sizeOf(value) {
    return value === "medium" || value === "large" ? value : "small";
  }
  var FONTS = ["rounded", "system", "serif", "mono", "condensed"];
  var WEIGHTS = ["thin", "light", "regular", "medium", "semibold", "bold", "heavy"];
  var NAMED_COLORS = { text: "primary", accent: "accent", muted: "secondary", glass: "primary" };
  function timeStyle(settings) {
    const font = FONTS.includes(settings.font) ? settings.font : "rounded";
    const weight = WEIGHTS.includes(settings.weight) ? settings.weight : "heavy";
    const raw = typeof settings.color === "string" ? settings.color.trim() : "";
    const hex = /^#[\da-f]{6}$/i.test(raw) ? raw.toUpperCase() : undefined;
    const named = raw.toLowerCase();
    const color = hex ?? NAMED_COLORS[named] ?? "primary";
    const design = font === "rounded" ? "rounded" : font === "serif" ? "serif" : font === "mono" ? "monospaced" : "default";
    return { font, design, weight, color, opacity: !hex && named === "glass" ? 0.55 : 1 };
  }
  var SMALL_TIME_WIDTH = 148 - 2 * 16;
  var PERIOD_FONT = 13;
  var PERIOD_GAP = 3;
  function timeEms(time, monospaced) {
    return [...time].reduce((sum, ch) => sum + (monospaced ? 0.62 : ch === ":" ? 0.32 : 0.68), 0);
  }
  function fitTimeFont(time, period, monospaced, largest, width) {
    const periodWidth = period ? PERIOD_GAP + period.length * 0.8 * PERIOD_FONT : 0;
    return Math.min(largest, Math.floor((width - periodWidth) / timeEms(time, monospaced)));
  }
  var showsDate = (settings) => settings.date !== false;
  var TIME_FONT = { small: 50, medium: 56, large: 64 };
  var MONO_TIME_FONT = { small: 40, medium: 46, large: 56 };
  var zoneOf = (zone, at) => cmux.time.zone(zone, at);
  var WEEKDAY_RED = "#FF3B30";
  function withDesign(view, style) {
    const designable = view;
    if (typeof designable.fontDesign === "function")
      return designable.fontDesign(() => style().design);
    return untrack(style).design === "monospaced" ? view.monospaced() : view;
  }
  function bigTime(time, period, hasPeriod, size, style) {
    const largest = () => (style().design === "monospaced" ? MONO_TIME_FONT : TIME_FONT)[size];
    const font = () => size === "small" ? fitTimeFont(time(), hasPeriod() ? period() : "", style().design === "monospaced", largest(), SMALL_TIME_WIDTH) : largest();
    const digits = BigNumber(time).font(font).weight(() => style().weight).color(() => style().color).opacity(() => style().opacity).lineLimit(1).fixedSize("horizontal");
    return HStack({ spacing: PERIOD_GAP, alignment: "lastTextBaseline" }, [
      withDesign(digits, style),
      () => hasPeriod() ? Text(period).font(PERIOD_FONT).weight("bold").secondary().lineLimit(1).fixedSize("horizontal") : null
    ]);
  }
  function cityRow(c, hasPeriod, style) {
    return HStack({ spacing: 8, alignment: "center" }, [
      VStack({ spacing: 0, alignment: "leading" }, [
        Text(() => c().name).font("subheadline").weight("semibold").lineLimit(1),
        Text(() => [c().day, c().offset].filter(Boolean).join(", ")).font("caption").secondary().lineLimit(1)
      ]),
      Spacer(),
      HStack({ spacing: 2, alignment: "lastTextBaseline" }, [
        withDesign(Text(() => c().time).font("title3").weight("semibold").lineLimit(1).contentTransition("numericText"), style),
        () => hasPeriod() ? Text(() => c().period).font("caption2").weight("semibold").secondary() : null
      ])
    ]);
  }
  function hand(dial, length, width, angle, tone) {
    return VStack({ spacing: 0, alignment: "center" }, [
      VStack([]).frame({ width, height: dial / 2 - length }),
      VStack([]).frame({ width, height: length }).background(tone).cornerRadius(width / 2),
      VStack([]).frame({ width, height: dial / 2 })
    ]).frame({ width: dial, height: dial }).rotation(angle).animation("smooth");
  }
  function tick(dial, angle, major) {
    const width = major ? 2 : 1.5;
    return VStack({ spacing: 0, alignment: "center" }, [
      VStack([]).frame({ width, height: dial * 0.04 }),
      VStack([]).frame({ width, height: major ? dial * 0.09 : dial * 0.05 }).background(major ? "primary" : "tertiary"),
      Spacer()
    ]).frame({ width: dial, height: dial }).rotation(angle);
  }
  function dialFace(dial, angles, ticks = 12) {
    const step = 360 / ticks;
    return ZStack([
      Circle().size(dial).fill("hover").stroke("separator").strokeWidth(1),
      ...Array.from({ length: ticks }, (_, i) => tick(dial, i * step, i * step % 90 === 0)),
      hand(dial, dial * 0.27, Math.max(3, dial * 0.045), () => angles().hourAngle, "primary"),
      hand(dial, dial * 0.4, Math.max(2, dial * 0.03), () => angles().minuteAngle, "primary"),
      VStack({ spacing: 0, alignment: "center" }, [Spacer(), Circle().size(Math.max(5, dial * 0.07)).fill("primary"), Spacer()]).frame({ width: dial, height: dial })
    ]).frame({ width: dial, height: dial });
  }
  function renderClock(context = {}) {
    return clockView(context ?? {}).padding(WIDGET_INSET[context?.place === "sidebar" ? "sidebar" : "newtab"]).frame({ maxWidth: "infinity", minHeight: "infinity", maxHeight: "infinity" });
  }
  function minuteClock(context) {
    if (typeof context.now === "function")
      return context.now;
    const [now, setNow] = signal(Date.now());
    let timer = 0;
    let open = true;
    const arm = () => {
      timer = cmux.timer.after(untilNextMinute(Date.now()), () => {
        setNow(Date.now());
        if (open)
          arm();
      });
    };
    arm();
    onCleanup(() => {
      open = false;
      cmux.timer.clear(timer);
    });
    return now;
  }
  function clockView(context) {
    const now = minuteClock(context);
    const settings = computed(() => ({ ...cmux.app.settings(), ...context.settings ?? {} }));
    const size = sizeOf(context.size);
    const twelve = computed(() => twelveHour(settings(), context.locale || cmux.app.locale));
    const offset = computed(() => homeOffset(context.timeZone, now(), zoneOf));
    const here = computed(() => wall(now(), offset()));
    const parts = computed(() => timeParts(here(), twelve()));
    const others = computed(() => cities(settings().cities, now(), twelve(), zoneOf, size === "medium" && settings().face === "analog" ? 3 : CITY_COUNT[size], offset()));
    const time = () => parts().time;
    const period = () => parts().period;
    const style = computed(() => timeStyle(settings()));
    const dated = () => showsDate(settings());
    const dateStack = () => [
      () => dated() ? Text(() => weekday(here())).font("caption").weight("bold").color(WEEKDAY_RED) : null,
      () => dated() ? Text(() => shortDate(here())).font("title3").weight("semibold") : null
    ];
    if (settings().face === "analog") {
      if (size === "small") {
        return VStack({ spacing: 6, alignment: "center" }, [
          dialFace(88, () => handAngles(here())),
          Text(() => `${shortWeekday(here())} ${here().getUTCDate()}`).font("caption").weight("semibold").secondary()
        ]);
      }
      if (size === "medium") {
        const dial = (label, sub, angles) => VStack({ spacing: 4, alignment: "center" }, [
          dialFace(64, angles, 4),
          Text(label).font("caption").weight("semibold").lineLimit(1),
          Text(sub).font("caption2").secondary().lineLimit(1)
        ]);
        return HStack({ spacing: 12, alignment: "center" }, [
          dial(() => homeName(context.timeZone, now(), zoneOf), () => [time(), period()].filter(Boolean).join(" "), () => handAngles(here())),
          ...[0, 1, 2].map((i) => dial(() => others()[i]?.name ?? "", () => others()[i] ? [others()[i].day === "Today" ? "" : others()[i].day, others()[i].offset].filter(Boolean).join(" ") || "Same time" : "", () => others()[i] ?? { hourAngle: 0, minuteAngle: 0 }))
        ]);
      }
    }
    if (size === "small") {
      return VStack({ spacing: 0, alignment: "leading" }, [
        ...dateStack(),
        Spacer(),
        bigTime(time, period, twelve, size, style)
      ]);
    }
    const list = () => VStack({ spacing: size === "large" ? 16 : 8, alignment: "leading" }, [
      ForEach({ items: others, key: (c) => c.zone }, (c) => cityRow(c, twelve, style))
    ]);
    if (size === "medium") {
      return HStack({ spacing: 16, alignment: "center" }, [
        VStack({ spacing: 0, alignment: "leading" }, [
          ...dateStack(),
          Spacer(),
          bigTime(time, period, twelve, size, style)
        ]).frame({ minHeight: "infinity" }),
        list()
      ]);
    }
    return VStack({ spacing: 20, alignment: "leading" }, [
      VStack({ spacing: 0, alignment: "leading" }, [
        () => dated() ? Text(() => dateLine(here())).font("headline").weight("semibold").secondary() : null,
        bigTime(time, period, twelve, size, style)
      ]),
      list()
    ]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
