//! Connection settings an app gets (server.md 8.3): `PGHOST`, `PGPORT`,
//! `PGDATABASE`, `PGUSER` and `DATABASE_URL`, never with a password. In user
//! mode the password reaches libpq only through `PGPASSFILE`.

use std::fmt::Write as _;

use super::{AppDb, DbMode, PgPlan, SHARED_DATABASE};

const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

/// Percent-encodes everything but RFC 3986 unreserved characters and `/`.
fn push_encoded(out: &mut String, value: &str) {
    let mut start = 0;
    for (idx, byte) in value.bytes().enumerate() {
        if !(byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~' | b'/')) {
            if let Some(chunk) = value.get(start..idx) {
                out.push_str(chunk);
            }
            out.push('%');
            out.push(char::from(HEX_UPPER.get(usize::from(byte >> 4)).copied().unwrap_or(b'0')));
            out.push(char::from(HEX_UPPER.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0')));
            start = idx.saturating_add(1);
        }
    }
    if let Some(tail) = value.get(start..) {
        out.push_str(tail);
    }
}

impl PgPlan {
    /// The host an app connects to: the socket directory, or `127.0.0.1`
    /// when the app uses TCP (and on Windows).
    pub fn app_host(&self, app: &AppDb) -> String {
        if app.tcp || !self.uses_socket() {
            "127.0.0.1".to_owned()
        } else {
            self.spec().socket_dir.to_string()
        }
    }

    /// `DATABASE_URL` without a password: `postgresql://<role>@/<db>?host=
    /// <socket dir>&port=<port>` for a Unix socket, else
    /// `postgresql://<role>@127.0.0.1:<port>/<db>`.
    pub fn database_url(&self, app: &AppDb) -> String {
        let id = app.id.as_str();
        let port = self.spec().port;
        if app.tcp || !self.uses_socket() {
            let mut out = String::with_capacity(id.len().saturating_mul(2).saturating_add(48));
            out.push_str("postgresql://app_");
            out.push_str(id);
            out.push_str("@127.0.0.1:");
            let _ = write!(&mut out, "{port}");
            out.push('/');
            match app.mode {
                DbMode::Database => {
                    out.push_str("app_");
                    out.push_str(id);
                }
                DbMode::Schema => out.push_str(SHARED_DATABASE),
            }
            out
        } else {
            let socket_dir = self.spec().socket_dir.as_str();
            let mut out = String::with_capacity(
                id.len().saturating_mul(2).saturating_add(socket_dir.len()).saturating_add(48),
            );
            out.push_str("postgresql://app_");
            out.push_str(id);
            out.push_str("@/");
            match app.mode {
                DbMode::Database => {
                    out.push_str("app_");
                    out.push_str(id);
                }
                DbMode::Schema => out.push_str(SHARED_DATABASE),
            }
            out.push_str("?host=");
            push_encoded(&mut out, socket_dir);
            out.push_str("&port=");
            let _ = write!(&mut out, "{port}");
            out
        }
    }

    /// `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER`, `DATABASE_URL` for the app
    /// service (server.md 7.4); `PGPASSFILE` is added by the caller in user
    /// mode, because only the caller knows the app's state directory.
    pub fn app_env(&self, app: &AppDb) -> Vec<(&'static str, String)> {
        vec![
            ("PGHOST", self.app_host(app)),
            ("PGPORT", self.spec().port.to_string()),
            ("PGDATABASE", app.database()),
            ("PGUSER", app.id.role()),
            ("DATABASE_URL", self.database_url(app)),
        ]
    }
}
