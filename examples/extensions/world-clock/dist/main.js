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
    city: () => city,
    clock: () => clock,
    renderWorldClock: () => renderWorldClock,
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
  var DEFAULT_ZONES = "America/Los_Angeles, America/New_York, Europe/London, Asia/Tokyo";
  var MINUTE = 60000;
  var two = (n) => String(n).padStart(2, "0");
  function city(zone) {
    return (zone.split("/").at(-1) ?? zone).replace(/_/g, " ");
  }
  function clockTime(wall, hour12) {
    const h = wall.getUTCHours();
    const m = two(wall.getUTCMinutes());
    if (!hour12)
      return `${two(h)}:${m}`;
    return `${h % 12 || 12}:${m} ${h < 12 ? "AM" : "PM"}`;
  }
  function distance(minutes) {
    if (minutes === 0)
      return "Same time as you";
    const sign = minutes > 0 ? "+" : "−";
    const abs = Math.abs(minutes);
    const hours = Math.floor(abs / 60);
    const rest = abs % 60;
    return `${sign}${hours}${rest ? `:${two(rest)}` : ""} h`;
  }
  function clock(zone, now, hour12) {
    try {
      const z = cmux.time.zone(zone, now);
      if (z instanceof Promise) {
        z.catch(() => {});
        throw { code: "operation.unsupported" };
      }
      const localOffset = -new Date(now).getTimezoneOffset();
      const wall = new Date(now + z.offsetMinutes * MINUTE);
      const local = new Date(now + localOffset * MINUTE);
      const dayDelta = Math.round((Date.UTC(wall.getUTCFullYear(), wall.getUTCMonth(), wall.getUTCDate()) - Date.UTC(local.getUTCFullYear(), local.getUTCMonth(), local.getUTCDate())) / 86400000);
      const day = dayDelta === 0 ? null : dayDelta > 0 ? "Tomorrow" : "Yesterday";
      const parts = [day, `${distance(z.offsetMinutes - localOffset)} · ${z.abbreviation}`].filter(Boolean);
      return { zone, city: city(zone), time: clockTime(wall, hour12), subtitle: parts.join(" · "), problem: false };
    } catch (error) {
      const e = error;
      const subtitle = e?.code === "operation.unsupported" ? "This cmux has no time zones yet: update cmux" : `Not a time zone (${e?.message ?? String(error)})`;
      return { zone, city: city(zone), time: "", subtitle, problem: true };
    }
  }
  function zonesFrom(setting) {
    const text = typeof setting === "string" && setting.trim() ? setting : DEFAULT_ZONES;
    const seen = new Set;
    return text.split(",").map((z) => z.trim()).filter((z) => z && !seen.has(z) && seen.add(z));
  }
  var [now, setNow] = signal(Date.now());
  function renderWorldClock() {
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
    const hour12 = computed(() => settings().hour12 === true);
    const clocks = computed(() => zonesFrom(settings().zones).map((zone) => clock(zone, now(), hour12())));
    return VStack({ spacing: 2 }, [
      ForEach({ items: clocks, key: (c) => c.zone }, (c) => Row({
        title: () => c().city,
        subtitle: () => c().subtitle,
        symbol: () => c().problem ? "exclamationmark.triangle" : "globe",
        tint: () => c().problem ? cmux.theme.warning : null,
        accessory: () => c().time || null
      })),
      () => clocks().length === 0 ? EmptyState({ title: "No time zones", message: "Add some in Settings > Apps > World clock.", symbol: "globe" }) : null
    ]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
