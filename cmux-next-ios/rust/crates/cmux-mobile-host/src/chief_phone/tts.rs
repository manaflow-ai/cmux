//! Text to speech for a call: the reply as plain words (cmux-message-preview), split into
//! sentences, each synthesized on the Mac by `/usr/bin/say` as 8 kHz 16-bit WAV.

use std::path::PathBuf;

use anyhow::{Context, Result, bail};

use super::BoxFuture;

/// Text to speech.
pub trait Speaker: Send + Sync {
    /// `sentence` as mono PCM16 at 8 kHz.
    fn synthesize(&self, sentence: String) -> BoxFuture<'_, Result<Vec<i16>>>;
}

/// macOS `say`. `CMUX_CHIEF_PHONE_VOICE` picks its voice (`say -v '?'` lists them);
/// `CMUX_CHIEF_PHONE_SAY` names another program with the same arguments (tests, other systems).
#[derive(Debug, Clone)]
pub struct Say {
    pub program: PathBuf,
    pub voice: Option<String>,
}

impl Default for Say {
    fn default() -> Self {
        Self {
            program: std::env::var_os("CMUX_CHIEF_PHONE_SAY")
                .map_or_else(|| PathBuf::from("/usr/bin/say"), PathBuf::from),
            voice: std::env::var("CMUX_CHIEF_PHONE_VOICE").ok().filter(|v| !v.trim().is_empty()),
        }
    }
}

impl Say {
    async fn run(&self, sentence: String) -> Result<Vec<i16>> {
        let stem = std::env::temp_dir().join(format!("cmux-chief-phone-{}", uuid::Uuid::new_v4().simple()));
        let (text_path, wav_path) = (stem.with_extension("txt"), stem.with_extension("wav"));
        // The text goes in a file: a sentence that starts with `-` is never an option.
        tokio::fs::write(&text_path, sentence.as_bytes()).await.context("say: text file")?;
        let mut command = tokio::process::Command::new(&self.program);
        command
            .arg("-o")
            .arg(&wav_path)
            .arg("--file-format=WAVE")
            .arg("--data-format=LEI16@8000")
            .arg("-f")
            .arg(&text_path)
            .kill_on_drop(true);
        if let Some(voice) = &self.voice {
            command.arg("-v").arg(voice);
        }
        let status = command.status().await;
        let wav = tokio::fs::read(&wav_path).await;
        let _ = tokio::fs::remove_file(&text_path).await;
        let _ = tokio::fs::remove_file(&wav_path).await;
        let status = status.context("say did not start")?;
        if !status.success() {
            bail!("say exited with {status}");
        }
        let (samples, rate) = super::wav::decode(&wav.context("say wrote no file")?)?;
        Ok(super::media::resample(&samples, rate, super::media::SAMPLE_RATE))
    }
}

impl Speaker for Say {
    fn synthesize(&self, sentence: String) -> BoxFuture<'_, Result<Vec<i16>>> {
        Box::pin(self.run(sentence))
    }
}

/// A reply's Markdown as the words a voice says: each line's words (links as their labels, no
/// emphasis or code markers, a table by its titles), each line ending as a sentence.
pub fn plain_words(markdown: &str) -> String {
    let lines = cmux_message_preview::lines(markdown, &cmux_message_preview::Words::english());
    let mut out = String::new();
    for line in lines {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(line);
        if !line.ends_with(['.', '!', '?', ':', ';']) {
            out.push('.');
        }
    }
    out
}

/// `text` as sentences: split after `.`, `!` or `?` followed by a space (not inside a number
/// like `3.5` or after a short abbreviation like `e.g.`), long ones split again at a comma.
pub fn sentences(text: &str) -> Vec<String> {
    const LONG: usize = 220;
    let mut out = Vec::new();
    let mut current = String::new();
    let chars: Vec<char> = text.chars().collect();
    for (i, &c) in chars.iter().enumerate() {
        current.push(c);
        let next = chars.get(i + 1).copied();
        let ends = matches!(c, '.' | '!' | '?') && next.is_none_or(char::is_whitespace);
        let abbreviation = c == '.' && {
            let word = current.trim_end_matches('.').rsplit(char::is_whitespace).next().unwrap_or("");
            matches!(
                word.to_ascii_lowercase().as_str(),
                "e.g" | "i.e" | "mr" | "mrs" | "ms" | "dr" | "vs" | "etc"
            )
        };
        let long_comma = c == ',' && current.chars().count() > LONG && next.is_some_and(char::is_whitespace);
        if (ends && !abbreviation) || long_comma {
            let sentence = current.trim();
            if !sentence.is_empty() {
                out.push(sentence.to_owned());
            }
            current.clear();
        }
    }
    let rest = current.trim();
    if !rest.is_empty() {
        out.push(rest.to_owned());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn markdown_becomes_words_and_sentences() {
        let reply = "**Done.** Both PRs merged, see [PR 12](https://x/12).\n\n- CI is green\n- 3.5 GB freed\n\nAnything else?";
        let words = plain_words(reply);
        assert_eq!(words, "Done. Both PRs merged, see PR 12. CI is green. 3.5 GB freed. Anything else?");
        assert_eq!(
            sentences(&words),
            ["Done.", "Both PRs merged, see PR 12.", "CI is green.", "3.5 GB freed.", "Anything else?"]
        );
        assert_eq!(
            sentences("Use a flag, e.g. the dry run. Then go"),
            ["Use a flag, e.g. the dry run.", "Then go"]
        );
        assert!(sentences("   ").is_empty());
    }

    /// The real `say`, on a Mac only.
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn say_writes_8khz_speech() {
        let pcm = Say { program: "/usr/bin/say".into(), voice: None }
            .synthesize("Hi, it's Chief.".into())
            .await
            .unwrap();
        // About a second of audio at 8 kHz.
        assert!(pcm.len() > 2000 && pcm.len() < 40_000, "{} samples", pcm.len());
        assert!(pcm.iter().any(|s| s.unsigned_abs() > 500));
    }
}
