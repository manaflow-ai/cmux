//! The shared grammar for events exposed by cmux.
///
/// Event classes are lowercase dotted names (agent.turn.completed). Event
/// patterns use * for one segment and ** for zero or more segments. Keeping
/// parsing here lets journals, automations, and webhook sinks agree on the
/// same matching rules.

use std::fmt;

use serde::{Deserialize, Serialize};

const LEGACY_ALIASES: &[(&str, &str)] = &[
    ("agent-idle", "agent.state.idle"),
    ("agent-needs-input", "agent.state.needs-input"),
    ("pr-opened", "pr.opened"),
];

/// A validated event class such as workspace.closed.
#[derive(Clone, Debug, Eq, Hash, Ord, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(transparent)]
pub struct EventClass(String);

impl EventClass {
    pub fn parse(value: &str) -> Result<Self, EventPatternError> {
        validate_name(value, false)?;
        Ok(Self(value.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn canonical_name(&self) -> &str {
        LEGACY_ALIASES
            .iter()
            .find_map(|(alias, canonical)| (*alias == self.0).then_some(*canonical))
            .unwrap_or(&self.0)
    }

    pub fn is_legacy_alias(&self) -> bool {
        self.canonical_name() != self.0
    }
}

impl AsRef<str> for EventClass {
    fn as_ref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Display for EventClass {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

impl TryFrom<String> for EventClass {
    type Error = EventPatternError;

    fn try_from(value: String) -> Result<Self, Self::Error> {
        Self::parse(&value)
    }
}

impl TryFrom<&str> for EventClass {
    type Error = EventPatternError;

    fn try_from(value: &str) -> Result<Self, Self::Error> {
        Self::parse(value)
    }
}

/// A glob over event class segments.
#[derive(Clone, Debug, Eq, Hash, Ord, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(transparent)]
pub struct EventPattern(String);

impl EventPattern {
    pub fn parse(value: &str) -> Result<Self, EventPatternError> {
        validate_name(value, true)?;
        Ok(Self(value.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn matches(&self, class: &EventClass) -> bool {
        let pattern = canonical_segments(self.as_str());
        let class = class.canonical_name().split('.').collect::<Vec<_>>();
        let mut table = vec![vec![false; class.len() + 1]; pattern.len() + 1];
        table[0][0] = true;
        for (row, segment) in pattern.iter().enumerate() {
            for column in 0..=class.len() {
                if !table[row][column] {
                    continue;
                }
                if *segment == "**" {
                    table[row + 1][column] = true;
                    if column < class.len() {
                        table[row][column + 1] = true;
                    }
                } else if column < class.len()
                    && (*segment == "*" || *segment == class[column])
                {
                    table[row + 1][column + 1] = true;
                }
            }
        }
        table[pattern.len()][class.len()]
    }
}

impl AsRef<str> for EventPattern {
    fn as_ref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Display for EventPattern {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

impl TryFrom<String> for EventPattern {
    type Error = EventPatternError;

    fn try_from(value: String) -> Result<Self, Self::Error> {
        Self::parse(&value)
    }
}

impl TryFrom<&str> for EventPattern {
    type Error = EventPatternError;

    fn try_from(value: &str) -> Result<Self, Self::Error> {
        Self::parse(value)
    }
}

/// Why an event class or pattern was rejected.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum EventPatternError {
    Empty,
    EmptySegment,
    InvalidSegment(String),
    InvalidWildcard(String),
}

impl fmt::Display for EventPatternError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Empty => formatter.write_str("event name cannot be empty"),
            Self::EmptySegment => formatter.write_str("event name cannot contain empty segments"),
            Self::InvalidSegment(segment) => write!(formatter, "invalid event segment '{segment}'"),
            Self::InvalidWildcard(segment) => write!(formatter, "invalid event wildcard '{segment}'"),
        }
    }
}

impl std::error::Error for EventPatternError {}

fn validate_name(value: &str, allow_wildcards: bool) -> Result<(), EventPatternError> {
    if value.is_empty() {
        return Err(EventPatternError::Empty);
    }
    for segment in value.split('.') {
        if segment.is_empty() {
            return Err(EventPatternError::EmptySegment);
        }
        if allow_wildcards && matches!(segment, "*" | "**") {
            continue;
        }
        if segment.contains('*') {
            return Err(EventPatternError::InvalidWildcard(segment.to_owned()));
        }
        if !segment.bytes().all(|byte| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'_' | b'-')
        }) {
            return Err(EventPatternError::InvalidSegment(segment.to_owned()));
        }
    }
    Ok(())
}

fn canonical_segments(value: &str) -> Vec<&str> {
    if let Some((_, canonical)) = LEGACY_ALIASES.iter().find(|(alias, _)| *alias == value) {
        canonical.split('.').collect()
    } else {
        value.split('.').collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_dotted_classes_and_wildcards() {
        let class = EventClass::parse("agent.turn.completed").unwrap();
        assert!(EventPattern::parse("agent.turn.completed").unwrap().matches(&class));
        assert!(EventPattern::parse("agent.*.completed").unwrap().matches(&class));
        assert!(EventPattern::parse("agent.**").unwrap().matches(&class));
        assert!(EventPattern::parse("**").unwrap().matches(&class));
        assert!(!EventPattern::parse("agent.*.started").unwrap().matches(&class));
        assert!(!EventPattern::parse("agent.*").unwrap().matches(&class));
    }

    #[test]
    fn double_star_matches_zero_segments() {
        let class = EventClass::parse("workspace").unwrap();
        assert!(EventPattern::parse("workspace.**").unwrap().matches(&class));
    }

    #[test]
    fn legacy_aliases_match_canonical_classes() {
        let alias = EventClass::parse("agent-idle").unwrap();
        let canonical = EventClass::parse("agent.state.idle").unwrap();
        let pattern = EventPattern::parse("agent-idle").unwrap();
        assert!(alias.is_legacy_alias());
        assert_eq!(alias.canonical_name(), canonical.as_str());
        assert!(pattern.matches(&canonical));
        assert!(EventPattern::parse("agent.state.*").unwrap().matches(&alias));
    }

    #[test]
    fn rejects_uppercase_empty_and_partial_wildcards() {
        assert_eq!(
            EventClass::parse("Agent.State"),
            Err(EventPatternError::InvalidSegment("Agent".into()))
        );
        assert_eq!(
            EventPattern::parse("agent..state"),
            Err(EventPatternError::EmptySegment)
        );
        assert_eq!(
            EventPattern::parse("agent.*.done*"),
            Err(EventPatternError::InvalidWildcard("done*".into()))
        );
    }
}
