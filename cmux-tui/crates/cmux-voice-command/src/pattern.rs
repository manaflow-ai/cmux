//! Phrases: `(open|go to) [the] {workspace} [workspace]` as the plain word sequences it allows.

/// One place in a phrase.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Part {
    Word(String),
    Slot(String),
}

/// A phrase allows at most this many sequences; a longer one is cut (a test in the app counts them).
const LIMIT: usize = 512;

/// Every word sequence `phrase` allows. Fillers are dropped from it, as they are from speech.
pub fn expand(phrase: &str) -> Vec<Vec<Part>> {
    let mut sequences: Vec<Vec<Part>> = vec![Vec::new()];
    let mut rest = phrase.trim();
    while let Some(first) = rest.chars().next() {
        let (choices, after) = match first {
            '(' => group(rest, ')', false),
            '[' => group(rest, ']', true),
            _ => {
                let end = rest.find(['(', '[']).unwrap_or(rest.len());
                (vec![words(&rest[..end])], &rest[end..])
            }
        };
        let mut next = Vec::new();
        for sequence in &sequences {
            for choice in &choices {
                if next.len() < LIMIT {
                    next.push(sequence.iter().chain(choice).cloned().collect());
                }
            }
        }
        sequences = next;
        rest = after.trim_start();
    }
    sequences.retain(|sequence| !sequence.is_empty());
    sequences.sort_by_key(|sequence| std::cmp::Reverse(sequence.len()));
    sequences.dedup();
    sequences
}

/// The choices of the group `text` starts with, and the text after it.
fn group(text: &str, close: char, optional: bool) -> (Vec<Vec<Part>>, &str) {
    let inner = &text[1..];
    let (body, after) = inner.split_once(close).unwrap_or((inner, ""));
    let mut choices: Vec<Vec<Part>> = body.split('|').map(words).collect();
    if optional {
        choices.push(Vec::new());
    }
    (choices, after)
}

fn words(text: &str) -> Vec<Part> {
    text.split_whitespace()
        .filter_map(|word| match word.strip_prefix('{').and_then(|slot| slot.strip_suffix('}')) {
            Some(slot) => Some(Part::Slot(slot.to_owned())),
            None if crate::lexicon::is_filler(word) => None,
            None => Some(Part::Word(word.to_lowercase())),
        })
        .collect()
}
