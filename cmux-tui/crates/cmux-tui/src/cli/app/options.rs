//! `--key value` options for the app commands; kept out of app.rs for its line budget.

use super::UsageError;

/// `--key value` / `--key=value` options (repeatable) and boolean flags.
pub(super) struct Options {
    values: Vec<(String, String)>,
    flags: Vec<String>,
}

impl Options {
    pub(super) fn parse(
        args: &[String],
        valued: &[&str],
        flags: &[&str],
    ) -> Result<Self, UsageError> {
        let messages = &crate::localization::catalog().app_control;
        let mut options = Options { values: Vec::new(), flags: Vec::new() };
        let mut index = 0;
        while let Some(arg) = args.get(index) {
            let arg = arg.as_str();
            let Some(name) = arg.strip_prefix("--") else {
                return Err(UsageError::new(messages.unexpected_argument.replace("{value}", arg)));
            };
            if let Some((name, value)) = name.split_once('=')
                && valued.contains(&name)
            {
                options.values.push((name.into(), value.into()));
            } else if valued.contains(&name) {
                let value = args.get(index + 1).ok_or_else(|| {
                    UsageError::new(messages.missing_value.replace("{flag}", arg))
                })?;
                options.values.push((name.into(), value.clone()));
                index += 1;
            } else if flags.contains(&name) {
                options.flags.push(name.into());
            } else {
                return Err(UsageError::new(messages.unexpected_argument.replace("{value}", arg)));
            }
            index += 1;
        }
        Ok(options)
    }

    pub(super) fn value(&self, key: &str) -> Option<&str> {
        self.values.iter().rev().find(|(name, _)| name == key).map(|(_, value)| value.as_str())
    }

    pub(super) fn values(&self, key: &str) -> Vec<&str> {
        self.values
            .iter()
            .filter(|(name, _)| name == key)
            .map(|(_, value)| value.as_str())
            .collect()
    }

    pub(super) fn flag(&self, key: &str) -> bool {
        self.flags.iter().any(|flag| flag == key)
    }
}
