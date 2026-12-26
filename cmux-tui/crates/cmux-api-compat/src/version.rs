//! Dated API versions (`YYYY-MM-DD`): the client-facing names for revisions.
//!
//! Revisions are consecutive integers (`12`, `13`, `14`, ...) so the wire and
//! change chains stay compact. A client pinning a version passes a date
//! (`"2026-11-24"`), which resolves to the newest revision dated on or before
//! that date: asking for `"2027-01-15"` gets the `"2026-11-24"` revision if no
//! breaking change landed between them, and the server replies with the date
//! it actually served.

use crate::CompatError;
use crate::schema::Schema;

/// A calendar date (`YYYY-MM-DD`). Ordering is calendar order because the
/// fields are fixed width.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct ApiDate {
    year: u16,
    month: u8,
    day: u8,
}

impl ApiDate {
    /// Parses `YYYY-MM-DD` (four digit year, two digit month and day, a
    /// day that exists in that month).
    #[inline]
    pub fn parse(text: &str) -> Result<Self, CompatError> {
        let bytes = text.as_bytes();
        let &[y0, y1, y2, y3, b'-', m0, m1, b'-', d0, d1] = bytes else {
            return Err(CompatError::BadVersion(text.to_owned()));
        };
        let y0 = y0.wrapping_sub(b'0');
        let y1 = y1.wrapping_sub(b'0');
        let y2 = y2.wrapping_sub(b'0');
        let y3 = y3.wrapping_sub(b'0');
        let m0 = m0.wrapping_sub(b'0');
        let m1 = m1.wrapping_sub(b'0');
        let d0 = d0.wrapping_sub(b'0');
        let d1 = d1.wrapping_sub(b'0');
        if y0 >= 10
            || y1 >= 10
            || y2 >= 10
            || y3 >= 10
            || m0 >= 10
            || m1 >= 10
            || d0 >= 10
            || d1 >= 10
        {
            return Err(CompatError::BadVersion(text.to_owned()));
        }
        let year = u16::from(y0) * 1000 + u16::from(y1) * 100 + u16::from(y2) * 10 + u16::from(y3);
        let month = m0 * 10 + m1;
        let day = d0 * 10 + d1;
        let days = match month {
            1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
            4 | 6 | 9 | 11 => 30,
            2 => {
                if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 {
                    29
                } else {
                    28
                }
            }
            _ => return Err(CompatError::BadVersion(text.to_owned())),
        };
        if day == 0 || day > days {
            return Err(CompatError::BadVersion(text.to_owned()));
        }
        Ok(Self { year, month, day })
    }
}

impl std::fmt::Display for ApiDate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:04}-{:02}-{:02}", self.year, self.month, self.day)
    }
}

/// What a pin resolved to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Resolved {
    /// The revision that serves the pin.
    pub revision: u32,
    /// That revision's dated name: the version the server answers with.
    pub served: String,
}

impl Schema {
    /// The dated name of `revision`, when the schema is dated.
    pub fn served_version(&self, revision: u32) -> Option<&str> {
        if revision == self.base {
            return self.base_date.as_deref();
        }
        if let Some(idx) = revision.checked_sub(self.base.saturating_add(1))
            && let Some(r) = self.revisions.get(idx as usize)
            && r.rev == revision
        {
            return r.date.as_deref();
        }
        self.revisions.iter().find(|r| r.rev == revision).and_then(|r| r.date.as_deref())
    }

    /// The newest dated version (`None` before the schema is dated).
    pub fn current_version(&self) -> Option<&str> {
        self.served_version(self.current())
    }

    /// The oldest dated version still served.
    pub fn oldest_version(&self) -> Option<&str> {
        self.base_date.as_deref()
    }

    /// Resolves a client's pin to the newest revision dated on or before it.
    pub fn resolve_version(&self, pin: &str) -> Result<Resolved, CompatError> {
        let wanted = ApiDate::parse(pin)?;
        let Some(base_date) = self.base_date.as_deref() else {
            return Err(CompatError::InvalidSchema(format!(
                "protocol {} has no dated versions",
                self.protocol
            )));
        };
        if wanted < ApiDate::parse(base_date)? {
            return Err(CompatError::UnsupportedVersion {
                version: pin.to_owned(),
                oldest: base_date.to_owned(),
                newest: self.current_version().unwrap_or(base_date).to_owned(),
            });
        }
        let mut best_rev = self.base;
        let mut best_date = base_date;
        for revision in &self.revisions {
            let Some(date) = revision.date.as_deref() else { break };
            if ApiDate::parse(date)? > wanted {
                break;
            }
            best_rev = revision.rev;
            best_date = date;
        }
        Ok(Resolved { revision: best_rev, served: best_date.to_owned() })
    }
}

/// Once `base_date` is set, every revision carries a valid date later than
/// the one before; without it, no revision is dated.
pub(crate) fn validate_dates(schema: &Schema) -> Result<(), CompatError> {
    let Some(base_date) = schema.base_date.as_deref() else {
        return match schema.revisions.iter().find(|r| r.date.is_some()) {
            Some(r) => Err(CompatError::InvalidSchema(format!(
                "revision {} has a date but the schema has no base_date",
                r.rev
            ))),
            None => Ok(()),
        };
    };
    let mut previous = ApiDate::parse(base_date)?;
    for revision in &schema.revisions {
        let Some(date) = revision.date.as_deref() else {
            return Err(CompatError::InvalidSchema(format!(
                "revision {} has no date; a dated schema dates every revision",
                revision.rev
            )));
        };
        let date = ApiDate::parse(date)?;
        if date <= previous {
            return Err(CompatError::InvalidSchema(format!(
                "revision {} is dated {date}, not after {previous}",
                revision.rev
            )));
        }
        previous = date;
    }
    Ok(())
}

#[cfg(test)]
#[path = "version_tests.rs"]
mod tests;
