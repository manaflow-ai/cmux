//! Zero-allocation `Serialize`-vs-`serde_json::Value` structural equality checker.

use serde::ser::{
    self, Serialize, SerializeMap, SerializeSeq, SerializeStruct, SerializeStructVariant,
    SerializeTuple, SerializeTupleStruct, SerializeTupleVariant, Serializer,
};
use serde_json::{Map, Number, Value};
use std::fmt;

/// Checks whether `serde_json::to_value(item)` equals `expected` without allocating a `Value` DOM.
#[inline]
pub(crate) fn value_eq<T: Serialize + ?Sized>(item: &T, expected: &Value) -> bool {
    item.serialize(ValueEqSerializer(expected)).is_ok()
}

#[derive(Debug)]
pub(crate) struct Mismatch;

impl fmt::Display for Mismatch {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("mismatch")
    }
}

impl std::error::Error for Mismatch {}

impl ser::Error for Mismatch {
    fn custom<T: fmt::Display>(_msg: T) -> Self {
        Mismatch
    }
}

struct ValueEqSerializer<'a>(&'a Value);

impl<'a> Serializer for ValueEqSerializer<'a> {
    type Ok = ();
    type Error = Mismatch;
    type SerializeSeq = SeqEq<'a>;
    type SerializeTuple = SeqEq<'a>;
    type SerializeTupleStruct = SeqEq<'a>;
    type SerializeTupleVariant = SeqEq<'a>;
    type SerializeMap = MapEq<'a>;
    type SerializeStruct = StructEq<'a>;
    type SerializeStructVariant = StructEq<'a>;

    #[inline]
    fn serialize_bool(self, v: bool) -> Result<(), Mismatch> {
        if matches!(self.0, Value::Bool(b) if *b == v) { Ok(()) } else { Err(Mismatch) }
    }

    #[inline]
    fn serialize_i8(self, v: i8) -> Result<(), Mismatch> {
        self.serialize_i64(i64::from(v))
    }

    #[inline]
    fn serialize_i16(self, v: i16) -> Result<(), Mismatch> {
        self.serialize_i64(i64::from(v))
    }

    #[inline]
    fn serialize_i32(self, v: i32) -> Result<(), Mismatch> {
        self.serialize_i64(i64::from(v))
    }

    #[inline]
    fn serialize_i64(self, v: i64) -> Result<(), Mismatch> {
        if matches!(self.0, Value::Number(n) if *n == Number::from(v)) {
            Ok(())
        } else {
            Err(Mismatch)
        }
    }

    #[inline]
    fn serialize_u8(self, v: u8) -> Result<(), Mismatch> {
        self.serialize_u64(u64::from(v))
    }

    #[inline]
    fn serialize_u16(self, v: u16) -> Result<(), Mismatch> {
        self.serialize_u64(u64::from(v))
    }

    #[inline]
    fn serialize_u32(self, v: u32) -> Result<(), Mismatch> {
        self.serialize_u64(u64::from(v))
    }

    #[inline]
    fn serialize_u64(self, v: u64) -> Result<(), Mismatch> {
        if matches!(self.0, Value::Number(n) if *n == Number::from(v)) {
            Ok(())
        } else {
            Err(Mismatch)
        }
    }

    #[inline]
    fn serialize_f32(self, v: f32) -> Result<(), Mismatch> {
        self.serialize_f64(f64::from(v))
    }

    #[inline]
    fn serialize_f64(self, v: f64) -> Result<(), Mismatch> {
        match Number::from_f64(v) {
            Some(num) => {
                if matches!(self.0, Value::Number(n) if *n == num) {
                    Ok(())
                } else {
                    Err(Mismatch)
                }
            }
            None => {
                if self.0.is_null() {
                    Ok(())
                } else {
                    Err(Mismatch)
                }
            }
        }
    }

    #[inline]
    fn serialize_char(self, v: char) -> Result<(), Mismatch> {
        let mut buf = [0u8; 4];
        self.serialize_str(v.encode_utf8(&mut buf))
    }

    #[inline]
    fn serialize_str(self, v: &str) -> Result<(), Mismatch> {
        if self.0.as_str() == Some(v) { Ok(()) } else { Err(Mismatch) }
    }

    fn serialize_bytes(self, v: &[u8]) -> Result<(), Mismatch> {
        let Some(arr) = self.0.as_array() else { return Err(Mismatch) };
        if arr.len() != v.len() {
            return Err(Mismatch);
        }
        for (&byte, elem) in v.iter().zip(arr.iter()) {
            if !matches!(elem, Value::Number(n) if *n == Number::from(byte)) {
                return Err(Mismatch);
            }
        }
        Ok(())
    }

    #[inline]
    fn serialize_none(self) -> Result<(), Mismatch> {
        if self.0.is_null() { Ok(()) } else { Err(Mismatch) }
    }

    #[inline]
    fn serialize_some<T: ?Sized + Serialize>(self, value: &T) -> Result<(), Mismatch> {
        value.serialize(self)
    }

    #[inline]
    fn serialize_unit(self) -> Result<(), Mismatch> {
        if self.0.is_null() { Ok(()) } else { Err(Mismatch) }
    }

    #[inline]
    fn serialize_unit_struct(self, _name: &'static str) -> Result<(), Mismatch> {
        self.serialize_unit()
    }

    #[inline]
    fn serialize_unit_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
    ) -> Result<(), Mismatch> {
        self.serialize_str(variant)
    }

    #[inline]
    fn serialize_newtype_struct<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        value: &T,
    ) -> Result<(), Mismatch> {
        value.serialize(self)
    }

    fn serialize_newtype_variant<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
        value: &T,
    ) -> Result<(), Mismatch> {
        let Some(map) = self.0.as_object() else { return Err(Mismatch) };
        if map.len() != 1 {
            return Err(Mismatch);
        }
        let Some(inner) = map.get(variant) else { return Err(Mismatch) };
        value.serialize(ValueEqSerializer(inner))
    }

    fn serialize_seq(self, len: Option<usize>) -> Result<SeqEq<'a>, Mismatch> {
        let Some(arr) = self.0.as_array() else { return Err(Mismatch) };
        if let Some(expected_len) = len
            && arr.len() != expected_len
        {
            return Err(Mismatch);
        }
        Ok(SeqEq { slice: arr.as_slice(), idx: 0 })
    }

    fn serialize_tuple(self, len: usize) -> Result<SeqEq<'a>, Mismatch> {
        self.serialize_seq(Some(len))
    }

    fn serialize_tuple_struct(
        self,
        _name: &'static str,
        len: usize,
    ) -> Result<SeqEq<'a>, Mismatch> {
        self.serialize_seq(Some(len))
    }

    fn serialize_tuple_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
        len: usize,
    ) -> Result<SeqEq<'a>, Mismatch> {
        let Some(map) = self.0.as_object() else { return Err(Mismatch) };
        if map.len() != 1 {
            return Err(Mismatch);
        }
        let Some(inner) = map.get(variant).and_then(Value::as_array) else {
            return Err(Mismatch);
        };
        if inner.len() != len {
            return Err(Mismatch);
        }
        Ok(SeqEq { slice: inner.as_slice(), idx: 0 })
    }

    fn serialize_map(self, len: Option<usize>) -> Result<MapEq<'a>, Mismatch> {
        let Some(map) = self.0.as_object() else { return Err(Mismatch) };
        if let Some(expected_len) = len
            && map.len() != expected_len
        {
            return Err(Mismatch);
        }
        Ok(MapEq { map, current: None, count: 0 })
    }

    fn serialize_struct(self, _name: &'static str, _len: usize) -> Result<StructEq<'a>, Mismatch> {
        let Some(map) = self.0.as_object() else { return Err(Mismatch) };
        Ok(StructEq { map, count: 0 })
    }

    fn serialize_struct_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
        _len: usize,
    ) -> Result<StructEq<'a>, Mismatch> {
        let Some(outer) = self.0.as_object() else { return Err(Mismatch) };
        if outer.len() != 1 {
            return Err(Mismatch);
        }
        let Some(inner) = outer.get(variant).and_then(Value::as_object) else {
            return Err(Mismatch);
        };
        Ok(StructEq { map: inner, count: 0 })
    }
}

struct SeqEq<'a> {
    slice: &'a [Value],
    idx: usize,
}

impl SeqEq<'_> {
    #[inline]
    fn step<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Mismatch> {
        let Some(expected) = self.slice.get(self.idx) else { return Err(Mismatch) };
        self.idx = self.idx.checked_add(1).ok_or(Mismatch)?;
        value.serialize(ValueEqSerializer(expected))
    }

    #[inline]
    fn finish(self) -> Result<(), Mismatch> {
        if self.idx == self.slice.len() { Ok(()) } else { Err(Mismatch) }
    }
}

impl SerializeSeq for SeqEq<'_> {
    type Ok = ();
    type Error = Mismatch;
    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Mismatch> {
        self.step(value)
    }
    fn end(self) -> Result<(), Mismatch> {
        self.finish()
    }
}

impl SerializeTuple for SeqEq<'_> {
    type Ok = ();
    type Error = Mismatch;
    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Mismatch> {
        self.step(value)
    }
    fn end(self) -> Result<(), Mismatch> {
        self.finish()
    }
}

impl SerializeTupleStruct for SeqEq<'_> {
    type Ok = ();
    type Error = Mismatch;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Mismatch> {
        self.step(value)
    }
    fn end(self) -> Result<(), Mismatch> {
        self.finish()
    }
}

impl SerializeTupleVariant for SeqEq<'_> {
    type Ok = ();
    type Error = Mismatch;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Mismatch> {
        self.step(value)
    }
    fn end(self) -> Result<(), Mismatch> {
        self.finish()
    }
}

struct StructEq<'a> {
    map: &'a Map<String, Value>,
    count: usize,
}

impl StructEq<'_> {
    #[inline]
    fn field<T: ?Sized + Serialize>(
        &mut self,
        key: &'static str,
        value: &T,
    ) -> Result<(), Mismatch> {
        let Some(expected) = self.map.get(key) else { return Err(Mismatch) };
        self.count = self.count.checked_add(1).ok_or(Mismatch)?;
        value.serialize(ValueEqSerializer(expected))
    }

    #[inline]
    fn finish(self) -> Result<(), Mismatch> {
        if self.count == self.map.len() { Ok(()) } else { Err(Mismatch) }
    }
}

impl SerializeStruct for StructEq<'_> {
    type Ok = ();
    type Error = Mismatch;
    fn serialize_field<T: ?Sized + Serialize>(
        &mut self,
        key: &'static str,
        value: &T,
    ) -> Result<(), Mismatch> {
        self.field(key, value)
    }
    fn end(self) -> Result<(), Mismatch> {
        self.finish()
    }
}

impl SerializeStructVariant for StructEq<'_> {
    type Ok = ();
    type Error = Mismatch;
    fn serialize_field<T: ?Sized + Serialize>(
        &mut self,
        key: &'static str,
        value: &T,
    ) -> Result<(), Mismatch> {
        self.field(key, value)
    }
    fn end(self) -> Result<(), Mismatch> {
        self.finish()
    }
}

struct MapEq<'a> {
    map: &'a Map<String, Value>,
    current: Option<&'a Value>,
    count: usize,
}

impl<'a> SerializeMap for MapEq<'a> {
    type Ok = ();
    type Error = Mismatch;

    fn serialize_key<T: ?Sized + Serialize>(&mut self, key: &T) -> Result<(), Mismatch> {
        let entry = key.serialize(crate::value_eq_key::MapKeyLookup(self.map))?;
        self.current = Some(entry);
        Ok(())
    }

    fn serialize_value<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Mismatch> {
        let expected = self.current.take().ok_or(Mismatch)?;
        self.count = self.count.checked_add(1).ok_or(Mismatch)?;
        value.serialize(ValueEqSerializer(expected))
    }

    fn end(self) -> Result<(), Mismatch> {
        if self.count == self.map.len() { Ok(()) } else { Err(Mismatch) }
    }
}

#[cfg(test)]
#[path = "value_eq_tests.rs"]
mod tests;
