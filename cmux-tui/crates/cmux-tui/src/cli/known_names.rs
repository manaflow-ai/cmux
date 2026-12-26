//! Which machine each name meant when `--machine NAME` last ran there.
//!
//! A machine names itself, so a name alone says little about who answers to it: when `studio`
//! is another machine than last time, the command is refused with both ids. The person then
//! names the machine by its id once, and the name means that machine from then on.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

const FILE: &str = "machine-names.json";
/// Far more names than one person has machines; the file never grows past it.
const MAX_NAMES: usize = 512;

pub(super) struct KnownNames {
    /// `None` with no state directory: nothing is remembered, nothing is refused.
    file: Option<PathBuf>,
}

impl KnownNames {
    pub(super) fn of_this_user() -> Self {
        Self { file: crate::feature_flags::state_root().map(|root| root.join(FILE)) }
    }

    #[cfg(test)]
    pub(super) fn at(dir: &Path) -> Self {
        Self { file: Some(dir.join(FILE)) }
    }

    /// The error for `name` when it meant another machine than `id` before.
    pub(super) fn check(&self, name: &str, id: &str) -> Result<(), Value> {
        match self.read().get(&key(name)) {
            Some(before) if before != id => Err(changed(name, before, id)),
            _ => Ok(()),
        }
    }

    pub(super) fn knows(&self, name: &str) -> bool {
        self.read().contains_key(&key(name))
    }

    /// The names of `names` that are kept mean the machine `id` from now on.
    pub(super) fn follow<'a>(&self, names: impl IntoIterator<Item = &'a str>, id: &str) {
        let kept = self.read();
        self.remember(names.into_iter().filter(|name| kept.contains_key(&key(name))), id);
    }

    /// `names` mean the machine `id`. Said on stderr when that cannot be kept: the next use of
    /// the name is then a first one again.
    pub(super) fn remember<'a>(&self, names: impl IntoIterator<Item = &'a str>, id: &str) {
        let Some(file) = &self.file else { return };
        let mut known = self.read();
        let before = known.clone();
        for name in names {
            if known.len() < MAX_NAMES || known.contains_key(&key(name)) {
                known.insert(key(name), id.to_owned());
            }
        }
        if known != before
            && let Err(error) = write(file, &known)
        {
            eprintln!("cmux: can't remember which machine the name means: {error}");
        }
    }

    fn read(&self) -> BTreeMap<String, String> {
        self.file
            .as_ref()
            .and_then(|file| std::fs::read(file).ok())
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
            .and_then(|kept| serde_json::from_value(kept.get("names")?.clone()).ok())
            .unwrap_or_default()
    }
}

/// Names match in any case, as the routes match them.
fn key(name: &str) -> String {
    name.to_lowercase()
}

/// Beside, then renamed: a reader never sees half a file.
fn write(file: &Path, names: &BTreeMap<String, String>) -> std::io::Result<()> {
    let dir = file.parent().unwrap_or(Path::new("."));
    std::fs::create_dir_all(dir)?;
    let mut beside = tempfile::NamedTempFile::new_in(dir)?;
    std::io::Write::write_all(&mut beside, json!({"names": names}).to_string().as_bytes())?;
    beside.persist(file).map(drop).map_err(|error| error.error)
}

fn changed(name: &str, before: &str, now: &str) -> Value {
    json!({
        "code": "machine.changed",
        "message": format!(
            "{name} was the machine {before} and is {now} now; nothing was sent. If that is the \
             machine you mean, run this once with `--machine {now}`: {name} then means it"
        ),
        "details": {"machine": name, "knownId": before, "id": now},
        "retryable": false,
    })
}
