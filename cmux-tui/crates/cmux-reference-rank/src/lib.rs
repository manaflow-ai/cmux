//! Which repository a chat's `#N` means, by what the sentence around it says (Leo 2026-12-05:
//! "honestly cant we have fast semantic search?", after "wrong repo attribution" of
//! "dev-notes #19225" drawn as cmux#19225).
//!
//! The [`Index`] holds, for each repository and pull request number the chat page has read, the
//! words of its title, its branch and the repository's own name. [`Index::rank`] scores each
//! candidate repository that has the number against the sentence the number is in (BM25 over the
//! index's documents, with the repository's name counted twice: "the hq PR (#48531)", "two merged
//! platform PRs (#3447 and #3448)") and returns the candidates best first. No model, no
//! network, no allocation past the words: a ranking of a few candidates takes microseconds, so the
//! page asks once per chip as it draws.
//!
//! The page runs this as wasm (`wasm.rs`; webviews `chips/referenceRank.ts`); the documents come
//! from the pull request cache the chips already read (`chips/referenceExistence.ts`).

use std::collections::HashMap;

#[cfg(target_arch = "wasm32")]
mod wasm;

/// The most documents kept; past it the oldest go (a page reads a few hundred).
pub const MAX_DOCUMENTS: usize = 20_000;
/// The most words of one document or one sentence read.
const MAX_WORDS: usize = 96;
/// How much more a repository-name word counts than a title word.
const NAME_WEIGHT: f32 = 2.0;
/// BM25's term saturation and length normalisation.
const K1: f32 = 1.2;
const B: f32 = 0.75;

/// Words that say nothing about which repository is meant.
const STOP: &[&str] = &[
    "a", "an", "and", "are", "as", "at", "be", "been", "but", "by", "can", "do", "for", "from",
    "has", "have", "in", "into", "is", "it", "its", "no", "not", "of", "on", "one", "or", "so",
    "that", "the", "their", "then", "there", "this", "to", "up", "was", "we", "were", "what",
    "when", "which", "while", "will", "with", "you", "your", "i", "ll", "s", "t", "pr", "prs",
    "pull", "request", "issue", "fix", "fixes", "still", "now", "also", "once", "after", "before",
    "only", "just", "all", "any", "each",
];

/// Lowercase alphanumeric words of `text`, stop words and numbers out, a plural or tense ending
/// cut ("pauses", "paused" and "pausing" are "paus"), at most `MAX_WORDS`.
pub fn words(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    for raw in text.split(|c: char| !c.is_alphanumeric()) {
        if out.len() >= MAX_WORDS {
            break;
        }
        if raw.is_empty() || raw.chars().all(|c| c.is_ascii_digit()) {
            continue;
        }
        let lower = raw.to_lowercase();
        if lower.chars().count() < 2 || STOP.contains(&lower.as_str()) {
            continue;
        }
        out.push(stem(&lower));
    }
    out
}

fn stem(word: &str) -> String {
    for ending in ["ing", "ed", "es", "s", "e"] {
        if let Some(root) = word.strip_suffix(ending)
            && root.chars().count() >= 3
        {
            return root.to_string();
        }
    }
    word.to_string()
}

/// The words a repository's name gives (`acme/team-hq`: "team", "hq" and
/// "team-hq" itself, not the owner).
fn name_words(repository: &str) -> Vec<String> {
    let name = repository.rsplit('/').next().unwrap_or(repository).to_lowercase();
    let mut out = words(&name);
    if name.contains(['-', '_', '.']) {
        out.push(name);
    }
    out
}

struct Document {
    /// Each word and how often it counts (a name word `NAME_WEIGHT` times).
    terms: Vec<(String, f32)>,
    length: f32,
    order: u64,
}

/// The `repositories` the sentence names: by the whole name (`team-hq`, `dev-notes`) or a
/// part of it no other of them has (`hq`), so `hq #48596` asks about acme/team-hq even
/// when the chat never linked it. Their order is kept.
pub fn named_in<'a>(sentence: &str, repositories: &[&'a str]) -> Vec<&'a str> {
    let said = words(sentence);
    let raw: Vec<String> = sentence
        .split(|c: char| !(c.is_alphanumeric() || matches!(c, '-' | '_' | '.')))
        .map(|w| w.trim_matches('.').to_lowercase())
        .collect();
    let names: Vec<Vec<String>> = repositories.iter().map(|r| name_words(r)).collect();
    let mut out = Vec::new();
    for (index, (repository, own)) in repositories.iter().zip(&names).enumerate() {
        let whole = repository.rsplit('/').next().unwrap_or(repository).to_lowercase();
        let named = raw.contains(&whole)
            || own.iter().any(|part| {
                said.contains(part)
                    && part.chars().count() >= 2
                    && names
                        .iter()
                        .enumerate()
                        .all(|(other, theirs)| other == index || !theirs.contains(part))
                    && repositories.iter().enumerate().all(|(other, r)| {
                        other == index || r.rsplit('/').next().unwrap_or(r).to_lowercase() != *part
                    })
            });
        if named && !out.iter().any(|kept: &&str| kept.eq_ignore_ascii_case(repository)) {
            out.push(*repository);
        }
    }
    out
}

/// Pull request number and repository to its words.
#[derive(Default)]
pub struct Index {
    documents: HashMap<(String, u64), Document>,
    /// How many documents have each word.
    frequency: HashMap<String, u32>,
    total_length: f32,
    next: u64,
}

/// One candidate's score; the best first in [`Index::rank`].
#[derive(Debug, Clone, PartialEq)]
pub struct Ranked {
    pub repository: String,
    pub score: f32,
}

impl Index {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn len(&self) -> usize {
        self.documents.len()
    }

    pub fn is_empty(&self) -> bool {
        self.documents.is_empty()
    }

    /// Whether `repository` has a document for `number`.
    pub fn has(&self, repository: &str, number: u64) -> bool {
        self.documents.contains_key(&(repository.to_lowercase(), number))
    }

    /// Keeps `repository`'s pull request `number`: its title and any more words (its branch).
    /// Putting it again replaces it.
    pub fn put(&mut self, repository: &str, number: u64, text: &str) {
        let key = (repository.to_lowercase(), number);
        self.remove(&key);
        if self.documents.len() >= MAX_DOCUMENTS
            && let Some(oldest) =
                self.documents.iter().min_by_key(|(_, d)| d.order).map(|(k, _)| k.clone())
        {
            self.remove(&oldest);
        }
        let mut counts: HashMap<String, f32> = HashMap::new();
        for word in words(text) {
            *counts.entry(word).or_default() += 1.0;
        }
        for word in name_words(repository) {
            *counts.entry(word).or_default() += NAME_WEIGHT;
        }
        let length: f32 = counts.values().sum();
        for word in counts.keys() {
            let seen = self.frequency.entry(word.clone()).or_default();
            *seen = seen.saturating_add(1);
        }
        self.total_length += length;
        self.next = self.next.saturating_add(1);
        let terms = counts.into_iter().collect();
        self.documents.insert(key, Document { terms, length, order: self.next });
    }

    fn remove(&mut self, key: &(String, u64)) {
        let Some(document) = self.documents.remove(key) else { return };
        self.total_length -= document.length;
        for (word, _) in &document.terms {
            if let Some(count) = self.frequency.get_mut(word) {
                *count = count.saturating_sub(1);
                if *count == 0 {
                    self.frequency.remove(word);
                }
            }
        }
    }

    /// The `candidates` that have pull request `number`, best match for `sentence` first; a tie
    /// keeps the candidates' order (the folder's repository, then the ones the chat linked). Empty
    /// when none has it.
    pub fn rank(&self, sentence: &str, number: u64, candidates: &[&str]) -> Vec<Ranked> {
        let query = words(sentence);
        let count = self.documents.len().max(1) as f32;
        let average = (self.total_length / count).max(1.0);
        let mut out: Vec<(usize, Ranked)> = Vec::new();
        for (place, repository) in candidates.iter().enumerate() {
            let key = (repository.to_lowercase(), number);
            if out.iter().any(|(_, r)| r.repository.eq_ignore_ascii_case(repository)) {
                continue;
            }
            let Some(document) = self.documents.get(&key) else { continue };
            let mut score = 0.0;
            for (word, weight) in &document.terms {
                if !query.contains(word) {
                    continue;
                }
                let df = *self.frequency.get(word).unwrap_or(&0) as f32;
                let idf = (1.0 + (count - df + 0.5) / (df + 0.5)).ln();
                let norm = K1 * (1.0 - B + B * document.length / average);
                score += idf * weight * (K1 + 1.0) / (weight + norm);
            }
            out.push((place, Ranked { repository: (*repository).to_string(), score }));
        }
        out.sort_by(|(pa, a), (pb, b)| b.score.total_cmp(&a.score).then(pa.cmp(pb)));
        out.into_iter().map(|(_, r)| r).collect()
    }
}

#[cfg(test)]
mod tests;
