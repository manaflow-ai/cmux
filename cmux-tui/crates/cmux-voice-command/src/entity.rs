//! Named things: which workspace, tab or setting some spoken words mean.
//!
//! Names here are rarely dictionary words ("cmux", "hq-agent-guide"), so a recognizer splits and
//! respells them. Spoken and written names are compared joined up, by sound, and word by word.

use crate::catalog::Entity;
use crate::lexicon::{self, Token};

/// Below this, some words do not name the thing.
pub const NAMES_IT: f32 = 0.74;

/// How well `spoken` names `entity`, 0 to 1: its best over the name and the aliases.
pub fn similarity(spoken: &[&Token], entity: &Entity) -> f32 {
    let words: Vec<&str> = spoken.iter().map(|token| token.text.as_str()).collect();
    std::iter::once(&entity.name)
        .chain(&entity.aliases)
        .map(|name| name_similarity(&words, name))
        .fold(0.0, f32::max)
}

fn name_similarity(spoken: &[&str], name: &str) -> f32 {
    let wanted: Vec<String> = lexicon::tokens(name)
        .into_iter()
        .map(|token| token.text)
        .filter(|word| !lexicon::is_filler(word))
        .collect();
    if wanted.is_empty() || spoken.is_empty() {
        return 0.0;
    }
    let target = wanted.concat();
    let heard = spoken.concat();
    let spelled: String = spoken.iter().map(|word| lexicon::letter(word).unwrap_or(word)).collect();
    if heard == target || spelled == target {
        return 1.0;
    }
    let by_letters = ratio(&heard, &target).max(ratio(&spelled, &target));
    // Same sound, other spelling: a little less sure than the same letters.
    let by_sound = 0.95 * ratio(&sound(&spelled), &sound(&target));
    // Sound alone says little about a short name ("web" and "wip").
    let joined = if target.chars().count() >= 4 { by_letters.max(by_sound) } else { by_letters };
    joined.max(by_words(spoken, &wanted))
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

fn ratio(left: &str, right: &str) -> f32 {
    let longest = left.chars().count().max(right.chars().count());
    if longest == 0 {
        return 0.0;
    }
    #[allow(clippy::cast_precision_loss, reason = "names are short")]
    let apart = lexicon::distance(left, right) as f32 / longest as f32;
    1.0 - apart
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
