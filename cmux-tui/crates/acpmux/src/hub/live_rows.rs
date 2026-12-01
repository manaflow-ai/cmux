//! Part of `Hub`; see `hub/mod.rs`. The live rows' cached bytes, kept between lists ("Root-fix
//! anything slow, stalling, uncached, growing").
//!
//! A live row reads more than its metadata (its turn, queue, processes, subagents, inbox, the
//! clock), so no stamp says it is unchanged. A list gathers each live row's inputs anew
//! (`Hub::row_inputs`) and reuses the bytes kept for the same inputs; only a row whose inputs
//! moved is rendered (`views::render_row`: the secret masking, the lane, the serialization). A
//! kept row can never be stale: it is reused only for inputs equal to the ones it was rendered
//! from.

use super::views::{RowInputs, render_row};
use super::*;

/// One rendered form of a live session's row and the inputs it was rendered from: its bytes
/// (a list page) or its value (a row a reply or a watcher's notice carries).
struct Form<T> {
    inputs: RowInputs,
    kept: T,
}

/// The list form and the full one (with tools). Each is boxed: a `Form` holds a whole session
/// summary inline (kilobytes), and the map reserves slots past its length, so inline forms made
/// the table about 9 KB per live session (2.8 MiB at 300, RFD 0231). Boxed, a slot is two
/// pointers and a form costs memory only once rendered.
struct Entry<T> {
    list: Option<Box<Form<T>>>,
    full: Option<Box<Form<T>>>,
}

impl<T> Default for Entry<T> {
    fn default() -> Self {
        Self { list: None, full: None }
    }
}

impl<T> Entry<T> {
    fn form_mut(&mut self, with_tools: bool) -> &mut Option<Box<Form<T>>> {
        if with_tools { &mut self.full } else { &mut self.list }
    }
}

/// What is kept for `id` when it was rendered from `inputs`.
fn current<T: Clone>(
    entries: &mut HashMap<String, Entry<T>>,
    id: &str,
    with_tools: bool,
    inputs: &RowInputs,
) -> Option<T> {
    let form = entries.get_mut(id)?.form_mut(with_tools).as_ref()?;
    (form.inputs == *inputs).then(|| form.kept.clone())
}

/// Keeps `kept` as `id`'s form; returns the form it replaces, for the caller to drop once the
/// cache's lock is released.
#[must_use = "drop the replaced form after the cache's lock is released"]
fn store<T>(
    entries: &mut HashMap<String, Entry<T>>,
    id: &str,
    with_tools: bool,
    inputs: RowInputs,
    kept: T,
) -> Option<Box<Form<T>>> {
    let entry = match entries.get_mut(id) {
        Some(entry) => entry,
        None => entries.entry(id.to_owned()).or_default(),
    };
    entry.form_mut(with_tools).replace(Box::new(Form { inputs, kept }))
}

/// What leaves the cache under its lock, freed after the lock is released: a row's value is a
/// whole session summary (maps of JSON values), and freeing one held every list, attach and
/// metadata save behind the lock (374 waits and about 300 samples of the free itself under
/// `remove_live_row` at 2,000 chats, job 0435248a).
#[must_use = "drop it after the cache's lock is released"]
pub(super) struct Gone {
    _entries: Option<Entry<Arc<str>>>,
    _values: Option<Entry<Arc<Value>>>,
}

/// Every live session's last rendered rows: the list page's bytes, and the row value every
/// other read takes (`Hub::summary_with_tools`: an attach, an info, a watcher's change row).
#[derive(Default)]
pub(crate) struct LiveRows {
    entries: HashMap<String, Entry<Arc<str>>>,
    values: HashMap<String, Entry<Arc<Value>>>,
}

impl LiveRows {
    #[cfg(test)]
    pub(super) fn contains_key(&self, id: &str) -> bool {
        self.entries.contains_key(id) || self.values.contains_key(id)
    }

    /// The bytes kept for session `id` when they were rendered from `inputs`.
    fn current(&mut self, id: &str, with_tools: bool, inputs: &RowInputs) -> Option<Arc<str>> {
        current(&mut self.entries, id, with_tools, inputs)
    }

    fn store(
        &mut self,
        id: &str,
        with_tools: bool,
        inputs: RowInputs,
        bytes: Arc<str>,
    ) -> Option<Box<Form<Arc<str>>>> {
        store(&mut self.entries, id, with_tools, inputs, bytes)
    }

    pub(super) fn remove(&mut self, id: &str) -> Gone {
        Gone { _entries: self.entries.remove(id), _values: self.values.remove(id) }
    }
}

impl Hub {
    /// A live `session`'s row as a list page sends it, serialized: the kept bytes when its
    /// inputs gathered now equal the ones they were rendered from, else rendered and kept.
    pub(super) fn live_row_text(&self, session: &Session, with_tools: bool) -> Arc<str> {
        let inputs = self.row_inputs(session, with_tools, None);
        if let Some(bytes) = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner()).current(
            &session.id,
            with_tools,
            &inputs,
        ) {
            return bytes;
        }
        #[cfg(test)]
        self.live_row_renders.fetch_add(1, Ordering::SeqCst);
        let bytes: Arc<str> =
            serde_json::to_string(&render_row(&inputs)).unwrap_or_default().into();
        let mut cache = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner());
        // A row built while purge or close was dropping the entry: recheck under the cache lock
        // so a late reader does not keep a row nothing removes again.
        let replaced = (!session.purged.load(Ordering::SeqCst)
            && session.status() != SessionStatus::Closed)
            .then(|| cache.store(&session.id, with_tools, inputs, bytes.clone()));
        drop(cache);
        drop(replaced);
        bytes
    }

    /// A live `session`'s row as a value ([`render_row`] of its inputs gathered now): a copy of
    /// the one kept when the inputs equal the ones it was rendered from, else rendered and kept.
    /// Every attach, info, and watcher's change row of a busy chat rendered the whole row anew
    /// (`SessionSummary` to a value, its time breakdown, the lane and state), most of them from
    /// the same inputs: 9.8% of the daemon at 25 stand-in Claude sessions (job 31dc7b10).
    pub(super) fn live_row_value(
        &self,
        session: &Session,
        with_tools: bool,
        change_row: Option<u64>,
    ) -> Value {
        let inputs = self.row_inputs(session, with_tools, change_row);
        let kept = {
            let mut cache = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner());
            current(&mut cache.values, &session.id, with_tools, &inputs)
        };
        if let Some(row) = kept {
            return Value::clone(&row);
        }
        let row = render_row(&inputs);
        // A row whose state reads the clock (a peer host past its grace) is never kept.
        if super::session_state::host_unreachable(&row) {
            return row;
        }
        let kept = Arc::new(row.clone());
        let mut cache = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner());
        // As `live_row_text`: recheck under the cache lock, so a row built while purge or close
        // was dropping the entry is not kept where nothing removes it again.
        let replaced = (!session.purged.load(Ordering::SeqCst)
            && session.status() != SessionStatus::Closed)
            .then(|| store(&mut cache.values, &session.id, with_tools, inputs, kept));
        drop(cache);
        drop(replaced);
        row
    }

    /// The row rendered from its inputs with no cache: what a kept row must equal (tests).
    #[cfg(test)]
    pub(super) fn uncached_row(&self, session: &Session, with_tools: bool) -> Value {
        render_row(&self.row_inputs(session, with_tools, None))
    }

    pub(super) fn remove_live_row(&self, id: &str) {
        // The statement's guard is released before `gone` is dropped.
        let gone = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
        drop(gone);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod slot_size {
    use super::*;

    /// A map slot stays two pointers wide; a form inlined back into `Entry` costs every live
    /// session kilobytes of table, kept or not (RFD 0231's 300-session heap profile).
    #[test]
    fn an_entry_is_two_pointers() {
        assert_eq!(std::mem::size_of::<Entry<Arc<str>>>(), 2 * std::mem::size_of::<usize>());
        assert!(
            std::mem::size_of::<Form<Arc<str>>>() > 16 * std::mem::size_of::<Entry<Arc<str>>>()
        );
    }
}
