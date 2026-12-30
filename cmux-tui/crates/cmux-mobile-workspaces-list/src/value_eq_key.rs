//! Zero-allocation map key lookup serializer for [`crate::value_eq`].

use crate::value_eq::Mismatch;
use serde::ser::{self, Serialize, Serializer};
use serde_json::{Map, Value};

/// Zero-allocation map key lookup serializer: borrows `&str` during `serialize_str` and returns
/// the matching `&'a Value` directly from `Map<String, Value>`.
pub(crate) struct MapKeyLookup<'a>(pub(crate) &'a Map<String, Value>);

impl<'a> Serializer for MapKeyLookup<'a> {
    type Ok = &'a Value;
    type Error = Mismatch;
    type SerializeSeq = ser::Impossible<&'a Value, Mismatch>;
    type SerializeTuple = ser::Impossible<&'a Value, Mismatch>;
    type SerializeTupleStruct = ser::Impossible<&'a Value, Mismatch>;
    type SerializeTupleVariant = ser::Impossible<&'a Value, Mismatch>;
    type SerializeMap = ser::Impossible<&'a Value, Mismatch>;
    type SerializeStruct = ser::Impossible<&'a Value, Mismatch>;
    type SerializeStructVariant = ser::Impossible<&'a Value, Mismatch>;

    #[inline]
    fn serialize_str(self, v: &str) -> Result<&'a Value, Mismatch> {
        self.0.get(v).ok_or(Mismatch)
    }

    fn serialize_bool(self, _: bool) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_i8(self, _: i8) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_i16(self, _: i16) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_i32(self, _: i32) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_i64(self, _: i64) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_u8(self, _: u8) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_u16(self, _: u16) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_u32(self, _: u32) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_u64(self, _: u64) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_f32(self, _: f32) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_f64(self, _: f64) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_char(self, v: char) -> Result<&'a Value, Mismatch> {
        let mut buf = [0u8; 4];
        self.serialize_str(v.encode_utf8(&mut buf))
    }
    fn serialize_bytes(self, _: &[u8]) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_none(self) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_some<T: ?Sized + Serialize>(self, _: &T) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_unit(self) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_unit_struct(self, _: &'static str) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_unit_variant(
        self,
        _: &'static str,
        _: u32,
        variant: &'static str,
    ) -> Result<&'a Value, Mismatch> {
        self.serialize_str(variant)
    }
    fn serialize_newtype_struct<T: ?Sized + Serialize>(
        self,
        _: &'static str,
        value: &T,
    ) -> Result<&'a Value, Mismatch> {
        value.serialize(self)
    }
    fn serialize_newtype_variant<T: ?Sized + Serialize>(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: &T,
    ) -> Result<&'a Value, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_seq(self, _: Option<usize>) -> Result<Self::SerializeSeq, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_tuple(self, _: usize) -> Result<Self::SerializeTuple, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_tuple_struct(
        self,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeTupleStruct, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_tuple_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeTupleVariant, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_map(self, _: Option<usize>) -> Result<Self::SerializeMap, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_struct(
        self,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeStruct, Mismatch> {
        Err(Mismatch)
    }
    fn serialize_struct_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeStructVariant, Mismatch> {
        Err(Mismatch)
    }
}
