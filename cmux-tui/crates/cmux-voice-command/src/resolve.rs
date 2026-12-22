//! The matcher.

use std::collections::{BTreeMap, HashMap};

use crate::catalog::{Argument, Catalog, Match, Outcome};
use crate::entity::{self, Named, Spoken};
use crate::lexicon::{self, Token};
use crate::pattern::{self, Part};
use crate::refusal;

/// A reading below this is no reading.
const ENOUGH: f32 = 0.74;
/// Two readings closer than this are equal.
const TIE: f32 = 0.05;
/// What one word the phrase does not have costs ("open up settings").
const EXTRA_WORD: f32 = 0.16;
/// What free text counts for as a name: any real name beats it.
const FREE_TEXT: f32 = 0.8;
/// A name this close was said in full, give or take a slip of the recognizer.
const SAID_IN_FULL: f32 = 0.95;
/// Every word as the catalog has it.
const WORD_FOR_WORD: f32 = 0.999;
/// How many readings a person is asked to choose from.
const CHOICES: usize = 4;

/// Words between two commands said in one breath, longest first.
const JOINTS: &[&[&str]] =
    &[&["and", "then"], &["and", "after", "that"], &["after", "that"], &["then"], &["and"]];

/// What `transcript` asks for among what `catalog` offers.
#[must_use]
pub fn resolve(transcript: &str, catalog: &Catalog) -> Outcome {
    let tokens = lexicon::tokens(transcript);
    let command = lexicon::command(&tokens);
    if command.is_empty() {
        return Outcome::Empty;
    }
    if lexicon::is_negated(command) {
        return Outcome::Unknown;
    }
    let matcher = Matcher::new(transcript, catalog);
    let whole = matcher.readings(command);
    if let Some(word) = refused(command, &whole) {
        return Outcome::Refused { word };
    }
    let splits: Vec<Split> = matcher
        .splits(command)
        .into_iter()
        .map(|(first, rest, said)| Split { readings: matcher.readings(first), rest, said })
        .collect();
    // The place that reads best is where the first command ends; the earliest of equals.
    let best = splits.iter().enumerate().filter(|(_, split)| !split.readings.is_empty()).reduce(
        |best, split| if score(&split.1.readings) > score(&best.1.readings) { split } else { best },
    );
    let free = whole.first().is_some_and(|best| {
        best.found.arguments.values().any(|argument| matches!(argument, Argument::Text { .. }))
    });
    // A whole reading wins ("open build and test" is one workspace) while it reads at least as well as
    // a part, unless it only took the words as free text ("scroll to the top and open settings"). A
    // long name is close to itself with a few words more, so close is not enough.
    let as_whole = !whole.is_empty()
        && !free
        && best.as_ref().is_none_or(|(_, split)| score(&whole) >= score(&split.readings));
    // One harmful part refuses all of it: half a request is not what was asked. Only a name said in
    // full may hold such a word.
    let from = best.as_ref().map_or(0, |(at, _)| *at);
    if !(as_whole && score(&whole) >= SAID_IN_FULL)
        && let Some(word) = splits
            .iter()
            .skip(from)
            .find_map(|split| refused(split.rest, &matcher.readings(split.rest)))
    {
        return Outcome::Refused { word };
    }
    match best {
        Some((_, split)) if !as_whole => decide(&split.readings, Some(split.said.clone())),
        _ => decide(&whole, None),
    }
}

/// A command and what follows it in the same breath.
struct Split<'t> {
    readings: Vec<Reading>,
    rest: &'t [Token],
    said: String,
}

fn score(readings: &[Reading]) -> f32 {
    readings.first().map_or(0.0, |best| best.found.score)
}

/// The harmful words `command` starts with, unless it is, word for word, something the app offers
/// ("close the sidebar", "quit listening", a choice on screen called "Release notes").
fn refused(command: &[Token], readings: &[Reading]) -> Option<String> {
    let word = refusal::harmful(command)?;
    (score(readings) < WORD_FOR_WORD).then_some(word)
}

/// One reading and its action's priority.
struct Reading {
    found: Match,
    priority: i32,
}

/// Runs the best reading unless another is as good.
fn decide(readings: &[Reading], rest: Option<String>) -> Outcome {
    let Some(best) = readings.first() else { return Outcome::Unknown };
    let equals: Vec<&Reading> = readings
        .iter()
        .filter(|other| {
            other.priority == best.priority && best.found.score - other.found.score < TIE
        })
        .collect();
    // The exact name wins over names that only contain it and over the same words as an alias,
    // whatever the margin.
    let exact = best.found.score >= WORD_FOR_WORD
        && equals.iter().filter(|other| best.found.score - other.found.score < 1e-4).count() == 1;
    if equals.len() > 1 && !exact {
        return Outcome::Choose {
            candidates: equals.into_iter().take(CHOICES).map(|one| one.found.clone()).collect(),
        };
    }
    Outcome::Run { found: best.found.clone(), rest }
}

struct Compiled<'a> {
    action: &'a crate::catalog::Action,
    sequences: Vec<Vec<Part>>,
}

struct Matcher<'a> {
    transcript: &'a str,
    actions: Vec<Compiled<'a>>,
    /// The catalog's names by slot, taken apart once: a sentence is compared with each many times.
    named: HashMap<&'a str, Vec<Named<'a>>>,
}

impl<'a> Matcher<'a> {
    fn new(transcript: &'a str, catalog: &'a Catalog) -> Self {
        let actions = catalog
            .actions
            .iter()
            .map(|action| Compiled {
                action,
                sequences: action
                    .phrases
                    .iter()
                    .flat_map(|phrase| pattern::expand(phrase))
                    .collect(),
            })
            .collect();
        let named = catalog
            .entities
            .iter()
            .map(|(slot, entities)| (slot.as_str(), entities.iter().map(Named::new).collect()))
            .collect();
        Self { transcript, actions, named }
    }

    /// Every reading of `command` that is good enough, best first: at most one per action and
    /// arguments.
    fn readings(&self, command: &[Token]) -> Vec<Reading> {
        let words: Vec<&Token> =
            command.iter().filter(|token| !lexicon::is_filler(&token.text)).collect();
        if words.is_empty() {
            return Vec::new();
        }
        let mut search = Search { matcher: self, words: &words, names: HashMap::new() };
        let mut found: Vec<Reading> = Vec::new();
        for compiled in &self.actions {
            for sequence in &compiled.sequences {
                for reading in search.read(sequence) {
                    if reading.score < ENOUGH {
                        continue;
                    }
                    let found_match = Match {
                        action: compiled.action.id.clone(),
                        arguments: reading.arguments,
                        score: reading.score,
                    };
                    match found.iter_mut().find(|one| {
                        one.found.action == found_match.action
                            && one.found.arguments == found_match.arguments
                    }) {
                        Some(same) => same.found.score = same.found.score.max(found_match.score),
                        None => found.push(Reading {
                            found: found_match,
                            priority: compiled.action.priority,
                        }),
                    }
                }
            }
        }
        let top = found.iter().map(|one| one.found.score).fold(0.0, f32::max);
        // Near the top, priority decides; below it, the score does.
        found.sort_by(|a, b| {
            let near = |one: &Reading| top - one.found.score < TIE;
            near(b)
                .cmp(&near(a))
                .then(if near(a) && near(b) {
                    b.priority.cmp(&a.priority)
                } else {
                    std::cmp::Ordering::Equal
                })
                .then(b.found.score.total_cmp(&a.found.score))
        });
        found
    }

    /// The places `command` could be two commands: the first one's words and the rest as said. The
    /// rest must begin the way some command does, so a name with "and" in it is left whole.
    fn splits<'t>(&self, command: &'t [Token]) -> Vec<(&'t [Token], &'t [Token], String)> {
        let mut found = Vec::new();
        let mut at = 1;
        while at < command.len() {
            let joint = JOINTS.iter().find(|joint| {
                command.len() > at + joint.len()
                    && joint.iter().enumerate().all(|(i, word)| command[at + i].text == *word)
            });
            let Some(joint) = joint else {
                at += 1;
                continue;
            };
            let rest = lexicon::command(&command[at + joint.len()..]);
            if let Some(first) = rest.first()
                && (self.begins_a_command(&first.text) || refusal::harmful(rest).is_some())
            {
                found.push((&command[..at], rest, self.transcript[first.start..].to_owned()));
            }
            at += joint.len();
        }
        found
    }

    fn begins_a_command(&self, word: &str) -> bool {
        self.actions.iter().flat_map(|compiled| &compiled.sequences).any(|sequence| {
            matches!(sequence.first(), Some(Part::Word(first)) if lexicon::same_word(word, first).is_some())
        })
    }
}

/// How one word sequence reads.
#[derive(Clone, Default)]
struct Partial {
    arguments: BTreeMap<String, Argument>,
    literal: f32,
    literals: usize,
    named: f32,
    names: usize,
    extra: usize,
}

struct Scored {
    arguments: BTreeMap<String, Argument>,
    score: f32,
}

struct Search<'a> {
    matcher: &'a Matcher<'a>,
    words: &'a [&'a Token],
    /// The things words `from..to` could name in a slot, kept for the whole search.
    names: HashMap<(String, usize, usize), Vec<(Argument, f32)>>,
}

impl Search<'_> {
    fn read(&mut self, sequence: &[Part]) -> Vec<Scored> {
        let mut done = Vec::new();
        self.step(sequence, 0, &Partial::default(), &mut done);
        done.into_iter()
            .map(|partial| {
                #[allow(clippy::cast_precision_loss, reason = "word counts are tiny")]
                let mean =
                    |sum: f32, count: usize| if count == 0 { 1.0 } else { sum / count as f32 };
                let words = mean(partial.literal, partial.literals);
                let score = if partial.names == 0 {
                    words
                } else {
                    0.3 * words + 0.7 * mean(partial.named, partial.names)
                };
                #[allow(clippy::cast_precision_loss, reason = "at most one")]
                let extra = partial.extra as f32 * EXTRA_WORD;
                Scored { arguments: partial.arguments, score: score - extra }
            })
            .collect()
    }

    fn step(&mut self, sequence: &[Part], at: usize, partial: &Partial, done: &mut Vec<Partial>) {
        let Some((part, after)) = sequence.split_first() else {
            if at == self.words.len() {
                done.push(partial.clone());
            } else if at + 1 == self.words.len() && partial.extra == 0 && partial.literals >= 2 {
                done.push(Partial { extra: 1, ..partial.clone() });
            }
            return;
        };
        if at >= self.words.len() {
            return;
        }
        match part {
            Part::Word(wanted) => {
                if let Some(quality) = lexicon::same_word(&self.words[at].text, wanted) {
                    let mut next = partial.clone();
                    next.literal += quality;
                    next.literals += 1;
                    self.step(after, at + 1, &next, done);
                } else if partial.extra == 0 && partial.literals >= 1 {
                    // One stray word inside the phrase.
                    let next = Partial { extra: 1, ..partial.clone() };
                    self.step(sequence, at + 1, &next, done);
                }
            }
            Part::Slot(slot) if slot == "text" => {
                // Everything after the last matched word, as it was said, fillers included.
                let start = if at == 0 { self.words[0].start } else { self.words[at - 1].end };
                let end = self.words[self.words.len() - 1].end;
                let value = self.matcher.transcript[start..end]
                    .trim_start_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ':' | '.'))
                    .to_owned();
                let mut next = partial.clone();
                next.arguments.insert(slot.clone(), Argument::Text { value });
                next.named += FREE_TEXT;
                next.names += 1;
                done.push(next);
            }
            Part::Slot(slot) => {
                for to in at + 1..=self.words.len() {
                    for (argument, quality) in self.named(slot, at, to) {
                        let mut next = partial.clone();
                        next.arguments.insert(slot.clone(), argument);
                        next.named += quality;
                        next.names += 1;
                        self.step(after, to, &next, done);
                    }
                }
            }
        }
    }

    fn named(&mut self, slot: &str, from: usize, to: usize) -> Vec<(Argument, f32)> {
        let key = (slot.to_owned(), from, to);
        if let Some(known) = self.names.get(&key) {
            return known.clone();
        }
        let words = &self.words[from..to];
        let found = if slot == "number" {
            match words {
                [word] => lexicon::number(&word.text)
                    .map(|value| (Argument::Number { value }, 1.0))
                    .into_iter()
                    .collect(),
                _ => Vec::new(),
            }
        } else {
            let spoken = Spoken::new(words);
            self.matcher
                .named
                .get(slot)
                .into_iter()
                .flatten()
                .map(|one| (one, one.similarity(&spoken)))
                .filter(|(_, quality)| *quality >= entity::NAMES_IT)
                .map(|(one, quality)| (one.argument(), quality))
                .collect()
        };
        self.names.insert(key, found.clone());
        found
    }
}
