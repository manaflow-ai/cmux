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
    renderWeather: () => renderWeather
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
  var REFRESH_MS = 15 * 60000;
  var REUSE_MS = 10 * 60000;
  function describe(code, day) {
    if (code === 0)
      return { text: "Clear", symbol: day ? "sun.max" : "moon.stars" };
    if (code <= 2)
      return { text: "Partly cloudy", symbol: day ? "cloud.sun" : "cloud.moon" };
    if (code === 3)
      return { text: "Overcast", symbol: "cloud" };
    if (code <= 48)
      return { text: "Fog", symbol: "cloud.fog" };
    if (code <= 57)
      return { text: "Drizzle", symbol: "cloud.drizzle" };
    if (code <= 67)
      return { text: "Rain", symbol: "cloud.rain" };
    if (code <= 77)
      return { text: "Snow", symbol: "cloud.snow" };
    if (code <= 82)
      return { text: "Showers", symbol: "cloud.heavyrain" };
    if (code <= 86)
      return { text: "Snow showers", symbol: "cloud.snow" };
    return { text: "Thunderstorm", symbol: "cloud.bolt.rain" };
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
      return "Turn on network access for Weather in Settings > Apps.";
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
    return { name: hit.name, region: hit.admin1 ?? hit.country ?? "", latitude: hit.latitude, longitude: hit.longitude };
  }
  async function forecast(place, inFahrenheit) {
    const units = inFahrenheit ? "&temperature_unit=fahrenheit&wind_speed_unit=mph" : "";
    const body = await getJSON(`https://api.open-meteo.com/v1/forecast?latitude=${place.latitude}&longitude=${place.longitude}` + "&current=temperature_2m,apparent_temperature,weather_code,wind_speed_10m,is_day" + `&daily=temperature_2m_max,temperature_2m_min&timezone=auto&forecast_days=1${units}`);
    return {
      temperature: Math.round(body.current.temperature_2m),
      feelsLike: Math.round(body.current.apparent_temperature),
      code: body.current.weather_code,
      wind: Math.round(body.current.wind_speed_10m),
      day: body.current.is_day === 1,
      high: Math.round(body.daily.temperature_2m_max[0]),
      low: Math.round(body.daily.temperature_2m_min[0])
    };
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
        const now = await forecast(place, inFahrenheit);
        if (placeName() !== name)
          return;
        setReading({ key, place, now, at: Date.now() });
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
  function conditions(r) {
    const d = describe(r.now.code, r.now.day);
    const unit = r.key.endsWith("|f") ? "mph" : "km/h";
    return VStack({ spacing: 2 }, [
      HStack({ spacing: 6 }, [
        Icon(d.symbol).font("title2"),
        Text(`${r.now.temperature}°`).font("title").weight("semibold"),
        Spacer(),
        VStack({ spacing: 0 }, [Text(r.place.name).font("headline").lineLimit(1), Text(r.place.region).font("caption").color(cmux.theme.text.secondary).lineLimit(1)])
      ]),
      Text(`${d.text} · feels like ${r.now.feelsLike}°`).color(cmux.theme.text.secondary).lineLimit(1),
      Text(`High ${r.now.high}° · low ${r.now.low}° · wind ${r.now.wind} ${unit}`).font("caption").color(cmux.theme.text.secondary).lineLimit(1)
    ]);
  }
  function renderWeather() {
    cmux.timer.every(REFRESH_MS, () => void load());
    const key = computed(() => `${placeName()}|${fahrenheit()}`);
    let seen = "";
    const watchKey = () => {
      if (key() !== seen) {
        seen = key();
        load();
      }
      return null;
    };
    return VStack({ spacing: 4 }, [
      watchKey,
      () => {
        if (!placeName()) {
          return VStack({ spacing: 4 }, [
            Text("Where are you?").font("headline"),
            TextField(draft, { placeholder: "A city, for the weather", onEdit: setDraft, onSubmit: choose })
          ]);
        }
        const r = reading();
        if (r)
          return conditions(r);
        if (busy())
          return EmptyState({ title: `Reading the weather for ${placeName()}…`, symbol: "cloud.sun" });
        return null;
      },
      () => problem() ? Row({ title: "Couldn't read the weather", subtitle: problem(), symbol: "exclamationmark.triangle", tint: cmux.theme.warning }).onTap(() => load(true)) : null
    ]).contextMenu(() => placeName() ? [Button("Refresh weather", () => load(true)), Button("Change place", changePlace)] : []);
  }
  globalThis.__cmuxAppExports = { ...exports_main };
})();
