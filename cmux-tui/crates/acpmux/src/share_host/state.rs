//! What the running share host knows, shared by its hub link, the app's device channel and
//! `_acpmux/share_host_status`: the hub client (its device), the link's state, the app channels
//! subscribed to pushes, the hub's device list, and what the app told the channel.

use super::{NotRunning, records};
use cmux_hub_host::hub::Hub;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender};

/// The status JSON's schema.
pub(crate) const SCHEMA: &str = "acpmux.share-host.status/1";

/// The most push bytes an app channel holds unread. Pushes are a few KB; a channel past this
/// has stopped reading and is dropped, so a stalled app costs this much and no more.
pub(crate) const SUBSCRIBER_BYTES: usize = 4 << 20;

/// A subscribed app channel's sending end, counting the push bytes queued for it and not yet
/// taken by its connection (the byte-bounded inbox of `peer_dialer.rs`).
pub(crate) struct Subscriber {
    sender: UnboundedSender<String>,
    held: Arc<AtomicUsize>,
}

/// The app connection's end of a [`Subscriber`].
pub(crate) struct Pushes {
    receiver: UnboundedReceiver<String>,
    held: Arc<AtomicUsize>,
}

/// A new app channel: the end [`Shared::subscribe`] takes, and the connection's end. When the
/// host drops the channel, the connection's end ends after what was queued, and the connection
/// closes; the app's hub socket then reconnects and subscribes again.
pub(crate) fn subscriber() -> (Subscriber, Pushes) {
    let (sender, receiver) = tokio::sync::mpsc::unbounded_channel();
    let held = Arc::new(AtomicUsize::new(0));
    (Subscriber { sender, held: held.clone() }, Pushes { receiver, held })
}

impl Subscriber {
    /// Queues `line`. False when the app is gone, or when it would hold more than
    /// [`SUBSCRIBER_BYTES`] unread: then the channel is dropped instead of growing.
    fn offer(&self, line: &str) -> bool {
        let bytes = line.len();
        let held = self.held.fetch_add(bytes, Ordering::Relaxed) + bytes;
        if held > SUBSCRIBER_BYTES {
            self.held.fetch_sub(bytes, Ordering::Relaxed);
            tracing::warn!(
                "{}: an app channel holds {held} push bytes unread; it is dropped",
                super::LOG
            );
            return false;
        }
        if self.sender.send(line.to_owned()).is_err() {
            self.held.fetch_sub(bytes, Ordering::Relaxed);
            return false;
        }
        true
    }
}

impl Pushes {
    /// The next push; None once the host dropped this channel and it is drained.
    pub(crate) async fn recv(&mut self) -> Option<String> {
        let line = self.receiver.recv().await?;
        self.held.fetch_sub(line.len(), Ordering::Relaxed);
        Some(line)
    }

    #[cfg(test)]
    pub(crate) fn try_recv(&mut self) -> Result<String, tokio::sync::mpsc::error::TryRecvError> {
        let line = self.receiver.try_recv()?;
        self.held.fetch_sub(line.len(), Ordering::Relaxed);
        Ok(line)
    }

    /// Push bytes queued for this channel and not yet taken.
    #[cfg(test)]
    pub(crate) fn held(&self) -> usize {
        self.held.load(Ordering::Relaxed)
    }
}

/// The link's state, as `share-host status` names it.
#[derive(Debug, Clone, Default)]
pub(crate) struct Link {
    /// `starting`, `signing_in`, `sign_in_failed`, `online`, `offline`, `stopped`.
    pub state: &'static str,
    /// The last error, one line.
    pub detail: Option<String>,
    /// The hub's error code of the last error (`account_not_on_hub`, `machine_no_person`, ...).
    pub code: Option<String>,
    /// When the next sign-in is tried, ms since the epoch.
    pub retry_at_ms: Option<u64>,
    /// The hub's `macScreenShared` for this device, from the last registration or list.
    pub sharing: Option<bool>,
    pub share_by_join: Option<bool>,
    /// Whether the last `PUT /v1/devices/:id/screen-share` went through.
    pub screen_share_sent: Option<bool>,
}

/// What the app told the device channel (accepted, recorded for status).
#[derive(Debug, Clone, Default)]
pub(crate) struct AppNotes {
    pub host_mode: Option<Value>,
    pub consent: Option<Value>,
    pub anchored: Option<Value>,
    pub signed_out: bool,
}

pub(crate) struct Shared {
    pub home: PathBuf,
    hub: Mutex<Arc<Hub>>,
    link: Mutex<Link>,
    subscribers: Mutex<Vec<Subscriber>>,
    /// App channels that asked `device.watch`: each hears `online` as the daemon comes online.
    watchers: Mutex<Vec<Subscriber>>,
    pub app: Mutex<AppNotes>,
    /// The hub's devices: id -> platform.
    devices: Mutex<HashMap<String, String>>,
    /// The hub's other devices as screens, from the last `GET /v1/devices`, the best record of
    /// each name by its [`host_key`]; None before a read. Keyed once per list: `peers` asks of
    /// every row, and re-keying every record per row was most of `_acpmux/status`'s CPU on a
    /// Mac with a large fleet (2026-11-29).
    screens: Mutex<Option<HashMap<String, HubScreen>>>,
    /// The share approval nonces this daemon took (`approval.rs`): each tap admits once.
    seen_approvals: Mutex<HashSet<String>>,
    /// The device-list reads: one at a time, the newest list wins (`hub_read::DeviceReads`).
    device_reads: Mutex<super::hub_read::DeviceReads>,
}

/// One of the device hub's records other than this device's: a machine's screen host.
#[derive(Debug, Clone)]
struct HubScreen {
    /// The hub's device id: what a viewer opens (`macScreen.open --device`).
    id: String,
    name: String,
    platform: String,
    online: bool,
    /// The hub's `macScreenShared`: the screen host turned sharing on (a Linux one does as it
    /// joins).
    shared: bool,
    /// The hub's `lastSeenAt`, else `createdAt`: which of two equal records is newer.
    seen: Option<f64>,
}

impl HubScreen {
    /// Whether `self` is the better record of one machine: the app's own rule
    /// (`cmux_cloud_config::device_list`'s `better`): online, then sharing, then seen last. So
    /// `peers` and `macScreen.open --device <name>` name the same record.
    fn better(&self, other: &Self) -> bool {
        let rank = |s: &Self| (s.online, s.shared);
        if rank(self) != rank(other) {
            return rank(self) > rank(other);
        }
        self.seen.unwrap_or(f64::MIN) > other.seen.unwrap_or(f64::MIN)
    }
}

/// The name a hub record and a mesh host have in common: the first DNS label, lowercased, each run
/// of anything but a letter or digit one `-` (the mesh lists `pairing::machine_name`, the host
/// label; a screen host registers the join's name, the kernel host name, or a Mac's computer
/// name). A Mac's screen host registered as "Studio One" while the mesh lists it as `studio-one`,
/// so the viewer read it as `no-screen-host` with its share host online and sharing (2026-11-27).
fn host_key(name: &str) -> String {
    #[cfg(test)]
    HOST_KEYS.with(|n| n.set(n.get() + 1));
    let label = name.trim().split('.').next().unwrap_or_default().to_ascii_lowercase();
    let mut key = String::with_capacity(label.len());
    for c in label.chars() {
        if c.is_alphanumeric() {
            key.push(c);
        } else if !key.is_empty() && !key.ends_with('-') {
            key.push('-');
        }
    }
    while key.ends_with('-') {
        key.pop();
    }
    key
}

#[cfg(test)]
thread_local! {
    /// Tests only: the names this thread keyed (`host_key`).
    pub(super) static HOST_KEYS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

static RUNNING: OnceLock<Arc<Shared>> = OnceLock::new();
static NOT_RUNNING: Mutex<Option<NotRunning>> = Mutex::new(None);
/// On Linux: how setting up cmux-rd's host went (`super::linux::status_json`).
static LINUX: Mutex<Option<Value>> = Mutex::new(None);

/// Records why this daemon runs no share host.
pub(crate) fn not_running(why: NotRunning) {
    *lock(&NOT_RUNNING) = Some(why);
}

/// Records the state of this Linux machine's cmux-rd host.
pub(crate) fn linux(status: Value) {
    *lock(&LINUX) = Some(status);
}

impl Shared {
    pub(crate) fn new(home: PathBuf, hub: Hub) -> Arc<Self> {
        Arc::new(Self {
            home,
            hub: Mutex::new(Arc::new(hub)),
            link: Mutex::new(Link { state: "starting", ..Link::default() }),
            subscribers: Mutex::new(Vec::new()),
            watchers: Mutex::new(Vec::new()),
            app: Mutex::new(AppNotes::default()),
            devices: Mutex::new(HashMap::new()),
            screens: Mutex::new(None),
            seen_approvals: Mutex::new(HashSet::new()),
            device_reads: Mutex::new(super::hub_read::DeviceReads::default()),
        })
    }

    /// [`Shared::new`], as this daemon's one share host (what status reads).
    pub(crate) fn install(home: PathBuf, hub: Hub) -> Arc<Self> {
        let shared = Self::new(home, hub);
        let _ = RUNNING.set(shared.clone());
        shared
    }

    pub(crate) fn hub(&self) -> Arc<Hub> {
        lock(&self.hub).clone()
    }

    /// Runs `f` on the device-list reads' state.
    pub(crate) fn with_device_reads<T>(
        &self,
        f: impl FnOnce(&mut super::hub_read::DeviceReads) -> T,
    ) -> T {
        f(&mut lock(&self.device_reads))
    }

    /// A new hub client: the device registered as new after the hub refused the old one.
    pub(crate) fn set_hub(&self, hub: Hub) {
        *lock(&self.hub) = Arc::new(hub);
    }

    pub(crate) fn link(&self) -> Link {
        lock(&self.link).clone()
    }

    pub(crate) fn update_link(&self, change: impl FnOnce(&mut Link)) {
        change(&mut lock(&self.link));
    }

    /// A new app channel that gets every push.
    pub(crate) fn subscribe(&self, subscriber: Subscriber) {
        lock(&self.subscribers).push(subscriber);
    }

    /// Whether an app is attached: a subscribed channel still open.
    pub(crate) fn app_attached(&self) -> bool {
        let mut subscribers = lock(&self.subscribers);
        subscribers.retain(|s| !s.sender.is_closed());
        !subscribers.is_empty()
    }

    /// Sends `text` (a push) to every subscribed app channel. A channel that is closed, or holds
    /// [`SUBSCRIBER_BYTES`] unread, is dropped.
    pub(crate) fn relay(&self, text: &str) {
        let line = json!({"event": "push", "text": text}).to_string();
        lock(&self.subscribers).retain(|s| s.offer(&line));
    }

    /// `{"event":"online","id":..,"user_id":..}` while the link is online signed in: the device the
    /// daemon holds now and its account, so an app that took another identity (it asked before
    /// the daemon signed in, or before it registered a new device) follows this one.
    pub(crate) fn online_event(&self) -> Option<String> {
        if self.link().state != "online" {
            return None;
        }
        let hub = self.hub();
        let user = hub.user_id()?;
        Some(json!({"event": "online", "id": hub.device.id, "user_id": user}).to_string())
    }

    /// A new app channel that hears [`Shared::online_event`]: now when the link is online, and
    /// each time it comes online again.
    pub(crate) fn watch(&self, watcher: Subscriber) {
        if let Some(line) = self.online_event()
            && !watcher.offer(&line)
        {
            return;
        }
        lock(&self.watchers).push(watcher);
    }

    /// Tells every watching app channel the link is online (as [`Shared::online_event`]).
    pub(crate) fn announce_online(&self) {
        if let Some(line) = self.online_event() {
            lock(&self.watchers).retain(|s| s.offer(&line));
        }
    }

    pub(crate) fn set_devices(&self, devices: &Value) {
        let mut map = HashMap::new();
        let mut screens = HashMap::<String, HubScreen>::new();
        let own = self.hub().device.id.clone();
        for device in devices.get("devices").and_then(Value::as_array).into_iter().flatten() {
            let field = |k: &str| device.get(k).and_then(Value::as_str).map(str::to_owned);
            let flag = |k: &str| device.get(k).and_then(Value::as_bool);
            if let (Some(id), Some(platform)) = (field("id"), field("platform")) {
                if id == own {
                    let shared = flag("macScreenShared");
                    self.update_link(|link| link.sharing = shared.or(link.sharing));
                } else if let Some(name) = field("name").filter(|n| !n.trim().is_empty()) {
                    let screen = HubScreen {
                        id: id.clone(),
                        name,
                        platform: platform.clone(),
                        online: flag("online").unwrap_or(false),
                        shared: flag("macScreenShared").unwrap_or(false),
                        seen: ["lastSeenAt", "createdAt"]
                            .iter()
                            .find_map(|k| device.get(*k).and_then(Value::as_f64)),
                    };
                    let key = host_key(&screen.name);
                    if !key.is_empty() && screens.get(&key).is_none_or(|b| screen.better(b)) {
                        screens.insert(key, screen);
                    }
                }
                map.insert(id, platform);
            }
        }
        *lock(&self.devices) = map;
        *lock(&self.screens) = Some(screens);
    }

    /// What the device hub says of the screen of machine `host` (a mesh host, `peers`'
    /// `deviceHub`): `{"listed": false}` when no record has its name, else the platform and
    /// whether its screen host shares (a record online first, then one sharing, then the one
    /// seen last, as the app picks). None before the hub's device list was read: nothing is known.
    pub(crate) fn device_hub_of(&self, host: &str) -> Option<Value> {
        let screens = lock(&self.screens);
        Some(match screens.as_ref()?.get(&host_key(host)) {
            Some(s) => json!({"listed": true, "id": s.id, "platform": s.platform,
                "online": s.online, "screenShared": s.shared}),
            None => json!({"listed": false}),
        })
    }

    /// Runs `decide` with the taken approval nonces, one approval at a time.
    pub(crate) fn with_seen_approvals<T>(
        &self,
        decide: impl FnOnce(&mut HashSet<String>) -> T,
    ) -> T {
        decide(&mut lock(&self.seen_approvals))
    }

    /// The hub's platform of device `id`, when listed.
    pub(crate) fn platform_of(&self, id: &str) -> Option<String> {
        lock(&self.devices).get(id).cloned()
    }

    /// `share-host status`'s answer.
    pub(crate) fn status_json(&self) -> Value {
        let hub = self.hub();
        let link = self.link();
        let app = lock(&self.app).clone();
        let sessions: Vec<Value> = records::live(&records::dir(&self.home), records::Record::alive)
            .into_iter()
            .map(|r| {
                json!({"sessionId": r.session_id, "scope": r.scope, "viewerId": r.viewer_id,
                       "viewerName": r.viewer_name, "pid": r.pid})
            })
            .collect();
        json!({
            "schema": SCHEMA,
            "running": true,
            "state": link.state,
            "detail": link.detail,
            "code": link.code,
            "retryAtMs": link.retry_at_ms,
            "linkUp": link.state == "online",
            "hub": hub.origin,
            "deviceId": hub.device.id,
            "deviceName": hub.device.name,
            "userId": hub.user_id(),
            "sharing": link.sharing,
            "shareByJoin": link.share_by_join,
            "screenShareSent": link.screen_share_sent,
            "sessions": sessions,
            "helper": super::helper::status_json(&self.home),
            "appAttached": self.app_attached(),
            "app": {
                "hostMode": app.host_mode,
                "consent": app.consent,
                "anchored": app.anchored,
                "signedOut": app.signed_out,
            },
        })
    }
}

/// [`Shared::device_hub_of`] of this daemon's running share host; None when none runs.
pub(crate) fn device_hub_of(host: &str) -> Option<Value> {
    RUNNING.get()?.device_hub_of(host)
}

/// `share-host status` in this daemon: the running host's, or why it does not run.
/// A status that says the join keeps the host from running is read against the join now: when the
/// machine has joined since, the daemon's check runs at once and the answer says it starts.
pub(crate) fn status_now() -> Value {
    if let Some(shared) = RUNNING.get() {
        return shared.status_json();
    }
    let status = match lock(&LINUX).clone() {
        Some(status) => status,
        None => {
            let why = lock(&NOT_RUNNING).clone();
            not_running_json(why.as_ref(), cfg!(any(target_os = "macos", target_os = "linux")))
        }
    };
    let mut status = refreshed(status, || super::joined().is_ok());
    // The helper's own grant reading holds whether or not this machine joined yet, so `cmux
    // remote-host grants` reads the helper's grants, not the app's, before the host runs.
    if let Some(fields) = status.as_object_mut() {
        fields
            .entry("helper")
            .or_insert_with(|| super::helper::status_json(&crate::config::home()));
    }
    status
}

/// `status`, or, when it says the host does not run for want of a join and the machine is joined
/// now (`joined_now`, asked only then), that the host starts: the join check is woken
/// ([`super::recheck`]) so it does.
pub(crate) fn refreshed(status: Value, joined_now: impl FnOnce() -> bool) -> Value {
    let state = status.get("state").and_then(Value::as_str).unwrap_or_default();
    let running = status.get("running").and_then(Value::as_bool).unwrap_or(false);
    if !super::joined_since(state, running, joined_now) {
        return status;
    }
    super::recheck();
    let mut status = status;
    if let Some(fields) = status.as_object_mut() {
        fields.insert("state".into(), json!("starting"));
        fields.insert(
            "detail".into(),
            json!("this machine joined since the daemon last looked; the share host starts now"),
        );
    }
    status
}

/// The status of a share host that does not run, and why. `supported`: this daemon's system has
/// a share host (macOS, Linux).
pub(crate) fn not_running_json(why: Option<&NotRunning>, supported: bool) -> Value {
    let (state, detail) = match why {
        Some(why) => (why.code, why.detail.clone()),
        None if !supported => ("unsupported", "the share host runs on macOS and Linux".to_owned()),
        None => ("not_started", "this daemon did not start the share host".to_owned()),
    };
    json!({"schema": SCHEMA, "running": false, "state": state, "detail": detail})
}
