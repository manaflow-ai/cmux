//! This Chief's optional build space header (`X-Cmux-Build-Space`), read from `CMUX_BUILD_SPACE`.

use std::fmt;
use std::sync::OnceLock;

pub const HEADER: &str = "X-Cmux-Build-Space";
pub const ENV: &str = "CMUX_BUILD_SPACE";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BuildSpace(String);

impl BuildSpace {
    pub fn parse(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        let slug = trimmed.strip_prefix("dev:")?;
        if slug.is_empty()
            || slug.len() > 64
            || !slug.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return None;
        }
        Some(Self(trimmed.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Unusable(String);

impl fmt::Display for Unusable {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "refusing to call cmux Cloud: unusable build space ({})", self.0)
    }
}

impl std::error::Error for Unusable {}

pub type Resolved = Result<Option<BuildSpace>, Unusable>;

pub fn resolve(lookup: impl Fn(&str) -> Option<String>) -> Resolved {
    let Some(raw) = lookup(ENV) else {
        return Ok(None);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    BuildSpace::parse(trimmed)
        .map(Some)
        .ok_or_else(|| Unusable(trimmed.to_owned()))
}

static PROCESS: OnceLock<Resolved> = OnceLock::new();

/// This process's space, read once.
pub fn process() -> Resolved {
    PROCESS
        .get_or_init(|| resolve(|name| std::env::var(name).ok()))
        .clone()
}

/// `request` with `space`'s header; an unusable space is an error, and nothing is sent.
pub fn apply(request: ureq::Request, space: &Resolved) -> Result<ureq::Request, String> {
    match space {
        Ok(Some(space)) => Ok(request.set(HEADER, space.as_str())),
        Ok(None) => Ok(request),
        Err(unusable) => Err(unusable.to_string()),
    }
}

/// A WebSocket upgrade's headers with `space`'s header; an unusable space is an error.
pub fn insert(headers: &mut tungstenite::http::HeaderMap, space: &Resolved) -> Result<(), String> {
    let space = space.as_ref().map_err(ToString::to_string)?;
    if let Some(space) = space
        && let Ok(val) = space.as_str().parse::<tungstenite::http::HeaderValue>()
    {
        headers.insert(HEADER, val);
    }
    Ok(())
}

#[cfg(test)]
pub(crate) mod testing {
    //! A loopback "cloud" that answers `200 {}` and keeps each request's head.

    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};

    pub struct Heads {
        pub base_url: String,
        heads: Arc<Mutex<Vec<String>>>,
    }

    impl Heads {
        pub fn start() -> Heads {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let base_url = format!("http://{}", listener.local_addr().unwrap());
            let heads = Arc::new(Mutex::new(Vec::new()));
            let recorded = heads.clone();
            std::thread::spawn(move || {
                for mut stream in listener.incoming().flatten() {
                    let mut head = Vec::new();
                    let mut byte = [0u8; 1];
                    while !head.ends_with(b"\r\n\r\n") {
                        if stream.read(&mut byte).unwrap_or(0) == 0 {
                            break;
                        }
                        head.push(byte[0]);
                    }
                    let text = String::from_utf8_lossy(&head).to_ascii_lowercase();
                    let length = text
                        .lines()
                        .find_map(|l| l.strip_prefix("content-length:"))
                        .and_then(|v| v.trim().parse::<usize>().ok())
                        .unwrap_or(0);
                    let mut body = vec![0u8; length];
                    let _ = stream.read_exact(&mut body);
                    recorded.lock().unwrap().push(text);
                    let _ = stream.write_all(
                        b"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}",
                    );
                }
            });
            Heads { base_url, heads }
        }

        pub fn spaces(&self) -> Vec<Option<String>> {
            self.heads
                .lock()
                .unwrap()
                .iter()
                .map(|h| {
                    h.lines()
                        .find_map(|l| l.strip_prefix("x-cmux-build-space:"))
                        .map(|v| v.trim().to_owned())
                })
                .collect()
        }
    }

    pub fn dev() -> super::Resolved {
        super::resolve(|n| (n == super::ENV).then(|| "dev:my-tag".to_owned()))
    }

    pub fn unusable() -> super::Resolved {
        super::resolve(|n| (n == super::ENV).then(|| "unusable".to_owned()))
    }
}

#[cfg(test)]
mod tests {
    use super::testing::{Heads, dev, unusable};

    #[test]
    fn a_dev_chiefs_request_carries_its_space_and_a_nightly_ones_none() {
        let heads = Heads::start();
        for space in [dev(), Ok(None)] {
            let request =
                super::apply(ureq::get(&format!("{}/v1/health", heads.base_url)), &space).unwrap();
            request.call().unwrap();
        }
        assert_eq!(heads.spaces(), vec![Some("dev:my-tag".to_owned()), None]);
    }

    #[test]
    fn an_unusable_space_sends_nothing() {
        let heads = Heads::start();
        let request = ureq::get(&format!("{}/v1/health", heads.base_url));
        let error = super::apply(request, &unusable()).expect_err("refused");
        assert!(error.contains("refusing to call cmux Cloud"), "{error}");
        assert!(heads.spaces().is_empty());
    }

    #[test]
    fn a_websocket_upgrade_carries_the_space() {
        let mut headers = tungstenite::http::HeaderMap::new();
        super::insert(&mut headers, &dev()).unwrap();
        assert_eq!(headers.get("x-cmux-build-space").unwrap(), "dev:my-tag");
        assert!(super::insert(&mut tungstenite::http::HeaderMap::new(), &unusable()).is_err());
    }
}
