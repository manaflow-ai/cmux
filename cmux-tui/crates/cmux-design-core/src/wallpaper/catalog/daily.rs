//! Shuffle's picks (Swift `BackdropArt+Daily`, `BackdropArt+DailyRotation`, `BackdropRotation`):
//! one work a local day, or one every 15 minutes, hour or N minutes, stepping through the
//! rotation by a stride that shares no factor with its size.

use super::art::{self, Work};
use crate::ops::{OpError, OpResult, parse, reply};
use crate::wallpaper::zone::Zone;
use serde::Deserialize;
use serde_json::{Value, json};

/// The works Shuffle turns through, in catalog order, listed by hand
/// (`BackdropArt.dailyRotation`, BackdropArt+DailyRotation.swift:5).
pub const ROTATION: [&str; 178] = [
    "david-death-of-marat",
    "velde-small-ship-storm",
    "bosch-ascent-blessed",
    "goya-witches-flight",
    "martin-pandemonium",
    "moran-burning-philadelphia",
    "goya-burial-sardine",
    "arbo-wild-hunt",
    "altdorfer-battle-of-issus",
    "munch-madonna",
    "klee-fish-magic",
    "friedrich-forest-moonlight",
    "bosch-garden-left",
    "rembrandt-storm-galilee",
    "cole-voyage-manhood",
    "munch-scream",
    "bruegel-fall-rebel-angels",
    "wright-vesuvius",
    "gerome-botsaris",
    "martin-joshua",
    "velde-gale",
    "hogai-nio",
    "bosch-garden-central",
    "martin-great-day-wrath",
    "bonheur-wounded-eagle",
    "cole-voyage-old-age",
    "friedrich-abbey-oakwood",
    "goya-sleep-of-reason",
    "bosch-garden-fragment",
    "spilliaert-vertigo",
    "rothaug-melpomene",
    "aivazovsky-ship-stormy-seas",
    "cabanel-fallen-angel",
    "spilliaert-woman-shoreline",
    "el-greco-view-of-toledo",
    "rembrandt-prodigal-son",
    "velazquez-las-meninas",
    "matejko-stanczyk",
    "sargent-madame-x",
    "millais-joan-of-arc",
    "cot-storm",
    "rembrandt-night-watch",
    "vigee-lebrun-madame-grand",
    "waterhouse-lady-shalott",
    "fragonard-swing",
    "rubens-st-francis-xavier",
    "vermeer-pearl-earring",
    "danielson-gambogi-self",
    "beard-his-majesty",
    "marc-foxes",
    "degas-green-dancers",
    "modigliani-nude-divan",
    "raphael-sistine-madonna",
    "bouguereau-virgin-lilies",
    "wood-american-gothic",
    "steinlen-chat-noir",
    "degas-blue-dancers",
    "botticelli-primavera",
    "van-gogh-cafe-terrace",
    "matisse-red-room",
    "kandinsky-deepened-impulse",
    "friedrich-wanderer",
    "klimt-adele",
    "mucha-job",
    "van-gogh-starry-night",
    "klimt-tree-of-life",
    "klimt-the-kiss",
    "van-gogh-starry-night-rhone",
    "delacroix-liberty",
    "van-gogh-sunflowers",
    "klimt-mada-primavesi",
    "schiele-kneeling-orange",
    "van-gogh-sunflowers-munich",
    "michelangelo-sistine-ceiling",
    "mondrian-composition-red-plane",
    "lemoyne-apotheosis-hercules",
    "schiele-moa",
    "aivazovsky-ninth-wave",
    "popova-painterly-architectonic",
    "bruegel-tower-babel",
    "botticelli-birth-of-venus",
    "kandinsky-yellow-red-blue",
    "kandinsky-composition-viii",
    "kramskoi-unknown-woman",
    "michelangelo-creation-of-adam",
    "hokusai-great-wave",
    "holbein-ambassadors",
    "brueghel-wooden-vessel",
    "dahl-dresden-moonlight",
    "bosschaert-wan-li-vase",
    "cot-springtime",
    "ruysch-flowers",
    "van-gogh-flowering-plum",
    "toulmouche-reluctant-bride",
    "rosso-musical-angel",
    "grimshaw-blackman-street",
    "waterhouse-ophelia",
    "biard-magdalena-bay",
    "renoir-vase-roses",
    "roerich-himalayas",
    "velde-close-hauled",
    "sohlberg-flower-meadow",
    "dahl-cloud-study",
    "friedrich-two-men-moon",
    "monet-waterlily-pond",
    "hesselbom-dusk",
    "toulmouche-vanity",
    "hiroshige-zoshigaya",
    "monet-water-lilies",
    "monet-water-lilies-1907",
    "bierstadt-storm-rockies",
    "korovin-place-opera",
    "klimt-garden-sunflowers",
    "redon-butterflies",
    "aivazovsky-winter-landscape",
    "aivazovsky-along-coast",
    "grimshaw-silver-moonlight",
    "monet-water-lilies-setting-sun",
    "hiroshige-hota-coast",
    "durer-praying-hands",
    "cole-voyage-childhood",
    "monet-impression-sunrise",
    "monet-woman-parasol",
    "velde-cannon-shot",
    "cross-pink-cloud",
    "laurence-mckinley",
    "van-gogh-irises",
    "kramskoi-christ-in-the-desert",
    "turner-temeraire",
    "leonardo-vitruvian-man",
    "bruegel-hunters-snow",
    "cole-voyage-youth",
    "friedrich-monk-by-the-sea",
    "van-gogh-wheat-field-cypresses",
    "monet-cliff-pourville",
    "van-gogh-almond-blossom",
    "van-gogh-fishing-boats",
    "hokusai-umezawa",
    "whistler-falling-rocket",
    "aero-sky",
    "aero-lagoon",
    "aero-aurora",
    "aero-meadow",
    "aero-orchid",
    "dore-fall-of-satan",
    "dore-wolves-sheep",
    "dore-leviathan",
    "dore-paradise-lost-book-vi",
    "dore-moses-tables",
    "dore-empyrean",
    "dore-raven",
    "hokusai-red-fuji",
    "hokusai-storm-below-fuji",
    "hokusai-kajikazawa",
    "hiroshige-sudden-shower",
    "hiroshige-kanbara-snow",
    "hiroshige-plum-garden",
    "hiroshige-moon-pine",
    "korin-irises",
    "tohaku-pine-trees",
    "jakuchu-mandarin-ducks",
    "fan-kuan-travelers",
    "guo-xi-early-spring",
    "ma-yuan-clouds-green-sea",
    "zhang-zeduan-qingming",
    "wang-ximeng-thousand-li",
    "jeong-seon-inwang",
    "jeong-seon-geumgang",
    "kim-hong-do-samgong",
    "kuniyoshi-takiyasha",
    "kuniyoshi-horyukaku",
    "hiroshige-gotenyama",
    "hiroshige-asukayama",
    "hokusai-yoshino",
    "sesshu-winter-landscape",
    "ma-yuan-spring-path",
    "kim-hong-do-chuseongbu",
    "sin-yun-bok-moonlit-lovers",
];

/// The rotation's works (every listed id is a catalog work).
pub fn rotation() -> Vec<&'static Work> {
    ROTATION.iter().filter_map(|id| art::by_raw(id)).collect()
}

/// The day count of 1970-01-01 in Foundation's Gregorian calendar, `ordinality(of: .day, in:
/// .era)`: the era starts on 1 January 1 AD of the Julian calendar the Gregorian one replaced
/// in October 1582 (proleptic Gregorian 30 December 1 BC), 719,164 days before 1970 began.
pub const DAY_ONE_1970: i64 = 719_165;

/// `dailyStride(count:)`: the first of the primes 97...53 that shares no factor with `count`, else 1.
pub fn stride(count: i64) -> i64 {
    fn gcd(a: i64, b: i64) -> i64 {
        if b == 0 { a } else { gcd(b, a % b) }
    }
    [97, 89, 83, 79, 73, 71, 67, 61, 59, 53].into_iter().find(|&p| gcd(p, count) == 1).unwrap_or(1)
}

/// `dayNumber(of:calendar:)`: the local date's noon in UTC, counted in UTC days from the era.
pub fn day_number(t: f64, zone: &Zone) -> i64 {
    let local_day = (zone.wall(t) / 86_400.0).floor() as i64;
    local_day + DAY_ONE_1970
}

/// `nextDay(after:calendar:)`: the start of the local day after `t`.
pub fn next_day(t: f64, zone: &Zone) -> f64 {
    zone.start_of_day_offset(t, 1)
}

/// `daily(on:calendar:)`: the rotation's index for `t`'s local day.
pub fn daily_index(t: f64, zone: &Zone) -> usize {
    let count = ROTATION.len() as i64;
    let index = (day_number(t, zone) % count) * stride(count) % count;
    usize::try_from(index).unwrap_or(0)
}

/// `daily(on:calendar:)`'s work.
pub fn daily(t: f64, zone: &Zone) -> Option<&'static str> {
    ROTATION.get(daily_index(t, zone)).copied()
}

/// How often Shuffle turns (`BackdropRotation`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rotation {
    QuarterHour,
    Hourly,
    Daily,
    /// Every this many minutes on the local clock.
    Minutes(i64),
}

/// The fixed choices in the Settings order (`allCases`).
pub const CHOICES: [Rotation; 3] = [Rotation::QuarterHour, Rotation::Hourly, Rotation::Daily];

impl Rotation {
    /// `init?(rawValue:)`: `15m`, `hourly`, `daily`, or a whole number 1...1440 (Swift `Int(_:)`:
    /// an optional sign and ASCII digits).
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "15m" => Some(Self::QuarterHour),
            "hourly" => Some(Self::Hourly),
            "daily" => Some(Self::Daily),
            _ => {
                let digits = raw.strip_prefix(['+', '-']).unwrap_or(raw);
                if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
                    return None;
                }
                let count: i64 = raw.parse().ok()?;
                (1..=1_440).contains(&count).then_some(Self::Minutes(count))
            }
        }
    }

    /// `init?(minutes:)`: a finite number 1...1440, rounded half away from zero.
    pub fn from_minutes(minutes: f64) -> Option<Self> {
        if !minutes.is_finite() || !(1.0..=1_440.0).contains(&minutes) {
            return None;
        }
        Some(Self::Minutes(minutes.round() as i64))
    }

    /// `rawValue`.
    pub fn raw(self) -> String {
        match self {
            Self::QuarterHour => "15m".into(),
            Self::Hourly => "hourly".into(),
            Self::Daily => "daily".into(),
            Self::Minutes(count) => count.to_string(),
        }
    }

    fn seconds(self) -> f64 {
        match self {
            Self::Hourly => 3_600.0,
            Self::QuarterHour => 900.0,
            Self::Minutes(count) => count.max(1) as f64 * 60.0,
            Self::Daily => 86_400.0,
        }
    }

    /// `period(of:calendar:)`: the local day's number for daily, else local clock periods.
    pub fn period(self, t: f64, zone: &Zone) -> i64 {
        match self {
            Self::Daily => day_number(t, zone),
            _ => ((t + f64::from(zone.seconds_from_gmt(t))) / self.seconds()).floor() as i64,
        }
    }

    /// `nextTurn(after:calendar:)`: when the period after `t`'s starts.
    pub fn next_turn(self, t: f64, zone: &Zone) -> f64 {
        match self {
            Self::Daily => next_day(t, zone),
            _ => {
                let offset = f64::from(zone.seconds_from_gmt(t));
                let seconds = self.seconds();
                ((t + offset) / seconds).floor() * seconds + seconds - offset
            }
        }
    }

    /// `index(count:on:calendar:)`: which of `count` pictures shows at `t`; none when there are none.
    pub fn index(self, count: i64, t: f64, zone: &Zone) -> Option<i64> {
        if count <= 0 {
            return None;
        }
        let period = (self.period(t, zone) % count + count) % count;
        Some(period * stride(count) % count)
    }
}

/// `BackdropArt.shuffled(on:every:calendar:)`: the rotation's work at `t`.
pub fn shuffled(t: f64, rotation: Rotation, zone: &Zone) -> Option<&'static str> {
    let index = rotation.index(ROTATION.len() as i64, t, zone).unwrap_or(0);
    ROTATION.get(usize::try_from(index).unwrap_or(0)).copied()
}

#[derive(Deserialize)]
#[serde(untagged)]
enum RotationIn {
    Raw(String),
    Minutes(f64),
}

impl RotationIn {
    fn rotation(&self) -> Option<Rotation> {
        match self {
            Self::Raw(raw) => Rotation::parse(raw),
            Self::Minutes(minutes) => Rotation::from_minutes(*minutes),
        }
    }
}

fn rotation_of(value: &RotationIn) -> Result<Rotation, OpError> {
    value.rotation().ok_or_else(|| OpError::Invalid("not a rotation".into()))
}

#[derive(Deserialize)]
struct At {
    t: f64,
    #[serde(default)]
    zone: Zone,
}

/// How often macOS shuffles a desktop folder, as a [`Rotation`]: the `shuffleFrequency` picker id
/// the wallpaper store's `EncodedOptionValues` hold (`shuffle_every_30_minutes`,
/// `shuffle_every_hour`, `shuffle_every_5_seconds`, `shuffle_on_login`, ...), found among
/// `options` (every string of the choice's options). Under a minute turns every minute; once a
/// day, at login or on wake turns daily; a folder with no shuffle id still turns daily, so a
/// folder never shows only its first picture. Swift `DesktopStoreChoice.shuffle`.
pub fn desktop_shuffle<S: AsRef<str>>(options: &[S]) -> Rotation {
    let Some(id) =
        options.iter().map(|s| s.as_ref().to_ascii_lowercase()).find(|s| s.starts_with("shuffle_"))
    else {
        return Rotation::Daily;
    };
    let Some(every) = id.strip_prefix("shuffle_every_") else { return Rotation::Daily };
    let (count, unit) = match every.split_once('_') {
        Some((n, unit)) if n.bytes().all(|b| b.is_ascii_digit()) => {
            (n.parse::<i64>().unwrap_or(1), unit)
        }
        _ => (1, every),
    };
    let unit = unit.trim_end_matches('s');
    let minutes = match unit {
        "second" => 1,
        "minute" => count,
        "hour" => count.saturating_mul(60),
        _ => return Rotation::Daily,
    };
    match minutes {
        60 => Rotation::Hourly,
        15 => Rotation::QuarterHour,
        m if m >= 1_440 => Rotation::Daily,
        m => Rotation::Minutes(m.max(1)),
    }
}

/// Runs the Shuffle ops: `dailyPick` (`{t, zone}`: the day's work, its index, the day number and
/// the next day's start), `dailyRotation` (the ids), `dailyStride` (`{count}`),
/// `rotationParse` (`{rotation}`, a string or a number of minutes: its raw value or null),
/// `rotationPick` (`{rotation, t, zone, count?}`: the period, index of `count` pictures (the
/// rotation's size by default), the shuffled work and the next turn), `desktopShuffle`
/// (`{options}`: the macOS desktop folder's shuffle as a rotation's raw value, [`desktop_shuffle`]).
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "desktopShuffle" => {
            #[derive(Deserialize)]
            struct R {
                #[serde(default)]
                options: Vec<String>,
            }
            let r: R = parse(request)?;
            reply(&desktop_shuffle(&r.options).raw())
        }
        "dailyPick" => {
            let r: At = parse(request)?;
            reply(&json!({
                "id": daily(r.t, &r.zone),
                "index": daily_index(r.t, &r.zone),
                "dayNumber": day_number(r.t, &r.zone),
                "nextDay": next_day(r.t, &r.zone),
            }))
        }
        "dailyRotation" => reply(&ROTATION.as_slice()),
        "dailyStride" => {
            #[derive(Deserialize)]
            struct R {
                count: i64,
            }
            let r: R = parse(request)?;
            reply(&stride(r.count))
        }
        "rotationParse" => {
            #[derive(Deserialize)]
            struct R {
                rotation: RotationIn,
            }
            let r: R = parse(request)?;
            reply(&r.rotation.rotation().map(Rotation::raw))
        }
        "rotationPick" => {
            #[derive(Deserialize)]
            struct R {
                rotation: RotationIn,
                t: f64,
                #[serde(default)]
                zone: Zone,
                count: Option<i64>,
            }
            let r: R = parse(request)?;
            let rotation = rotation_of(&r.rotation)?;
            let count = r.count.unwrap_or(ROTATION.len() as i64);
            reply(&json!({
                "rotation": rotation.raw(),
                "period": rotation.period(r.t, &r.zone),
                "index": rotation.index(count, r.t, &r.zone),
                "id": shuffled(r.t, rotation, &r.zone),
                "nextTurn": rotation.next_turn(r.t, &r.zone),
            }))
        }
        _ => Err(OpError::Unknown),
    }
}
