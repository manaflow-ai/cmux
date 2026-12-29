//! Log segments: JSON lines, one committed record per line.

use std::collections::BTreeSet;
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use cmux_tasks_core::ids::Principal;
use cmux_tasks_core::{Envelope, Op, OpResult, Origin};
use serde::de::{self, IgnoredAny, MapAccess, Visitor};
use serde::ser::SerializeMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use super::OpenError;

/// One committed op. `at` is the commit time the reducer saw, so replay is
/// deterministic.
#[derive(Clone, Debug, PartialEq)]
pub struct Record {
    pub v: u32,
    pub seq: u64,
    pub at: i64,
    pub envelope: Envelope,
    pub result: OpResult,
}

impl Serialize for Record {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        // Matches `#[serde(flatten)] envelope: Envelope` wire schema directly
        // without FlatMapSerializer overhead.
        let mut map = serializer.serialize_map(Some(9))?;
        map.serialize_entry("v", &self.v)?;
        map.serialize_entry("seq", &self.seq)?;
        map.serialize_entry("at", &self.at)?;
        map.serialize_entry("actor", &self.envelope.actor)?;
        map.serialize_entry("origin", &self.envelope.origin)?;
        map.serialize_entry("key", &self.envelope.key)?;
        map.serialize_entry("grants", &self.envelope.grants)?;
        map.serialize_entry("op", &self.envelope.op)?;
        map.serialize_entry("result", &self.result)?;
        map.end()
    }
}

impl<'de> Deserialize<'de> for Record {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            V,
            Seq,
            At,
            Actor,
            Origin,
            Key,
            Grants,
            Op,
            Result,
            Ignore,
        }

        impl<'de> Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct FieldVisitor;

                impl Visitor<'_> for FieldVisitor {
                    type Value = Field;

                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("a Record field identifier")
                    }

                    fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                        Ok(match value {
                            "v" => Field::V,
                            "seq" => Field::Seq,
                            "at" => Field::At,
                            "actor" => Field::Actor,
                            "origin" => Field::Origin,
                            "key" => Field::Key,
                            "grants" => Field::Grants,
                            "op" => Field::Op,
                            "result" => Field::Result,
                            _ => Field::Ignore,
                        })
                    }

                    fn visit_bytes<E: de::Error>(self, value: &[u8]) -> Result<Self::Value, E> {
                        Ok(match value {
                            b"v" => Field::V,
                            b"seq" => Field::Seq,
                            b"at" => Field::At,
                            b"actor" => Field::Actor,
                            b"origin" => Field::Origin,
                            b"key" => Field::Key,
                            b"grants" => Field::Grants,
                            b"op" => Field::Op,
                            b"result" => Field::Result,
                            _ => Field::Ignore,
                        })
                    }
                }

                deserializer.deserialize_identifier(FieldVisitor)
            }
        }

        struct RecordVisitor;

        impl<'de> Visitor<'de> for RecordVisitor {
            type Value = Record;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a Tasks WAL Record object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut v: Option<u32> = None;
                let mut seq: Option<u64> = None;
                let mut at: Option<i64> = None;
                let mut actor: Option<Principal> = None;
                let mut origin: Option<Origin> = None;
                let mut key: Option<String> = None;
                let mut grants: Option<BTreeSet<String>> = None;
                let mut op: Option<Op> = None;
                let mut result: Option<OpResult> = None;

                while let Some(field) = map.next_key::<Field>()? {
                    match field {
                        Field::V => {
                            if v.is_some() {
                                return Err(de::Error::duplicate_field("v"));
                            }
                            v = Some(map.next_value()?);
                        }
                        Field::Seq => {
                            if seq.is_some() {
                                return Err(de::Error::duplicate_field("seq"));
                            }
                            seq = Some(map.next_value()?);
                        }
                        Field::At => {
                            if at.is_some() {
                                return Err(de::Error::duplicate_field("at"));
                            }
                            at = Some(map.next_value()?);
                        }
                        Field::Actor => {
                            if actor.is_some() {
                                return Err(de::Error::duplicate_field("actor"));
                            }
                            actor = Some(map.next_value()?);
                        }
                        Field::Origin => {
                            if origin.is_some() {
                                return Err(de::Error::duplicate_field("origin"));
                            }
                            origin = Some(map.next_value()?);
                        }
                        Field::Key => {
                            if key.is_some() {
                                return Err(de::Error::duplicate_field("key"));
                            }
                            key = Some(map.next_value()?);
                        }
                        Field::Grants => {
                            if grants.is_some() {
                                return Err(de::Error::duplicate_field("grants"));
                            }
                            grants = Some(map.next_value()?);
                        }
                        Field::Op => {
                            if op.is_some() {
                                return Err(de::Error::duplicate_field("op"));
                            }
                            op = Some(map.next_value()?);
                        }
                        Field::Result => {
                            if result.is_some() {
                                return Err(de::Error::duplicate_field("result"));
                            }
                            result = Some(map.next_value()?);
                        }
                        Field::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }

                Ok(Record {
                    v: v.ok_or_else(|| de::Error::missing_field("v"))?,
                    seq: seq.ok_or_else(|| de::Error::missing_field("seq"))?,
                    at: at.ok_or_else(|| de::Error::missing_field("at"))?,
                    envelope: Envelope {
                        actor: actor.ok_or_else(|| de::Error::missing_field("actor"))?,
                        origin: origin.unwrap_or_default(),
                        key: key.ok_or_else(|| de::Error::missing_field("key"))?,
                        grants: grants.unwrap_or_default(),
                        op: op.ok_or_else(|| de::Error::missing_field("op"))?,
                    },
                    result: result.ok_or_else(|| de::Error::missing_field("result"))?,
                })
            }
        }

        deserializer.deserialize_map(RecordVisitor)
    }
}

fn segment_name(first_seq: u64) -> String {
    format!("{first_seq:020}.jsonl")
}

fn segments(dir: &Path) -> io::Result<Vec<PathBuf>> {
    let mut paths: Vec<PathBuf> = fs::read_dir(dir)?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "jsonl"))
        .collect();
    paths.sort();
    Ok(paths)
}

/// Every record in every segment, in order. A final line without its
/// newline in the last segment is a torn write that was never acknowledged:
/// it is truncated away. Any other unreadable line is corruption.
pub fn read_all(dir: &Path) -> Result<Vec<Record>, OpenError> {
    let paths = segments(dir)?;
    let mut out = Vec::new();
    let mut bytes = Vec::new();
    let total = paths.len();
    for (index, path) in paths.iter().enumerate() {
        let last_segment = index.saturating_add(1) == total;
        bytes.clear();
        File::open(path)?.read_to_end(&mut bytes)?;
        let mut offset = 0usize;
        while offset < bytes.len() {
            let tail = bytes.get(offset..).unwrap_or_default();
            let Some(rel_end) = tail.iter().position(|b| *b == b'\n') else {
                if last_segment {
                    truncate(path, offset as u64)?;
                    break;
                }
                return Err(OpenError::Corrupt(format!(
                    "{}: unterminated record in a sealed segment",
                    path.display()
                )));
            };
            let end = offset.saturating_add(rel_end);
            let line = bytes.get(offset..end).unwrap_or_default();
            match serde_json::from_slice::<Record>(line) {
                Ok(record) => out.push(record),
                Err(e) => {
                    return Err(OpenError::Corrupt(format!(
                        "{} at byte {offset}: {e}",
                        path.display()
                    )));
                }
            }
            offset = end.saturating_add(1);
        }
    }
    Ok(out)
}

fn truncate(path: &Path, len: u64) -> io::Result<()> {
    let file = OpenOptions::new().write(true).open(path)?;
    file.set_len(len)?;
    file.sync_all()
}

pub struct Writer {
    dir: PathBuf,
    file: File,
    size: u64,
    max: u64,
    next_seq: u64,
    buffer: Vec<u8>,
}

impl Writer {
    /// Continue the newest segment, or start one at `next_seq`.
    pub fn open(dir: &Path, next_seq: u64, max: u64) -> io::Result<Self> {
        let newest = segments(dir)?.pop();
        let (path, created) = match newest {
            Some(path) if fs::metadata(&path)?.len() < max => (path, false),
            _ => (dir.join(segment_name(next_seq)), true),
        };
        let file = OpenOptions::new().create(true).append(true).open(&path)?;
        if created {
            super::sync_dir(dir)?;
        }
        let size = file.metadata()?.len();
        Ok(Self {
            dir: dir.to_owned(),
            file,
            size,
            max,
            next_seq,
            buffer: Vec::with_capacity(4096),
        })
    }

    /// Append records and fsync once. Rotates afterwards when the segment is full.
    pub fn append(&mut self, records: &[Record]) -> io::Result<()> {
        self.buffer.clear();
        for record in records {
            serde_json::to_writer(&mut self.buffer, record).map_err(io::Error::other)?;
            self.buffer.push(b'\n');
        }
        self.file.write_all(&self.buffer)?;
        self.file.sync_data()?;
        self.size = self.size.saturating_add(self.buffer.len() as u64);
        if let Some(last) = records.last() {
            self.next_seq = last.seq.saturating_add(1);
        }
        if self.size >= self.max {
            let path = self.dir.join(segment_name(self.next_seq));
            self.file = OpenOptions::new().create(true).append(true).open(&path)?;
            super::sync_dir(&self.dir)?;
            self.size = 0;
        }
        Ok(())
    }
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;
    use cmux_tasks_core::op::TaskRef;

    #[test]
    fn record_streaming_serde_matches_flattened_envelope_wire_shape() {
        #[derive(Serialize)]
        struct ReferenceRecord<'a> {
            v: u32,
            seq: u64,
            at: i64,
            #[serde(flatten)]
            envelope: &'a Envelope,
            result: &'a OpResult,
        }
        let rec = Record {
            v: 1,
            seq: 42,
            at: 1_700_000_000,
            envelope: Envelope {
                actor: Principal::user("usr_alice"),
                origin: Origin::default(),
                key: "idem_42".to_owned(),
                grants: BTreeSet::from(["task.delete".to_owned()]),
                op: Op::TaskArchive(TaskRef { task: "CMX-1".to_owned() }),
            },
            result: OpResult::default(),
        };
        let ref_rec = ReferenceRecord {
            v: rec.v,
            seq: rec.seq,
            at: rec.at,
            envelope: &rec.envelope,
            result: &rec.result,
        };
        let got_json = serde_json::to_string(&rec).expect("ser got");
        let want_json = serde_json::to_string(&ref_rec).expect("ser want");
        assert_eq!(got_json, want_json);
        let round_trip: Record = serde_json::from_str(&got_json).expect("de");
        assert_eq!(round_trip, rec);
        let from_reader: Record = serde_json::from_reader(got_json.as_bytes()).expect("reader");
        assert_eq!(from_reader, rec);
        let from_val: Record =
            serde_json::from_value(serde_json::to_value(&rec).expect("to_val")).expect("from_val");
        assert_eq!(from_val, rec);
    }
}
