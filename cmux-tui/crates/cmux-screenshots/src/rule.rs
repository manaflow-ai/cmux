//! Which files a source lists and which subfolders it enters (Swift `ScreenshotScanRule`).

use unicode_normalization::UnicodeNormalization;

/// A file's kind, from its extension (Swift `FileGridMediaKind`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum MediaKind {
    /// A still image.
    Image,
    /// A movie.
    Video,
    /// Anything else.
    Other,
}

impl MediaKind {
    /// Its bit in a [`ScanRule::kinds`] mask.
    pub const fn bit(self) -> u32 {
        match self {
            Self::Image => 1,
            Self::Video => 2,
            Self::Other => 4,
        }
    }

    /// The kind of a C ABI raw value (1 image, 2 video, 3 other).
    pub const fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::Image),
            2 => Some(Self::Video),
            3 => Some(Self::Other),
            _ => None,
        }
    }

    /// The C ABI raw value (1 image, 2 video, 3 other).
    pub const fn raw(self) -> u32 {
        match self {
            Self::Image => 1,
            Self::Video => 2,
            Self::Other => 3,
        }
    }
}

/// The kinds mask of images and videos (the default rule).
pub const IMAGES_AND_VIDEOS: u32 = 1 | 2;

/// What a source lists: file kinds, name prefixes, how deep it looks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScanRule {
    /// The kinds listed, as [`MediaKind::bit`]s; 0 lists every kind.
    pub kinds: u32,
    /// Extensions (lowercase, no dot) listed as images whatever the system says (Snagit's `snagx`).
    pub extra_image_extensions: Vec<String>,
    /// When not empty, only files whose name starts with one of these are listed.
    pub name_prefixes: Vec<String>,
    /// How many folder levels below the source folder are read (0: the folder alone).
    pub depth: usize,
    /// When set, only subfolders whose name starts with it are entered.
    pub folder_prefix: Option<String>,
}

impl Default for ScanRule {
    fn default() -> Self {
        Self {
            kinds: IMAGES_AND_VIDEOS,
            extra_image_extensions: Vec::new(),
            name_prefixes: Vec::new(),
            depth: 0,
            folder_prefix: None,
        }
    }
}

/// The extension of a file name as `NSString.pathExtension` gives it: the text after the last
/// dot of the last path component, empty when there is none or the name starts with that dot.
pub fn path_extension(name: &str) -> &str {
    let name = name.trim_end_matches('/');
    let last = name.rsplit('/').next().unwrap_or(name);
    match last.rfind('.') {
        Some(dot) if dot > 0 => last.get(dot.saturating_add(1)..).unwrap_or_default(),
        _ => "",
    }
}

/// Whether `text` starts with `prefix` under canonical equivalence (Swift `String.hasPrefix`):
/// a decomposed `é` a file system kept matches a composed one.
pub fn has_prefix(text: &str, prefix: &str) -> bool {
    if text.starts_with(prefix) {
        return true;
    }
    if text.is_ascii() {
        if prefix.is_ascii() {
            return false;
        }
        // ASCII is already NFC; compare directly without allocating normalized Strings.
        let mut t = text.chars();
        for pc in prefix.nfc() {
            if t.next() != Some(pc) {
                return false;
            }
        }
        return true;
    }
    let mut t = text.nfc();
    for pc in prefix.nfc() {
        if t.next() != Some(pc) {
            return false;
        }
    }
    true
}

fn matches_extra_extension(name: &str, extras: &[String]) -> bool {
    let ext = path_extension(name);
    if ext.is_empty() {
        return false;
    }
    if ext.is_ascii() {
        extras.iter().any(|extra| {
            extra.len() == ext.len()
                && ext.bytes().zip(extra.bytes()).all(|(a, b)| a.to_ascii_lowercase() == b)
        })
    } else {
        let lowered = ext.to_lowercase();
        extras.iter().any(|extra| extra == &lowered)
    }
}

impl ScanRule {
    /// Images and videos, `depth` levels down, entering only folders whose name starts with
    /// `folder_prefix` when it is set.
    pub fn with_depth(depth: usize, folder_prefix: Option<&str>) -> Self {
        Self { depth, folder_prefix: folder_prefix.map(str::to_owned), ..Self::default() }
    }

    /// Whether the rule lists `kind`.
    pub fn lists(&self, kind: MediaKind) -> bool {
        self.kinds == 0 || self.kinds & kind.bit() != 0
    }

    /// The kind of a file the rule lists, or None when it does not list it.
    ///
    /// `system_kind` is what the system says the file's extension is (the app asks UTType).
    pub fn kind_of_file_named(&self, name: &str, system_kind: MediaKind) -> Option<MediaKind> {
        if name.starts_with('.') {
            return None;
        }
        if !self.name_prefixes.is_empty() && !self.name_prefixes.iter().any(|p| has_prefix(name, p))
        {
            return None;
        }
        let kind = if !self.extra_image_extensions.is_empty()
            && matches_extra_extension(name, &self.extra_image_extensions)
        {
            MediaKind::Image
        } else {
            system_kind
        };
        self.lists(kind).then_some(kind)
    }

    /// Whether a subfolder named `name` is read (depth permitting).
    pub fn enters_folder(&self, name: &str) -> bool {
        if name.starts_with('.') {
            return false;
        }
        self.folder_prefix.as_deref().is_none_or(|p| has_prefix(name, p))
    }
}

#[cfg(test)]
#[path = "rule_tests.rs"]
mod tests;
