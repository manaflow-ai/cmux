//! The Mac's general pasteboard (NSPasteboard) as the session's clipboard: plain UTF-8 text
//! (`public.utf8-plain-text`), PNG images (`public.png`, a TIFF-only copy converted) and
//! files (`public.file-url` items), read and written through the Objective-C runtime like
//! the rest of the host (sys.rs), so the CLI binary loads AppKit only for a session.

use super::sys::{self, appkit, msg, release, sel, send_id, AutoreleasePool, Id, Sel};
use crate::clipboard::{MediaRead, Pasteboard, TextRead, CONCEALED};
use crate::clipboard_files::{self, Stage};
use cmux_rd_proto::clipboard::{preferred, ClipboardItem, PreferredKind};
use std::ffi::c_void;
use std::path::PathBuf;

/// NSUTF8StringEncoding.
const UTF8: usize = 4;
/// NSPasteboardTypeString's value.
const PLAIN_TEXT: &[u8] = b"public.utf8-plain-text";
const PNG: &[u8] = b"public.png";
const TIFF: &[u8] = b"public.tiff";
const FILE_URL: &[u8] = b"public.file-url";
/// NSBitmapImageFileTypePNG.
const BITMAP_PNG: usize = 4;

/// Whether this Mac's pasteboard can be reached: the frameworks load and NSPasteboard exists.
pub fn available() -> bool {
    sys::load().is_ok() && appkit::available().is_ok() && !sys::class(c"NSPasteboard").is_null()
}

/// The general pasteboard, a process-wide object AppKit keeps alive.
pub struct MacPasteboard {
    board: Id,
    /// Folders of the files the viewer copied here.
    stage: Stage,
}

impl MacPasteboard {
    pub fn open() -> Option<Self> {
        if !available() {
            return None;
        }
        let _pool = AutoreleasePool::new();
        let board = send_id(sys::class(c"NSPasteboard"), c"generalPasteboard");
        (!board.is_null()).then_some(Self { board, stage: Stage::new() })
    }
}

/// A retained NSString of `bytes` (UTF-8), released by the caller; nil when not UTF-8.
fn ns_string(bytes: &[u8]) -> Id {
    let alloc = send_id(sys::class(c"NSString"), c"alloc");
    if alloc.is_null() {
        return std::ptr::null_mut();
    }
    // SAFETY: -initWithBytes:length:encoding: reads `bytes.len()` bytes and returns a
    // retained string (nil when they are not valid in the encoding; alloc is then freed).
    unsafe {
        msg::<unsafe extern "C" fn(Id, Sel, *const c_void, usize, usize) -> Id>()(
            alloc,
            sel(c"initWithBytes:length:encoding:"),
            bytes.as_ptr().cast(),
            bytes.len(),
            UTF8,
        )
    }
}

/// The UTF-8 of an NSString (empty for nil).
fn rust_string(text: Id) -> String {
    if text.is_null() {
        return String::new();
    }
    sys::string(text)
}

/// The items of an NSArray (borrowed; valid while the array lives).
fn array_items(array: Id) -> Vec<Id> {
    if array.is_null() {
        return Vec::new();
    }
    // SAFETY: -count returns an NSUInteger; -objectAtIndex: an object for an index under it.
    unsafe {
        let n = msg::<unsafe extern "C" fn(Id, Sel) -> usize>()(array, sel(c"count"));
        (0..n)
            .map(|i| {
                msg::<unsafe extern "C" fn(Id, Sel, usize) -> Id>()(
                    array,
                    sel(c"objectAtIndex:"),
                    i,
                )
            })
            .collect()
    }
}

/// The bytes of an NSData, or `TooLarge` past `max` (not copied).
fn data_bytes(data: Id, max: usize) -> Result<Vec<u8>, usize> {
    if data.is_null() {
        return Ok(Vec::new());
    }
    // SAFETY: -length and -bytes of a live NSData; the bytes are copied at once.
    unsafe {
        let n = msg::<unsafe extern "C" fn(Id, Sel) -> usize>()(data, sel(c"length"));
        if n > max {
            return Err(n);
        }
        let bytes = msg::<unsafe extern "C" fn(Id, Sel) -> *const u8>()(data, sel(c"bytes"));
        if bytes.is_null() || n == 0 {
            return Ok(Vec::new());
        }
        Ok(std::slice::from_raw_parts(bytes, n).to_vec())
    }
}

impl MacPasteboard {
    /// The pasteboard's types, in the order the copying app put them.
    fn types(&self) -> Vec<String> {
        array_items(send_id(self.board, c"types")).into_iter().map(rust_string).collect()
    }

    /// The data of type `kind`, autoreleased (nil when absent).
    fn data_for(&self, kind: &[u8]) -> Id {
        let kind = ns_string(kind);
        if kind.is_null() {
            return std::ptr::null_mut();
        }
        // SAFETY: -dataForType: returns an autoreleased NSData or nil.
        let data = unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(self.board, sel(c"dataForType:"), kind)
        };
        release(kind);
        data
    }

    /// The paths of the copied files (one `public.file-url` per pasteboard item).
    fn file_paths(&self) -> Vec<PathBuf> {
        let kind = ns_string(FILE_URL);
        if kind.is_null() {
            return Vec::new();
        }
        let items = array_items(send_id(self.board, c"pasteboardItems"));
        let paths = items
            .into_iter()
            .filter_map(|item| {
                // SAFETY: -[NSPasteboardItem stringForType:] returns an autoreleased NSString or nil.
                let url = unsafe {
                    msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(
                        item,
                        sel(c"stringForType:"),
                        kind,
                    )
                };
                (!url.is_null()).then(|| rust_string(url))
            })
            .filter_map(|url| clipboard_files::url_path(&url))
            .collect();
        release(kind);
        paths
    }

    /// The image as PNG: `public.png` as is, else `public.tiff` converted.
    fn png(&self, max: usize) -> MediaRead {
        let png = self.data_for(PNG);
        if !png.is_null() {
            return match data_bytes(png, max) {
                Ok(bytes) if !bytes.is_empty() => MediaRead::Item(ClipboardItem::Png(bytes)),
                Ok(_) => MediaRead::None,
                Err(n) => MediaRead::TooLarge(n),
            };
        }
        let tiff = self.data_for(TIFF);
        if tiff.is_null() {
            return MediaRead::None;
        }
        // A TIFF is larger than its PNG; bound the input at four times the output's limit.
        // SAFETY: -length of a live NSData.
        let tiff_len =
            unsafe { msg::<unsafe extern "C" fn(Id, Sel) -> usize>()(tiff, sel(c"length")) };
        if tiff_len > max.saturating_mul(4) {
            return MediaRead::TooLarge(tiff_len);
        }
        // SAFETY: +imageRepWithData: returns an autoreleased NSBitmapImageRep or nil;
        // -representationUsingType:properties: an autoreleased NSData or nil.
        let converted = unsafe {
            let rep = msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(
                sys::class(c"NSBitmapImageRep"),
                sel(c"imageRepWithData:"),
                tiff,
            );
            if rep.is_null() {
                return MediaRead::None;
            }
            let props = send_id(sys::class(c"NSDictionary"), c"dictionary");
            msg::<unsafe extern "C" fn(Id, Sel, usize, Id) -> Id>()(
                rep,
                sel(c"representationUsingType:properties:"),
                BITMAP_PNG,
                props,
            )
        };
        match data_bytes(converted, max) {
            Ok(bytes) if !bytes.is_empty() => MediaRead::Item(ClipboardItem::Png(bytes)),
            Ok(_) => MediaRead::None,
            Err(n) => MediaRead::TooLarge(n),
        }
    }

    fn write_png(&mut self, png: &[u8]) -> Result<(), String> {
        let kind = ns_string(PNG);
        if kind.is_null() {
            return Err("NSString refused the type".into());
        }
        // SAFETY: +dataWithBytes:length: copies the bytes into an autoreleased NSData;
        // -clearContents returns an NSInteger, -setData:forType: a BOOL.
        let ok = unsafe {
            let data = msg::<unsafe extern "C" fn(Id, Sel, *const c_void, usize) -> Id>()(
                sys::class(c"NSData"),
                sel(c"dataWithBytes:length:"),
                png.as_ptr().cast(),
                png.len(),
            );
            msg::<unsafe extern "C" fn(Id, Sel) -> isize>()(self.board, sel(c"clearContents"));
            !data.is_null()
                && msg::<unsafe extern "C" fn(Id, Sel, Id, Id) -> u8>()(
                    self.board,
                    sel(c"setData:forType:"),
                    data,
                    kind,
                ) != 0
        };
        release(kind);
        if ok {
            Ok(())
        } else {
            Err("NSPasteboard refused setData:forType:".into())
        }
    }

    fn write_files(
        &mut self,
        files: &[cmux_rd_proto::clipboard::ClipboardFile],
    ) -> Result<(), String> {
        let paths = self.stage.write(files).map_err(|e| format!("staging the files: {e}"))?;
        let mut urls: Vec<Id> = Vec::with_capacity(paths.len());
        for path in &paths {
            let text = ns_string(path.to_string_lossy().as_bytes());
            if text.is_null() {
                continue;
            }
            // SAFETY: +fileURLWithPath: returns an autoreleased NSURL.
            let url = unsafe {
                msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(
                    sys::class(c"NSURL"),
                    sel(c"fileURLWithPath:"),
                    text,
                )
            };
            release(text);
            if !url.is_null() {
                urls.push(url);
            }
        }
        if urls.is_empty() {
            return Err("no file URL to write".into());
        }
        // SAFETY: +arrayWithObjects:count: reads `urls.len()` ids and returns an autoreleased
        // NSArray; -writeObjects: returns a BOOL.
        let ok = unsafe {
            let array = msg::<unsafe extern "C" fn(Id, Sel, *const Id, usize) -> Id>()(
                sys::class(c"NSArray"),
                sel(c"arrayWithObjects:count:"),
                urls.as_ptr(),
                urls.len(),
            );
            msg::<unsafe extern "C" fn(Id, Sel) -> isize>()(self.board, sel(c"clearContents"));
            msg::<unsafe extern "C" fn(Id, Sel, Id) -> u8>()(
                self.board,
                sel(c"writeObjects:"),
                array,
            ) != 0
        };
        if ok {
            Ok(())
        } else {
            Err("NSPasteboard refused writeObjects:".into())
        }
    }
}

/// Whether a pasteboard type names an image this host reads.
fn is_image(kind: &str) -> bool {
    kind == "public.png" || kind == "public.tiff"
}

impl Pasteboard for MacPasteboard {
    fn media(&self) -> bool {
        true
    }

    fn concealed(&mut self) -> bool {
        let _pool = AutoreleasePool::new();
        self.types().iter().any(|t| t == CONCEALED)
    }

    fn read_media(&mut self, max: usize) -> MediaRead {
        let _pool = AutoreleasePool::new();
        let types = self.types();
        let has_files = types.iter().any(|t| t == "public.file-url");
        let has_image = types.iter().any(|t| is_image(t));
        let has_text = types.iter().any(|t| t == "public.utf8-plain-text");
        let image_first = types.first().is_some_and(|t| is_image(t));
        match preferred(has_files, has_image, has_text, image_first) {
            Some(PreferredKind::Files) => {
                let paths = self.file_paths();
                match clipboard_files::read_paths(&paths, max) {
                    // Only folders: the names as text, as a Finder copy pastes in an editor.
                    MediaRead::None => MediaRead::None,
                    read => read,
                }
            }
            Some(PreferredKind::Png) => self.png(max),
            Some(PreferredKind::Text) | None => MediaRead::None,
        }
    }

    fn write_media(&mut self, item: &ClipboardItem) -> Result<(), String> {
        let _pool = AutoreleasePool::new();
        match item {
            ClipboardItem::Png(png) => self.write_png(png),
            ClipboardItem::Files(files) => self.write_files(files),
            ClipboardItem::Text(text) => self.write_text(text),
        }
    }

    fn change_count(&mut self) -> i64 {
        // SAFETY: -changeCount returns an NSInteger.
        let count = unsafe {
            msg::<unsafe extern "C" fn(Id, Sel) -> isize>()(self.board, sel(c"changeCount"))
        };
        count as i64
    }

    fn read_text(&mut self, max: usize) -> TextRead {
        let _pool = AutoreleasePool::new();
        let kind = ns_string(PLAIN_TEXT);
        if kind.is_null() {
            return TextRead::None;
        }
        // SAFETY: -stringForType: returns an autoreleased NSString or nil.
        let text = unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, Id) -> Id>()(
                self.board,
                sel(c"stringForType:"),
                kind,
            )
        };
        release(kind);
        if text.is_null() {
            return TextRead::None;
        }
        // SAFETY: -lengthOfBytesUsingEncoding: returns an NSUInteger (0 when not encodable).
        let len = unsafe {
            msg::<unsafe extern "C" fn(Id, Sel, usize) -> usize>()(
                text,
                sel(c"lengthOfBytesUsingEncoding:"),
                UTF8,
            )
        };
        if len > max {
            return TextRead::TooLarge(len);
        }
        // SAFETY: -dataUsingEncoding: returns an autoreleased NSData or nil; -bytes points at
        // its -length bytes while the data lives (inside this pool), copied at once.
        unsafe {
            let data = msg::<unsafe extern "C" fn(Id, Sel, usize) -> Id>()(
                text,
                sel(c"dataUsingEncoding:"),
                UTF8,
            );
            if data.is_null() {
                return TextRead::None;
            }
            let n = msg::<unsafe extern "C" fn(Id, Sel) -> usize>()(data, sel(c"length"));
            if n > max {
                return TextRead::TooLarge(n);
            }
            let bytes = msg::<unsafe extern "C" fn(Id, Sel) -> *const u8>()(data, sel(c"bytes"));
            if bytes.is_null() || n == 0 {
                return TextRead::Text(String::new());
            }
            let slice = std::slice::from_raw_parts(bytes, n);
            TextRead::Text(String::from_utf8_lossy(slice).into_owned())
        }
    }

    fn write_text(&mut self, text: &str) -> Result<(), String> {
        let _pool = AutoreleasePool::new();
        let value = ns_string(text.as_bytes());
        let kind = ns_string(PLAIN_TEXT);
        if value.is_null() || kind.is_null() {
            release(value);
            release(kind);
            return Err("NSString refused the text".into());
        }
        // SAFETY: -clearContents returns an NSInteger; -setString:forType: returns a BOOL
        // (one byte on arm64 and x86_64 alike). Both strings are ours and released after.
        let ok = unsafe {
            msg::<unsafe extern "C" fn(Id, Sel) -> isize>()(self.board, sel(c"clearContents"));
            msg::<unsafe extern "C" fn(Id, Sel, Id, Id) -> u8>()(
                self.board,
                sel(c"setString:forType:"),
                value,
                kind,
            )
        };
        release(value);
        release(kind);
        if ok == 0 {
            return Err("NSPasteboard refused setString:forType:".into());
        }
        Ok(())
    }
}
