//! Zero-allocation JSON serialization directly into the C caller's output
//! buffer, plus single-pass object wrappers that avoid building intermediate
//! `serde_json::Value` trees.

use std::io;

use serde::ser::{Serialize, SerializeMap, Serializer};

use crate::{ERR_BUFFER, ERR_INVALID, ERR_NULL, OK};

/// Counting `io::Write` over the C caller's output slice. Bytes past
/// `buf.len()` are counted without copying so a short or null probe buffer
/// still returns `ERR_BUFFER` with the exact required `*output_len`.
pub(crate) struct OutputSlice<'a> {
    buf: &'a mut [u8],
    written: usize,
}

impl<'a> OutputSlice<'a> {
    pub(crate) fn new(buf: &'a mut [u8]) -> Self {
        Self { buf, written: 0 }
    }

    pub(crate) fn write_bytes(&mut self, bytes: &[u8]) {
        let remaining = self.buf.len().saturating_sub(self.written);
        let copy = remaining.min(bytes.len());
        if copy > 0
            && let Some(dst) = self.buf.get_mut(self.written..self.written.saturating_add(copy))
            && let Some(src) = bytes.get(..copy)
        {
            dst.copy_from_slice(src);
        }
        self.written = self.written.saturating_add(bytes.len());
    }

    pub(crate) fn finish(
        self,
        capacity: usize,
        output_is_null: bool,
        output_len: &mut usize,
    ) -> i32 {
        *output_len = self.written;
        if self.written > capacity {
            return ERR_BUFFER;
        }
        if self.written == 0 {
            return OK;
        }
        if output_is_null {
            return ERR_NULL;
        }
        OK
    }

    #[cfg(test)]
    pub(crate) fn written(&self) -> usize {
        self.written
    }
}

impl io::Write for OutputSlice<'_> {
    fn write(&mut self, src: &[u8]) -> io::Result<usize> {
        self.write_bytes(src);
        Ok(src.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub(crate) fn write_json<T: Serialize + ?Sized>(
    out: &mut OutputSlice<'_>,
    value: &T,
) -> Result<(), i32> {
    serde_json::to_writer(out, value).map_err(|_| ERR_INVALID)
}

pub(crate) struct Kv1<V1>(pub &'static str, pub V1);
impl<V1: Serialize> Serialize for Kv1<V1> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(1))?;
        map.serialize_entry(self.0, &self.1)?;
        map.end()
    }
}

pub(crate) struct Kv2<V1, V2>(pub &'static str, pub V1, pub &'static str, pub V2);
impl<V1: Serialize, V2: Serialize> Serialize for Kv2<V1, V2> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(2))?;
        map.serialize_entry(self.0, &self.1)?;
        map.serialize_entry(self.2, &self.3)?;
        map.end()
    }
}

pub(crate) struct Kv3<V1, V2, V3>(
    pub &'static str,
    pub V1,
    pub &'static str,
    pub V2,
    pub &'static str,
    pub V3,
);
impl<V1: Serialize, V2: Serialize, V3: Serialize> Serialize for Kv3<V1, V2, V3> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(3))?;
        map.serialize_entry(self.0, &self.1)?;
        map.serialize_entry(self.2, &self.3)?;
        map.serialize_entry(self.4, &self.5)?;
        map.end()
    }
}

pub(crate) struct Kv4<V1, V2, V3, V4>(
    pub &'static str,
    pub V1,
    pub &'static str,
    pub V2,
    pub &'static str,
    pub V3,
    pub &'static str,
    pub V4,
);
impl<V1: Serialize, V2: Serialize, V3: Serialize, V4: Serialize> Serialize for Kv4<V1, V2, V3, V4> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(4))?;
        map.serialize_entry(self.0, &self.1)?;
        map.serialize_entry(self.2, &self.3)?;
        map.serialize_entry(self.4, &self.5)?;
        map.serialize_entry(self.6, &self.7)?;
        map.end()
    }
}

pub(crate) struct Kv5<V1, V2, V3, V4, V5>(
    pub &'static str,
    pub V1,
    pub &'static str,
    pub V2,
    pub &'static str,
    pub V3,
    pub &'static str,
    pub V4,
    pub &'static str,
    pub V5,
);
impl<V1: Serialize, V2: Serialize, V3: Serialize, V4: Serialize, V5: Serialize> Serialize
    for Kv5<V1, V2, V3, V4, V5>
{
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(5))?;
        map.serialize_entry(self.0, &self.1)?;
        map.serialize_entry(self.2, &self.3)?;
        map.serialize_entry(self.4, &self.5)?;
        map.serialize_entry(self.6, &self.7)?;
        map.serialize_entry(self.8, &self.9)?;
        map.end()
    }
}

macro_rules! write_obj {
    ($out:expr, {}) => {{
        $out.write_bytes(b"{}");
        Ok(())
    }};
    ($out:expr, { $k1:expr => $v1:expr $(,)? }) => {
        $crate::json_out::write_json($out, &$crate::json_out::Kv1($k1, $v1))
    };
    ($out:expr, { $k1:expr => $v1:expr, $k2:expr => $v2:expr $(,)? }) => {
        $crate::json_out::write_json($out, &$crate::json_out::Kv2($k1, $v1, $k2, $v2))
    };
    ($out:expr, { $k1:expr => $v1:expr, $k2:expr => $v2:expr, $k3:expr => $v3:expr $(,)? }) => {
        $crate::json_out::write_json($out, &$crate::json_out::Kv3($k1, $v1, $k2, $v2, $k3, $v3))
    };
    ($out:expr, { $k1:expr => $v1:expr, $k2:expr => $v2:expr, $k3:expr => $v3:expr, $k4:expr => $v4:expr $(,)? }) => {
        $crate::json_out::write_json(
            $out,
            &$crate::json_out::Kv4($k1, $v1, $k2, $v2, $k3, $v3, $k4, $v4),
        )
    };
    ($out:expr, { $k1:expr => $v1:expr, $k2:expr => $v2:expr, $k3:expr => $v3:expr, $k4:expr => $v4:expr, $k5:expr => $v5:expr $(,)? }) => {
        $crate::json_out::write_json(
            $out,
            &$crate::json_out::Kv5($k1, $v1, $k2, $v2, $k3, $v3, $k4, $v4, $k5, $v5),
        )
    };
}

pub(crate) use write_obj;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn output_slice_counts_exact_length_on_short_buffer_and_writes_direct() -> Result<(), i32> {
        let mut small = [0_u8; 4];
        let small_cap = small.len();
        let mut out = OutputSlice::new(&mut small);
        write_obj!(&mut out, { "ok" => true, "count" => 42_u32 })?;
        assert_eq!(out.written(), br#"{"ok":true,"count":42}"#.len());
        let mut len = 0_usize;
        assert_eq!(out.finish(small_cap, false, &mut len), ERR_BUFFER);
        assert_eq!(len, br#"{"ok":true,"count":42}"#.len());

        let mut full = vec![0_u8; len];
        let full_cap = full.len();
        let mut out = OutputSlice::new(&mut full);
        write_obj!(&mut out, { "ok" => true, "count" => 42_u32 })?;
        let mut out_len = 0_usize;
        assert_eq!(out.finish(full_cap, false, &mut out_len), OK);
        assert_eq!(out_len, len);
        assert_eq!(full, br#"{"ok":true,"count":42}"#);
        Ok(())
    }
}
