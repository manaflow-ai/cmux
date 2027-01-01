use std::fmt;

/// Why a byte string is not a valid `cmux.rd/1` message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodeError {
    /// The input ends before the field at `need` bytes.
    Truncated { need: usize, have: usize },
    /// The version nibble is not [`crate::VERSION`].
    Version(u8),
    /// The kind byte names no known datagram kind.
    Kind(u8),
    /// An input event tag is unknown.
    InputTag(u8),
    /// A field holds a value outside its range.
    Invalid(&'static str),
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Truncated { need, have } => {
                write!(f, "truncated: need {need} bytes, have {have}")
            }
            Self::Version(v) => write!(f, "unsupported version {v}"),
            Self::Kind(k) => write!(f, "unknown datagram kind {k}"),
            Self::InputTag(t) => write!(f, "unknown input event tag {t}"),
            Self::Invalid(what) => write!(f, "invalid {what}"),
        }
    }
}

impl std::error::Error for DecodeError {}

/// A little-endian reader over a byte slice that reports truncation.
pub(crate) struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    #[inline]
    pub(crate) fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, at: 0 }
    }

    #[inline]
    pub(crate) fn take(&mut self, n: usize) -> Result<&'a [u8], DecodeError> {
        let end = self.at.checked_add(n).ok_or(DecodeError::Invalid("length"))?;
        let Some(out) = self.bytes.get(self.at..end) else {
            return Err(DecodeError::Truncated { need: end, have: self.bytes.len() });
        };
        self.at = end;
        Ok(out)
    }

    /// The next `N` bytes as an array.
    #[inline]
    pub(crate) fn array<const N: usize>(&mut self) -> Result<[u8; N], DecodeError> {
        let bytes = self.take(N)?;
        <[u8; N]>::try_from(bytes).map_err(|_| DecodeError::Invalid("length"))
    }

    #[inline]
    pub(crate) fn u8(&mut self) -> Result<u8, DecodeError> {
        let [b] = self.array::<1>()?;
        Ok(b)
    }

    #[inline]
    pub(crate) fn u16(&mut self) -> Result<u16, DecodeError> {
        Ok(u16::from_le_bytes(self.array()?))
    }

    #[inline]
    pub(crate) fn is_empty(&self) -> bool {
        self.at == self.bytes.len()
    }
}
