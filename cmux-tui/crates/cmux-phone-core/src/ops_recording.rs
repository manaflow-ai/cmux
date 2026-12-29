//! Recording, feedback clip, and replica op dispatch for [`crate::ops`].

use crate::devices::{PhoneDevice, PhoneDeviceId};
use crate::ops::{BadRequest, decode};
use crate::ops_wire::{cached_replica_keys, encode, encode_one, recorder_error, unreadable};
use crate::recording::{self, PhoneInput, Recorder, Recording};
use crate::{feedback, log_tail, replica};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;

fn log_limit() -> usize {
    8
}

pub(crate) fn dispatch_recording_and_replica(
    op: &str,
    request: &[u8],
) -> Option<Result<Vec<u8>, BadRequest>> {
    Some(match op {
        // A new recording's id from the local time and a UUID.
        // year, month, day, hour, minute, second.
        "recording_id" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                time: [u32; 6],
                #[serde(borrow)]
                uuid: Cow<'a, str>,
            }
            let Req { time, uuid } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("id", &recording::recording_id(time, &uuid))
        }
        // The files a new recording writes, or `already_recording`.
        "recorder_start" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default)]
                recorder: Option<Recorder>,
                #[serde(borrow)]
                id: Cow<'a, str>,
                capabilities: u64,
            }
            #[derive(Serialize)]
            struct Rep<'a> {
                log: Option<&'a str>,
                video: &'a str,
            }
            let Req { recorder, id, capabilities } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            let Some(id) = PhoneDeviceId::parse(&id) else {
                return Some(unreadable("the phone id"));
            };
            match recording::plan(recorder.is_some(), &id, capabilities) {
                Ok((video, log)) => encode(&Rep { log, video: &video }),
                Err(error) => recorder_error(error),
            }
        }
        // The recorder once its video (and maybe log) process started.
        "recorder_begin" => {
            #[derive(Deserialize)]
            struct Req {
                id: String,
                device: PhoneDevice,
                started_at: String,
                video: String,
                #[serde(default)]
                log: Option<String>,
                uptime_nanos: i64,
            }
            let Req { id, device, started_at, video, log, uptime_nanos } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one(
                "recorder",
                &recording::begin(id, device, started_at, video, log, uptime_nanos),
            )
        }
        // Logs an input sent to `device_id`, when it is the recorded phone.
        "recorder_note" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default)]
                recorder: Option<Recorder>,
                input: PhoneInput,
                #[serde(borrow)]
                device_id: Cow<'a, str>,
                uptime_nanos: i64,
            }
            #[derive(Serialize)]
            struct Rep {
                noted: bool,
                recorder: Recorder,
            }
            let Req { recorder, input, device_id, uptime_nanos } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            let Some(mut recorder) = recorder else {
                return Some(Ok(br#"{"noted":false,"recorder":null}"#.to_vec()));
            };
            let noted = recording::note(&mut recorder, &input, &device_id, uptime_nanos);
            encode(&Rep { noted, recorder })
        }
        // The stopped recording, or `not_recording`.
        "recorder_stop" => {
            #[derive(Deserialize)]
            struct Req {
                #[serde(default)]
                recorder: Option<Recorder>,
                #[serde(default)]
                notes: String,
                uptime_nanos: i64,
            }
            #[derive(Serialize)]
            struct Rep {
                poster: &'static str,
                recording: Recording,
            }
            let Req { recorder, notes, uptime_nanos } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            match recording::stop(recorder, notes, uptime_nanos) {
                Ok(recording) => encode(&Rep { poster: recording::POSTER_FILE, recording }),
                Err(error) => recorder_error(error),
            }
        }
        // The files a stopped recording writes; `poster`: the poster frame was saved.
        "recording_files" => {
            #[derive(Deserialize)]
            struct Req {
                recording: Recording,
                #[serde(default)]
                poster: bool,
            }
            #[derive(Serialize)]
            struct Rep {
                events_jsonl: String,
                manifest: String,
                notes_md: String,
                recording: Recording,
            }
            let Req { mut recording, poster } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            if poster {
                recording.poster = Some(recording::POSTER_FILE.to_owned());
            }
            let files = recording::files(&recording);
            encode(&Rep {
                events_jsonl: files.events_jsonl,
                manifest: files.manifest,
                notes_md: files.notes_md,
                recording,
            })
        }
        // `manifest.json` read back.
        "recording_read" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                manifest: Cow<'a, str>,
            }
            let Req { manifest } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            match recording::read_manifest(manifest.as_bytes()) {
                Ok(recording) => encode_one("recording", &recording),
                Err(what) => unreadable(&format!("the recording manifest: {what}")),
            }
        }
        // One `events.jsonl` line's value for an input at `at` seconds.
        "recording_event" => {
            #[derive(Deserialize)]
            struct Req {
                at: f64,
                input: PhoneInput,
            }
            let Req { at, input } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode_one("event", &recording::RecordingEvent::new(at, &input))
        }
        // The feedback message and attachments for a stopped recording.
        // The recording's `device-log.ndjson`, when it has one.
        "feedback_clip" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                recording: Recording,
                #[serde(default, borrow)]
                log_ndjson: Option<Cow<'a, str>>,
                #[serde(default = "log_limit")]
                log_limit: usize,
                #[serde(borrow)]
                folder_url: Cow<'a, str>,
                #[serde(default)]
                strings: feedback::Strings,
            }
            let Req { recording, log_ndjson, log_limit, folder_url, strings } =
                match decode(request) {
                    Ok(r) => r,
                    Err(e) => return Some(Err(e)),
                };
            let log = log_ndjson
                .map(|ndjson| log_tail::log_tail(ndjson.as_bytes(), log_limit))
                .unwrap_or_default();
            encode(&feedback::clip(&recording, &log, &folder_url, &strings))
        }
        // The cloud host replica follower's defaults keys and host name limit.
        "replica_keys" => {
            if let Err(e) = decode::<serde::de::IgnoredAny>(request) {
                return Some(Err(e));
            }
            Ok(cached_replica_keys().to_vec())
        }
        // The first step of one piece of lease work.
        "replica_apply" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                want: replica::Want,
                #[serde(default)]
                renew: bool,
                #[serde(default, borrow)]
                published_user: Option<Cow<'a, str>>,
            }
            let Req { want, renew, published_user } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode(&replica::apply(&want, renew, published_user.as_deref()))
        }
        // The purge step, given `cloud-host-replica-status`.
        "replica_purge" => {
            #[derive(Deserialize)]
            struct Req {
                #[serde(default)]
                renew: bool,
                #[serde(default)]
                daemon: Option<i64>,
                #[serde(default)]
                purge_asked: Option<i64>,
                status: replica::Status,
            }
            let Req { renew, daemon, purge_asked, status } = match decode(request) {
                Ok(r) => r,
                Err(e) => return Some(Err(e)),
            };
            encode(&replica::purge(renew, daemon, purge_asked, &status))
        }
        // `cloud-host-replica-set`'s fields once the token is read.
        "replica_lease" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                origin: Option<Cow<'a, str>>,
                token: String,
                expires_at: u64,
                #[serde(default)]
                client_version: Option<String>,
                #[serde(borrow)]
                computer_name: Cow<'a, str>,
            }
            let Req { origin, token, expires_at, client_version, computer_name } =
                match decode(request) {
                    Ok(r) => r,
                    Err(e) => return Some(Err(e)),
                };
            encode_one(
                "lease",
                &replica::lease(
                    origin.as_deref(),
                    token,
                    expires_at,
                    client_version,
                    &computer_name,
                ),
            )
        }
        _ => return None,
    })
}
