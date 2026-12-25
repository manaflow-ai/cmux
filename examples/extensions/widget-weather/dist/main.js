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
    describe: () => describe,
    forecastFrom: () => forecastFrom,
    forecastURL: () => forecastURL,
    renderWeather: () => renderWeather,
    sizeOf: () => sizeOf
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
  var REFRESH_MS = 15 * 60000;
  var REUSE_MS = 10 * 60000;
  var WEEKDAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  function sizeOf(setting) {
    return SIZES.includes(setting) ? setting : "small";
  }
  function describe(code, day) {
    if (code === 0)
      return { text: day ? "Sunny" : "Clear", glyph: day ? "☀️" : "\uD83C\uDF19" };
    if (code <= 2)
      return { text: "Partly Cloudy", glyph: day ? "⛅️" : "☁️" };
    if (code === 3)
      return { text: "Cloudy", glyph: "☁️" };
    if (code <= 48)
      return { text: "Foggy", glyph: "\uD83C\uDF2B️" };
    if (code <= 57)
      return { text: "Drizzle", glyph: "\uD83C\uDF26️" };
    if (code <= 67)
      return { text: "Rain", glyph: "\uD83C\uDF27️" };
    if (code <= 77)
      return { text: "Snow", glyph: "\uD83C\uDF28️" };
    if (code <= 82)
      return { text: "Showers", glyph: "\uD83C\uDF27️" };
    if (code <= 86)
      return { text: "Snow Showers", glyph: "\uD83C\uDF28️" };
    return { text: "Thunderstorms", glyph: "⛈️" };
  }
  function hourLabel(iso) {
    const h = Number(iso.slice(11, 13));
    return `${h % 12 || 12}${h < 12 ? "AM" : "PM"}`;
  }
  function dayLabel(iso, index) {
    if (index === 0)
      return "Today";
    const [y, m, d] = iso.split("-").map(Number);
    return WEEKDAYS[new Date(Date.UTC(y, m - 1, d)).getUTCDay()];
  }
  function forecastFrom(body) {
    const hour = body.current.time.slice(0, 13);
    let start = body.hourly.time.findIndex((t) => t.slice(0, 13) === hour);
    if (start < 0)
      start = 0;
    const hours = [];
    for (let i = start;i < Math.min(start + 6, body.hourly.time.length); i++) {
      hours.push({
        label: i === start ? "Now" : hourLabel(body.hourly.time[i]),
        code: body.hourly.weather_code[i],
        day: body.hourly.is_day[i] === 1,
        temperature: Math.round(body.hourly.temperature_2m[i])
      });
    }
    const days = body.daily.time.slice(0, 6).map((t, i) => ({
      label: dayLabel(t, i),
      code: body.daily.weather_code[i],
      high: Math.round(body.daily.temperature_2m_max[i]),
      low: Math.round(body.daily.temperature_2m_min[i])
    }));
    return {
      temperature: Math.round(body.current.temperature_2m),
      feelsLike: Math.round(body.current.apparent_temperature),
      code: body.current.weather_code,
      day: body.current.is_day === 1,
      high: days[0]?.high ?? Math.round(body.current.temperature_2m),
      low: days[0]?.low ?? Math.round(body.current.temperature_2m),
      hours,
      days
    };
  }
  var [reading, setReading] = signal(null);
  var [problem, setProblem] = signal(null);
  var [busy, setBusy] = signal(false);
  var [typed, setTyped] = signal(null);
  var [draft, setDraft] = signal("");
  var setting = (name) => String(cmux.app.settings()[name] ?? "").trim();
  var placeName = computed(() => typed() ?? setting("place"));
  var fahrenheit = computed(() => setting("units") === "fahrenheit");
  function explain(error) {
    const e = error;
    if (e?.code === "scope.missing")
      return "Turn on network access for Weather widget in Settings > Apps.";
    return e?.message ?? String(error);
  }
  async function getJSON(url) {
    const response = await cmux.net.fetch(url);
    if (!response.ok)
      throw new Error(`Open-Meteo answered ${response.status}`);
    return response.json();
  }
  async function locate(name) {
    const body = await getJSON(`https://geocoding-api.open-meteo.com/v1/search?count=1&name=${encodeURIComponent(name)}`);
    const hit = body.results?.[0];
    if (!hit)
      throw new Error(`No place called ${name}`);
    return { name: hit.name, latitude: hit.latitude, longitude: hit.longitude };
  }
  function forecastURL(place, inFahrenheit) {
    return `https://api.open-meteo.com/v1/forecast?latitude=${place.latitude}&longitude=${place.longitude}` + "&current=temperature_2m,apparent_temperature,weather_code,is_day" + "&hourly=temperature_2m,weather_code,is_day" + "&daily=weather_code,temperature_2m_max,temperature_2m_min" + `&timezone=auto&forecast_days=7${inFahrenheit ? "&temperature_unit=fahrenheit" : ""}`;
  }
  var located = null;
  var inflight = null;
  function load(force = false) {
    const name = placeName();
    if (!name)
      return Promise.resolve();
    const key = `${name.toLowerCase()}|${fahrenheit() ? "f" : "c"}`;
    const last = reading();
    if (!force && last?.key === key && Date.now() - last.at < REUSE_MS)
      return Promise.resolve();
    if (inflight)
      return inflight;
    const inFahrenheit = fahrenheit();
    setBusy(true);
    inflight = (async () => {
      try {
        const place = located?.name === name ? located.place : await locate(name);
        located = { name, place };
        const forecast = forecastFrom(await getJSON(forecastURL(place, inFahrenheit)));
        if (placeName() !== name)
          return;
        setReading({ key, place, forecast, at: Date.now() });
        setProblem(null);
      } catch (error) {
        if (placeName() === name)
          setProblem(explain(error));
      } finally {
        inflight = null;
        setBusy(false);
      }
    })();
    return inflight;
  }
  async function choose(text) {
    const name = text.trim();
    if (!name)
      return;
    setTyped(name);
    setDraft("");
    setReading(null);
    cmux.app.settings.set({ place: name }).catch((error) => setProblem(explain(error)));
    await load(true);
  }
  function changePlace() {
    setTyped("");
    setReading(null);
    setProblem(null);
    cmux.app.settings.set({ place: "" }).catch(() => {
      return;
    });
  }
  function sizeMenu(current) {
    const pick = (size, title) => Button(current() === size ? `✓ ${title}` : title, () => void cmux.app.settings.set({ size }).catch(() => {
      return;
    }));
    return Menu("Size", [pick("small", "Small"), pick("medium", "Medium"), pick("large", "Large")]);
  }
  var secondary = cmux.theme.text.secondary;
  function now(r, wide) {
    const f = r.forecast;
    const sky = describe(f.code, f.day);
    const range = Text(`H:${f.high}°  L:${f.low}°`).font("caption").color(secondary);
    const head = VStack({ spacing: 0, alignment: "leading" }, [
      Text(r.place.name).font("headline").lineLimit(1),
      Text(`${f.temperature}°`).font("largeTitle").weight("light")
    ]);
    const sideways = VStack({ spacing: 2, alignment: wide ? "trailing" : "leading" }, [
      Text(sky.glyph).font("title2"),
      Text(sky.text).font("caption").weight("medium").lineLimit(1),
      range
    ]);
    return wide ? HStack({ spacing: 8 }, [head, Spacer(), sideways]) : VStack({ spacing: 4, alignment: "leading" }, [head, sideways]);
  }
  function hours(f) {
    const columns = [];
    f.hours.forEach((h, i) => {
      if (i > 0)
        columns.push(Spacer());
      columns.push(VStack({ spacing: 4, alignment: "center" }, [
        Text(h.label).font("caption2").color(secondary),
        Text(describe(h.code, h.day).glyph).font("body"),
        Text(`${h.temperature}°`).font("caption").weight("medium")
      ]));
    });
    return HStack({ spacing: 0 }, columns);
  }
  function days(f) {
    return VStack({ spacing: 6 }, [
      ForEach({ items: () => f.days, key: (d) => d.label }, (d) => HStack({ spacing: 8 }, [
        Text(() => d().label).font("subheadline").weight("medium").frame({ width: 48 }),
        Text(() => describe(d().code, true).glyph).font("body"),
        Spacer(),
        Text(() => `${d().low}°`).font("subheadline").color(secondary),
        Text(() => `${d().high}°`).font("subheadline").weight("medium")
      ]))
    ]);
  }
  function renderWeather() {
    cmux.timer.every(REFRESH_MS, () => void load());
    const size = computed(() => sizeOf(cmux.app.settings().size));
    const key = computed(() => `${placeName()}|${fahrenheit()}`);
    let seen = "";
    const watchKey = () => {
      if (key() !== seen) {
        seen = key();
        load();
      }
      return null;
    };
    return Panel({ style: "card", spacing: 10 }, [
      watchKey,
      () => {
        if (!placeName()) {
          return VStack({ spacing: 6, alignment: "leading" }, [
            Text("⛅️ Weather").font("headline"),
            TextField(draft, { placeholder: "Your city", onEdit: setDraft, onSubmit: choose })
          ]);
        }
        const r = reading();
        if (!r)
          return busy() ? Text(`Reading the weather for ${placeName()}…`).font("caption").color(secondary) : null;
        const s = size();
        if (s === "small")
          return now(r, false);
        if (s === "medium")
          return VStack({ spacing: 10 }, [now(r, true), hours(r.forecast)]);
        return VStack({ spacing: 10 }, [now(r, true), hours(r.forecast), days(r.forecast)]);
      },
      () => problem() ? Row({ title: "Couldn't read the weather", subtitle: problem(), symbol: "exclamationmark.triangle", tint: cmux.theme.warning }).onTap(() => load(true)) : null
    ]).contextMenu(() => [sizeMenu(size), ...placeName() ? [Button("Refresh", () => load(true)), Button("Change place", changePlace)] : []]);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
