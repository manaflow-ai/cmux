//! A workspace row's value: what the app draws in the row (an opaque
//! payload the app encodes), plus the few fields the plan reads, under one
//! version. Versions grow by one per change across the whole store, so the
//! app can tell whether a cell drew the latest value by comparing two
//! numbers.

use std::sync::Arc;

/// What the app sends for one live workspace.
#[derive(Debug, Clone, PartialEq)]
pub struct RowInput {
    /// The daemon key (the app's `Workspace.id`).
    pub id: String,
    /// The workspace's resource id, which the sidebar document refers to
    /// it by; `None` until the daemon names one.
    pub resource: Option<String>,
    /// Its agent is waiting for the person (the Needs You section).
    pub needs_you: bool,
    pub title: String,
    /// Latest activity, seconds since 1970.
    pub last_activity: Option<f64>,
    /// The row's height class (the app's shape cache key): a change of
    /// shape redraws the row with a new height.
    pub shape: u8,
    /// What the row draws, encoded by the app; the store never reads it.
    pub payload: Vec<u8>,
}

/// A stored row value.
#[derive(Debug, Clone, PartialEq)]
pub struct RowValue {
    pub version: u64,
    pub resource: Option<Arc<str>>,
    pub needs_you: bool,
    pub title: Arc<str>,
    pub last_activity: Option<f64>,
    pub shape: u8,
    pub payload: Arc<[u8]>,
}

/// How a new input differs from the stored value.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Difference {
    /// Anything at all: the value gets a new version.
    pub any: bool,
    pub needs_you: bool,
    pub resource: bool,
    pub shape: bool,
    /// Title or activity: matters when a group sorts by them.
    pub sort_keys: bool,
}

impl RowValue {
    pub fn from_input(input: &RowInput, version: u64) -> RowValue {
        RowValue {
            version,
            resource: input.resource.as_deref().map(Arc::from),
            needs_you: input.needs_you,
            title: Arc::from(input.title.as_str()),
            last_activity: input.last_activity,
            shape: input.shape,
            payload: Arc::from(input.payload.as_slice()),
        }
    }

    pub fn difference(&self, input: &RowInput) -> Difference {
        let needs_you = self.needs_you != input.needs_you;
        let resource = self.resource.as_deref() != input.resource.as_deref();
        let shape = self.shape != input.shape;
        let sort_keys = *self.title != *input.title
            || self.last_activity.map(f64::to_bits) != input.last_activity.map(f64::to_bits);
        let payload = *self.payload != *input.payload;
        Difference {
            any: needs_you || resource || shape || sort_keys || payload,
            needs_you,
            resource,
            shape,
            sort_keys,
        }
    }

    /// The disk record's bytes.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(32 + self.title.len() + self.payload.len());
        out.extend_from_slice(&self.version.to_le_bytes());
        let flags = u8::from(self.needs_you)
            | (u8::from(self.resource.is_some()) << 1)
            | (u8::from(self.last_activity.is_some()) << 2);
        out.push(flags);
        out.push(self.shape);
        put(&mut out, self.resource.as_deref().unwrap_or_default().as_bytes());
        put(&mut out, self.title.as_bytes());
        out.extend_from_slice(&self.last_activity.unwrap_or_default().to_bits().to_le_bytes());
        put(&mut out, &self.payload);
        out
    }

    pub fn decode(bytes: &[u8]) -> Option<RowValue> {
        let (version, rest) = bytes.split_at_checked(8)?;
        let version = u64::from_le_bytes(version.try_into().ok()?);
        let (&flags, rest) = rest.split_first()?;
        let (&shape, rest) = rest.split_first()?;
        let (resource, rest) = take(rest)?;
        let (title, rest) = take(rest)?;
        let (activity, rest) = rest.split_at_checked(8)?;
        let activity = f64::from_bits(u64::from_le_bytes(activity.try_into().ok()?));
        let (payload, rest) = take(rest)?;
        if !rest.is_empty() {
            return None;
        }
        Some(RowValue {
            version,
            resource: (flags & 2 != 0)
                .then(|| std::str::from_utf8(resource).ok().map(Arc::from))
                .flatten(),
            needs_you: flags & 1 != 0,
            title: Arc::from(std::str::from_utf8(title).ok()?),
            last_activity: (flags & 4 != 0).then_some(activity),
            shape,
            payload: Arc::from(payload),
        })
    }
}

fn put(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&u32::try_from(bytes.len()).unwrap_or(u32::MAX).to_le_bytes());
    out.extend_from_slice(bytes);
}

fn take(input: &[u8]) -> Option<(&[u8], &[u8])> {
    let (len, rest) = input.split_at_checked(4)?;
    let len = u32::from_le_bytes(len.try_into().ok()?) as usize;
    rest.split_at_checked(len)
}
