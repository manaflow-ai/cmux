//! The profile editor and Undo both apply a partial engine update.
use super::{Engine, Map, Value};

/// Match the host's startup route when an edit names or clears its
/// default. Named Chiefs inherit MUX_HARNESS from the brains config.
pub(crate) fn turn_harness_changed(before: Option<&str>, after: Option<&str>) -> bool {
    match (before, after) {
        (None, None) => false,
        (Some(a), Some(b)) => a != b,
        (Some(h), None) | (None, Some(h)) => {
            let configured = crate::chief_brains::configured_turn_harness();
            h != configured.as_deref().map(str::trim).filter(|s| !s.is_empty()).unwrap_or("claude")
        }
    }
}

impl Engine {
    /// A legacy record may predate the engine file mirror. Publish its
    /// initial settings once. A concurrent profile or direct edit wins.
    #[cfg(unix)]
    pub(crate) fn seed_if_missing(&self, home: &std::path::Path) -> anyhow::Result<()> {
        use std::fs::{self, DirBuilder, OpenOptions};
        use std::io::{ErrorKind, Write};
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

        let dir = home.join("optchat");
        let path = dir.join("engine.json");
        if self == &Self::default() || path.try_exists()? {
            return Ok(());
        }
        DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
        let tmp = dir.join(format!("engine-{}.tmp", uuid::Uuid::new_v4()));
        let mut out = OpenOptions::new().create_new(true).write(true).mode(0o600).open(&tmp)?;
        let result = (|| -> anyhow::Result<()> {
            serde_json::to_writer_pretty(&mut out, self)?;
            out.write_all(b"\n")?;
            out.sync_all()?;
            if let Err(error) = fs::hard_link(&tmp, path)
                && error.kind() != ErrorKind::AlreadyExists
            {
                return Err(error.into());
            }
            Ok(())
        })();
        let _ = fs::remove_file(tmp);
        result
    }

    pub(crate) fn apply(&mut self, fields: &Map<String, Value>) {
        let choice = |v: &Value| {
            v.as_str()
                .map(str::trim)
                .filter(|v| !v.is_empty() && *v != "default")
                .map(str::to_owned)
        };
        if let Some(value) = fields.get("harness") {
            let next = choice(value);
            if turn_harness_changed(self.harness.as_deref(), next.as_deref()) {
                self.model = None;
                self.effort = None;
            }
            self.harness = next;
        }
        if let Some(value) = fields.get("model") {
            self.model = choice(value);
        }
        if let Some(value) = fields.get("effort") {
            self.effort = choice(value);
        }
    }

    pub(super) fn restore_fields(&self, target: &Self, fields: &mut Map<String, Value>) {
        // A switch clears omitted choices. Include the target's choices
        // even when the two revisions happen to name the same model.
        for (key, current, prior) in [
            ("harness", &self.harness, &target.harness),
            ("model", &self.model, &target.model),
            ("effort", &self.effort, &target.effort),
        ] {
            if current != prior || (self.harness != target.harness && prior.is_some()) {
                fields.insert(key.into(), Value::String(prior.clone().unwrap_or_default()));
            }
        }
    }
}
