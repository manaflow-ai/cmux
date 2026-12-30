use super::*;

fn base() -> Value {
    json!({
        "id": "grain-silk",
        "name": "Grain and Silk",
        "description": "Film grain.",
        "shader": "wallpaper.wgsl",
        "fps": 30,
        "scale": 0.5,
        "interactive": true,
        "params": [{ "name": "speed", "title": "Speed", "default": 0.4, "min": 0, "max": 2 }],
        "still": { "time": 14.0, "pointer": [0.62, 0.42] },
        "variants": [{ "name": "Cobalt", "accent": "#3D7BFF", "params": { "speed": 1 }, "themes": ["dark"] }]
    })
}

fn refuse(edit: impl FnOnce(&mut Value)) -> ManifestError {
    let mut v = base();
    edit(&mut v);
    match Manifest::from_value(&v) {
        Ok(m) => panic!("accepted {m:?}"),
        Err(e) => e,
    }
}

#[test]
fn the_spec_example_parses() {
    let m = Manifest::from_value(&base()).unwrap();
    assert_eq!(m.id, "grain-silk");
    assert_eq!(m.fps, 30);
    assert_eq!(m.params.len(), 1);
    assert_eq!(m.still.pointer, [0.62, 0.42]);
    assert_eq!(m.variants[0].params["speed"], 1.0);
    let back = Manifest::from_value(&m.to_json()).unwrap();
    assert_eq!(back.id, m.id);
    assert_eq!(back.params[0].title.as_deref(), Some("Speed"));
    // `agents` is optional and off unless the program asks for it.
    assert!(!m.agents);
    let mut v = base();
    v["agents"] = json!(true);
    let m = Manifest::from_value(&v).unwrap();
    assert!(m.agents);
    assert!(Manifest::from_value(&m.to_json()).unwrap().agents);
}

#[test]
fn decimal_endpoints_are_in_range() {
    // 0.1 and 0.3 are not exact in f32: a default or variant value at a decimal limit is valid.
    let mut v = base();
    v["params"][0] = json!({ "name": "speed", "default": 0.1, "min": 0.1, "max": 0.3 });
    v["variants"][0]["params"] = json!({ "speed": 0.3 });
    let m = Manifest::from_value(&v).unwrap();
    assert_eq!((m.params[0].min, m.params[0].max, m.params[0].default), (0.1, 0.3, 0.1));
    v["variants"][0]["params"] = json!({ "speed": 0.1 });
    Manifest::from_value(&v).unwrap();
    v["variants"][0]["params"] = json!({ "speed": 0.31 });
    assert_eq!(Manifest::from_value(&v).unwrap_err().kind, ManifestErrorKind::OutOfRange);
}

#[test]
fn idle_after_is_optional_and_round_trips() {
    let m = Manifest::from_value(&base()).unwrap();
    assert_eq!(m.idle_after, DEFAULT_IDLE_AFTER_S);
    assert_eq!(m.to_json()["idle_after"], json!(20.0));
    let mut v = base();
    v["idle_after"] = json!(2);
    let m = Manifest::from_value(&v).unwrap();
    assert_eq!(m.idle_after, 2.0);
    assert_eq!(Manifest::from_value(&m.to_json()).unwrap(), m);
}

#[test]
fn a_variant_may_carry_its_own_still() {
    let mut v = base();
    v["variants"][0]["still"] = json!({ "time": 3.0, "pointer": [0.2, 0.8] });
    let m = Manifest::from_value(&v).unwrap();
    assert_eq!(m.variants[0].still, Some(Still { time: 3.0, pointer: [0.2, 0.8] }));
    let back = Manifest::from_value(&m.to_json()).unwrap();
    assert_eq!(back.variants[0].still, m.variants[0].still);
    let plain = Manifest::from_value(&base()).unwrap();
    assert_eq!(plain.variants[0].still, None);
    assert_eq!(Manifest::from_value(&plain.to_json()).unwrap(), plain);
    let mut bare = base();
    bare["variants"][0].as_object_mut().unwrap().remove("accent");
    let bare = Manifest::from_value(&bare).unwrap();
    assert_eq!(Manifest::from_value(&bare.to_json()).unwrap(), bare);
    let e = refuse(|v| v["variants"][0]["still"] = json!({ "time": 3.0, "pointer": [0.2, 2] }));
    assert_eq!(e.pointer, "/variants/0/still/pointer/1");
}

#[test]
fn params_and_variants_are_optional() {
    let e = Manifest::from_value(&{
        let mut v = base();
        let o = v.as_object_mut().unwrap();
        o.remove("params");
        o.remove("variants");
        v
    })
    .unwrap();
    assert!(e.params.is_empty());
    assert_eq!(e.param_values(&BTreeMap::new()), [0.0; 8]);
}

#[test]
fn param_values_take_overrides_clamped() {
    let m = Manifest::from_value(&base()).unwrap();
    let mut o = BTreeMap::new();
    assert_eq!(m.param_values(&o)[0], 0.4);
    o.insert("speed".to_string(), 9.0);
    assert_eq!(m.param_values(&o)[0], 2.0);
}

#[test]
fn each_rule_refuses_with_a_pointer() {
    type Edit = Box<dyn FnOnce(&mut Value)>;
    let cases: Vec<(Edit, ManifestErrorKind, &str)> = vec![
        (Box::new(|v| v["id"] = json!("Grain")), ManifestErrorKind::BadFormat, "/id"),
        (Box::new(|v| v["id"] = json!("a--b")), ManifestErrorKind::BadFormat, "/id"),
        (Box::new(|v| v["id"] = json!("-a")), ManifestErrorKind::BadFormat, "/id"),
        (Box::new(|v| v["id"] = json!(3)), ManifestErrorKind::WrongType, "/id"),
        (
            Box::new(|v| {
                v.as_object_mut().unwrap().remove("name");
            }),
            ManifestErrorKind::Missing,
            "",
        ),
        (Box::new(|v| v["name"] = json!("")), ManifestErrorKind::OutOfRange, "/name"),
        (Box::new(|v| v["extra"] = json!(1)), ManifestErrorKind::UnknownKey, "/extra"),
        (Box::new(|v| v["shader"] = json!("../x.wgsl")), ManifestErrorKind::BadFormat, "/shader"),
        (Box::new(|v| v["shader"] = json!("/x.wgsl")), ManifestErrorKind::BadFormat, "/shader"),
        (Box::new(|v| v["shader"] = json!("x.metal")), ManifestErrorKind::BadFormat, "/shader"),
        (Box::new(|v| v["fps"] = json!(0)), ManifestErrorKind::OutOfRange, "/fps"),
        (Box::new(|v| v["fps"] = json!(61)), ManifestErrorKind::OutOfRange, "/fps"),
        (Box::new(|v| v["fps"] = json!(29.5)), ManifestErrorKind::WrongType, "/fps"),
        (Box::new(|v| v["scale"] = json!(0.2)), ManifestErrorKind::OutOfRange, "/scale"),
        (Box::new(|v| v["scale"] = json!(1.5)), ManifestErrorKind::OutOfRange, "/scale"),
        (Box::new(|v| v["interactive"] = json!(1)), ManifestErrorKind::WrongType, "/interactive"),
        (Box::new(|v| v["agents"] = json!("yes")), ManifestErrorKind::WrongType, "/agents"),
        (Box::new(|v| v["idle_after"] = json!(0.5)), ManifestErrorKind::OutOfRange, "/idle_after"),
        (Box::new(|v| v["idle_after"] = json!(21)), ManifestErrorKind::OutOfRange, "/idle_after"),
        (Box::new(|v| v["idle_after"] = json!("2")), ManifestErrorKind::WrongType, "/idle_after"),
        (
            Box::new(|v| {
                v["params"] = json!(
                    (0..9)
                        .map(|i| json!({"name": format!("p{i}"), "default": 0, "min": 0, "max": 1}))
                        .collect::<Vec<_>>()
                );
            }),
            ManifestErrorKind::OutOfRange,
            "/params",
        ),
        (
            Box::new(|v| v["params"][0]["default"] = json!(3)),
            ManifestErrorKind::OutOfRange,
            "/params/0/default",
        ),
        (
            Box::new(|v| v["params"][0]["max"] = json!(-1)),
            ManifestErrorKind::OutOfRange,
            "/params/0/max",
        ),
        (
            Box::new(|v| v["params"][0]["name"] = json!("Speed")),
            ManifestErrorKind::BadFormat,
            "/params/0/name",
        ),
        (
            Box::new(
                |v| v["params"] = json!([{"name": "a", "default": 0, "min": 0, "max": 1}, {"name": "a", "default": 0, "min": 0, "max": 1}]),
            ),
            ManifestErrorKind::Duplicate,
            "/params/1/name",
        ),
        (
            Box::new(|v| v["still"]["pointer"] = json!([0.5])),
            ManifestErrorKind::OutOfRange,
            "/still/pointer",
        ),
        (
            Box::new(|v| v["still"]["pointer"] = json!([0.5, 2])),
            ManifestErrorKind::OutOfRange,
            "/still/pointer/1",
        ),
        (
            Box::new(|v| v["still"]["time"] = json!(-1)),
            ManifestErrorKind::OutOfRange,
            "/still/time",
        ),
        (
            Box::new(|v| v["variants"][0]["accent"] = json!("blue")),
            ManifestErrorKind::BadFormat,
            "/variants/0/accent",
        ),
        (
            Box::new(|v| v["variants"][0]["params"] = json!({"x": 1})),
            ManifestErrorKind::UnknownKey,
            "/variants/0/params/x",
        ),
        (
            Box::new(|v| v["variants"][0]["params"] = json!({"speed": 5})),
            ManifestErrorKind::OutOfRange,
            "/variants/0/params/speed",
        ),
        (
            Box::new(|v| v["variants"][0]["themes"] = json!(["sepia"])),
            ManifestErrorKind::BadFormat,
            "/variants/0/themes/0",
        ),
        (
            Box::new(|v| v["variants"][0]["themes"] = json!([])),
            ManifestErrorKind::OutOfRange,
            "/variants/0/themes",
        ),
    ];
    for (i, (edit, kind, pointer)) in cases.into_iter().enumerate() {
        let e = refuse(edit);
        assert_eq!((e.kind, e.pointer.as_str()), (kind, pointer), "case {i}: {e}");
    }
}

#[test]
fn not_json_and_too_large_are_refused() {
    assert_eq!(Manifest::parse(b"{").unwrap_err().kind, ManifestErrorKind::NotJson);
    let big = vec![b' '; MAX_MANIFEST_BYTES + 1];
    assert_eq!(Manifest::parse(&big).unwrap_err().kind, ManifestErrorKind::NotJson);
    assert_eq!(Manifest::parse(b"[]").unwrap_err().kind, ManifestErrorKind::WrongType);
}

// ── Differential parity & interleaved release benchmarks ────────────────────

mod perf_parity {
    use super::*;

    fn fnv1a_update(mut h: u64, bytes: &[u8]) -> u64 {
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        h
    }

    fn hash_manifest(m: &Manifest) -> u64 {
        let mut h = 0xcbf2_9ce4_8422_2325_u64;
        for s in [
            m.id.as_str(),
            m.name.as_str(),
            m.description.as_str(),
            m.shader.as_str(),
            m.scene.as_deref().unwrap_or(""),
            m.lottie.as_deref().unwrap_or(""),
            m.pack.as_deref().unwrap_or(""),
        ] {
            h = fnv1a_update(h, s.as_bytes());
            h = fnv1a_update(h, &[0xff]);
        }
        h = fnv1a_update(h, &m.fps.to_le_bytes());
        h = fnv1a_update(h, &m.scale.to_bits().to_le_bytes());
        h = fnv1a_update(h, &[u8::from(m.interactive), u8::from(m.agents)]);
        h = fnv1a_update(h, &m.idle_after.to_bits().to_le_bytes());
        h = fnv1a_update(h, &m.still.time.to_bits().to_le_bytes());
        h = fnv1a_update(h, &m.still.pointer[0].to_bits().to_le_bytes());
        h = fnv1a_update(h, &m.still.pointer[1].to_bits().to_le_bytes());
        for p in &m.params {
            h = fnv1a_update(h, p.name.as_bytes());
            h = fnv1a_update(h, p.title.as_deref().unwrap_or("").as_bytes());
            h = fnv1a_update(h, &p.default.to_bits().to_le_bytes());
            h = fnv1a_update(h, &p.min.to_bits().to_le_bytes());
            h = fnv1a_update(h, &p.max.to_bits().to_le_bytes());
        }
        for v in &m.variants {
            h = fnv1a_update(h, v.name.as_bytes());
            h = fnv1a_update(h, v.accent.as_deref().unwrap_or("").as_bytes());
            for (k, val) in &v.params {
                h = fnv1a_update(h, k.as_bytes());
                h = fnv1a_update(h, &val.to_bits().to_le_bytes());
            }
            for t in &v.themes {
                h = fnv1a_update(h, t.as_bytes());
            }
            if let Some(s) = v.still {
                h = fnv1a_update(h, &s.time.to_bits().to_le_bytes());
                h = fnv1a_update(h, &s.pointer[0].to_bits().to_le_bytes());
                h = fnv1a_update(h, &s.pointer[1].to_bits().to_le_bytes());
            }
        }
        h
    }

    fn before_parse_via_dom(json: &[u8]) -> Result<Manifest> {
        if json.len() > MAX_MANIFEST_BYTES {
            return Err(err(
                ManifestErrorKind::NotJson,
                "",
                format!("wallpaper.json is larger than {} KiB", MAX_MANIFEST_BYTES / 1024),
            ));
        }
        let v: Value = serde_json::from_slice(json)
            .map_err(|e| err(ManifestErrorKind::NotJson, "", format!("not JSON: {e}")))?;
        before_from_value(&v)
    }

    fn before_from_value(v: &Value) -> Result<Manifest> {
        let o = object(v, "")?;
        only_keys(
            o,
            "",
            &[
                "id",
                "name",
                "description",
                "shader",
                "scene",
                "lottie",
                "pack",
                "fps",
                "scale",
                "interactive",
                "agents",
                "idle_after",
                "params",
                "still",
                "variants",
            ],
        )?;
        let id = required(o, "", "id")?
            .as_str()
            .ok_or_else(|| err(ManifestErrorKind::WrongType, "/id", "must be a string"))?;
        if !is_slug(id) {
            return Err(err(
                ManifestErrorKind::BadFormat,
                "/id",
                format!(
                    "{id:?} is not a slug: lowercase letters, digits and single dashes, starting with a letter, at most {MAX_ID_LEN}"
                ),
            ));
        }
        let name = string(required(o, "", "name")?, "/name", 60)?;
        let description = string(required(o, "", "description")?, "/description", 300)?;
        let source_path = |key: &str, ext: &str| -> Result<Option<String>> {
            let Some(v) = o.get(key) else { return Ok(None) };
            let at = format!("/{key}");
            let path = v.as_str().ok_or_else(|| {
                err(ManifestErrorKind::WrongType, at.as_str(), "must be a string")
            })?;
            if !is_relative_path(path) || !path.ends_with(ext) {
                return Err(err(
                    ManifestErrorKind::BadFormat,
                    at,
                    format!("{path:?} must be a {ext} file inside the wallpaper's folder"),
                ));
            }
            Ok(Some(path.to_string()))
        };
        let shader = source_path("shader", ".wgsl")?;
        let scene = source_path("scene", ".json")?;
        let lottie = source_path("lottie", ".json")?;
        match [&shader, &scene, &lottie].iter().filter(|s| s.is_some()).count() {
            0 => {
                return Err(err(
                    ManifestErrorKind::Missing,
                    "",
                    "shader is required (or scene, or lottie)",
                ));
            }
            1 => {}
            _ => {
                return Err(err(
                    ManifestErrorKind::Duplicate,
                    "",
                    "name only one of shader, scene and lottie",
                ));
            }
        }
        let pack = match o.get("pack") {
            None => None,
            Some(p) => Some(string(p, "/pack", 40)?),
        };
        let fps = required(o, "", "fps")?
            .as_u64()
            .ok_or_else(|| err(ManifestErrorKind::WrongType, "/fps", "must be a whole number"))?;
        if !(1..=60).contains(&fps) {
            return Err(err(ManifestErrorKind::OutOfRange, "/fps", "must be within 1 to 60"));
        }
        let scale = number(required(o, "", "scale")?, "/scale", 0.25, 1.0)?;
        let interactive = required(o, "", "interactive")?.as_bool().ok_or_else(|| {
            err(ManifestErrorKind::WrongType, "/interactive", "must be true or false")
        })?;
        let agents = match o.get("agents") {
            None => false,
            Some(a) => a.as_bool().ok_or_else(|| {
                err(ManifestErrorKind::WrongType, "/agents", "must be true or false")
            })?,
        };
        let idle_after = match o.get("idle_after") {
            None => DEFAULT_IDLE_AFTER_S,
            Some(n) => number(
                n,
                "/idle_after",
                f64::from(MIN_IDLE_AFTER_S),
                f64::from(DEFAULT_IDLE_AFTER_S),
            )?,
        };
        let params = match o.get("params") {
            None => Vec::new(),
            Some(p) => before_parse_params(p)?,
        };
        let still = before_parse_still(required(o, "", "still")?, "/still")?;
        let variants = match o.get("variants") {
            None => Vec::new(),
            Some(p) => before_parse_variants(p, &params)?,
        };
        Ok(Manifest {
            id: id.to_string(),
            name,
            description,
            shader: shader.unwrap_or_default(),
            scene,
            lottie,
            pack,
            fps: u32::try_from(fps).unwrap_or(30),
            scale,
            interactive,
            agents,
            idle_after,
            params,
            still,
            variants,
        })
    }

    fn before_parse_params(v: &Value) -> Result<Vec<Param>> {
        let items = v
            .as_array()
            .ok_or_else(|| err(ManifestErrorKind::WrongType, "/params", "must be an array"))?;
        if items.len() > MAX_PARAMS {
            return Err(err(
                ManifestErrorKind::OutOfRange,
                "/params",
                format!("at most {MAX_PARAMS} params"),
            ));
        }
        let mut out: Vec<Param> = Vec::with_capacity(items.len());
        for (i, item) in items.iter().enumerate() {
            let at = format!("/params/{i}");
            let o = object(item, &at)?;
            only_keys(o, &at, &["name", "title", "default", "min", "max"])?;
            let name_at = format!("{at}/name");
            let name = required(o, &at, "name")?
                .as_str()
                .ok_or_else(|| err(ManifestErrorKind::WrongType, &name_at, "must be a string"))?;
            if !is_param_name(name) {
                return Err(err(
                    ManifestErrorKind::BadFormat,
                    name_at,
                    format!(
                        "{name:?} must start with a lowercase letter and use letters, digits and _ (at most 32)"
                    ),
                ));
            }
            if out.iter().any(|p| p.name == name) {
                return Err(err(
                    ManifestErrorKind::Duplicate,
                    name_at,
                    format!("{name} is declared twice"),
                ));
            }
            let title = match o.get("title") {
                None => None,
                Some(t) => Some(string(t, &format!("{at}/title"), 60)?),
            };
            let wide = f64::from(f32::MAX);
            let min = number(required(o, &at, "min")?, &format!("{at}/min"), -wide, wide)?;
            let max = number(required(o, &at, "max")?, &format!("{at}/max"), f64::from(min), wide)?;
            let default = number(
                required(o, &at, "default")?,
                &format!("{at}/default"),
                f64::from(min),
                f64::from(max),
            )?;
            out.push(Param { name: name.to_string(), title, default, min, max });
        }
        Ok(out)
    }

    fn before_parse_still(v: &Value, at: &str) -> Result<Still> {
        let o = object(v, at)?;
        only_keys(o, at, &["time", "pointer"])?;
        let time = number(required(o, at, "time")?, &format!("{at}/time"), 0.0, 1.0e6)?;
        let p_at = format!("{at}/pointer");
        let p = required(o, at, "pointer")?
            .as_array()
            .ok_or_else(|| err(ManifestErrorKind::WrongType, &p_at, "must be [x, y]"))?;
        let [x, y] = p.as_slice() else {
            return Err(err(ManifestErrorKind::OutOfRange, p_at, "must be [x, y]"));
        };
        let x = number(x, &format!("{p_at}/0"), 0.0, 1.0)?;
        let y = number(y, &format!("{p_at}/1"), 0.0, 1.0)?;
        Ok(Still { time, pointer: [x, y] })
    }

    fn before_parse_variants(v: &Value, params: &[Param]) -> Result<Vec<Variant>> {
        let items = v
            .as_array()
            .ok_or_else(|| err(ManifestErrorKind::WrongType, "/variants", "must be an array"))?;
        if items.len() > MAX_VARIANTS {
            return Err(err(
                ManifestErrorKind::OutOfRange,
                "/variants",
                format!("at most {MAX_VARIANTS} variants"),
            ));
        }
        let mut out: Vec<Variant> = Vec::with_capacity(items.len());
        for (i, item) in items.iter().enumerate() {
            let at = format!("/variants/{i}");
            let o = object(item, &at)?;
            only_keys(o, &at, &["name", "accent", "params", "themes", "still"])?;
            let name = string(required(o, &at, "name")?, &format!("{at}/name"), 60)?;
            if out.iter().any(|v| v.name == name) {
                return Err(err(
                    ManifestErrorKind::Duplicate,
                    format!("{at}/name"),
                    format!("{name} is declared twice"),
                ));
            }
            let accent = match o.get("accent") {
                None => None,
                Some(a) => {
                    let s = a.as_str().filter(|s| is_hex_color(s)).ok_or_else(|| {
                        err(ManifestErrorKind::BadFormat, format!("{at}/accent"), "must be #RRGGBB")
                    })?;
                    Some(s.to_string())
                }
            };
            let mut values = BTreeMap::new();
            if let Some(p) = o.get("params") {
                let p_at = format!("{at}/params");
                for (key, value) in object(p, &p_at)? {
                    let v_at = format!("{p_at}/{}", escape(key));
                    let Some(param) = params.iter().find(|p| &p.name == key) else {
                        return Err(err(
                            ManifestErrorKind::UnknownKey,
                            v_at,
                            format!("{key} is not a declared param"),
                        ));
                    };
                    let n = number(value, &v_at, f64::from(param.min), f64::from(param.max))?;
                    values.insert(key.clone(), n);
                }
            }
            let mut themes: Vec<String> = Vec::new();
            if let Some(t) = o.get("themes") {
                let t_at = format!("{at}/themes");
                let list = t
                    .as_array()
                    .ok_or_else(|| err(ManifestErrorKind::WrongType, &t_at, "must be an array"))?;
                if list.is_empty() {
                    return Err(err(
                        ManifestErrorKind::OutOfRange,
                        t_at,
                        "must name dark, light or both",
                    ));
                }
                for (j, theme) in list.iter().enumerate() {
                    let th_at = format!("{t_at}/{j}");
                    let theme = theme
                        .as_str()
                        .filter(|s| matches!(*s, "dark" | "light"))
                        .ok_or_else(|| {
                            err(
                                ManifestErrorKind::BadFormat,
                                &th_at,
                                "must be \"dark\" or \"light\"",
                            )
                        })?;
                    if themes.iter().any(|t| t == theme) {
                        return Err(err(
                            ManifestErrorKind::Duplicate,
                            th_at,
                            format!("{theme} is listed twice"),
                        ));
                    }
                    themes.push(theme.to_string());
                }
            }
            let still = match o.get("still") {
                None => None,
                Some(s) => Some(before_parse_still(s, &format!("{at}/still"))?),
            };
            out.push(Variant { name, accent, params: values, themes, still });
        }
        Ok(out)
    }

    fn rich_manifest_json() -> String {
        let params: Vec<Value> = (0..8)
            .map(|i| {
                json!({
                    "name": format!("param_{i}"),
                    "title": format!("Parameter {i}"),
                    "default": 0.25 + (i as f64) * 0.05,
                    "min": -1.5,
                    "max": 4.0
                })
            })
            .collect();
        let variants: Vec<Value> = (0..8)
            .map(|i| {
                json!({
                    "name": format!("Variant {i}"),
                    "accent": format!("#{:02x}{:02x}{:02x}", 30 + i * 20, 80 + i * 15, 220 - i * 10),
                    "params": {
                        "param_0": 0.5,
                        "param_2": 1.25,
                        "param_5": -0.5,
                        "param_7": 2.0
                    },
                    "themes": if i % 2 == 0 { vec!["dark"] } else { vec!["dark", "light"] },
                    "still": { "time": (i as f64) * 2.5, "pointer": [0.1 * (i as f64), 0.9 - 0.1 * (i as f64)] }
                })
            })
            .collect();
        serde_json::to_string_pretty(&json!({
            "id": "blueprint-aurora-42",
            "name": "Blueprint Aurora",
            "description": "Layered refractive ribbons with subtle grain and motion.",
            "shader": "shaders/aurora_v2.wgsl",
            "pack": "Blueprint Gradient",
            "fps": 60,
            "scale": 0.75,
            "interactive": true,
            "agents": true,
            "idle_after": 12.5,
            "params": params,
            "still": { "time": 7.5, "pointer": [0.45, 0.55] },
            "variants": variants
        }))
        .unwrap()
    }

    #[test]
    fn fast_parse_matches_dom_parse_bit_exact() {
        let rich = rich_manifest_json();
        // Variants appearing before params, escaped unicode/quotes, scientific notation, scene/lottie, errors.
        let variants_first = r##"{
            "variants": [{"name": "Night \"Glow\" \u2728", "accent": "#112233", "params": {"gain": 1.5e0}, "themes": ["light", "dark"]}],
            "params": [{"name": "gain", "title": "Gain \u00e9", "min": -2e0, "max": 3.5, "default": 0.1}],
            "id": "night-glow",
            "name": "Night Glow",
            "description": "Line 1 / escaped \\ path",
            "scene": "scenes/main.json",
            "fps": 24,
            "scale": 1,
            "interactive": false,
            "still": {"pointer": [0, 1], "time": 0}
        }"##;
        let duplicate_key = r#"{"id": "bad", "id": "good-id", "name": "Ok", "description": "Ok", "lottie": "a.json", "fps": 30, "scale": 0.5, "interactive": true, "still": {"time": 1, "pointer": [0.5, 0.5]}}"#;
        let unknown_key = r#"{"id": "a", "name": "b", "description": "c", "shader": "a.wgsl", "fps": 30, "scale": 0.5, "interactive": true, "still": {"time": 1, "pointer": [0.5, 0.5]}, "bogus~key/1": 1}"#;
        let bad_fps_float = r#"{"id": "a", "name": "b", "description": "c", "shader": "a.wgsl", "fps": 30.0, "scale": 0.5, "interactive": true, "still": {"time": 1, "pointer": [0.5, 0.5]}}"#;
        let trailing_garbage = r#"{"id": "a", "name": "b", "description": "c", "shader": "a.wgsl", "fps": 30, "scale": 0.5, "interactive": true, "still": {"time": 1, "pointer": [0.5, 0.5]}} trailing"#;
        let invalid_json = "{not json";
        let surrogate_pair = r#"{"id": "surf-1", "name": "Wave \uD83C\uDF0A", "description": "Ocean", "shader": "w.wgsl", "fps": 30, "scale": 0.5, "interactive": true, "still": {"time": 1, "pointer": [0.5, 0.5]}}"#;

        let corpus: Vec<&[u8]> = vec![
            rich.as_bytes(),
            variants_first.as_bytes(),
            duplicate_key.as_bytes(),
            unknown_key.as_bytes(),
            bad_fps_float.as_bytes(),
            trailing_garbage.as_bytes(),
            invalid_json.as_bytes(),
            surrogate_pair.as_bytes(),
        ];

        for (idx, bytes) in corpus.into_iter().enumerate() {
            let expected = before_parse_via_dom(bytes);
            let actual = Manifest::parse(bytes);
            assert_eq!(actual, expected, "mismatch on corpus case {idx}");
            if let (Ok(e), Ok(a)) = (&expected, &actual) {
                assert_eq!(hash_manifest(a), hash_manifest(e), "FNV-1a mismatch on case {idx}");
                assert_eq!(a.to_json(), e.to_json(), "to_json mismatch on case {idx}");
            }
        }
        // Verify fast_parse actually took the zero-DOM fast path for rich & variants_first & surrogate_pair.
        assert!(fast_parse::try_parse(rich.as_bytes()).is_some());
        assert!(fast_parse::try_parse(variants_first.as_bytes()).is_some());
        assert!(fast_parse::try_parse(surrogate_pair.as_bytes()).is_some());
    }

    #[test]
    fn escape_and_path_helpers_edge_cases() {
        for s in ["plain", "a~b", "a/b", "~/~/", "~~//x", ""] {
            assert_eq!(escape(s), s.replace('~', "~0").replace('/', "~1"));
        }
        for s in ["", "a", "a-b", "a--b", "a-", "-a", "0a", "a0-b1", "A", "a_b"] {
            let old = !s.is_empty()
                && s.len() <= MAX_ID_LEN
                && s.split('-').all(|part| {
                    !part.is_empty()
                        && part.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
                })
                && s.as_bytes().first().is_some_and(u8::is_ascii_lowercase);
            assert_eq!(is_slug(s), old, "slug mismatch for {s:?}");
        }
        for s in ["", "/", "a/", "/a", "a//b", ".", "..", "a/../b", "a/./b", "a/b@2x.wgsl", "a\\b"]
        {
            let old = !s.is_empty()
                && s.len() <= 256
                && !s.starts_with('/')
                && s.split('/').all(|seg| !seg.is_empty() && seg != "." && seg != "..")
                && s.bytes().all(|b| {
                    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'/' | b'@')
                });
            assert_eq!(is_relative_path(s), old, "path mismatch for {s:?}");
        }
    }

    #[test]
    #[ignore]
    fn bench_manifest_interleaved() {
        use std::hint::black_box;
        use std::time::Instant;

        let rich_str = rich_manifest_json();
        let rich_bytes = rich_str.as_bytes();
        let rich_val: Value = serde_json::from_slice(rich_bytes).unwrap();
        let rich_manifest = Manifest::parse(rich_bytes).unwrap();

        let run_interleaved =
            |name: &str, iters: usize, before: &dyn Fn() -> u64, after: &dyn Fn() -> u64| {
                for _ in 0..200 {
                    black_box(before());
                    black_box(after());
                }
                let rounds = 9;
                let mut b_ns = Vec::with_capacity(rounds);
                let mut a_ns = Vec::with_capacity(rounds);
                for r in 0..rounds {
                    if r % 2 == 0 {
                        let t0 = Instant::now();
                        let mut acc = 0_u64;
                        for _ in 0..iters {
                            acc ^= black_box(before());
                        }
                        black_box(acc);
                        b_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);

                        let t1 = Instant::now();
                        let mut acc2 = 0_u64;
                        for _ in 0..iters {
                            acc2 ^= black_box(after());
                        }
                        black_box(acc2);
                        a_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);
                    } else {
                        let t1 = Instant::now();
                        let mut acc2 = 0_u64;
                        for _ in 0..iters {
                            acc2 ^= black_box(after());
                        }
                        black_box(acc2);
                        a_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);

                        let t0 = Instant::now();
                        let mut acc = 0_u64;
                        for _ in 0..iters {
                            acc ^= black_box(before());
                        }
                        black_box(acc);
                        b_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);
                    }
                }
                b_ns.sort_by(f64::total_cmp);
                a_ns.sort_by(f64::total_cmp);
                let bm = b_ns[rounds / 2];
                let am = a_ns[rounds / 2];
                println!("BENCH {name}: before={bm:.1}ns after={am:.1}ns speedup={:.2}x", bm / am);
            };

        run_interleaved(
            "wallpaper_manifest::parse(rich_8p_8v)",
            4_000,
            &|| hash_manifest(&before_parse_via_dom(black_box(rich_bytes)).unwrap()),
            &|| hash_manifest(&Manifest::parse(black_box(rich_bytes)).unwrap()),
        );
        run_interleaved(
            "wallpaper_manifest::from_value(rich_8p_8v)",
            10_000,
            &|| hash_manifest(&before_from_value(black_box(&rich_val)).unwrap()),
            &|| hash_manifest(&Manifest::from_value(black_box(&rich_val)).unwrap()),
        );
        run_interleaved(
            "wallpaper_manifest::to_json(rich_8p_8v)",
            5_000,
            &|| {
                let v = json!({
                    "id": rich_manifest.id,
                    "name": rich_manifest.name,
                    "description": rich_manifest.description,
                    "shader": rich_manifest.shader,
                    "pack": rich_manifest.pack,
                    "fps": rich_manifest.fps,
                    "scale": rich_manifest.scale,
                    "interactive": rich_manifest.interactive,
                    "agents": rich_manifest.agents,
                    "idle_after": rich_manifest.idle_after,
                    "params": rich_manifest.params.iter().map(|p| json!({
                        "name": p.name,
                        "title": p.title.clone().unwrap_or_else(|| p.name.clone()),
                        "default": p.default,
                        "min": p.min,
                        "max": p.max,
                    })).collect::<Vec<_>>(),
                    "still": { "time": rich_manifest.still.time, "pointer": rich_manifest.still.pointer },
                    "variants": rich_manifest.variants.iter().map(|v| {
                        let mut out = Map::new();
                        out.insert("name".into(), json!(v.name));
                        out.insert("params".into(), json!(v.params));
                        let themes = if v.themes.is_empty() { vec!["dark".to_string(), "light".to_string()] } else { v.themes.clone() };
                        out.insert("themes".into(), json!(themes));
                        if let Some(a) = &v.accent { out.insert("accent".into(), json!(a)); }
                        if let Some(s) = v.still { out.insert("still".into(), json!({ "time": s.time, "pointer": s.pointer })); }
                        Value::Object(out)
                    }).collect::<Vec<_>>(),
                });
                v.as_object().map_or(0, Map::len) as u64
            },
            &|| black_box(&rich_manifest).to_json().as_object().map_or(0, Map::len) as u64,
        );
    }
}

#[test]
fn fast_parse_handles_utf8_surrogate_escapes_empty_and_int_boundaries() {
    // Surrogate pair (\uD83D\uDE80 = 🚀), multi-byte UTF-8, and negative/integer float boundaries.
    let raw = r#"{
        "id": "demo-pack",
        "name": "Caf\u00e9 \uD83D\uDE80",
        "description": "日本語 description",
        "shader": "main.wgsl",
        "fps": 60,
        "scale": 1,
        "interactive": true,
        "idle_after": 10,
        "still": { "time": 14.0, "pointer": [0.5, 0.5] },
        "params": [
            { "name": "offset", "default": -1000, "min": -2000, "max": 2000 }
        ]
    }"#;
    let m = Manifest::parse(raw.as_bytes()).unwrap();
    assert_eq!(m.name, "Café 🚀");
    assert_eq!(m.description, "日本語 description");
    assert_eq!(m.idle_after, 10.0);
    assert_eq!(m.params.len(), 1);
    assert_eq!(m.params[0].default, -1000.0);
    assert!(Manifest::parse(b"").is_err());
    // Overlong UTF-8 name triggers OutOfRange cleanly even with early-exit char count.
    let overlong = format!(
        r#"{{"id":"ok","name":"{}","description":"d","shader":"main.wgsl","fps":30,"scale":1,"interactive":true,"still":{{"time":0,"pointer":[0.5,0.5]}}}}"#,
        "あ".repeat(100)
    );
    assert_eq!(
        Manifest::parse(overlong.as_bytes()).unwrap_err().kind,
        ManifestErrorKind::OutOfRange
    );
}
