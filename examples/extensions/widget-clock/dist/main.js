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
    DEFAULT_ZONES: () => DEFAULT_ZONES,
    SIZES: () => SIZES,
    city: () => city,
    cityName: () => cityName,
    clockText: () => clockText,
    dateLine: () => dateLine,
    renderClock: () => renderClock,
    sizeMenu: () => sizeMenu,
    sizeOf: () => sizeOf,
    zonesFrom: () => zonesFrom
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
  var DEFAULT_ZONES = "America/New_York, Europe/London, Asia/Tokyo";
  var MINUTE = 60000;
  var DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
  var MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
  var two = (n) => String(n).padStart(2, "0");
  function sizeOf(setting) {
    return SIZES.includes(setting) ? setting : "small";
  }
  function clockText(wall, hour12) {
    const h = wall.getUTCHours();
    const m = two(wall.getUTCMinutes());
    if (!hour12)
      return { time: `${two(h)}:${m}`, period: "" };
    return { time: `${h % 12 || 12}:${m}`, period: h < 12 ? "AM" : "PM" };
  }
  function localWall(now) {
    return new Date(now - new Date(now).getTimezoneOffset() * MINUTE);
  }
  function dateLine(now) {
    const d = localWall(now);
    return { weekday: DAYS[d.getUTCDay()], date: `${MONTHS[d.getUTCMonth()]} ${d.getUTCDate()}` };
  }
  function cityName(zone) {
    return (zone.split("/").at(-1) ?? zone).replace(/_/g, " ");
  }
  function distance(minutes) {
    if (minutes === 0)
      return "Same time";
    const sign = minutes > 0 ? "+" : "−";
    const abs = Math.abs(minutes);
    return `${sign}${Math.floor(abs / 60)}${abs % 60 ? `:${two(abs % 60)}` : ""}h`;
  }
  function city(zone, now, hour12) {
    try {
      const z = cmux.time.zone(zone, now);
      if (z instanceof Promise) {
        z.catch(() => {});
        throw { code: "operation.unsupported" };
      }
      const localOffset = -new Date(now).getTimezoneOffset();
      const wall = new Date(now + z.offsetMinutes * MINUTE);
      const local = localWall(now);
      const dayDelta = Math.round((Date.UTC(wall.getUTCFullYear(), wall.getUTCMonth(), wall.getUTCDate()) - Date.UTC(local.getUTCFullYear(), local.getUTCMonth(), local.getUTCDate())) / 86400000);
      const day = dayDelta === 0 ? "Today" : dayDelta > 0 ? "Tomorrow" : "Yesterday";
      const t = clockText(wall, hour12);
      return { zone, name: cityName(zone), time: t.period ? `${t.time} ${t.period}` : t.time, detail: `${day}, ${distance(z.offsetMinutes - localOffset)}`, problem: false };
    } catch (error) {
      const e = error;
      return { zone, name: cityName(zone), time: "—", detail: e?.code === "operation.unsupported" ? "Update cmux" : "Not a time zone", problem: true };
    }
  }
  function zonesFrom(setting) {
    const text = typeof setting === "string" && setting.trim() ? setting : DEFAULT_ZONES;
    const seen = new Set;
    return text.split(",").map((z) => z.trim()).filter((z) => z && !seen.has(z) && seen.add(z));
  }
  function sizeMenu(current) {
    const pick = (size, title) => Button(current() === size ? `✓ ${title}` : title, () => void cmux.app.settings.set({ size }).catch(() => {
      return;
    }));
    return Menu("Size", [pick("small", "Small"), pick("medium", "Medium"), pick("large", "Large")]);
  }
  var [now, setNow] = signal(Date.now());
  function renderClock() {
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
    onCleanup(() => {
      open = false;
      cmux.timer.clear(timer);
    });
    const settings = computed(() => cmux.app.settings());
    const size = computed(() => sizeOf(settings().size));
    const hour12 = computed(() => settings().hour12 === true);
    const local = computed(() => clockText(localWall(now()), hour12()));
    const day = computed(() => dateLine(now()));
    const cities = computed(() => {
      const max = size() === "large" ? 6 : size() === "medium" ? 3 : 0;
      return zonesFrom(settings().zones).slice(0, max).map((zone) => city(zone, now(), hour12()));
    });
    const face = (font) => VStack({ spacing: 0, alignment: "leading" }, [
      Text(() => day().weekday.toUpperCase()).font("caption").weight("semibold").color(cmux.theme.accent),
      HStack({ spacing: 4 }, [
        Text(() => local().time).font(font).weight("semibold").monospaced(),
        () => local().period ? Text(() => local().period).font("headline").color(cmux.theme.text.secondary) : null
      ]),
      Text(() => day().date).font("subheadline").color(cmux.theme.text.secondary)
    ]);
    const cityColumn = () => VStack({ spacing: 6, alignment: "trailing" }, [
      ForEach({ items: cities, key: (c) => c.zone }, (c) => VStack({ spacing: 0, alignment: "trailing" }, [
        Text(() => c().name).font("caption").color(cmux.theme.text.secondary).lineLimit(1),
        Text(() => c().time).font("headline").monospaced().color(() => c().problem ? cmux.theme.warning : cmux.theme.text.primary)
      ]))
    ]);
    const cityRows = () => VStack({ spacing: 8 }, [
      ForEach({ items: cities, key: (c) => c.zone }, (c) => HStack({ spacing: 8 }, [
        VStack({ spacing: 0, alignment: "leading" }, [
          Text(() => c().name).font("headline").lineLimit(1),
          Text(() => c().detail).font("caption").color(() => c().problem ? cmux.theme.warning : cmux.theme.text.secondary)
        ]),
        Spacer(),
        Text(() => c().time).font("title3").weight("medium").monospaced()
      ]))
    ]);
    return Panel({ style: "card", spacing: 10 }, [
      () => {
        const s = size();
        if (s === "small")
          return face("largeTitle");
        if (s === "medium")
          return HStack({ spacing: 12 }, [face("largeTitle"), Spacer(), cityColumn()]);
        return VStack({ spacing: 12 }, [face("largeTitle"), cityRows()]);
      }
    ]).contextMenu(() => [sizeMenu(size)]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
