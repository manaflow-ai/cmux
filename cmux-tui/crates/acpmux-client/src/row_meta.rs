//! Zero-DOM top-level row metadata extractor over `serde::Serialize`.

use crate::frame_hints;
use crate::wire::ListKey;
use serde::{Serialize, Serializer, ser};
use std::fmt;

const RAW_VALUE_TOKEN: &str = "$serde_json::private::RawValue";

/// Top-level row metadata extracted directly through `serde::Serialize` with zero `Value` DOM.
#[derive(Debug, Default, Eq, PartialEq)]
pub(crate) struct RowMeta {
    pub(crate) last_activity: Option<u64>,
    pub(crate) chat_id: Option<String>,
    pub(crate) session_id: Option<String>,
    pub(crate) origin: Option<String>,
    pub(crate) state: Option<String>,
}

impl RowMeta {
    pub(crate) fn chat_id(&self) -> Option<&str> {
        self.chat_id.as_deref().or(self.session_id.as_deref())
    }

    pub(crate) fn origin(&self) -> &str {
        self.origin.as_deref().unwrap_or("local")
    }

    pub(crate) fn is_live(&self) -> bool {
        self.state.as_deref().is_none_or(acpmux_list_types::is_live_state)
    }

    pub(crate) fn into_list_key(self) -> Option<ListKey> {
        Some(ListKey {
            last_activity: self.last_activity?,
            chat_id: self.chat_id.or(self.session_id)?,
            origin: self.origin.unwrap_or_else(|| "local".to_owned()),
            past: false,
        })
    }
}

/// Extracts [`RowMeta`] directly from `row`'s `Serialize` impl without building a `Value` DOM.
/// Returns `None` only when serialization itself fails, matching `serde_json::to_value(row).ok()`.
pub(crate) fn extract_row_meta<T: Serialize>(row: &T) -> Option<RowMeta> {
    match row.serialize(FieldVisitor(VisitMode::Root)).ok()? {
        VisitOut::Root(meta) => Some(meta),
        _ => Some(RowMeta::default()),
    }
}

#[derive(Debug)]
struct ExtractError;

impl fmt::Display for ExtractError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("row metadata extraction error")
    }
}

impl std::error::Error for ExtractError {}

impl ser::Error for ExtractError {
    fn custom<T: fmt::Display>(_msg: T) -> Self {
        Self
    }
}

#[derive(Clone, Copy)]
enum TargetField {
    LastActivity,
    ChatId,
    SessionId,
    Origin,
    State,
}

fn match_field(key: &str) -> Option<TargetField> {
    match key {
        "lastActivity" => Some(TargetField::LastActivity),
        "chatId" => Some(TargetField::ChatId),
        "sessionId" => Some(TargetField::SessionId),
        "origin" => Some(TargetField::Origin),
        "state" => Some(TargetField::State),
        _ => None,
    }
}

#[derive(Clone, Copy)]
enum VisitMode {
    Root,
    Key,
    U64,
    String,
    Skip,
}

enum VisitOut {
    None,
    Root(RowMeta),
    Key(Option<TargetField>),
    U64(Option<u64>),
    String(Option<String>),
}

struct FieldVisitor(VisitMode);

impl Serializer for FieldVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    type SerializeSeq = CompoundVisitor;
    type SerializeTuple = CompoundVisitor;
    type SerializeTupleStruct = CompoundVisitor;
    type SerializeTupleVariant = CompoundVisitor;
    type SerializeMap = CompoundVisitor;
    type SerializeStruct = CompoundVisitor;
    type SerializeStructVariant = CompoundVisitor;

    fn serialize_bool(self, _v: bool) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
    fn serialize_i8(self, v: i8) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(u64::try_from(v).ok()))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_i16(self, v: i16) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(u64::try_from(v).ok()))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_i32(self, v: i32) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(u64::try_from(v).ok()))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_i64(self, v: i64) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(u64::try_from(v).ok()))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_i128(self, v: i128) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(u64::try_from(v).ok()))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_u8(self, v: u8) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(Some(u64::from(v))))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_u16(self, v: u16) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(Some(u64::from(v))))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_u32(self, v: u32) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(Some(u64::from(v))))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_u64(self, v: u64) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(Some(v)))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_u128(self, v: u128) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::U64)
            .then(|| VisitOut::U64(u64::try_from(v).ok()))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_f32(self, _v: f32) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
    fn serialize_f64(self, _v: f64) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
    fn serialize_char(self, v: char) -> Result<VisitOut, ExtractError> {
        Ok(matches!(self.0, VisitMode::String)
            .then(|| VisitOut::String(Some(v.to_string())))
            .unwrap_or(VisitOut::None))
    }
    fn serialize_str(self, v: &str) -> Result<VisitOut, ExtractError> {
        Ok(match self.0 {
            VisitMode::Key => VisitOut::Key(match_field(v)),
            VisitMode::String => VisitOut::String(Some(v.to_owned())),
            _ => VisitOut::None,
        })
    }
    fn serialize_bytes(self, _v: &[u8]) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
    fn serialize_none(self) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
    fn serialize_some<T: ?Sized + Serialize>(self, value: &T) -> Result<VisitOut, ExtractError> {
        value.serialize(self)
    }
    fn serialize_unit(self) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
    fn serialize_unit_struct(self, _name: &'static str) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
    fn serialize_unit_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
    ) -> Result<VisitOut, ExtractError> {
        Ok(match self.0 {
            VisitMode::Key => VisitOut::Key(match_field(variant)),
            VisitMode::String => VisitOut::String(Some(variant.to_owned())),
            _ => VisitOut::None,
        })
    }
    fn serialize_newtype_struct<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        value: &T,
    ) -> Result<VisitOut, ExtractError> {
        value.serialize(self)
    }
    fn serialize_newtype_variant<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        _variant_index: u32,
        _variant: &'static str,
        value: &T,
    ) -> Result<VisitOut, ExtractError> {
        value.serialize(FieldVisitor(VisitMode::Skip))?;
        Ok(VisitOut::None)
    }
    fn serialize_seq(self, _len: Option<usize>) -> Result<CompoundVisitor, ExtractError> {
        Ok(CompoundVisitor::skip())
    }
    fn serialize_tuple(self, _len: usize) -> Result<CompoundVisitor, ExtractError> {
        Ok(CompoundVisitor::skip())
    }
    fn serialize_tuple_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<CompoundVisitor, ExtractError> {
        Ok(CompoundVisitor::skip())
    }
    fn serialize_tuple_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        _variant: &'static str,
        _len: usize,
    ) -> Result<CompoundVisitor, ExtractError> {
        Ok(CompoundVisitor::skip())
    }
    fn serialize_map(self, _len: Option<usize>) -> Result<CompoundVisitor, ExtractError> {
        Ok(CompoundVisitor {
            mode: if matches!(self.0, VisitMode::Root) {
                CompoundMode::RootMap
            } else {
                CompoundMode::Skip
            },
            meta: RowMeta::default(),
            current: None,
            raw_out: VisitOut::None,
        })
    }
    fn serialize_struct(
        self,
        name: &'static str,
        _len: usize,
    ) -> Result<CompoundVisitor, ExtractError> {
        let mode = if name == RAW_VALUE_TOKEN {
            CompoundMode::RawValue(self.0)
        } else if matches!(self.0, VisitMode::Root) {
            CompoundMode::RootMap
        } else {
            CompoundMode::Skip
        };
        Ok(CompoundVisitor {
            mode,
            meta: RowMeta::default(),
            current: None,
            raw_out: VisitOut::None,
        })
    }
    fn serialize_struct_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        _variant: &'static str,
        _len: usize,
    ) -> Result<CompoundVisitor, ExtractError> {
        Ok(CompoundVisitor::skip())
    }
}

#[derive(Clone, Copy)]
enum CompoundMode {
    Skip,
    RootMap,
    RawValue(VisitMode),
}

struct CompoundVisitor {
    mode: CompoundMode,
    meta: RowMeta,
    current: Option<TargetField>,
    raw_out: VisitOut,
}

impl CompoundVisitor {
    fn skip() -> Self {
        Self {
            mode: CompoundMode::Skip,
            meta: RowMeta::default(),
            current: None,
            raw_out: VisitOut::None,
        }
    }

    fn apply_field<T: ?Sized + Serialize>(
        &mut self,
        field: Option<TargetField>,
        value: &T,
    ) -> Result<(), ExtractError> {
        match field {
            None => {
                value.serialize(FieldVisitor(VisitMode::Skip))?;
            }
            Some(TargetField::LastActivity) => {
                self.meta.last_activity = match value.serialize(FieldVisitor(VisitMode::U64))? {
                    VisitOut::U64(v) => v,
                    _ => None,
                };
            }
            Some(TargetField::ChatId) => {
                self.meta.chat_id = match value.serialize(FieldVisitor(VisitMode::String))? {
                    VisitOut::String(v) => v,
                    _ => None,
                };
            }
            Some(TargetField::SessionId) => {
                self.meta.session_id = match value.serialize(FieldVisitor(VisitMode::String))? {
                    VisitOut::String(v) => v,
                    _ => None,
                };
            }
            Some(TargetField::Origin) => {
                self.meta.origin = match value.serialize(FieldVisitor(VisitMode::String))? {
                    VisitOut::String(v) => v,
                    _ => None,
                };
            }
            Some(TargetField::State) => {
                self.meta.state = match value.serialize(FieldVisitor(VisitMode::String))? {
                    VisitOut::String(v) => v,
                    _ => None,
                };
            }
        }
        Ok(())
    }
}

impl ser::SerializeSeq for CompoundVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), ExtractError> {
        value.serialize(FieldVisitor(VisitMode::Skip))?;
        Ok(())
    }
    fn end(self) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
}

impl ser::SerializeTuple for CompoundVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), ExtractError> {
        value.serialize(FieldVisitor(VisitMode::Skip))?;
        Ok(())
    }
    fn end(self) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
}

impl ser::SerializeTupleStruct for CompoundVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), ExtractError> {
        value.serialize(FieldVisitor(VisitMode::Skip))?;
        Ok(())
    }
    fn end(self) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
}

impl ser::SerializeTupleVariant for CompoundVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), ExtractError> {
        value.serialize(FieldVisitor(VisitMode::Skip))?;
        Ok(())
    }
    fn end(self) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
}

impl ser::SerializeMap for CompoundVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    fn serialize_key<T: ?Sized + Serialize>(&mut self, key: &T) -> Result<(), ExtractError> {
        if matches!(self.mode, CompoundMode::RootMap) {
            self.current = match key.serialize(FieldVisitor(VisitMode::Key))? {
                VisitOut::Key(field) => field,
                _ => None,
            };
        } else {
            key.serialize(FieldVisitor(VisitMode::Skip))?;
        }
        Ok(())
    }
    fn serialize_value<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), ExtractError> {
        let field =
            if matches!(self.mode, CompoundMode::RootMap) { self.current.take() } else { None };
        self.apply_field(field, value)
    }
    fn end(self) -> Result<VisitOut, ExtractError> {
        Ok(match self.mode {
            CompoundMode::RootMap => VisitOut::Root(self.meta),
            CompoundMode::RawValue(_) => self.raw_out,
            CompoundMode::Skip => VisitOut::None,
        })
    }
}

impl ser::SerializeStruct for CompoundVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    fn serialize_field<T: ?Sized + Serialize>(
        &mut self,
        key: &'static str,
        value: &T,
    ) -> Result<(), ExtractError> {
        match self.mode {
            CompoundMode::RootMap => self.apply_field(match_field(key), value),
            CompoundMode::RawValue(visit_mode) if key == RAW_VALUE_TOKEN => {
                let raw = match value.serialize(FieldVisitor(VisitMode::String))? {
                    VisitOut::String(s) => s,
                    _ => None,
                };
                if let Some(raw) = raw {
                    self.raw_out = match visit_mode {
                        VisitMode::Root => VisitOut::Root(frame_hints::parse_raw_row_meta(&raw)),
                        VisitMode::Key => VisitOut::Key(
                            serde_json::from_str::<String>(&raw).ok().and_then(|s| match_field(&s)),
                        ),
                        VisitMode::U64 => VisitOut::U64(serde_json::from_str::<u64>(&raw).ok()),
                        VisitMode::String => {
                            VisitOut::String(serde_json::from_str::<String>(&raw).ok())
                        }
                        VisitMode::Skip => VisitOut::None,
                    };
                }
                Ok(())
            }
            _ => {
                value.serialize(FieldVisitor(VisitMode::Skip))?;
                Ok(())
            }
        }
    }
    fn end(self) -> Result<VisitOut, ExtractError> {
        Ok(match self.mode {
            CompoundMode::RootMap => VisitOut::Root(self.meta),
            CompoundMode::RawValue(_) => self.raw_out,
            CompoundMode::Skip => VisitOut::None,
        })
    }
}

impl ser::SerializeStructVariant for CompoundVisitor {
    type Ok = VisitOut;
    type Error = ExtractError;
    fn serialize_field<T: ?Sized + Serialize>(
        &mut self,
        _key: &'static str,
        value: &T,
    ) -> Result<(), ExtractError> {
        value.serialize(FieldVisitor(VisitMode::Skip))?;
        Ok(())
    }
    fn end(self) -> Result<VisitOut, ExtractError> {
        Ok(VisitOut::None)
    }
}

#[cfg(test)]
#[path = "row_meta_tests.rs"]
mod tests;
