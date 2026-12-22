//! Words: splitting a transcript, the words that carry no meaning, numbers and near-equal words.

/// One spoken word and where it sits in the transcript.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Token {
    pub text: String,
    pub start: usize,
    pub end: usize,
}

/// Said around a command and never part of one.
const FILLERS: &[&str] = &[
    "a", "an", "the", "my", "please", "um", "uh", "uhm", "erm", "hmm", "just", "okay", "ok", "hey",
    "so", "now", "chief's", "actually", "me", "for", "this", "that", "of",
];

/// Openers of a polite request, dropped from its front, longest first.
const OPENERS: &[&[&str]] = &[
    &["i", "would", "like", "you", "to"],
    &["i", "would", "like", "to"],
    &["i", "want", "you", "to"],
    &["i'd", "like", "you", "to"],
    &["i'd", "like", "to"],
    &["i", "want", "to"],
    &["i", "need", "to"],
    &["can", "you"],
    &["could", "you"],
    &["would", "you"],
    &["will", "you"],
    &["can", "we"],
    &["let's"],
    &["lets"],
    &["let", "us"],
    &["yo"],
];

/// Openers that turn a command around: what follows was not asked for.
const NEGATIONS: &[&[&str]] = &[&["don't"], &["dont"], &["do", "not"], &["never"], &["not"]];

/// The words of `text`, lowercase, with their places. An apostrophe stays inside its word.
pub fn tokens(text: &str) -> Vec<Token> {
    let mut found = Vec::new();
    let mut open: Option<(usize, String)> = None;
    for (at, character) in text.char_indices() {
        let quote = matches!(character, '\'' | '\u{2019}');
        if character.is_alphanumeric() || (quote && open.is_some()) {
            let (_, word) = open.get_or_insert_with(|| (at, String::new()));
            if quote { word.push('\'') } else { word.extend(character.to_lowercase()) }
        } else if let Some((start, word)) = open.take() {
            push(&mut found, start, at, word);
        }
    }
    if let Some((start, word)) = open {
        push(&mut found, start, text.len(), word);
    }
    found
}

fn push(found: &mut Vec<Token>, start: usize, end: usize, word: String) {
    let trimmed = word.trim_end_matches('\'').to_owned();
    if !trimmed.is_empty() {
        found.push(Token { text: trimmed, start, end });
    }
}

pub fn is_filler(word: &str) -> bool {
    FILLERS.contains(&word)
}

fn starts_with(tokens: &[Token], words: &[&str]) -> bool {
    tokens.len() >= words.len() && tokens.iter().zip(words).all(|(token, word)| token.text == *word)
}

/// `tokens` without the polite opener and the fillers before it ("hey, can you please open").
pub fn command(tokens: &[Token]) -> &[Token] {
    let mut rest = tokens;
    loop {
        if let Some(first) = rest.first()
            && is_filler(&first.text)
        {
            rest = &rest[1..];
        } else if let Some(opener) = OPENERS.iter().find(|opener| starts_with(rest, opener)) {
            rest = &rest[opener.len()..];
        } else {
            return rest;
        }
    }
}

/// Whether the command says not to do it.
pub fn is_negated(command: &[Token]) -> bool {
    !starts_with(command, &["never", "mind"])
        && NEGATIONS.iter().any(|negation| starts_with(command, negation))
}

/// Whether `spoken` is `wanted`, or one slip of the recognizer away from it: 1, 0.9, or None.
/// Short words must be exact ("tab" is not "tap" unless the phrase lists it).
pub fn same_word(spoken: &str, wanted: &str) -> Option<f32> {
    if spoken == wanted {
        return Some(1.0);
    }
    let shorter = spoken.chars().count().min(wanted.chars().count());
    if shorter < 5 {
        return None;
    }
    let [spoken, wanted] = [spoken, wanted].map(|word| word.chars().collect::<Vec<char>>());
    (spoken.len().abs_diff(wanted.len()) <= 1 && distance(&spoken, &wanted) == 1).then_some(0.9)
}

/// Levenshtein distance in characters.
pub fn distance(left: &[char], right: &[char]) -> usize {
    let mut row: Vec<usize> = (0..=right.len()).collect();
    for (i, a) in left.iter().enumerate() {
        let mut corner = i;
        let mut last = i + 1;
        for (j, b) in right.iter().enumerate() {
            let above = row.get(j + 1).copied().unwrap_or(usize::MAX - 1);
            let next = (corner + usize::from(a != b)).min(above + 1).min(last + 1);
            if let Some(cell) = row.get_mut(j) {
                *cell = last;
            }
            corner = above;
            last = next;
        }
        if let Some(cell) = row.last_mut() {
            *cell = last;
        }
    }
    row.last().copied().unwrap_or(0)
}

/// The number a word says: digits, a number word or an ordinal ("3", "three", "third", "3rd").
pub fn number(word: &str) -> Option<i64> {
    const WORDS: &[(&str, &str)] = &[
        ("zero", "zeroth"),
        ("one", "first"),
        ("two", "second"),
        ("three", "third"),
        ("four", "fourth"),
        ("five", "fifth"),
        ("six", "sixth"),
        ("seven", "seventh"),
        ("eight", "eighth"),
        ("nine", "ninth"),
        ("ten", "tenth"),
        ("eleven", "eleventh"),
        ("twelve", "twelfth"),
        ("thirteen", "thirteenth"),
        ("fourteen", "fourteenth"),
        ("fifteen", "fifteenth"),
        ("sixteen", "sixteenth"),
        ("seventeen", "seventeenth"),
        ("eighteen", "eighteenth"),
        ("nineteen", "nineteenth"),
        ("twenty", "twentieth"),
    ];
    if let Ok(value) = word.parse() {
        return Some(value);
    }
    if let Some(at) =
        WORDS.iter().position(|(cardinal, ordinal)| word == *cardinal || word == *ordinal)
    {
        return i64::try_from(at).ok();
    }
    let digits = ["st", "nd", "rd", "th"].iter().find_map(|suffix| word.strip_suffix(suffix))?;
    digits.parse().ok()
}

/// The letter a recognizer wrote as a word: "see mux" is "cmux", "h q" and "aitch queue" are "hq".
pub fn letter(word: &str) -> Option<&'static str> {
    Some(match word {
        "see" | "sea" => "c",
        "bee" => "b",
        "dee" => "d",
        "gee" => "g",
        "aitch" => "h",
        "jay" => "j",
        "kay" => "k",
        "em" => "m",
        "pee" => "p",
        "queue" | "cue" => "q",
        "are" => "r",
        "tea" | "tee" => "t",
        "you" => "u",
        "ex" => "x",
        "why" => "y",
        _ => return None,
    })
}
