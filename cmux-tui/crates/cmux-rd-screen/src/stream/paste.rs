//! Paste an image from the viewer into the Mac. The viewer sends the image's bytes as ordered
//! `paste-image` messages on the input channel; the Mac puts the image on its pasteboard, presses
//! Command-V and answers with one `paste-image` host message. Only a host whose `caps` lists
//! `paste-image` takes it, and never in a view-only session.
//!
//! One message: `{"t":"paste-image","id":"...","i":0,"n":12,"f":"public.png","s":"<base64>"}`.

use crate::stream::wire::{
    PASTE_IMAGE_CAPABILITY, PASTE_IMAGE_TYPE, PasteImageOutcome, ScreenHostMessage, ScreenInput,
};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;

/// Raw bytes per chunk: 16 KB as base64, the data channel's message size.
pub const CHUNK_BYTES: usize = 12 * 1024;
/// The largest image the host takes (bytes before base64).
pub const MAXIMUM_BYTES: usize = 20 << 20;
/// The image types the host puts on its pasteboard (uniform type identifiers).
pub const TYPES: [&str; 4] = ["public.png", "public.jpeg", "public.heic", "public.tiff"];
const MAXIMUM_CHUNKS: i64 = MAXIMUM_BYTES.div_ceil(CHUNK_BYTES) as i64;

/// The messages for one image (empty when it is empty, too large or of another type).
pub fn chunks(data: &[u8], image_type: &str, id: &str) -> Vec<ScreenInput> {
    if data.is_empty() || data.len() > MAXIMUM_BYTES || !TYPES.contains(&image_type) {
        return Vec::new();
    }
    let count = data.len().div_ceil(CHUNK_BYTES) as i64;
    data.chunks(CHUNK_BYTES)
        .enumerate()
        .map(|(index, chunk)| ScreenInput {
            s: Some(STANDARD.encode(chunk)),
            i: Some(index as i64),
            n: Some(count),
            id: Some(id.to_owned()),
            f: Some(image_type.to_owned()),
            ..ScreenInput::new(PASTE_IMAGE_TYPE)
        })
        .collect()
}

/// What one chunk did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Step {
    /// Kept; more to come.
    Partial,
    /// The last chunk: the whole image.
    Complete { data: Vec<u8>, image_type: String, id: String },
    /// Dropped (the answer to send, about the image `id`).
    Failed { outcome: PasteImageOutcome, id: Option<String> },
    /// A later chunk of an image already answered as failed: no second answer.
    Ignored,
}

/// The host's side of an image paste: collects one image's chunks in order. A chunk out of order,
/// or from another image, drops what it had.
#[derive(Clone, Debug, Default)]
pub struct Assembler {
    id: Option<String>,
    failed_id: Option<String>,
    image_type: String,
    expected: i64,
    count: i64,
    data: Vec<u8>,
}

impl Assembler {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn take(&mut self, input: &ScreenInput) -> Step {
        if let Some(failed) = &self.failed_id
            && input.id.as_ref() == Some(failed)
            && input.i != Some(0)
        {
            return Step::Ignored;
        }
        let (Some(id), Some(index), Some(count), Some(image_type), Some(chunk)) = (
            input.id.clone(),
            input.i,
            input.n,
            input.f.clone(),
            input.s.as_deref().and_then(|s| STANDARD.decode(s).ok()),
        ) else {
            return self.fail(PasteImageOutcome::Incomplete, input.id.clone());
        };
        if !TYPES.contains(&image_type.as_str())
            || !(1..=MAXIMUM_CHUNKS).contains(&count)
            || chunk.len() > CHUNK_BYTES
        {
            return self.fail(PasteImageOutcome::Refused, Some(id));
        }
        if index == 0 {
            self.failed_id = None;
            self.id = Some(id.clone());
            self.image_type.clone_from(&image_type);
            self.count = count;
            self.expected = 0;
            self.data = Vec::new();
        }
        if self.id.as_ref() != Some(&id)
            || index != self.expected
            || count != self.count
            || image_type != self.image_type
        {
            return self.fail(PasteImageOutcome::Incomplete, Some(id));
        }
        self.data.extend_from_slice(&chunk);
        if self.data.len() > MAXIMUM_BYTES {
            return self.fail(PasteImageOutcome::Refused, Some(id));
        }
        self.expected += 1;
        if self.expected != count {
            return Step::Partial;
        }
        let data = std::mem::take(&mut self.data);
        self.reset();
        Step::Complete { data, image_type, id }
    }

    fn fail(&mut self, outcome: PasteImageOutcome, id: Option<String>) -> Step {
        self.reset();
        self.failed_id.clone_from(&id);
        Step::Failed { outcome, id }
    }

    fn reset(&mut self) {
        self.id = None;
        self.image_type.clear();
        self.expected = 0;
        self.count = 0;
        self.data = Vec::new();
    }
}

/// What the host does with one `paste-image` chunk before the backend pastes.
#[derive(Clone, Debug, PartialEq)]
pub enum ChunkAnswer {
    /// Nothing to send yet.
    Wait,
    /// Send this answer (boxed: a host message can carry a whole cursor shape).
    Answer(Box<ScreenHostMessage>),
    /// The whole image: paste it, then answer `pasted` or `refused` about `id`.
    Paste { data: Vec<u8>, image_type: String, id: String },
}

/// One chunk: a view-only session, or a backend that does not paste images, refuses every image
/// (once, at chunk 0); otherwise the assembler's step.
pub fn take_chunk(
    assembler: &mut Assembler,
    input: &ScreenInput,
    view_only: bool,
    backend_capabilities: &[String],
) -> ChunkAnswer {
    if view_only || !backend_capabilities.iter().any(|c| c == PASTE_IMAGE_CAPABILITY) {
        return if input.i == Some(0) {
            ChunkAnswer::Answer(Box::new(ScreenHostMessage::paste_image(
                PasteImageOutcome::Refused,
                input.id.clone(),
            )))
        } else {
            ChunkAnswer::Wait
        };
    }
    match assembler.take(input) {
        Step::Partial | Step::Ignored => ChunkAnswer::Wait,
        Step::Failed { outcome, id } => {
            ChunkAnswer::Answer(Box::new(ScreenHostMessage::paste_image(outcome, id)))
        }
        Step::Complete { data, image_type, id } => ChunkAnswer::Paste { data, image_type, id },
    }
}

#[cfg(test)]
#[path = "paste_tests.rs"]
mod tests;
