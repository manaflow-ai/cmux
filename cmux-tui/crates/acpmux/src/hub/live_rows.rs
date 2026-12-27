//! Part of `Hub`; see `hub/mod.rs`. The live rows' cached bytes and values, kept between lists
//! ("Root-fix anything slow, stalling, uncached, growing").
//!
//! A live row reads more than its metadata (its turn, queue, processes, subagents, inbox, the
//! clock), so no stamp says it is unchanged. A list gathers each live row's inputs anew
//! (`Hub::row_inputs`) and reuses the bytes or value kept for the same inputs; only a row whose
//! inputs moved is rendered (`views::render_row`: the secret masking, the lane, the serialization).
//! A kept row can never be stale: it is reused only for inputs equal to the ones it was rendered
//! from.

use super::views::{RowInputs, render_row};
use super::*;

/// One rendered form of a live session's row and the inputs it was rendered from: shares a single
/// [`RowInputs`] between its serialized list bytes (`text`) and its JSON value (`value`, used by
/// `Hub::summary_with_tools`: an attach, an info, a watcher's change row).
struct Form {
    inputs: RowInputs,
    text: Option<Arc<str>>,
    value: Option<Arc<Value>>,
}

/// The list form and the full one (with tools). Each is boxed: a `Form` holds a whole session
/// summary inline (kilobytes), and the map reserves slots past its length, so inline forms made
/// the table about 9 KB per live session (2.8 MiB at 300, RFD 0231). Boxed, a slot is two
/// pointers and a form costs memory only once rendered.
#[derive(Default)]
struct Entry {
    list: Option<Box<Form>>,
    full: Option<Box<Form>>,
}

impl Entry {
    fn form(&self, with_tools: bool) -> Option<&Form> {
        if with_tools { self.full.as_deref() } else { self.list.as_deref() }
    }

    fn form_mut(&mut self, with_tools: bool) -> &mut Option<Box<Form>> {
        if with_tools { &mut self.full } else { &mut self.list }
    }
}

enum TextLookup {
    Hit(Arc<str>),
    FromValue(Arc<Value>),
    Miss,
}

/// Every live session's last rendered rows: a single map holding both the list page's serialized
/// bytes and the row value every other read takes (`Hub::summary_with_tools`: attach, info,
/// watcher notices), sharing one [`RowInputs`] per `(session, with_tools)` slot.
#[derive(Default)]
pub(crate) struct LiveRows {
    entries: HashMap<String, Entry>,
}

impl LiveRows {
    #[cfg(test)]
    pub(super) fn contains_key(&self, id: &str) -> bool {
        self.entries.contains_key(id)
    }

    fn lookup_text(&self, id: &str, with_tools: bool, inputs: &RowInputs) -> TextLookup {
        let Some(form) = self.entries.get(id).and_then(|e| e.form(with_tools)) else {
            return TextLookup::Miss;
        };
        if form.inputs != *inputs {
            return TextLookup::Miss;
        }
        if let Some(bytes) = &form.text {
            TextLookup::Hit(bytes.clone())
        } else if let Some(value) = &form.value {
            TextLookup::FromValue(value.clone())
        } else {
            TextLookup::Miss
        }
    }

    fn lookup_value(&self, id: &str, with_tools: bool, inputs: &RowInputs) -> Option<Arc<Value>> {
        let form = self.entries.get(id)?.form(with_tools)?;
        (form.inputs == *inputs).then(|| form.value.clone()).flatten()
    }

    fn store_text(&mut self, id: &str, with_tools: bool, inputs: RowInputs, bytes: Arc<str>) {
        let slot = match self.entries.get_mut(id) {
            Some(entry) => entry.form_mut(with_tools),
            None => self.entries.entry(id.to_owned()).or_default().form_mut(with_tools),
        };
        if let Some(form) = slot.as_deref_mut()
            && form.inputs == inputs
        {
            form.text = Some(bytes);
        } else {
            *slot = Some(Box::new(Form { inputs, text: Some(bytes), value: None }));
        }
    }

    fn store_value(&mut self, id: &str, with_tools: bool, inputs: RowInputs, value: Arc<Value>) {
        let slot = match self.entries.get_mut(id) {
            Some(entry) => entry.form_mut(with_tools),
            None => self.entries.entry(id.to_owned()).or_default().form_mut(with_tools),
        };
        if let Some(form) = slot.as_deref_mut()
            && form.inputs == inputs
        {
            form.value = Some(value);
        } else {
            *slot = Some(Box::new(Form { inputs, text: None, value: Some(value) }));
        }
    }

    pub(super) fn remove(&mut self, id: &str) {
        self.entries.remove(id);
    }
}

impl Hub {
    /// A live `session`'s row as a list page sends it, serialized: the kept bytes when its
    /// inputs gathered now equal the ones they were rendered from, else serialized from a kept
    /// value for the same inputs (without re-running `render_row`), else rendered and kept.
    pub(super) fn live_row_text(&self, session: &Session, with_tools: bool) -> Arc<str> {
        let inputs = self.row_inputs(session, with_tools, None);
        let lookup = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner()).lookup_text(
            &session.id,
            with_tools,
            &inputs,
        );
        let bytes: Arc<str> = match lookup {
            TextLookup::Hit(bytes) => return bytes,
            TextLookup::FromValue(row) => serde_json::to_string(&*row).unwrap_or_default().into(),
            TextLookup::Miss => {
                #[cfg(test)]
                self.live_row_renders.fetch_add(1, Ordering::SeqCst);
                serde_json::to_string(&render_row(&inputs)).unwrap_or_default().into()
            }
        };
        let mut cache = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner());
        // A row built while purge or close was dropping the entry: recheck under the cache lock
        // so a late reader does not keep a row nothing removes again.
        if !session.purged.load(Ordering::SeqCst) && session.status() != SessionStatus::Closed {
            cache.store_text(&session.id, with_tools, inputs, bytes.clone());
        }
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
        let kept = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner()).lookup_value(
            &session.id,
            with_tools,
            &inputs,
        );
        if let Some(row) = kept {
            return Value::clone(&row);
        }
        let row = render_row(&inputs);
        // A row whose state reads the clock (a peer host past its grace) is never kept.
        if super::session_state::host_unreachable(&row) {
            return row;
        }
        let mut cache = self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner());
        // As `live_row_text`: recheck under the cache lock, so a row built while purge or close
        // was dropping the entry is not kept where nothing removes it again.
        if !session.purged.load(Ordering::SeqCst) && session.status() != SessionStatus::Closed {
            cache.store_value(&session.id, with_tools, inputs, Arc::new(row.clone()));
        }
        row
    }

    /// The row rendered from its inputs with no cache: what a kept row must equal (tests).
    #[cfg(test)]
    pub(super) fn uncached_row(&self, session: &Session, with_tools: bool) -> Value {
        render_row(&self.row_inputs(session, with_tools, None))
    }

    pub(super) fn remove_live_row(&self, id: &str) {
        self.live_row_cache.lock().unwrap_or_else(|e| e.into_inner()).remove(id);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod slot_size {
    use super::*;

    /// A map slot stays two pointers wide; a form inlined back into `Entry` costs every live
    /// session kilobytes of table, kept or not (RFD 0231's 300-session heap profile).
    #[test]
    fn an_entry_is_two_pointers() {
        assert_eq!(std::mem::size_of::<Entry>(), 2 * std::mem::size_of::<usize>());
        assert!(std::mem::size_of::<Form>() > 16 * std::mem::size_of::<Entry>());
    }

    #[test]
    fn unified_live_row_cache_shares_inputs_between_value_and_text() {
        let cfg: Config = serde_json::from_value(json!({"store": {"mode": "memory"}})).unwrap();
        let hub = Hub::new(
            cfg.clone(),
            crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap(),
        );
        hub.insert_test_session(
            serde_json::from_value(json!({
                "schema": crate::store::META_SCHEMA, "id": "live-u",
                "name": "live-u", "harness": "claude", "family": "claude",
                "cwd": "/w", "status": "idle", "createdAt": 1, "updatedAt": 1,
            }))
            .unwrap(),
        );
        let session = hub.resolve("live-u").unwrap();

        // Rendering the value first lets live_row_text serialize it without calling render_row.
        let val = hub.live_row_value(&session, false, None);
        assert_eq!(hub.live_row_renders.load(Ordering::SeqCst), 0);
        let text = hub.live_row_text(&session, false);
        assert_eq!(hub.live_row_renders.load(Ordering::SeqCst), 0);
        assert_eq!(serde_json::from_str::<Value>(&text).unwrap(), val);
        let text2 = hub.live_row_text(&session, false);
        assert!(Arc::ptr_eq(&text, &text2));

        // Rendering text first then value preserves text in the same unified slot.
        let full_text = hub.live_row_text(&session, true);
        assert_eq!(hub.live_row_renders.load(Ordering::SeqCst), 1);
        let full_val = hub.live_row_value(&session, true, None);
        assert_eq!(serde_json::from_str::<Value>(&full_text).unwrap(), full_val);
        let full_text2 = hub.live_row_text(&session, true);
        assert!(Arc::ptr_eq(&full_text, &full_text2));
        assert_eq!(hub.live_row_renders.load(Ordering::SeqCst), 1);
    }
}
