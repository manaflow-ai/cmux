//! Voicemails left while this Mac was offline (DESIGN section 3.4): on `chief_voicemail` the Mac
//! lists them, downloads and transcribes each, posts it into the Chief conversation ("Voicemail
//! from your phone, 0:42: …", `via: "voicemail"`, the audio attached) and deletes it from the
//! server once it reached the Chief. One that fails stays on the server for the next `hello`.

use std::sync::Arc;

use anyhow::Result;
use cmux_mobile_link::api::ChiefVoicemail;

use super::BoxFuture;
use super::chief::{Attachment, Chief};
use super::stt::Transcriber;

/// The backend's voicemail routes.
pub trait VoicemailApi: Send + Sync {
    fn list(&self) -> BoxFuture<'_, Result<Vec<ChiefVoicemail>>>;
    fn audio<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Vec<u8>>>;
    fn delete<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<()>>;
}

impl VoicemailApi for cmux_mobile_link::api::ApiClient {
    fn list(&self) -> BoxFuture<'_, Result<Vec<ChiefVoicemail>>> {
        Box::pin(async { Ok(self.chief_voicemails().await?) })
    }

    fn audio<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Vec<u8>>> {
        Box::pin(async move { Ok(self.chief_voicemail_audio(id).await?) })
    }

    fn delete<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { Ok(self.delete_chief_voicemail(id).await?) })
    }
}

/// `seconds` as `M:SS`.
pub fn length(seconds: u32) -> String {
    format!("{}:{:02}", seconds / 60, seconds % 60)
}

/// The words posted for one voicemail.
pub fn message(seconds: u32, transcript: &str) -> String {
    let transcript = transcript.trim();
    if transcript.is_empty() {
        format!(
            "Voicemail from your phone, {}: (no words I could make out; the recording is attached)",
            length(seconds)
        )
    } else {
        format!("Voicemail from your phone, {}: {transcript}", length(seconds))
    }
}

/// What a drain did.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Drained {
    pub posted: usize,
    pub failed: usize,
}

/// Lists, transcribes, posts and deletes every waiting voicemail.
pub async fn drain(
    api: &dyn VoicemailApi,
    stt: &Arc<dyn Transcriber>,
    chief: &Arc<dyn Chief>,
) -> Result<Drained> {
    let mut drained = Drained::default();
    for voicemail in api.list().await? {
        match one(api, stt, chief, &voicemail).await {
            Ok(()) => drained.posted += 1,
            Err(error) => {
                drained.failed += 1;
                tracing::warn!(target: "chief_phone", id = voicemail.id, "voicemail not delivered: {error:#}");
            }
        }
    }
    Ok(drained)
}

async fn one(
    api: &dyn VoicemailApi,
    stt: &Arc<dyn Transcriber>,
    chief: &Arc<dyn Chief>,
    voicemail: &ChiefVoicemail,
) -> Result<()> {
    let audio = api.audio(&voicemail.id).await?;
    let (samples, rate) = super::wav::decode(&audio)?;
    let seconds = if voicemail.seconds > 0 {
        voicemail.seconds
    } else {
        (samples.len() as u64 / u64::from(rate.max(1))) as u32
    };
    let transcript = match stt.transcribe(samples, rate).await {
        Ok(text) => text,
        // The recording still reaches the Chief, attached.
        Err(error) => {
            tracing::warn!(target: "chief_phone", "voicemail not transcribed: {error:#}");
            String::new()
        }
    };
    let attachment = Attachment {
        name: format!("Voicemail {}.wav", length(seconds).replace(':', "m")),
        mime_type: "audio/wav".into(),
        duration_ms: Some(u64::from(seconds) * 1000),
        bytes: audio,
    };
    chief.post(message(seconds, &transcript), "voicemail", Some(attachment)).await?;
    api.delete(&voicemail.id).await
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;
    use crate::chief_phone::call::tests::{FakeChief, FakeStt};

    #[derive(Default)]
    struct FakeApi {
        waiting: Mutex<Vec<ChiefVoicemail>>,
        deleted: Mutex<Vec<String>>,
    }

    impl VoicemailApi for FakeApi {
        fn list(&self) -> BoxFuture<'_, Result<Vec<ChiefVoicemail>>> {
            let list = self.waiting.lock().unwrap().clone();
            Box::pin(async { Ok(list) })
        }

        fn audio<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<Vec<u8>>> {
            Box::pin(async move {
                if id == "broken" {
                    return Ok(b"not audio".to_vec());
                }
                Ok(crate::chief_phone::wav::encode(&vec![1000i16; 8000 * 3], 8000))
            })
        }

        fn delete<'a>(&'a self, id: &'a str) -> BoxFuture<'a, Result<()>> {
            self.deleted.lock().unwrap().push(id.to_owned());
            self.waiting.lock().unwrap().retain(|v| v.id != id);
            Box::pin(async { Ok(()) })
        }
    }

    fn voicemail(id: &str, seconds: u32) -> ChiefVoicemail {
        ChiefVoicemail { id: id.into(), at: None, seconds, from_masked: Some("+1•••1234".into()) }
    }

    #[tokio::test]
    async fn each_voicemail_reaches_the_chief_and_is_deleted_after() {
        let api = FakeApi::default();
        *api.waiting.lock().unwrap() = vec![voicemail("v1", 42), voicemail("broken", 5), voicemail("v2", 0)];
        let stt: Arc<dyn Transcriber> =
            Arc::new(FakeStt(Mutex::new(["Call me back about the deploy".into(), String::new()].into())));
        let fake = Arc::new(FakeChief::default());
        let chief: Arc<dyn Chief> = fake.clone();
        let drained = drain(&api, &stt, &chief).await.unwrap();
        assert_eq!(drained, Drained { posted: 2, failed: 1 });
        assert_eq!(
            fake.asked.lock().unwrap().clone(),
            [
                ("Voicemail from your phone, 0:42: Call me back about the deploy".to_owned(), "voicemail"),
                (
                    "Voicemail from your phone, 0:03: (no words I could make out; the recording is attached)"
                        .to_owned(),
                    "voicemail"
                ),
            ]
        );
        // The one that failed stays for the next try.
        assert_eq!(api.deleted.lock().unwrap().clone(), ["v1", "v2"]);
        assert_eq!(api.waiting.lock().unwrap().len(), 1);
    }

    #[test]
    fn lengths_read_as_minutes_and_seconds() {
        assert_eq!(length(42), "0:42");
        assert_eq!(length(125), "2:05");
    }
}
