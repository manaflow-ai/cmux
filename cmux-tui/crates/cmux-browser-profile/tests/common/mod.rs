//! Real SQLite stores with Chromium's schemas, in temporary folders only.
#![allow(dead_code)]

use cmux_browser_profile::EngineInfo;
use rusqlite::Connection;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// sql::MetaTable's table, as Chromium creates it.
const META: &str =
    "CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR)";

/// The cookies table and index of CreateV24Schema (net/extras/sqlite/sqlite_persistent_cookie_store.cc), the
/// schema Chromium 154 and Chromium 159 both write: kCurrentVersionNumber and kCompatibleVersionNumber are 24
/// from 2024-08-15 (crrev.com/c/5792044) through both.
const COOKIES_V24: &str = "CREATE TABLE cookies(creation_utc INTEGER NOT NULL,host_key TEXT NOT NULL,\
top_frame_site_key TEXT NOT NULL,name TEXT NOT NULL,value TEXT NOT NULL,encrypted_value BLOB NOT NULL,\
path TEXT NOT NULL,expires_utc INTEGER NOT NULL,is_secure INTEGER NOT NULL,is_httponly INTEGER NOT NULL,\
last_access_utc INTEGER NOT NULL,has_expires INTEGER NOT NULL,is_persistent INTEGER NOT NULL,\
priority INTEGER NOT NULL,samesite INTEGER NOT NULL,source_scheme INTEGER NOT NULL,source_port INTEGER NOT NULL,\
last_update_utc INTEGER NOT NULL,source_type INTEGER NOT NULL,has_cross_site_ancestor INTEGER NOT NULL);\
CREATE UNIQUE INDEX cookies_unique_index ON cookies(host_key, top_frame_site_key, has_cross_site_ancestor, \
name, path, source_scheme, source_port)";

/// Chromium majors and the cookie database version each writes.
pub const CR154: u32 = 154;
pub const CR159: u32 = 159;
pub fn cookie_db_version(major: u32) -> i64 {
    match major {
        154 | 159 => 24,
        _ => 24,
    }
}

/// A Cookies database as Chromium `major` writes it, with `persistent` persistent rows (and two session rows),
/// each value a `key_tag`-prefixed blob as os_crypt writes it.
pub fn write_cookies(path: &Path, major: u32, key_tag: &str, persistent: usize) {
    write_cookies_versioned(
        path,
        cookie_db_version(major),
        cookie_db_version(major),
        key_tag,
        persistent,
    );
}

pub fn write_cookies_versioned(
    path: &Path,
    version: i64,
    compatible: i64,
    key_tag: &str,
    persistent: usize,
) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let db = Connection::open(path).unwrap();
    db.execute_batch(META).unwrap();
    db.execute("INSERT INTO meta VALUES('mmap_status', '-1')", []).unwrap();
    db.execute("INSERT INTO meta VALUES('version', ?1)", [version.to_string()]).unwrap();
    db.execute("INSERT INTO meta VALUES('last_compatible_version', ?1)", [compatible.to_string()])
        .unwrap();
    db.execute_batch(COOKIES_V24).unwrap();
    let mut insert = db
        .prepare(
            "INSERT INTO cookies VALUES(?1, ?2, '', ?3, '', ?4, '/', 13400000000000000, 1, 1, ?1, 1, ?5, 1, 0, 2, 443, ?1, 0, 0)",
        )
        .unwrap();
    for i in 0..persistent + 2 {
        let host = format!(".site{}.example", i % 37);
        let mut blob = key_tag.as_bytes().to_vec();
        blob.extend_from_slice(&(i as u64).to_le_bytes());
        blob.extend_from_slice(&[0xA5; 24]);
        let persistent_flag = i64::from(i < persistent);
        insert
            .execute(rusqlite::params![
                13_300_000_000_000_000_i64 + i as i64,
                host,
                format!("c{i}"),
                blob,
                persistent_flag
            ])
            .unwrap();
    }
}

/// Deletes all but `keep` persistent cookies, as Chromium does with rows it cannot decrypt.
pub fn drop_cookies_to(path: &Path, keep: usize) {
    let db = Connection::open(path).unwrap();
    db.execute(
        "DELETE FROM cookies WHERE is_persistent = 1 AND rowid NOT IN \
         (SELECT rowid FROM cookies WHERE is_persistent = 1 ORDER BY rowid LIMIT ?1)",
        [keep as i64],
    )
    .unwrap();
}

/// A Login Data database: meta version 43, last compatible 40 (login_database.cc), one table.
pub fn write_login_data(path: &Path, rows: usize) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let db = Connection::open(path).unwrap();
    db.execute_batch(META).unwrap();
    db.execute_batch(
        "INSERT INTO meta VALUES('version','43'); INSERT INTO meta VALUES('last_compatible_version','40');
         CREATE TABLE logins (origin_url VARCHAR NOT NULL, username_value VARCHAR, password_value BLOB, id INTEGER PRIMARY KEY AUTOINCREMENT);",
    )
    .unwrap();
    for i in 0..rows {
        db.execute("INSERT INTO logins(origin_url, username_value, password_value) VALUES(?1, 'me', x'763130aabb')", [format!("https://s{i}.example/")]).unwrap();
    }
}

/// A bundle folder with a Chromium root holding `profiles` (each with Network/Cookies of `cookies` persistent
/// rows written by `major`, and Login Data), plus `Local State`. Returns the root.
pub fn seed_root(
    bundle: &Path,
    profiles: &[&str],
    major: u32,
    key_tag: &str,
    cookies: usize,
) -> PathBuf {
    let root = bundle.join("Chromium");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join("Local State"), b"{\"os_crypt\":{}}").unwrap();
    for p in profiles {
        write_cookies(&root.join(p).join("Network/Cookies"), major, key_tag, cookies);
        write_login_data(&root.join(p).join("Login Data"), 3);
        std::fs::write(root.join(p).join("Preferences"), b"{}").unwrap();
    }
    root
}

pub fn engine(major: u32, key_tag: &str, key_check: &str) -> EngineInfo {
    EngineInfo {
        chromium_major: major,
        cef_version: format!("{major}.0.0+g0000000+chromium-{major}.0.0.0"),
        key_tag: key_tag.into(),
        key_check: key_check.into(),
        cookie_db_version: 24,
        login_db_version: 43,
    }
}

/// Every file under `dir` (relative path -> bytes).
pub fn tree(dir: &Path) -> BTreeMap<String, Vec<u8>> {
    fn walk(base: &Path, dir: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
        let Ok(rd) = std::fs::read_dir(dir) else { return };
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                walk(base, &p, out);
            } else {
                out.insert(
                    p.strip_prefix(base).unwrap().to_string_lossy().into_owned(),
                    std::fs::read(&p).unwrap(),
                );
            }
        }
    }
    let mut out = BTreeMap::new();
    walk(dir, dir, &mut out);
    out
}

pub fn persistent(path: &Path) -> u64 {
    cmux_browser_profile::store::count_persistent_cookies(path).unwrap()
}
