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
    load: () => load,
    renderWeather: () => renderWeather
  });
  function widget(render) {
    return render;
  }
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
  var linearGradient = /* @__PURE__ */ (() => g.linearGradient ?? ((colors, angle) => ({ linear: angle === undefined ? { colors: [...colors] } : { colors: [...colors], angle } })))();
  var HOURS_SHOWN = 6;
  var DAYS_SHOWN = 6;
  var FAHRENHEIT = new Set(["US", "BS", "BZ", "KY", "LR", "PW", "FM", "MH", "PR", "GU", "VI", "AS", "MP", "UM"]);
  var TWELVE_HOUR = new Set(["US", "CA", "AU", "NZ", "IN", "PH", "PK", "BD", "EG", "SA", "CO", "MY", "PR", "GU", "VI", "AS", "MP"]);
  function localeRegion(locale) {
    const parts = locale.replace(/_/g, "-").split("-").slice(1);
    return (parts.find((part) => /^[A-Za-z]{2}$/.test(part)) ?? "").toUpperCase();
  }
  function unitsFor(locale, setting, country = "") {
    const region = localeRegion(locale) || country.toUpperCase();
    const fahrenheit = setting === "fahrenheit" ? true : setting === "celsius" ? false : FAHRENHEIT.has(region);
    return { fahrenheit, twelveHour: TWELVE_HOUR.has(region) };
  }
  function shown(celsius, units) {
    const value = units.fahrenheit ? celsius * 9 / 5 + 32 : celsius;
    return Math.round(value) || 0;
  }
  function describe(code, day) {
    if (code === 0)
      return day ? { text: "Sunny", symbol: "sun.max.fill" } : { text: "Clear", symbol: "moon.stars.fill" };
    if (code === 1)
      return day ? { text: "Mostly Sunny", symbol: "sun.max.fill" } : { text: "Mostly Clear", symbol: "moon.stars.fill" };
    if (code === 2)
      return { text: "Partly Cloudy", symbol: day ? "cloud.sun.fill" : "cloud.moon.fill" };
    if (code === 3)
      return { text: "Cloudy", symbol: "cloud.fill" };
    if (code === 45 || code === 48)
      return { text: "Foggy", symbol: "cloud.fog.fill" };
    if (code >= 51 && code <= 55)
      return { text: "Drizzle", symbol: "cloud.drizzle.fill" };
    if (code === 56 || code === 57)
      return { text: "Freezing Drizzle", symbol: "cloud.sleet.fill" };
    if (code === 61 || code === 63)
      return { text: "Rain", symbol: "cloud.rain.fill" };
    if (code === 65)
      return { text: "Heavy Rain", symbol: "cloud.heavyrain.fill" };
    if (code === 66 || code === 67)
      return { text: "Freezing Rain", symbol: "cloud.sleet.fill" };
    if (code === 71 || code === 73)
      return { text: "Snow", symbol: "cloud.snow.fill" };
    if (code === 75)
      return { text: "Heavy Snow", symbol: "snowflake" };
    if (code === 77)
      return { text: "Flurries", symbol: "cloud.snow.fill" };
    if (code === 80 || code === 81)
      return { text: "Showers", symbol: day ? "cloud.sun.rain.fill" : "cloud.moon.rain.fill" };
    if (code === 82)
      return { text: "Heavy Showers", symbol: "cloud.heavyrain.fill" };
    if (code === 85 || code === 86)
      return { text: "Snow Showers", symbol: "cloud.snow.fill" };
    if (code >= 95)
      return { text: "Thunderstorms", symbol: "cloud.bolt.rain.fill" };
    return { text: "Cloudy", symbol: "cloud.fill" };
  }
  function symbolColor(symbol) {
    return symbol === "sun.max.fill" ? "#FFD60A" : "#FFFFFF";
  }
  function skyFor(code, day) {
    if (code >= 95)
      return "storm";
    if (code === 45 || code === 48)
      return "fog";
    if (code >= 71 && code <= 77 || code === 85 || code === 86)
      return "snow";
    if (code >= 51)
      return day ? "rain-day" : "rain-night";
    if (code === 3)
      return day ? "cloudy-day" : "cloudy-night";
    return day ? "clear-day" : "clear-night";
  }
  var SKY_GRADIENTS = {
    "clear-day": ["#235C9B", "#3076B4"],
    "clear-night": ["#0B1A3A", "#253B6E", "#3A4E86"],
    "cloudy-day": ["#526B82", "#607589"],
    "cloudy-night": ["#1D2636", "#3C485C"],
    "rain-day": ["#354D63", "#566F85"],
    "rain-night": ["#151D2B", "#2E3C50"],
    snow: ["#425B73", "#60758A"],
    fog: ["#435661", "#5C707C"],
    storm: ["#24283A", "#5A5874"]
  };
  function hourLabel(time, twelveHour) {
    const hour = Number(time.slice(11, 13));
    if (!twelveHour)
      return String(hour).padStart(2, "0");
    const h = hour % 12 === 0 ? 12 : hour % 12;
    return `${h} ${hour < 12 ? "AM" : "PM"}`;
  }
  var WEEKDAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  function weekday(date) {
    const [y, m, d] = date.split("-").map(Number);
    return WEEKDAYS[new Date(Date.UTC(y, m - 1, d)).getUTCDay()];
  }
  function toForecast(body) {
    const now = body.current.time;
    const nowHour = now.slice(0, 13);
    let start = body.hourly.time.findIndex((t) => t.slice(0, 13) > nowHour);
    if (start < 0)
      start = body.hourly.time.length;
    const hours = [];
    for (let i = start;i < body.hourly.time.length && hours.length < HOURS_SHOWN; i++) {
      hours.push({ time: body.hourly.time[i], temperature: body.hourly.temperature_2m[i], code: body.hourly.weather_code[i], day: body.hourly.is_day[i] === 1 });
    }
    const today = now.slice(0, 10);
    let first = body.daily.time.indexOf(today);
    if (first < 0)
      first = 0;
    const days = [];
    for (let i = first;i < body.daily.time.length && days.length < DAYS_SHOWN; i++) {
      days.push({
        date: body.daily.time[i],
        today: i === first,
        code: body.daily.weather_code[i],
        high: body.daily.temperature_2m_max[i],
        low: body.daily.temperature_2m_min[i]
      });
    }
    const temperature = body.current.temperature_2m;
    const todayRange = days[0] ?? { high: temperature, low: temperature };
    return {
      temperature,
      code: body.current.weather_code,
      day: body.current.is_day === 1,
      high: Math.max(todayRange.high, temperature),
      low: Math.min(todayRange.low, temperature),
      hours,
      days
    };
  }
  function isForecast(body) {
    const b = body;
    return !!b?.current && Array.isArray(b.hourly?.time) && Array.isArray(b.daily?.time);
  }
  function forecastURL(place) {
    return `https://api.open-meteo.com/v1/forecast?latitude=${place.latitude.toFixed(3)}&longitude=${place.longitude.toFixed(3)}` + "&current=temperature_2m,weather_code,is_day" + "&hourly=temperature_2m,weather_code,is_day&forecast_hours=24" + `&daily=weather_code,temperature_2m_max,temperature_2m_min&forecast_days=${DAYS_SHOWN + 1}&timezone=auto`;
  }
  var GEOCODE_URL = "https://geocoding-api.open-meteo.com/v1/search?count=1&name=";
  var IP_LOCATION_URL = "https://get.geojs.io/v1/ip/geo.json";
  function placeFromGeoJS(body) {
    const latitude = Number(body.latitude);
    const longitude = Number(body.longitude);
    if (body.latitude == null || body.longitude == null || !Number.isFinite(latitude) || !Number.isFinite(longitude))
      return null;
    const name = body.city || body.region || body.country || "Your area";
    const region = body.city ? body.region || body.country || "" : body.country || "";
    return { name, region, country: body.country_code ?? "", latitude, longitude, source: "approximate" };
  }
  function placeFromGeocode(body) {
    const hit = body.results?.[0];
    if (!hit)
      return null;
    return {
      name: hit.name,
      region: hit.admin1 ?? hit.country ?? "",
      country: hit.country_code ?? "",
      latitude: hit.latitude,
      longitude: hit.longitude,
      source: "typed"
    };
  }
  function weekRange(days, units) {
    if (days.length === 0)
      return { min: 0, max: 1 };
    const min = Math.min(...days.map((d) => shown(d.low, units)));
    const max = Math.max(...days.map((d) => shown(d.high, units)));
    return { min, max: max === min ? min + 1 : max };
  }
  var SAMPLE_PLACE = { name: "Cupertino", region: "California", country: "US", latitude: 37.323, longitude: -122.032, source: "approximate" };
  var hours = [
    ["10", 25, 0],
    ["11", 26.7, 1],
    ["12", 27.2, 2],
    ["13", 27.2, 2],
    ["14", 29.4, 0],
    ["15", 31.1, 0]
  ];
  var days = [
    ["2026-06-05", 0, 23.9, 15],
    ["2026-06-06", 1, 26, 14],
    ["2026-06-07", 2, 24, 13],
    ["2026-06-08", 3, 21, 12],
    ["2026-06-09", 61, 18, 11],
    ["2026-06-10", 0, 22, 12]
  ];
  var SAMPLE_FORECAST = {
    temperature: 21.1,
    code: 0,
    day: true,
    high: 23.9,
    low: 15,
    hours: hours.map(([h, temperature, code]) => ({ time: `2026-06-05T${h}:00`, temperature, code, day: true })),
    days: days.map(([date, code, high, low], i) => ({ date, today: i === 0, code, high, low }))
  };
  var REUSE_MS = 10 * 60000;
  var REFRESH_MS = 15 * 60000;
  var IP_PLACE_MS = 6 * 60 * 60000;
  var STORE_READING = "reading";
  var STORE_IP_PLACE = "ip-place";
  var t = (key, fallback, params) => cmux.t(key, fallback, params);
  var [reading, setReading] = signal(null);
  var [problem, setProblem] = signal(null);
  var typedPlace = (s) => String(s.place ?? "").trim();
  var keyOf = (s) => typedPlace(s).toLowerCase();
  function explain(error) {
    const e = error;
    if (e?.code === "scope.missing")
      return t("problem.network", "Allow network access for Weather in Settings > Apps.");
    return e?.message ?? String(error);
  }
  async function getJSON(url) {
    const response = await cmux.net.fetch(url);
    if (!response.ok)
      throw new Error(t("problem.status", "The weather service answered {status}.", { status: response.status }));
    return response.json();
  }
  async function locate(name) {
    if (name) {
      const place = placeFromGeocode(await getJSON(GEOCODE_URL + encodeURIComponent(name)));
      if (!place)
        throw new Error(t("problem.noPlace", "No place called {name}.", { name }));
      return place;
    }
    const kept = await cmux.storage.get(STORE_IP_PLACE).catch(() => null);
    if (kept && Date.now() - kept.at < IP_PLACE_MS)
      return kept.place;
    const place = placeFromGeoJS(await getJSON(IP_LOCATION_URL));
    if (!place)
      throw new Error(t("problem.noLocation", "Couldn't tell where you are. Type a place in Settings > Apps > Weather."));
    cmux.storage.set(STORE_IP_PLACE, { place, at: Date.now() }).catch(() => {
      return;
    });
    return place;
  }
  var restored = null;
  function restore() {
    restored ??= cmux.storage.get(STORE_READING).then((kept) => {
      if (kept?.forecast && !reading())
        setReading(kept);
    }).catch(() => {
      return;
    });
    return restored;
  }
  var inflight = new Map;
  function load(settings, force = false) {
    const key = keyOf(settings);
    const running = inflight.get(key);
    if (running)
      return running;
    const job = (async () => {
      await restore();
      const last = reading();
      if (!force && last?.key === key && Date.now() - last.at < REUSE_MS)
        return;
      try {
        const place = last?.key === key ? last.place : await locate(typedPlace(settings));
        const body = await getJSON(forecastURL(place));
        if (!isForecast(body))
          throw new Error(t("problem.shape", "The weather service sent an answer Weather can't read."));
        const next = { key, place, forecast: toForecast(body), at: Date.now() };
        setReading(next);
        setProblem(null);
        cmux.storage.set(STORE_READING, next).catch(() => {
          return;
        });
      } catch (error) {
        setProblem(explain(error));
      } finally {
        inflight.delete(key);
      }
    })();
    inflight.set(key, job);
    return job;
  }
  var degrees = (celsius, look) => `${shown(celsius, look.units)}°`;
  function symbol(name, size, look) {
    const color = symbolColor(name);
    const icon = Icon(name).size(size).font(size).color(look.sky || color !== "#FFFFFF" ? color : look.text);
    return look.sky ? icon.symbolRendering("multicolor") : icon;
  }
  function header(r, look, big) {
    return VStack({ spacing: 0 }, [
      HStack({ spacing: 3 }, [
        Text(r.place.name).font(15).weight("semibold").color(look.text).lineLimit(1),
        r.place.source === "approximate" ? Icon("location.fill").size(10).font(10).color(look.text) : null
      ]),
      Text(degrees(r.forecast.temperature, look)).font(big).weight("regular").color(look.text).lineLimit(1)
    ]);
  }
  function conditionLines(r, look, alignment) {
    const c = describe(r.forecast.code, r.forecast.day);
    return VStack({ spacing: 2, alignment }, [
      symbol(c.symbol, 16, look),
      Text(t(`condition.${c.text}`, c.text)).font(13).weight("semibold").color(look.text).lineLimit(1),
      Text(t("highLow", "H:{high} L:{low}", { high: degrees(r.forecast.high, look), low: degrees(r.forecast.low, look) })).font(13).weight("semibold").color(look.text).lineLimit(1)
    ]);
  }
  function hourColumn(h, look) {
    return VStack({ spacing: 5, alignment: "center" }, [
      Text(hourLabel(h.time, look.units.twelveHour)).font(11).weight("semibold").color(look.secondary).lineLimit(1),
      symbol(describe(h.code, h.day).symbol, 18, look),
      Text(degrees(h.temperature, look)).font(14).weight("semibold").color(look.text).lineLimit(1)
    ]).frame({ maxWidth: "infinity" });
  }
  function hourStrip(r, look) {
    return HStack({ spacing: 0 }, r.forecast.hours.flatMap((h, i) => i === 0 ? [hourColumn(h, look)] : [Spacer(), hourColumn(h, look)]));
  }
  var BAR_WIDTH = 72;
  function rangeBar(d, span, look) {
    const scale = BAR_WIDTH / (span.max - span.min);
    const from = Math.max(0, Math.round((shown(d.low, look.units) - span.min) * scale));
    const to = Math.min(BAR_WIDTH, Math.max(from + 6, Math.round((shown(d.high, look.units) - span.min) * scale)));
    return HStack({ spacing: 0 }, [
      HStack([]).frame({ width: from, height: 4 }),
      HStack([]).frame({ width: to - from, height: 4 }).background(look.sky ? "#FFD60A" : cmux.theme.accent).cornerRadius(2),
      Spacer()
    ]).frame({ width: BAR_WIDTH, height: 4 }).background(look.sky ? "#FFFFFF33" : cmux.theme.separator).cornerRadius(2);
  }
  function dayRow(d, span, look) {
    const name = d.today ? t("today", "Today") : t(`weekday.${weekday(d.date)}`, weekday(d.date));
    return HStack({ spacing: 8 }, [
      Text(name).font(14).weight("semibold").color(look.text).lineLimit(1).frame({ width: 48 }),
      symbol(describe(d.code, true).symbol, 16, look).frame({ width: 24 }),
      Spacer(),
      Text(degrees(d.low, look)).font(14).weight("semibold").color(look.secondary).frame({ width: 32 }),
      rangeBar(d, span, look),
      Text(degrees(d.high, look)).font(14).weight("semibold").color(look.text).frame({ width: 32 })
    ]);
  }
  function small(r, look) {
    return VStack({ spacing: 0 }, [header(r, look, 44), Spacer(), conditionLines(r, look, "leading")]);
  }
  function top(r, look) {
    return HStack({ spacing: 8 }, [header(r, look, 40), Spacer(), conditionLines(r, look, "trailing")]);
  }
  function medium(r, look) {
    return VStack({ spacing: 0 }, [top(r, look), Spacer(), hourStrip(r, look)]);
  }
  function large(r, look) {
    const span = weekRange(r.forecast.days, look.units);
    return VStack({ spacing: 10 }, [
      top(r, look),
      hourStrip(r, look),
      HStack([]).frame({ height: 1, maxWidth: "infinity" }).background(look.sky ? "#FFFFFF40" : cmux.theme.separator),
      VStack({ spacing: 6 }, r.forecast.days.map((d) => dayRow(d, span, look))),
      Spacer()
    ]);
  }
  function waiting(look, message) {
    return VStack({ spacing: 4 }, [
      Text(t("title", "Weather")).font(15).weight("semibold").color(look.text),
      Text("--°").font(44).weight("light").color(look.text),
      Spacer(),
      Text(message ?? t("loading", "Finding the weather near you…")).font(12).weight("medium").color(look.secondary).lineLimit(3)
    ]);
  }
  var drawWeather = widget((ctx = {}) => {
    const size = ctx.size ?? "small";
    const preview = ctx.preview === true;
    const settings = computed(() => ({ ...cmux.app.settings(), ...ctx.settings ?? {} }));
    if (!ctx.now && !preview)
      cmux.timer.every(REFRESH_MS, () => void load(settings()));
    let seen = null;
    const watchKey = () => {
      if (preview)
        return null;
      const key = `${keyOf(settings())}|${ctx.now?.() ?? 0}`;
      if (key !== seen) {
        seen = key;
        load(settings());
      }
      return null;
    };
    const shownReading = computed(() => preview ? { key: keyOf(settings()), place: SAMPLE_PLACE, forecast: SAMPLE_FORECAST, at: 0 } : reading());
    const look = computed(() => {
      const s = settings();
      const units = unitsFor(ctx.locale || cmux.app.locale || "en", s.units, shownReading()?.place.country ?? "");
      return s.look === "plain" ? { sky: false, text: cmux.theme.text.primary, secondary: cmux.theme.text.secondary, units } : { sky: true, text: "#FFFFFF", secondary: "#FFFFFF", units };
    });
    const sky = computed(() => {
      if (!look().sky)
        return null;
      const r = shownReading();
      return linearGradient(SKY_GRADIENTS[r ? skyFor(r.forecast.code, r.forecast.day) : "clear-day"], 180);
    });
    return VStack({ spacing: 0 }, [
      watchKey,
      () => {
        const r = shownReading();
        const l = look();
        if (!r || r.key !== keyOf(settings()))
          return waiting(l, problem());
        if (size === "large")
          return large(r, l);
        if (size === "medium")
          return medium(r, l);
        return small(r, l);
      }
    ]).padding(ctx.place === "sidebar" ? WIDGET_INSET.sidebar : WIDGET_INSET.newtab).frame({ maxWidth: "infinity", maxHeight: "infinity" }).background(sky).contextMenu(() => preview ? [] : [Button(t("refresh", "Refresh weather"), () => load(settings(), true))]);
  });
  function renderWeather(ctx) {
    return drawWeather(ctx);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
