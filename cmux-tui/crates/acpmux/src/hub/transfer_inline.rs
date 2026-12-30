//! A small move's pages, inline in its `move` body.
//!
//! The freeze of a staged move used to page every bundle file over the parked circuit after the
//! body arrived: one sequential round trip per file (`pull_files`), 105 ms each between clouds,
//! so the pages phase was 110 to 345 ms of every cross-cloud freeze (super-highway bench,
//! 2026-11-28). The source now reads the small files whole while it builds the body, through
//! the same [`Hub::transfer_read`] a `read` would answer (so the watch marks them paged and
//! read as it does for a pull), and sends them as `pages: [{path, data, next, eof}]`. The target
//! answers those offset-0 reads from the body ([`Ahead`]) and pulls the rest as before, so the
//! receive, the writes and the commit are the same steps: no turn is lost on either side.
//!
//! The wire stays version 1: an old target ignores `pages` and pulls every page.

use super::PageSource;
use super::*;
use cmux_tui_util::sort::SliceSortErased as _;
use futures::future::BoxFuture;
use std::collections::HashMap;

/// The most raw file bytes a `move` body carries inline over a circuit: their base64 (4/3) and
/// the manifest stay under a circuit frame's half.
pub(super) const INLINE_PAGES_BUDGET: u64 = 1 << 20;

impl Hub {
    /// The files of `manifest` (whole, smallest first, at most `budget` raw bytes in all) read
    /// from the source's move `transfer_id` as `read` answers them, each with its `path`.
    pub(super) fn inline_pages(
        &self,
        transfer_id: &str,
        manifest: &Value,
        budget: u64,
    ) -> Vec<Value> {
        let epoch = manifest.get("epoch").and_then(Value::as_u64);
        let mut files: Vec<(&str, u64)> = manifest["files"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|f| Some((f["path"].as_str()?, f["size"].as_u64()?)))
            .collect();
        files.sort_by_key_erased(|(_, size)| *size);
        let (mut left, mut pages) = (budget, Vec::new());
        for (path, size) in files {
            if size > left {
                break;
            }
            // A file that changed since the manifest, or a read the move refuses, is pulled.
            let Ok(mut page) = self.transfer_read(transfer_id, path, 0, size.max(1), epoch) else {
                continue;
            };
            if page.get("eof") != Some(&Value::Bool(true)) {
                continue;
            }
            left -= size;
            if let Some(o) = page.as_object_mut() {
                o.insert("path".into(), json!(path));
            }
            pages.push(page);
        }
        pages
    }
}

/// A move's [`PageSource`] that answers the offset-0 `read`s its body carried inline and sends
/// every other call on; counts both.
pub(super) struct Ahead<'a> {
    inner: &'a mut dyn PageSource,
    transfer_id: String,
    pages: HashMap<String, Value>,
    /// The `read`s that went to the source: one round trip each.
    pub reads: u64,
    /// The `read`s answered from the body.
    pub inline: u64,
}

impl<'a> Ahead<'a> {
    pub(super) fn new(inner: &'a mut dyn PageSource, transfer_id: &str, body: &Value) -> Self {
        let pages = body["pages"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|p| {
                let path = p["path"].as_str()?.to_owned();
                p["data"].as_str()?;
                p["next"].as_u64()?;
                let mut page = p.clone();
                page.as_object_mut()?.remove("path");
                Some((path, page))
            })
            .collect();
        Self { inner, transfer_id: transfer_id.to_owned(), pages, reads: 0, inline: 0 }
    }
}

impl PageSource for Ahead<'_> {
    fn call<'b>(
        &'b mut self,
        method: &'b str,
        params: Value,
    ) -> BoxFuture<'b, Result<Value, RpcError>> {
        if method == "read" {
            let path = params["path"].as_str().unwrap_or("");
            if params["transferId"].as_str() == Some(self.transfer_id.as_str())
                && params["offset"].as_u64() == Some(0)
                && let Some(page) = self.pages.remove(path)
            {
                self.inline += 1;
                return Box::pin(async move { Ok(page) });
            }
            self.reads += 1;
        }
        self.inner.call(method, params)
    }
}
