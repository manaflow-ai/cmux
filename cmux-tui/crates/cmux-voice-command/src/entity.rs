//! Named things: which workspace, tab or setting some spoken words mean.
//!
//! Names here are rarely dictionary words ("cmux", "hq-agent-guide"), so a recognizer splits and
//! respells them. Spoken and written names are compared joined up, by sound, and word by word.

use crate::catalog::{Argument, Entity};
use crate::lexicon::{self, Token};

/// Below this, some words do not name the thing.
pub const NAMES_IT: f32 = 0.74;
/// The most an alias counts: word for word, yet behind the same words as a name.
const ALIAS: f32 = 0.9995;

/// Some spoken words, ready to be compared.
pub struct Spoken<'t> {
    words: Vec<&'t str>,
    heard: Vec<char>,
    /// With the letters a recognizer wrote as words ("see mux").
    spelled: Vec<char>,
    sound: Vec<char>,
}

impl<'t> Spoken<'t> {
    pub fn new(spoken: &[&'t Token]) -> Self {
        let words: Vec<&str> = spoken.iter().map(|token| token.text.as_str()).collect();
        let spelled: String =
            words.iter().map(|word| lexicon::letter(word).unwrap_or(word)).collect();
        Self {
            heard: words.concat().chars().collect(),
            sound: sound(&spelled).chars().collect(),
            spelled: spelled.chars().collect(),
            words,
        }
    }
}

/// An entity with its name and aliases taken apart.
pub struct Named<'a> {
    entity: &'a Entity,
    names: Vec<Name>,
}

struct Name {
    is_alias: bool,
    words: Vec<String>,
    joined: Vec<char>,
    sound: Vec<char>,
}

impl<'a> Named<'a> {
    pub fn new(entity: &'a Entity) -> Self {
        let names = std::iter::once(&entity.name)
            .chain(&entity.aliases)
            .enumerate()
            .filter_map(|(at, name)| {
                let words: Vec<String> = lexicon::tokens(name)
                    .into_iter()
                    .map(|token| token.text)
                    .filter(|word| !lexicon::is_filler(word))
                    .collect();
                let joined = words.concat();
                (!joined.is_empty()).then(|| Name {
                    is_alias: at > 0,
                    sound: sound(&joined).chars().collect(),
                    joined: joined.chars().collect(),
                    words,
                })
            })
            .collect();
        Self { entity, names }
    }

    pub fn argument(&self) -> Argument {
        Argument::Entity { id: self.entity.id.clone(), name: self.entity.name.clone() }
    }

    /// How well `spoken` names it, 0 to 1: its best over the name and the aliases. "Terminal" is the
    /// thing called Terminal, and not one that only lists the word.
    pub fn similarity(&self, spoken: &Spoken) -> f32 {
        self.names
            .iter()
            .map(|name| name.similarity(spoken).min(if name.is_alias { ALIAS } else { 1.0 }))
            .fold(0.0, f32::max)
    }
}

impl Name {
    fn similarity(&self, spoken: &Spoken) -> f32 {
        if spoken.words.is_empty() {
            return 0.0;
        }
        if spoken.heard == self.joined || spoken.spelled == self.joined {
            return 1.0;
        }
        let by_letters =
            ratio(&spoken.heard, &self.joined).max(ratio(&spoken.spelled, &self.joined));
        // Same sound, other spelling: a little less sure than the same letters. Sound alone says
        // little about a short name ("web" and "wip").
        let joined = if self.joined.len() >= 4 {
            by_letters.max(0.95 * ratio(&spoken.sound, &self.sound))
        } else {
            by_letters
        };
        joined.max(by_words(&spoken.words, &self.words))
    }
}

/// Part of a longer name: every spoken word is one of its words, in order. The more of the name was
/// said, the surer ("agent guide" for "hq agent guide").
fn by_words(spoken: &[&str], wanted: &[String]) -> f32 {
    let mut rest = wanted.iter();
    for word in spoken {
        if !rest.any(|name| lexicon::same_word(word, name).is_some() || same_number(word, name)) {
            return 0.0;
        }
    }
    #[allow(clippy::cast_precision_loss, reason = "word counts are tiny")]
    let said = spoken.len() as f32 / wanted.len() as f32;
    0.78 + 0.2 * said
}

fn same_number(spoken: &str, wanted: &str) -> bool {
    lexicon::number(spoken).is_some_and(|value| lexicon::number(wanted) == Some(value))
}

/// How much of two spellings is the same; 0 when their lengths alone put them too far apart.
fn ratio(left: &[char], right: &[char]) -> f32 {
    let longest = left.len().max(right.len());
    if longest == 0 {
        return 0.0;
    }
    #[allow(clippy::cast_precision_loss, reason = "names are short")]
    let same = |apart: usize| 1.0 - apart as f32 / longest as f32;
    if same(left.len().abs_diff(right.len())) < NAMES_IT {
        return 0.0;
    }
    same(lexicon::distance(left, right))
}

/// A rough sound key: letters that sound alike become one, vowels after the first letter go, and a
/// doubled sound counts once.
fn sound(word: &str) -> String {
    let word = word.replace("ph", "f").replace("ck", "k").replace("wh", "w").replace('x', "ks");
    let mut key = String::new();
    for (at, character) in word.chars().enumerate() {
        let class = match character {
            'a' | 'e' | 'i' | 'o' | 'u' | 'y' if at > 0 => continue,
            'a' | 'e' | 'i' | 'o' | 'u' | 'y' => 'a',
            'c' | 'q' | 'k' => 'k',
            's' | 'z' => 's',
            'd' | 't' => 't',
            'b' | 'p' => 'p',
            'v' | 'f' => 'f',
            'g' | 'j' => 'j',
            other => other,
        };
        if !key.ends_with(class) {
            key.push(class);
        }
    }
    key
}
